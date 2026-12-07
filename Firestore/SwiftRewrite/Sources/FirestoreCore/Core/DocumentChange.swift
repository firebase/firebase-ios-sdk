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
//   C++:     Firestore/core/src/core/view_snapshot.{h,cc} (`DocumentViewChange`)
//   Android: firebase-firestore/.../core/DocumentViewChange.java
//   Web:     packages/firestore/src/core/view_snapshot.ts
// Swift divergence: value-type `struct DocumentChange` carrying optional `oldIndex` and `newIndex`.

import Foundation

public struct DocumentChange: Sendable, Equatable {
  public enum ChangeType: String, Sendable, Equatable {
    case added
    case removed
    case modified
    case metadata
  }

  public let type: ChangeType
  public let document: MutableDocument
  public let oldIndex: Int?
  public let newIndex: Int?

  public init(type: ChangeType, document: MutableDocument, oldIndex: Int?, newIndex: Int?) {
    self.type = type
    self.document = document
    self.oldIndex = oldIndex
    self.newIndex = newIndex
  }
}
