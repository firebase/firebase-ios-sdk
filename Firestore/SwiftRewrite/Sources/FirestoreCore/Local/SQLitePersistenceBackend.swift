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
//   C++:     Firestore/core/src/local/leveldb_persistence.{h,cc}
//   Android: firebase-firestore/.../local/SQLitePersistence.java
//   Web:     packages/firestore/src/local/indexeddb_persistence.ts
// Swift divergence: composes per-cache SQLite adapters (`SQLiteRemoteDocumentCache`,
// `SQLiteDocumentOverlayCache`, `SQLiteMutationQueue`, `SQLiteTargetCache`, `SQLiteBundleCache`,
// `SQLiteIndexManager`) behind `PersistenceBackend`.

import Foundation
import SQLite3

/// Coordinates all SQLite cache implementations, atomic transactions, index backfilling, and LRU
/// GC.
final class SQLitePersistenceBackend: PersistenceBackend {
  let sqlite: SQLitePersistence
  let serializer: FirestoreSerializer
  let localSerializer: LocalSerializer
  let sqliteRemoteCache: SQLiteRemoteDocumentCache
  let sqliteTargetCache: SQLiteTargetCache
  var remoteDocumentCache: any RemoteDocumentCache { sqliteRemoteCache }
  var targetCache: any TargetCache { sqliteTargetCache }
  let bundleCache: any BundleCache
  let indexManager: SQLiteIndexManager

  private var queues: [RawUTF8Key: SQLiteMutationQueue] = [:]
  private var overlays: [RawUTF8Key: SQLiteDocumentOverlayCache] = [:]

  init(sqlite: SQLitePersistence, serializer: FirestoreSerializer) {
    self.sqlite = sqlite
    self.serializer = serializer
    let localSer = LocalSerializer(remoteSerializer: serializer)
    localSerializer = localSer
    sqliteRemoteCache = SQLiteRemoteDocumentCache(sqlite: sqlite, localSerializer: localSer)
    sqliteTargetCache = SQLiteTargetCache(sqlite: sqlite, localSerializer: localSer)
    bundleCache = SQLiteBundleCache(sqlite: sqlite, localSerializer: localSer)
    indexManager = SQLiteIndexManager(sqlite: sqlite, localSerializer: localSer)
  }

  func mutationQueue(for user: User) -> any MutationQueue {
    let uid = user.uid ?? ""
    let key = RawUTF8Key(uid)
    if let q = queues[key] { return q }
    let q = SQLiteMutationQueue(sqlite: sqlite, uid: uid, localSerializer: localSerializer)
    queues[key] = q
    return q
  }

  func overlayCache(for user: User) -> any DocumentOverlayCache {
    let uid = user.uid ?? ""
    let key = RawUTF8Key(uid)
    if let ov = overlays[key] { return ov }
    let ov = SQLiteDocumentOverlayCache(sqlite: sqlite, uid: uid, serializer: serializer)
    overlays[key] = ov
    return ov
  }

