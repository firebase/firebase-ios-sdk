// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/online_state_tracker.{h,cc}
//   Android: firebase-firestore/.../remote/OnlineStateTracker.java
//   Web:     packages/firestore/src/remote/online_state_tracker.ts
// Swift divergence: returns state-change deltas (`OnlineState?`) directly to the owning
// `FirestoreClient` actor rather than invoking a stored callback closure.

import Foundation

/// Tracks Watch stream connectivity health and transitions between `.unknown`, `.online`, and `.offline`.
final class OnlineStateTracker {
  private static let maxWatchStreamFailures = 1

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
    return setState(newState)
  }

  private func setState(_ newState: OnlineState) -> OnlineState? {
    guard newState != state else { return nil }
    state = newState
    return newState
  }
}
