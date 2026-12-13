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

/// Thread-safe counter bounding fire-and-forget control frames queued in `NWConnection`.
// SAFETY: `count` is synchronized exclusively by `lock` (`NSLock`).
private final class InFlightControlCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count: Int = 0

  func tryIncrement(limit: Int) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard count < limit else { return false }
    count += 1
    return true
  }

  func decrement() {
    lock.lock()
    if count > 0 {
      count -= 1
    }
    lock.unlock()
  }

  func current() -> Int {
    lock.lock()
    defer { lock.unlock() }
    return count
  }
}

/// Cancels an active HTTP/2 stream (or reclaims unread queued bytes) if its `incoming`
/// `AsyncStream` is dropped before finishing.
private final class StreamDropGuard: Sendable {
  private let connection: HTTP2Connection
  private let streamID: UInt32

  init(connection: HTTP2Connection, streamID: UInt32) {
    self.connection = connection
    self.streamID = streamID
  }

  func nextEvent() async -> TransportEvent? {
    await connection.dequeueInboundEvent(streamID: streamID)
  }

  deinit {
    let conn = connection
    let sid = streamID
    Task {
      await conn.cancelStreamIfUnfinished(streamID: sid)
    }
  }
}

/// Fixed-capacity FIFO history tracking closed stream IDs in O(1) amortized time and memory.
struct BoundedStreamIDHistory: Sendable {
  private let capacity: Int
  private var set: Set<UInt32> = []
  private var order: [UInt32] = []
  private var head: Int = 0

  init(capacity: Int) {
    self.capacity = max(1, capacity)
  }

  func contains(_ streamID: UInt32) -> Bool {
    set.contains(streamID)
  }

  mutating func insert(_ streamID: UInt32) {
    guard !set.contains(streamID) else { return }
    while set.count >= capacity, head < order.count {
      let oldest = order[head]
      head += 1
      set.remove(oldest)
    }
    if head >= capacity && head >= order.count / 2 {
      order.removeFirst(head)
      head = 0
    }
    set.insert(streamID)
    order.append(streamID)
  }

  mutating func remove(_ streamID: UInt32) {
    set.remove(streamID)
  }
}

/// Canonical validated network endpoint shared uniformly across `NWEndpoint.Host`, TLS hostname
/// verification (`SecPolicyCreateSSL`), HTTP/2 `:authority`, loopback checks, and system proxy
/// URL resolution so no parser differentials can occur across layers.
struct ValidatedEndpoint: Sendable, Equatable {
  enum HostKind: Sendable, Equatable {
    case ipv6(canonical: String, tlsHostName: String, isLoopback: Bool)
    case ipv4(canonical: String, isLoopback: Bool)
    case dnsName(canonical: String, isLoopback: Bool)
  }

  let kind: HostKind
  let bareHost: String
  let tlsHostName: String
  let port: UInt16
  let useTLS: Bool
  let isLoopback: Bool

  var authority: String {
    let hostPart = bareHost.contains(":") ? "[\(bareHost)]" : bareHost
    let isDefaultPort = (useTLS && port == 443) || (!useTLS && port == 80)
    return isDefaultPort ? hostPart : "\(hostPart):\(port)"
  }

  static func parse(rawHost: String, port: UInt16, useTLS: Bool) throws -> ValidatedEndpoint {
    guard port > 0 else {
      throw TransportError.protocolViolation("Invalid port: \(port)")
    }
    let wasBracketed = rawHost.hasPrefix("[") || rawHost.hasSuffix("]")
    let bare: String
    if wasBracketed {
      guard rawHost.hasPrefix("["), rawHost.hasSuffix("]"), rawHost.count >= 2 else {
        throw TransportError.protocolViolation("Malformed bracketed host name '\(rawHost)'")
      }
      bare = String(rawHost.dropFirst().dropLast())
      guard !bare.contains("["), !bare.contains("]") else {
        throw TransportError.protocolViolation("Malformed bracketed host name '\(rawHost)'")
      }
    } else {
      guard !rawHost.contains("["), !rawHost.contains("]") else {
        throw TransportError.protocolViolation("Malformed host name '\(rawHost)'")
      }
      bare = rawHost
    }

    guard !bare.isEmpty else {
      throw TransportError.protocolViolation("Empty host name")
    }
    guard !bare.utf8.contains(0) else {
      throw TransportError.protocolViolation("Host name contains a NUL byte")
    }
    guard !bare.contains("%") else {
      throw TransportError.protocolViolation("Host name must not contain an IPv6 zone ID")
    }
    guard bare.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else {
      throw TransportError.protocolViolation("Host name must contain only visible ASCII characters")
    }

    var addr6 = in6_addr()
    if inet_pton(AF_INET6, bare, &addr6) == 1 {
      var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
      guard inet_ntop(AF_INET6, &addr6, &buf, socklen_t(buf.count)) != nil else {
        throw TransportError.protocolViolation("Invalid IPv6 address in host name")
      }
      let len = buf.firstIndex(of: 0) ?? buf.count
      let canonical = String(decoding: buf[..<len].map { UInt8(bitPattern: $0) }, as: UTF8.self)
      let tlsName: String
      if canonical.contains("."), let lastColon = canonical.lastIndex(of: ":") {
        let bytes = addr6.__u6_addr.__u6_addr8
        let hi = (UInt16(bytes.12) << 8) | UInt16(bytes.13)
        let lo = (UInt16(bytes.14) << 8) | UInt16(bytes.15)
        let prefix = canonical[...lastColon]
        tlsName = "\(prefix)\(String(hi, radix: 16)):\(String(lo, radix: 16))"
      } else {
        tlsName = canonical
      }
      let b = addr6.__u6_addr.__u6_addr8
      let firstTenZero = b.0 == 0 && b.1 == 0 && b.2 == 0 && b.3 == 0 && b.4 == 0
        && b.5 == 0 && b.6 == 0 && b.7 == 0 && b.8 == 0 && b.9 == 0
      let isIPv6Loopback = firstTenZero && b.10 == 0 && b.11 == 0 && b.12 == 0
        && b.13 == 0 && b.14 == 0 && b.15 == 1
      let isIPv4MappedLoopback = firstTenZero && b.10 == 0xFF && b.11 == 0xFF && b.12 == 127
      let loopback = isIPv6Loopback || isIPv4MappedLoopback
      return ValidatedEndpoint(
        kind: .ipv6(canonical: canonical, tlsHostName: tlsName, isLoopback: loopback),
        bareHost: bare,
        tlsHostName: tlsName,
        port: port,
        useTLS: useTLS,
        isLoopback: loopback
      )
    }

    guard !bare.contains(":") else {
      throw TransportError.protocolViolation("Invalid IPv6 host name '\(bare)'")
    }
    guard !wasBracketed else {
      throw TransportError.protocolViolation("Bracketed host name must be a valid IPv6 literal")
    }

    var addr4 = in_addr()
    if inet_pton(AF_INET, bare, &addr4) == 1 {
      var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      if inet_ntop(AF_INET, &addr4, &buf, socklen_t(buf.count)) != nil {
        let len = buf.firstIndex(of: 0) ?? buf.count
        let canonical = String(decoding: buf[..<len].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if canonical == bare {
          let loopback = (UInt32(bigEndian: addr4.s_addr) >> 24) == 127
          return ValidatedEndpoint(
            kind: .ipv4(canonical: bare, isLoopback: loopback),
            bareHost: bare,
            tlsHostName: bare,
            port: port,
            useTLS: useTLS,
            isLoopback: loopback
          )
        }
      }
      throw TransportError.protocolViolation(
        "Host name '\(bare)' is not a canonical dotted-quad IPv4 address"
      )
    }

    // Reject non-canonical IPv4 forms accepted by BSD `inet_aton` / `getaddrinfo` (hex, octal,
    // shorthand integers such as `0x7f000001`, `0x7f.0.0.1`, `0177.0.0.1`, `127.1`, `2130706433`).
    var legacyAddr4 = in_addr()
    if Darwin.inet_aton(bare, &legacyAddr4) != 0 {
      throw TransportError.protocolViolation(
        "Host name '\(bare)' is not a canonical dotted-quad IPv4 address"
      )
    }
    if bare.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2E }) {
      throw TransportError.protocolViolation(
        "Host name '\(bare)' is not a canonical dotted-quad IPv4 address"
      )
    }

