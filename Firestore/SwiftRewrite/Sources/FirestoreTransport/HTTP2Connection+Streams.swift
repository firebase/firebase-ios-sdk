// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/grpc_stream.{h,cc} (via gRPC C core HTTP/2 chttp2)
//   Android: firebase-firestore/.../remote/FirestoreChannel.java (via gRPC-Java OkHttp)
//   Web:     packages/firestore/src/platform/browser/webchannel_connection.ts
// Swift divergence: outbound stream lifecycle, contiguous `HEADERS`+`CONTINUATION` framing,
// per-stream FIFO write serialization, flow-control waiters, and concurrent-stream gating on
// `HTTP2Connection`.

import Foundation

extension HTTP2Connection {
  // MARK: - Stream Open, Serialized Writes & Cancellation

  func openStream(path: String,
                  metadata: GRPCMetadata,
                  initialPayload: Data?,
                  endStreamAfterInitial: Bool) async throws -> HTTP2StreamHandle {
    let encodedHeaders = try validateAndPrepareOutboundHeaders(path: path, metadata: metadata)
    let framedInitial: Data?
    if let initialPayload {
      try validateOutboundPayloadSize(initialPayload)
      framedInitial = try GRPCFraming.encode(initialPayload)
    } else {
      framedInitial = nil
    }

    try await acquireStreamSlot()
    var slotReserved = true
    defer {
      if slotReserved {
        releaseReservedStreamSlot()
      }
    }
    guard isUsable else {
      throw ConnectionUnusableError(message: "Connection is closed or draining")
    }

    let tableUpdate = pendingHeaderTableSizeUpdate
    let headerBlock = try HPACKEncoder.encode(
      encodedHeaders,
      dynamicTableSizeUpdate: tableUpdate
    )
    if tableUpdate != nil {
      pendingHeaderTableSizeUpdate = nil
    }

    let sid = allocateStreamID()
    let (incoming, capturedCont) = AsyncStream<TransportEvent>.makeStream()
    capturedCont.onTermination = { [weak self] termination in
      if case .cancelled = termination {
        Task { [weak self] in
          await self?.cancelStream(streamID: sid)
        }
      }
    }
    streams[sid] = StreamState(
      streamID: sid,
      continuation: capturedCont,
      sendWindow: peerInitialWindowSize,
      localHalfClosed: endStreamAfterInitial,
      isWriting: true
    )
    reservedStreamSlots -= 1
    slotReserved = false
    openingStreamIDs.insert(sid)
    defer {
      openingStreamIDs.remove(sid)
      openingStreamsFinishedRemotely.remove(sid)
      releaseWriteTurn(streamID: sid)
    }

    var headersTransmitted = false
    do {
      try await transmitInitialFrames(
        streamID: sid,
        headerBlock: headerBlock,
        framedInitial: framedInitial,
        endStreamAfterInitial: endStreamAfterInitial,
        headersTransmitted: &headersTransmitted
      )
    } catch {
      if openingStreamsFinishedRemotely.contains(sid) {
        return HTTP2StreamHandle(streamID: sid, connection: self, incoming: incoming)
      }
      if let removed = streams.removeValue(forKey: sid) {
        failWindowWaiters(for: sid, error: error)
        failWriteWaiters(removed.writeWaiters, error: error)
        removed.continuation.finish()
        wakeNextStreamSlotWaiterIfAvailable()
        if headersTransmitted, !isClosed {
          enqueueControlFrame(HTTP2FrameCodec.encodeRstStream(streamID: sid, errorCode: 0x8))
        }
        if goawayReceived || streamIDsExhausted, streams.isEmpty {
          shutdown()
        }
      }
      throw error
    }

    return HTTP2StreamHandle(streamID: sid, connection: self, incoming: incoming)
  }

