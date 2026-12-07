// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/online_state_tracker.{h,cc}, stream.{h,cc}
//   Android: firebase-firestore/.../remote/OnlineStateTracker.java, AbstractStream.java
//   Web:     packages/firestore/src/remote/online_state_tracker.ts
// Swift divergence: returns state-change deltas (`OnlineState?`) directly to the owning
// `FirestoreClient` actor and holds actor-isolated stream lifecycle state (`RemoteStreamState`)
// so `Remote/` tracks stream generations, timers, and user-scoped write waiters without locks.

import FirestoreTransport
import Foundation

/// Composite key isolating pending mutation completions and waiters per authenticated user.
struct UserBatchKey: Hashable, Sendable {
  let user: User
  let batchID: Int32
}

/// Actor-isolated stream lifecycle state owned by `OnlineStateTracker` inside `FirestoreClient`.
final class RemoteStreamState {
  // Monotonic stream generation counters (mirrors C++ `Stream::close_count_`).
  var watchStreamGeneration: UInt64 = 0
  var writeStreamGeneration: UInt64 = 0

  // Stream open timestamps for 10-second `Healthy` stream detection (`stream.cc:191-198`).
  var watchStreamOpenedAt: Date?
  var writeStreamOpenedAt: Date?

  // Single-flight open coalescing for concurrent Watch and Write opens.
  var watchOpenTask: Task<Void, any Error>?
  var watchOpenTaskUserGen: Int = -1
  var writeOpenTask: Task<Void, any Error>?
  var writeOpenTaskUserGen: Int = -1

  // Write pipeline pump serialization keyed by active `writeStreamGeneration`.
  var activeWriteSendStreamGen: UInt64?
  var needsWritePipelineRefill: Bool = false

  // Cancellable production timers (`online_state_timeout` 10s, Watch/Write idle 60s).
  var onlineStateTimerTask: Task<Void, Never>?
  var onlineStateTimerGeneration: UInt64 = 0

  var watchIdleTimerTask: Task<Void, Never>?
  var watchIdleTimerGeneration: UInt64 = 0

  var writeIdleTimerTask: Task<Void, Never>?
  var writeIdleTimerGeneration: UInt64 = 0

  // User-scoped write completions, async waiters, and early completions (fixes P0-08).
  var userWriteCompletions: [UserBatchKey: @Sendable (GRPCStatus?) -> Void] = [:]
  var userWriteWaiters: [UserBatchKey: CheckedContinuation<Void, any Error>] = [:]
  var userEarlyWriteResults: [UserBatchKey: GRPCStatus?] = [:]
  var pendingWriteAndWaitKeys: Set<UserBatchKey> = []
}

/// Tracks Watch stream connectivity health and transitions between `.unknown`, `.online`, and
/// `.offline`.
final class OnlineStateTracker {
  private static let maxWatchStreamFailures = 1

  let streamState = RemoteStreamState()
  var onUpdateState: ((OnlineState) -> Void)?

  private(set) var state: OnlineState = .unknown
  private var watchStreamFailures: Int = 0
  private(set) var hasOnlineStateTimer: Bool = false

  /// Returns the new `OnlineState` if it changed, else `nil`.
  func handleWatchStreamStart() -> OnlineState? {
    guard watchStreamFailures == 0 else { return nil }
    hasOnlineStateTimer = true
    return setState(.unknown)
  }

  func handleOnlineStateTimeout() -> OnlineState? {
    guard hasOnlineStateTimer else { return nil }
    hasOnlineStateTimer = false
    guard state == .unknown else { return nil }
    return setState(.offline)
  }

  func handleWatchStreamFailure() -> OnlineState? {
    if state == .online {
      return setState(.unknown)
    } else {
      watchStreamFailures += 1
      if watchStreamFailures >= Self.maxWatchStreamFailures {
        hasOnlineStateTimer = false
        return setState(.offline)
      }
      return nil
    }
  }

  func updateState(_ newState: OnlineState) -> OnlineState? {
    hasOnlineStateTimer = false
    watchStreamFailures = 0
    onUpdateState?(newState)
    return setState(newState)
  }

  private func setState(_ newState: OnlineState) -> OnlineState? {
    guard newState != state else { return nil }
    state = newState
    return newState
  }
}
