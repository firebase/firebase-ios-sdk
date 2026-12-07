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
    let attemptID: UInt64
    let continuation: CheckedContinuation<HTTP2Connection, any Error>
  }

  /// Immutable transport configuration used for every HTTP/2 connection established by this actor.
  public let configuration: HTTP2TransportConfiguration
  private var activeConnection: HTTP2Connection?
  private var drainingConnections: [HTTP2Connection] = []
  private var connectingTask: Task<Void, Never>?
  private var connectingConnection: HTTP2Connection?
  private var nextConnectAttemptID: UInt64 = 1
  private var activeConnectAttemptID: UInt64?
  private var nextConnectWaiterID: UInt64 = 1
  private var connectWaiters: [ConnectWaiter] = []
  private var connectivityMonitor: ConnectivityMonitor?
  private var reachabilityObserver: (@Sendable (Bool) async -> Void)?
  private var lastKnownReachable: Bool = true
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

  /// Creates an HTTP/2 transport configured for the target host, port, and TLS policy.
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
    let task = connectingTask
    let connecting = connectingConnection
    let active = activeConnection
    let draining = drainingConnections
    let monitor = connectivityMonitor
    task?.cancel()
    if connecting != nil || active != nil || !draining.isEmpty || monitor != nil {
      Task {
        if let connecting {
          await connecting.shutdown()
        }
        if let active {
          await active.shutdown()
        }
        for conn in draining {
          await conn.shutdown()
        }
        if let monitor {
          await monitor.stop()
        }
      }
    }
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
      guard configuration.enablePathMonitor, lifecycleObservers.isEmpty, !isShutDown else { return }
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
    lastKnownReachable = reachable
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
          if lastKnownReachable, let observer = reachabilityObserver {
            await observer(true)
          }
        }
      } else if lastKnownReachable, let observer = reachabilityObserver {
        await observer(true)
      }
    }
  }

  private func retireConnectionAfterFailedProbe(_ conn: HTTP2Connection, message: String) async {
    let status = GRPCStatus(code: .unavailable, message: message)
    if activeConnection === conn {
      activeConnection = nil
      await conn.closeWithStatus(status)
      if lastKnownReachable, let observer = reachabilityObserver {
        await observer(true)
      }
    } else {
      // A replacement connection is already installed; do not disturb it or other connections.
      drainingConnections.removeAll { $0 === conn }
      await conn.closeWithStatus(status)
    }
  }

  private func detachInFlightConnect(failingWith error: any Error) -> HTTP2Connection? {
    let task = connectingTask
    let conn = connectingConnection
    connectingTask = nil
    connectingConnection = nil
    activeConnectAttemptID = nil
    task?.cancel()
    resumeConnectWaiters(forAttemptID: nil, with: .failure(error))
    return conn
  }

  private func recycleAllConnections(status: GRPCStatus) async {
    let connecting = detachInFlightConnect(
      failingWith: TransportError.connectionClosed(status.message)
    )
    let active = activeConnection
    activeConnection = nil
    let draining = drainingConnections
    drainingConnections.removeAll()

    if let connecting {
      await connecting.shutdown()
    }
    if let active {
      await active.closeWithStatus(status)
    }
    for conn in draining {
      await conn.closeWithStatus(status)
    }
  }

  private func demoteActiveConnectionIfCurrent(_ conn: HTTP2Connection) async {
    guard activeConnection === conn else { return }
    activeConnection = nil
    guard !isShutDown else {
      await conn.shutdown()
      return
    }
    // Move `conn` into `drainingConnections` synchronously before awaiting `isClosed` so a
    // concurrent `shutdown()` or `recycleAllConnections(status:)` cannot miss it.
    if !drainingConnections.contains(where: { $0 === conn }) {
      drainingConnections.append(conn)
    }
    if await conn.isClosed {
      drainingConnections.removeAll { $0 === conn }
    } else if isShutDown {
      drainingConnections.removeAll { $0 === conn }
      await conn.shutdown()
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
        await demoteActiveConnectionIfCurrent(existing)
        continue
      }

      let attemptID: UInt64
      if connectingTask == nil {
        let conn = try HTTP2Connection(configuration: configuration)
        let newAttemptID = nextConnectAttemptID
        nextConnectAttemptID &+= 1
        activeConnectAttemptID = newAttemptID
        connectingConnection = conn
        connectingTask = Task { [weak self] in
          await self?.runConnectAttempt(conn, attemptID: newAttemptID)
        }
        attemptID = newAttemptID
      } else if let currentAttemptID = activeConnectAttemptID {
        attemptID = currentAttemptID
      } else {
        continue
      }

      let connected = try await waitForInFlightConnect(attemptID: attemptID)
      guard !isShutDown else {
        await connected.shutdown()
        throw TransportError.connectionClosed("Transport is shut down")
      }
      return connected
    }
  }

  private func runConnectAttempt(_ conn: HTTP2Connection, attemptID: UInt64) async {
    await conn.setOnClosed { [weak self, weak conn] in
      guard let self, let conn else { return }
      Task { await self.handleConnectionClosed(conn) }
    }
    guard activeConnectAttemptID == attemptID, connectingConnection === conn, !isShutDown else {
      await conn.shutdown()
      return
    }
    do {
      try await conn.connect()
      guard activeConnectAttemptID == attemptID, connectingConnection === conn else {
        await conn.shutdown()
        return
      }
      connectingTask = nil
      connectingConnection = nil
      activeConnectAttemptID = nil

      guard !isShutDown else {
        resumeConnectWaiters(
          forAttemptID: attemptID,
          with: .failure(TransportError.connectionClosed("Transport is shut down"))
        )
        await conn.shutdown()
        return
      }
      activeConnection = conn
      resumeConnectWaiters(forAttemptID: attemptID, with: .success(conn))
    } catch {
      let isCurrentAttempt = (activeConnectAttemptID == attemptID && connectingConnection === conn)
      if isCurrentAttempt {
        connectingTask = nil
        connectingConnection = nil
        activeConnectAttemptID = nil
        // Resume only waiters belonging to this attempt before suspending on `conn.shutdown()` so
        // a newer connect attempt cannot observe stale failures.
        resumeConnectWaiters(forAttemptID: attemptID, with: .failure(error))
      }
      await conn.shutdown()
    }
  }

  private func waitForInFlightConnect(attemptID: UInt64) async throws -> HTTP2Connection {
    let waiterID = nextConnectWaiterID
    nextConnectWaiterID &+= 1
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (cont: CheckedContinuation<HTTP2Connection, any Error>) in
        if Task.isCancelled {
          cont.resume(throwing: CancellationError())
          if activeConnectAttemptID == attemptID,
             !connectWaiters.contains(where: { $0.attemptID == attemptID }) {
            Task { [weak self] in
              await self?.cancelOrphanConnectAttempt(attemptID: attemptID)
            }
          }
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
        guard activeConnectAttemptID == attemptID, connectingTask != nil else {
          cont.resume(throwing: TransportError.connectionClosed("Connection attempt superseded"))
          return
        }
        connectWaiters.append(
          ConnectWaiter(id: waiterID, attemptID: attemptID, continuation: cont)
        )
      }
    } onCancel: {
      Task { [weak self] in
        await self?.cancelConnectWaiter(id: waiterID)
      }
    }
  }

  private func cancelOrphanConnectAttempt(attemptID: UInt64) async {
    guard activeConnectAttemptID == attemptID,
          !connectWaiters.contains(where: { $0.attemptID == attemptID }),
          let conn = connectingConnection
    else {
      return
    }
    let task = connectingTask
    connectingTask = nil
    connectingConnection = nil
    activeConnectAttemptID = nil
    task?.cancel()
    await conn.shutdown()
  }

  private func cancelConnectWaiter(id: UInt64) async {
    guard let idx = connectWaiters.firstIndex(where: { $0.id == id }) else { return }
    let waiter = connectWaiters.remove(at: idx)
    waiter.continuation.resume(throwing: CancellationError())
    await cancelOrphanConnectAttempt(attemptID: waiter.attemptID)
  }

  private func resumeConnectWaiters(forAttemptID attemptID: UInt64?,
                                    with result: Result<HTTP2Connection, any Error>) {
    guard !connectWaiters.isEmpty else { return }
    let matching: [ConnectWaiter]
    if let attemptID {
      var remaining: [ConnectWaiter] = []
      var matched: [ConnectWaiter] = []
      for waiter in connectWaiters {
        if waiter.attemptID == attemptID {
          matched.append(waiter)
        } else {
          remaining.append(waiter)
        }
      }
      connectWaiters = remaining
      matching = matched
    } else {
      matching = connectWaiters
      connectWaiters.removeAll()
    }
    for waiter in matching {
      waiter.continuation.resume(with: result)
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
        await demoteActiveConnectionIfCurrent(conn)
        if attempt + 1 == maxAttempts {
          throw TransportError.connectionClosed(unusable.message)
        }
      }
    }
    throw TransportError.connectionClosed("Connection is closed or draining")
  }

  /// Opens a bidirectional streaming gRPC call for `path` with the given initial `metadata`.
  public func openBidiStream(path: String,
                             metadata: GRPCMetadata) async throws -> any TransportBidiStream {
    try await openStreamWithRetry(
      path: path,
      metadata: metadata,
      initialPayload: nil,
      endStreamAfterInitial: false
    )
  }

  /// Opens a server-streaming gRPC call for `path`, transmitting `request` with `END_STREAM`.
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

  /// Executes a unary gRPC call for `path`, returning the single response payload, initial headers,
  /// and trailing metadata.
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

  /// Permanently shuts down this transport, closing all active, connecting, and draining HTTP/2
  /// connections and stopping connectivity and lifecycle monitoring.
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
    let connecting = detachInFlightConnect(
      failingWith: TransportError.connectionClosed("Transport is shut down")
    )
    let mon = connectivityMonitor
    connectivityMonitor = nil
    let active = activeConnection
    activeConnection = nil
    let draining = drainingConnections
    drainingConnections.removeAll()

    if let connecting {
      await connecting.shutdown()
    }
    if let mon {
      await mon.stop()
    }
    if let active {
      await active.shutdown()
    }
    for conn in draining {
      await conn.shutdown()
    }
  }
}

