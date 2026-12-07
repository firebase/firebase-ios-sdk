// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/grpc_stream.{h,cc} (via gRPC C core HTTP/2 chttp2)
//   Android: firebase-firestore/.../remote/FirestoreChannel.java (via gRPC-Java OkHttp)
//   Web:     packages/firestore/src/platform/browser/webchannel_connection.ts
// Swift divergence: inbound RFC 9113 HTTP/2 frame reader, strict framing and header validation,
// non-blocking flow-control window replenishment, HPACK reassembly, and GOAWAY draining.

import Dispatch
import Foundation

extension HTTP2Connection {
  // MARK: - Inbound HTTP/2 Frame Reader Loop & Per-Frame Handlers

  func runReadLoop() async {
    do {
      while !isClosed, !Task.isCancelled {
        let headerBytes = try await readExact(9)
        let length =
          (Int(headerBytes[0]) << 16) | (Int(headerBytes[1]) << 8) | Int(headerBytes[2])
        let typeRaw = headerBytes[3]
        let flags = headerBytes[4]
        let streamID =
          ((UInt32(headerBytes[5]) << 24)
              | (UInt32(headerBytes[6]) << 16)
              | (UInt32(headerBytes[7]) << 8)
              | UInt32(headerBytes[8])) & 0x7FFF_FFFF

        if !receivedServerSettings {
          guard typeRaw == H2FrameType.settings.rawValue,
                streamID == 0,
                (flags & H2Flag.ack) == 0
          else {
            sendGoawayBestEffort(errorCode: 0x1, debug: "Expected server SETTINGS preface")
            throw TransportError.protocolViolation(
              "Expected initial server SETTINGS frame, got type=\(typeRaw) flags=\(flags) stream=\(streamID)"
            )
          }
        }

        guard length <= HTTP2FrameCodec.localMaxFrameSize else {
          sendGoawayBestEffort(errorCode: 0x6, debug: "Frame size exceeds MAX_FRAME_SIZE")
          throw TransportError.protocolViolation(
            "Inbound frame size \(length) exceeds MAX_FRAME_SIZE (\(HTTP2FrameCodec.localMaxFrameSize))"
          )
        }

        let payload = (length > 0) ? try await readExact(length) : []
        try handleFrame(typeRaw: typeRaw, flags: flags, streamID: streamID, payload: payload)
      }
    } catch {
      handleConnectionFailure(error)
    }
  }

  private func readExact(_ n: Int) async throws -> [UInt8] {
    while (readBuffer.count - readOffset) < n {
      if peerEOFReceived {
        throw TransportError.connectionClosed("EOF from peer")
      }
      let (chunk, isComplete) = try await rawReceive()
      if isComplete {
        peerEOFReceived = true
      }
      if let chunk, !chunk.isEmpty {
        readBuffer.append(contentsOf: chunk)
      } else if isComplete {
        throw TransportError.connectionClosed("EOF from peer")
      }
    }
    let slice = Array(readBuffer[readOffset ..< (readOffset + n)])
    readOffset += n
    if readOffset == readBuffer.count {
      readBuffer.removeAll(keepingCapacity: readBuffer.capacity <= 256 * 1024)
      readOffset = 0
    } else if readOffset >= 65536, readOffset >= readBuffer.count / 2 {
      readBuffer.removeFirst(readOffset)
      readOffset = 0
    }
    return slice
  }

