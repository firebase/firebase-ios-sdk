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
//   C++:     Firestore/core/src/remote/stream.{h,cc}
//   Android: firebase-firestore/.../remote/AbstractStream.java, Stream.java
//   Web:     packages/firestore/src/remote/persistent_stream.ts

import FirestoreTransport
import Foundation

/// Shared lifecycle state and timers for bidirectional Firestore streams (`WatchStream` and
/// `WriteStream`), mirroring C++ `Stream` and Android `AbstractStream`.
///
/// Owned strictly inside `FirestoreClient`'s serial actor isolation domain.
class PersistentStream {
  static let healthCheckTimeoutNanos: UInt64 = 10_000_000_000
  static let idleTimeoutNanos: UInt64 = 60_000_000_000

  var stream: (any TransportBidiStream)?
  var readerTask: Task<Void, Never>?
  var reconnectTask: Task<Void, Never>?
  var openTask: Task<Void, any Error>?
  var openTaskUserGen: Int = -1

  /// Monotonic stream generation counter mirroring C++ `Stream::close_count_`.
  var generation: UInt64 = 0

  var isHealthy: Bool = false
  var healthTimerTask: Task<Void, Never>?

  var idleTimerTask: Task<Void, Never>?
  var idleTimerGeneration: UInt64 = 0

  var backoff = ExponentialBackoff()
  var requestCount: Int = 0

  var isOpen: Bool { stream != nil }

  deinit {
    readerTask?.cancel()
    reconnectTask?.cancel()
    openTask?.cancel()
    healthTimerTask?.cancel()
    idleTimerTask?.cancel()
  }

  @discardableResult
  func advanceGeneration() -> UInt64 {
    generation &+= 1
    return generation
  }

  func cancelHealthTimer() {
    healthTimerTask?.cancel()
    healthTimerTask = nil
    isHealthy = false
  }

  func scheduleHealthTimer(generation streamGen: UInt64,
                           clock: any FirestoreClock,
                           onHealthy: @escaping @Sendable (UInt64) async -> Void) {
    cancelHealthTimer()
    healthTimerTask = Task {
      do {
        try await clock.sleep(nanoseconds: Self.healthCheckTimeoutNanos)
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      await onHealthy(streamGen)
    }
  }

  func markHealthyIfMatching(generation streamGen: UInt64) -> Bool {
    guard streamGen == generation, stream != nil else { return false }
    healthTimerTask = nil
    isHealthy = true
    return true
  }

  func cancelIdleTimer() {
    idleTimerGeneration &+= 1
    idleTimerTask?.cancel()
    idleTimerTask = nil
  }

  func scheduleIdleTimerIfNeeded(clock: any FirestoreClock,
                                 onIdle: @escaping @Sendable (UInt64) async -> Void) {
    guard idleTimerTask == nil else { return }
    idleTimerGeneration &+= 1
    let idleGen = idleTimerGeneration
    idleTimerTask = Task {
      do {
        try await clock.sleep(nanoseconds: Self.idleTimeoutNanos)
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      await onIdle(idleGen)
    }
  }

  func consumeIdleTimer(generation gen: UInt64) -> Bool {
    guard gen == idleTimerGeneration else { return false }
    idleTimerTask = nil
    return true
  }

  func cancelReconnect() {
    reconnectTask?.cancel()
    reconnectTask = nil
  }

  func cancelOpen() {
    openTask?.cancel()
    openTask = nil
  }

  func resetBackoff(now: Date) {
    backoff.reset(now: now)
  }
}

/// Watch stream state owned by `RemoteStore`, mirroring C++ `WatchStream` and Android
/// `WatchStream.java`.
final class WatchStream: PersistentStream {
  var sentTargets: [Int32: Data] = [:]
  var sentTargetReadTimes: [Int32: SnapshotVersion] = [:]
  var aggregator = WatchChangeAggregator()
}

/// Write stream state owned by `RemoteStore`, mirroring C++ `WriteStream` and Android
/// `WriteStream.java`.
final class WriteStream: PersistentStream {
  var handshakeComplete: Bool = false
  var activeSendStreamGen: UInt64?
  var inFlightBatchIDs: [Int32] = []
}
