// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/grpc_connection.{h,cc}
//   Android: firebase-firestore/.../remote/GrpcCallProvider.java
//   Web:     packages/firestore/src/platform/browser/webchannel_connection.ts
// Swift divergence: Swift 6 actor managing single-flight `HTTP2Connection` pooling, GOAWAY
// draining, OS path and lifecycle transitions, and cursor-backed gRPC framing.

import Foundation
import Network
#if canImport(UIKit) && !os(watchOS)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

/// Minimal client-only Swift HTTP/2 + gRPC transport over `NWConnection`.
/// Designed specifically for Cloud Firestore's TLS-client-to-GFE (and local `h2c` emulator)
/// RPC profile: zero external SPM transport dependencies, Apple Network.framework TLS/ALPN
/// (`h2`) with `SecTrustSetNetworkFetchAllowed(false)`, strict inbound header-list and
/// frame bounds, RFC 7541 HPACK decoding, and GOAWAY drain + reconnect.
public actor NWConnectionHTTP2Transport: FirestoreTransport {
  private struct ConnectWaiter {
    let id: UInt64
    let continuation: CheckedContinuation<HTTP2Connection, any Error>
  }

  public let configuration: HTTP2TransportConfiguration
  private var activeConnection: HTTP2Connection?
  private var drainingConnections: [HTTP2Connection] = []
  private var connectingTask: Task<Void, Never>?
  private var connectingConnection: HTTP2Connection?
  private var nextConnectWaiterID: UInt64 = 1
  private var connectWaiters: [ConnectWaiter] = []
  private var connectivityMonitor: ConnectivityMonitor?
  private var reachabilityObserver: (@Sendable (Bool) async -> Void)?
  private var isShutDown: Bool = false

  #if canImport(UIKit) && !os(watchOS)
    // SAFETY: Tokens are written on the actor when observers are registered and removed either on
    // the actor in `shutdown()` or exclusively in `deinit` after all references are released.
    private nonisolated(unsafe) var lifecycleObservers: [any NSObjectProtocol] = []
  #elseif canImport(AppKit)
    // SAFETY: Tokens are written on the actor when observers are registered and removed either on
    // the actor in `shutdown()` or exclusively in `deinit` after all references are released.
    private nonisolated(unsafe) var lifecycleObservers: [any NSObjectProtocol] = []
  #endif

  public init(configuration: HTTP2TransportConfiguration) {
    self.configuration = configuration
  }

  deinit {
    #if canImport(UIKit) && !os(watchOS)
      for token in lifecycleObservers {
        NotificationCenter.default.removeObserver(token)
      }
    #elseif canImport(AppKit)
      if !lifecycleObservers.isEmpty {
        for token in lifecycleObservers {
          NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
      }
    #endif
  }

  /// Registers an observer invoked when `NWPathMonitor` or app lifecycle events detect
  /// connectivity recovery or interface transitions.
  public func setReachabilityObserver(_ observer: (@Sendable (Bool) async -> Void)?) async {
    reachabilityObserver = observer
    await ensureMonitoringStartedIfNeeded()
  }

  private func ensureMonitoringStartedIfNeeded() async {
    guard !isShutDown else { return }
    installLifecycleObserversIfNeeded()
    if configuration.enablePathMonitor && connectivityMonitor == nil {
      let mon = ConnectivityMonitor()
      connectivityMonitor = mon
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
    #elseif canImport(AppKit)
      guard configuration.enablePathMonitor, lifecycleObservers.isEmpty, !isShutDown else { return }
      let sleepToken = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.willSleepNotification,
        object: nil,
        queue: nil
      ) { [weak self] _ in
        Task {
          await self?.handleAppLifecycleEvent(.didEnterBackground)
        }
      }
      let wakeToken = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didWakeNotification,
        object: nil,
        queue: nil
      ) { [weak self] _ in
        Task {
          await self?.handleAppLifecycleEvent(.willEnterForeground)
        }
      }
      lifecycleObservers = [sleepToken, wakeToken]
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
      let reason =
        interfaceChanged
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
      if let conn = activeConnection, await conn.shutdownIfIdle() {
        if activeConnection === conn {
          activeConnection = nil
        }
      }
    case .willEnterForeground:
      if let conn = activeConnection {
        if await conn.isUsable {
          let probeTimeout = min(3.0, configuration.keepaliveTimeoutSeconds)
          if (try? await conn.sendPing(timeoutSeconds: probeTimeout)) == nil {
            await retireConnectionAfterFailedProbe(
              conn,
              message: "Foreground PING probe failed"
            )
          }
        } else if activeConnection === conn {
          activeConnection = nil
          await conn.closeWithStatus(
            GRPCStatus(code: .unavailable, message: "Connection closed while backgrounded")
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

  private func retireConnectionAfterFailedProbe(_ conn: HTTP2Connection, message: String) async {
    let status = GRPCStatus(code: .unavailable, message: message)
    if activeConnection === conn {
      activeConnection = nil
      await conn.closeWithStatus(status)
      if let observer = reachabilityObserver {
        await observer(true)
      }
    } else {
      // A replacement connection is already installed; do not disturb it or other connections.
      drainingConnections.removeAll { $0 === conn }
      await conn.closeWithStatus(status)
    }
  }

  private func recycleAllConnections(status: GRPCStatus) async {
    await cancelInFlightConnect(error: TransportError.connectionClosed(status.message))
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

  private func handleConnectionClosed(_ conn: HTTP2Connection) {
    if activeConnection === conn {
      activeConnection = nil
    }
    drainingConnections.removeAll { $0 === conn }
  }

  private func pruneClosedDrainingConnections() async {
    let snapshot = drainingConnections
    guard !snapshot.isEmpty else { return }
    var closedIDs: Set<ObjectIdentifier> = []
    for conn in snapshot where await conn.isClosed {
      closedIDs.insert(ObjectIdentifier(conn))
    }
    if !closedIDs.isEmpty {
      drainingConnections.removeAll { closedIDs.contains(ObjectIdentifier($0)) }
    }
  }

  private func ensureConnection() async throws -> HTTP2Connection {
    guard !isShutDown else {
      throw TransportError.connectionClosed("Transport is shut down")
    }
    await ensureMonitoringStartedIfNeeded()
    await pruneClosedDrainingConnections()

    while true {
      try Task.checkCancellation()
      guard !isShutDown else {
        throw TransportError.connectionClosed("Transport is shut down")
      }

      if let existing = activeConnection {
        if await existing.isUsable {
          guard !isShutDown else {
            throw TransportError.connectionClosed("Transport is shut down")
          }
          return existing
        }
        // Only demote `existing` if another caller has not already replaced `activeConnection`.
        if activeConnection === existing {
          activeConnection = nil
          if !(await existing.isClosed) {
            drainingConnections.append(existing)
          }
        }
        continue
      }

      if connectingTask == nil {
        let conn = try HTTP2Connection(configuration: configuration)
        connectingConnection = conn
        connectingTask = Task { [weak self] in
          await self?.runConnectAttempt(conn)
        }
      }

      let connected = try await waitForInFlightConnect()
      guard !isShutDown else {
        await connected.shutdown()
        throw TransportError.connectionClosed("Transport is shut down")
      }
      return connected
    }
  }

  private func runConnectAttempt(_ conn: HTTP2Connection) async {
    await conn.setOnClosed { [weak self, weak conn] in
      guard let self, let conn else { return }
      Task { await self.handleConnectionClosed(conn) }
    }
    do {
      try await conn.connect()
      guard connectingConnection === conn else {
        await conn.shutdown()
        return
      }
      connectingTask = nil
      connectingConnection = nil

      guard !isShutDown else {
        await conn.shutdown()
        resumeConnectWaiters(with: .failure(TransportError
            .connectionClosed("Transport is shut down")))
        return
      }
      activeConnection = conn
      resumeConnectWaiters(with: .success(conn))
    } catch {
      if connectingConnection === conn {
        connectingTask = nil
        connectingConnection = nil
      }
      await conn.shutdown()
      resumeConnectWaiters(with: .failure(error))
    }
  }

  private func waitForInFlightConnect() async throws -> HTTP2Connection {
    let waiterID = nextConnectWaiterID
    nextConnectWaiterID &+= 1
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (cont: CheckedContinuation<HTTP2Connection, any Error>) in
        if Task.isCancelled {
          cont.resume(throwing: CancellationError())
          return
        }
        if isShutDown {
          cont.resume(throwing: TransportError.connectionClosed("Transport is shut down"))
          return
        }
        if let active = activeConnection, connectingTask == nil {
          cont.resume(returning: active)
          return
        }
        connectWaiters.append(ConnectWaiter(id: waiterID, continuation: cont))
      }
    } onCancel: {
      Task { [weak self] in
        await self?.cancelConnectWaiter(id: waiterID)
      }
    }
  }

  private func cancelConnectWaiter(id: UInt64) async {
    guard let idx = connectWaiters.firstIndex(where: { $0.id == id }) else { return }
    let waiter = connectWaiters.remove(at: idx)
    waiter.continuation.resume(throwing: CancellationError())
    if connectWaiters.isEmpty, let conn = connectingConnection {
      connectingTask?.cancel()
      connectingTask = nil
      connectingConnection = nil
      await conn.shutdown()
    }
  }

  private func resumeConnectWaiters(with result: Result<HTTP2Connection, any Error>) {
    guard !connectWaiters.isEmpty else { return }
    let waiters = connectWaiters
    connectWaiters.removeAll()
    for waiter in waiters {
      waiter.continuation.resume(with: result)
    }
  }

  private func cancelInFlightConnect(error: any Error) async {
    let task = connectingTask
    let conn = connectingConnection
    connectingTask = nil
    connectingConnection = nil
    task?.cancel()
    resumeConnectWaiters(with: .failure(error))
    if let conn {
      await conn.shutdown()
    }
  }

  private func openStreamWithRetry(path: String,
                                   metadata: GRPCMetadata,
                                   initialPayload: Data?,
                                   endStreamAfterInitial: Bool) async throws -> HTTP2StreamHandle {
    let maxAttempts = 32
    for attempt in 0 ..< maxAttempts {
      let conn = try await ensureConnection()
      do {
        return try await conn.openStream(
          path: path,
          metadata: metadata,
          initialPayload: initialPayload,
          endStreamAfterInitial: endStreamAfterInitial
        )
      } catch let unusable as ConnectionUnusableError {
        if activeConnection === conn {
          activeConnection = nil
          if !(await conn.isClosed) {
            drainingConnections.append(conn)
          }
        }
        if attempt + 1 == maxAttempts {
          throw TransportError.connectionClosed(unusable.message)
        }
      }
    }
    throw TransportError.connectionClosed("Connection is closed or draining")
  }

  public func openBidiStream(path: String,
                             metadata: GRPCMetadata) async throws -> any TransportBidiStream {
    try await openStreamWithRetry(
      path: path,
      metadata: metadata,
      initialPayload: nil,
      endStreamAfterInitial: false
    )
  }

  public func openServerStream(path: String,
                               request: Data,
                               metadata: GRPCMetadata) async throws -> any TransportServerStream {
    try await openStreamWithRetry(
      path: path,
      metadata: metadata,
      initialPayload: request,
      endStreamAfterInitial: true
    )
  }

  public func unaryCall(path: String,
                        request: Data,
                        metadata: GRPCMetadata) async throws -> (
    response: Data,
    headers: GRPCMetadata,
    trailers: GRPCMetadata
  ) {
    try Task.checkCancellation()
    let stream = try await openServerStream(path: path, request: request, metadata: metadata)
    return try await withTaskCancellationHandler {
      var initialHeaders = GRPCMetadata()
      var responseData = Data()
      var messageCount = 0
      var finalStatus: GRPCStatus?
      for await ev in stream.incoming {
        switch ev {
        case let .initialHeaders(h):
          initialHeaders = h
        case let .message(msg):
          messageCount += 1
          if messageCount == 1 {
            responseData = msg
          } else {
            await stream.cancel()
            throw GRPCStatus(
              code: .unimplemented,
              message: "Unary RPC received multiple response messages"
            )
          }
        case let .closed(st):
          finalStatus = st
        }
      }
      if Task.isCancelled {
        await stream.cancel()
        throw CancellationError()
      }
      let status =
        finalStatus ?? GRPCStatus(code: .unavailable, message: "Stream ended without status")
      if !status.isOK {
        throw status
      }
      guard messageCount == 1 else {
        throw GRPCStatus(
          code: .unimplemented,
          message: "Unary RPC completed with OK status but received \(messageCount) messages",
          trailers: status.trailers
        )
      }
      return (responseData, initialHeaders, status.trailers)
    } onCancel: {
      Task { await stream.cancel() }
    }
  }

  public func shutdown() async {
    isShutDown = true
    reachabilityObserver = nil
    #if canImport(UIKit) && !os(watchOS)
      for token in lifecycleObservers {
        NotificationCenter.default.removeObserver(token)
      }
      lifecycleObservers.removeAll()
    #elseif canImport(AppKit)
      if !lifecycleObservers.isEmpty {
        for token in lifecycleObservers {
          NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        lifecycleObservers.removeAll()
      }
    #endif
    await cancelInFlightConnect(error: TransportError.connectionClosed("Transport is shut down"))
    if let mon = connectivityMonitor {
      connectivityMonitor = nil
      await mon.stop()
    }
    if let conn = activeConnection {
      activeConnection = nil
      await conn.shutdown()
    }
    if !drainingConnections.isEmpty {
      let old = drainingConnections
      drainingConnections.removeAll()
      for c in old {
        await c.shutdown()
      }
    }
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

  public mutating func decodeNext(maxMessageBytes: Int) throws
    -> (compressed: Bool, payload: Data)? {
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
    let payload = Data(storage[payloadStart ..< payloadEnd])
    readOffset = payloadEnd
    compactIfNeeded()
    return (flag == 1, payload)
  }

  private mutating func compactIfNeeded() {
    if readOffset == storage.count {
      storage.removeAll(keepingCapacity: storage.capacity <= 256 * 1024)
      readOffset = 0
    } else if readOffset >= 65536 && readOffset >= storage.count / 2 {
      storage.removeFirst(readOffset)
      readOffset = 0
    }
  }
}

/// gRPC 5-byte length-prefixed message framing helper (compression flag + big-endian uint32
/// length).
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
}
