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
//   C++:     Firestore/core/src/remote/online_state_tracker.{h,cc}
//   Android: firebase-firestore/.../remote/OnlineStateTracker.java
//   Web:     packages/firestore/src/remote/online_state_tracker.ts

import Foundation

/// Tracks Watch stream connectivity health and transitions between `.unknown`, `.online`, and
/// `.offline`, mirroring `remote/online_state_tracker.cc` and Android `OnlineStateTracker.java`.
final class OnlineStateTracker {
  private static let maxWatchStreamFailures = 1

  var onUpdateState: ((OnlineState) -> Void)?

  private(set) var state: OnlineState = .unknown
  private var watchStreamFailures: Int = 0
  private(set) var hasOnlineStateTimer: Bool = false
  private var shouldWarnClientIsOffline: Bool = true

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
    logClientOfflineWarningIfNecessary(
      reason: "Backend didn't respond within 10 seconds."
    )
    return setState(.offline)
  }

  func handleWatchStreamFailure(reason: String = "") -> OnlineState? {
    if state == .online {
      return setState(.unknown)
    } else {
      watchStreamFailures += 1
      if watchStreamFailures >= Self.maxWatchStreamFailures {
        hasOnlineStateTimer = false
        logClientOfflineWarningIfNecessary(
          reason: reason.isEmpty
            ? "Connection failed \(watchStreamFailures) times."
            : "Connection failed \(watchStreamFailures) times. Most recent error: \(reason)"
        )
        return setState(.offline)
      }
      return nil
    }
  }

  func updateState(_ newState: OnlineState) -> OnlineState? {
    hasOnlineStateTimer = false
    watchStreamFailures = 0
    if newState == .online {
      shouldWarnClientIsOffline = false
    }
    onUpdateState?(newState)
    return setState(newState)
  }

  private func setState(_ newState: OnlineState) -> OnlineState? {
    guard newState != state else { return nil }
    state = newState
    return newState
  }

  private func logClientOfflineWarningIfNecessary(reason: String) {
    guard shouldWarnClientIsOffline else { return }
    shouldWarnClientIsOffline = false
    FirestoreCoreLogger.warn(
      "OnlineStateTracker",
      "Could not reach Cloud Firestore backend. \(reason) "
        + "This typically indicates that your device does not have a healthy Internet connection "
        + "at the moment. The client will operate in offline mode until it is able to successfully "
        + "connect to the backend."
    )
  }
}
