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

import Foundation

public struct DatabaseID: Sendable, Equatable, Hashable {
  public let projectID: String
  public let databaseID: String

  public init(projectID: String, databaseID: String = "(default)") {
    self.projectID = projectID
    self.databaseID = databaseID
  }

  public static func == (lhs: DatabaseID, rhs: DatabaseID) -> Bool {
    FirestoreCompare.utf8Equal(lhs.projectID, rhs.projectID)
      && FirestoreCompare.utf8Equal(lhs.databaseID, rhs.databaseID)
  }

  public func hash(into hasher: inout Hasher) {
    FirestoreCompare.hashUTF8(projectID, into: &hasher)
    FirestoreCompare.hashUTF8(databaseID, into: &hasher)
  }
}
