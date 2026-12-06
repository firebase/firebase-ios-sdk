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

  init(
    remoteDocumentCache: any RemoteDocumentCache,
    mutationQueue: any MutationQueue,
    overlayCache: any DocumentOverlayCache
  ) {
    self.remoteDocumentCache = remoteDocumentCache
    self.mutationQueue = mutationQueue
    self.overlayCache = overlayCache
  }

  func getDocument(_ key: DocumentKey) throws -> MutableDocument {
    var doc = try remoteDocumentCache.get(key)
    if let overlay = try overlayCache.getOverlay(for: key) {
      overlay.mutation.applyToLocalView(&doc, previousMask: nil, localWriteTime: .zero)
    }
    return doc
  }

  func getDocuments(_ keys: [DocumentKey]) throws -> [DocumentKey: MutableDocument] {
    var docs = try remoteDocumentCache.getAll(keys)
    let overlays = try overlayCache.getOverlays(for: keys)
    for (key, ov) in overlays {
      var doc = docs[key] ?? MutableDocument(key: key, state: .invalid)
      ov.mutation.applyToLocalView(&doc, previousMask: nil, localWriteTime: .zero)
      docs[key] = doc
    }
    return docs
  }

  /// Returns matching local documents for `query`, optionally restricted to documents whose
  /// remote `readTime > sinceReadTime` (plus any locally overlaid documents in the collection).
  func getDocumentsMatchingQuery(
    _ query: Query,
    sinceReadTime: SnapshotVersion = .zero
  ) throws -> [DocumentKey: MutableDocument] {
    if query.isDocumentQuery {
      let key = DocumentKey(path: query.path)
      let doc = try getDocument(key)
      return doc.isFoundDocument ? [key: doc] : [:]
    } else if let cg = query.collectionGroup {
      let overlays = try overlayCache.getOverlays(inCollectionGroup: cg, sinceBatchID: -1)
      let wirePredicate = (sinceReadTime == .zero && overlays.isEmpty) ? WireFieldPredicate.extract(from: query) : nil
      var docs = try remoteDocumentCache.getDocumentsInCollectionGroup(
        cg, sinceReadTime: sinceReadTime, wirePredicate: wirePredicate
      )
      if !overlays.isEmpty {
        try populateMissingBaseDocuments(for: overlays, into: &docs)
        applyOverlays(overlays, into: &docs)
      }
      return docs.filter { query.matches($0.value) }
    } else {
      let overlays = try overlayCache.getOverlays(inCollection: query.path, sinceBatchID: -1)
      let wirePredicate = (sinceReadTime == .zero && overlays.isEmpty) ? WireFieldPredicate.extract(from: query) : nil
      var docs = try remoteDocumentCache.getDocumentsInCollection(
        query.path, sinceReadTime: sinceReadTime, wirePredicate: wirePredicate
      )
      if !overlays.isEmpty {
        try populateMissingBaseDocuments(for: overlays, into: &docs)
        applyOverlays(overlays, into: &docs)
      }
      return docs.filter { query.matches($0.value) }
    }
  }

  /// Ensures base remote documents are loaded for any overlaid key not returned by a delta
  /// `sinceReadTime` query, so patch overlays apply onto the true base document.
  private func populateMissingBaseDocuments(
    for overlays: [DocumentKey: Overlay],
    into docs: inout [DocumentKey: MutableDocument]
  ) throws {
    let missingKeys = overlays.keys.filter { docs[$0] == nil }
    guard !missingKeys.isEmpty else { return }
    let baseDocs = try remoteDocumentCache.getAll(missingKeys)
    for (k, d) in baseDocs {
      docs[k] = d
    }
  }

  private func applyOverlays(
    _ overlays: [DocumentKey: Overlay],
    into docs: inout [DocumentKey: MutableDocument]
  ) {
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
  func getLocalViewOfDocuments(
    changedKeys: Set<DocumentKey>,
    existenceStateChanged: Set<DocumentKey>
  ) throws -> [DocumentKey: MutableDocument] {
    guard !changedKeys.isEmpty else { return [:] }
    let keyList = Array(changedKeys)
    var docs = try remoteDocumentCache.getAll(keyList)
    let hasMutations = try mutationQueue.hasPendingMutations()
    let overlays = try overlayCache.getOverlays(for: keyList)
    if overlays.isEmpty && !hasMutations {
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

      if hasMutations && existenceStateChanged.contains(key) && isPatchOrMissing {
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

  /// Recalculates and persists the collapsed overlay for every key in `keys` by replaying
  /// all remaining unacknowledged mutation batches from `mutationQueue` on top of the base
  /// remote document (mirrors `LocalDocumentsView::RecalculateAndSaveOverlays`).
  @discardableResult
  func recalculateAndSaveOverlays(for keys: Set<DocumentKey>) throws -> [DocumentKey: MutableDocument] {
    guard !keys.isEmpty else { return [:] }
    var docs = try remoteDocumentCache.getAll(Array(keys))
    let batches = try mutationQueue.allMutationBatchesAffecting(keys)

    var masks: [DocumentKey: Set<FieldPath>?] = [:]
    var largestBatchByKey: [DocumentKey: Int32] = [:]
    for k in keys {
      masks[k] = Set<FieldPath>()
    }

    for batch in batches {
      for k in batch.keys where keys.contains(k) {
        var doc = docs[k] ?? MutableDocument(key: k, state: .invalid)
        let prevMask = masks[k] ?? Set<FieldPath>()
        let nextMask = batch.applyToLocalDocument(&doc, previousMask: prevMask)
        docs[k] = doc
        masks[k] = nextMask
        largestBatchByKey[k] = batch.batchID
      }
    }

    var overlaysByBatch: [Int32: [DocumentKey: Mutation]] = [:]
    for k in keys {
      guard let batchID = largestBatchByKey[k],
        let doc = docs[k],
        let overlayMutation = Mutation.calculateOverlay(document: doc, mutatedMask: masks[k] ?? nil)
      else {
        continue
      }
      overlaysByBatch[batchID, default: [:]][k] = overlayMutation
    }
    for (batchID, muts) in overlaysByBatch {
      try overlayCache.saveOverlays(largestBatchID: batchID, overlays: muts)
    }
    return docs
  }
}
