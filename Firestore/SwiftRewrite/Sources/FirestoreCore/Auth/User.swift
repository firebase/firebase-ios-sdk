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
//   C++:     Firestore/core/src/credentials/user.{h,cc}
//   Android: firebase-firestore/.../auth/User.java
//   Web:     packages/firestore/src/auth/user.ts

import Foundation

/// Identifies the authenticated Firebase Auth user (or `.unauthenticated` when signed out).
public struct User: Sendable, Equatable, Hashable {
  public let uid: String?
  public static let unauthenticated = User(uid: nil)

  public var isAuthenticated: Bool { uid != nil }

  public init(uid: String?) {
    self.uid = uid
  }
}
