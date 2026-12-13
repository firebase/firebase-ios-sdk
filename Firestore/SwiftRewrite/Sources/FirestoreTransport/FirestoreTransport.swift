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

/// Status returned by a gRPC call or stream upon completion or failure.
public struct GRPCStatus: Error, Sendable, Equatable {
  /// Canonical gRPC status code.
  public let code: GRPCStatusCode
  /// Human-readable status description, if any.
  public let message: String
  /// Trailing metadata received alongside the status.
  public let trailers: GRPCMetadata

  /// Creates a gRPC status with the given code, optional message, and trailing metadata.
  public init(code: GRPCStatusCode,
              message: String = "",
              trailers: GRPCMetadata = GRPCMetadata()) {
    self.code = code
    self.message = message
    self.trailers = trailers
  }

  /// Whether the status code represents success (`.ok`).
  public var isOK: Bool { code == .ok }
}

/// Ordered collection of gRPC header or trailer key-value pairs.
public struct GRPCMetadata: Sendable, Equatable {
  /// A single metadata key-value entry with an ASCII-lowercased header name.
  public struct Entry: Sendable, Equatable {
    /// ASCII-lowercased HTTP/2 header field name.
    public let name: String
    /// Header field value.
    public let value: String

    /// Creates a metadata entry after lowercasing ASCII letters in `name`.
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

  /// Ordered metadata entries.
  public var entries: [Entry]

  /// Creates metadata from an array of entries.
  public init(_ entries: [Entry] = []) {
    self.entries = entries
  }

  /// Creates metadata from `(name, value)` string tuples.
  public init(_ pairs: [(String, String)]) {
    entries = pairs.map { Entry(name: $0.0, value: $0.1) }
  }

  /// Returns the first value associated with `name` using ASCII case-insensitive matching.
  public func firstValue(for name: String) -> String? {
    let lower = Entry.asciiLowercased(name)
    return entries.first(where: { $0.name == lower })?.value
  }

  /// Returns all values associated with `name` using ASCII case-insensitive matching.
  public func values(for name: String) -> [String] {
    let lower = Entry.asciiLowercased(name)
    return entries.filter { $0.name == lower }.map(\.value)
  }

  /// Appends a metadata entry with an ASCII-lowercased `name`.
  public mutating func append(name: String, value: String) {
    entries.append(Entry(name: name, value: value))
  }
}

/// Inbound event delivered on a gRPC stream's `incoming` sequence.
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

  /// Whether `FirestoreClient` should schedule automatic jittered exponential-backoff reconnection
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

  /// Registers a callback invoked when OS connectivity monitoring detects reachability changes.
  /// Transports without connectivity monitoring inherit the default no-op implementation.
  func setReachabilityObserver(_ observer: (@Sendable (Bool) async -> Void)?) async
}

public extension FirestoreTransport {
  nonisolated var requiresWriteStreamHandshakeAck: Bool { true }
  nonisolated var supportsAutoReconnect: Bool { true }
  func setReachabilityObserver(_ observer: (@Sendable (Bool) async -> Void)?) async {}
}

/// Application lifecycle transitions forwarded to `NWConnectionHTTP2Transport` for iOS socket
/// hygiene.
public enum AppLifecycleEvent: Sendable, Equatable {
  case didEnterBackground
  case willEnterForeground
}

/// Configuration for `NWConnectionHTTP2Transport`.
public struct HTTP2TransportConfiguration: Sendable {
  /// Default single-message send and receive cap (17 MiB).
  public static let defaultMaxMessageBytes: Int = 17 * 1024 * 1024
  /// Default connection-wide cap on buffered and unconsumed inbound message bytes (32 MiB).
  public static let defaultMaxConnectionInboundBufferBytes: Int = 32 * 1024 * 1024

  /// Remote server host name or IP literal.
  public let host: String
  /// Remote TCP port number (`1...65535`).
  public let port: UInt16
  /// Whether to establish TLS with ALPN `h2` (`true`) or plaintext HTTP/2 (`false`).
  public let useTLS: Bool
  /// Optional DER-encoded root CA certificate for local test servers (e.g. `http2_fault_server`).
  public let customRootCADER: Data?
  /// Cap on total decompressed inbound header list size (bytes). Defaults to 1 MiB.
  public let maxHeaderListBytes: Int
  /// Cap on inbound single gRPC message size (bytes). Defaults to 17 MiB.
  public let maxInboundMessageBytes: Int
  /// Cap on outbound single gRPC message size (bytes). Defaults to 17 MiB.
  public let maxOutboundMessageBytes: Int
  /// Cap on connection-wide buffered and unconsumed inbound message bytes before flow-control
  /// backpressure pauses further decompression and `WINDOW_UPDATE` replenishment. Defaults to
  /// 32 MiB.
  public let maxConnectionInboundBufferBytes: Int
  /// Interval (seconds) between HTTP/2 keepalive `PING` probes while streams are active. `nil`
  /// disables keepalive probes.
  public let keepaliveIntervalSeconds: TimeInterval?
  /// Timeout (seconds) to wait for a `PING ACK` before treating the TCP socket as dead.
  public let keepaliveTimeoutSeconds: TimeInterval
  /// Whether to start an `NWPathMonitor` to detect Wi-Fi/Cellular interface transitions.
  public let enablePathMonitor: Bool
  /// Timeout (seconds) for establishing the TCP and TLS handshake before aborting `connect()`.
  public let connectTimeoutSeconds: TimeInterval

  /// Creates an HTTP/2 transport configuration with bounded header, message, and timeout limits.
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
              connectTimeoutSeconds: TimeInterval = 30.0,
              maxConnectionInboundBufferBytes: Int = HTTP2TransportConfiguration
                .defaultMaxConnectionInboundBufferBytes) {
    self.host = host
    self.port = port
    self.useTLS = useTLS
    self.customRootCADER = customRootCADER
    let upperHeaderBound = Int(min(UInt64(Int.max) - 131_072, UInt64(UInt32.max)))
    self.maxHeaderListBytes = min(max(0, maxHeaderListBytes), upperHeaderBound)
    self.maxInboundMessageBytes = max(0, maxInboundMessageBytes)
    self.maxOutboundMessageBytes = max(0, maxOutboundMessageBytes)
    self.maxConnectionInboundBufferBytes = max(0, maxConnectionInboundBufferBytes)
    self.keepaliveIntervalSeconds = keepaliveIntervalSeconds
    self.keepaliveTimeoutSeconds = keepaliveTimeoutSeconds
    self.enablePathMonitor = enablePathMonitor
    self.connectTimeoutSeconds = connectTimeoutSeconds
  }
}

/// Low-level HTTP/2, TLS, or framing failure raised by `FirestoreTransport`.
public enum TransportError: Error, Sendable, Equatable {
  case unimplemented(String)
  case protocolViolation(String)
  case headerListTooLarge(limit: Int)
  case messageTooLarge(size: Int, limit: Int)
  case tlsFailed(String)
  case alpnNegotiationFailed(negotiated: String?)
  case connectionClosed(String)
}
