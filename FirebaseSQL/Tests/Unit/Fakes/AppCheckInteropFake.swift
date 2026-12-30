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

@preconcurrency import FirebaseAppCheckInterop
import Foundation

private import FirebaseCoreInternal

/// An `AppCheckInterop` that returns a token, and the next token of `refreshedTokens` on each
/// forced refresh. With an error, it returns the placeholder token and the error, like App Check.
final class AppCheckInteropFake: NSObject, AppCheckInterop, Sendable {
  /// The token that App Check returns with an error.
  static let placeholderToken = "placeholder-token"

  private struct State {
    var token: String
    var refreshedTokens: [String]
    var error: (any Error)?
    var calls: [Bool] = []
  }

  /// Answers a call of `getToken(forcingRefresh:)` with a token.
  typealias Handler = @Sendable (_ forcingRefresh: Bool) async -> String

  private let state: UnfairLock<State>
  private let handler: Handler?

  init(token: String, refreshedTokens: [String] = []) {
    state = UnfairLock(State(token: token, refreshedTokens: refreshedTokens, error: nil))
    handler = nil
  }

  init(error: any Error) {
    state = UnfairLock(State(token: Self.placeholderToken, refreshedTokens: [], error: error))
    handler = nil
  }

  /// Creates a fake whose `handler` answers every call.
  init(handler: @escaping Handler) {
    state = UnfairLock(State(token: "", refreshedTokens: [], error: nil))
    self.handler = handler
  }

  /// The `forcingRefresh` argument of each call, in order.
  var calls: [Bool] {
    state.withLock { $0.calls }
  }

  /// The number of forced refreshes.
  var forcedRefreshCount: Int {
    calls.filter { $0 }.count
  }

  func getToken(forcingRefresh: Bool) async -> any FIRAppCheckTokenResultInterop {
    if let handler {
      state.withLock { $0.calls.append(forcingRefresh) }
      return await AppCheckTokenResultFake(token: handler(forcingRefresh), error: nil)
    }
    return state.withLock { state -> AppCheckTokenResultFake in
      state.calls.append(forcingRefresh)
      if forcingRefresh, !state.refreshedTokens.isEmpty {
        state.token = state.refreshedTokens.removeFirst()
      }
      return AppCheckTokenResultFake(token: state.token, error: state.error)
    }
  }

  func tokenDidChangeNotificationName() -> String {
    "AppCheckInteropFakeTokenDidChange"
  }

  func notificationTokenKey() -> String {
    "token"
  }

  func notificationAppNameKey() -> String {
    "appName"
  }
}

/// The result of ``AppCheckInteropFake``.
private final class AppCheckTokenResultFake: NSObject, FIRAppCheckTokenResultInterop, Sendable {
  let token: String
  let error: (any Error)?

  init(token: String, error: (any Error)?) {
    self.token = token
    self.error = error
  }
}

/// The error of ``AppCheckInteropFake``.
struct AppCheckErrorFake: Error {}
