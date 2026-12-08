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
//   C++:     Firestore/core/src/core/database_info.{h,cc}
//   Android: firebase-firestore/.../core/DatabaseInfo.java
//   Web:     packages/firestore/src/core/database_info.ts

import Foundation

/// Immutable configuration identifying a Firestore database instance and endpoint.
public struct DatabaseInfo: Sendable, Equatable {
  public let databaseID: DatabaseID
  public let persistenceKey: String
  public let host: String
  public let sslEnabled: Bool

  public init(databaseID: DatabaseID,
              persistenceKey: String = "",
              host: String = "firestore.googleapis.com",
              sslEnabled: Bool = true) {
    self.databaseID = databaseID
    self.persistenceKey = persistenceKey
    self.host = host
    self.sslEnabled = sslEnabled
  }
}
