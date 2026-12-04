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

// TODO: Remove `@preconcurrency` when the interop protocols are `Sendable`.
@preconcurrency import FirebaseAppCheckInterop
@preconcurrency import FirebaseAuthInterop
import Foundation

private import FirebaseCoreInternal

/// Gets the Firebase Authentication and Firebase App Check tokens of the requests.
///
/// When the server rejects a token, ``refresh(rejected:)`` refreshes it. The requests that the
/// server rejects with the same token share one refresh.
final class TokenProvider: Sendable {
  private let auth: AuthInterop?
  private let appCheck: AppCheckInterop?
  private let authRefresher = TokenRefresher()
  private let appCheckRefresher = TokenRefresher()

  init(auth: AuthInterop?, appCheck: AppCheckInterop?) {
    self.auth = auth
    self.appCheck = appCheck
  }

  /// The tokens that a request carries.
  struct Tokens: Sendable {
    /// The Firebase Authentication ID token of the signed-in user, or `nil` without a signed-in
    /// user, or when the app doesn't use Firebase Authentication.
    let auth: String?

    /// The Firebase App Check token, the placeholder token that App Check returns with an error, or
    /// `nil` when the app doesn't use App Check.
    let appCheck: String?

    static let none = Tokens(auth: nil, appCheck: nil)
  }

  /// Returns the tokens of a request.
  ///
  /// When the task is cancelled, it stops waiting for the providers at once, even when they never
  /// answer, so that a cancelled request and ``RequestExecutor/terminate()`` end promptly.
  ///
  /// - Throws: The error of Firebase Authentication when the token of the signed-in user can't be
  ///   retrieved: the request must not run with the permissions of a signed-out user; or a
  ///   `CancellationError`.
  func tokens() async throws -> Tokens {
    // A `Task`, not `async let`, works around a Swift 6.3 regression; see
    // https://github.com/firebase/firebase-ios-sdk/issues/15974.
    let appCheckToken = Task { await self.appCheckToken(forcingRefresh: false) }
    return try await withTaskCancellationHandler {
      do {
        let authToken = try await self.authToken(forcingRefresh: false)
        // An empty token is not sent, like no token.
        return await Tokens(auth: authToken.flatMap { $0.isEmpty ? nil : $0 },
                            appCheck: appCheckToken.value.flatMap { $0.isEmpty ? nil : $0 })
      } catch {
        appCheckToken.cancel()
        throw error
      }
    } onCancel: {
      appCheckToken.cancel()
    }
  }

  /// Refreshes the tokens that a server rejected.
  ///
  /// The requests that the server rejected with the same token share the refresh, so a cancelled
  /// request stops waiting for it without stopping it.
  ///
  /// - Parameters:
  ///   - rejected: The tokens of the rejected request.
  ///   - includingAppCheck: Whether the App Check token can be the rejected one. PostgREST checks
  ///     only the Firebase Authentication token: the service checks App Check before.
  func refresh(rejected: Tokens, includingAppCheck: Bool) async {
    let box = ThrowingOnceContinuation<Void>()
    try? await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        guard box.store(continuation) else { return }
        Task {
          await self.refreshTokens(rejected: rejected, includingAppCheck: includingAppCheck)
          box.resume(returning: ())
        }
      }
    } onCancel: {
      box.cancel()
    }
  }

  private func refreshTokens(rejected: Tokens, includingAppCheck: Bool) async {
    if let token = rejected.auth, auth != nil {
      await authRefresher.refresh(rejectedToken: token) {
        (try? await self.authToken(forcingRefresh: true)) != nil
      }
    }
    if includingAppCheck, let token = rejected.appCheck, appCheck != nil {
      await appCheckRefresher.refresh(rejectedToken: token) {
        await self.appCheckToken(forcingRefresh: true) != nil
      }
    }
  }

  /// Returns the Firebase Authentication token of the signed-in user, or `nil` without a signed-in
  /// user, or when the app doesn't use Firebase Authentication.
  ///
  /// - Throws: The error of Firebase Authentication, or a `CancellationError` as soon as the task
  ///   is cancelled, even when Firebase Authentication hasn't answered.
  private func authToken(forcingRefresh: Bool) async throws -> String? {
    guard let auth else { return nil }
    try Task.checkCancellation()
    let box = ThrowingOnceContinuation<String?>()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        guard box.store(continuation) else { return }
        auth.getToken(forcingRefresh: forcingRefresh) { token, error in
          if let error {
            box.resume(throwing: error)
          } else {
            box.resume(returning: token)
          }
        }
      }
    } onCancel: {
      box.cancel()
    }
  }

  private func appCheckToken(forcingRefresh: Bool) async -> String? {
    guard let appCheck, !Task.isCancelled else { return nil }
    let box = OnceContinuation()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard box.store(continuation) else { return }
        appCheck.getToken(forcingRefresh: forcingRefresh) { result in
          if let error = result.error {
            // The placeholder token is sent, so that the server decides whether App Check is
            // enforced.
            SQLLog.warning(
              .appCheckTokenFailed,
              "Error getting the App Check token; using the placeholder token instead. " +
                "Error: \(error)"
            )
          }
          box.resume(returning: result.token)
        }
      }
    } onCancel: {
      box.cancel()
    }
  }
}