  private func handleFrame(typeRaw: UInt8,
                           flags: UInt8,
                           streamID: UInt32,
                           payload: [UInt8]) throws {
    lastInboundActivityNanos = Self.monotonicNanos()

    // RFC 9113 §6.2 / §6.10: While a header block is open, only CONTINUATION frames for the same
    // stream may arrive; even unknown extension frames are forbidden mid-block.
    if let pending = pendingHeaders {
      guard typeRaw == H2FrameType.continuation.rawValue, streamID == pending.streamID else {
        sendGoawayBestEffort(errorCode: 0x1, debug: "Interleaved frame during pending headers")
        throw TransportError.protocolViolation(
          "Expected CONTINUATION on stream \(pending.streamID), got frame type \(typeRaw) on stream \(streamID)"
        )
      }
    }

    guard let frameType = H2FrameType(rawValue: typeRaw) else {
      return // Ignore unknown extension frame types per RFC 9113 §4.1.
    }

    switch frameType {
    case .settings:
      try handleSettingsFrame(flags: flags, streamID: streamID, payload: payload)
    case .ping:
      try handlePingFrame(flags: flags, streamID: streamID, payload: payload)
    case .windowUpdate:
      try handleWindowUpdateFrame(streamID: streamID, payload: payload)
    case .headers:
      try handleHeadersFrame(flags: flags, streamID: streamID, payload: payload)
    case .continuation:
      try handleContinuationFrame(flags: flags, streamID: streamID, payload: payload)
    case .data:
      try handleDataFrame(flags: flags, streamID: streamID, payload: payload)
    case .rstStream:
      try handleRstStreamFrame(streamID: streamID, payload: payload)
    case .goaway:
      try handleGoawayFrame(streamID: streamID, payload: payload)
    case .priority:
      guard streamID != 0 else {
        sendGoawayBestEffort(errorCode: 0x1, debug: "PRIORITY on stream 0")
        throw TransportError.protocolViolation("PRIORITY frame on stream 0")
      }
      guard payload.count == 5 else {
        sendGoawayBestEffort(errorCode: 0x6, debug: "Invalid PRIORITY length")
        throw TransportError.protocolViolation("PRIORITY payload length \(payload.count) != 5")
      }
    case .pushPromise:
      sendGoawayBestEffort(errorCode: 0x1, debug: "PUSH_PROMISE forbidden")
      throw TransportError.protocolViolation("Received PUSH_PROMISE despite SETTINGS_ENABLE_PUSH=0")
    }
  }

  private func handleSettingsFrame(flags: UInt8, streamID: UInt32, payload: [UInt8]) throws {
    guard streamID == 0 else {
      sendGoawayBestEffort(errorCode: 0x1, debug: "SETTINGS on non-zero stream")
      throw TransportError.protocolViolation("SETTINGS frame on non-zero stream \(streamID)")
    }
    if (flags & H2Flag.ack) != 0 {
      guard payload.isEmpty else {
        sendGoawayBestEffort(errorCode: 0x6, debug: "SETTINGS ACK with payload")
        throw TransportError.protocolViolation("SETTINGS ACK must have empty payload")
      }
      return
    }
    guard payload.count % 6 == 0 else {
      sendGoawayBestEffort(errorCode: 0x6, debug: "SETTINGS payload not multiple of 6")
      throw TransportError.protocolViolation(
        "SETTINGS payload length \(payload.count) is not a multiple of 6"
      )
    }

    var i = 0
    while i + 6 <= payload.count {
      let id = (UInt16(payload[i]) << 8) | UInt16(payload[i + 1])
      let val =
        (UInt32(payload[i + 2]) << 24)
          | (UInt32(payload[i + 3]) << 16)
          | (UInt32(payload[i + 4]) << 8)
          | UInt32(payload[i + 5])
      try applySetting(id: id, value: val)
      i += 6
    }

    receivedServerSettings = true
    enqueueControlFrame(
      HTTP2FrameCodec.encodeFrame(type: .settings, flags: H2Flag.ack, streamID: 0, payload: Data())
    )
  }

