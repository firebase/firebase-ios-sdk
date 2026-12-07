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
//   C++:     Firestore/core/src/local/query_engine.{h,cc}
//   Android: firebase-firestore/.../local/QueryEngine.java
//   Web:     packages/firestore/src/local/query_engine.ts
// Swift divergence: synchronous actor-isolated execution returning sorted `[MutableDocument]`
// directly rather than `DocumentMap`.

import Foundation

/// Executes local queries using the canonical three-tier Firestore strategy:
/// 1. Composite index lookup (`performQueryUsingIndex`) when a backfilled `FieldIndex` exists for
///    the active user, merging any unindexed documents modified after the index offset.
/// 2. Incremental remote-key delta execution (`performQueryUsingRemoteKeys`) when
///    `lastLimboFreeSnapshotVersion` is valid and `needsRefill` does not trigger.
/// 3. Full collection scan (`executeFullCollectionScan`) as the correctness fallback.
final class QueryEngine {
  /// Minimum collection scan size before automatic local index creation triggers
  /// (mirrors `kDefaultIndexAutoCreationMinCollectionSize` in `query_engine.cc`).
  private static let indexAutoCreationMinCollectionSize = 100
  /// Relative read cost multiplier per returned document before auto-creating a cache index
  /// (mirrors `KDefaultRelativeIndexReadCostPerDocument` in `query_engine.cc`).
  private static let relativeIndexReadCostPerDocument = 3.4

  let backend: any PersistenceBackend
  var indexAutoCreationEnabled: Bool = false

  init(backend: any PersistenceBackend) {
    self.backend = backend
  }

  func getDocumentsMatchingQuery(_ query: Query,
                                 lastLimboFreeSnapshotVersion: SnapshotVersion = .zero,
                                 remoteKeys: Set<DocumentKey> = [],
                                 localDocuments: LocalDocumentsView,
                                 user: User) throws -> [MutableDocument] {
    var unusedTarget: Target?
    return try getDocumentsMatchingQuery(
      query,
      lastLimboFreeSnapshotVersion: lastLimboFreeSnapshotVersion,
      remoteKeys: remoteKeys,
      localDocuments: localDocuments,
      user: user,
      autoCreateTarget: &unusedTarget
    )
  }

  func getDocumentsMatchingQuery(_ query: Query,
                                 lastLimboFreeSnapshotVersion: SnapshotVersion = .zero,
                                 remoteKeys: Set<DocumentKey> = [],
                                 localDocuments: LocalDocumentsView,
                                 user: User,
                                 autoCreateTarget: inout Target?) throws -> [MutableDocument] {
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

    var scannedRowCount = 0
    let fullScanResult = try executeFullCollectionScan(
      query,
      localDocuments: localDocuments,
      scannedRowCount: &scannedRowCount
    )
    if indexAutoCreationEnabled,
       !Self.matchesAllDocuments(query),
       scannedRowCount >= Self.indexAutoCreationMinCollectionSize,
       Double(scannedRowCount) > Self
       .relativeIndexReadCostPerDocument * Double(fullScanResult.count) {
      autoCreateTarget = query.toTarget()
    }
    return fullScanResult
  }

  private static func matchesAllDocuments(_ query: Query) -> Bool {
    query.collectionGroup == nil
      && query.filters.isEmpty
      && query.orderBy.isEmpty
      && query.limit == nil
      && query.startAt == nil
      && query.endAt == nil
  }