  func runTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    try sqlite.runTransaction(label, block)
  }

  func runReadTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    try sqlite.runReadTransaction(label, block)
  }

  func addFieldIndex(_ index: FieldIndex) throws {
    try indexManager.addFieldIndex(index)
  }

  func configureFieldIndexes(_ indexes: [FieldIndex]) throws {
    try indexManager.configureFieldIndexes(indexes)
  }

  func deleteAllFieldIndexes() throws {
    try indexManager.deleteAllFieldIndexes()
  }

  func setIndexAutoCreationEnabled(_ enabled: Bool) {
    indexManager.setIndexAutoCreationEnabled(enabled)
  }

  func createTargetIndexes(for target: Target) throws {
    try runTransaction("createTargetIndexes") {
      try indexManager.createTargetIndexes(for: target)
    }
  }

  func fieldIndexes(for collectionGroup: String) throws -> [FieldIndex] {
    try indexManager.fieldIndexes(for: collectionGroup)
  }

  func updateIndexEntries(for docs: [MutableDocument], user: User) throws {
    try indexManager.updateIndexEntries(for: docs, user: user)
  }

  func indexType(for target: Target, user: User) throws -> IndexType {
    try indexManager.indexType(for: target, user: user)
  }

  func indexOffset(for target: Target, user: User) throws -> IndexOffset? {
    try indexManager.indexOffset(for: target, user: user)
  }

  func documentsMatchingIndex(for target: Target, user: User) throws -> [DocumentKey]? {
    try indexManager.documentsMatchingIndex(for: target, user: user)
  }

  private struct BackfillGroupEntry {
    let group: String
    let indexes: [FieldIndex]
    let offset: IndexOffset
    let allHaveState: Bool
    let minSequenceNumber: Int64
  }

  func backfillIndexes(for user: User, maxDocuments: Int) throws -> Int {
    guard maxDocuments > 0 else { return 0 }
    let groups = try indexManager.configuredCollectionGroups()
    guard !groups.isEmpty else { return 0 }

    let userOverlays = overlayCache(for: user)
    let sqliteOverlays = userOverlays as? SQLiteDocumentOverlayCache
    var totalProcessed = 0
    var remainingBudget = maxDocuments

    try runTransaction("backfillIndexes") {
      var groupStates: [BackfillGroupEntry] = []
      groupStates.reserveCapacity(groups.count)
      for group in groups {
        if let state = try indexManager.groupBackfillState(for: group, user: user) {
          groupStates.append(BackfillGroupEntry(
            group: group,
            indexes: state.indexes,
            offset: state.offset,
            allHaveState: state.allHaveState,
            minSequenceNumber: state.minSequenceNumber
          ))
        }
      }
      groupStates.sort { lhs, rhs in
        if lhs.minSequenceNumber != rhs.minSequenceNumber {
          return lhs.minSequenceNumber < rhs.minSequenceNumber
        }
        return FirestoreCompare.utf8Less(lhs.group, rhs.group)
      }

      let lastRemoteVer = try targetCache.lastRemoteSnapshotVersion()
      for entry in groupStates {
        guard remainingBudget > 0 else { break }
        let processed = try backfillCollectionGroup(
          entry,
          user: user,
          userOverlays: userOverlays,
          sqliteOverlays: sqliteOverlays,
          lastRemoteVer: lastRemoteVer,
          budget: remainingBudget
        )
        totalProcessed += processed
        remainingBudget -= processed
      }
    }
    return totalProcessed
  }

  private func backfillCollectionGroup(_ entry: BackfillGroupEntry,
                                       user: User,
                                       userOverlays: any DocumentOverlayCache,
                                       sqliteOverlays: SQLiteDocumentOverlayCache?,
                                       lastRemoteVer: SnapshotVersion,
                                       budget: Int) throws -> Int {
    let existingOffset = entry.offset
    var docs = try sqliteRemoteCache.getDocumentsInCollectionGroup(
      entry.group,
      after: existingOffset,
      limit: budget,
      includeTombstones: true
    )
    let hitRemoteCap = (docs.count >= budget)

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
      let overlaysForRemote = try userOverlays.getOverlays(for: Array(docs.keys))
      for (k, ov) in overlaysForRemote {
        var doc = docs[k] ?? MutableDocument(key: k, state: .invalid)
        ov.mutation.applyToLocalView(&doc, previousMask: nil, localWriteTime: .zero)
        docs[k] = doc
      }
    }

    var newBatchID = existingOffset.largestBatchID
    let overlayBudget = budget - docs.count
    if overlayBudget > 0, let sqliteOverlays {
      let groupOverlays = try sqliteOverlays.getOverlays(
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
          : try remoteDocumentCache.getAll(missingBaseKeys)
        for (k, ov) in groupOverlays {
          guard docs[k] == nil else { continue }
          var doc = baseDocs[k] ?? MutableDocument(key: k, state: .invalid)
          ov.mutation.applyToLocalView(&doc, previousMask: nil, localWriteTime: .zero)
          docs[k] = doc
        }
      }
    }

    if !hitRemoteCap, lastRemoteVer > newReadTime {
      newReadTime = lastRemoteVer
      newDocKey = DocumentKey(path: ResourcePath([]))
    }

    let newOffset = IndexOffset(
      readTime: newReadTime,
      documentKey: newDocKey,
      largestBatchID: newBatchID
    )

    if !docs.isEmpty {
      let docList = Array(docs.values)
      try indexManager.updateIndexEntries(for: docList, user: user)
      for idx in entry.indexes {
        try indexManager.updateIndexState(for: idx.indexID, user: user, offset: newOffset)
      }
      return docList.count
    }
    if !entry.allHaveState || newOffset != existingOffset {
      for idx in entry.indexes {
        try indexManager.updateIndexState(for: idx.indexID, user: user, offset: newOffset)
      }
    }
    return 0
  }

  func touchDocumentKeys(_ keys: [DocumentKey]) throws {
    guard !keys.isEmpty else { return }
    let seq = try sqliteTargetCache.nextSequenceNumber()
    try sqliteTargetCache.writeDocumentSentinels(for: keys, sequenceNumber: seq)
  }

  func removeDocumentSentinels(for keys: [DocumentKey]) throws {
    guard !keys.isEmpty else { return }
    try sqliteTargetCache.removeDocumentSentinels(for: keys)
  }

  func allPendingMutationKeys() throws -> Set<DocumentKey> {
    guard sqlite.rawDB != nil else { return [] }
    let sql = "SELECT DISTINCT path FROM document_mutations WHERE path >= '';"
    return try sqlite.withPreparedStatement(sql) { stmt in
      var out: Set<DocumentKey> = []
      try sqlite.stepRows(stmt) {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return }
        let len = Int(sqlite3_column_bytes(stmt, 0))
        // SAFETY: SQLite keeps `rawPtr` valid for `len` bytes until the next `sqlite3_step`.
        let path = try EncodedPath.decodeUTF8(UnsafeBufferPointer(start: rawPtr, count: len))
        out.insert(DocumentKey(path: path))
      }
      return out
    }
  }

  private func fetchOrphanedDocumentsWithSequenceNumbers() throws
    -> [(key: DocumentKey, sequenceNumber: Int64)] {
    let sql = """
    SELECT rd.path, COALESCE(s.sequence_number, 0)
    FROM remote_documents rd
    LEFT JOIN target_documents s
      ON s.path = rd.path AND s.target_id = 0
    WHERE NOT EXISTS (
      SELECT 1 FROM target_documents td
      WHERE td.path = rd.path AND td.target_id != 0
    );
    """
    return try sqlite.withPreparedStatement(sql) { stmt in
      var orphans: [(DocumentKey, Int64)] = []
      try sqlite.stepRows(stmt) {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return }
        let len = Int(sqlite3_column_bytes(stmt, 0))
        // SAFETY: SQLite keeps `rawPtr` valid for `len` bytes until the next `sqlite3_step`.
        let path = try EncodedPath.decodeUTF8(UnsafeBufferPointer(start: rawPtr, count: len))
        let seq = sqlite3_column_int64(stmt, 1)
        orphans.append((DocumentKey(path: path), seq))
      }
      return orphans
    }
  }

  private func sentinelSequenceNumber(for key: DocumentKey) throws -> Int64 {
    let sql = "SELECT sequence_number FROM target_documents WHERE target_id = 0 AND path = ?1;"
    let enc = EncodedPath.encode(key.path)
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, enc)
      if try sqlite.stepRow(stmt) {
        return sqlite3_column_int64(stmt, 0)
      }
      return 0
    }
  }

  func triggerLruGC(params: LruParams,
                    activeTargets: Set<Int32>,
                    pinnedKeys: Set<DocumentKey>) throws -> Int {
    guard params.isEnabled else { return 0 }
    guard params.percentileToCollect > 0, params.maximumSequenceNumbersToCollect > 0 else {
      return 0
    }
    if params.minBytesThreshold > 0 {
      let pageCount = try Int64(sqlite.querySingleString("PRAGMA page_count;") ?? "") ?? 0
      let freelistCount = try Int64(sqlite.querySingleString("PRAGMA freelist_count;") ?? "") ?? 0
      let pageSize = try Int64(sqlite.querySingleString("PRAGMA page_size;") ?? "") ?? 4096
      let livePages = max(0, pageCount - freelistCount)
      let estimatedBytes = livePages * pageSize + sqlite.currentWALByteSize()
      if estimatedBytes < params.minBytesThreshold {
        return 0
      }
    }

    var removed = 0
    try runTransaction("triggerLruGC") {
      let allTargets = try targetCache.allTargetData()
      let initialOrphans = try fetchOrphanedDocumentsWithSequenceNumbers()
      let totalPopulation = allTargets.count + initialOrphans.count
      guard totalPopulation > 0 else { return }

      let desiredCount = max(1, (totalPopulation * params.percentileToCollect) / 100)
      let sequenceNumbersToCollect = min(params.maximumSequenceNumbersToCollect, desiredCount)
      guard sequenceNumbersToCollect > 0 else { return }

      var buffer = RollingSequenceNumberBuffer(maxElements: sequenceNumbersToCollect)
      for td in allTargets {
        buffer.add(td.sequenceNumber)
      }
      for orphan in initialOrphans {
        buffer.add(orphan.sequenceNumber)
      }
      guard let upperBoundSeq = buffer.maxValue else { return }

      let inactiveTargets = allTargets
        .filter { !activeTargets.contains($0.targetID) }
        .sorted { lhs, rhs in
          if lhs.sequenceNumber != rhs.sequenceNumber {
            return lhs.sequenceNumber < rhs.sequenceNumber
          }
          return lhs.targetID < rhs.targetID
        }

      var targetsRemoved = 0
      var releasedKeys: Set<DocumentKey> = []
      for td in inactiveTargets {
        if td.sequenceNumber > upperBoundSeq { break }
        if targetsRemoved >= sequenceNumbersToCollect { break }
        let matched = try targetCache.matchingKeys(forTargetID: td.targetID)
        releasedKeys.formUnion(matched)
        try targetCache.removeTargetData(td)
        targetsRemoved += 1
      }

      let allPinned = try pinnedKeys.union(allPendingMutationKeys())
      var toDelete: [DocumentKey] = []
      var toDeleteSet: Set<DocumentKey> = []

      let eligibleInitialOrphans = initialOrphans
        .filter { $0.sequenceNumber <= upperBoundSeq && !allPinned.contains($0.key) }
        .sorted { lhs, rhs in
          if lhs.sequenceNumber != rhs.sequenceNumber {
            return lhs.sequenceNumber < rhs.sequenceNumber
          }
          return lhs.key < rhs.key
        }
      let remainingSeqBudget = max(0, sequenceNumbersToCollect - targetsRemoved)
      for entry in eligibleInitialOrphans.prefix(remainingSeqBudget) {
        if toDeleteSet.insert(entry.key).inserted {
          toDelete.append(entry.key)
        }
      }

      for key in releasedKeys {
        if allPinned.contains(key) || toDeleteSet.contains(key) { continue }
        if try targetCache.containsKey(key) { continue }
        let seq = try sentinelSequenceNumber(for: key)
        if seq <= upperBoundSeq {
          if toDeleteSet.insert(key).inserted {
            toDelete.append(key)
          }
        }
      }

      if !toDelete.isEmpty {
        try remoteDocumentCache.removeAll(toDelete)
        try indexManager.removeIndexEntries(for: toDelete)
        try sqliteTargetCache.removeDocumentSentinels(for: toDelete)
        removed = toDelete.count
      }
    }
    if removed > 0 {
      try? sqlite.execute("PRAGMA incremental_vacuum(256);")
      sqlite.checkpointWAL(truncate: false)
    }
    return removed
  }

  func close() {
    sqliteRemoteCache.clearHotCache()
    sqliteTargetCache.clearInMemoryCaches()
    (bundleCache as? SQLiteBundleCache)?.clearInMemoryCaches()
    indexManager.clearInMemoryCaches()
    queues.removeAll(keepingCapacity: false)
    overlays.removeAll(keepingCapacity: false)
    sqlite.close()
  }
}