  private func applySetting(id: UInt16, value val: UInt32) throws {
    switch id {
    case 0x1: // SETTINGS_HEADER_TABLE_SIZE (RFC 7541 §4.2)
      let newSize = Int(min(val, UInt32(clamping: Int.max)))
      if newSize < encoderHeaderTableSize {
        encoderHeaderTableSize = newSize
        if let existing = pendingHeaderTableSizeUpdate {
          pendingHeaderTableSizeUpdate = min(existing, newSize)
        } else {
          pendingHeaderTableSizeUpdate = newSize
        }
      }
    case 0x2: // SETTINGS_ENABLE_PUSH
      guard val <= 1 else {
        sendGoawayBestEffort(errorCode: 0x1, debug: "Invalid SETTINGS_ENABLE_PUSH")
        throw TransportError.protocolViolation("Invalid SETTINGS_ENABLE_PUSH value \(val)")
      }
    case 0x3: // SETTINGS_MAX_CONCURRENT_STREAMS
      peerMaxConcurrentStreams = Int(min(val, UInt32(clamping: Int.max)))
      wakeNextStreamSlotWaiterIfAvailable()
    case 0x4: // SETTINGS_INITIAL_WINDOW_SIZE (RFC 9113 §6.9.2)
      guard val <= 0x7FFF_FFFF else {
        sendGoawayBestEffort(errorCode: 0x3, debug: "SETTINGS_INITIAL_WINDOW_SIZE overflow")
        throw TransportError.protocolViolation("SETTINGS_INITIAL_WINDOW_SIZE overflow: \(val)")
      }
      let newInit = Int(val)
      let delta = newInit - peerInitialWindowSize
      for sid in streams.keys {
        let cur = streams[sid]?.sendWindow ?? 0
        let (updated, overflow) = cur.addingReportingOverflow(delta)
        if overflow || updated > 0x7FFF_FFFF {
          sendGoawayBestEffort(errorCode: 0x3, debug: "Stream window overflow")
          throw TransportError.protocolViolation(
            "Stream \(sid) send window overflow after SETTINGS_INITIAL_WINDOW_SIZE"
          )
        }
      }
      peerInitialWindowSize = newInit
      for sid in streams.keys {
        streams[sid]?.sendWindow += delta
      }
      resumeWindowWaiters()
    case 0x5: // SETTINGS_MAX_FRAME_SIZE (RFC 9113 §6.5.2)
      guard val >= 16384, val <= 16_777_215 else {
        sendGoawayBestEffort(errorCode: 0x1, debug: "Invalid SETTINGS_MAX_FRAME_SIZE")
        throw TransportError.protocolViolation("Invalid SETTINGS_MAX_FRAME_SIZE value \(val)")
      }
      peerMaxFrameSize = Int(val)
    default:
      break
    }
  }

  private func handlePingFrame(flags: UInt8, streamID: UInt32, payload: [UInt8]) throws {
    guard streamID == 0 else {
      sendGoawayBestEffort(errorCode: 0x1, debug: "PING on non-zero stream")
      throw TransportError.protocolViolation("PING frame on non-zero stream \(streamID)")
    }
    guard payload.count == 8 else {
      sendGoawayBestEffort(errorCode: 0x6, debug: "Invalid PING length")
      throw TransportError.protocolViolation("PING payload length \(payload.count) != 8")
    }
    if (flags & H2Flag.ack) == 0 {
      enqueueControlFrame(
        HTTP2FrameCodec.encodeFrame(
          type: .ping,
          flags: H2Flag.ack,
          streamID: 0,
          payload: Data(payload)
        )
      )
    } else {
      var token: UInt64 = 0
      for b in payload {
        token = (token << 8) | UInt64(b)
      }
      if let entry = pingWaiters.removeValue(forKey: token) {
        entry.timeoutTask.cancel()
        let nowNanos = Self.monotonicNanos()
        let rtt =
          nowNanos >= entry.sentAtNanos ? Double(nowNanos - entry.sentAtNanos) / 1e9 : 0.0
        entry.continuation.resume(returning: rtt)
      }
    }
  }

