// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/grpc_connection.{h,cc}, grpc_stream.{h,cc}
//   Android: firebase-firestore/.../remote/GrpcCallProvider.java
//   Web:     packages/firestore/src/platform/browser/webchannel_connection.ts
// Swift divergence: native Swift 6 `actor HTTP2Connection` directly over Apple `Network.framework`
// (`NWConnection`, TLS 1.2+/1.3 with ALPN `h2`, strict offline `SecTrust` evaluation, and RFC 7540
// flow control + GOAWAY draining) with zero third-party transport dependencies.

import Dispatch
import Foundation
import Network
import Security

/// Sendable stream handle returned by `NWConnectionHTTP2Transport`.
final class HTTP2StreamHandle: TransportBidiStream, TransportServerStream, Sendable {
  let streamID: UInt32
  private let connection: HTTP2Connection
  let incoming: AsyncStream<TransportEvent>

  init(streamID: UInt32, connection: HTTP2Connection, incoming: AsyncStream<TransportEvent>) {
    self.streamID = streamID
    self.connection = connection
    self.incoming = incoming
  }

  func send(_ payload: Data) async throws {
    try await connection.sendMessage(streamID: streamID, payload: payload, endStream: false)
  }

  func halfClose() async {
    try? await connection.halfClose(streamID: streamID)
  }

  func cancel() async {
    await connection.cancelStream(streamID: streamID)
  }
}

