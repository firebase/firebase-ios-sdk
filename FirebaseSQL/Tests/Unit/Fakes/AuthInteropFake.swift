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

@preconcurrency import FirebaseAuthInterop
import Foundation

private import FirebaseCoreInternal

/// An `AuthInterop` that returns a token, and the next token of `refreshes` on each forced refresh.
final class AuthInteropFake: NSObject, AuthInterop, Sendable {
  /// Answers a call of `getToken(forcingRefresh:)`.
  typealias Handler = @Sendable (_ forcingRefresh: Bool) async throws -> String?

  private struct State {
    var token: String?
    var refreshes: [Result<String?, any Error>]
    var error: (any Error)?
    var calls: [Bool] = []
  }

  private let state: UnfairLock<State>
  private let handler: Handler?

  /// - Parameters:
  ///   - token: The token of the signed-in user, or `nil` without a signed-in user.
  ///   - refreshes: The results of the forced refreshes, in order. A successful refresh replaces
  ///     the token. Once they are used, a forced refresh returns the token.
  ///   - error: The error of every call, if any.
  init(token: String?, refreshes: [Result<String?, any Error>] = [], error: (any Error)? = nil) {
    state = UnfairLock(State(token: token, refreshes: refreshes, error: error))
    handler = nil
  }

  /// Creates a fake whose `handler` answers every call.
  init(handler: @escaping Handler) {
    state = UnfairLock(State(token: nil, refreshes: []))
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

  func getToken(forcingRefresh: Bool) async throws -> String? {
    state.withLock { $0.calls.append(forcingRefresh) }
    if let handler {
      return try await handler(forcingRefresh)
    }
    return try state.withLock { state -> String? in
      if let error = state.error {
        throw error
      }
      if forcingRefresh, !state.refreshes.isEmpty {
        state.token = try state.refreshes.removeFirst().get()
      }
      return state.token
    }
  }

  func getUserID() -> String? {
    nil
  }
}

/// The error of ``AuthInteropFake``.
struct AuthErrorFake: Error, Equatable {
  var reason = "The token can't be retrieved."
}
