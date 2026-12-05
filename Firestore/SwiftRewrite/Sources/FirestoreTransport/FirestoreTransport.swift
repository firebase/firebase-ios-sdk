import Foundation

/// Canonical gRPC status codes (0..16).
public enum GRPCStatusCode: Int32, Sendable, Equatable, Hashable {
  case ok = 0
  case cancelled = 1
  case unknown = 2
  case invalidArgument = 3
  case deadlineExceeded = 4
  case notFound = 5
  case alreadyExists = 6
  case permissionDenied = 7
  case resourceExhausted = 8
  case failedPrecondition = 9
  case aborted = 10
  case outOfRange = 11
  case unimplemented = 12
  case `internal` = 13
  case unavailable = 14
  case dataLoss = 15
  case unauthenticated = 16
}

public struct GRPCStatus: Error, Sendable, Equatable {
  public let code: GRPCStatusCode
  public let message: String
  public let trailers: GRPCMetadata

  public init(
    code: GRPCStatusCode,
    message: String = "",
    trailers: GRPCMetadata = GRPCMetadata()
  ) {
    self.code = code
    self.message = message
    self.trailers = trailers
  }

  public var isOK: Bool { code == .ok }
}

public struct GRPCMetadata: Sendable, Equatable {
  public struct Entry: Sendable, Equatable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
      self.name = name.lowercased()
      self.value = value
    }
  }

  public var entries: [Entry]

  public init(_ entries: [Entry] = []) {
    self.entries = entries
  }

  public init(_ pairs: [(String, String)]) {
    self.entries = pairs.map { Entry(name: $0.0, value: $0.1) }
  }

  public func firstValue(for name: String) -> String? {
    let lower = name.lowercased()
    return entries.first(where: { $0.name == lower })?.value
  }

  public func values(for name: String) -> [String] {
    let lower = name.lowercased()
    return entries.filter { $0.name == lower }.map(\.value)
  }

  public mutating func append(name: String, value: String) {
    entries.append(Entry(name: name, value: value))
  }
}

public enum TransportEvent: Sendable, Equatable {
  case initialHeaders(GRPCMetadata)
  case message(Data)
  case closed(GRPCStatus)
}

/// Bidirectional gRPC stream handle exposed by `FirestoreTransport`.
public protocol TransportBidiStream: Sendable {
  func send(_ payload: Data) async throws
  func halfClose() async
  func cancel() async
  var incoming: AsyncStream<TransportEvent> { get }
}

/// Server-streaming gRPC handle exposed by `FirestoreTransport`.
public protocol TransportServerStream: Sendable {
  func cancel() async
  var incoming: AsyncStream<TransportEvent> { get }
}

/// Narrow transport abstraction isolating HTTP/2 + TLS + gRPC framing from `FirestoreCore`.
public protocol FirestoreTransport: Sendable {
  /// Whether `WriteStream` must await the server's handshake `WriteResponse` (capturing `stream_token`)
  /// before transmitting mutation `WriteRequest`s. True for production servers and the live Emulator;
  /// false for deterministic unit/spec mock transports that inject write acks directly.
  nonisolated var requiresWriteStreamHandshakeAck: Bool { get }

  /// Whether `FirestoreEngine` should schedule automatic jittered exponential-backoff reconnection
  /// tasks on stream close. True for live network transports; false for manual-timer mock transports.
  nonisolated var supportsAutoReconnect: Bool { get }

  func openBidiStream(
    path: String,
    metadata: GRPCMetadata
  ) async throws -> any TransportBidiStream

  func openServerStream(
    path: String,
    request: Data,
    metadata: GRPCMetadata
  ) async throws -> any TransportServerStream

  func unaryCall(
    path: String,
    request: Data,
    metadata: GRPCMetadata
  ) async throws -> (response: Data, headers: GRPCMetadata, trailers: GRPCMetadata)

  func shutdown() async
}

public extension FirestoreTransport {
  nonisolated var requiresWriteStreamHandshakeAck: Bool { true }
  nonisolated var supportsAutoReconnect: Bool { true }
}

/// Application lifecycle transitions forwarded to `NWConnectionHTTP2Transport` for iOS socket hygiene.
public enum AppLifecycleEvent: Sendable, Equatable {
  case didEnterBackground
  case willEnterForeground
}

/// Configuration for `NWConnectionHTTP2Transport`.
public struct HTTP2TransportConfiguration: Sendable {
  public let host: String
  public let port: UInt16
  public let useTLS: Bool
  /// Optional DER-encoded root CA certificate for local test servers (e.g. `http2_fault_server`).
  public let customRootCADER: Data?
  /// Cap on total decompressed inbound header list size (bytes). Defaults to 1 MiB.
  public let maxHeaderListBytes: Int
  /// Cap on inbound single gRPC message size (bytes). Defaults to 64 MiB.
  public let maxInboundMessageBytes: Int
  /// Interval (seconds) between HTTP/2 keepalive `PING` probes while streams are active. `nil` disables.
  public let keepaliveIntervalSeconds: TimeInterval?
  /// Timeout (seconds) to wait for a `PING ACK` before treating the TCP socket as dead.
  public let keepaliveTimeoutSeconds: TimeInterval
  /// Whether to start an `NWPathMonitor` to detect Wi-Fi/Cellular interface transitions.
  public let enablePathMonitor: Bool

  public init(
    host: String,
    port: UInt16,
    useTLS: Bool = true,
    customRootCADER: Data? = nil,
    maxHeaderListBytes: Int = 1024 * 1024,
    maxInboundMessageBytes: Int = 64 * 1024 * 1024,
    keepaliveIntervalSeconds: TimeInterval? = 30.0,
    keepaliveTimeoutSeconds: TimeInterval = 10.0,
    enablePathMonitor: Bool = true
  ) {
    self.host = host
    self.port = port
    self.useTLS = useTLS
    self.customRootCADER = customRootCADER
    self.maxHeaderListBytes = maxHeaderListBytes
    self.maxInboundMessageBytes = maxInboundMessageBytes
    self.keepaliveIntervalSeconds = keepaliveIntervalSeconds
    self.keepaliveTimeoutSeconds = keepaliveTimeoutSeconds
    self.enablePathMonitor = enablePathMonitor
  }
}

public enum TransportError: Error, Sendable, Equatable {
  case unimplemented(String)
  case protocolViolation(String)
  case headerListTooLarge(limit: Int)
  case messageTooLarge(size: Int, limit: Int)
  case tlsFailed(String)
  case alpnNegotiationFailed(negotiated: String?)
  case connectionClosed(String)
}