  private func validateAndPrepareOutboundHeaders(path: String,
                                                 metadata: GRPCMetadata) throws -> [(
    name: String,
    value: String
  )] {
    guard !path.isEmpty, path.first == "/",
          HTTP2FrameCodec.isValidHTTP2FieldValue(path, rejectControlChars: true),
          !path.utf8.contains(0x20), !path.utf8.contains(0x09)
    else {
      throw TransportError.protocolViolation("Invalid outbound gRPC :path '\(path)'")
    }

    let authority = Self.formattedAuthority(
      bareHost: bareHost,
      port: configuration.port,
      useTLS: configuration.useTLS
    )
    var headers: [(name: String, value: String)] = [
      (":method", "POST"),
      (":scheme", configuration.useTLS ? "https" : "http"),
      (":path", path),
      (":authority", authority),
      ("content-type", "application/grpc"),
      ("te", "trailers"),
      ("grpc-accept-encoding", "gzip"),
    ]
    for entry in metadata.entries {
      guard !entry.name.hasPrefix(":") else {
        throw TransportError.protocolViolation(
          "Caller metadata must not contain pseudo-header '\(entry.name)'"
        )
      }
      guard HTTP2FrameCodec.isValidHTTP2FieldName(entry.name) else {
        throw TransportError.protocolViolation("Invalid outbound header name '\(entry.name)'")
      }
      guard !HTTP2FrameCodec.isForbiddenConnectionHeader(entry.name) else {
        throw TransportError.protocolViolation(
          "Forbidden HTTP/2 connection-specific header '\(entry.name)'"
        )
      }
      guard entry.name != "te" || entry.value == "trailers" else {
        throw TransportError.protocolViolation("Invalid outbound 'te' header value")
      }
      guard HTTP2FrameCodec.isValidHTTP2FieldValue(entry.value, rejectControlChars: true) else {
        throw TransportError.protocolViolation(
          "Invalid outbound header value for '\(entry.name)'"
        )
      }
      headers.append((entry.name, entry.value))
    }
    return headers
  }

  private func validateOutboundPayloadSize(_ payload: Data) throws {
    if payload.count > configuration.maxOutboundMessageBytes {
      throw TransportError.messageTooLarge(
        size: payload.count,
        limit: configuration.maxOutboundMessageBytes
      )
    }
  }

  private func allocateStreamID() -> UInt32 {
    let sid = nextStreamID
    if sid >= 0x7FFF_FFFE {
      streamIDsExhausted = true
      failStreamSlotWaiters(ConnectionUnusableError(message: "HTTP/2 stream IDs exhausted"))
    } else {
      nextStreamID = sid + 2
    }
    return sid
  }

  private func transmitInitialFrames(streamID sid: UInt32,
                                     headerBlock: Data,
                                     framedInitial: Data?,
                                     endStreamAfterInitial: Bool,
                                     headersTransmitted: inout Bool) async throws {
    if let framed = framedInitial {
      let maxHeaderChunk = max(16384, peerMaxFrameSize)
      let availWindow = min(connSendWindow, streams[sid]?.sendWindow ?? 0)
      if headerBlock.count <= maxHeaderChunk, framed.count <= min(peerMaxFrameSize, availWindow) {
        connSendWindow -= framed.count
        streams[sid]?.sendWindow -= framed.count
        let headerFrame = HTTP2FrameCodec.encodeFrame(
          type: .headers,
          flags: H2Flag.endHeaders,
          streamID: sid,
          payload: headerBlock
        )
        let dataFlags: UInt8 = endStreamAfterInitial ? H2Flag.endStream : 0
        let dataFrame = HTTP2FrameCodec.encodeFrame(
          type: .data,
          flags: dataFlags,
          streamID: sid,
          payload: framed
        )
        var combined = Data(capacity: headerFrame.count + dataFrame.count)
        combined.append(headerFrame)
        combined.append(dataFrame)
        try await rawSend(combined)
        headersTransmitted = true
      } else {
        try await sendHeaderBlock(streamID: sid, block: headerBlock, endStream: false)
        headersTransmitted = true
        try await sendData(
          streamID: sid,
          data: framed,
          endStream: endStreamAfterInitial,
          resetStreamOnPartialFailure: false
        )
      }
    } else {
      try await sendHeaderBlock(streamID: sid, block: headerBlock, endStream: endStreamAfterInitial)
      headersTransmitted = true
    }
  }

