import Dispatch
import Foundation
import Network
import Security
import zlib

/// HTTP/2 frame type constants (RFC 7540 / RFC 9113).
private enum H2FrameType: UInt8 {
  case data = 0x0
  case headers = 0x1
  case priority = 0x2
  case rstStream = 0x3
  case settings = 0x4
  case pushPromise = 0x5
  case ping = 0x6
  case goaway = 0x7
  case windowUpdate = 0x8
  case continuation = 0x9
}

private enum H2Flag {
  static let ack: UInt8 = 0x1
  static let endStream: UInt8 = 0x1
  static let endHeaders: UInt8 = 0x4
  static let padded: UInt8 = 0x8
  static let priority: UInt8 = 0x20
}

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
  private struct StreamState {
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

  private struct PendingHeaderBlock {
    let streamID: UInt32
    let endStream: Bool
    var buffer: Data
    var exceededCap: Bool = false
  }

  private let queue: DispatchQueue

  private let configuration: HTTP2TransportConfiguration
  private let nwConnection: NWConnection
  private var hpackDecoder: HPACKDecoder

  private var nextStreamID: UInt32 = 1
  private var streams: [UInt32: StreamState] = [:]
  private var pendingHeaders: PendingHeaderBlock?

  // Flow control state (RFC 7540 defaults)
  private var peerMaxFrameSize: Int = 16_384
  private var peerInitialWindowSize: Int = 65_535
  private var connSendWindow: Int = 65_535
  private var connUnackedRecvBytes: Int = 0
  private var windowWaiters: [CheckedContinuation<Void, any Error>] = []

  private var readBuffer: [UInt8] = []
  private var readOffset: Int = 0
  private var readLoopTask: Task<Void, Never>?

  // Keepalive PING & liveness tracking (monotonic uptime nanoseconds — iOS 15 / macOS 11 / watchOS 8+)
  private var lastInboundActivityNanos: UInt64 = DispatchTime.now().uptimeNanoseconds
  private var nextPingToken: UInt64 = 1
  private var pingWaiters: [UInt64: (sentAtNanos: UInt64, cont: CheckedContinuation<TimeInterval, any Error>)] = [:]
  private var keepaliveTask: Task<Void, Never>?

  private var isClosed: Bool = false
  private var goawayReceived: Bool = false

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
      let tlsOptions = NWProtocolTLS.Options()
      let secOpts = tlsOptions.securityProtocolOptions
      sec_protocol_options_set_min_tls_protocol_version(secOpts, .TLSv12)
      sec_protocol_options_add_tls_application_protocol(secOpts, "h2")

      let verifyHost = configuration.host
      let customRootDER = configuration.customRootCADER
      let verifyQueue = self.queue
      sec_protocol_options_set_verify_block(
        secOpts,
        { _, secTrust, complete in
          let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
          // Strictly forbid AIA/OCSP network fetches during TLS evaluation.
          SecTrustSetNetworkFetchAllowed(trust, false)
          let policy = SecPolicyCreateSSL(true, verifyHost as CFString)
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
          // Fail fast on TLS / connection refused errors rather than hanging indefinitely.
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

    // Send HTTP/2 client preface + initial SETTINGS + 4 MiB connection WINDOW_UPDATE.
    var initBytes = Data("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8)
    var settingsPayload = Data()
    appendSetting(id: 0x2, value: 0, into: &settingsPayload) // ENABLE_PUSH = 0
    appendSetting(id: 0x4, value: 4 * 1024 * 1024, into: &settingsPayload) // INITIAL_WINDOW_SIZE = 4 MiB
    appendSetting(id: 0x5, value: 16_384, into: &settingsPayload) // MAX_FRAME_SIZE = 16 KiB
    appendSetting(id: 0x6, value: UInt32(configuration.maxHeaderListBytes), into: &settingsPayload)
    initBytes.append(encodeFrame(type: .settings, flags: 0, streamID: 0, payload: settingsPayload))

    var winInc = UInt32(4 * 1024 * 1024 - 65_535).bigEndian
    let winData = withUnsafeBytes(of: &winInc) { Data($0) }
    initBytes.append(encodeFrame(type: .windowUpdate, flags: 0, streamID: 0, payload: winData))

    try await rawSend(initBytes)

    // Launch inbound frame reader loop isolated to this actor.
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
    try await rawSend(encodeFrame(type: .ping, flags: 0, streamID: 0, payload: payload))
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

  /// Tears down this connection immediately with a specific gRPC status (e.g., on network transition).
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
    try await sendHeaderBlock(streamID: sid, block: headerBlock, endStream: endStreamAfterInitial && initialPayload == nil)

    if let initialPayload {
      try await sendMessage(streamID: sid, payload: initialPayload, endStream: endStreamAfterInitial)
    }

    return HTTP2StreamHandle(streamID: sid, connection: self, incoming: incoming)
  }

  func sendMessage(streamID: UInt32, payload: Data, endStream: Bool) async throws {
    let framed = try GRPCFraming.encode(payload)
    try await sendData(streamID: streamID, data: framed, endStream: endStream)
  }

  func halfClose(streamID: UInt32) async throws {
    guard !isClosed, streams[streamID] != nil else { return }
    let frame = encodeFrame(type: .data, flags: H2Flag.endStream, streamID: streamID, payload: Data())
    try await rawSend(frame)
  }

  func cancelStream(streamID: UInt32) async {
    guard let st = streams.removeValue(forKey: streamID) else { return }
    if !st.finished {
      st.continuation.yield(.closed(GRPCStatus(code: .cancelled, message: "Cancelled")))
      st.continuation.finish()
    }
    if !isClosed {
      var errCode = UInt32(0x8).bigEndian // CANCEL
      let payload = withUnsafeBytes(of: &errCode) { Data($0) }
      try? await rawSend(encodeFrame(type: .rstStream, flags: 0, streamID: streamID, payload: payload))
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
      try await rawSend(encodeFrame(type: frameType, flags: flags, streamID: streamID, payload: Data(chunk)))
      first = false
      offset = end
    }
  }

  private func sendData(streamID: UInt32, data: Data, endStream: Bool) async throws {
    if data.isEmpty {
      if endStream {
        try await rawSend(encodeFrame(type: .data, flags: H2Flag.endStream, streamID: streamID, payload: Data()))
      }
      return
    }
    var offset = data.startIndex
    while offset < data.endIndex {
      guard !isClosed, let st = streams[streamID], !st.finished else {
        throw TransportError.connectionClosed("Stream closed while sending DATA")
      }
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
      let frame = encodeFrame(type: .data, flags: flags, streamID: streamID, payload: Data(data[offset..<nextOffset]))
      try await rawSend(frame)
      offset = nextOffset
    }
  }

  private func resumeWindowWaiters() {
    guard !windowWaiters.isEmpty else { return }
    let waiters = windowWaiters
    windowWaiters.removeAll()
    for w in waiters { w.resume() }
  }

  private func failAllWaiters(_ error: any Error) {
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

  private func rawSend(_ data: Data) async throws {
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

  private func rawReceive() async throws -> Data? {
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

  // MARK: - Inbound HTTP/2 Frame Reader Loop

  private func runReadLoop() async {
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
      if (flags & H2Flag.ack) == 0 {
        var i = 0
        while i + 6 <= payload.count {
          let id = (UInt16(payload[i]) << 8) | UInt16(payload[i + 1])
          let val =
            (UInt32(payload[i + 2]) << 24)
            | (UInt32(payload[i + 3]) << 16)
            | (UInt32(payload[i + 4]) << 8)
            | UInt32(payload[i + 5])
          if id == 0x4 {  // INITIAL_WINDOW_SIZE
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
        try await rawSend(encodeFrame(type: .settings, flags: H2Flag.ack, streamID: 0, payload: Data()))
      }

    case .ping:
      if (flags & H2Flag.ack) == 0 {
        try await rawSend(encodeFrame(type: .ping, flags: H2Flag.ack, streamID: 0, payload: Data(payload)))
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

    case .windowUpdate:
      guard payload.count == 4 else { return }
      let inc =
        Int(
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

    case .headers:
      var start = 0
      var end = payload.count
      if (flags & H2Flag.padded) != 0 {
        guard !payload.isEmpty else { throw TransportError.protocolViolation("Empty PADDED HEADERS") }
        let padLen = Int(payload[0])
        start += 1
        end -= padLen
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

    case .continuation:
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

    case .data:
      let rawLen = payload.count
      var start = 0
      var end = payload.count
      if (flags & H2Flag.padded) != 0 {
        guard !payload.isEmpty else { throw TransportError.protocolViolation("Empty PADDED DATA") }
        let padLen = Int(payload[0])
        start += 1
        end -= padLen
      }
      guard start <= end else { throw TransportError.protocolViolation("Invalid DATA padding") }

      // Replenish connection + stream flow control windows once 32 KiB consumed.
      if rawLen > 0 {
        connUnackedRecvBytes += rawLen
        if connUnackedRecvBytes >= 32_768 {
          var inc = UInt32(connUnackedRecvBytes).bigEndian
          connUnackedRecvBytes = 0
          let incData = withUnsafeBytes(of: &inc) { Data($0) }
          try await rawSend(encodeFrame(type: .windowUpdate, flags: 0, streamID: 0, payload: incData))
        }
        if streams[streamID] != nil {
          streams[streamID]?.unackedRecvBytes += rawLen
          if let unacked = streams[streamID]?.unackedRecvBytes, unacked >= 32_768 {
            streams[streamID]?.unackedRecvBytes = 0
            var inc = UInt32(unacked).bigEndian
            let incData = withUnsafeBytes(of: &inc) { Data($0) }
            try await rawSend(encodeFrame(type: .windowUpdate, flags: 0, streamID: streamID, payload: incData))
          }
        }
      }

      if streams[streamID] != nil {
        if start < end {
          streams[streamID]?.frameBuffer.append(Data(payload[start..<end]))
          var streamFailed = false
          while let decoded = try streams[streamID]?.frameBuffer.decodeNext(
            maxMessageBytes: configuration.maxInboundMessageBytes
          ) {
            let payloadToYield: Data
            if decoded.compressed {
              let enc = streams[streamID]?.grpcEncoding
              if enc == "gzip" {
                do {
                  payloadToYield = try Self.decompressGzip(
                    decoded.payload,
                    maxOutputBytes: configuration.maxInboundMessageBytes
                  )
                } catch let status as GRPCStatus {
                  finishStream(streamID: streamID, status: status)
                  streamFailed = true
                  break
                }
              } else if let enc, !enc.isEmpty, enc != "identity" {
                finishStream(
                  streamID: streamID,
                  status: GRPCStatus(code: .unimplemented, message: "Unsupported grpc-encoding '\(enc)'")
                )
                streamFailed = true
                break
              } else {
                finishStream(
                  streamID: streamID,
                  status: GRPCStatus(
                    code: .internal,
                    message: "Received gRPC compressed frame without matching grpc-encoding header"
                  )
                )
                streamFailed = true
                break
              }
            } else {
              payloadToYield = decoded.payload
            }
            streams[streamID]?.continuation.yield(.message(payloadToYield))
          }
          if streamFailed {
            return
          }
        }
        if (flags & H2Flag.endStream) != 0 {
          if let st = streams[streamID], !st.finished {
            // Per gRPC-over-HTTP/2 spec, DATA(END_STREAM) without trailing HEADERS carrying
            // `grpc-status` is a protocol failure (never `.ok`, even when HTTP status was 200).
            let code: GRPCStatusCode = st.httpStatus == 200 ? .internal : Self.grpcCodeFromHTTPStatus(st.httpStatus)
            let msg = st.httpStatus == 200 ? "Missing grpc-status trailer on DATA(END_STREAM)" : "HTTP \(st.httpStatus)"
            finishStream(streamID: streamID, status: GRPCStatus(code: code, message: msg))
          }
        }
      }

    case .rstStream:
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

    case .goaway:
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

    case .priority, .pushPromise:
      break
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
        // Trailers-only response or non-200 HTTP error without DATA!
        let status = Self.extractGRPCStatus(from: metadata, httpStatus: st.httpStatus)
        finishStream(streamID: block.streamID, status: status)
      }
    } else {
      // Trailing HEADERS frame!
      let status = Self.extractGRPCStatus(from: metadata, httpStatus: st.httpStatus)
      finishStream(streamID: block.streamID, status: status)
    }
  }

  private func finishStream(streamID: UInt32, status: GRPCStatus) {
    guard var st = streams.removeValue(forKey: streamID) else { return }
    guard !st.finished else { return }
    st.finished = true
    st.continuation.yield(.closed(status))
    st.continuation.finish()
    if goawayReceived && streams.isEmpty {
      shutdown()
    }
  }

  private func handleConnectionFailure(_ error: any Error) {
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

  private static func extractGRPCStatus(from metadata: GRPCMetadata, httpStatus: Int) -> GRPCStatus {
    if let rawCode = metadata.firstValue(for: "grpc-status"),
      let intCode = Int32(rawCode),
      let code = GRPCStatusCode(rawValue: intCode)
    {
      let rawMsg = metadata.firstValue(for: "grpc-message") ?? ""
      let decodedMsg = rawMsg.removingPercentEncoding ?? rawMsg
      return GRPCStatus(code: code, message: decodedMsg, trailers: metadata)
    }
    return GRPCStatus(
      code: grpcCodeFromHTTPStatus(httpStatus),
      message: httpStatus == 200 ? "Missing grpc-status trailer" : "HTTP \(httpStatus)",
      trailers: metadata
    )
  }

  private static func grpcCodeFromHTTPStatus(_ status: Int) -> GRPCStatusCode {
    switch status {
    case 200: return .internal
    case 400: return .internal
    case 401: return .unauthenticated
    case 403: return .permissionDenied
    case 404: return .unimplemented
    case 429, 502, 503, 504: return .unavailable
    default: return .unknown
    }
  }

  /// Bounds-checked gzip decompression (`zlib` `16 + MAX_WBITS`) enforcing `maxOutputBytes`.
  private static func decompressGzip(_ input: Data, maxOutputBytes: Int) throws -> Data {
    guard !input.isEmpty else {
      throw GRPCStatus(code: .internal, message: "Empty gzip-compressed gRPC frame")
    }
    var stream = z_stream()
    let initRC = inflateInit2_(&stream, MAX_WBITS + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    guard initRC == Z_OK else {
      throw GRPCStatus(code: .internal, message: "Failed to initialize gzip decoder (rc=\(initRC))")
    }
    defer { inflateEnd(&stream) }

    var output = Data()
    let chunkSize = 16_384
    var chunk = [UInt8](repeating: 0, count: chunkSize)

    let status: Int32 = input.withUnsafeBytes { rawIn in
      guard let inBase = rawIn.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
      stream.next_in = UnsafeMutablePointer(mutating: inBase)
      stream.avail_in = uInt(input.count)
      while true {
        let rc: Int32 = chunk.withUnsafeMutableBufferPointer { outBuf in
          stream.next_out = outBuf.baseAddress
          stream.avail_out = uInt(chunkSize)
          return inflate(&stream, Z_NO_FLUSH)
        }
        let produced = chunkSize - Int(stream.avail_out)
        if produced > 0 {
          if output.count + produced > maxOutputBytes {
            return Z_MEM_ERROR
          }
          output.append(contentsOf: chunk[0..<produced])
        }
        if rc == Z_STREAM_END {
          return Z_STREAM_END
        }
        if rc != Z_OK {
          return rc
        }
        if stream.avail_in == 0 && produced == 0 {
          return Z_DATA_ERROR
        }
      }
    }

    if status == Z_MEM_ERROR {
      throw GRPCStatus(
        code: .resourceExhausted,
        message: "Decompressed gRPC message exceeded maxInboundMessageBytes (\(maxOutputBytes))"
      )
    }
    guard status == Z_STREAM_END else {
      throw GRPCStatus(code: .internal, message: "Corrupt gzip-compressed gRPC frame (zlib rc=\(status))")
    }
    return output
  }

  private func appendSetting(id: UInt16, value: UInt32, into out: inout Data) {
    var beID = id.bigEndian
    var beVal = value.bigEndian
    withUnsafeBytes(of: &beID) { out.append(contentsOf: $0) }
    withUnsafeBytes(of: &beVal) { out.append(contentsOf: $0) }
  }

  private func encodeFrame(type: H2FrameType, flags: UInt8, streamID: UInt32, payload: Data) -> Data {
    var out = Data(capacity: 9 + payload.count)
    let len = payload.count
    out.append(UInt8((len >> 16) & 0xFF))
    out.append(UInt8((len >> 8) & 0xFF))
    out.append(UInt8(len & 0xFF))
    out.append(type.rawValue)
    out.append(flags)
    var sid = (streamID & 0x7FFF_FFFF).bigEndian
    withUnsafeBytes(of: &sid) { out.append(contentsOf: $0) }
    out.append(payload)
    return out
  }
}