  private func handleWindowUpdateFrame(streamID: UInt32, payload: [UInt8]) throws {
    guard payload.count == 4 else {
      sendGoawayBestEffort(errorCode: 0x6, debug: "Invalid WINDOW_UPDATE length")
      throw TransportError.protocolViolation(
        "WINDOW_UPDATE payload length \(payload.count) != 4"
      )
    }
    let inc = Int(
      ((UInt32(payload[0]) << 24)
        | (UInt32(payload[1]) << 16)
        | (UInt32(payload[2]) << 8)
        | UInt32(payload[3])) & 0x7FFF_FFFF
    )
    if inc == 0 {
      if streamID == 0 {
        sendGoawayBestEffort(errorCode: 0x1, debug: "Connection WINDOW_UPDATE increment 0")
        throw TransportError.protocolViolation("Connection WINDOW_UPDATE with zero increment")
      }
      enqueueControlFrame(HTTP2FrameCodec.encodeRstStream(streamID: streamID, errorCode: 0x1))
      finishStream(
        streamID: streamID,
        status: GRPCStatus(code: .internal, message: "Stream WINDOW_UPDATE with zero increment"),
        fromRemote: true
      )
      return
    }

    if streamID == 0 {
      let (sum, overflow) = connSendWindow.addingReportingOverflow(inc)
      guard !overflow, sum <= 0x7FFF_FFFF else {
        sendGoawayBestEffort(errorCode: 0x3, debug: "Connection send window overflow")
        throw TransportError.protocolViolation("Connection send window exceeded 2^31 - 1")
      }
      connSendWindow = sum
      resumeWindowWaiters()
    } else if let cur = streams[streamID]?.sendWindow {
      let (sum, overflow) = cur.addingReportingOverflow(inc)
      guard !overflow, sum <= 0x7FFF_FFFF else {
        enqueueControlFrame(HTTP2FrameCodec.encodeRstStream(streamID: streamID, errorCode: 0x3))
        finishStream(
          streamID: streamID,
          status: GRPCStatus(code: .internal, message: "Stream send window exceeded 2^31 - 1"),
          fromRemote: true
        )
        return
      }
      streams[streamID]?.sendWindow = sum
      resumeWindowWaiters(for: streamID)
    }
  }

  private func handleHeadersFrame(flags: UInt8, streamID: UInt32, payload: [UInt8]) throws {
    guard streamID != 0 else {
      sendGoawayBestEffort(errorCode: 0x1, debug: "HEADERS on stream 0")
      throw TransportError.protocolViolation("HEADERS frame on stream 0")
    }
    var start = 0
    var end = payload.count
    if (flags & H2Flag.padded) != 0 {
      guard !payload.isEmpty else {
        sendGoawayBestEffort(errorCode: 0x1, debug: "Empty PADDED HEADERS")
        throw TransportError.protocolViolation("Empty PADDED HEADERS")
      }
      start += 1
      end -= Int(payload[0])
    }
    if (flags & H2Flag.priority) != 0 {
      start += 5
    }
    guard start <= end else {
      sendGoawayBestEffort(errorCode: 0x1, debug: "Invalid HEADERS padding")
      throw TransportError.protocolViolation("Invalid HEADERS padding")
    }
    let frag = Data(payload[start ..< end])
    let endStream = (flags & H2Flag.endStream) != 0
    var block = PendingHeaderBlock(streamID: streamID, endStream: endStream, buffer: Data())
    guard appendHeaderFragment(frag, to: &block) else {
      abortHeaderBlockFlood(
        streamID: streamID,
        reason: "Header list exceeded maxHeaderListBytes (\(configuration.maxHeaderListBytes))"
      )
      return
    }
    if (flags & H2Flag.endHeaders) != 0 {
      finalizeHeaderBlock(block)
    } else {
      pendingHeaders = block
    }
  }

