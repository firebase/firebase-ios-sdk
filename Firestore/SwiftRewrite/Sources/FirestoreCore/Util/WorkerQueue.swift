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
//   C++:     Firestore/core/src/util/async_queue.{h,cc}, executor_libdispatch.mm
//   Android: firebase-firestore/.../util/AsyncQueue.java
//   Web:     packages/firestore/src/util/async_queue_impl.ts
// Swift divergence: clock and RNG protocols (`FirestoreClock`, `FirestoreRandomSource`) for
// deterministic backoff and testing; serial execution is enforced by `FirestoreWorkerExecutor`.

import Dispatch
import Foundation

/// Serial actor executor backed by a dedicated non-cooperative `DispatchQueue` so synchronous
/// `libsqlite3` disk I/O never starves Swift Concurrency's cooperative thread pool.
///
/// Enqueues every actor job onto a serial `DispatchQueue` via `queue.async`, retaining `self`
/// strictly for the lifetime of queued/running jobs and supporting `checkIsolated()` without
/// trapping on Swift 6 runtimes.
final class FirestoreWorkerExecutor: SerialExecutor {
  private let queue: DispatchQueue

  init(label: String) {
    queue = DispatchQueue(label: label, qos: .userInitiated)
  }

  func enqueue(_ job: UnownedJob) {
    queue.async { [self] in
      job.runSynchronously(on: self.asUnownedSerialExecutor())
    }
  }

  func asUnownedSerialExecutor() -> UnownedSerialExecutor {
    UnownedSerialExecutor(ordinary: self)
  }

  func checkIsolated() {
    dispatchPrecondition(condition: .onQueue(queue))
  }
}

/// Single-actor isolation boundary for Firestore engine work on iOS 15+ / macOS 11+ / tvOS 15+.
public actor WorkerQueue {
  private let executor: FirestoreWorkerExecutor
  public let label: String

  public nonisolated var unownedExecutor: UnownedSerialExecutor {
    executor.asUnownedSerialExecutor()
  }

  public init(label: String = "com.google.firebase.firestore.worker") {
    self.label = label
    executor = FirestoreWorkerExecutor(label: label)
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
    Double.random(in: 0.0 ..< 1.0)
  }
}
