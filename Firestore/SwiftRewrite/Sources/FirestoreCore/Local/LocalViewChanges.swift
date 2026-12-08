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
//   C++:     Firestore/core/src/local/local_view_changes.{h,cc}
//   Android: firebase-firestore/.../local/LocalViewChanges.java
//   Web:     packages/firestore/src/local/local_view_changes.ts

import Foundation

/// A set of document key additions and removals observed by a local query view, passed to
/// `LocalStore.notifyLocalViewChanges(_:)` to maintain `ReferenceSet` pins and LRU sentinels.
public struct LocalViewChanges: Sendable, Equatable {
  public let targetID: Int32
  public let fromCache: Bool
  public let addedKeys: Set<DocumentKey>
  public let removedKeys: Set<DocumentKey>

  public init(targetID: Int32,
              fromCache: Bool,
              addedKeys: Set<DocumentKey>,
              removedKeys: Set<DocumentKey>) {
    self.targetID = targetID
    self.fromCache = fromCache
    self.addedKeys = addedKeys
    self.removedKeys = removedKeys
  }
}