  private func handleContinuationFrame(flags: UInt8, streamID: UInt32, payload: [UInt8]) throws {
    guard var block = pendingHeaders, block.streamID == streamID else {
      sendGoawayBestEffort(errorCode: 0x1, debug: "Unexpected CONTINUATION")
      throw TransportError.protocolViolation("Unexpected CONTINUATION frame")
    }
    block.continuationCount += 1
    if block.continuationCount > Self.maxContinuationFrames {
      abortHeaderBlockFlood(
        streamID: streamID,
        reason: "Exceeded maximum CONTINUATION frame count (\(Self.maxContinuationFrames))"
      )
      return
    }
    guard appendHeaderFragment(Data(payload), to: &block) else {
      abortHeaderBlockFlood(
        streamID: streamID,
        reason: "Header list exceeded maxHeaderListBytes (\(configuration.maxHeaderListBytes))"
      )
      return
    }
    if (flags & H2Flag.endHeaders) != 0 {
      pendingHeaders = nil
      finalizeHeaderBlock(block)
    } else {
      pendingHeaders = block
    }
  }

  private func handleDataFrame(flags: UInt8, streamID: UInt32, payload: [UInt8]) throws {
    guard streamID != 0 else {
      sendGoawayBestEffort(errorCode: 0x1, debug: "DATA on stream 0")
      throw TransportError.protocolViolation("DATA frame on stream 0")
    }
    let rawLen = payload.count
    let endStream = (flags & H2Flag.endStream) != 0
    var start = 0
    var end = payload.count
    if (flags & H2Flag.padded) != 0 {
      guard !payload.isEmpty else {
        sendGoawayBestEffort(errorCode: 0x1, debug: "Empty PADDED DATA")
        throw TransportError.protocolViolation("Empty PADDED DATA")
      }
      start += 1
      end -= Int(payload[0])
    }
    guard start <= end else {
      sendGoawayBestEffort(errorCode: 0x1, debug: "Invalid DATA padding")
      throw TransportError.protocolViolation("Invalid DATA padding")
    }

    // Replenish flow control windows without blocking `runReadLoop`; skip stream-level
    // `WINDOW_UPDATE` once `END_STREAM` arrives because the peer cannot send more bytes.
    if rawLen > 0 {
      connUnackedRecvBytes += rawLen
      if connUnackedRecvBytes >= 32768 {
        let inc = connUnackedRecvBytes
        connUnackedRecvBytes = 0
        enqueueControlFrame(HTTP2FrameCodec.encodeWindowUpdate(streamID: 0, increment: inc))
      }
      if !endStream, streams[streamID] != nil {
        streams[streamID]?.unackedRecvBytes += rawLen
        if let unacked = streams[streamID]?.unackedRecvBytes, unacked >= 32768 {
          streams[streamID]?.unackedRecvBytes = 0
          enqueueControlFrame(
            HTTP2FrameCodec.encodeWindowUpdate(streamID: streamID, increment: unacked)
          )
        }
      }
    }

    guard let st = streams[streamID], !st.finished else { return }
    guard st.receivedInitialHeaders else {
      if !endStream {
        enqueueControlFrame(HTTP2FrameCodec.encodeRstStream(streamID: streamID, errorCode: 0x1))
      }
      finishStream(
        streamID: streamID,
        status: GRPCStatus(code: .internal, message: "Received DATA before initial HEADERS"),
        fromRemote: true
      )
      return
    }
    if start < end, st.httpStatus == 200 {
      streams[streamID]?.frameBuffer.append(Data(payload[start ..< end]))
      if deliverDecodedGRPCFrames(for: streamID, remoteEndStream: endStream) {
        return
      }
    }
    if endStream, let cur = streams[streamID], !cur.finished {
      // Per gRPC-over-HTTP/2 spec, DATA(END_STREAM) without trailing HEADERS carrying
      // `grpc-status` is a protocol failure even when the initial HTTP status was 200.
      let code: GRPCStatusCode =
        cur.httpStatus == 200 ? .internal : HTTP2FrameCodec.grpcCodeFromHTTPStatus(cur.httpStatus)
      let msg =
        cur.httpStatus == 200
          ? "Missing grpc-status trailer on DATA(END_STREAM)"
          : "HTTP \(cur.httpStatus)"
      finishStream(
        streamID: streamID,
        status: GRPCStatus(code: code, message: msg),
        fromRemote: true
      )
    }
  }