  /// Tier 1: executes the query via `IndexManager` when a backfilled composite index exists for
  /// `user`, merging documents written after the index's `IndexOffset` and refilling if a SQL
  /// `LIMIT` scan hits stale or filtered entries.
  private func performQueryUsingIndex(_ query: Query,
                                      localDocuments: LocalDocumentsView,
                                      user: User) throws -> [MutableDocument]? {
    if Self.matchesAllDocuments(query) {
      return nil
    }
    let target = query.toTarget()
    let indexType = try backend.indexType(for: target, user: user)
    guard indexType != .none,
          let minOffset = try backend.indexOffset(for: target, user: user) else {
      return nil
    }

    let canPushLimit =
      indexType == .full
        && query.limit != nil
        && query.startAt == nil
        && query.endAt == nil
        && query.limitType == .first
    let lookupTarget: Target
    if canPushLimit {
      lookupTarget = target
    } else {
      lookupTarget = Target(
        path: target.path,
        collectionGroup: target.collectionGroup,
        filters: target.filters,
        orderBy: target.orderBy,
        limit: nil,
        startAt: target.startAt,
        endAt: target.endAt
      )
    }

    guard let indexedKeys = try backend.documentsMatchingIndex(for: lookupTarget, user: user) else {
      return nil
    }
    var matchedByKey = try fetchMatchingIndexedDocuments(
      keys: indexedKeys, query: query, localDocuments: localDocuments
    )

    // Merge documents updated after the index's recorded `IndexOffset` (mirrors
    // AppendRemainingResults), honoring `readTime`, `documentKey`, and `largestBatchID`.
    let remaining = try localDocuments.getDocumentsMatchingQuery(
      query,
      sinceOffset: minOffset
    )
    for (k, doc) in remaining {
      matchedByKey[k] = doc
    }

    // If SQL LIMIT was pushed down and any indexed entry was filtered out, mutated locally, or
    // displaced by newer unindexed documents, re-evaluate without SQL LIMIT to avoid dropping rows.
    if canPushLimit, let limit = query.limit, limit > 0, indexedKeys.count == limit {
      let needsFullIndexScan =
        matchedByKey.count < limit
          || !remaining.isEmpty
          || matchedByKey.values
          .contains(where: { $0.hasLocalMutations || $0.hasCommittedMutations })
      if needsFullIndexScan {
        let unlimitedTarget = Target(
          path: target.path,
          collectionGroup: target.collectionGroup,
          filters: target.filters,
          orderBy: target.orderBy,
          limit: nil,
          startAt: target.startAt,
          endAt: target.endAt
        )
        guard let allKeys = try backend.documentsMatchingIndex(for: unlimitedTarget, user: user)
        else {
          return nil
        }
        matchedByKey = try fetchMatchingIndexedDocuments(
          keys: allKeys, query: query, localDocuments: localDocuments
        )
        for (k, doc) in remaining {
          matchedByKey[k] = doc
        }
      }
    }

    return sortAndLimit(Array(matchedByKey.values), query: query)
  }

  private func fetchMatchingIndexedDocuments(keys: [DocumentKey],
                                             query: Query,
                                             localDocuments: LocalDocumentsView) throws
    -> [DocumentKey: MutableDocument] {
    guard !keys.isEmpty else { return [:] }
    let fetched = try localDocuments.getDocuments(keys)
    var matched: [DocumentKey: MutableDocument] = [:]
    matched.reserveCapacity(fetched.count)
    for (k, doc) in fetched where doc.isFoundDocument && query.matches(doc) {
      matched[k] = doc
    }
    return matched
  }

