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
  let remoteDocumentCache: any RemoteDocumentCache
  let targetCache: any TargetCache
  let bundleCache: any BundleCache
  let indexManager: SQLiteIndexManager

  private var queues: [RawUTF8Key: SQLiteMutationQueue] = [:]
  private var overlays: [RawUTF8Key: SQLiteDocumentOverlayCache] = [:]

  init(sqlite: SQLitePersistence, serializer: FirestoreSerializer) {
    self.sqlite = sqlite
    self.serializer = serializer
    let localSer = LocalSerializer(remoteSerializer: serializer)
    localSerializer = localSer
    remoteDocumentCache = SQLiteRemoteDocumentCache(sqlite: sqlite, localSerializer: localSer)
    targetCache = SQLiteTargetCache(sqlite: sqlite, localSerializer: localSer)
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

  func fieldIndexes(for collectionGroup: String) throws -> [FieldIndex] {
    try indexManager.fieldIndexes(for: collectionGroup)
  }

  func updateIndexEntries(for docs: [MutableDocument], user: User) throws {
    try indexManager.updateIndexEntries(for: docs, user: user)
  }

  func indexOffset(for target: Target, user: User) throws -> IndexOffset? {
    try indexManager.indexOffset(for: target, user: user)
  }

  func documentsMatchingIndex(for target: Target, user: User) throws -> [DocumentKey]? {
    try indexManager.documentsMatchingIndex(for: target, user: user)
  }

  func backfillIndexes(for user: User) throws -> Int {
    let groups = try indexManager.configuredCollectionGroups()
    guard !groups.isEmpty else { return 0 }
    let userOverlays = overlayCache(for: user)
    var totalProcessed = 0
    try runTransaction("backfillIndexes") {
      for group in groups {
        let groupIndexes = try indexManager.fieldIndexes(for: group)
        guard !groupIndexes.isEmpty else { continue }
        var docs = try remoteDocumentCache.getDocumentsInCollectionGroup(
          group,
          sinceReadTime: .zero
        )
        let groupOverlays = try userOverlays.getOverlays(inCollectionGroup: group, sinceBatchID: -1)

        var maxReadTime: SnapshotVersion = .zero
        var maxDocKey = DocumentKey(path: ResourcePath([]))
        for (k, d) in docs {
          if d.readTime > maxReadTime || (d.readTime == maxReadTime && k > maxDocKey) {
            maxReadTime = d.readTime
            maxDocKey = k
          }
        }
        var maxBatchID: Int32 = -1
        for (k, ov) in groupOverlays {
          maxBatchID = max(maxBatchID, ov.largestBatchID)
          var doc = docs[k] ?? MutableDocument(key: k, state: .invalid)
          ov.mutation.applyToLocalView(&doc, previousMask: nil, localWriteTime: .zero)
          docs[k] = doc
        }

        let docList = Array(docs.values)
        if !docList.isEmpty {
          try indexManager.updateIndexEntries(for: docList, user: user)
          totalProcessed += docList.count
        }
        let offset = IndexOffset(
          readTime: maxReadTime,
          documentKey: maxDocKey,
          largestBatchID: maxBatchID
        )
        for idx in groupIndexes {
          try indexManager.updateIndexState(for: idx.indexID, user: user, offset: offset)
        }
      }
    }
    return totalProcessed
  }

  func allPendingMutationKeys() throws -> Set<DocumentKey> {
    guard sqlite.rawDB != nil else { return [] }
    let sql = "SELECT DISTINCT path FROM document_mutations WHERE path >= '';"
    return try sqlite.withPreparedStatement(sql) { stmt in
      var out: Set<DocumentKey> = []
      try sqlite.stepRows(stmt) {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return }
        // SAFETY: SQLite keeps `rawPtr` valid for `sqlite3_column_bytes(stmt, 0)` bytes until next step.
        let path = try EncodedPath.decodeUTF8(
          UnsafeBufferPointer(start: rawPtr, count: Int(sqlite3_column_bytes(stmt, 0)))
        )
        out.insert(DocumentKey(path: path))
      }
      return out
    }
  }

  func triggerLruGC(params: LruParams,
                    activeTargets: Set<Int32>,
                    pinnedKeys: Set<DocumentKey>) throws -> Int {
    if params.minBytesThreshold < 0 {
      return 0
    }
    if params.minBytesThreshold > 0 {
      let pageCount = Int64((try? sqlite.querySingleString("PRAGMA page_count;")) ?? "") ?? 0
      let freelistCount = Int64((try? sqlite.querySingleString("PRAGMA freelist_count;")) ?? "") ??
        0
      let pageSize = Int64((try? sqlite.querySingleString("PRAGMA page_size;")) ?? "") ?? 4096
      let livePages = max(0, pageCount - freelistCount)
      let estimatedBytes = livePages * pageSize + sqlite.currentWALByteSize()
      if estimatedBytes < params.minBytesThreshold {
        return 0
      }
    }

    var removed = 0
    try runTransaction("triggerLruGC") {
      let allTargets = try targetCache.allTargetData()
      let inactiveTargets = allTargets
        .filter { !activeTargets.contains($0.targetID) }
        .sorted { lhs, rhs in
          if lhs.sequenceNumber != rhs.sequenceNumber {
            return lhs.sequenceNumber < rhs.sequenceNumber
          }
          return lhs.targetID < rhs.targetID
        }

      if !inactiveTargets.isEmpty {
        let desiredCount = max(1, (allTargets.count * params.percentileToCollect) / 100)
        let evictCount = min(
          inactiveTargets.count,
          min(params.maximumSequenceNumbersToCollect, desiredCount)
        )
        let upperBoundSeq = inactiveTargets[evictCount - 1].sequenceNumber
        for td in inactiveTargets where td.sequenceNumber <= upperBoundSeq {
          try targetCache.removeTargetData(td)
        }
      }

      let allPinned = try pinnedKeys.union(allPendingMutationKeys())
      let all = try remoteDocumentCache.allKeys()
      var toDelete: [DocumentKey] = []
      for key in all {
        if allPinned.contains(key) { continue }
        if try targetCache.containsKey(key) { continue }
        toDelete.append(key)
      }
      if !toDelete.isEmpty {
        try remoteDocumentCache.removeAll(toDelete)
        try indexManager.removeIndexEntries(for: toDelete)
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
    (remoteDocumentCache as? SQLiteRemoteDocumentCache)?.clearHotCache()
    (targetCache as? SQLiteTargetCache)?.clearInMemoryCaches()
    (bundleCache as? SQLiteBundleCache)?.clearInMemoryCaches()
    indexManager.clearInMemoryCaches()
    queues.removeAll(keepingCapacity: false)
    overlays.removeAll(keepingCapacity: false)
    sqlite.close()
  }
}
