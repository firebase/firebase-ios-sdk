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
//   C++:     Firestore/core/src/local/local_documents_view.{h,cc}
//   Android: firebase-firestore/.../local/LocalDocumentsView.java
//   Web:     packages/firestore/src/local/local_documents_view.ts
// Swift divergence: synchronous actor-isolated class inside `LocalStore` (no async wrappers
// around `libsqlite3` calls).

import Foundation

/// Merges `RemoteDocumentCache` and `DocumentOverlayCache` to produce the local view of documents.
final class LocalDocumentsView {
  let remoteDocumentCache: any RemoteDocumentCache
  let mutationQueue: any MutationQueue
  let overlayCache: any DocumentOverlayCache

  init(remoteDocumentCache: any RemoteDocumentCache,
       mutationQueue: any MutationQueue,
       overlayCache: any DocumentOverlayCache) {
    self.remoteDocumentCache = remoteDocumentCache
    self.mutationQueue = mutationQueue
    self.overlayCache = overlayCache
  }

  /// Returns `true` when `mutation` completely determines the local document state without needing
  /// the underlying remote document (unconditional `.set` without transforms or `.delete`).
  private static func skipsBaseDocumentRead(_ mutation: Mutation) -> Bool {
    switch mutation {
    case .delete(_, .none):
      return true
    case let .set(_, _, .none, transforms) where transforms.isEmpty:
      return true
    default:
      return false
    }
  }

  func getDocument(_ key: DocumentKey) throws -> MutableDocument {
    let overlay = try overlayCache.getOverlay(for: key)
    var doc: MutableDocument
    if let overlay, Self.skipsBaseDocumentRead(overlay.mutation) {
      doc = MutableDocument(key: key, state: .invalid)
    } else {
      doc = try remoteDocumentCache.get(key)
    }
    if let overlay {
      overlay.mutation.applyToLocalView(&doc, previousMask: nil, localWriteTime: .zero)
    }
    return doc
  }

  func getDocuments(_ keys: [DocumentKey]) throws -> [DocumentKey: MutableDocument] {
    guard !keys.isEmpty else { return [:] }
    let overlays = try overlayCache.getOverlays(for: keys)
    var keysNeedingRemote: [DocumentKey] = []
    keysNeedingRemote.reserveCapacity(keys.count)
    for k in keys {
      if let ov = overlays[k], Self.skipsBaseDocumentRead(ov.mutation) {
        continue
      }
      keysNeedingRemote.append(k)
    }
    var docs = keysNeedingRemote.isEmpty ? [:] : try remoteDocumentCache.getAll(keysNeedingRemote)
    for (key, ov) in overlays {
      var doc = docs[key] ?? MutableDocument(key: key, state: .invalid)
      ov.mutation.applyToLocalView(&doc, previousMask: nil, localWriteTime: .zero)
      docs[key] = doc
    }
    return docs
  }

  /// Returns matching local documents for `query`, optionally restricted to documents whose
  /// remote `readTime > sinceReadTime` (plus any locally overlaid documents in the collection).
  func getDocumentsMatchingQuery(_ query: Query,
                                 sinceReadTime: SnapshotVersion = .zero) throws
    -> [DocumentKey: MutableDocument] {
    var unusedCount = 0
    return try getDocumentsMatchingQuery(
      query,
      sinceReadTime: sinceReadTime,
      scannedRowCount: &unusedCount
    )
  }