/// Resumes a `CheckedContinuation<String?, Never>` at most once, even when task cancellation races
/// with the completion callback of `AppCheckInterop.getToken`.
private final class OnceContinuation: Sendable {
  private enum State {
    case idle
    case waiting(CheckedContinuation<String?, Never>)
    case cancelled
    case completed
  }

  private let state = UnfairLock<State>(.idle)

  /// Stores `continuation` and returns `true`, or resumes it immediately with `nil` and returns
  /// `false` if cancellation already arrived.
  func store(_ continuation: CheckedContinuation<String?, Never>) -> Bool {
    let shouldResumeNil = state.withLock { state -> Bool in
      switch state {
      case .idle:
        state = .waiting(continuation)
        return false
      case .cancelled, .completed, .waiting:
        state = .completed
        return true
      }
    }
    if shouldResumeNil {
      continuation.resume(returning: nil)
      return false
    }
    return true
  }

  func resume(returning value: String?) {
    let continuation = state.withLock { state -> CheckedContinuation<String?, Never>? in
      guard case let .waiting(continuation) = state else { return nil }
      state = .completed
      return continuation
    }
    continuation?.resume(returning: value)
  }

  func cancel() {
    let continuation = state.withLock { state -> CheckedContinuation<String?, Never>? in
      switch state {
      case .idle:
        state = .cancelled
        return nil
      case let .waiting(continuation):
        state = .completed
        return continuation
      case .cancelled, .completed:
        return nil
      }
    }
    continuation?.resume(returning: nil)
  }
}

/// Resumes a `CheckedContinuation<Value, any Error>` at most once: with the result of a callback,
/// or with a `CancellationError` when the task is cancelled first.
private final class ThrowingOnceContinuation<Value: Sendable>: Sendable {
  private enum State {
    case idle
    case waiting(CheckedContinuation<Value, any Error>)
    case cancelled
    case completed
  }

  private let state = UnfairLock<State>(.idle)

  /// Stores `continuation` and returns `true`, or resumes it at once with a `CancellationError`
  /// and returns `false` when the task was cancelled before.
  func store(_ continuation: CheckedContinuation<Value, any Error>) -> Bool {
    let isCancelled = state.withLock { state -> Bool in
      switch state {
      case .idle:
        state = .waiting(continuation)
        return false
      case .cancelled, .completed, .waiting:
        state = .completed
        return true
      }
    }
    if isCancelled {
      continuation.resume(throwing: CancellationError())
      return false
    }
    return true
  }

  func resume(returning value: Value) {
    take()?.resume(returning: value)
  }

  func resume(throwing error: any Error) {
    take()?.resume(throwing: error)
  }

  func cancel() {
    let continuation = state.withLock { state -> CheckedContinuation<Value, any Error>? in
      switch state {
      case .idle:
        state = .cancelled
        return nil
      case let .waiting(continuation):
        state = .completed
        return continuation
      case .cancelled, .completed:
        return nil
      }
    }
    continuation?.resume(throwing: CancellationError())
  }

  /// Returns the waiting continuation, which the caller then resumes, or `nil` after the first
  /// resumption.
  private func take() -> CheckedContinuation<Value, any Error>? {
    state.withLock { state in
      guard case let .waiting(continuation) = state else { return nil }
      state = .completed
      return continuation
    }
  }
}

/// Runs one refresh for all the requests that a server rejected with the same token.
///
/// A refresh that succeeded serves the later requests with the same rejected token, which the
/// provider no longer returns. A refresh that failed is forgotten, so that the next request that
/// the server rejects with that token refreshes it again.
private actor TokenRefresher {
  private var rejectedToken: String?
  private var refresh: Task<Bool, Never>?

  /// - Parameter operation: Refreshes the token, and returns whether it succeeded.
  func refresh(rejectedToken token: String,
               _ operation: @escaping @Sendable () async -> Bool) async {
    if token == rejectedToken, let refresh {
      // A refresh for this token is running or has succeeded.
      _ = await refresh.value
      return
    }
    rejectedToken = token
    let refresh = Task { await operation() }
    self.refresh = refresh
    let succeeded = await refresh.value
    if !succeeded, rejectedToken == token {
      rejectedToken = nil
      self.refresh = nil
    }
  }
}