  func sendMessage(streamID: UInt32, payload: Data, endStream: Bool) async throws {
    try validateOutboundPayloadSize(payload)
    let framed = try GRPCFraming.encode(payload)
    try await acquireWriteTurn(streamID: streamID)
    defer { releaseWriteTurn(streamID: streamID) }

    guard !isClosed, let st = streams[streamID], !st.finished else {
      throw TransportError.connectionClosed("Stream closed while sending DATA")
    }
    guard !st.localHalfClosed else {
      throw TransportError.protocolViolation("Cannot send DATA after halfClose")
    }
    try await sendData(
      streamID: streamID,
      data: framed,
      endStream: endStream,
      resetStreamOnPartialFailure: true
    )
  }

  func halfClose(streamID: UInt32) async throws {
    guard !isClosed, streams[streamID] != nil else { return }
    try await acquireWriteTurn(streamID: streamID)
    defer { releaseWriteTurn(streamID: streamID) }

    guard !isClosed, let st = streams[streamID], !st.finished, !st.localHalfClosed else {
      return
    }
    streams[streamID]?.localHalfClosed = true
    let frame = HTTP2FrameCodec.encodeFrame(
      type: .data,
      flags: H2Flag.endStream,
      streamID: streamID,
      payload: Data()
    )
    try await rawSend(frame)
  }

  func cancelStream(streamID: UInt32) async {
    performCancelStream(streamID: streamID)
  }

  private func performCancelStream(streamID: UInt32) {
    guard let st = streams.removeValue(forKey: streamID) else { return }
    let cancelErr = TransportError.connectionClosed("Stream cancelled")
    failWindowWaiters(for: streamID, error: cancelErr)
    failWriteWaiters(st.writeWaiters, error: cancelErr)
    wakeNextStreamSlotWaiterIfAvailable()
    if !st.finished {
      st.continuation.yield(.closed(GRPCStatus(code: .cancelled, message: "Cancelled")))
      st.continuation.finish()
    }
    if !isClosed {
      enqueueControlFrame(HTTP2FrameCodec.encodeRstStream(streamID: streamID, errorCode: 0x8))
    }
    if goawayReceived || streamIDsExhausted, streams.isEmpty {
      shutdown()
    }
  }

  // MARK: - Per-Stream Write Serialization & Stream-Slot Gating