  /// Returns matching local documents for `query` restricted to documents strictly newer than
  /// `sinceReadTime`, recording the total number of scanned remote/overlay rows in
  /// `scannedRowCount` (counting rows before `WireFieldPredicate` rejection for index
  /// auto-creation heuristics).
  func getDocumentsMatchingQuery(_ query: Query,
                                 sinceReadTime: SnapshotVersion,
                                 scannedRowCount: inout Int) throws
    -> [DocumentKey: MutableDocument] {
    if query.isDocumentQuery {
      let key = DocumentKey(path: query.path)
      let doc = try getDocument(key)
      scannedRowCount += 1
      return doc.isFoundDocument ? [key: doc] : [:]
    } else if let cg = query.collectionGroup {
      let overlays = try overlayCache.getOverlays(inCollectionGroup: cg, sinceBatchID: -1)
      let wirePredicate = (sinceReadTime == .zero) ? WireFieldPredicate.extract(from: query) : nil
      let offset = IndexOffset(
        readTime: sinceReadTime,
        documentKey: DocumentKey(path: ResourcePath([])),
        largestBatchID: -1
      )
      var docs: [DocumentKey: MutableDocument]
      if sinceReadTime == .zero {
        docs = try remoteDocumentCache.getDocumentsInCollectionGroup(
          cg,
          sinceOffset: offset,
          wirePredicate: wirePredicate,
          scannedRowCount: &scannedRowCount
        )
      } else {
        docs = try remoteDocumentCache.getDocumentsInCollectionGroup(
          cg,
          sinceReadTime: sinceReadTime,
          wirePredicate: nil
        )
        scannedRowCount += docs.count
      }
      if !overlays.isEmpty {
        let beforeCount = docs.count
        try populateMissingBaseDocuments(for: overlays, into: &docs)
        applyOverlays(overlays, into: &docs)
        scannedRowCount += max(0, docs.count - beforeCount)
      }
      return docs.filter { query.matches($0.value) }
    } else {
      let overlays = try overlayCache.getOverlays(inCollection: query.path, sinceBatchID: -1)
      let wirePredicate = (sinceReadTime == .zero) ? WireFieldPredicate.extract(from: query) : nil
      let offset = IndexOffset(
        readTime: sinceReadTime,
        documentKey: DocumentKey(path: ResourcePath([])),
        largestBatchID: -1
      )
      var docs: [DocumentKey: MutableDocument]
      if sinceReadTime == .zero {
        docs = try remoteDocumentCache.getDocumentsInCollection(
          query.path,
          sinceOffset: offset,
          wirePredicate: wirePredicate,
          scannedRowCount: &scannedRowCount
        )
      } else {
        docs = try remoteDocumentCache.getDocumentsInCollection(
          query.path,
          sinceReadTime: sinceReadTime,
          wirePredicate: nil
        )
        scannedRowCount += docs.count
      }
      if !overlays.isEmpty {
        let beforeCount = docs.count
        try populateMissingBaseDocuments(for: overlays, into: &docs)
        applyOverlays(overlays, into: &docs)
        scannedRowCount += max(0, docs.count - beforeCount)
      }
      return docs.filter { query.matches($0.value) }
    }
  }

  /// Returns matching local documents updated after a composite index's full `IndexOffset`
  /// (`readTime` + `documentKey` tie-break + `largestBatchID`), mirroring C++
  /// `LocalDocumentsView::GetDocumentsMatchingQuery(query, offset)`.
  func getDocumentsMatchingQuery(_ query: Query,
                                 sinceOffset: IndexOffset) throws
    -> [DocumentKey: MutableDocument] {
    if query.isDocumentQuery {
      let key = DocumentKey(path: query.path)
      let doc = try getDocument(key)
      return doc.isFoundDocument ? [key: doc] : [:]
    }
    var unusedCount = 0
    if let cg = query.collectionGroup {
      let overlays = try overlayCache.getOverlays(
        inCollectionGroup: cg,
        sinceBatchID: sinceOffset.largestBatchID
      )
      var docs = try remoteDocumentCache.getDocumentsInCollectionGroup(
        cg,
        sinceOffset: sinceOffset,
        wirePredicate: nil,
        scannedRowCount: &unusedCount
      )
      if !overlays.isEmpty {
        try populateMissingBaseDocuments(for: overlays, into: &docs)
        applyOverlays(overlays, into: &docs)
      }
      return docs.filter { query.matches($0.value) }
    } else {
      let overlays = try overlayCache.getOverlays(
        inCollection: query.path,
        sinceBatchID: sinceOffset.largestBatchID
      )
      var docs = try remoteDocumentCache.getDocumentsInCollection(
        query.path,
        sinceOffset: sinceOffset,
        wirePredicate: nil,
        scannedRowCount: &unusedCount
      )
      if !overlays.isEmpty {
        try populateMissingBaseDocuments(for: overlays, into: &docs)
        applyOverlays(overlays, into: &docs)
      }
      return docs.filter { query.matches($0.value) }
    }
  }

  /// Ensures base remote documents are loaded for any overlaid key not returned by a delta
  /// `sinceReadTime` or wire-filtered query, so patch overlays apply onto the true base document.
  private func populateMissingBaseDocuments(for overlays: [DocumentKey: Overlay],
                                            into docs: inout [DocumentKey: MutableDocument])
    throws {
    var missingKeys: [DocumentKey] = []
    for (key, ov) in overlays where docs[key] == nil {
      if Self.skipsBaseDocumentRead(ov.mutation) {
        continue
      }
      missingKeys.append(key)
    }
    guard !missingKeys.isEmpty else { return }
    let baseDocs = try remoteDocumentCache.getAll(missingKeys)
    for (k, d) in baseDocs {
      docs[k] = d
    }
  }

