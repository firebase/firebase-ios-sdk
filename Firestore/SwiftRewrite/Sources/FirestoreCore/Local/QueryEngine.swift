// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/query_engine.{h,cc}
//   Android: firebase-firestore/.../local/QueryEngine.java
//   Web:     packages/firestore/src/local/query_engine.ts
// Swift divergence: synchronous actor-isolated execution returning sorted `[MutableDocument]`
// directly rather than `DocumentMap`.

import Foundation

/// Executes local queries using the canonical three-tier Firestore strategy:
/// 1. Composite index lookup (`performQueryUsingIndex`) when a matching `FieldIndex` exists.
/// 2. Incremental remote-key delta execution (`performQueryUsingRemoteKeys`) when
///    `lastLimboFreeSnapshotVersion` is valid and `needsRefill` does not trigger.
/// 3. Full collection scan (`executeFullCollectionScan`) as the correctness fallback.
final class QueryEngine {
  let backend: any PersistenceBackend

  init(backend: any PersistenceBackend) {
    self.backend = backend
  }

  func getDocumentsMatchingQuery(
    _ query: Query,
    lastLimboFreeSnapshotVersion: SnapshotVersion = .zero,
    remoteKeys: Set<DocumentKey> = [],
    localDocuments: LocalDocumentsView,
    user: User
  ) throws -> [MutableDocument] {
    if query.isDocumentQuery {
      let fetched = try localDocuments.getDocumentsMatchingQuery(query)
      return sortAndLimit(Array(fetched.values), query: query)
    }

    if let indexed = try performQueryUsingIndex(query, localDocuments: localDocuments, user: user) {
      return indexed
    }

    if let incremental = try performQueryUsingRemoteKeys(
      query,
      remoteKeys: remoteKeys,
      lastLimboFreeSnapshotVersion: lastLimboFreeSnapshotVersion,
      localDocuments: localDocuments
    ) {
      return incremental
    }

    return try executeFullCollectionScan(query, localDocuments: localDocuments)
  }

  /// Tier 1: executes the query via `IndexManager` when a matching composite index is configured.
  private func performQueryUsingIndex(
    _ query: Query,
    localDocuments: LocalDocumentsView,
    user: User
  ) throws -> [MutableDocument]? {
    let target = query.toTarget()
    guard let indexedKeys = try backend.documentsMatchingIndex(for: target, user: user) else {
      return nil
    }
    let fetched = try localDocuments.getDocuments(indexedKeys)
    let matched = fetched.values.filter { query.matches($0) }
    return sortAndLimit(matched, query: query)
  }

  /// Tier 2: executes the query incrementally from cached `remoteKeys` plus only documents
  /// updated after `lastLimboFreeSnapshotVersion` (`O(|remoteKeys| + delta)` instead of full scan).
  private func performQueryUsingRemoteKeys(
    _ query: Query,
    remoteKeys: Set<DocumentKey>,
    lastLimboFreeSnapshotVersion: SnapshotVersion,
    localDocuments: LocalDocumentsView
  ) throws -> [MutableDocument]? {
    guard lastLimboFreeSnapshotVersion != .zero else {
      return nil
    }

    let previousDocs = try localDocuments.getDocuments(Array(remoteKeys))
    var matchingPrevious = previousDocs.values.filter { $0.isFoundDocument && query.matches($0) }
    matchingPrevious.sort { query.compare($0, $1) == .ascending }

    if needsRefill(
      query: query,
      sortedPreviousResults: matchingPrevious,
      remoteKeys: remoteKeys,
      limboFreeSnapshotVersion: lastLimboFreeSnapshotVersion
    ) {
      return nil
    }

    // Fetch only remote documents updated after `lastLimboFreeSnapshotVersion` plus local overlays.
    let deltaDocs = try localDocuments.getDocumentsMatchingQuery(
      query,
      sinceReadTime: lastLimboFreeSnapshotVersion
    )

    var combined: [DocumentKey: MutableDocument] = [:]
    combined.reserveCapacity(matchingPrevious.count + deltaDocs.count)
    for doc in matchingPrevious {
      combined[doc.key] = doc
    }
    for (key, doc) in deltaDocs {
      combined[key] = doc
    }
    return sortAndLimit(Array(combined.values), query: query)
  }

  /// Determines whether a limited query must fall back to a full collection scan to refill
  /// slots vacated by locally modified/deleted documents or boundary version changes
  /// (mirrors `QueryEngine::NeedsRefill` in `query_engine.cc`).
  private func needsRefill(
    query: Query,
    sortedPreviousResults: [MutableDocument],
    remoteKeys: Set<DocumentKey>,
    limboFreeSnapshotVersion: SnapshotVersion
  ) -> Bool {
    guard query.limit != nil else {
      return false
    }
    if remoteKeys.count != sortedPreviousResults.count {
      return true
    }
    let documentAtLimitEdge: MutableDocument? =
      (query.limitType == .first) ? sortedPreviousResults.last : sortedPreviousResults.first
    guard let edgeDoc = documentAtLimitEdge else {
      return false
    }
    return edgeDoc.hasLocalMutations || edgeDoc.version > limboFreeSnapshotVersion
  }

  /// Tier 3: scans the full collection or collection group when neither index nor incremental
  /// remote-key execution is applicable.
  private func executeFullCollectionScan(
    _ query: Query,
    localDocuments: LocalDocumentsView
  ) throws -> [MutableDocument] {
    let fetched = try localDocuments.getDocumentsMatchingQuery(query, sinceReadTime: .zero)
    return sortAndLimit(Array(fetched.values), query: query)
  }

  private func sortAndLimit(_ docs: [MutableDocument], query: Query) -> [MutableDocument] {
    var matchedDocs = docs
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
