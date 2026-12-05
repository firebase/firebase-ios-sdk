// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/grpc_stream.{h,cc} (via gRPC C core HTTP/2 chttp2)
//   Android: firebase-firestore/.../remote/FirestoreChannel.java (via gRPC-Java OkHttp)
//   Web:     packages/firestore/src/platform/browser/webchannel_connection.ts
// Swift divergence: inbound RFC 7540 / RFC 9113 HTTP/2 frame reader, flow-control window
// replenishment, HPACK header reassembly, and GOAWAY draining isolated to `HTTP2Connection`.

import Dispatch
import Foundation

extension HTTP2Connection {
  // MARK: - Inbound HTTP/2 Frame Reader Loop & Per-Frame Handlers

  func runReadLoop() async {
    do {
      while !isClosed && !Task.isCancelled {
        let headerBytes = try await readExact(9)
        let length = (Int(headerBytes[0]) << 16) | (Int(headerBytes[1]) << 8) | Int(headerBytes[2])
        let typeRaw = headerBytes[3]
        let flags = headerBytes[4]
        let streamID =
          ((UInt32(headerBytes[5]) << 24)
            | (UInt32(headerBytes[6]) << 16)
            | (UInt32(headerBytes[7]) << 8)
            | UInt32(headerBytes[8])) & 0x7FFF_FFFF

        let payload = (length > 0) ? try await readExact(length) : []
        try await handleFrame(typeRaw: typeRaw, flags: flags, streamID: streamID, payload: payload)
      }
    } catch {
      handleConnectionFailure(error)
    }
  }

  private func readExact(_ n: Int) async throws -> [UInt8] {
    while (readBuffer.count - readOffset) < n {
      guard let chunk = try await rawReceive() else {
        throw TransportError.connectionClosed("EOF from peer")
      }
      if !chunk.isEmpty {
        readBuffer.append(contentsOf: chunk)
      }
    }
    let slice = Array(readBuffer[readOffset..<(readOffset + n)])
    readOffset += n
    if readOffset == readBuffer.count {
      readBuffer.removeAll(keepingCapacity: readBuffer.capacity <= 256 * 1024)
      readOffset = 0
    } else if readOffset >= 65_536 && readOffset >= readBuffer.count / 2 {
      readBuffer.removeFirst(readOffset)
      readOffset = 0
    }
    return slice
  }

  private func handleFrame(typeRaw: UInt8, flags: UInt8, streamID: UInt32, payload: [UInt8]) async throws {
    lastInboundActivityNanos = DispatchTime.now().uptimeNanoseconds
    guard let frameType = H2FrameType(rawValue: typeRaw) else {
      return  // Ignore unknown extension frame types per RFC 7540 Section 4.1.
    }

    switch frameType {
    case .settings:
      try await handleSettingsFrame(flags: flags, payload: payload)
    case .ping:
      try await handlePingFrame(flags: flags, payload: payload)
    case .windowUpdate:
      handleWindowUpdateFrame(streamID: streamID, payload: payload)
    case .headers:
      try await handleHeadersFrame(flags: flags, streamID: streamID, payload: payload)
    case .continuation:
      try await handleContinuationFrame(flags: flags, streamID: streamID, payload: payload)
    case .data:
      try await handleDataFrame(flags: flags, streamID: streamID, payload: payload)
    case .rstStream:
      handleRstStreamFrame(streamID: streamID, payload: payload)
    case .goaway:
      handleGoawayFrame(payload: payload)
    case .priority, .pushPromise:
      break
    }
  }

  private func handleSettingsFrame(flags: UInt8, payload: [UInt8]) async throws {
    guard (flags & H2Flag.ack) == 0 else { return }
    var i = 0
    while i + 6 <= payload.count {
      let id = (UInt16(payload[i]) << 8) | UInt16(payload[i + 1])
      let val =
        (UInt32(payload[i + 2]) << 24)
        | (UInt32(payload[i + 3]) << 16)
        | (UInt32(payload[i + 4]) << 8)
        | UInt32(payload[i + 5])
      if id == 0x4 {  // INITIAL_WINDOW_SIZE (RFC 7540 Section 6.9.2 delta adjustment)
        let newInit = Int(val)
        let delta = newInit - peerInitialWindowSize
        peerInitialWindowSize = newInit
        for sid in streams.keys {
          streams[sid]?.sendWindow += delta
        }
        resumeWindowWaiters()
      } else if id == 0x5 {  // MAX_FRAME_SIZE
        peerMaxFrameSize = max(16_384, Int(val))
      }
      i += 6
    }
    try await rawSend(HTTP2FrameCodec.encodeFrame(type: .settings, flags: H2Flag.ack, streamID: 0, payload: Data()))
  }