/// Minimal client-only HTTP/2 connection over Apple `NWConnection` (TLS 1.3 ALPN `h2` or `h2c`).
actor HTTP2Connection {
  struct StreamState {
    let streamID: UInt32
    let continuation: AsyncStream<TransportEvent>.Continuation
    var frameBuffer: GRPCFrameBuffer = GRPCFrameBuffer()
    var sendWindow: Int
    var unackedRecvBytes: Int = 0
    var receivedInitialHeaders: Bool = false
    var grpcEncoding: String? = nil
    var httpStatus: Int = 200
    var finished: Bool = false
  }

  struct PendingHeaderBlock {
    let streamID: UInt32
    let endStream: Bool
    var buffer: Data
    var exceededCap: Bool = false
  }

  private let queue: DispatchQueue

  let configuration: HTTP2TransportConfiguration
  let nwConnection: NWConnection
  var hpackDecoder: HPACKDecoder

  private var nextStreamID: UInt32 = 1
  var streams: [UInt32: StreamState] = [:]
  var pendingHeaders: PendingHeaderBlock?

  // Flow control state (RFC 7540 defaults)
  var peerMaxFrameSize: Int = 16_384
  var peerInitialWindowSize: Int = 65_535
  var connSendWindow: Int = 65_535
  var connUnackedRecvBytes: Int = 0
  private var windowWaiters: [CheckedContinuation<Void, any Error>] = []

  var readBuffer: [UInt8] = []
  var readOffset: Int = 0
  private var readLoopTask: Task<Void, Never>?

  // Keepalive PING & liveness tracking (monotonic uptime nanoseconds)
  var lastInboundActivityNanos: UInt64 = DispatchTime.now().uptimeNanoseconds
  private var nextPingToken: UInt64 = 1
  var pingWaiters: [UInt64: (sentAtNanos: UInt64, cont: CheckedContinuation<TimeInterval, any Error>)] = [:]
  var keepaliveTask: Task<Void, Never>?

  var isClosed: Bool = false
  var goawayReceived: Bool = false

  var isUsable: Bool {
    !isClosed && !goawayReceived
  }

  var activeStreamCount: Int {
    streams.count
  }

  init(configuration: HTTP2TransportConfiguration) throws {
    self.configuration = configuration
    self.queue = DispatchQueue(label: "com.google.firebase.firestore.h2.\(configuration.host):\(configuration.port)")
    self.hpackDecoder = HPACKDecoder(
      maxDynamicTableSize: 4096,
      maxHeaderListBytes: configuration.maxHeaderListBytes
    )

    let tcpOptions = NWProtocolTCP.Options()
    tcpOptions.noDelay = true

    let params: NWParameters
    if configuration.useTLS {
      let tlsOptions = Self.makeTLSOptions(
        host: configuration.host,
        customRootDER: configuration.customRootCADER,
        verifyQueue: self.queue
      )
      params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
    } else {
      params = NWParameters(tls: nil, tcp: tcpOptions)
    }

    guard let nwPort = NWEndpoint.Port(rawValue: configuration.port) else {
      throw TransportError.protocolViolation("Invalid port: \(configuration.port)")
    }
    self.nwConnection = NWConnection(
      host: NWEndpoint.Host(configuration.host),
      port: nwPort,
      using: params
    )
  }

  private static func makeTLSOptions(
    host: String,
    customRootDER: Data?,
    verifyQueue: DispatchQueue
  ) -> NWProtocolTLS.Options {
    let tlsOptions = NWProtocolTLS.Options()
    let secOpts = tlsOptions.securityProtocolOptions
    sec_protocol_options_set_min_tls_protocol_version(secOpts, .TLSv12)
    sec_protocol_options_add_tls_application_protocol(secOpts, "h2")

    // TRUST BOUNDARY (`SecTrust`): Force offline certificate validation (`SecTrustSetNetworkFetchAllowed(false)`)
    // so TLS handshakes never stall on AIA/OCSP fetches, pin SSL hostname policy to `host`, and when
    // a custom test root CA is supplied restrict anchors exclusively to that certificate.
    sec_protocol_options_set_verify_block(
      secOpts,
      { _, secTrust, complete in
        let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
        SecTrustSetNetworkFetchAllowed(trust, false)
        let policy = SecPolicyCreateSSL(true, host as CFString)
        SecTrustSetPolicies(trust, policy)

        if let customRootDER {
          guard let anchor = SecCertificateCreateWithData(nil, customRootDER as CFData) else {
            complete(false)
            return
          }
          SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
          SecTrustSetAnchorCertificatesOnly(trust, true)
        }

        var cfErr: CFError?
        let ok = SecTrustEvaluateWithError(trust, &cfErr)
        complete(ok)
      },
      verifyQueue
    )
    return tlsOptions
  }

  func connect() async throws {
    let conn = nwConnection
    let q = queue
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
      nonisolated(unsafe) var settled = false
      conn.stateUpdateHandler = { state in
        guard !settled else { return }
        switch state {
        case .ready:
          settled = true
          conn.stateUpdateHandler = nil
          cont.resume()
        case .failed(let err):
          settled = true
          conn.stateUpdateHandler = nil
          cont.resume(throwing: TransportError.tlsFailed("\(err)"))
        case .waiting(let err):
          settled = true
          conn.stateUpdateHandler = nil
          conn.cancel()
          cont.resume(throwing: TransportError.tlsFailed("\(err)"))
        case .cancelled:
          settled = true
          conn.stateUpdateHandler = nil
          cont.resume(throwing: TransportError.connectionClosed("Connection cancelled"))
        default:
          break
        }
      }
      conn.start(queue: q)
    }

    // Verify ALPN negotiated "h2" when TLS is enabled (rejects HTTP/1.1 downgrades).
    if configuration.useTLS {
      var negotiated: String?
      if let tlsMeta = conn.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata {
        if let cStr = sec_protocol_metadata_get_negotiated_protocol(tlsMeta.securityProtocolMetadata) {
          negotiated = String(cString: cStr)
        }
      }
      guard negotiated == "h2" else {
        conn.cancel()
        isClosed = true
        throw TransportError.alpnNegotiationFailed(negotiated: negotiated)
      }
    }

    let initBytes = HTTP2FrameCodec.encodeClientPrefaceAndInitialSettings(
      maxHeaderListBytes: configuration.maxHeaderListBytes
    )
    try await rawSend(initBytes)

    self.lastInboundActivityNanos = DispatchTime.now().uptimeNanoseconds
    self.readLoopTask = Task { [weak self] in
      await self?.runReadLoop()
    }
    if let interval = configuration.keepaliveIntervalSeconds, interval > 0 {
      let timeout = configuration.keepaliveTimeoutSeconds
      self.keepaliveTask = Task { [weak self] in
        await self?.runKeepaliveLoop(intervalSeconds: interval, timeoutSeconds: timeout)
      }
    }
  }

  /// Sends an HTTP/2 `PING` frame and awaits the peer's matching `PING ACK`, returning RTT in seconds.
  func sendPing(timeoutSeconds: TimeInterval = 10.0) async throws -> TimeInterval {
    guard !isClosed else {
      throw TransportError.connectionClosed("Connection closed")
    }
    let token = nextPingToken
    nextPingToken &+= 1
    var beToken = token.bigEndian
    let payload = withUnsafeBytes(of: &beToken) { Data($0) }
    let sentAtNanos = DispatchTime.now().uptimeNanoseconds

    let timeoutNanos = UInt64(max(0.01, timeoutSeconds) * 1_000_000_000)
    return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<TimeInterval, any Error>) in
      pingWaiters[token] = (sentAtNanos: sentAtNanos, cont: cont)
      let timeoutTask = Task { [weak self] in
        try? await Task.sleep(nanoseconds: timeoutNanos)
        await self?.expirePing(token: token)
      }
      Task { [weak self] in
        guard let self else {
          timeoutTask.cancel()
          return
        }
        do {
          try await self.sendPingFrame(payload: payload)
        } catch {
          timeoutTask.cancel()
          await self.failPing(token: token, error: error)
        }
      }
    }
  }

  private func sendPingFrame(payload: Data) async throws {
    try await rawSend(HTTP2FrameCodec.encodeFrame(type: .ping, flags: 0, streamID: 0, payload: payload))
  }

  private func expirePing(token: UInt64) {
    failPing(token: token, error: TransportError.connectionClosed("HTTP/2 keepalive PING timed out"))
  }

  private func failPing(token: UInt64, error: any Error) {
    if let entry = pingWaiters.removeValue(forKey: token) {
      entry.cont.resume(throwing: error)
    }
  }

  private func runKeepaliveLoop(intervalSeconds: TimeInterval, timeoutSeconds: TimeInterval) async {
    let sleepNanos = UInt64(max(0.05, intervalSeconds) * 1_000_000_000)
    while !isClosed && !Task.isCancelled {
      try? await Task.sleep(nanoseconds: sleepNanos)
      guard !isClosed && !Task.isCancelled else { break }
      guard !streams.isEmpty else { continue }
      let nowNanos = DispatchTime.now().uptimeNanoseconds
      let elapsedSec = nowNanos >= lastInboundActivityNanos ? Double(nowNanos - lastInboundActivityNanos) / 1e9 : 0.0
      if elapsedSec < intervalSeconds * 0.9 {
        continue
      }
      do {
        _ = try await sendPing(timeoutSeconds: timeoutSeconds)
      } catch {
        handleConnectionFailure(TransportError.connectionClosed("HTTP/2 keepalive PING failed: \(error)"))
        break
      }
    }
  }

  /// Tears down this connection immediately with a specific gRPC status (for example, on network transition).
  func closeWithStatus(_ status: GRPCStatus) {
    guard !isClosed else { return }
    isClosed = true
    keepaliveTask?.cancel()
    keepaliveTask = nil
    readLoopTask?.cancel()
    readLoopTask = nil
    nwConnection.cancel()
    failAllWaiters(TransportError.connectionClosed(status.message))
    for sid in Array(streams.keys) {
      finishStream(streamID: sid, status: status)
    }
  }

  func openStream(
    path: String,
    metadata: GRPCMetadata,
    initialPayload: Data?,
    endStreamAfterInitial: Bool
  ) async throws -> HTTP2StreamHandle {
    guard isUsable else {
      throw TransportError.connectionClosed("Connection is closed or draining")
    }
    let sid = nextStreamID
    nextStreamID &+= 2

    var capturedCont: AsyncStream<TransportEvent>.Continuation!
    let incoming = AsyncStream<TransportEvent> { cont in
      capturedCont = cont
    }
    streams[sid] = StreamState(
      streamID: sid,
      continuation: capturedCont,
      sendWindow: peerInitialWindowSize
    )

    let isDefaultPort =
      (configuration.useTLS && configuration.port == 443)
      || (!configuration.useTLS && configuration.port == 80)
    let authority = isDefaultPort ? configuration.host : "\(configuration.host):\(configuration.port)"
    var headers: [(String, String)] = [
      (":method", "POST"),
      (":scheme", configuration.useTLS ? "https" : "http"),
      (":path", path),
      (":authority", authority),
      ("content-type", "application/grpc"),
      ("te", "trailers"),
    ]
    for entry in metadata.entries {
      headers.append((entry.name, entry.value))
    }
    let headerBlock = HPACKEncoder.encode(headers)
    if let initialPayload {
      let framed = try GRPCFraming.encode(initialPayload)
      let maxHeaderChunk = max(16_384, peerMaxFrameSize)
      let availWindow = min(connSendWindow, streams[sid]?.sendWindow ?? 0)
      if headerBlock.count <= maxHeaderChunk && framed.count <= min(peerMaxFrameSize, availWindow) {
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

    return HTTP2StreamHandle(streamID: sid, connection: self, incoming: incoming)
  }

  func sendMessage(streamID: UInt32, payload: Data, endStream: Bool) async throws {
    let framed = try GRPCFraming.encode(payload)
    try await sendData(streamID: streamID, data: framed, endStream: endStream)
  }

  func halfClose(streamID: UInt32) async throws {
    guard !isClosed, streams[streamID] != nil else { return }
    let frame = HTTP2FrameCodec.encodeFrame(type: .data, flags: H2Flag.endStream, streamID: streamID, payload: Data())
    try await rawSend(frame)
  }

  func cancelStream(streamID: UInt32) async {
    guard let st = streams.removeValue(forKey: streamID) else { return }
    if !st.finished {
      st.continuation.yield(.closed(GRPCStatus(code: .cancelled, message: "Cancelled")))
      st.continuation.finish()
    }
    if !isClosed {
      try? await rawSend(HTTP2FrameCodec.encodeRstStream(streamID: streamID, errorCode: 0x8))
    }
  }

  func shutdown() {
    guard !isClosed else { return }
    isClosed = true
    keepaliveTask?.cancel()
    keepaliveTask = nil
    readLoopTask?.cancel()
    readLoopTask = nil
    nwConnection.cancel()
    failAllWaiters(TransportError.connectionClosed("Connection shut down"))
    for (_, st) in streams where !st.finished {
      st.continuation.yield(.closed(GRPCStatus(code: .cancelled, message: "Connection shut down")))
      st.continuation.finish()
    }
    streams.removeAll()
  }

  // MARK: - Outbound Frame & Flow-Control Pacing

  private func sendHeaderBlock(streamID: UInt32, block: Data, endStream: Bool) async throws {
    let maxChunk = max(16_384, peerMaxFrameSize)
    var offset = 0
    var first = true
    while offset < block.count || first {
      let end = min(block.count, offset + maxChunk)
      let chunk = block[offset..<end]
      let isLast = (end == block.count)
      var flags: UInt8 = isLast ? H2Flag.endHeaders : 0
      if first && endStream { flags |= H2Flag.endStream }
      let frameType: H2FrameType = first ? .headers : .continuation
      let frame = HTTP2FrameCodec.encodeFrame(type: frameType, flags: flags, streamID: streamID, payload: Data(chunk))
      try await rawSend(frame)
      first = false
      offset = end
    }
  }

  private func sendData(streamID: UInt32, data: Data, endStream: Bool) async throws {
    if data.isEmpty {
      if endStream {
        let frame = HTTP2FrameCodec.encodeFrame(type: .data, flags: H2Flag.endStream, streamID: streamID, payload: Data())
        try await rawSend(frame)
      }
      return
    }
    var offset = data.startIndex
    while offset < data.endIndex {
      guard !isClosed, let st = streams[streamID], !st.finished else {
        throw TransportError.connectionClosed("Stream closed while sending DATA")
      }
      // FLOW CONTROL INVARIANT: Both connection and stream send windows must be positive before
      // emitting a DATA frame; decrement both synchronously BEFORE `await rawSend` so reentrant
      // writers cannot oversubscribe the peer's advertised flow-control window.
      let availWindow = min(connSendWindow, st.sendWindow)
      if availWindow <= 0 {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
          windowWaiters.append(cont)
        }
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
        payload: Data(data[offset..<nextOffset])
      )
      try await rawSend(frame)
      offset = nextOffset
    }
  }

  func resumeWindowWaiters() {
    guard !windowWaiters.isEmpty else { return }
    let waiters = windowWaiters
    windowWaiters.removeAll()
    for w in waiters { w.resume() }
  }

  func failAllWaiters(_ error: any Error) {
    if !windowWaiters.isEmpty {
      let waiters = windowWaiters
      windowWaiters.removeAll()
      for w in waiters { w.resume(throwing: error) }
    }
    if !pingWaiters.isEmpty {
      let pings = pingWaiters
      pingWaiters.removeAll()
      for (_, entry) in pings { entry.cont.resume(throwing: error) }
    }
  }

  func rawSend(_ data: Data) async throws {
    guard !isClosed else {
      throw TransportError.connectionClosed("Connection closed")
    }
    let conn = nwConnection
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
      conn.send(content: data, completion: .contentProcessed { err in
        if let err {
          cont.resume(throwing: TransportError.connectionClosed("\(err)"))
        } else {
          cont.resume()
        }
      })
    }
  }

  func rawReceive() async throws -> Data? {
    let conn = nwConnection
    return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, any Error>) in
      conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { content, _, isComplete, err in
        if let err {
          cont.resume(throwing: TransportError.connectionClosed("\(err)"))
        } else if let content, !content.isEmpty {
          cont.resume(returning: content)
        } else if isComplete {
          cont.resume(returning: nil)
        } else {
          cont.resume(returning: Data())
        }
      }
    }
  }

}
