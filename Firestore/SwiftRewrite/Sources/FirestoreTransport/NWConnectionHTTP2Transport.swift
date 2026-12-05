import Foundation
import Network
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// Minimal client-only Swift HTTP/2 + gRPC transport over `NWConnection`.
/// Designed specifically for Cloud Firestore's TLS-client-to-GFE (and local `h2c` emulator)
/// RPC profile: zero external SPM transport dependencies, Apple Network.framework TLS/ALPN
/// (`h2`) with `SecTrustSetNetworkFetchAllowed(false)`, strict inbound header-list and
/// frame bounds, RFC 7541 HPACK decoding, and GOAWAY drain + reconnect.
public actor NWConnectionHTTP2Transport: FirestoreTransport {
  public let configuration: HTTP2TransportConfiguration
  private var activeConnection: HTTP2Connection?
  private var drainingConnections: [HTTP2Connection] = []
  private var connectivityMonitor: ConnectivityMonitor?
  private var reachabilityObserver: (@Sendable (Bool) async -> Void)?
  private var isShutDown: Bool = false
  #if canImport(UIKit) && !os(watchOS)
  nonisolated(unsafe) private var lifecycleObservers: [any NSObjectProtocol] = []
  #endif

  public init(configuration: HTTP2TransportConfiguration) {
    self.configuration = configuration
  }

  /// Registers an observer invoked when `NWPathMonitor` or app lifecycle events detect
  /// connectivity recovery or interface transitions.
  public func setReachabilityObserver(_ observer: (@Sendable (Bool) async -> Void)?) async {
    self.reachabilityObserver = observer
    installLifecycleObserversIfNeeded()
    if configuration.enablePathMonitor && connectivityMonitor == nil && !isShutDown {
      let mon = ConnectivityMonitor()
      self.connectivityMonitor = mon
      await mon.start { [weak self] transition in
        await self?.handleNetworkTransition(
          reachable: transition.isReachable,
          interfaceChanged: transition.interfaceChanged
        )
      }
    }
  }

  private func installLifecycleObserversIfNeeded() {
    #if canImport(UIKit) && !os(watchOS)
    guard lifecycleObservers.isEmpty, !isShutDown else { return }
    let bgToken = NotificationCenter.default.addObserver(
      forName: UIApplication.didEnterBackgroundNotification,
      object: nil,
      queue: nil
    ) { [weak self] _ in
      Task {
        await self?.handleAppLifecycleEvent(.didEnterBackground)
      }
    }
    let fgToken = NotificationCenter.default.addObserver(
      forName: UIApplication.willEnterForegroundNotification,
      object: nil,
      queue: nil
    ) { [weak self] _ in
      Task {
        await self?.handleAppLifecycleEvent(.willEnterForeground)
      }
    }
    lifecycleObservers = [bgToken, fgToken]
    #endif
  }

  /// Sends an HTTP/2 `PING` probe on the active (or newly established) connection and returns RTT.
  public func ping(timeoutSeconds: TimeInterval = 10.0) async throws -> TimeInterval {
    let conn = try await ensureConnection()
    return try await conn.sendPing(timeoutSeconds: timeoutSeconds)
  }

  /// Handles OS network path changes (e.g. Wi-Fi <-> Cellular switch or connectivity loss).
  /// Tears down half-open sockets immediately and notifies `FirestoreEngine` to reconnect.
  public func handleNetworkTransition(reachable: Bool, interfaceChanged: Bool) async {
    guard !isShutDown else { return }
    if !reachable || interfaceChanged {
      let reason = interfaceChanged
        ? "Network interface changed; recycling HTTP/2 connection"
        : "Network unreachable"
      await recycleAllConnections(status: GRPCStatus(code: .unavailable, message: reason))
    }
    if let observer = reachabilityObserver {
      await observer(reachable)
    }
  }

  /// Handles iOS/macOS app lifecycle transitions (backgrounding closes idle sockets to avoid
  /// `0xdead10cc` / zombie sockets; foregrounding probes active connection liveness).
  public func handleAppLifecycleEvent(_ event: AppLifecycleEvent) async {
    guard !isShutDown else { return }
    switch event {
    case .didEnterBackground:
      if let conn = activeConnection, await conn.activeStreamCount == 0 {
        await conn.shutdown()
        activeConnection = nil
      }
    case .willEnterForeground:
      if let conn = activeConnection {
        if await conn.isUsable {
          let probeTimeout = min(3.0, configuration.keepaliveTimeoutSeconds)
          if (try? await conn.sendPing(timeoutSeconds: probeTimeout)) == nil {
            await recycleAllConnections(
              status: GRPCStatus(code: .unavailable, message: "Foreground PING probe failed")
            )
            if let observer = reachabilityObserver {
              await observer(true)
            }
          }
        } else {
          await recycleAllConnections(
            status: GRPCStatus(code: .unavailable, message: "Connection closed while backgrounded")
          )
          if let observer = reachabilityObserver {
            await observer(true)
          }
        }
      } else if let observer = reachabilityObserver {
        await observer(true)
      }
    }
  }

  private func recycleAllConnections(status: GRPCStatus) async {
    if let conn = activeConnection {
      activeConnection = nil
      await conn.closeWithStatus(status)
    }
    if !drainingConnections.isEmpty {
      let old = drainingConnections
      drainingConnections.removeAll()
      for c in old {
        await c.closeWithStatus(status)
      }
    }
  }

  private func ensureConnection() async throws -> HTTP2Connection {
    if let existing = activeConnection, await existing.isUsable {
      return existing
    }
    if let old = activeConnection {
      drainingConnections.append(old)
      activeConnection = nil
    }
    let conn = try HTTP2Connection(configuration: configuration)
    try await conn.connect()
    activeConnection = conn
    return conn
  }

  public func openBidiStream(
    path: String,
    metadata: GRPCMetadata
  ) async throws -> any TransportBidiStream {
    let conn = try await ensureConnection()
    return try await conn.openStream(
      path: path,
      metadata: metadata,
      initialPayload: nil,
      endStreamAfterInitial: false
    )
  }

  public func openServerStream(
    path: String,
    request: Data,
    metadata: GRPCMetadata
  ) async throws -> any TransportServerStream {
    let conn = try await ensureConnection()
    return try await conn.openStream(
      path: path,
      metadata: metadata,
      initialPayload: request,
      endStreamAfterInitial: true
    )
  }

  public func unaryCall(
    path: String,
    request: Data,
    metadata: GRPCMetadata
  ) async throws -> (response: Data, headers: GRPCMetadata, trailers: GRPCMetadata) {
    let stream = try await openServerStream(path: path, request: request, metadata: metadata)
    var initialHeaders = GRPCMetadata()
    var responseData = Data()
    var finalStatus: GRPCStatus?
    for await ev in stream.incoming {
      switch ev {
      case .initialHeaders(let h):
        initialHeaders = h
      case .message(let msg):
        responseData = msg
      case .closed(let st):
        finalStatus = st
      }
    }
    let status = finalStatus ?? GRPCStatus(code: .unavailable, message: "Stream ended without status")
    if !status.isOK {
      throw status
    }
    return (responseData, initialHeaders, status.trailers)
  }

  public func shutdown() async {
    isShutDown = true
    reachabilityObserver = nil
    #if canImport(UIKit) && !os(watchOS)
    for token in lifecycleObservers {
      NotificationCenter.default.removeObserver(token)
    }
    lifecycleObservers.removeAll()
    #endif
    if let mon = connectivityMonitor {
      connectivityMonitor = nil
      await mon.stop()
    }
    if let conn = activeConnection {
      await conn.shutdown()
      activeConnection = nil
    }
    for old in drainingConnections {
      await old.shutdown()
    }
    drainingConnections.removeAll()
  }
}

