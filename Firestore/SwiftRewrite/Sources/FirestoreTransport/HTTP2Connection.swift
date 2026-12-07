// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/grpc_connection.{h,cc}, grpc_stream.{h,cc}
//   Android: firebase-firestore/.../remote/GrpcCallProvider.java
//   Web:     packages/firestore/src/platform/browser/webchannel_connection.ts
// Swift divergence: native Swift 6 `actor HTTP2Connection` directly over Apple `Network.framework`
// (`NWConnection`, TLS 1.2+/1.3 with ALPN `h2`, strict offline `SecTrust` evaluation, RFC 9113
// flow control, per-stream write serialization, and GOAWAY draining) with zero third-party
// transport dependencies.

#if canImport(CFNetwork)
  import CFNetwork
#endif
import Darwin
import Dispatch
import Foundation
import Network
import Security

/// Internal sentinel thrown before writing bytes on the wire when a connection becomes unusable
/// (e.g. due to a concurrent `GOAWAY` or stream-ID exhaustion) so `NWConnectionHTTP2Transport`
/// can transparently retry on a fresh connection.
struct ConnectionUnusableError: Error, Sendable {
  let message: String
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

/// Minimal client-only HTTP/2 connection over Apple `NWConnection` (TLS 1.2+/1.3 ALPN `h2` or
/// `h2c`).
actor HTTP2Connection {
  struct WriteWaiter {
    let id: UInt64
    let continuation: CheckedContinuation<Void, any Error>
  }

  struct WindowWaiter {
    let id: UInt64
    let streamID: UInt32
    let continuation: CheckedContinuation<Void, any Error>
  }

  struct StreamSlotWaiter {
    let id: UInt64
    let continuation: CheckedContinuation<Void, any Error>
  }

  struct PingWaiter {
    let sentAtNanos: UInt64
    let continuation: CheckedContinuation<TimeInterval, any Error>
    let timeoutTask: Task<Void, Never>
  }

  struct StreamState {
    let streamID: UInt32
    let continuation: AsyncStream<TransportEvent>.Continuation
    var frameBuffer: GRPCFrameBuffer = .init()
    var sendWindow: Int
    var unackedRecvBytes: Int = 0
    var receivedInitialHeaders: Bool = false
    var interimHeaderCount: Int = 0
    var grpcEncoding: String? = nil
    var httpStatus: Int = 200
    var finished: Bool = false
    var localHalfClosed: Bool = false
    var isWriting: Bool = false
    var writeWaiters: [WriteWaiter] = []
  }

  struct PendingHeaderBlock {
    let streamID: UInt32
    let endStream: Bool
    var buffer: Data
    var continuationCount: Int = 0
    var exceededCap: Bool = false
  }

  static let maxContinuationFrames: Int = 128
  static let maxInterimHeaderBlocks: Int = 16

  private let queue: DispatchQueue
  let bareHost: String
  let configuration: HTTP2TransportConfiguration
  let nwConnection: NWConnection
  var hpackDecoder: HPACKDecoder

  var nextStreamID: UInt32 = 1
  var streamIDsExhausted: Bool = false
  var streams: [UInt32: StreamState] = [:]
  var pendingHeaders: PendingHeaderBlock?
  var receivedServerSettings: Bool = false

  // Flow control & concurrency state (RFC 9113 defaults)
  var peerMaxFrameSize: Int = 16384
  var peerInitialWindowSize: Int = 65535
  var peerMaxConcurrentStreams: Int = .max
  var encoderHeaderTableSize: Int = 4096
  var pendingHeaderTableSizeUpdate: Int?
  var connSendWindow: Int = 65535
  var connUnackedRecvBytes: Int = 0

  var nextWaiterID: UInt64 = 1
  var windowWaiters: [WindowWaiter] = []
  var streamSlotWaiters: [StreamSlotWaiter] = []
  var connectContinuation: CheckedContinuation<Void, any Error>?

  var openingStreamIDs: Set<UInt32> = []
  var openingStreamsFinishedRemotely: Set<UInt32> = []

  var readBuffer: [UInt8] = []
  var readOffset: Int = 0
  var readLoopTask: Task<Void, Never>?

  // Keepalive PING & liveness tracking (sleep-inclusive monotonic nanoseconds)
  var lastInboundActivityNanos: UInt64 = HTTP2Connection.monotonicNanos()
  private var nextPingToken: UInt64 = 1
  var pingWaiters: [UInt64: PingWaiter] = [:]
  var keepaliveTask: Task<Void, Never>?

  var isClosed: Bool = false
  var goawayReceived: Bool = false
  var peerEOFReceived: Bool = false
  private var onClosedHandler: (@Sendable () -> Void)?

  var isUsable: Bool {
    !isClosed && !goawayReceived && !streamIDsExhausted && !peerEOFReceived
  }

  var activeStreamCount: Int {
    streams.count
  }

  init(configuration: HTTP2TransportConfiguration,
       onClosed: (@Sendable () -> Void)? = nil) throws {
    self.configuration = configuration
    onClosedHandler = onClosed
    let normalizedHost = Self.normalizedBareHost(configuration.host)
    bareHost = normalizedHost
    queue = DispatchQueue(
      label: "com.google.firebase.firestore.h2.\(normalizedHost):\(configuration.port)"
    )
    hpackDecoder = HPACKDecoder(
      maxDynamicTableSize: 4096,
      maxHeaderListBytes: configuration.maxHeaderListBytes
    )

    let tcpOptions = NWProtocolTCP.Options()
    tcpOptions.noDelay = true

    let params: NWParameters
    if configuration.useTLS {
      let tlsOptions = Self.makeTLSOptions(
        bareHost: normalizedHost,
        customRootDER: configuration.customRootCADER,
        verifyQueue: queue
      )
      params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
    } else {
      params = NWParameters(tls: nil, tcp: tcpOptions)
    }
    Self.configureSystemProxyIfNeeded(
      on: params,
      bareHost: normalizedHost,
      useTLS: configuration.useTLS
    )

    guard let nwPort = NWEndpoint.Port(rawValue: configuration.port) else {
      throw TransportError.protocolViolation("Invalid port: \(configuration.port)")
    }
    nwConnection = NWConnection(
      host: NWEndpoint.Host(normalizedHost),
      port: nwPort,
      using: params
    )
  }

  func setOnClosed(_ handler: (@Sendable () -> Void)?) {
    if isClosed {
      handler?()
    } else {
      onClosedHandler = handler
    }
  }

  static func monotonicNanos() -> UInt64 {
    clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
  }

  static func normalizedBareHost(_ rawHost: String) -> String {
    if rawHost.hasPrefix("[") && rawHost.hasSuffix("]") && rawHost.count >= 2 {
      return String(rawHost.dropFirst().dropLast())
    }
    return rawHost
  }

  static func formattedAuthority(bareHost: String, port: UInt16, useTLS: Bool) -> String {
    let hostPart = bareHost.contains(":") ? "[\(bareHost)]" : bareHost
    let isDefaultPort = (useTLS && port == 443) || (!useTLS && port == 80)
    return isDefaultPort ? hostPart : "\(hostPart):\(port)"
  }

  private static func makeTLSOptions(bareHost: String,
                                     customRootDER: Data?,
                                     verifyQueue: DispatchQueue) -> NWProtocolTLS.Options {
    let tlsOptions = NWProtocolTLS.Options()
    let secOpts = tlsOptions.securityProtocolOptions
    sec_protocol_options_set_min_tls_protocol_version(secOpts, .TLSv12)
    sec_protocol_options_add_tls_application_protocol(secOpts, "h2")

    // TRUST BOUNDARY (`SecTrust`): Force offline certificate validation so TLS handshakes never
    // stall on AIA/OCSP fetches, pin SSL hostname policy to `bareHost`, restrict anchors to
    // `customRootDER` when supplied, and fail closed if any `SecTrustSet*` call returns an error.
    sec_protocol_options_set_verify_block(
      secOpts,
      { _, secTrust, complete in
        let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
        let networkFetchStatus = SecTrustSetNetworkFetchAllowed(trust, false)
        guard networkFetchStatus == errSecSuccess else {
          complete(false)
          return
        }
        let policy = SecPolicyCreateSSL(true, bareHost as CFString)
        let policyStatus = SecTrustSetPolicies(trust, policy)
        guard policyStatus == errSecSuccess else {
          complete(false)
          return
        }

        if let customRootDER {
          guard let anchor = SecCertificateCreateWithData(nil, customRootDER as CFData) else {
            complete(false)
            return
          }
          let anchorStatus = SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
          let anchorOnlyStatus = SecTrustSetAnchorCertificatesOnly(trust, true)
          guard anchorStatus == errSecSuccess, anchorOnlyStatus == errSecSuccess else {
            complete(false)
            return
          }
        }

        var cfErr: CFError?
        let ok = SecTrustEvaluateWithError(trust, &cfErr)
        complete(ok)
      },
      verifyQueue
    )
    return tlsOptions
  }

  /// Applies system or MDM HTTP CONNECT proxy configuration on iOS 17+ / macOS 14+ / tvOS 17+ /
  /// visionOS 1+ while bypassing loopback addresses and configured proxy exception hosts.
  private static func configureSystemProxyIfNeeded(on params: NWParameters,
                                                   bareHost: String,
                                                   useTLS: Bool) {
    #if canImport(CFNetwork)
      guard #available(iOS 17.0, macOS 14.0, tvOS 17.0, visionOS 1.0, *) else { return }
      let lowerHost = bareHost.lowercased()
      if lowerHost == "127.0.0.1"
        || lowerHost == "::1"
        || lowerHost == "localhost"
        || lowerHost.hasSuffix(".local") {
        return
      }
      guard let rawSettings = CFNetworkCopySystemProxySettings()?
        .takeRetainedValue() as? [String: Any]
      else {
        return
      }
      if (rawSettings["ExcludeSimpleHostnames"] as? NSNumber)?.boolValue == true,
         !lowerHost.contains("."), !lowerHost.contains(":") {
        return
      }
      if let exceptions = rawSettings["ExceptionsList"] as? [String],
         matchesProxyException(host: lowerHost, exceptions: exceptions) {
        return
      }

      let endpoint: NWEndpoint?
      if useTLS, let httpsProxy = parseProxyEndpoint(
        settings: rawSettings,
        enableKey: "HTTPSEnable",
        hostKey: "HTTPSProxy",
        portKey: "HTTPSPort"
      ) {
        endpoint = httpsProxy
      } else {
        endpoint = parseProxyEndpoint(
          settings: rawSettings,
          enableKey: "HTTPEnable",
          hostKey: "HTTPProxy",
          portKey: "HTTPPort"
        )
      }
      guard let endpoint else { return }

      let proxyConfig = ProxyConfiguration(httpCONNECTProxy: endpoint)
      let privacyContext = NWParameters
        .PrivacyContext(description: "com.google.firebase.firestore.proxy")
      privacyContext.proxyConfigurations = [proxyConfig]
      params.setPrivacyContext(privacyContext)
    #endif
  }

  private static func parseProxyEndpoint(settings: [String: Any],
                                         enableKey: String,
                                         hostKey: String,
                                         portKey: String) -> NWEndpoint? {
    guard (settings[enableKey] as? NSNumber)?.boolValue == true,
          let proxyHost = settings[hostKey] as? String,
          !proxyHost.isEmpty,
          let portNum = (settings[portKey] as? NSNumber)?.intValue,
          portNum > 0, portNum <= Int(UInt16.max),
          let nwPort = NWEndpoint.Port(rawValue: UInt16(portNum))
    else {
      return nil
    }
    return NWEndpoint.hostPort(
      host: NWEndpoint.Host(normalizedBareHost(proxyHost)),
      port: nwPort
    )
  }

  private static func matchesProxyException(host: String, exceptions: [String]) -> Bool {
    for rawPattern in exceptions {
      let pattern = rawPattern.trimmingCharacters(in: .whitespaces).lowercased()
      if pattern.isEmpty { continue }
      if pattern == "<local>" && !host.contains(".") && !host.contains(":") {
        return true
      }
      if pattern == host {
        return true
      }
      if pattern.hasPrefix("*.") {
        let suffix = String(pattern.dropFirst(1))
        if host.hasSuffix(suffix) || host == String(pattern.dropFirst(2)) {
          return true
        }
      }
    }
    return false
  }

  // MARK: - Connection Lifecycle & Keepalive

  func connect() async throws {
    try await establishNWConnection()
    guard !isClosed else {
      throw TransportError.connectionClosed("Connection closed during connect")
    }
    try verifyNegotiatedALPNIfNeeded()

    let initBytes = HTTP2FrameCodec.encodeClientPrefaceAndInitialSettings(
      maxHeaderListBytes: configuration.maxHeaderListBytes
    )
    do {
      try await rawSend(initBytes)
    } catch {
      nwConnection.cancel()
      markClosed()
      throw error
    }

    lastInboundActivityNanos = Self.monotonicNanos()
    readLoopTask = Task { [weak self] in
      await self?.runReadLoop()
    }
    if let interval = configuration.keepaliveIntervalSeconds, interval > 0 {
      let timeout = configuration.keepaliveTimeoutSeconds
      keepaliveTask = Task { [weak self] in
        await self?.runKeepaliveLoop(intervalSeconds: interval, timeoutSeconds: timeout)
      }
    }
  }

  private func establishNWConnection() async throws {
    let conn = nwConnection
    let q = queue
    let useTLS = configuration.useTLS
    let timeoutNanos = HTTP2FrameCodec.clampedNanoseconds(
      fromSeconds: configuration.connectTimeoutSeconds,
      minimumSeconds: 0.1,
      defaultSeconds: 30.0
    )
    let timeoutTask = Task { [weak self] in
      do {
        try await Task.sleep(nanoseconds: timeoutNanos)
        await self?.failConnect(TransportError.connectionClosed("Connection timed out"))
      } catch {
        // Cancelled once the connection settles.
      }
    }
    defer { timeoutTask.cancel() }

    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
        if Task.isCancelled {
          conn.cancel()
          markClosed()
          cont.resume(throwing: CancellationError())
          return
        }
        if isClosed {
          cont.resume(throwing: TransportError.connectionClosed("Connection closed"))
          return
        }
        connectContinuation = cont
        conn.stateUpdateHandler = { [weak self] state in
          switch state {
          case .ready:
            conn.stateUpdateHandler = nil
            Task { await self?.completeConnect() }
          case let .failed(err):
            conn.stateUpdateHandler = nil
            let mapped: TransportError = useTLS ? .tlsFailed("\(err)") : .connectionClosed("\(err)")
            Task { await self?.failConnect(mapped) }
          case let .waiting(err):
            conn.stateUpdateHandler = nil
            conn.cancel()
            let mapped: TransportError = useTLS ? .tlsFailed("\(err)") : .connectionClosed("\(err)")
            Task { await self?.failConnect(mapped) }
          case .cancelled:
            conn.stateUpdateHandler = nil
            Task { await self?.failConnect(TransportError.connectionClosed("Connection cancelled"))
            }
          default:
            break
          }
        }
        conn.start(queue: q)
      }
    } onCancel: {
      conn.cancel()
      Task { [weak self] in
        await self?.failConnect(CancellationError())
      }
    }
  }

  private func verifyNegotiatedALPNIfNeeded() throws {
    guard configuration.useTLS else { return }
    var negotiated: String?
    if let tlsMeta = nwConnection.metadata(definition: NWProtocolTLS.definition)
      as? NWProtocolTLS.Metadata,
      let cStr = sec_protocol_metadata_get_negotiated_protocol(tlsMeta.securityProtocolMetadata) {
      negotiated = String(cString: cStr)
    }
    guard negotiated == "h2" else {
      nwConnection.cancel()
      markClosed()
      throw TransportError.alpnNegotiationFailed(negotiated: negotiated)
    }
  }

  private func completeConnect() {
    guard let cont = connectContinuation else { return }
    connectContinuation = nil
    cont.resume()
  }

  private func failConnect(_ error: any Error) {
    guard let cont = connectContinuation else { return }
    connectContinuation = nil
    nwConnection.stateUpdateHandler = nil
    nwConnection.cancel()
    markClosed()
    cont.resume(throwing: error)
  }

  /// Sends an HTTP/2 `PING` frame and awaits the peer's matching `PING ACK`, returning RTT in
  /// seconds.
  func sendPing(timeoutSeconds: TimeInterval = 10.0) async throws -> TimeInterval {
    try Task.checkCancellation()
    guard !isClosed else {
      throw TransportError.connectionClosed("Connection closed")
    }
    let token = nextPingToken
    nextPingToken &+= 1
    var beToken = token.bigEndian
    let payload = withUnsafeBytes(of: &beToken) { Data($0) }
    let sentAtNanos = Self.monotonicNanos()
    let timeoutNanos = HTTP2FrameCodec.clampedNanoseconds(
      fromSeconds: timeoutSeconds,
      minimumSeconds: 0.01,
      defaultSeconds: 10.0
    )

    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (cont: CheckedContinuation<TimeInterval, any Error>) in
        if Task.isCancelled {
          cont.resume(throwing: CancellationError())
          return
        }
        if isClosed {
          cont.resume(throwing: TransportError.connectionClosed("Connection closed"))
          return
        }
        let timeoutTask = Task { [weak self] in
          do {
            try await Task.sleep(nanoseconds: timeoutNanos)
            guard !Task.isCancelled else { return }
            await self?.expirePing(token: token)
          } catch {
            // Cancelled once PING completes or connection closes.
          }
        }
        pingWaiters[token] = PingWaiter(
          sentAtNanos: sentAtNanos,
          continuation: cont,
          timeoutTask: timeoutTask
        )
        enqueueControlFrame(
          HTTP2FrameCodec.encodeFrame(type: .ping, flags: 0, streamID: 0, payload: payload)
        )
      }
    } onCancel: {
      Task { [weak self] in
        await self?.failPing(token: token, error: CancellationError())
      }
    }
  }

  private func expirePing(token: UInt64) {
    failPing(
      token: token,
      error: TransportError.connectionClosed("HTTP/2 keepalive PING timed out")
    )
  }

  private func failPing(token: UInt64, error: any Error) {
    if let entry = pingWaiters.removeValue(forKey: token) {
      entry.timeoutTask.cancel()
      entry.continuation.resume(throwing: error)
    }
  }

  private func runKeepaliveLoop(intervalSeconds: TimeInterval, timeoutSeconds: TimeInterval) async {
    let safeIntervalSec =
      intervalSeconds.isFinite ? max(0.05, min(intervalSeconds, 86400.0)) : 86400.0
    let fullIntervalNanos = HTTP2FrameCodec.clampedNanoseconds(
      fromSeconds: safeIntervalSec,
      minimumSeconds: 0.05,
      defaultSeconds: 30.0
    )
    var nextSleepNanos = fullIntervalNanos
    while !isClosed, !Task.isCancelled {
      do {
        try await Task.sleep(nanoseconds: nextSleepNanos)
      } catch {
        break
      }
      guard !isClosed, !Task.isCancelled else { break }
      guard !streams.isEmpty else {
        nextSleepNanos = fullIntervalNanos
        continue
      }
      let nowNanos = Self.monotonicNanos()
      let elapsedSec =
        nowNanos >= lastInboundActivityNanos
          ? Double(nowNanos - lastInboundActivityNanos) / 1e9
          : 0.0
      if elapsedSec < safeIntervalSec * 0.9 {
        nextSleepNanos = HTTP2FrameCodec.clampedNanoseconds(
          fromSeconds: max(0.05, safeIntervalSec - elapsedSec),
          minimumSeconds: 0.05,
          defaultSeconds: 30.0
        )
        continue
      }
      nextSleepNanos = fullIntervalNanos
      do {
        _ = try await sendPing(timeoutSeconds: timeoutSeconds)
      } catch {
        handleConnectionFailure(
          TransportError.connectionClosed("HTTP/2 keepalive PING failed: \(error)")
        )
        break
      }
    }
  }

  /// Atomically shuts down this connection only if it currently has zero active streams.
  func shutdownIfIdle() -> Bool {
    guard streams.isEmpty else { return false }
    shutdown()
    return true
  }

  /// Tears down this connection immediately with a specific gRPC status (for example, on network
  /// transition or fatal peer header error).
  func closeWithStatus(_ status: GRPCStatus) {
    guard !isClosed else { return }
    markClosed()
    cancelBackgroundTasksAndSocket()
    failAllWaiters(TransportError.connectionClosed(status.message))
    for sid in Array(streams.keys) {
      finishStream(streamID: sid, status: status, fromRemote: false)
    }
  }

  func shutdown() {
    guard !isClosed else { return }
    markClosed()
    cancelBackgroundTasksAndSocket()
    failAllWaiters(TransportError.connectionClosed("Connection shut down"))
    for sid in Array(streams.keys) {
      finishStream(
        streamID: sid,
        status: GRPCStatus(code: .cancelled, message: "Connection shut down"),
        fromRemote: false
      )
    }
  }

  func markClosed() {
    guard !isClosed else { return }
    isClosed = true
    let handler = onClosedHandler
    onClosedHandler = nil
    handler?()
  }

  func cancelBackgroundTasksAndSocket() {
    keepaliveTask?.cancel()
    keepaliveTask = nil
    readLoopTask?.cancel()
    readLoopTask = nil
    nwConnection.stateUpdateHandler = nil
    nwConnection.cancel()
  }

  /// Submits a small control frame (`SETTINGS ACK`, `PING`, `PING ACK`, `WINDOW_UPDATE`,
  /// `RST_STREAM`, `GOAWAY`) directly to `NWConnection`'s FIFO send queue without suspending
  /// `runReadLoop` on TCP send backpressure.
  func enqueueControlFrame(_ data: Data) {
    guard !isClosed else { return }
    nwConnection.send(
      content: data,
      completion: .contentProcessed { [weak self] err in
        if let err {
          Task { [weak self] in
            await self?.handleConnectionFailure(TransportError.connectionClosed("\(err)"))
          }
        }
      }
    )
  }

  func sendGoawayBestEffort(errorCode: UInt32, debug: String = "") {
    guard !isClosed else { return }
    enqueueControlFrame(
      HTTP2FrameCodec.encodeGoaway(lastStreamID: 0, errorCode: errorCode, debugMessage: debug)
    )
  }

  func rawSend(_ data: Data) async throws {
    guard !isClosed else {
      throw TransportError.connectionClosed("Connection closed")
    }
    let conn = nwConnection
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
      conn.send(
        content: data,
        completion: .contentProcessed { err in
          if let err {
            cont.resume(throwing: TransportError.connectionClosed("\(err)"))
          } else {
            cont.resume()
          }
        }
      )
    }
  }

  func rawReceive() async throws -> (data: Data?, isComplete: Bool) {
    let conn = nwConnection
    return try await withCheckedThrowingContinuation {
      (cont: CheckedContinuation<(data: Data?, isComplete: Bool), any Error>) in
      conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
        content, _, isComplete, err in
        if let err {
          cont.resume(throwing: TransportError.connectionClosed("\(err)"))
        } else if let content, !content.isEmpty {
          cont.resume(returning: (content, isComplete))
        } else if isComplete {
          cont.resume(returning: (nil, true))
        } else {
          cont.resume(returning: (Data(), false))
        }
      }
    }
  }
}