/// Cursor-backed O(1)-amortized gRPC 5-byte length-prefixed frame buffer.
/// Avoids O(N^2) `Data.removeFirst` shifting on large message bursts (e.g. `/burst5000`)
/// and safely handles non-zero `Data.startIndex` slices without integer overflow.
public struct GRPCFrameBuffer: Sendable {
  private var storage: [UInt8] = []
  private var readOffset: Int = 0

  /// Creates an empty gRPC frame buffer.
  public init() {}

  /// Number of buffered bytes not yet decoded into complete gRPC messages.
  public var unreadByteCount: Int {
    storage.count - readOffset
  }

  /// Appends incoming HTTP/2 `DATA` payload bytes into the buffer.
  public mutating func append(_ chunk: Data) {
    guard !chunk.isEmpty else { return }
    storage.append(contentsOf: chunk)
  }

  /// Decodes the next complete 5-byte length-prefixed gRPC frame if available, validating the
  /// compression flag and `maxMessageBytes` before copying payload bytes.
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
      let remaining = storage.count - readOffset
      if storage.capacity > 256 * 1024 && remaining < 65536 {
        storage = Array(storage[readOffset...])
      } else {
        storage.removeFirst(readOffset)
      }
      readOffset = 0
    }
  }
}

/// gRPC 5-byte length-prefixed message framing helper (compression flag + big-endian uint32
/// length).
public enum GRPCFraming {
  /// Encodes `payload` with a 5-byte gRPC length-prefixed header.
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