  /// Decodes and yields buffered gRPC frames; returns `true` if the stream failed and closed.
  private func deliverDecodedGRPCFrames(for streamID: UInt32, remoteEndStream: Bool) -> Bool {
    while true {
      let decodedOpt: (compressed: Bool, payload: Data)?
      do {
        decodedOpt = try streams[streamID]?.frameBuffer.decodeNext(
          maxMessageBytes: configuration.maxInboundMessageBytes
        )
      } catch let TransportError.messageTooLarge(size, limit) {
        failLocalStreamDecode(
          streamID: streamID,
          remoteEndStream: remoteEndStream,
          status: GRPCStatus(
            code: .resourceExhausted,
            message: "Inbound gRPC message size \(size) exceeded maxInboundMessageBytes (\(limit))"
          )
        )
        return true
      } catch let TransportError.protocolViolation(msg) {
        failLocalStreamDecode(
          streamID: streamID,
          remoteEndStream: remoteEndStream,
          status: GRPCStatus(code: .internal, message: msg)
        )
        return true
      } catch {
        failLocalStreamDecode(
          streamID: streamID,
          remoteEndStream: remoteEndStream,
          status: GRPCStatus(code: .internal, message: "\(error)")
        )
        return true
      }

      guard let decoded = decodedOpt else {
        return false
      }

      let payloadToYield: Data
      if decoded.compressed {
        let enc = streams[streamID]?.grpcEncoding
        if enc == "gzip" {
          do {
            payloadToYield = try HTTP2FrameCodec.decompressGzip(
              decoded.payload,
              maxOutputBytes: configuration.maxInboundMessageBytes
            )
          } catch let status as GRPCStatus {
            failLocalStreamDecode(
              streamID: streamID,
              remoteEndStream: remoteEndStream,
              status: status
            )
            return true
          } catch {
            failLocalStreamDecode(
              streamID: streamID,
              remoteEndStream: remoteEndStream,
              status: GRPCStatus(code: .internal, message: "\(error)")
            )
            return true
          }
        } else if let enc, !enc.isEmpty, enc != "identity" {
          failLocalStreamDecode(
            streamID: streamID,
            remoteEndStream: remoteEndStream,
            status: GRPCStatus(code: .unimplemented, message: "Unsupported grpc-encoding '\(enc)'")
          )
          return true
        } else {
          failLocalStreamDecode(
            streamID: streamID,
            remoteEndStream: remoteEndStream,
            status: GRPCStatus(
              code: .internal,
              message: "Received gRPC compressed frame without matching grpc-encoding header"
            )
          )
          return true
        }
      } else {
        payloadToYield = decoded.payload
      }
      streams[streamID]?.continuation.yield(.message(payloadToYield))
    }
  }

  private func failLocalStreamDecode(streamID: UInt32,
                                     remoteEndStream: Bool,
                                     status: GRPCStatus) {
    if !remoteEndStream {
      enqueueControlFrame(HTTP2FrameCodec.encodeRstStream(streamID: streamID, errorCode: 0x8))
    }
    finishStream(streamID: streamID, status: status, fromRemote: true)
  }