  private func acquireWriteTurn(streamID: UInt32) async throws {
    try Task.checkCancellation()
    guard !isClosed, let st = streams[streamID], !st.finished else {
      throw TransportError.connectionClosed("Stream closed")
    }
    if !st.isWriting {
      streams[streamID]?.isWriting = true
      return
    }
    let waiterID = nextWaiterID
    nextWaiterID &+= 1
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
        if Task.isCancelled {
          cont.resume(throwing: CancellationError())
          return
        }
        guard !isClosed, let cur = streams[streamID], !cur.finished else {
          cont.resume(throwing: TransportError.connectionClosed("Stream closed"))
          return
        }
        if !cur.isWriting {
          streams[streamID]?.isWriting = true
          cont.resume()
          return
        }
        streams[streamID]?.writeWaiters.append(WriteWaiter(id: waiterID, continuation: cont))
      }
    } onCancel: {
      Task { [weak self] in
        await self?.cancelWriteWaiter(streamID: streamID, id: waiterID)
      }
    }
    // Returning normally means we own the write turn handed off directly by `releaseWriteTurn`.
    // If cancelled while waiting to re-enter the actor, pass the turn onward before throwing.
    if Task.isCancelled {
      releaseWriteTurn(streamID: streamID)
      throw CancellationError()
    }
  }

  private func releaseWriteTurn(streamID: UInt32) {
    guard var st = streams[streamID] else { return }
    if st.writeWaiters.isEmpty {
      st.isWriting = false
      streams[streamID] = st
      return
    }
    // Keep `isWriting = true` across handoff so newly arriving writers cannot barge ahead of the
    // queued FIFO waiter before it resumes on the actor.
    let next = st.writeWaiters.removeFirst()
    st.isWriting = true
    streams[streamID] = st
    next.continuation.resume()
  }

  private func cancelWriteWaiter(streamID: UInt32, id: UInt64) {
    guard var st = streams[streamID],
          let idx = st.writeWaiters.firstIndex(where: { $0.id == id })
    else {
      return
    }
    let waiter = st.writeWaiters.remove(at: idx)
    streams[streamID] = st
    waiter.continuation.resume(throwing: CancellationError())
  }

  func failWriteWaiters(_ waiters: [WriteWaiter], error: any Error) {
    for w in waiters {
      w.continuation.resume(throwing: error)
    }
  }

  private func acquireStreamSlot() async throws {
    try Task.checkCancellation()
    while true {
      guard isUsable else {
        throw ConnectionUnusableError(message: "Connection is closed or draining")
      }
      if streams.count + reservedStreamSlots < peerMaxConcurrentStreams {
        reservedStreamSlots += 1
        return
      }
      let waiterID = nextWaiterID
      nextWaiterID &+= 1
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
          if Task.isCancelled {
            cont.resume(throwing: CancellationError())
            return
          }
          guard isUsable else {
            cont.resume(
              throwing: ConnectionUnusableError(message: "Connection is closed or draining")
            )
            return
          }
          if streams.count + reservedStreamSlots < peerMaxConcurrentStreams {
            reservedStreamSlots += 1
            cont.resume()
            return
          }
          streamSlotWaiters.append(StreamSlotWaiter(id: waiterID, continuation: cont))
        }
      } onCancel: {
        Task { [weak self] in
          await self?.cancelStreamSlotWaiter(id: waiterID)
        }
      }
      // Returning normally means one stream slot was reserved for this task. Release and pass it
      // onward if the task was cancelled, the connection drained, or the peer shrank the limit.
      if Task.isCancelled {
        releaseReservedStreamSlot()
        throw CancellationError()
      }
      guard isUsable else {
        releaseReservedStreamSlot()
        throw ConnectionUnusableError(message: "Connection is closed or draining")
      }
      if streams.count + reservedStreamSlots <= peerMaxConcurrentStreams {
        return
      }
      releaseReservedStreamSlot()
    }
  }

  private func releaseReservedStreamSlot() {
    if reservedStreamSlots > 0 {
      reservedStreamSlots -= 1
    }
    wakeNextStreamSlotWaiterIfAvailable()
  }

  private func cancelStreamSlotWaiter(id: UInt64) {
    guard let idx = streamSlotWaiters.firstIndex(where: { $0.id == id }) else { return }
    let waiter = streamSlotWaiters.remove(at: idx)
    waiter.continuation.resume(throwing: CancellationError())
  }

  func wakeNextStreamSlotWaiterIfAvailable() {
    while isUsable,
          streams.count + reservedStreamSlots < peerMaxConcurrentStreams,
          !streamSlotWaiters.isEmpty {
      reservedStreamSlots += 1
      let waiter = streamSlotWaiters.removeFirst()
      waiter.continuation.resume()
    }
  }

  func failStreamSlotWaiters(_ error: any Error) {
    guard !streamSlotWaiters.isEmpty else { return }
    let waiters = streamSlotWaiters
    streamSlotWaiters.removeAll()
    for w in waiters {
      w.continuation.resume(throwing: error)
    }
  }

  // MARK: - Outbound Frame & Flow-Control Pacing

  /// Assembles the full `HEADERS` + `CONTINUATION*` sequence into one contiguous `Data` buffer so
  /// no other frame can interleave before `END_HEADERS` (RFC 9113 §6.2 / §6.10).
  private func sendHeaderBlock(streamID: UInt32, block: Data, endStream: Bool) async throws {
    let maxChunk = max(16384, peerMaxFrameSize)
    var combined = Data(capacity: block.count + 9 * max(1, (block.count / maxChunk) + 1))
    var offset = block.startIndex
    var first = true
    while offset < block.endIndex || first {
      let remaining = block.distance(from: offset, to: block.endIndex)
      let chunkLen = min(remaining, maxChunk)
      let end = block.index(offset, offsetBy: chunkLen)
      let chunk = block[offset ..< end]
      let isLast = (end == block.endIndex)
      var flags: UInt8 = isLast ? H2Flag.endHeaders : 0
      if first, endStream { flags |= H2Flag.endStream }
      let frameType: H2FrameType = first ? .headers : .continuation
      combined.append(
        HTTP2FrameCodec.encodeFrame(
          type: frameType,
          flags: flags,
          streamID: streamID,
          payload: Data(chunk)
        )
      )
      first = false
      offset = end
    }
    try await rawSend(combined)
  }

  private func sendData(streamID: UInt32,
                        data: Data,
                        endStream: Bool,
                        resetStreamOnPartialFailure: Bool) async throws {
    var offset = data.startIndex
    do {
      while offset < data.endIndex {
        try Task.checkCancellation()
        guard !isClosed, let st = streams[streamID], !st.finished else {
          throw TransportError.connectionClosed("Stream closed while sending DATA")
        }
        // FLOW CONTROL INVARIANT: Both connection and stream send windows must be positive before
        // emitting a DATA frame; decrement both synchronously before `await rawSend` so reentrant
        // writers cannot oversubscribe the peer's advertised flow-control window.
        let availWindow = min(connSendWindow, st.sendWindow)
        if availWindow <= 0 {
          try await waitForSendWindow(streamID: streamID)
          continue
        }
        let remaining = data.distance(from: offset, to: data.endIndex)
        let chunkSize = min(remaining, min(peerMaxFrameSize, availWindow))
        let nextOffset = data.index(offset, offsetBy: chunkSize)
        let isLast = (nextOffset == data.endIndex)
        connSendWindow -= chunkSize
        streams[streamID]?.sendWindow -= chunkSize
        if isLast, endStream {
          streams[streamID]?.localHalfClosed = true
        }
        let flags: UInt8 = (isLast && endStream) ? H2Flag.endStream : 0
        let frame = HTTP2FrameCodec.encodeFrame(
          type: .data,
          flags: flags,
          streamID: streamID,
          payload: Data(data[offset ..< nextOffset])
        )
        try await rawSend(frame)
        offset = nextOffset
      }
    } catch {
      // Once any bytes of a length-prefixed gRPC frame have been emitted on a bidi stream, abort
      // the stream with RST_STREAM(CANCEL) so later sends cannot corrupt the peer's byte stream.
      if resetStreamOnPartialFailure, offset > data.startIndex {
        performCancelStream(streamID: streamID)
      }
      throw error
    }
  }

  private func waitForSendWindow(streamID: UInt32) async throws {
    let waiterID = nextWaiterID
    nextWaiterID &+= 1
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
        if Task.isCancelled {
          cont.resume(throwing: CancellationError())
          return
        }
        guard !isClosed, let st = streams[streamID], !st.finished else {
          cont.resume(throwing: TransportError.connectionClosed("Stream closed while sending DATA"))
          return
        }
        if min(connSendWindow, st.sendWindow) > 0 {
          cont.resume()
          return
        }
        windowWaiters.append(WindowWaiter(id: waiterID, streamID: streamID, continuation: cont))
      }
    } onCancel: {
      Task { [weak self] in
        await self?.cancelWindowWaiter(id: waiterID)
      }
    }
  }

  private func cancelWindowWaiter(id: UInt64) {
    guard let idx = windowWaiters.firstIndex(where: { $0.id == id }) else { return }
    let waiter = windowWaiters.remove(at: idx)
    waiter.continuation.resume(throwing: CancellationError())
  }

  func resumeWindowWaiters(for streamID: UInt32? = nil) {
    guard !windowWaiters.isEmpty else { return }
    if let streamID {
      var remaining: [WindowWaiter] = []
      var ready: [WindowWaiter] = []
      for w in windowWaiters {
        if w.streamID == streamID {
          ready.append(w)
        } else {
          remaining.append(w)
        }
      }
      windowWaiters = remaining
      for w in ready {
        w.continuation.resume()
      }
    } else {
      let waiters = windowWaiters
      windowWaiters.removeAll()
      for w in waiters {
        w.continuation.resume()
      }
    }
  }

  func failWindowWaiters(for streamID: UInt32, error: any Error) {
    guard !windowWaiters.isEmpty else { return }
    var remaining: [WindowWaiter] = []
    var matching: [WindowWaiter] = []
    for w in windowWaiters {
      if w.streamID == streamID {
        matching.append(w)
      } else {
        remaining.append(w)
      }
    }
    windowWaiters = remaining
    for w in matching {
      w.continuation.resume(throwing: error)
    }
  }

  func failAllWaiters(_ error: any Error) {
    if let cont = connectContinuation {
      connectContinuation = nil
      cont.resume(throwing: error)
    }
    if !windowWaiters.isEmpty {
      let waiters = windowWaiters
      windowWaiters.removeAll()
      for w in waiters {
        w.continuation.resume(throwing: error)
      }
    }
    if !streamSlotWaiters.isEmpty {
      let waiters = streamSlotWaiters
      streamSlotWaiters.removeAll()
      for w in waiters {
        w.continuation.resume(throwing: error)
      }
    }
    if !pingWaiters.isEmpty {
      let pings = pingWaiters
      pingWaiters.removeAll()
      for (_, entry) in pings {
        entry.timeoutTask.cancel()
        entry.continuation.resume(throwing: error)
      }
    }
  }

  func finishStreamWithTrailers(streamID: UInt32,
                                state: StreamState,
                                metadata: GRPCMetadata) {
    var status = HTTP2FrameCodec.extractGRPCStatus(from: metadata, httpStatus: state.httpStatus)
    if status.isOK, state.frameBuffer.unreadByteCount > 0 {
      status = GRPCStatus(
        code: .internal,
        message: "Truncated gRPC message (\(state.frameBuffer.unreadByteCount) trailing unread bytes)",
        trailers: metadata
      )
    }
    finishStream(streamID: streamID, status: status, fromRemote: true)
  }

  func finishStream(streamID: UInt32, status: GRPCStatus, fromRemote: Bool) {
    guard var st = streams.removeValue(forKey: streamID) else { return }
    if fromRemote, openingStreamIDs.contains(streamID) {
      openingStreamsFinishedRemotely.insert(streamID)
    }
    let closedErr = TransportError.connectionClosed("Stream closed")
    failWindowWaiters(for: streamID, error: closedErr)
    failWriteWaiters(st.writeWaiters, error: closedErr)
    wakeNextStreamSlotWaiterIfAvailable()
    guard !st.finished else { return }
    st.finished = true
    st.continuation.yield(.closed(status))
    st.continuation.finish()
    if goawayReceived || streamIDsExhausted, streams.isEmpty {
      shutdown()
    }
  }

  /// Decodes and yields buffered gRPC frames; returns `true` if the stream failed and closed.
  func deliverDecodedGRPCFrames(for streamID: UInt32, remoteEndStream: Bool) -> Bool {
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

  func handleConnectionFailure(_ error: any Error) {
    guard !isClosed else { return }
    markClosed()
    cancelBackgroundTasksAndSocket()
    failAllWaiters(error)
    for sid in Array(streams.keys) {
      finishStream(
        streamID: sid,
        status: GRPCStatus(code: .unavailable, message: "\(error)"),
        fromRemote: false
      )
    }
  }
}
