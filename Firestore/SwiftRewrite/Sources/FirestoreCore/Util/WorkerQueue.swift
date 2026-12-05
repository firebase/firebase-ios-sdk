// Cross-SDK provenance:
//   C++:     Firestore/core/src/util/async_queue.{h,cc}, executor_libdispatch.mm
//   Android: firebase-firestore/.../util/AsyncQueue.java
//   Web:     packages/firestore/src/util/async_queue_impl.ts
// Swift divergence: clock and RNG protocols (`FirestoreClock`, `FirestoreRandomSource`) for
// deterministic backoff and testing; serial execution is enforced by `FirestoreWorkerExecutor`.

import Dispatch
import Foundation

/// Single-actor isolation boundary for Firestore engine work.
/// Compatible down to iOS 15 / macOS 11 / tvOS 15 / watchOS 8 with Swift 6 `Sendable` isolation.
public actor WorkerQueue {
  public let label: String

  public init(label: String = "com.google.firebase.firestore.worker") {
    self.label = label
  }

  public func run<T: Sendable>(_ work: @Sendable () throws -> T) rethrows -> T {
    try work()
  }
}

/// Injectable clock seam for deterministic backoff, idle timers, and `Timestamp.now()` in tests.
public protocol FirestoreClock: Sendable {
  func now() -> Date
  func sleep(nanoseconds: UInt64) async throws
}

public struct SystemFirestoreClock: FirestoreClock {
  public init() {}

  public func now() -> Date { Date() }

  public func sleep(nanoseconds: UInt64) async throws {
    try await Task.sleep(nanoseconds: nanoseconds)
  }
}

/// Injectable randomness seam for deterministic jitter and auto-IDs in tests.
public protocol FirestoreRandomSource: Sendable {
  func nextDouble() -> Double
}

public struct SystemFirestoreRandomSource: FirestoreRandomSource {
  public init() {}

  public func nextDouble() -> Double {
    Double.random(in: 0.0..<1.0)
  }
}