  private func handleRstStreamFrame(streamID: UInt32, payload: [UInt8]) throws {
    guard streamID != 0 else {
      sendGoawayBestEffort(errorCode: 0x1, debug: "RST_STREAM on stream 0")
      throw TransportError.protocolViolation("RST_STREAM frame on stream 0")
    }
    guard payload.count == 4 else {
      sendGoawayBestEffort(errorCode: 0x6, debug: "Invalid RST_STREAM length")
      throw TransportError.protocolViolation("RST_STREAM payload length \(payload.count) != 4")
    }
    let errCode =
      (UInt32(payload[0]) << 24)
        | (UInt32(payload[1]) << 16)
        | (UInt32(payload[2]) << 8)
        | UInt32(payload[3])
    let code: GRPCStatusCode
    switch errCode {
    case 0x8: code = .cancelled
    case 0xB: code = .resourceExhausted
    case 0x7: code = .unavailable // REFUSED_STREAM
    case 0xC: code = .permissionDenied // INADEQUATE_SECURITY
    default: code = .internal
    }
    finishStream(
      streamID: streamID,
      status: GRPCStatus(code: code, message: "RST_STREAM \(errCode)"),
      fromRemote: true
    )
  }

  private func handleGoawayFrame(streamID: UInt32, payload: [UInt8]) throws {
    guard streamID == 0 else {
      sendGoawayBestEffort(errorCode: 0x1, debug: "GOAWAY on non-zero stream")
      throw TransportError.protocolViolation("GOAWAY frame on non-zero stream \(streamID)")
    }
    guard payload.count >= 8 else {
      sendGoawayBestEffort(errorCode: 0x6, debug: "Short GOAWAY payload")
      throw TransportError.protocolViolation("GOAWAY payload length \(payload.count) < 8")
    }

    // Once GOAWAY arrives, mark `goawayReceived = true` so `isUsable` rejects new streams.
    // Graceful NO_ERROR (0) preserves in-flight streams `<= lastStreamID` until they finish;
    // non-zero error codes or streams `> lastStreamID` fail immediately.
    goawayReceived = true
    failStreamSlotWaiters(ConnectionUnusableError(message: "Connection received GOAWAY"))

    let lastStreamID =
      ((UInt32(payload[0]) << 24)
          | (UInt32(payload[1]) << 16)
          | (UInt32(payload[2]) << 8)
          | UInt32(payload[3])) & 0x7FFF_FFFF
    let errCode =
      (UInt32(payload[4]) << 24)
        | (UInt32(payload[5]) << 16)
        | (UInt32(payload[6]) << 8)
        | UInt32(payload[7])
    let debugMsg = payload.count > 8 ? String(decoding: payload[8...], as: UTF8.self) : ""
    let failCode: GRPCStatusCode = (errCode == 0xB) ? .resourceExhausted : .unavailable
    for sid in Array(streams.keys) {
      if errCode != 0 || sid > lastStreamID {
        finishStream(
          streamID: sid,
          status: GRPCStatus(code: failCode, message: "GOAWAY \(errCode) \(debugMsg)"),
          fromRemote: true
        )
      }
    }
    if streams.isEmpty {
      shutdown()
    }
  }

  private func appendHeaderFragment(_ frag: Data, to block: inout PendingHeaderBlock) -> Bool {
    let rawCap = min(configuration.maxHeaderListBytes, Int.max - 131_072) + 131_072
    if frag.count > rawCap - block.buffer.count {
      block.exceededCap = true
      block.buffer.removeAll(keepingCapacity: false)
      return false
    }
    block.buffer.append(frag)
    return true
  }

  private func abortHeaderBlockFlood(streamID: UInt32, reason: String) {
    pendingHeaders = nil
    finishStream(
      streamID: streamID,
      status: GRPCStatus(code: .resourceExhausted, message: reason),
      fromRemote: true
    )
    sendGoawayBestEffort(errorCode: 0xB, debug: "Header block limit exceeded")
    closeWithStatus(GRPCStatus(code: .unavailable, message: reason))
  }