  private func handlePingFrame(flags: UInt8, payload: [UInt8]) async throws {
    if (flags & H2Flag.ack) == 0 {
      try await rawSend(HTTP2FrameCodec.encodeFrame(type: .ping, flags: H2Flag.ack, streamID: 0, payload: Data(payload)))
    } else if payload.count == 8 {
      var token: UInt64 = 0
      for b in payload {
        token = (token << 8) | UInt64(b)
      }
      if let entry = pingWaiters.removeValue(forKey: token) {
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        let rtt = nowNanos >= entry.sentAtNanos ? Double(nowNanos - entry.sentAtNanos) / 1e9 : 0.0
        entry.cont.resume(returning: rtt)
      }
    }
  }

  private func handleWindowUpdateFrame(streamID: UInt32, payload: [UInt8]) {
    guard payload.count == 4 else { return }
    let inc = Int(
      ((UInt32(payload[0]) << 24)
        | (UInt32(payload[1]) << 16)
        | (UInt32(payload[2]) << 8)
        | UInt32(payload[3])) & 0x7FFF_FFFF
    )
    if streamID == 0 {
      connSendWindow += inc
    } else {
      streams[streamID]?.sendWindow += inc
    }
    resumeWindowWaiters()
  }

  private func handleHeadersFrame(flags: UInt8, streamID: UInt32, payload: [UInt8]) async throws {
    var start = 0
    var end = payload.count
    if (flags & H2Flag.padded) != 0 {
      guard !payload.isEmpty else { throw TransportError.protocolViolation("Empty PADDED HEADERS") }
      start += 1
      end -= Int(payload[0])
    }
    if (flags & H2Flag.priority) != 0 {
      start += 5
    }
    guard start <= end else { throw TransportError.protocolViolation("Invalid HEADERS padding") }
    let frag = Data(payload[start..<end])
    let endStream = (flags & H2Flag.endStream) != 0
    var block = PendingHeaderBlock(streamID: streamID, endStream: endStream, buffer: Data())
    appendHeaderFragment(frag, to: &block)
    if (flags & H2Flag.endHeaders) != 0 {
      try await finalizeHeaderBlock(block)
    } else {
      pendingHeaders = block
    }
  }

  private func handleContinuationFrame(flags: UInt8, streamID: UInt32, payload: [UInt8]) async throws {
    guard var block = pendingHeaders, block.streamID == streamID else {
      throw TransportError.protocolViolation("Unexpected CONTINUATION frame")
    }
    appendHeaderFragment(Data(payload), to: &block)
    if (flags & H2Flag.endHeaders) != 0 {
      pendingHeaders = nil
      try await finalizeHeaderBlock(block)
    } else {
      pendingHeaders = block
    }
  }

  private func handleDataFrame(flags: UInt8, streamID: UInt32, payload: [UInt8]) async throws {
    let rawLen = payload.count
    var start = 0
    var end = payload.count
    if (flags & H2Flag.padded) != 0 {
      guard !payload.isEmpty else { throw TransportError.protocolViolation("Empty PADDED DATA") }
      start += 1
      end -= Int(payload[0])
    }
    guard start <= end else { throw TransportError.protocolViolation("Invalid DATA padding") }

    // Replenish connection + stream flow control windows once 32 KiB is consumed.
    if rawLen > 0 {
      connUnackedRecvBytes += rawLen
      if connUnackedRecvBytes >= 32_768 {
        let inc = connUnackedRecvBytes
        connUnackedRecvBytes = 0
        try await rawSend(HTTP2FrameCodec.encodeWindowUpdate(streamID: 0, increment: inc))
      }
      if streams[streamID] != nil {
        streams[streamID]?.unackedRecvBytes += rawLen
        if let unacked = streams[streamID]?.unackedRecvBytes, unacked >= 32_768 {
          streams[streamID]?.unackedRecvBytes = 0
          try await rawSend(HTTP2FrameCodec.encodeWindowUpdate(streamID: streamID, increment: unacked))
        }
      }
    }

    guard streams[streamID] != nil else { return }
    if start < end {
      streams[streamID]?.frameBuffer.append(Data(payload[start..<end]))
      if try deliverDecodedGRPCFrames(for: streamID) {
        return
      }
    }
    if (flags & H2Flag.endStream) != 0, let st = streams[streamID], !st.finished {
      // INVARIANT: Per gRPC-over-HTTP/2 spec, DATA(END_STREAM) without trailing HEADERS carrying
      // `grpc-status` is a protocol failure (never `.ok`, even when HTTP status was 200).
      let code: GRPCStatusCode = st.httpStatus == 200 ? .internal : HTTP2FrameCodec.grpcCodeFromHTTPStatus(st.httpStatus)
      let msg = st.httpStatus == 200 ? "Missing grpc-status trailer on DATA(END_STREAM)" : "HTTP \(st.httpStatus)"
      finishStream(streamID: streamID, status: GRPCStatus(code: code, message: msg))
    }
  }