    // Validate strict ASCII DNS hostname (RFC 1035 / RFC 1123): rejects `@`, `/`, `?`, `#`,
    // whitespace, control characters, empty labels, and oversized labels.
    let withoutTrailingDot = bare.hasSuffix(".") ? String(bare.dropLast()) : bare
    guard !withoutTrailingDot.isEmpty, withoutTrailingDot.utf8.count <= 253 else {
      throw TransportError.protocolViolation("Invalid DNS host name '\(bare)'")
    }
    let labels = withoutTrailingDot.split(separator: ".", omittingEmptySubsequences: false)
    for label in labels {
      let utf8 = label.utf8
      guard !utf8.isEmpty, utf8.count <= 63 else {
        throw TransportError.protocolViolation("Invalid DNS host name label in '\(bare)'")
      }
      if utf8.first == 0x2D || utf8.last == 0x2D { // '-'
        throw TransportError.protocolViolation("Invalid DNS host name label in '\(bare)'")
      }
      for b in utf8 {
        let isAlpha = (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
        let isDigit = (b >= 0x30 && b <= 0x39)
        if isAlpha || isDigit || b == 0x2D { continue }
        throw TransportError.protocolViolation("Invalid character in host name '\(bare)'")
      }
    }
    if let lastLabel = labels.last {
      let lowerLast = GRPCMetadata.Entry.asciiLowercased(String(lastLabel))
      if lowerLast.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 })
        || (lowerLast.hasPrefix("0x")
          && lowerLast.count > 2
          && lowerLast.dropFirst(2).utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66)
          }) {
        throw TransportError.protocolViolation(
          "Host name '\(bare)' is not a valid DNS name or canonical IPv4 address"
        )
      }
    }

    let lower = GRPCMetadata.Entry.asciiLowercased(withoutTrailingDot)
    let loopback = (lower == "localhost" || lower.hasSuffix(".localhost"))
    return ValidatedEndpoint(
      kind: .dnsName(canonical: bare, isLoopback: loopback),
      bareHost: bare,
      tlsHostName: bare,
      port: port,
      useTLS: useTLS,
      isLoopback: loopback
    )
  }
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

  struct InboundStreamQueue {
    struct QueuedEvent {
      let event: TransportEvent
      let byteCost: Int
    }

    var events: [QueuedEvent?] = []
    var head: Int = 0
    var queuedBytes: Int = 0
    var finished: Bool = false
    var consumerWaiter: CheckedContinuation<TransportEvent?, Never>?
  }

  struct StreamState {
    let streamID: UInt32
    var frameBuffer: GRPCFrameBuffer = .init()
    var sendWindow: Int
    var recvWindow: Int = HTTP2Connection.initialReceiveWindowBytes
    var unackedRecvBytes: Int = 0
    var receivedInitialHeaders: Bool = false
    var interimHeaderCount: Int = 0
    var grpcEncoding: String? = nil
    var httpStatus: Int = 200
    var finished: Bool = false
    var localHalfClosed: Bool = false
    var remoteHalfClosed: Bool = false
    var isWriting: Bool = false
    var writeWaiters: [WriteWaiter] = []
    var maxInboundMessages: Int? = nil
    var deliveredMessageCount: Int = 0
    var decodePausedForBackpressure: Bool = false
    var pendingTrailerMetadata: GRPCMetadata? = nil
    var pendingDataEndStream: Bool = false
    var discardedNon200Bytes: Int = 0
  }

  struct PendingHeaderBlock {
    let streamID: UInt32
    let endStream: Bool
    var buffer: Data
    var continuationCount: Int = 0
  }

  static let maxContinuationFrames: Int = 128
  static let maxInterimHeaderBlocks: Int = 16
  static let maxInFlightControlFrames: Int = 256
  static let maxPeerAnomalyPoints: Int = 1000
  static let maxClosedStreamHistory: Int = 1024
  static let maxLocallyResetGraceFrames: Int = 64
  static let maxNon200DiscardBytes: Int = 64 * 1024
  static let initialReceiveWindowBytes: Int = 4 * 1024 * 1024

  private let queue: DispatchQueue
  let endpoint: ValidatedEndpoint
  let bareHost: String
  let configuration: HTTP2TransportConfiguration
  let nwConnection: NWConnection
  var hpackDecoder: HPACKDecoder

  var nextStreamID: UInt32 = 1
  var streamIDsExhausted: Bool = false
  var streams: [UInt32: StreamState] = [:]
  var streamQueues: [UInt32: InboundStreamQueue] = [:]
  var pendingHeaders: PendingHeaderBlock?
  var receivedServerSettings: Bool = false

  // Flow control & concurrency state (RFC 9113 defaults)
  var peerMaxFrameSize: Int = 16384
  var peerInitialWindowSize: Int = 65535
  var peerMaxConcurrentStreams: Int = .max
  var encoderHeaderTableSize: Int = 4096
  var pendingHeaderTableSizeUpdate: Int?
  var connSendWindow: Int = 65535
  var connRecvWindow: Int = HTTP2Connection.initialReceiveWindowBytes
  var connUnackedRecvBytes: Int = 0

  // Inbound memory budget & CVE-class flood accounting
  var totalBufferedFrameBytes: Int = 0
  var unconsumedDeliveredBytes: Int = 0
  private let inFlightControlCounter = InFlightControlCounter()
  var peerAnomalyPoints: Int = 0
  var locallyResetStreams = BoundedStreamIDHistory(capacity: HTTP2Connection.maxClosedStreamHistory)
  var remotelyClosedStreams = BoundedStreamIDHistory(
    capacity: HTTP2Connection.maxClosedStreamHistory
  )
  var locallyResetGraceFrames: Int = 0

  var effectiveInboundBufferLimit: Int {
    max(configuration.maxConnectionInboundBufferBytes, configuration.maxInboundMessageBytes)
  }

  var totalUnconsumedInboundBytes: Int {
    totalBufferedFrameBytes + unconsumedDeliveredBytes
  }

  var currentInFlightControlFrames: Int {
    inFlightControlCounter.current()
  }

  var nextWaiterID: UInt64 = 1
  var windowWaiters: [WindowWaiter] = []
  var streamSlotWaiters: [StreamSlotWaiter] = []
  var reservedStreamSlots: Int = 0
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
    let validated = try ValidatedEndpoint.parse(
      rawHost: configuration.host,
      port: configuration.port,
      useTLS: configuration.useTLS
    )
    guard let nwPort = NWEndpoint.Port(rawValue: validated.port) else {
      throw TransportError.protocolViolation("Invalid port: \(configuration.port)")
    }

    self.configuration = configuration
    onClosedHandler = onClosed
    endpoint = validated
    bareHost = validated.bareHost
    queue = DispatchQueue(
      label: "com.google.firebase.firestore.h2.\(validated.bareHost):\(validated.port)"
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
        tlsHostName: validated.tlsHostName,
        customRootDER: configuration.customRootCADER,
        verifyQueue: queue
      )
      params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
      if configuration.customRootCADER != nil {
        if #available(iOS 15.0, macOS 12.0, tvOS 15.0, visionOS 1.0, *) {
          let customRootContext = NWParameters
            .PrivacyContext(description: "com.google.firebase.firestore.custom-root")
          params.setPrivacyContext(customRootContext)
        }
      }
    } else {
      params = NWParameters(tls: nil, tcp: tcpOptions)
    }
    Self.configureSystemProxyIfNeeded(
      on: params,
      bareHost: validated.bareHost,
      port: validated.port,
      useTLS: configuration.useTLS
    )

    nwConnection = NWConnection(
      host: NWEndpoint.Host(validated.bareHost),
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

  private static func makeTLSOptions(tlsHostName: String,
                                     customRootDER: Data?,
                                     verifyQueue: DispatchQueue) -> NWProtocolTLS.Options {
    let tlsOptions = NWProtocolTLS.Options()
    let secOpts = tlsOptions.securityProtocolOptions
    sec_protocol_options_set_min_tls_protocol_version(secOpts, .TLSv12)
    // RFC 9113 §9.2.2 & Appendix A: forbid non-PFS RSA key exchange and CBC suites on TLS 1.2
    // while keeping modern TLS 1.3 AEAD suites enabled.
    sec_protocol_options_append_tls_ciphersuite_group(secOpts, .ats)
    // RFC 9113 §9.2.1: HTTP/2 over TLS 1.2 MUST disable renegotiation.
    sec_protocol_options_set_tls_renegotiation_enabled(secOpts, false)
    // Prevent cached session tickets from a different trust policy (e.g. system roots vs pinned
    // custom CA) from skipping `sec_protocol_options_set_verify_block`.
    if customRootDER != nil {
      sec_protocol_options_set_tls_resumption_enabled(secOpts, false)
    }
    sec_protocol_options_add_tls_application_protocol(secOpts, "h2")

    // TRUST BOUNDARY (`SecTrust`): Force offline certificate validation so TLS handshakes never
    // stall on AIA/OCSP fetches, pin SSL hostname policy to `tlsHostName`, restrict anchors to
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
        let policy = SecPolicyCreateSSL(true, tlsHostName as CFString)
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

  /// Applies system or MDM HTTP CONNECT / SOCKS5 proxy configuration on iOS 17+ / macOS 14+ /
  /// tvOS 17+ / visionOS 1+ while honoring loopback exclusions and `CFNetworkCopyProxiesForURL`.
  private static func configureSystemProxyIfNeeded(on params: NWParameters,
                                                   bareHost: String,
                                                   port: UInt16,
                                                   useTLS: Bool) {
    #if canImport(CFNetwork)
      guard #available(iOS 17.0, macOS 14.0, tvOS 17.0, visionOS 1.0, *) else { return }
      guard let rawSettings = CFNetworkCopySystemProxySettings()?
        .takeRetainedValue() as? [String: Any],
        let resolved = resolveProxy(
          bareHost: bareHost,
          port: port,
          useTLS: useTLS,
          settings: rawSettings
        ),
        let nwPort = NWEndpoint.Port(rawValue: resolved.port)
      else {
        return
      }
      let endpoint = NWEndpoint.hostPort(
        host: NWEndpoint.Host(resolved.host),
        port: nwPort
      )
      let proxyConfig: ProxyConfiguration
      switch resolved.kind {
      case .httpConnect:
        proxyConfig = ProxyConfiguration(httpCONNECTProxy: endpoint)
      case .socks5:
        proxyConfig = ProxyConfiguration(socksv5Proxy: endpoint)
      }
      if let username = resolved.username, !username.isEmpty {
        proxyConfig.applyCredential(username: username, password: resolved.password ?? "")
      }
      let privacyContext = NWParameters
        .PrivacyContext(description: "com.google.firebase.firestore.proxy")
      privacyContext.proxyConfigurations = [proxyConfig]
      params.setPrivacyContext(privacyContext)
    #endif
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
    guard !isClosed else {
      throw TransportError.connectionClosed("Connection closed during connect")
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

  private static func mapConnectError(_ error: NWError) -> TransportError {
    if case .tls = error {
      return .tlsFailed("\(error)")
    }
    return .connectionClosed("\(error)")
  }

  private func establishNWConnection() async throws {
    let conn = nwConnection
    let q = queue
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
            Task { await self?.failConnect(Self.mapConnectError(err)) }
          case let .waiting(err):
            conn.stateUpdateHandler = nil
            conn.cancel()
            Task { await self?.failConnect(Self.mapConnectError(err)) }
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
    guard let tlsMeta = nwConnection.metadata(definition: NWProtocolTLS.definition)
      as? NWProtocolTLS.Metadata
    else {
      nwConnection.cancel()
      markClosed()
      throw TransportError.tlsFailed("Missing TLS protocol metadata after handshake")
    }
    let secMeta = tlsMeta.securityProtocolMetadata
    let version = sec_protocol_metadata_get_negotiated_tls_protocol_version(secMeta)
    let cipher = sec_protocol_metadata_get_negotiated_tls_ciphersuite(secMeta)
    switch version {
    case .TLSv13:
      break
    case .TLSv12:
      guard HTTP2FrameCodec.allowedTLS12HTTP2CipherSuites.contains(cipher.rawValue) else {
        nwConnection.cancel()
        markClosed()
        throw TransportError.tlsFailed(
          "Disallowed TLS 1.2 cipher suite 0x\(String(cipher.rawValue, radix: 16)) for HTTP/2"
        )
      }
    default:
      nwConnection.cancel()
      markClosed()
      throw TransportError.tlsFailed(
        "Disallowed negotiated TLS protocol version (\(version.rawValue))"
      )
    }

    var negotiated: String?
    if let cStr = sec_protocol_metadata_get_negotiated_protocol(secMeta) {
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
    drainOrphanInboundConsumerWaiters()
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
    drainOrphanInboundConsumerWaiters()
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
  /// `runReadLoop` on TCP send backpressure, enforcing a strict in-flight control frame cap to
  /// prevent OOM under stalled-read `PING`/`SETTINGS`/`RST_STREAM` floods
  /// (CVE-2019-9512/9514/9515).
  func enqueueControlFrame(_ data: Data, countTowardLimit: Bool = true) {
    guard !isClosed else { return }
    let counter = inFlightControlCounter
    if countTowardLimit {
      guard counter.tryIncrement(limit: Self.maxInFlightControlFrames) else {
        sendGoawayBestEffort(errorCode: 0xB, debug: "Control frame send queue overflow")
        closeWithStatus(
          GRPCStatus(
            code: .unavailable,
            message: "HTTP/2 control frame send queue limit exceeded"
          )
        )
        return
      }
    }
    nwConnection.send(
      content: data,
      completion: .contentProcessed { [weak self] err in
        if countTowardLimit {
          counter.decrement()
        }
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
      HTTP2FrameCodec.encodeGoaway(lastStreamID: 0, errorCode: errorCode, debugMessage: debug),
      countTowardLimit: false
    )
  }

  func rawSend(_ data: Data) async throws {
    guard !isClosed else {
      throw TransportError.connectionClosed("Connection closed")
    }
    let conn = nwConnection
    do {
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
    } catch {
      handleConnectionFailure(error)
      throw error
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
      let remaining = readBuffer.count - readOffset
      if readBuffer.capacity > 256 * 1024, remaining < 65536 {
        readBuffer = Array(readBuffer[readOffset...])
      } else {
        readBuffer.removeFirst(readOffset)
      }
      readOffset = 0
    }
    return slice
  }

  /// Returns whether a non-zero `streamID` is in the RFC 9113 `idle` state: either a
  /// server-initiated even stream ID (forbidden with `SETTINGS_ENABLE_PUSH = 0`) or a
  /// client-initiated odd stream ID not yet allocated.
  private func isIdleStream(_ streamID: UInt32) -> Bool {
    streamID % 2 == 0 || (!streamIDsExhausted && streamID >= nextStreamID)
  }

  private func recordPeerAnomaly(points: Int) throws {
    peerAnomalyPoints += points
    if peerAnomalyPoints >= Self.maxPeerAnomalyPoints {
      sendGoawayBestEffort(errorCode: 0xB, debug: "Excessive control or empty frames")
      throw TransportError.protocolViolation(
        "Peer exceeded HTTP/2 control/empty frame anomaly budget (\(peerAnomalyPoints))"
      )
    }
  }

  private func rechargePeerAnomaly(points: Int) {
    if peerAnomalyPoints > 0 {
      peerAnomalyPoints = max(0, peerAnomalyPoints - points)
    }
  }

  private func recordLocallyResetGraceFrame(streamID: UInt32, kind: String) throws {
    locallyResetGraceFrames += 1
    try recordPeerAnomaly(points: 20)
    if locallyResetGraceFrames > Self.maxLocallyResetGraceFrames {
      sendGoawayBestEffort(errorCode: 0xB, debug: "Excessive frames on reset stream")
      throw TransportError.protocolViolation(
        "Peer exceeded grace limit for \(kind) frames on locally reset stream \(streamID)"
      )
    }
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
      try recordPeerAnomaly(points: 10)
      return // Ignore unknown extension frame types per RFC 9113 §4.1 within anomaly budget.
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
      try recordPeerAnomaly(points: 10)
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
      try recordPeerAnomaly(points: 5)
      return
    }
    guard payload.count % 6 == 0 else {
      sendGoawayBestEffort(errorCode: 0x6, debug: "SETTINGS payload not multiple of 6")
      throw TransportError.protocolViolation(
        "SETTINGS payload length \(payload.count) is not a multiple of 6"
      )
    }

    if receivedServerSettings {
      // Mid-connection SETTINGS flood protection (CVE-2019-9515).
      try recordPeerAnomaly(points: 20)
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
      // Unsolicited peer PING flood protection (CVE-2019-9512).
      try recordPeerAnomaly(points: 10)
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
      } else {
        try recordPeerAnomaly(points: 10)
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
    if streamID != 0, isIdleStream(streamID) {
      sendGoawayBestEffort(errorCode: 0x1, debug: "WINDOW_UPDATE on idle stream")
      throw TransportError.protocolViolation("WINDOW_UPDATE frame on idle stream \(streamID)")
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
      if streams[streamID] != nil {
        locallyResetStreams.insert(streamID)
        enqueueControlFrame(HTTP2FrameCodec.encodeRstStream(streamID: streamID, errorCode: 0x1))
        finishStream(
          streamID: streamID,
          status: GRPCStatus(code: .internal, message: "Stream WINDOW_UPDATE with zero increment"),
          fromRemote: true
        )
      } else if locallyResetStreams.contains(streamID) {
        // Never emit duplicate RST_STREAM for an already-reset stream (CVE-2019-9514).
        try recordLocallyResetGraceFrame(streamID: streamID, kind: "WINDOW_UPDATE(0)")
      } else {
        sendGoawayBestEffort(errorCode: 0x1, debug: "Zero WINDOW_UPDATE on closed stream")
        throw TransportError.protocolViolation(
          "Stream WINDOW_UPDATE with zero increment on closed stream \(streamID)"
        )
      }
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
        locallyResetStreams.insert(streamID)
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
    } else {
      // RFC 9113 §5.1 permits late WINDOW_UPDATE on closed streams, but charge anomaly budget
      // against closed-stream floods.
      try recordPeerAnomaly(points: 20)
    }
  }

  private func handleHeadersFrame(flags: UInt8, streamID: UInt32, payload: [UInt8]) throws {
    guard streamID != 0 else {
      sendGoawayBestEffort(errorCode: 0x1, debug: "HEADERS on stream 0")
      throw TransportError.protocolViolation("HEADERS frame on stream 0")
    }
    if isIdleStream(streamID) {
      sendGoawayBestEffort(errorCode: 0x1, debug: "HEADERS on idle stream")
      throw TransportError.protocolViolation("HEADERS frame on idle stream \(streamID)")
    }
    if let existing = streams[streamID] {
      if existing.remoteHalfClosed || existing.finished {
        sendGoawayBestEffort(errorCode: 0x5, debug: "HEADERS on closed stream")
        throw TransportError.protocolViolation("HEADERS frame on closed stream \(streamID)")
      }
    } else if !locallyResetStreams.contains(streamID) {
      // RFC 9113 §5.1: HEADERS received after remote END_STREAM or RST_STREAM is STREAM_CLOSED.
      sendGoawayBestEffort(errorCode: 0x5, debug: "HEADERS on closed stream")
      throw TransportError.protocolViolation("HEADERS frame on closed stream \(streamID)")
    } else {
      try recordLocallyResetGraceFrame(streamID: streamID, kind: "HEADERS")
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

  private func flushRecvWindowUpdatesIfAllowed(streamID: UInt32?) {
    guard !isClosed else { return }
    guard totalUnconsumedInboundBytes < effectiveInboundBufferLimit else { return }

    var combined = Data()
    if connUnackedRecvBytes >= 32768 {
      let inc = connUnackedRecvBytes
      connUnackedRecvBytes = 0
      connRecvWindow += inc
      combined.append(HTTP2FrameCodec.encodeWindowUpdate(streamID: 0, increment: inc))
    }
    if let sid = streamID,
       let st = streams[sid],
       !st.finished,
       !st.remoteHalfClosed,
       st.unackedRecvBytes >= 32768 {
      let inc = st.unackedRecvBytes
      streams[sid]?.unackedRecvBytes = 0
      streams[sid]?.recvWindow += inc
      combined.append(HTTP2FrameCodec.encodeWindowUpdate(streamID: sid, increment: inc))
    }
    if !combined.isEmpty {
      enqueueControlFrame(combined)
    }
  }

  private func flushAllEligibleRecvWindowUpdates() {
    guard !isClosed else { return }
    guard totalUnconsumedInboundBytes < effectiveInboundBufferLimit else { return }

    var combined = Data()
    if connUnackedRecvBytes >= 32768 {
      let inc = connUnackedRecvBytes
      connUnackedRecvBytes = 0
      connRecvWindow += inc
      combined.append(HTTP2FrameCodec.encodeWindowUpdate(streamID: 0, increment: inc))
    }
    for sid in Array(streams.keys) {
      guard let st = streams[sid],
            !st.finished,
            !st.remoteHalfClosed,
            st.unackedRecvBytes >= 32768
      else { continue }
      let inc = st.unackedRecvBytes
      streams[sid]?.unackedRecvBytes = 0
      streams[sid]?.recvWindow += inc
      combined.append(HTTP2FrameCodec.encodeWindowUpdate(streamID: sid, increment: inc))
    }
    if !combined.isEmpty {
      enqueueControlFrame(combined)
    }
  }

  private func handleDataFrame(flags: UInt8, streamID: UInt32, payload: [UInt8]) throws {
    guard streamID != 0 else {
      sendGoawayBestEffort(errorCode: 0x1, debug: "DATA on stream 0")
      throw TransportError.protocolViolation("DATA frame on stream 0")
    }
    if isIdleStream(streamID) {
      sendGoawayBestEffort(errorCode: 0x1, debug: "DATA on idle stream")
      throw TransportError.protocolViolation("DATA frame on idle stream \(streamID)")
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

    // RFC 9113 §6.9.1: Enforce advertised connection receive flow-control window.
    if rawLen > 0 {
      connRecvWindow -= rawLen
      if connRecvWindow < 0 {
        sendGoawayBestEffort(errorCode: 0x3, debug: "Connection receive window exceeded")
        throw TransportError.protocolViolation("Peer exceeded connection receive window")
      }
    }

    guard let st = streams[streamID], !st.finished else {
      if locallyResetStreams.contains(streamID) {
        try recordLocallyResetGraceFrame(streamID: streamID, kind: "DATA")
        if rawLen > 0 {
          connUnackedRecvBytes += rawLen
          flushRecvWindowUpdatesIfAllowed(streamID: nil)
        }
        return
      }
      // RFC 9113 §5.1: DATA on a remotely-closed stream is a STREAM_CLOSED error and must never
      // replenish flow-control windows.
      sendGoawayBestEffort(errorCode: 0x5, debug: "DATA on closed stream")
      throw TransportError.protocolViolation("DATA frame on closed stream \(streamID)")
    }

    if st.remoteHalfClosed {
      sendGoawayBestEffort(errorCode: 0x5, debug: "DATA on half-closed(remote) stream")
      throw TransportError.protocolViolation("DATA frame on half-closed(remote) stream \(streamID)")
    }

    if rawLen > 0 {
      streams[streamID]!.recvWindow -= rawLen
      if streams[streamID]!.recvWindow < 0 {
        if !endStream {
          locallyResetStreams.insert(streamID)
          enqueueControlFrame(HTTP2FrameCodec.encodeRstStream(streamID: streamID, errorCode: 0x3))
        }
        finishStream(
          streamID: streamID,
          status: GRPCStatus(code: .internal, message: "Peer exceeded stream receive window"),
          fromRemote: true
        )
        connUnackedRecvBytes += rawLen
        flushRecvWindowUpdatesIfAllowed(streamID: nil)
        return
      }
    }

    if start == end, !endStream {
      try recordPeerAnomaly(points: 10)
    }

    guard st.receivedInitialHeaders else {
      if !endStream {
        locallyResetStreams.insert(streamID)
        enqueueControlFrame(HTTP2FrameCodec.encodeRstStream(streamID: streamID, errorCode: 0x1))
      }
      finishStream(
        streamID: streamID,
        status: GRPCStatus(code: .internal, message: "Received DATA before initial HEADERS"),
        fromRemote: true
      )
      if rawLen > 0 {
        connUnackedRecvBytes += rawLen
        flushRecvWindowUpdatesIfAllowed(streamID: nil)
      }
      return
    }

    if start < end {
      if st.httpStatus == 200 {
        rechargePeerAnomaly(points: 2)
        let beforeUnread = streams[streamID]?.frameBuffer.unreadByteCount ?? 0
        streams[streamID]?.frameBuffer.append(Data(payload[start ..< end]))
        let afterUnread = streams[streamID]?.frameBuffer.unreadByteCount ?? 0
        totalBufferedFrameBytes += (afterUnread - beforeUnread)
        if deliverDecodedGRPCFrames(for: streamID, remoteEndStream: endStream) {
          if rawLen > 0 {
            connUnackedRecvBytes += rawLen
            flushRecvWindowUpdatesIfAllowed(streamID: nil)
          }
          return
        }
      } else {
        let bodyBytes = end - start
        streams[streamID]?.discardedNon200Bytes += bodyBytes
        if let discarded = streams[streamID]?.discardedNon200Bytes,
           discarded > Self.maxNon200DiscardBytes {
          if !endStream {
            locallyResetStreams.insert(streamID)
            enqueueControlFrame(HTTP2FrameCodec.encodeRstStream(streamID: streamID, errorCode: 0x8))
          }
          finishStream(
            streamID: streamID,
            status: GRPCStatus(
              code: HTTP2FrameCodec.grpcCodeFromHTTPStatus(st.httpStatus),
              message: "HTTP \(st.httpStatus) body exceeded \(Self.maxNon200DiscardBytes) bytes"
            ),
            fromRemote: true
          )
          if rawLen > 0 {
            connUnackedRecvBytes += rawLen
            flushRecvWindowUpdatesIfAllowed(streamID: nil)
          }
          return
        }
      }
    }

    // Credit-gated flow-control replenishment: replenish connection and stream windows eagerly
    // while under `effectiveInboundBufferLimit` (preserving 17 MiB single-message throughput and
    // full-duplex Watch/Write liveness), and withhold `WINDOW_UPDATE` once backpressured so a
    // malicious or fast peer cannot exhaust heap memory via unbounded `AsyncStream` buffering or
    // 1000:1 gzip amplification.
    if rawLen > 0 {
      connUnackedRecvBytes += rawLen
      if !endStream, streams[streamID] != nil {
        streams[streamID]?.unackedRecvBytes += rawLen
      }
      flushRecvWindowUpdatesIfAllowed(streamID: endStream ? nil : streamID)
    }

    if endStream, let cur = streams[streamID], !cur.finished {
      if cur.decodePausedForBackpressure, cur.frameBuffer.unreadByteCount > 0 {
        streams[streamID]?.remoteHalfClosed = true
        streams[streamID]?.pendingDataEndStream = true
        return
      }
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

  private func handleRstStreamFrame(streamID: UInt32, payload: [UInt8]) throws {
    guard streamID != 0 else {
      sendGoawayBestEffort(errorCode: 0x1, debug: "RST_STREAM on stream 0")
      throw TransportError.protocolViolation("RST_STREAM frame on stream 0")
    }
    guard payload.count == 4 else {
      sendGoawayBestEffort(errorCode: 0x6, debug: "Invalid RST_STREAM length")
      throw TransportError.protocolViolation("RST_STREAM payload length \(payload.count) != 4")
    }
    if isIdleStream(streamID) {
      sendGoawayBestEffort(errorCode: 0x1, debug: "RST_STREAM on idle stream")
      throw TransportError.protocolViolation("RST_STREAM frame on idle stream \(streamID)")
    }
    guard streams[streamID] != nil else {
      // RFC 9113 §5.1 / §8.1 permits a late RST_STREAM on a recently closed stream, but charge the
      // anomaly budget against closed-stream RST_STREAM floods.
      try recordPeerAnomaly(points: 20)
      return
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
    let failCode: GRPCStatusCode
    switch errCode {
    case 0xB:
      failCode = .resourceExhausted
    case 0xC:
      failCode = .permissionDenied
    default:
      failCode = .unavailable
    }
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
        locallyResetStreams.insert(block.streamID)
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

    rechargePeerAnomaly(points: 5)
    let metadata = GRPCMetadata(decoded)
    if isInitial {
      applyInitialResponseHeaders(
        block: block,
        state: &st,
        httpCode: validatedStatus ?? 0,
        metadata: metadata
      )
    } else if st.decodePausedForBackpressure, st.frameBuffer.unreadByteCount > 0 {
      // Trailers arrived while compressed frames remain queued under inbound backpressure; mark
      // the stream half-closed(remote) and deliver trailers once buffered frames drain.
      st.remoteHalfClosed = true
      st.pendingTrailerMetadata = metadata
      streams[block.streamID] = st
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
          locallyResetStreams.insert(block.streamID)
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
        locallyResetStreams.insert(block.streamID)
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

    streams[block.streamID] = st
    enqueueInboundEvent(streamID: block.streamID, event: .initialHeaders(metadata), byteCost: 0)

    if block.endStream {
      finishStreamWithTrailers(streamID: block.streamID, state: st, metadata: metadata)
    }
  }
}

extension HTTP2Connection {
  // MARK: - Stream Open, Serialized Writes & Cancellation

  func openStream(path: String,
                  metadata: GRPCMetadata,
                  initialPayload: Data?,
                  endStreamAfterInitial: Bool,
                  maxInboundMessages: Int? = nil) async throws -> HTTP2StreamHandle {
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
    streamQueues[sid] = InboundStreamQueue()
    let dropGuard = StreamDropGuard(connection: self, streamID: sid)
    let incoming = AsyncStream<TransportEvent>(
      unfolding: {
        await dropGuard.nextEvent()
      },
      onCancel: { [weak self] in
        Task { [weak self] in
          await self?.cancelStream(streamID: sid)
        }
      }
    )
    streams[sid] = StreamState(
      streamID: sid,
      sendWindow: peerInitialWindowSize,
      localHalfClosed: endStreamAfterInitial,
      isWriting: true,
      maxInboundMessages: maxInboundMessages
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
        totalBufferedFrameBytes = max(
          0,
          totalBufferedFrameBytes - removed.frameBuffer.unreadByteCount
        )
        failWindowWaiters(for: sid, error: error)
        failWriteWaiters(removed.writeWaiters, error: error)
        discardAndFinishInboundQueue(streamID: sid)
        wakeNextStreamSlotWaiterIfAvailable()
        if headersTransmitted, !isClosed {
          locallyResetStreams.insert(sid)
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
    guard HTTP2FrameCodec.isValidGRPCPath(path) else {
      throw TransportError.protocolViolation("Invalid outbound gRPC :path '\(path)'")
    }

    var headers: [(name: String, value: String)] = [
      (":method", "POST"),
      (":scheme", configuration.useTLS ? "https" : "http"),
      (":path", path),
      (":authority", endpoint.authority),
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
      guard !HTTP2FrameCodec.isForbiddenCallerMetadataHeader(entry.name) else {
        throw TransportError.protocolViolation(
          "Caller metadata must not specify transport-managed header '\(entry.name)'"
        )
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

  func cancelStreamIfUnfinished(streamID: UInt32) {
    if streams[streamID] != nil {
      performCancelStream(streamID: streamID)
    } else if streamQueues[streamID] != nil {
      discardAndFinishInboundQueue(streamID: streamID)
      resumeInboundFlowIfNeeded()
    }
  }

  private func performCancelStream(streamID: UInt32) {
    guard let st = streams.removeValue(forKey: streamID) else {
      if streamQueues[streamID] != nil {
        discardAndFinishInboundQueue(streamID: streamID)
        resumeInboundFlowIfNeeded()
      }
      return
    }
    totalBufferedFrameBytes = max(0, totalBufferedFrameBytes - st.frameBuffer.unreadByteCount)
    let cancelErr = TransportError.connectionClosed("Stream cancelled")
    failWindowWaiters(for: streamID, error: cancelErr)
    failWriteWaiters(st.writeWaiters, error: cancelErr)
    wakeNextStreamSlotWaiterIfAvailable()
    if !st.finished {
      closeInboundQueue(
        streamID: streamID,
        status: GRPCStatus(code: .cancelled, message: "Cancelled"),
        dropBufferedEvents: true
      )
    } else {
      discardAndFinishInboundQueue(streamID: streamID)
    }
    if !isClosed && !st.remoteHalfClosed {
      locallyResetStreams.insert(streamID)
      enqueueControlFrame(HTTP2FrameCodec.encodeRstStream(streamID: streamID, errorCode: 0x8))
    }
    resumeInboundFlowIfNeeded()
    if goawayReceived || streamIDsExhausted, streams.isEmpty {
      shutdown()
    }
  }

  // MARK: - Credit-Tracked Inbound Event Queues & Backpressure Resumption

  func enqueueInboundEvent(streamID: UInt32, event: TransportEvent, byteCost: Int) {
    guard var q = streamQueues[streamID], !q.finished else { return }
    if let waiter = q.consumerWaiter {
      q.consumerWaiter = nil
      streamQueues[streamID] = q
      waiter.resume(returning: event)
      return
    }
    q.events.append(.init(event: event, byteCost: byteCost))
    q.queuedBytes += byteCost
    unconsumedDeliveredBytes += byteCost
    streamQueues[streamID] = q
  }

  func closeInboundQueue(streamID: UInt32, status: GRPCStatus, dropBufferedEvents: Bool) {
    guard var q = streamQueues[streamID] else { return }
    if dropBufferedEvents, q.queuedBytes > 0 {
      unconsumedDeliveredBytes = max(0, unconsumedDeliveredBytes - q.queuedBytes)
      q.queuedBytes = 0
      q.events.removeAll(keepingCapacity: false)
      q.head = 0
    }
    if q.finished {
      if let waiter = q.consumerWaiter {
        q.consumerWaiter = nil
        streamQueues[streamID] = q
        waiter.resume(returning: nil)
      }
      return
    }
    q.finished = true
    if let waiter = q.consumerWaiter {
      q.consumerWaiter = nil
      streamQueues.removeValue(forKey: streamID)
      waiter.resume(returning: .closed(status))
      return
    }
    q.events.append(.init(event: .closed(status), byteCost: 0))
    streamQueues[streamID] = q
  }

  func discardAndFinishInboundQueue(streamID: UInt32) {
    guard var q = streamQueues.removeValue(forKey: streamID) else { return }
    if q.queuedBytes > 0 {
      unconsumedDeliveredBytes = max(0, unconsumedDeliveredBytes - q.queuedBytes)
      q.queuedBytes = 0
    }
    if let waiter = q.consumerWaiter {
      q.consumerWaiter = nil
      waiter.resume(returning: nil)
    }
  }

  func dequeueInboundEvent(streamID: UInt32) async -> TransportEvent? {
    if Task.isCancelled {
      cancelStreamIfUnfinished(streamID: streamID)
      return nil
    }
    if var q = streamQueues[streamID] {
      if q.head < q.events.count, let item = q.events[q.head] {
        q.events[q.head] = nil
        q.head += 1
        if item.byteCost > 0 {
          q.queuedBytes = max(0, q.queuedBytes - item.byteCost)
          unconsumedDeliveredBytes = max(0, unconsumedDeliveredBytes - item.byteCost)
        }
        if q.head >= q.events.count {
          q.events.removeAll(keepingCapacity: false)
          q.head = 0
          if q.finished {
            streamQueues.removeValue(forKey: streamID)
          } else {
            streamQueues[streamID] = q
          }
        } else {
          if q.head >= 64, q.head >= q.events.count / 2 {
            q.events.removeFirst(q.head)
            q.head = 0
          }
          streamQueues[streamID] = q
        }
        if item.byteCost > 0 {
          resumeInboundFlowIfNeeded()
        }
        return item.event
      }
      if q.finished {
        streamQueues.removeValue(forKey: streamID)
        return nil
      }
    } else {
      return nil
    }

    return await withTaskCancellationHandler {
      await withCheckedContinuation { (cont: CheckedContinuation<TransportEvent?, Never>) in
        if Task.isCancelled {
          cont.resume(returning: nil)
          return
        }
        guard var q = streamQueues[streamID] else {
          cont.resume(returning: nil)
          return
        }
        if q.head < q.events.count, let item = q.events[q.head] {
          q.events[q.head] = nil
          q.head += 1
          if item.byteCost > 0 {
            q.queuedBytes = max(0, q.queuedBytes - item.byteCost)
            unconsumedDeliveredBytes = max(0, unconsumedDeliveredBytes - item.byteCost)
          }
          if q.head >= q.events.count {
            q.events.removeAll(keepingCapacity: false)
            q.head = 0
            if q.finished {
              streamQueues.removeValue(forKey: streamID)
            } else {
              streamQueues[streamID] = q
            }
          } else {
            if q.head >= 64, q.head >= q.events.count / 2 {
              q.events.removeFirst(q.head)
              q.head = 0
            }
            streamQueues[streamID] = q
          }
          if item.byteCost > 0 {
            resumeInboundFlowIfNeeded()
          }
          cont.resume(returning: item.event)
          return
        }
        if q.finished {
          streamQueues.removeValue(forKey: streamID)
          cont.resume(returning: nil)
          return
        }
        q.consumerWaiter = cont
        streamQueues[streamID] = q
      }
    } onCancel: {
      Task { [weak self] in
        await self?.cancelInboundConsumerWaiter(streamID: streamID)
      }
    }
  }

  private func cancelInboundConsumerWaiter(streamID: UInt32) {
    if var q = streamQueues[streamID], let waiter = q.consumerWaiter {
      q.consumerWaiter = nil
      streamQueues[streamID] = q
      waiter.resume(returning: nil)
    }
    cancelStreamIfUnfinished(streamID: streamID)
  }

  private func resumeInboundFlowIfNeeded() {
    guard !isClosed else { return }
    // First resume any streams whose frame decoding was paused for inbound backpressure.
    for sid in Array(streams.keys).sorted() {
      guard totalUnconsumedInboundBytes < effectiveInboundBufferLimit else { break }
      guard let st = streams[sid], !st.finished, st.decodePausedForBackpressure else { continue }
      streams[sid]?.decodePausedForBackpressure = false
      let remoteClosed = st.remoteHalfClosed
      if deliverDecodedGRPCFrames(for: sid, remoteEndStream: remoteClosed) {
        continue
      }
      if let updated = streams[sid], !updated.finished, !updated.decodePausedForBackpressure {
        if let pendingTrailers = updated.pendingTrailerMetadata {
          streams[sid]?.pendingTrailerMetadata = nil
          finishStreamWithTrailers(streamID: sid, state: updated, metadata: pendingTrailers)
        } else if updated.pendingDataEndStream {
          let code: GRPCStatusCode =
            updated.httpStatus == 200
              ? .internal
              : HTTP2FrameCodec.grpcCodeFromHTTPStatus(updated.httpStatus)
          let msg =
            updated.httpStatus == 200
              ? "Missing grpc-status trailer on DATA(END_STREAM)"
              : "HTTP \(updated.httpStatus)"
          finishStream(
            streamID: sid,
            status: GRPCStatus(code: code, message: msg),
            fromRemote: true
          )
        }
      }
    }
    flushAllEligibleRecvWindowUpdates()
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
    totalBufferedFrameBytes = max(0, totalBufferedFrameBytes - st.frameBuffer.unreadByteCount)
    if fromRemote {
      remotelyClosedStreams.insert(streamID)
      if openingStreamIDs.contains(streamID) {
        openingStreamsFinishedRemotely.insert(streamID)
      }
    }
    let closedErr = TransportError.connectionClosed("Stream closed")
    failWindowWaiters(for: streamID, error: closedErr)
    failWriteWaiters(st.writeWaiters, error: closedErr)
    wakeNextStreamSlotWaiterIfAvailable()
    guard !st.finished else { return }
    st.finished = true
    closeInboundQueue(streamID: streamID, status: status, dropBufferedEvents: false)
    if !isClosed {
      resumeInboundFlowIfNeeded()
    }
    if goawayReceived || streamIDsExhausted, streams.isEmpty {
      shutdown()
    }
  }

  /// Decodes and yields buffered gRPC frames; returns `true` if the stream failed and closed.
  func deliverDecodedGRPCFrames(for streamID: UInt32, remoteEndStream: Bool) -> Bool {
    while true {
      guard let st = streams[streamID], !st.finished else { return true }
      guard st.frameBuffer.unreadByteCount >= 5 else { return false }

      // Enforce unary cardinality BEFORE decoding or decompressing a second gRPC frame so an
      // attacker cannot force 1000:1 gzip decompression of extra messages on a unary RPC.
      if let maxMsgs = st.maxInboundMessages, st.deliveredMessageCount >= maxMsgs {
        failLocalStreamDecode(
          streamID: streamID,
          remoteEndStream: remoteEndStream,
          status: GRPCStatus(
            code: .unimplemented,
            message: "Unary RPC received multiple response messages"
          )
        )
        return true
      }

      // Credit-gated inbound decompression backpressure: once at least one message is already
      // delivered for forward progress and connection-wide unconsumed bytes reach
      // `effectiveInboundBufferLimit`, pause further decompression until the consumer drains.
      if st.deliveredMessageCount > 0,
         totalUnconsumedInboundBytes >= effectiveInboundBufferLimit {
        streams[streamID]?.decodePausedForBackpressure = true
        return false
      }

      let beforeUnread = st.frameBuffer.unreadByteCount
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
      let afterUnread = streams[streamID]?.frameBuffer.unreadByteCount ?? 0
      totalBufferedFrameBytes = max(0, totalBufferedFrameBytes + (afterUnread - beforeUnread))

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
      streams[streamID]?.deliveredMessageCount += 1
      enqueueInboundEvent(
        streamID: streamID,
        event: .message(payloadToYield),
        byteCost: payloadToYield.count
      )
    }
  }

  private func failLocalStreamDecode(streamID: UInt32,
                                     remoteEndStream: Bool,
                                     status: GRPCStatus) {
    if !remoteEndStream {
      locallyResetStreams.insert(streamID)
      enqueueControlFrame(HTTP2FrameCodec.encodeRstStream(streamID: streamID, errorCode: 0x8))
    }
    finishStream(streamID: streamID, status: status, fromRemote: true)
  }

  private func drainOrphanInboundConsumerWaiters() {
    for sid in Array(streamQueues.keys) {
      if var q = streamQueues[sid], let waiter = q.consumerWaiter {
        q.consumerWaiter = nil
        q.finished = true
        streamQueues[sid] = q
        waiter.resume(returning: nil)
      }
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
    drainOrphanInboundConsumerWaiters()
  }
}

extension HTTP2Connection {
  enum ResolvedProxyKind: Sendable, Equatable {
    case httpConnect
    case socks5
  }

  struct ResolvedProxy: Sendable, Equatable {
    let kind: ResolvedProxyKind
    let host: String
    let port: UInt16
    let username: String?
    let password: String?
  }

  /// Validates `bareHost` for TLS certificate hostname verification and rewrites IPv4-mapped IPv6
  /// literals (such as `::ffff:127.0.0.1`) to all-hex form (`::ffff:7f00:1`) so Apple's
  /// `SecPolicyCreateSSL` matches certificate IP SANs (mirroring C++ `ExtractTlsHostName`).
  static func tlsHostName(for bareHost: String) throws -> String {
    try ValidatedEndpoint.parse(rawHost: bareHost, port: 443, useTLS: true).tlsHostName
  }

  /// Returns whether `rawHost` refers to a loopback address (`localhost`, `*.localhost`,
  /// `127.0.0.0/8`, `::1`, or IPv4-mapped IPv6 `::ffff:127.0.0.0/104`).
  static func isLoopbackHost(_ rawHost: String) -> Bool {
    let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let parsed = try? ValidatedEndpoint.parse(rawHost: trimmed, port: 443, useTLS: true)
    else {
      return false
    }
    return parsed.isLoopback
  }

  #if canImport(CFNetwork)
    /// Resolves the first applicable system proxy entry for `(bareHost, port, useTLS)` using
    /// `CFNetworkCopyProxiesForURL`, honoring loopback/`*.localhost`/`*.local` exclusions,
    /// `ExceptionsList`, `ExcludeSimpleHostnames`, and platform HTTP/HTTPS/SOCKS rules.
    static func resolveProxy(bareHost: String,
                             port: UInt16,
                             useTLS: Bool,
                             settings: [String: Any]) -> ResolvedProxy? {
      let trimmed = bareHost.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let endpoint = try? ValidatedEndpoint.parse(
        rawHost: trimmed,
        port: port,
        useTLS: useTLS
      ) else {
        return nil
      }

      let lower = GRPCMetadata.Entry.asciiLowercased(endpoint.bareHost)
      let withoutTrailingDot = lower.hasSuffix(".") ? String(lower.dropLast()) : lower
      if endpoint.isLoopback || withoutTrailingDot.hasSuffix(".local") {
        return nil
      }

      let scheme = useTLS ? "https" : "http"
      let urlHost = endpoint.bareHost.contains(":") ? "[\(endpoint.bareHost)]" : endpoint.bareHost
      guard let targetURL = URL(string: "\(scheme)://\(urlHost):\(port)"),
            targetURL.host != nil
      else {
        return nil
      }

      let proxies = CFNetworkCopyProxiesForURL(
        targetURL as CFURL,
        settings as CFDictionary
      ).takeRetainedValue() as? [[String: Any]] ?? []

      let typeKey = kCFProxyTypeKey as String
      let hostKey = kCFProxyHostNameKey as String
      let portKey = kCFProxyPortNumberKey as String
      let userKey = kCFProxyUsernameKey as String
      let passKey = kCFProxyPasswordKey as String
      let typeNone = kCFProxyTypeNone as String
      let typeHTTP = kCFProxyTypeHTTP as String
      let typeHTTPS = kCFProxyTypeHTTPS as String
      let typeSOCKS = kCFProxyTypeSOCKS as String

      for entry in proxies {
        guard let proxyType = entry[typeKey] as? String else { continue }
        if proxyType == typeNone {
          return nil
        }
        let kind: ResolvedProxyKind
        if proxyType == typeHTTPS || proxyType == typeHTTP {
          kind = .httpConnect
        } else if proxyType == typeSOCKS {
          kind = .socks5
        } else {
          continue
        }
        guard let rawProxyHost = entry[hostKey] as? String,
              let portNum = (entry[portKey] as? NSNumber)?.intValue,
              portNum > 0, portNum <= Int(UInt16.max)
        else {
          continue
        }
        let trimmedProxyHost = rawProxyHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let validatedProxy = try? ValidatedEndpoint.parse(
          rawHost: trimmedProxyHost,
          port: UInt16(portNum),
          useTLS: false
        ) else {
          continue
        }
        let username = entry[userKey] as? String
        let password = entry[passKey] as? String
        return ResolvedProxy(
          kind: kind,
          host: validatedProxy.bareHost,
          port: validatedProxy.port,
          username: username,
          password: password
        )
      }
      return nil
    }
  #endif
}
