import Foundation

/// Merges `RemoteDocumentCache` and `DocumentOverlayCache` (mirrors `local/local_documents_view.cc`).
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

  func getDocumentsMatchingQuery(_ query: Query) throws -> [DocumentKey: MutableDocument] {
    if query.isDocumentQuery {
      let key = DocumentKey(path: query.path)
      let doc = try getDocument(key)
      return doc.isFoundDocument ? [key: doc] : [:]
    } else if let cg = query.collectionGroup {
      var docs = try remoteDocumentCache.getDocumentsInCollectionGroup(cg, sinceReadTime: .zero)
      let overlays = try overlayCache.getOverlays(inCollectionGroup: cg, sinceBatchID: -1)
      applyOverlays(overlays, into: &docs)
      return docs.filter { query.matches($0.value) }
    } else {
      var docs = try remoteDocumentCache.getDocumentsInCollection(query.path, sinceReadTime: .zero)
      let overlays = try overlayCache.getOverlays(inCollection: query.path, sinceBatchID: -1)
      applyOverlays(overlays, into: &docs)
      return docs.filter { query.matches($0.value) }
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
    let overlays = try overlayCache.getOverlays(for: keyList)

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

      if existenceStateChanged.contains(key) && isPatchOrMissing {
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

/// Executes queries using composite indexes when available, falling back to `LocalDocumentsView`
/// (mirrors `local/query_engine.cc`).
final class QueryEngine {
  let backend: any PersistenceBackend

  init(backend: any PersistenceBackend) {
    self.backend = backend
  }

  func getDocumentsMatchingQuery(
    _ query: Query,
    localDocuments: LocalDocumentsView,
    user: User
  ) throws -> [MutableDocument] {
    let target = query.toTarget()
    var matchedDocs: [MutableDocument]
    if let indexedKeys = try backend.documentsMatchingIndex(for: target, user: user) {
      let fetched = try localDocuments.getDocuments(indexedKeys)
      matchedDocs = fetched.values.filter { query.matches($0) }
    } else {
      let fetched = try localDocuments.getDocumentsMatchingQuery(query)
      matchedDocs = Array(fetched.values)
    }

    matchedDocs.sort { query.compare($0, $1) == .ascending }

    if let limit = query.limit, matchedDocs.count > limit {
      if query.limitType == .last {
        matchedDocs = Array(matchedDocs.suffix(limit))
      } else {
        matchedDocs = Array(matchedDocs.prefix(limit))
      }
    }
    return matchedDocs
  }
}
