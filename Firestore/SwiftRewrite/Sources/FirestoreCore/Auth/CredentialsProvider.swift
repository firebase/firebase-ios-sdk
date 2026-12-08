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
//   C++:     Firestore/core/src/credentials/credentials_provider.h, empty_credentials_provider.{h,cc}
//   Android: firebase-firestore/.../auth/CredentialsProvider.java
//   Web:     packages/firestore/src/api/credentials.ts

import Foundation

/// Supplies Firebase Auth bearer tokens to `Datastore` and `RemoteStore`.
public protocol AuthTokenProvider: Sendable {
  func token(forceRefresh: Bool) async throws -> String?
  func invalidateToken() async
}

/// Supplies Firebase App Check tokens to `Datastore` and `RemoteStore`.
public protocol AppCheckTokenProvider: Sendable {
  func token(forceRefresh: Bool) async throws -> String?
  func invalidateToken() async
}

/// Supplies Firebase platform metadata headers (`x-firebase-client`, `x-firebase-client-log-type`,
/// `x-firebase-gmpid`), mirroring `firebase_metadata_provider.h`.
public protocol FirebaseMetadataProvider: Sendable {
  func metadataHeaders() -> [(String, String)]
}

/// No-op Auth token provider used when Firebase Auth is not configured.
public struct EmptyAuthTokenProvider: AuthTokenProvider {
  public init() {}
  public func token(forceRefresh: Bool) async throws -> String? { nil }
  public func invalidateToken() async {}
}

/// No-op App Check token provider used when Firebase App Check is not configured.
public struct EmptyAppCheckTokenProvider: AppCheckTokenProvider {
  public init() {}
  public func token(forceRefresh: Bool) async throws -> String? { nil }
  public func invalidateToken() async {}
}
