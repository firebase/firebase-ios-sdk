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
//   C++:     Firestore/core/src/core/view_snapshot.{h,cc}
//   Android: firebase-firestore/.../core/ViewSnapshot.java
//   Web:     packages/firestore/src/core/view_snapshot.ts

import Foundation

/// Immutable snapshot emitted by `View` and delivered to `QueryListener`s via `EventManager`.
public struct ViewSnapshot: Sendable, Equatable {
  public let query: Query
  public let documents: [MutableDocument]
  public let documentChanges: [DocumentChange]
  public let isFromCache: Bool
  public let hasPendingWrites: Bool
  public let syncStateChanged: Bool
  public let hasCachedResults: Bool
  public let mutatedKeys: Set<DocumentKey>
  public let synthesizeInitialAddedChanges: Bool
  public let excludesMetadataChanges: Bool

  public init(query: Query,
              documents: [MutableDocument],
              documentChanges: [DocumentChange] = [],
              isFromCache: Bool,
              hasPendingWrites: Bool,
              syncStateChanged: Bool,
              hasCachedResults: Bool = false,
              mutatedKeys: Set<DocumentKey> = [],
              synthesizeInitialAddedChanges: Bool = false,
              excludesMetadataChanges: Bool = false) {
    self.query = query
    self.documents = documents
    self.documentChanges = documentChanges
    self.isFromCache = isFromCache
    self.hasPendingWrites = hasPendingWrites
    self.syncStateChanged = syncStateChanged
    self.hasCachedResults = hasCachedResults
    self.mutatedKeys = mutatedKeys
    self.synthesizeInitialAddedChanges = synthesizeInitialAddedChanges
    self.excludesMetadataChanges = excludesMetadataChanges
  }

  /// Creates an initial snapshot with `.added` changes for every document in `documents`,
  /// mirroring `ViewSnapshot::FromInitialDocuments` (`view_snapshot.cc`).
  public static func fromInitialDocuments(query: Query,
                                          documents: [MutableDocument],
                                          mutatedKeys: Set<DocumentKey>,
                                          isFromCache: Bool,
                                          excludesMetadataChanges: Bool,
                                          hasCachedResults: Bool = false,
                                          synthesizeInitialAddedChanges: Bool = false)
    -> ViewSnapshot {
    let changes: [DocumentChange] = synthesizeInitialAddedChanges
      ? []
      : documents.enumerated().map {
        DocumentChange(type: .added, document: $0.element, oldIndex: nil, newIndex: $0.offset)
      }
    return ViewSnapshot(
      query: query,
      documents: documents,
      documentChanges: changes,
      isFromCache: isFromCache,
      hasPendingWrites: !mutatedKeys.isEmpty,
      syncStateChanged: true,
      hasCachedResults: hasCachedResults,
      mutatedKeys: mutatedKeys,
      synthesizeInitialAddedChanges: synthesizeInitialAddedChanges,
      excludesMetadataChanges: excludesMetadataChanges
    )
  }
}
