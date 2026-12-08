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
//   C++:     Firestore/core/src/remote/exponential_backoff.{h,cc}
//   Android: firebase-firestore/.../util/ExponentialBackoff.java
//   Web:     packages/firestore/src/remote/backoff.ts
// Swift divergence: value-type `struct ExponentialBackoff` parameterized by `FirestoreRandomSource`
// and an optional timestamp seam for deterministic unit testing.

import Foundation

/// Deterministic jittered exponential backoff mirroring
/// `firebase-ios-sdk/Firestore/core/src/remote/exponential_backoff.cc`.
public struct ExponentialBackoff: Sendable {
  public let initialDelay: TimeInterval
  public let backoffFactor: Double
  public let maxDelay: TimeInterval
  public let jitterFactor: Double

  public private(set) var currentBase: TimeInterval = 0
  public private(set) var lastAttemptTime: Date? = nil
  private var lastAttemptUptime: TimeInterval? = nil

  public init(initialDelay: TimeInterval = 1.0,
              backoffFactor: Double = 1.5,
              maxDelay: TimeInterval = 60.0,
              jitterFactor: Double = 0.5,
              now: Date? = nil) {
    let validMaxDelay = max(0.0, maxDelay)
    let validInitialDelay = min(max(0.0, initialDelay), validMaxDelay)
    self.initialDelay = validInitialDelay
    self.backoffFactor = max(1.0, backoffFactor)
    self.maxDelay = validMaxDelay
    self.jitterFactor = max(0.0, jitterFactor)
    lastAttemptTime = now
    lastAttemptUptime = now != nil ? ProcessInfo.processInfo.systemUptime : nil
  }

  /// Records the timestamp of the most recent connection or retry attempt.
  public mutating func markAttempt(now: Date? = nil) {
    lastAttemptTime = now ?? Date()
    lastAttemptUptime = ProcessInfo.processInfo.systemUptime
  }

  /// Resets the backoff delay to zero (called after a successful stream message or reachability
  /// recovery).
  public mutating func reset(now: Date? = nil) {
    currentBase = 0
    if let now {
      lastAttemptTime = now
      lastAttemptUptime = ProcessInfo.processInfo.systemUptime
    }
  }

  /// Jumps directly to `maxDelay` (called on `RESOURCE_EXHAUSTED` per `remote_store.cc`).
  public mutating func resetToMax() {
    currentBase = maxDelay
  }

  /// Computes the next jittered delay in seconds (subtracting elapsed time since the previous
  /// attempt using the injected `now` clock or monotonic `systemUptime`) and advances
  /// `currentBase`.
  public mutating func nextDelay(random: any FirestoreRandomSource,
                                 now: Date? = nil) -> TimeInterval {
    let jitter = computeJitter(base: currentBase, random: random)
    let desired = max(0.0, currentBase + jitter)

    let remaining: TimeInterval
    if let now, let lastAttempt = lastAttemptTime {
      let elapsed = max(0.0, now.timeIntervalSince(lastAttempt))
      remaining = max(0.0, desired - elapsed)
    } else if now == nil, let lastUptime = lastAttemptUptime {
      let elapsed = max(0.0, ProcessInfo.processInfo.systemUptime - lastUptime)
      remaining = max(0.0, desired - elapsed)
    } else {
      remaining = desired
    }

    if currentBase == 0 {
      currentBase = initialDelay
    } else {
      currentBase = min(maxDelay, currentBase * backoffFactor)
    }
    return remaining
  }

  private func computeJitter(base: TimeInterval,
                             random: any FirestoreRandomSource) -> TimeInterval {
    guard base > 0, jitterFactor > 0 else { return 0 }
    let unit = min(1.0, max(0.0, random.nextDouble()))
    return (unit - 0.5) * 2.0 * jitterFactor * base
  }
}