  /// Tier 2: executes the query incrementally from cached `remoteKeys` plus only documents
  /// updated after `lastLimboFreeSnapshotVersion` (`O(|remoteKeys| + delta)` instead of full scan).
  private func performQueryUsingRemoteKeys(_ query: Query,
                                           remoteKeys: Set<DocumentKey>,
                                           lastLimboFreeSnapshotVersion: SnapshotVersion,
                                           localDocuments: LocalDocumentsView) throws
    -> [MutableDocument]? {
    guard lastLimboFreeSnapshotVersion != .zero, !Self.matchesAllDocuments(query) else {
      return nil
    }

    let previousDocs = try localDocuments.getDocuments(Array(remoteKeys))
    var matchingPrevious = previousDocs.values.filter { $0.isFoundDocument && query.matches($0) }
    var alreadySorted = false
    if query.limit != nil {
      matchingPrevious = sortAndLimit(matchingPrevious, query: query, applyLimit: false)
      alreadySorted = true
      if needsRefill(
        query: query,
        sortedPreviousResults: matchingPrevious,
        remoteKeys: remoteKeys,
        limboFreeSnapshotVersion: lastLimboFreeSnapshotVersion
      ) {
        return nil
      }
    }

    // Fetch only remote documents updated after `lastLimboFreeSnapshotVersion` plus local overlays.
    let deltaDocs = try localDocuments.getDocumentsMatchingQuery(
      query,
      sinceReadTime: lastLimboFreeSnapshotVersion
    )
    if deltaDocs.isEmpty {
      if alreadySorted {
        return applyLimitOnly(matchingPrevious, query: query)
      }
      return sortAndLimit(matchingPrevious, query: query)
    }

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
  private func needsRefill(query: Query,
                           sortedPreviousResults: [MutableDocument],
                           remoteKeys: Set<DocumentKey>,
                           limboFreeSnapshotVersion: SnapshotVersion) -> Bool {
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
    return edgeDoc.hasLocalMutations
      || edgeDoc.hasCommittedMutations
      || edgeDoc.version > limboFreeSnapshotVersion
  }

  /// Tier 3: scans the full collection or collection group when neither index nor incremental
  /// remote-key execution is applicable.
  private func executeFullCollectionScan(_ query: Query,
                                         localDocuments: LocalDocumentsView,
                                         scannedRowCount: inout Int) throws
    -> [MutableDocument] {
    let fetched = try localDocuments.getDocumentsMatchingQuery(
      query,
      sinceReadTime: .zero,
      scannedRowCount: &scannedRowCount
    )
    return sortAndLimit(Array(fetched.values), query: query)
  }

  private func applyLimitOnly(_ sortedDocs: [MutableDocument], query: Query) -> [MutableDocument] {
    guard let limit = query.limit, sortedDocs.count > limit else {
      return sortedDocs
    }
    return query
      .limitType == .last ? Array(sortedDocs.suffix(limit)) : Array(sortedDocs.prefix(limit))
  }

  /// Pre-extracts the primary sort field once per document (`O(N)` lookups instead of `O(N log
  /// N)`),
  /// and uses bounded top-K heap selection when `limit < docs.count / 4`.
  private func sortAndLimit(_ docs: [MutableDocument],
                            query: Query,
                            applyLimit: Bool = true) -> [MutableDocument] {
    guard docs.count > 1 else {
      return applyLimit ? applyLimitOnly(docs, query: query) : docs
    }
    let orderBys = query.normalizedOrderBys()
    guard let primary = orderBys.first else {
      return applyLimit ? applyLimitOnly(docs, query: query) : docs
    }

    if primary.field.isKeyFieldPath {
      var sorted = docs
      let asc = (primary.direction == .ascending)
      sorted.sort { a, b in
        let cmp = ResourcePath.compare(a.key.path, b.key.path)
        return asc ? (cmp == .ascending) : (cmp == .descending)
      }
      return applyLimit ? applyLimitOnly(sorted, query: query) : sorted
    }

    let primaryDesc = (primary.direction == .descending)
    let tailOrders = Array(orderBys.dropFirst())
    var keyed: [(val: FirestoreValue?, doc: MutableDocument)] = []
    keyed.reserveCapacity(docs.count)
    for d in docs {
      keyed.append((d.data.value(for: primary.field), d))
    }

    @inline(__always)
    func comesBefore(_ lhs: (val: FirestoreValue?, doc: MutableDocument),
                     _ rhs: (val: FirestoreValue?, doc: MutableDocument)) -> Bool {
      if let lv = lhs.val, let rv = rhs.val {
        let raw = FirestoreValue.compare(lv, rv)
        if raw != .same {
          return primaryDesc ? (raw == .descending) : (raw == .ascending)
        }
      }
      for ob in tailOrders {
        let cmp = ob.compare(lhs.doc, rhs.doc)
        if cmp != .same { return cmp == .ascending }
      }
      return false
    }

    if applyLimit, let limit = query.limit, limit > 0, keyed.count > limit * 4 {
      return selectTopK(
        keyed, limit: limit, limitToLast: query.limitType == .last, comesBefore: comesBefore
      )
    }

    keyed.sort(by: comesBefore)
    if applyLimit, let limit = query.limit, keyed.count > limit {
      let slice = query.limitType == .last ? keyed.suffix(limit) : keyed.prefix(limit)
      return slice.map(\.doc)
    }
    return keyed.map(\.doc)
  }

  /// Bounded `O(N log K)` binary heap selecting the smallest `K` (or largest `K` for `.last`)
  /// documents without sorting all `N` elements.
  private func selectTopK(_ items: [(val: FirestoreValue?, doc: MutableDocument)],
                          limit: Int,
                          limitToLast: Bool,
                          comesBefore: ((val: FirestoreValue?, doc: MutableDocument),
                                        (val: FirestoreValue?, doc: MutableDocument)) -> Bool)
    -> [MutableDocument] {
    // Heap root holds the worst element among the current K best so it can be evicted in O(log K).
    @inline(__always)
    func isWorse(_ a: (val: FirestoreValue?, doc: MutableDocument),
                 _ b: (val: FirestoreValue?, doc: MutableDocument)) -> Bool {
      limitToLast ? comesBefore(a, b) : comesBefore(b, a)
    }

    var heap: [(val: FirestoreValue?, doc: MutableDocument)] = []
    heap.reserveCapacity(limit)

    func siftUp(_ startIdx: Int) {
      var child = startIdx
      while child > 0 {
        let parent = (child - 1) >> 1
        if isWorse(heap[child], heap[parent]) {
          heap.swapAt(child, parent)
          child = parent
        } else {
          break
        }
      }
    }

    func siftDown(_ startIdx: Int) {
      var parent = startIdx
      let count = heap.count
      while true {
        let left = (parent << 1) + 1
        if left >= count { break }
        let right = left + 1
        var worst = left
        if right < count, isWorse(heap[right], heap[left]) {
          worst = right
        }
        if isWorse(heap[worst], heap[parent]) {
          heap.swapAt(parent, worst)
          parent = worst
        } else {
          break
        }
      }
    }

    for item in items {
      if heap.count < limit {
        heap.append(item)
        siftUp(heap.count - 1)
      } else if isWorse(heap[0], item) {
        heap[0] = item
        siftDown(0)
      }
    }
    heap.sort(by: comesBefore)
    return heap.map(\.doc)
  }
}