/// Cursor-backed O(1)-amortized gRPC 5-byte length-prefixed frame buffer.
/// Avoids O(N^2) `Data.removeFirst` shifting on large message bursts (e.g. `/burst5000`)
/// and safely handles non-zero `Data.startIndex` slices without integer overflow.
public struct GRPCFrameBuffer: Sendable {
  private var storage: [UInt8] = []
  private var readOffset: Int = 0

  public init() {}

  public var unreadByteCount: Int {
    storage.count - readOffset
  }

  public mutating func append(_ chunk: Data) {
    guard !chunk.isEmpty else { return }
    storage.append(contentsOf: chunk)
  }

  public mutating func decodeNext(maxMessageBytes: Int) throws -> (compressed: Bool, payload: Data)? {
    let available = storage.count - readOffset
    guard available >= 5 else { return nil }

    let flag = storage[readOffset]
    guard flag == 0 || flag == 1 else {
      throw TransportError.protocolViolation("Invalid gRPC compression flag: \(flag)")
    }
    let length64 =
      (UInt64(storage[readOffset + 1]) << 24)
      | (UInt64(storage[readOffset + 2]) << 16)
      | (UInt64(storage[readOffset + 3]) << 8)
      | UInt64(storage[readOffset + 4])
    if maxMessageBytes < 0 || length64 > UInt64(maxMessageBytes) {
      throw TransportError.messageTooLarge(
        size: Int(min(length64, UInt64(Int.max))),
        limit: maxMessageBytes
      )
    }
    let length = Int(length64)
    guard available - 5 >= length else { return nil }

    let payloadStart = readOffset + 5
    let payloadEnd = payloadStart + length
    let payload = Data(storage[payloadStart..<payloadEnd])
    readOffset = payloadEnd
    compactIfNeeded()
    return (flag == 1, payload)
  }

