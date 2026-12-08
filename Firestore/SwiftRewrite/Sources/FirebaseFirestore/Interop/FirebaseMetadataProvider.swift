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
    import FirebaseCore
    internal import FirebaseCoreExtension
    internal import FirestoreCore
    import Foundation

    /// Supplies `x-firebase-client`, `x-firebase-client-log-type`, and `x-firebase-gmpid` headers
    /// matching `FirebaseMetadataProviderApple`.
    // SAFETY: Reads immutable `FirebaseApp` options and thread-safe `HeartbeatLogger` headers.
    final class FirebaseMetadataProviderAdapter: FirestoreCore.FirebaseMetadataProvider,
      @unchecked Sendable {
      // SAFETY: `app` is a weak reference to thread-safe `FirebaseApp`; `gmpAppID` is immutable.
      private weak var app: FirebaseApp?
      private let gmpAppID: String

      init(app: FirebaseApp) {
        self.app = app
        gmpAppID = app.options.googleAppID
      }

      func metadataHeaders() -> [(String, String)] {
        var headers: [(String, String)] = []
        if let app {
          let heartbeat = app.heartbeatLogger.heartbeatCodeForToday()
          if heartbeat != .none {
            headers.append(("x-firebase-client-log-type", String(heartbeat.rawValue)))
          }
        }
        let userAgent = FirebaseApp.firebaseUserAgent()
        if !userAgent.isEmpty {
          headers.append(("x-firebase-client", userAgent))
        }
        if !gmpAppID.isEmpty {
          headers.append(("x-firebase-gmpid", gmpAppID))
        }
        return headers
      }
    }
  #endif
#endif
