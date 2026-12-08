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
    internal import FirebaseAppCheckInterop
    import FirebaseCore
    internal import FirebaseCoreExtension
    internal import FirestoreCore
    internal import FirestoreTransport
    import Foundation

    final class FirebaseAppCheckTokenAdapter: FirestoreCore.AppCheckTokenProvider,
      @unchecked Sendable {
      // SAFETY: `forceNextRefresh` and `observerToken` are synchronized by `lock`.
      private let appName: String?
      private let appCheck: any AppCheckInterop
      private let lock = NSLock()
      private var forceNextRefresh = false
      private var observerToken: (any NSObjectProtocol)?

      init(app: FirebaseApp? = nil, appCheck: any AppCheckInterop) {
        appName = app?.name
        self.appCheck = appCheck
        let notificationName = Notification.Name(appCheck.tokenDidChangeNotificationName())
        observerToken = NotificationCenter.default.addObserver(
          forName: notificationName,
          object: nil,
          queue: nil
        ) { [weak self] notification in
          self?.handleTokenDidChange(notification)
        }
      }

      deinit {
        stopObserving()
      }

      func stopObserving() {
        let tokenToRemove: (any NSObjectProtocol)? = {
          lock.lock()
          defer { lock.unlock() }
          let tok = observerToken
          observerToken = nil
          return tok
        }()
        if let tokenToRemove {
          NotificationCenter.default.removeObserver(tokenToRemove)
        }
      }

      private func handleTokenDidChange(_ notification: Notification) {
        if let expectedAppName = appName {
          let key = appCheck.notificationAppNameKey()
          guard let notifiedAppName = notification.userInfo?[key] as? String,
                notifiedAppName == expectedAppName
          else {
            return
          }
        }
        lock.lock()
        forceNextRefresh = false
        lock.unlock()
      }

      func token(forceRefresh: Bool) async throws -> String? {
        let shouldForce: Bool = {
          lock.lock()
          defer { lock.unlock() }
          let f = forceRefresh || forceNextRefresh
          forceNextRefresh = false
          return f
        }()
        return await withCheckedContinuation { cont in
          appCheck.getToken(forcingRefresh: shouldForce) { result in
            if let error = result.error {
              FirestoreLogger.warning(
                "App Check failed: '\(error.localizedDescription)'"
              )
            }
            cont.resume(returning: result.token)
          }
        }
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
  #endif
#endif