  private func applyOverlays(_ overlays: [DocumentKey: Overlay],
                             into docs: inout [DocumentKey: MutableDocument]) {
    for (key, ov) in overlays {
      var doc = docs[key] ?? MutableDocument(key: key, state: .invalid)
      ov.mutation.applyToLocalView(&doc, previousMask: nil, localWriteTime: .zero)
      docs[key] = doc
    }
  }

  /// Mirrors `LocalDocumentsView::GetLocalViewOfDocuments` / `ComputeViews`
  /// (`local_documents_view.cc:246-288`): applies existing overlays without recalculating
  /// non-patch overlays when remote events arrive (preventing spurious server-timestamp
  /// `previousValue` drift when Watch delivers a commit before WriteStream acks it).
  func getLocalViewOfDocuments(changedKeys: Set<DocumentKey>,
                               existenceStateChanged: Set<DocumentKey>) throws
    -> [DocumentKey: MutableDocument] {
    guard !changedKeys.isEmpty else { return [:] }
    let keyList = Array(changedKeys)
    var docs = try remoteDocumentCache.getAll(keyList)
    let hasMutations = try mutationQueue.hasPendingMutations()
    let overlays = try overlayCache.getOverlays(for: keyList)
    if overlays.isEmpty, !hasMutations {
      return docs
    }

    var keysToRecalculate: Set<DocumentKey> = []
    for key in changedKeys {
      let ov = overlays[key]
      let isPatchOrMissing: Bool
      if let ov {
        if case .patch = ov.mutation {
          isPatchOrMissing = true
        } else {
          isPatchOrMissing = false
        }
      } else {
        isPatchOrMissing = true
      }

      if hasMutations, existenceStateChanged.contains(key), isPatchOrMissing {
        keysToRecalculate.insert(key)
      } else if let ov {
        var doc = docs[key] ?? MutableDocument(key: key, state: .invalid)
        ov.mutation.applyToLocalView(&doc, previousMask: nil, localWriteTime: .zero)
        docs[key] = doc
      }
    }

    if !keysToRecalculate.isEmpty {
      let recalculated = try recalculateAndSaveOverlays(for: keysToRecalculate)
      for (k, d) in recalculated {
        docs[k] = d
      }
    }
    return docs
  }

  enum MutatedFieldMask {
    case fields(Set<FieldPath>)
    case fullDocument

    var asOptionalSet: Set<FieldPath>? {
      switch self {
      case let .fields(s): return s
      case .fullDocument: return nil
      }
    }

    static func from(_ mask: Set<FieldPath>?) -> MutatedFieldMask {
      if let mask { return .fields(mask) }
      return .fullDocument
    }
  }

  /// Loads base remote documents and existing collapsed overlays for `keys` in O(1) per key
  /// (without touching historical `mutations` rows) so a newly appended `MutationBatch` can be
  /// applied incrementally in memory.
  func loadLocalStateForWrite(keys: [DocumentKey]) throws
    -> (docs: [DocumentKey: MutableDocument], masks: [
      DocumentKey: MutatedFieldMask
    ]) {
    guard !keys.isEmpty else { return ([:], [:]) }
    var docs = try remoteDocumentCache.getAll(keys)
    let overlays = try overlayCache.getOverlays(for: keys)
    var masks: [DocumentKey: MutatedFieldMask] = [:]
    masks.reserveCapacity(keys.count)
    for (key, ov) in overlays {
      var doc = docs[key] ?? MutableDocument(key: key, state: .invalid)
      let nextMask = ov.mutation.applyToLocalView(
        &doc, previousMask: Set<FieldPath>(), localWriteTime: .zero
      )
      docs[key] = doc
      masks[key] = .from(nextMask)
    }
    return (docs, masks)
  }

