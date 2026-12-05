import Dispatch
import Foundation
import Network

/// Network reachability transition emitted by `ConnectivityMonitor`.
public struct NetworkTransition: Sendable, Equatable {
  public let isReachable: Bool
  public let interfaceChanged: Bool

  public init(isReachable: Bool, interfaceChanged: Bool) {
    self.isReachable = isReachable
    self.interfaceChanged = interfaceChanged
  }
}

/// Pure Swift 6 actor wrapping Apple's `NWPathMonitor` with zero `@unchecked Sendable`.
/// Detects Wi-Fi <-> Cellular switches and offline/online transitions so half-open TCP
/// sockets can be recycled immediately instead of hanging until TCP retransmit timeout.
public actor ConnectivityMonitor {
  private struct PathSnapshot: Sendable, Equatable {
    let isSatisfied: Bool
    let interfaceRawSet: Set<Int>

    init(path: NWPath) {
      self.isSatisfied = (path.status == .satisfied)
      var set: Set<Int> = []
      if path.usesInterfaceType(.wifi) { set.insert(1) }
      if path.usesInterfaceType(.cellular) { set.insert(2) }
      if path.usesInterfaceType(.wiredEthernet) { set.insert(3) }
      if path.usesInterfaceType(.loopback) { set.insert(4) }
      if path.usesInterfaceType(.other) { set.insert(5) }
      self.interfaceRawSet = set
    }
  }

  private let queue: DispatchQueue
  private var monitor: NWPathMonitor?
  private var lastSnapshot: PathSnapshot?
  private var callback: (@Sendable (NetworkTransition) async -> Void)?

  public init(label: String = "com.google.firebase.firestore.connectivity") {
    self.queue = DispatchQueue(label: label, qos: .utility)
  }

  public func start(onChange: @escaping @Sendable (NetworkTransition) async -> Void) {
    guard monitor == nil else { return }
    self.callback = onChange
    let mon = NWPathMonitor()
    mon.pathUpdateHandler = { [weak self] path in
      let snap = PathSnapshot(path: path)
      Task {
        await self?.process(snap)
      }
    }
    self.monitor = mon
    mon.start(queue: queue)
  }

  public func stop() {
    monitor?.cancel()
    monitor = nil
    callback = nil
    lastSnapshot = nil
  }

  private func process(_ next: PathSnapshot) async {
    guard let prev = lastSnapshot else {
      lastSnapshot = next
      return
    }
    lastSnapshot = next
    guard next != prev else { return }
    let interfaceChanged = (next.isSatisfied && prev.isSatisfied && next.interfaceRawSet != prev.interfaceRawSet)
    let transition = NetworkTransition(
      isReachable: next.isSatisfied,
      interfaceChanged: interfaceChanged
    )
    if let callback {
      await callback(transition)
    }
  }
}
