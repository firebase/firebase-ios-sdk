// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/leveldb_persistence.{h,cc}
//   Android: firebase-firestore/.../local/SQLitePersistence.java
//   Web:     packages/firestore/src/local/indexeddb_persistence.ts
// Swift divergence: composes per-cache SQLite adapters (`SQLiteRemoteDocumentCache`,
// `SQLiteDocumentOverlayCache`, `SQLiteMutationQueue`, `SQLiteTargetCache`, `SQLiteBundleCache`,
// `SQLiteIndexManager`) behind `PersistenceBackend`.

import Foundation

/// Coordinates all SQLite cache implementations, atomic transactions, index backfilling, and LRU GC.
final class SQLitePersistenceBackend: PersistenceBackend {
  let sqlite: SQLitePersistence
  let serializer: FirestoreSerializer
  let localSerializer: LocalSerializer
  let remoteDocumentCache: any RemoteDocumentCache
  let targetCache: any TargetCache
  let bundleCache: any BundleCache
  let indexManager: SQLiteIndexManager

  private var queues: [String: SQLiteMutationQueue] = [:]
  private var overlays: [String: SQLiteDocumentOverlayCache] = [:]

  init(sqlite: SQLitePersistence, serializer: FirestoreSerializer) {
    self.sqlite = sqlite
    self.serializer = serializer
    let localSer = LocalSerializer(remoteSerializer: serializer)
    self.localSerializer = localSer
    self.remoteDocumentCache = SQLiteRemoteDocumentCache(sqlite: sqlite, localSerializer: localSer)
    self.targetCache = SQLiteTargetCache(sqlite: sqlite, localSerializer: localSer)
    self.bundleCache = SQLiteBundleCache(sqlite: sqlite, localSerializer: localSer)
    self.indexManager = SQLiteIndexManager(sqlite: sqlite, localSerializer: localSer)
  }

  func mutationQueue(for user: User) -> any MutationQueue {
    let uid = user.uid ?? ""
    if let q = queues[uid] { return q }
    let q = SQLiteMutationQueue(sqlite: sqlite, uid: uid, localSerializer: localSerializer)
    queues[uid] = q
    return q
  }

  func overlayCache(for user: User) -> any DocumentOverlayCache {
    let uid = user.uid ?? ""
    if let ov = overlays[uid] { return ov }
    let ov = SQLiteDocumentOverlayCache(sqlite: sqlite, uid: uid, serializer: serializer)
    overlays[uid] = ov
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

  func fieldIndexes(for collectionGroup: String) throws -> [FieldIndex] {
    try indexManager.fieldIndexes(for: collectionGroup)
  }

  func updateIndexEntries(for docs: [MutableDocument], user: User) throws {
    try indexManager.updateIndexEntries(for: docs, user: user)
  }

  func documentsMatchingIndex(for target: Target, user: User) throws -> [DocumentKey]? {
    try indexManager.documentsMatchingIndex(for: target, user: user)
  }

  func backfillIndexes(for user: User) throws -> Int {
    let groups = try indexManager.configuredCollectionGroups()
    var totalProcessed = 0
    try runTransaction("backfillIndexes") {
      for group in groups {
        let docs = try remoteDocumentCache.getDocumentsInCollectionGroup(group, sinceReadTime: .zero)
        let docList = Array(docs.values)
        try indexManager.updateIndexEntries(for: docList, user: user)
        totalProcessed += docList.count
      }
    }
    return totalProcessed
  }

  func triggerLruGC(targetByteSize: Int64, activeTargets: Set<Int32>, pinnedKeys: Set<DocumentKey>) throws -> Int {
    if targetByteSize > 0 {
      let pageCount = Int64((try? sqlite.querySingleString("PRAGMA page_count;")) ?? "") ?? 0
      let pageSize = Int64((try? sqlite.querySingleString("PRAGMA page_size;")) ?? "") ?? 4096
      if pageCount * pageSize < targetByteSize {
        return 0
      }
    }
    var removed = 0
    try runTransaction("triggerLruGC") {
      let allTargets = try targetCache.allTargetData()
      for td in allTargets where !activeTargets.contains(td.targetID) {
        try targetCache.removeTargetData(td)
      }
      // Collect orphaned remote_documents not referenced by any active target or pending mutation.
      let all = try remoteDocumentCache.allKeys()
      var toDelete: [DocumentKey] = []
      for key in all {
        if pinnedKeys.contains(key) { continue }
        if try targetCache.containsKey(key) { continue }
        toDelete.append(key)
      }
      if !toDelete.isEmpty {
        try remoteDocumentCache.removeAll(toDelete)
        removed = toDelete.count
      }
    }
    if removed > 0 {
      try? sqlite.execute("PRAGMA incremental_vacuum(64);")
      sqlite.checkpointWAL(truncate: false)
    }
    return removed
  }

  func close() {
    (remoteDocumentCache as? SQLiteRemoteDocumentCache)?.clearHotCache()
    (targetCache as? SQLiteTargetCache)?.clearInMemoryCaches()
    indexManager.clearInMemoryCaches()
    queues.removeAll(keepingCapacity: false)
    overlays.removeAll(keepingCapacity: false)
    sqlite.close()
  }
}
