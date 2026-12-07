// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/grpc_connection.{h,cc}, grpc_stream.{h,cc}
//   Android: firebase-firestore/.../remote/FirestoreChannel.java
//   Web:     packages/firestore/src/remote/connection.ts
// Swift divergence: narrow Sendable protocol boundary isolating HTTP/2, TLS, and gRPC framing
// primitives from `FirestoreCore`.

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

  public init(code: GRPCStatusCode,
              message: String = "",
              trailers: GRPCMetadata = GRPCMetadata()) {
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
      self.name = Self.asciiLowercased(name)
      self.value = value
    }

    /// Lowercases only ASCII `A`–`Z` so non-ASCII characters (such as `"İ"`) do not expand into
    /// multi-scalar sequences before outbound HTTP/2 field-name validation runs.
    static func asciiLowercased(_ input: String) -> String {
      var hasUpperASCII = false
      for byte in input.utf8 where byte >= 0x41 && byte <= 0x5A {
        hasUpperASCII = true
        break
      }
      guard hasUpperASCII else { return input }
      var bytes = Array(input.utf8)
      for i in bytes.indices where bytes[i] >= 0x41 && bytes[i] <= 0x5A {
        bytes[i] &+= 0x20
      }
      return String(decoding: bytes, as: UTF8.self)
    }
  }

  public var entries: [Entry]

  public init(_ entries: [Entry] = []) {
    self.entries = entries
  }

  public init(_ pairs: [(String, String)]) {
    entries = pairs.map { Entry(name: $0.0, value: $0.1) }
  }

  public func firstValue(for name: String) -> String? {
    let lower = Entry.asciiLowercased(name)
    return entries.first(where: { $0.name == lower })?.value
  }

  public func values(for name: String) -> [String] {
    let lower = Entry.asciiLowercased(name)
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
  /// Whether `WriteStream` must await the server's handshake `WriteResponse` (capturing
  /// `stream_token`) before transmitting mutation `WriteRequest`s. True for production servers and
  /// the live Emulator; false for deterministic unit/spec mock transports that inject write acks
  /// directly.
  nonisolated var requiresWriteStreamHandshakeAck: Bool { get }

  /// Whether `FirestoreEngine` should schedule automatic jittered exponential-backoff reconnection
  /// tasks on stream close. True for live network transports; false for manual-timer mock
  /// transports.
  nonisolated var supportsAutoReconnect: Bool { get }

  func openBidiStream(path: String,
                      metadata: GRPCMetadata) async throws -> any TransportBidiStream

  func openServerStream(path: String,
                        request: Data,
                        metadata: GRPCMetadata) async throws -> any TransportServerStream

  func unaryCall(path: String,
                 request: Data,
                 metadata: GRPCMetadata) async throws -> (
    response: Data,
    headers: GRPCMetadata,
    trailers: GRPCMetadata
  )

  func shutdown() async
}

public extension FirestoreTransport {
  nonisolated var requiresWriteStreamHandshakeAck: Bool { true }
  nonisolated var supportsAutoReconnect: Bool { true }
}

/// Application lifecycle transitions forwarded to `NWConnectionHTTP2Transport` for iOS socket
/// hygiene.
public enum AppLifecycleEvent: Sendable, Equatable {
  case didEnterBackground
  case willEnterForeground
}

/// Configuration for `NWConnectionHTTP2Transport`.
public struct HTTP2TransportConfiguration: Sendable {
  /// Default single-message send and receive cap matching shipping C++ (`GRPC_MAX_MESSAGE_SIZE`).
  public static let defaultMaxMessageBytes: Int = 17 * 1024 * 1024

  public let host: String
  public let port: UInt16
  public let useTLS: Bool
  /// Optional DER-encoded root CA certificate for local test servers (e.g. `http2_fault_server`).
  public let customRootCADER: Data?
  /// Cap on total decompressed inbound header list size (bytes). Defaults to 1 MiB.
  public let maxHeaderListBytes: Int
  /// Cap on inbound single gRPC message size (bytes). Defaults to 17 MiB.
  public let maxInboundMessageBytes: Int
  /// Cap on outbound single gRPC message size (bytes). Defaults to 17 MiB.
  public let maxOutboundMessageBytes: Int
  /// Interval (seconds) between HTTP/2 keepalive `PING` probes while streams are active. `nil`
  /// disables keepalive probes.
  public let keepaliveIntervalSeconds: TimeInterval?
  /// Timeout (seconds) to wait for a `PING ACK` before treating the TCP socket as dead.
  public let keepaliveTimeoutSeconds: TimeInterval
  /// Whether to start an `NWPathMonitor` to detect Wi-Fi/Cellular interface transitions.
  public let enablePathMonitor: Bool
  /// Timeout (seconds) for establishing the TCP and TLS handshake before aborting `connect()`.
  public let connectTimeoutSeconds: TimeInterval

  public init(host: String,
              port: UInt16,
              useTLS: Bool = true,
              customRootCADER: Data? = nil,
              maxHeaderListBytes: Int = 1024 * 1024,
              maxInboundMessageBytes: Int = HTTP2TransportConfiguration.defaultMaxMessageBytes,
              keepaliveIntervalSeconds: TimeInterval? = 30.0,
              keepaliveTimeoutSeconds: TimeInterval = 10.0,
              enablePathMonitor: Bool = true,
              maxOutboundMessageBytes: Int = HTTP2TransportConfiguration.defaultMaxMessageBytes,
              connectTimeoutSeconds: TimeInterval = 30.0) {
    self.host = host
    self.port = port
    self.useTLS = useTLS
    self.customRootCADER = customRootCADER
    let upperHeaderBound = Int(min(UInt64(Int.max) - 131_072, UInt64(UInt32.max)))
    self.maxHeaderListBytes = min(max(0, maxHeaderListBytes), upperHeaderBound)
    self.maxInboundMessageBytes = max(0, maxInboundMessageBytes)
    self.maxOutboundMessageBytes = max(0, maxOutboundMessageBytes)
    self.keepaliveIntervalSeconds = keepaliveIntervalSeconds
    self.keepaliveTimeoutSeconds = keepaliveTimeoutSeconds
    self.enablePathMonitor = enablePathMonitor
    self.connectTimeoutSeconds = connectTimeoutSeconds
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
