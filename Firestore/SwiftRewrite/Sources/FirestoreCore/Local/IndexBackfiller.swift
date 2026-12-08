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
//   C++:     Firestore/core/src/local/index_backfiller.{h,cc}
//   Android: firebase-firestore/.../local/IndexBackfiller.java
//   Web:     packages/firestore/src/local/index_backfiller.ts

import Foundation

/// Coordinates bounded incremental composite index backfilling across configured collection
/// groups (mirrors Android `IndexBackfiller.java` and C++ `local/index_backfiller.cc`).
final class IndexBackfiller {
  /// Default per-cycle document cap matching C++ `kMaxDocumentsToProcess` and Android
  /// `MAX_DOCUMENTS_TO_PROCESS`.
  static let defaultMaxDocumentsToProcess = 50

  private let persistence: any Persistence
  let maxDocumentsToProcess: Int

  init(persistence: any Persistence,
       maxDocumentsToProcess: Int = IndexBackfiller.defaultMaxDocumentsToProcess) {
    self.persistence = persistence
    self.maxDocumentsToProcess = max(1, maxDocumentsToProcess)
  }

  /// Writes up to `maxDocuments` index entries for `user` in round-robin order by collection
  /// group sequence number, advancing each group's `index_state` strictly to the documents
  /// actually indexed.
  func backfill(for user: User, maxDocuments: Int? = nil) throws -> Int {
    let budgetLimit = maxDocuments ?? maxDocumentsToProcess
    guard budgetLimit > 0 else { return 0 }

    let indexManager = persistence.indexManager(for: user)
    let groups = try indexManager.configuredCollectionGroups()
    guard !groups.isEmpty else { return 0 }

    let overlayCache = persistence.overlayCache(for: user)
    var totalProcessed = 0
    var remainingBudget = budgetLimit

    try persistence.runTransaction("backfillIndexes") {
      var groupStates: [IndexGroupBackfillState] = []
      groupStates.reserveCapacity(groups.count)
      for group in groups {
        if let state = try indexManager.groupBackfillState(for: group) {
          groupStates.append(state)
        }
      }
      groupStates.sort { lhs, rhs in
        if lhs.minSequenceNumber != rhs.minSequenceNumber {
          return lhs.minSequenceNumber < rhs.minSequenceNumber
        }
        return FirestoreCompare.utf8Less(lhs.group, rhs.group)
      }

      for entry in groupStates {
        guard remainingBudget > 0 else { break }
        let processed = try writeEntriesForCollectionGroup(
          entry,
          indexManager: indexManager,
          overlayCache: overlayCache,
          budget: remainingBudget
        )
        totalProcessed += processed
        remainingBudget -= processed
      }
    }
    return totalProcessed
  }

  private func writeEntriesForCollectionGroup(_ entry: IndexGroupBackfillState,
                                              indexManager: any IndexManager,
                                              overlayCache: any DocumentOverlayCache,
                                              budget: Int) throws -> Int {
    let existingOffset = entry.offset
    var docs = try persistence.remoteDocumentCache.getDocumentsInCollectionGroup(
      entry.group,
      after: existingOffset,
      limit: budget,
      includeTombstones: true
    )

    var newReadTime = existingOffset.readTime
    var newDocKey = existingOffset.documentKey
    var newEncodedKey = existingOffset.documentKey.path.segments.isEmpty
      ? ""
      : EncodedPath.encode(existingOffset.documentKey.path)

    for (k, d) in docs {
      let enc = EncodedPath.encode(k.path)
      if d.readTime > newReadTime
        || (d.readTime == newReadTime && FirestoreCompare.utf8Less(newEncodedKey, enc)) {
        newReadTime = d.readTime
        newDocKey = k
        newEncodedKey = enc
      }
    }

    if !docs.isEmpty {
      let overlaysForRemote = try overlayCache.getOverlays(for: Array(docs.keys))
      for (k, ov) in overlaysForRemote {
        var doc = docs[k] ?? MutableDocument(key: k, state: .invalid)
        ov.mutation.applyToLocalView(&doc, previousMask: nil, localWriteTime: .zero)
        docs[k] = doc
      }
    }

    var newBatchID = existingOffset.largestBatchID
    let overlayBudget = budget - docs.count
    if overlayBudget > 0 {
      let groupOverlays = try overlayCache.getOverlays(
        inCollectionGroup: entry.group,
        sinceBatchID: existingOffset.largestBatchID,
        count: overlayBudget
      )
      if !groupOverlays.isEmpty {
        var missingBaseKeys: [DocumentKey] = []
        for (k, ov) in groupOverlays {
          newBatchID = max(newBatchID, ov.largestBatchID)
          if docs[k] == nil {
            missingBaseKeys.append(k)
          }
        }
        let baseDocs = missingBaseKeys.isEmpty
          ? [:]
          : try persistence.remoteDocumentCache.getAll(missingBaseKeys)
        for (k, ov) in groupOverlays {
          guard docs[k] == nil else { continue }
          var doc = baseDocs[k] ?? MutableDocument(key: k, state: .invalid)
          ov.mutation.applyToLocalView(&doc, previousMask: nil, localWriteTime: .zero)
          docs[k] = doc
        }
      }
    }

    let newOffset = IndexOffset(
      readTime: newReadTime,
      documentKey: newDocKey,
      largestBatchID: newBatchID
    )

    if !docs.isEmpty {
      let docList = Array(docs.values)
      try indexManager.updateIndexEntries(for: docList)
      for idx in entry.indexes {
        try indexManager.updateIndexState(for: idx.indexID, offset: newOffset)
      }
      return docList.count
    }
    if !entry.allHaveState || newOffset != existingOffset {
      for idx in entry.indexes {
        try indexManager.updateIndexState(for: idx.indexID, offset: newOffset)
      }
    }
    return 0
  }
}
