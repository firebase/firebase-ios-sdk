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

    try await waitForStreamSlot()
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
    openingStreamIDs.insert(sid)
    defer {
      openingStreamIDs.remove(sid)
      openingStreamsFinishedRemotely.remove(sid)
      releaseWriteTurn(streamID: sid)
    }

    do {
      try await transmitInitialFrames(
        streamID: sid,
        headerBlock: headerBlock,
        framedInitial: framedInitial,
        endStreamAfterInitial: endStreamAfterInitial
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
    } else {
      nextStreamID = sid + 2
    }
    return sid
  }

  private func transmitInitialFrames(streamID sid: UInt32,
                                     headerBlock: Data,
                                     framedInitial: Data?,
                                     endStreamAfterInitial: Bool) async throws {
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
      } else {
        try await sendHeaderBlock(streamID: sid, block: headerBlock, endStream: false)
        try await sendData(streamID: sid, data: framed, endStream: endStreamAfterInitial)
      }
    } else {
      try await sendHeaderBlock(streamID: sid, block: headerBlock, endStream: endStreamAfterInitial)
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
    if endStream {
      streams[streamID]?.localHalfClosed = true
    }
    try await sendData(streamID: streamID, data: framed, endStream: endStream)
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
    if goawayReceived, streams.isEmpty {
      shutdown()
    }
  }

  // MARK: - Per-Stream Write Serialization & Stream-Slot Gating

  private func acquireWriteTurn(streamID: UInt32) async throws {
    try Task.checkCancellation()
    while true {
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
    }
  }

  private func releaseWriteTurn(streamID: UInt32) {
    guard var st = streams[streamID] else { return }
    st.isWriting = false
    let next = st.writeWaiters.isEmpty ? nil : st.writeWaiters.removeFirst()
    streams[streamID] = st
    next?.continuation.resume()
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

  private func waitForStreamSlot() async throws {
    try Task.checkCancellation()
    while isUsable, streams.count >= peerMaxConcurrentStreams {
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
          if streams.count < peerMaxConcurrentStreams {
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
    }
  }

  private func cancelStreamSlotWaiter(id: UInt64) {
    guard let idx = streamSlotWaiters.firstIndex(where: { $0.id == id }) else { return }
    let waiter = streamSlotWaiters.remove(at: idx)
    waiter.continuation.resume(throwing: CancellationError())
  }

  func wakeNextStreamSlotWaiterIfAvailable() {
    while isUsable, streams.count < peerMaxConcurrentStreams, !streamSlotWaiters.isEmpty {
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
    var offset = 0
    var first = true
    while offset < block.count || first {
      let end = min(block.count, offset + maxChunk)
      let chunk = block[offset ..< end]
      let isLast = (end == block.count)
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

  private func sendData(streamID: UInt32, data: Data, endStream: Bool) async throws {
    var offset = data.startIndex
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
    if goawayReceived, streams.isEmpty {
      shutdown()
    }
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