  private mutating func compactIfNeeded() {
    if readOffset == storage.count {
      storage.removeAll(keepingCapacity: storage.capacity <= 256 * 1024)
      readOffset = 0
    } else if readOffset >= 65_536 && readOffset >= storage.count / 2 {
      storage.removeFirst(readOffset)
      readOffset = 0
    }
  }
}

/// gRPC 5-byte length-prefixed message framing helper (compression flag + big-endian uint32 length).
public enum GRPCFraming {
  public static func encode(_ payload: Data, compressed: Bool = false) throws -> Data {
    guard payload.count <= Int(UInt32.max) else {
      throw TransportError.messageTooLarge(size: payload.count, limit: Int(UInt32.max))
    }
    var out = Data(capacity: 5 + payload.count)
    out.append(compressed ? 1 : 0)
    var len = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
    out.append(payload)
    return out
  }

  public static func decodeNext(
    from buffer: inout Data,
    maxMessageBytes: Int
  ) throws -> (compressed: Bool, payload: Data)? {
    guard buffer.count >= 5 else { return nil }
    let start = buffer.startIndex
    let flag = buffer[start]
    guard flag == 0 || flag == 1 else {
      throw TransportError.protocolViolation("Invalid gRPC compression flag: \(flag)")
    }
    let length64 =
      (UInt64(buffer[start + 1]) << 24)
      | (UInt64(buffer[start + 2]) << 16)
      | (UInt64(buffer[start + 3]) << 8)
      | UInt64(buffer[start + 4])
    if maxMessageBytes < 0 || length64 > UInt64(maxMessageBytes) {
      throw TransportError.messageTooLarge(
        size: Int(min(length64, UInt64(Int.max))),
        limit: maxMessageBytes
      )
    }
    let length = Int(length64)
    guard buffer.count - 5 >= length else { return nil }
    let payload = Data(buffer[(start + 5)..<(start + 5 + length)])
    buffer.removeFirst(5 + length)
    return (flag == 1, payload)
  }
}
