// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/exponential_backoff.{h,cc}
//   Android: firebase-firestore/.../util/ExponentialBackoff.java
//   Web:     packages/firestore/src/remote/backoff.ts
// Swift divergence: value-type `struct ExponentialBackoff` parameterized by `FirestoreRandomSource`
// for deterministic unit testing.

import Foundation

/// Deterministic jittered exponential backoff mirroring
/// `firebase-ios-sdk/Firestore/core/src/remote/exponential_backoff.cc`.
public struct ExponentialBackoff: Sendable {
  public let initialDelay: TimeInterval
  public let backoffFactor: Double
  public let maxDelay: TimeInterval
  public let jitterFactor: Double

  public private(set) var currentBase: TimeInterval = 0

  public init(
    initialDelay: TimeInterval = 1.0,
    backoffFactor: Double = 1.5,
    maxDelay: TimeInterval = 60.0,
    jitterFactor: Double = 0.5
  ) {
    self.initialDelay = initialDelay
    self.backoffFactor = backoffFactor
    self.maxDelay = maxDelay
    self.jitterFactor = jitterFactor
  }

  /// Resets the backoff delay to zero (called after a successful stream message or reachability recovery).
  public mutating func reset() {
    currentBase = 0
  }

  /// Jumps directly to `maxDelay` (called on `RESOURCE_EXHAUSTED` per `remote_store.cc`).
  public mutating func resetToMax() {
    currentBase = maxDelay
  }

  /// Computes the next jittered delay in seconds and advances `currentBase`.
  public mutating func nextDelay(random: any FirestoreRandomSource) -> TimeInterval {
    let jitter = computeJitter(base: currentBase, random: random)
    let desired = min(maxDelay, max(0, currentBase + jitter))

    if currentBase == 0 {
      currentBase = initialDelay
    } else {
      currentBase = min(maxDelay, currentBase * backoffFactor)
    }
    return desired
  }

  private func computeJitter(base: TimeInterval, random: any FirestoreRandomSource) -> TimeInterval {
    guard base > 0, jitterFactor > 0 else { return 0 }
    let unit = min(1.0, max(0.0, random.nextDouble()))
    return (unit - 0.5) * 2.0 * jitterFactor * base
  }
}