  /// Applies a newly appended `MutationBatch` incrementally on top of the current local state
  /// (`docs`, `masks`) in O(|batch.mutations|) without reading or replaying prior batches, then
  /// persists the updated collapsed overlays.
  func applyNewBatchAndSaveOverlays(_ batch: MutationBatch,
                                    keys: Set<DocumentKey>,
                                    docs: inout [DocumentKey: MutableDocument],
                                    masks: inout [DocumentKey: MutatedFieldMask]) throws
    -> [DocumentKey: MutableDocument] {
    guard !keys.isEmpty else { return [:] }
    applyBatchMutations(batch, filterKeys: nil, docs: &docs, masks: &masks)

    var newOverlays: [DocumentKey: Mutation] = [:]
    newOverlays.reserveCapacity(keys.count)
    var updatedDocs: [DocumentKey: MutableDocument] = [:]
    updatedDocs.reserveCapacity(keys.count)
    for k in keys {
      let doc = docs[k] ?? MutableDocument(key: k, state: .invalid)
      updatedDocs[k] = doc
      let mask = (masks[k] ?? .fields([])).asOptionalSet
      if let overlayMutation = Mutation.calculateOverlay(document: doc, mutatedMask: mask) {
        newOverlays[k] = overlayMutation
      }
    }
    if !newOverlays.isEmpty {
      try overlayCache.saveOverlays(largestBatchID: batch.batchID, overlays: newOverlays)
    }
    return updatedDocs
  }

  private func applyBatchMutations(_ batch: MutationBatch,
                                   filterKeys: Set<DocumentKey>?,
                                   docs: inout [DocumentKey: MutableDocument],
                                   masks: inout [DocumentKey: MutatedFieldMask]) {
    for m in batch.baseMutations {
      let k = m.key
      if let filterKeys, !filterKeys.contains(k) { continue }
      var doc = docs[k] ?? MutableDocument(key: k, state: .invalid)
      let prevMask = (masks[k] ?? .fields([])).asOptionalSet
      let nextMask = m.applyToLocalView(
        &doc, previousMask: prevMask, localWriteTime: batch.localWriteTime
      )
      docs[k] = doc
      masks[k] = .from(nextMask)
    }
    for m in batch.mutations {
      let k = m.key
      if let filterKeys, !filterKeys.contains(k) { continue }
      var doc = docs[k] ?? MutableDocument(key: k, state: .invalid)
      let prevMask = (masks[k] ?? .fields([])).asOptionalSet
      let nextMask = m.applyToLocalView(
        &doc, previousMask: prevMask, localWriteTime: batch.localWriteTime
      )
      docs[k] = doc
      masks[k] = .from(nextMask)
    }
  }

  /// Recalculates and persists the collapsed overlay for every key in `keys` by replaying
  /// all remaining unacknowledged mutation batches from `mutationQueue` on top of the base
  /// remote document, removing any stale overlay whose recalculation produces `nil`
  /// (mirrors `LocalDocumentsView::RecalculateAndSaveOverlays`).
  @discardableResult
  func recalculateAndSaveOverlays(for keys: Set<DocumentKey>,
                                  preloadedRemoteDocs: [DocumentKey: MutableDocument]? =
                                    nil) throws -> [DocumentKey: MutableDocument] {
    guard !keys.isEmpty else { return [:] }
    var docs = try preloadedRemoteDocs ?? remoteDocumentCache.getAll(Array(keys))
    let batches = try mutationQueue.allMutationBatchesAffecting(keys)

    var masks: [DocumentKey: MutatedFieldMask] = [:]
    var largestBatchByKey: [DocumentKey: Int32] = [:]
    masks.reserveCapacity(keys.count)

    for batch in batches {
      applyBatchMutations(batch, filterKeys: keys, docs: &docs, masks: &masks)
      for m in batch.mutations where keys.contains(m.key) {
        largestBatchByKey[m.key] = batch.batchID
      }
    }

    var overlaysByBatch: [Int32: [DocumentKey: Mutation]] = [:]
    var keysWithoutOverlay: Set<DocumentKey> = []
    for k in keys {
      guard let batchID = largestBatchByKey[k],
            let doc = docs[k],
            let overlayMutation = Mutation.calculateOverlay(
              document: doc,
              mutatedMask: (masks[k] ?? .fields([])).asOptionalSet
            )
      else {
        keysWithoutOverlay.insert(k)
        continue
      }
      overlaysByBatch[batchID, default: [:]][k] = overlayMutation
    }
    if !keysWithoutOverlay.isEmpty {
      try overlayCache.removeOverlays(for: keysWithoutOverlay)
    }
    for (batchID, muts) in overlaysByBatch {
      try overlayCache.saveOverlays(largestBatchID: batchID, overlays: muts)
    }
    return docs
  }
}
