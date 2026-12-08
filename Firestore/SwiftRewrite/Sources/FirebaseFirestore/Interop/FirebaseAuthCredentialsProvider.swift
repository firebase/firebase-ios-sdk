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

#if canImport(FirebaseCore) && canImport(FirebaseCoreExtension)
  #if canImport(FirebaseAuthInterop) && canImport(FirebaseAppCheckInterop)
    internal import FirebaseAuthInterop
    import FirebaseCore
    internal import FirebaseCoreExtension
    internal import FirestoreCore
    internal import FirestoreTransport
    import Foundation

    private let authStateDidChangeNotificationName = Notification
      .Name("FIRAuthStateDidChangeInternalNotification")
    private let authStateDidChangeAppKey = "FIRAuthStateDidChangeInternalNotificationAppKey"
    private let authStateDidChangeUIDKey = "FIRAuthStateDidChangeInternalNotificationUIDKey"

    /// Bridges `FirebaseAuthInterop` into `FirestoreCore.AuthTokenProvider`, reading the initial
    /// UID
    /// via `auth.getUserID()` and observing `FIRAuthStateDidChangeInternalNotification` for user
    /// switches.
    // SAFETY: Holds only immutable/lock-synchronized Firebase Auth interop references and callback queue.
    final class FirebaseAuthTokenAdapter: FirestoreCore.AuthTokenProvider, @unchecked Sendable {
      private static let maxTokenSwitchRetries = 16

      // SAFETY: Mutable state (`forceNextRefresh`, `tokenCounter`, `currentUser`, `changeHandler`,
      // `hasPendingUserChange`, `observerToken`, `stopped`) is synchronized by `lock`.
      private weak var app: FirebaseApp?
      private let auth: any AuthInterop
      private let lock = NSLock()
      private var forceNextRefresh = false
      private var tokenCounter: Int = 0
      private var currentUser: User
      private var changeHandler: (@Sendable (User) -> Void)?
      private var hasPendingUserChange = false
      private var observerToken: (any NSObjectProtocol)?
      private var stopped = false

      var initialUser: User {
        lock.lock()
        defer { lock.unlock() }
        return currentUser
      }

      init(app: FirebaseApp, auth: any AuthInterop) {
        self.app = app
        self.auth = auth
        currentUser = User(uid: auth.getUserID())
        observerToken = NotificationCenter.default.addObserver(
          forName: authStateDidChangeNotificationName,
          object: nil,
          queue: nil
        ) { [weak self] notification in
          self?.handleAuthNotification(notification)
        }
        // Re-read the current user ID after registering the observer if no notification has arrived
        // yet so an auth state change racing with observer attachment is not missed.
        let latestUID = auth.getUserID()
        lock.lock()
        if tokenCounter == 0 {
          currentUser = User(uid: latestUID)
        }
        lock.unlock()
      }

      deinit {
        stopObserving()
      }

      func setChangeHandler(_ handler: (@Sendable (User) -> Void)?) {
        let pendingUser: User? = {
          lock.lock()
          defer { lock.unlock() }
          if stopped {
            changeHandler = nil
            return nil
          }
          changeHandler = handler
          if handler != nil, hasPendingUserChange {
            hasPendingUserChange = false
            return currentUser
          }
          return nil
        }()
        if let pendingUser {
          handler?(pendingUser)
        }
      }

      func stopObserving() {
        let tokenToRemove: (any NSObjectProtocol)? = {
          lock.lock()
          defer { lock.unlock() }
          stopped = true
          changeHandler = nil
          hasPendingUserChange = false
          tokenCounter += 1
          let tok = observerToken
          observerToken = nil
          return tok
        }()
        if let tokenToRemove {
          NotificationCenter.default.removeObserver(tokenToRemove)
        }
      }

      private func handleAuthNotification(_ notification: Notification) {
        guard let expectedApp = app else { return }
        let userInfo = notification.userInfo
        guard let notifiedApp = userInfo?[authStateDidChangeAppKey] as? FirebaseApp,
              expectedApp.isEqual(notifiedApp)
        else {
          return
        }
        let uid = userInfo?[authStateDidChangeUIDKey] as? String
        let nextUser = User(uid: uid)
        let handler: (@Sendable (User) -> Void)? = {
          lock.lock()
          defer { lock.unlock() }
          guard !stopped else { return nil }
          currentUser = nextUser
          tokenCounter += 1
          forceNextRefresh = false
          if changeHandler == nil {
            hasPendingUserChange = true
          }
          return changeHandler
        }()
        handler?(nextUser)
      }

      func token(forceRefresh: Bool) async throws -> String? {
        for _ in 0 ..< Self.maxTokenSwitchRetries {
          try Task.checkCancellation()
          let (isStoppedBefore, shouldForce, initialCounter): (Bool, Bool, Int) = {
            lock.lock()
            defer { lock.unlock() }
            if stopped {
              return (true, false, tokenCounter)
            }
            let f = forceRefresh || forceNextRefresh
            forceNextRefresh = false
            return (false, f, tokenCounter)
          }()
          if isStoppedBefore {
            throw GRPCStatus(code: .cancelled, message: "Auth credentials provider was stopped.")
          }
          let outcome: Result<String?, any Error> = await withCheckedContinuation { cont in
            auth.getToken(forcingRefresh: shouldForce) { token, error in
              if let error {
                cont.resume(returning: .failure(error))
              } else {
                cont.resume(returning: .success(token))
              }
            }
          }
          let (isStoppedAfter, currentCounter): (Bool, Int) = {
            lock.lock()
            defer { lock.unlock() }
            return (stopped, tokenCounter)
          }()
          if isStoppedAfter {
            throw GRPCStatus(code: .cancelled, message: "Auth credentials provider was stopped.")
          }
          if currentCounter != initialCounter {
            continue
          }
          switch outcome {
          case let .success(token):
            return token
          case let .failure(error):
            let nsError = error as NSError
            FirestoreLogger.warning(
              "Firebase Auth getToken failed (\(nsError.domain):\(nsError.code)): "
                + "\(nsError.localizedDescription)"
            )
            if nsError.domain == FirestoreErrorDomain,
               let code = GRPCStatusCode(rawValue: Int32(nsError.code)) {
              throw GRPCStatus(code: code, message: nsError.localizedDescription)
            }
            throw GRPCStatus(code: .unknown, message: nsError.localizedDescription)
          }
        }
        throw GRPCStatus(
          code: .aborted,
          message: "getToken aborted due to concurrent token change."
        )
      }

      func invalidateToken() async {
        setForceNextRefresh()
      }

      private func setForceNextRefresh() {
        lock.lock()
        forceNextRefresh = true
        lock.unlock()
      }
    }

    // SAFETY: Holds only immutable Firebase App Check interop reference, immutable `appName`, and
    // lock-synchronized refresh and notification observer state.
  #endif
#endif