  private func finalizeHeaderBlock(_ block: PendingHeaderBlock) {
    if block.exceededCap {
      abortHeaderBlockFlood(
        streamID: block.streamID,
        reason: "Header list exceeded maxHeaderListBytes (\(configuration.maxHeaderListBytes))"
      )
      return
    }

    let decoded: [(name: String, value: String)]
    do {
      decoded = try hpackDecoder.decodeHeaderBlock(block.buffer)
    } catch let hpackErr as HPACKError {
      let code: GRPCStatusCode
      if case .headerListTooLarge = hpackErr { code = .resourceExhausted } else { code = .internal }
      finishStream(
        streamID: block.streamID,
        status: GRPCStatus(code: code, message: "\(hpackErr)"),
        fromRemote: true
      )
      sendGoawayBestEffort(errorCode: 0x9, debug: "HPACK decode error")
      closeWithStatus(GRPCStatus(code: .unavailable, message: "HPACK decode error: \(hpackErr)"))
      return
    } catch {
      finishStream(
        streamID: block.streamID,
        status: GRPCStatus(code: .internal, message: "\(error)"),
        fromRemote: true
      )
      sendGoawayBestEffort(errorCode: 0x9, debug: "Header decode error")
      closeWithStatus(GRPCStatus(code: .unavailable, message: "Header decode error: \(error)"))
      return
    }

    guard var st = streams[block.streamID], !st.finished else { return }
    let isInitial = !st.receivedInitialHeaders

    let validatedStatus: Int?
    do {
      validatedStatus = try HTTP2FrameCodec.validateInboundHeaders(
        decoded,
        isInitialHeaders: isInitial,
        endStream: block.endStream
      )
    } catch {
      if !block.endStream {
        enqueueControlFrame(
          HTTP2FrameCodec.encodeRstStream(streamID: block.streamID, errorCode: 0x1)
        )
      }
      finishStream(
        streamID: block.streamID,
        status: GRPCStatus(code: .internal, message: "\(error)"),
        fromRemote: true
      )
      return
    }

    let metadata = GRPCMetadata(decoded)
    if isInitial {
      applyInitialResponseHeaders(
        block: block,
        state: &st,
        httpCode: validatedStatus ?? 0,
        metadata: metadata
      )
    } else {
      finishStreamWithTrailers(streamID: block.streamID, state: st, metadata: metadata)
    }
  }

  private func applyInitialResponseHeaders(block: PendingHeaderBlock,
                                           state st: inout StreamState,
                                           httpCode: Int,
                                           metadata: GRPCMetadata) {
    if (100 ... 199).contains(httpCode) {
      st.interimHeaderCount += 1
      if block.endStream || st.interimHeaderCount > Self.maxInterimHeaderBlocks {
        if !block.endStream {
          enqueueControlFrame(
            HTTP2FrameCodec.encodeRstStream(streamID: block.streamID, errorCode: 0x1)
          )
        }
        finishStream(
          streamID: block.streamID,
          status: GRPCStatus(code: .internal, message: "Invalid interim HTTP \(httpCode) headers"),
          fromRemote: true
        )
        return
      }
      streams[block.streamID] = st
      return
    }

    st.receivedInitialHeaders = true
    st.httpStatus = httpCode
    st.grpcEncoding = metadata.firstValue(for: "grpc-encoding").map {
      GRPCMetadata.Entry.asciiLowercased($0)
    }

    if httpCode == 200,
       !HTTP2FrameCodec.isValidGRPCContentType(metadata.firstValue(for: "content-type")) {
      let ct = metadata.firstValue(for: "content-type") ?? "<missing>"
      if !block.endStream {
        enqueueControlFrame(
          HTTP2FrameCodec.encodeRstStream(streamID: block.streamID, errorCode: 0x8)
        )
      }
      finishStream(
        streamID: block.streamID,
        status: GRPCStatus(
          code: .unknown,
          message: "Invalid gRPC content-type '\(ct)'",
          trailers: metadata
        ),
        fromRemote: true
      )
      return
    }

    st.continuation.yield(.initialHeaders(metadata))
    streams[block.streamID] = st

    if block.endStream {
      finishStreamWithTrailers(streamID: block.streamID, state: st, metadata: metadata)
    }
  }
}
