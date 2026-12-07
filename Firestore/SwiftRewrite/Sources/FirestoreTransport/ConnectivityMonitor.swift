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
//   C++:     Firestore/core/src/remote/connectivity_monitor_apple.{h,mm}
//   Android: firebase-firestore/.../remote/AndroidConnectivityMonitor.java
//   Web:     packages/firestore/src/remote/connectivity_monitor_noop.ts
// Swift divergence: pure Swift 6 actor wrapping Apple `NWPathMonitor` with FIFO `AsyncStream`
// delivery and deterministic cancellation in `stop()` and `deinit`.

import Dispatch
import Network

/// Network reachability transition emitted by `ConnectivityMonitor`.
public struct NetworkTransition: Sendable, Equatable {
  /// Whether the system currently reports a satisfied network path.
  public let isReachable: Bool
  /// Whether connectivity remained satisfied while switching active interface types.
  public let interfaceChanged: Bool

  /// Creates a network transition value.
  public init(isReachable: Bool, interfaceChanged: Bool) {
    self.isReachable = isReachable
    self.interfaceChanged = interfaceChanged
  }
}

/// Pure Swift 6 actor wrapping Apple's `NWPathMonitor` with zero `@unchecked Sendable`.
/// Detects Wi-Fi <-> Cellular switches and offline/online transitions so half-open TCP
/// sockets can be recycled immediately instead of hanging until TCP retransmit timeout.
public actor ConnectivityMonitor {
  struct PathSnapshot: Sendable, Equatable {
    let isSatisfied: Bool
    let interfaceRawSet: Set<Int>

    init(isSatisfied: Bool, interfaceRawSet: Set<Int>) {
      self.isSatisfied = isSatisfied
      self.interfaceRawSet = interfaceRawSet
    }

    init(path: NWPath) {
      isSatisfied = (path.status == .satisfied)
      guard isSatisfied else {
        interfaceRawSet = []
        return
      }
      var set: Set<Int> = []
      if path.usesInterfaceType(.wifi) { set.insert(1) }
      if path.usesInterfaceType(.cellular) { set.insert(2) }
      if path.usesInterfaceType(.wiredEthernet) { set.insert(3) }
      if path.usesInterfaceType(.loopback) { set.insert(4) }
      if path.usesInterfaceType(.other) { set.insert(5) }
      interfaceRawSet = set
    }
  }

  private let queue: DispatchQueue
  private var monitor: NWPathMonitor?
  private var snapshotContinuation: AsyncStream<PathSnapshot>.Continuation?
  private var consumerTask: Task<Void, Never>?
  private var lastSnapshot: PathSnapshot?
  private var callback: (@Sendable (NetworkTransition) async -> Void)?
  private var isRunning: Bool = false
  private var generation: UInt64 = 0

  /// Creates a connectivity monitor backed by a dedicated dispatch queue with `label`.
  public init(label: String = "com.google.firebase.firestore.connectivity") {
    queue = DispatchQueue(label: label, qos: .utility)
  }

  deinit {
    monitor?.cancel()
    snapshotContinuation?.finish()
    consumerTask?.cancel()
  }

  private func startConsumer(onChange: @escaping @Sendable (NetworkTransition) async -> Void)
    -> AsyncStream<PathSnapshot>.Continuation {
    generation &+= 1
    let activeGeneration = generation
    isRunning = true
    callback = onChange
    let (stream, continuation) = AsyncStream<PathSnapshot>.makeStream()
    snapshotContinuation = continuation
    consumerTask = Task { [weak self] in
      for await snap in stream {
        guard let self, !Task.isCancelled else { break }
        await self.process(snap, generation: activeGeneration)
      }
    }
    return continuation
  }

  /// Starts observing OS network path updates and delivers transitions in FIFO order.
  public func start(onChange: @escaping @Sendable (NetworkTransition) async -> Void) {
    guard !isRunning else { return }
    let continuation = startConsumer(onChange: onChange)
    let mon = NWPathMonitor()
    mon.pathUpdateHandler = { path in
      continuation.yield(PathSnapshot(path: path))
    }
    monitor = mon
    mon.start(queue: queue)
  }

  /// Internal test seam starting the FIFO consumer pipeline without attaching an OS
  /// `NWPathMonitor`.
  func startForTesting(onChange: @escaping @Sendable (NetworkTransition) async -> Void) {
    guard !isRunning else { return }
    _ = startConsumer(onChange: onChange)
  }

  /// Internal test seam injecting a synthetic `PathSnapshot` into the FIFO stream.
  func yieldSnapshotForTesting(_ snapshot: PathSnapshot) {
    snapshotContinuation?.yield(snapshot)
  }

  /// Stops observing network path updates and cancels any pending transition delivery.
  public func stop() {
    generation &+= 1
    isRunning = false
    monitor?.cancel()
    monitor = nil
    snapshotContinuation?.finish()
    snapshotContinuation = nil
    consumerTask?.cancel()
    consumerTask = nil
    callback = nil
    lastSnapshot = nil
  }

  private func process(_ next: PathSnapshot, generation expectedGeneration: UInt64) async {
    guard isRunning, generation == expectedGeneration else { return }
    guard let prev = lastSnapshot else {
      lastSnapshot = next
      return
    }
    lastSnapshot = next
    guard next != prev else { return }
    // Collapse consecutive unsatisfied paths so transient interface-flag changes while offline
    // do not emit duplicate unreachable transitions (matching connectivity_monitor_apple.mm).
    if !prev.isSatisfied, !next.isSatisfied {
      return
    }
    let interfaceChanged =
      (next.isSatisfied && prev.isSatisfied && next.interfaceRawSet != prev.interfaceRawSet)
    let transition = NetworkTransition(
      isReachable: next.isSatisfied,
      interfaceChanged: interfaceChanged
    )
    if let callback {
      await callback(transition)
    }
  }
}