  /// Decodes and yields buffered gRPC frames; returns `true` if the stream failed and closed.
  private func deliverDecodedGRPCFrames(for streamID: UInt32) throws -> Bool {
    while let decoded = try streams[streamID]?.frameBuffer.decodeNext(
      maxMessageBytes: configuration.maxInboundMessageBytes
    ) {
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
            finishStream(streamID: streamID, status: status)
            return true
          }
        } else if let enc, !enc.isEmpty, enc != "identity" {
          finishStream(
            streamID: streamID,
            status: GRPCStatus(code: .unimplemented, message: "Unsupported grpc-encoding '\(enc)'")
          )
          return true
        } else {
          finishStream(
            streamID: streamID,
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
    return false
  }

  private func handleRstStreamFrame(streamID: UInt32, payload: [UInt8]) {
    guard payload.count == 4 else { return }
    let errCode =
      (UInt32(payload[0]) << 24)
      | (UInt32(payload[1]) << 16)
      | (UInt32(payload[2]) << 8)
      | UInt32(payload[3])
    let code: GRPCStatusCode
    switch errCode {
    case 0x8: code = .cancelled
    case 0xb: code = .resourceExhausted
    case 0x7: code = .unavailable  // REFUSED_STREAM
    default: code = .internal
    }
    finishStream(streamID: streamID, status: GRPCStatus(code: code, message: "RST_STREAM \(errCode)"))
  }

  private func handleGoawayFrame(payload: [UInt8]) {
    // GOAWAY DRAINING INVARIANT: Once GOAWAY arrives, mark `goawayReceived = true` so `isUsable`
    // rejects new streams. Graceful NO_ERROR (0) preserves in-flight streams `<= lastStreamID`
    // until they finish; non-zero error codes or streams `> lastStreamID` fail immediately.
    goawayReceived = true
    guard payload.count >= 8 else { return }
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
    let failCode: GRPCStatusCode = (errCode == 0xb) ? .resourceExhausted : .unavailable
    for sid in Array(streams.keys) {
      if errCode != 0 || sid > lastStreamID {
        finishStream(
          streamID: sid,
          status: GRPCStatus(code: failCode, message: "GOAWAY \(errCode) \(debugMsg)")
        )
      }
    }
    if streams.isEmpty {
      shutdown()
    }
  }

  private func appendHeaderFragment(_ frag: Data, to block: inout PendingHeaderBlock) {
    let rawCap = configuration.maxHeaderListBytes + 131_072
    if block.buffer.count + frag.count > rawCap {
      block.exceededCap = true
      block.buffer.removeAll(keepingCapacity: false)
    } else if !block.exceededCap {
      block.buffer.append(frag)
    }
  }

  private func finalizeHeaderBlock(_ block: PendingHeaderBlock) async throws {
    if block.exceededCap {
      finishStream(
        streamID: block.streamID,
        status: GRPCStatus(
          code: .resourceExhausted,
          message: "Header list exceeded maxHeaderListBytes (\(configuration.maxHeaderListBytes))"
        )
      )
      // HPACK dynamic table state is unsynchronized after dropping a header block; close connection.
      shutdown()
      return
    }
    let decoded: [(name: String, value: String)]
    do {
      decoded = try hpackDecoder.decodeHeaderBlock(block.buffer)
    } catch let hpackErr as HPACKError {
      let code: GRPCStatusCode
      if case .headerListTooLarge = hpackErr { code = .resourceExhausted } else { code = .internal }
      finishStream(streamID: block.streamID, status: GRPCStatus(code: code, message: "\(hpackErr)"))
      shutdown()
      return
    }

    guard var st = streams[block.streamID], !st.finished else { return }
    let metadata = GRPCMetadata(decoded)

    if !st.receivedInitialHeaders {
      st.receivedInitialHeaders = true
      if let statusStr = metadata.firstValue(for: ":status"), let httpCode = Int(statusStr) {
        st.httpStatus = httpCode
      }
      st.grpcEncoding = metadata.firstValue(for: "grpc-encoding")?.lowercased()
      st.continuation.yield(.initialHeaders(metadata))
      streams[block.streamID] = st

      if block.endStream {
        let status = HTTP2FrameCodec.extractGRPCStatus(from: metadata, httpStatus: st.httpStatus)
        finishStream(streamID: block.streamID, status: status)
      }
    } else {
      let status = HTTP2FrameCodec.extractGRPCStatus(from: metadata, httpStatus: st.httpStatus)
      finishStream(streamID: block.streamID, status: status)
    }
  }

  func finishStream(streamID: UInt32, status: GRPCStatus) {
    guard var st = streams.removeValue(forKey: streamID) else { return }
    guard !st.finished else { return }
    st.finished = true
    st.continuation.yield(.closed(status))
    st.continuation.finish()
    if goawayReceived && streams.isEmpty {
      shutdown()
    }
  }

  func handleConnectionFailure(_ error: any Error) {
    guard !isClosed else { return }
    isClosed = true
    keepaliveTask?.cancel()
    keepaliveTask = nil
    nwConnection.cancel()
    failAllWaiters(error)
    for sid in Array(streams.keys) {
      finishStream(streamID: sid, status: GRPCStatus(code: .unavailable, message: "\(error)"))
    }
  }
}
