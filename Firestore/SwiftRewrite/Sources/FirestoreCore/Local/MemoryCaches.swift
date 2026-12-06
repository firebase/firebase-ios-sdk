// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/memory_persistence.{h,cc}, memory_*_cache.{h,cc}
//   Android: firebase-firestore/.../local/MemoryPersistence.java, Memory*Cache.java
//   Web:     packages/firestore/src/local/memory_persistence.ts
// Swift divergence: consolidates lightweight in-memory cache implementations behind
// `PersistenceBackend` for memory-only mode and eager/LRU GC.

import Foundation

/// In-memory persistence backend mirroring Android `MemoryPersistence` / `Memory*Cache`.
final class MemoryRemoteDocumentCache: RemoteDocumentCache {
  private var docs: [DocumentKey: MutableDocument] = [:]

  func add(_ doc: MutableDocument, readTime: SnapshotVersion) throws {
    var stored = doc
    stored.readTime = readTime
    docs[doc.key] = stored
  }

  func removeAll(_ keys: [DocumentKey]) throws {
    for k in keys { docs.removeValue(forKey: k) }
  }

  func get(_ key: DocumentKey) throws -> MutableDocument {
    docs[key] ?? MutableDocument(key: key, state: .invalid)
  }

  func getAll(_ keys: [DocumentKey]) throws -> [DocumentKey: MutableDocument] {
    var out: [DocumentKey: MutableDocument] = [:]
    for k in keys {
      out[k] = docs[k] ?? MutableDocument(key: k, state: .invalid)
    }
    return out
  }

  func getDocumentsInCollection(_ path: ResourcePath, sinceReadTime: SnapshotVersion) throws -> [DocumentKey: MutableDocument] {
    var out: [DocumentKey: MutableDocument] = [:]
    for (k, d) in docs where k.collectionPath == path && d.readTime > sinceReadTime {
      out[k] = d
    }
    return out
  }

  func getDocumentsInCollectionGroup(_ collectionGroup: String, sinceReadTime: SnapshotVersion) throws -> [DocumentKey: MutableDocument] {
    var out: [DocumentKey: MutableDocument] = [:]
    for (k, d) in docs where FirestoreCompare.utf8Equal(k.collectionGroup, collectionGroup) && d.readTime > sinceReadTime {
      out[k] = d
    }
    return out
  }

  func allKeys() throws -> [DocumentKey] {
    Array(docs.keys)
  }
}

final class MemoryDocumentOverlayCache: DocumentOverlayCache {
  private var overlays: [DocumentKey: Overlay] = [:]
  private var byBatch: [Int32: Set<DocumentKey>] = [:]

  func hasOverlays() throws -> Bool {
    !overlays.isEmpty
  }

  func getOverlay(for key: DocumentKey) throws -> Overlay? {
    overlays[key]
  }

  func getOverlays(for keys: [DocumentKey]) throws -> [DocumentKey: Overlay] {
    var out: [DocumentKey: Overlay] = [:]
    for k in keys {
      if let ov = overlays[k] { out[k] = ov }
    }
    return out
  }

  func saveOverlays(largestBatchID: Int32, overlays newOverlays: [DocumentKey: Mutation]) throws {
    for (k, m) in newOverlays {
      if let existing = overlays[k] {
        byBatch[existing.largestBatchID]?.remove(k)
      }
      overlays[k] = Overlay(largestBatchID: largestBatchID, mutation: m)
      byBatch[largestBatchID, default: []].insert(k)
    }
  }

  func removeOverlays(forBatchID batchID: Int32) throws {
    guard let keys = byBatch.removeValue(forKey: batchID) else { return }
    for k in keys {
      if overlays[k]?.largestBatchID == batchID {
        overlays.removeValue(forKey: k)
      }
    }
  }

  func getOverlays(inCollection path: ResourcePath, sinceBatchID: Int32) throws -> [DocumentKey: Overlay] {
    var out: [DocumentKey: Overlay] = [:]
    for (k, ov) in overlays where k.collectionPath == path && ov.largestBatchID > sinceBatchID {
      out[k] = ov
    }
    return out
  }

  func getOverlays(inCollectionGroup group: String, sinceBatchID: Int32) throws -> [DocumentKey: Overlay] {
    var out: [DocumentKey: Overlay] = [:]
    for (k, ov) in overlays where FirestoreCompare.utf8Equal(k.collectionGroup, group) && ov.largestBatchID > sinceBatchID {
      out[k] = ov
    }
    return out
  }
}

final class MemoryMutationQueue: MutationQueue {
  private var batches: [MutationBatch] = []
  private var nextBatchID: Int32 = 1
  private var lastAcked: Int32 = -1
  private var streamToken: Data = Data()

  func hasPendingMutations() throws -> Bool {
    !batches.isEmpty
  }

  func addMutationBatch(localWriteTime: Timestamp, baseMutations: [Mutation], mutations: [Mutation]) throws -> MutationBatch {
    let id = nextBatchID
    nextBatchID += 1
    let batch = MutationBatch(batchID: id, localWriteTime: localWriteTime, baseMutations: baseMutations, mutations: mutations)
    batches.append(batch)
    return batch
  }

  func lookupMutationBatch(_ batchID: Int32) throws -> MutationBatch? {
    batches.first(where: { $0.batchID == batchID })
  }

  func nextMutationBatch(after batchID: Int32) throws -> MutationBatch? {
    batches.first(where: { $0.batchID > batchID })
  }

  func allMutationBatches() throws -> [MutationBatch] {
    batches
  }

  func allMutationBatchesAffecting(_ keys: Set<DocumentKey>) throws -> [MutationBatch] {
    batches.filter { !$0.keys.isDisjoint(with: keys) }
  }

  func removeMutationBatch(_ batch: MutationBatch) throws {
    batches.removeAll(where: { $0.batchID == batch.batchID })
  }

  func highestAcknowledgedBatchID() throws -> Int32 { lastAcked }

  func acknowledgeBatch(_ batch: MutationBatch, streamToken: Data) throws {
    lastAcked = max(lastAcked, batch.batchID)
    self.streamToken = streamToken
  }

  func lastStreamToken() throws -> Data { streamToken }

  func setLastStreamToken(_ token: Data) throws { streamToken = token }
}

final class MemoryTargetCache: TargetCache {
  private var targetsByCanonical: [String: TargetData] = [:]
  private var targetsByID: [Int32: TargetData] = [:]
  private var keysByTarget: [Int32: Set<DocumentKey>] = [:]
  private var highestTargetID: Int32 = 0
  private var highestSeq: Int64 = 0
  private var lastSnapshotVer: SnapshotVersion = .zero

  func allocateTargetID() throws -> Int32 {
    highestTargetID += 2
    return highestTargetID
  }

  func nextSequenceNumber() throws -> Int64 {
    highestSeq += 1
    return highestSeq
  }

  func addTargetData(_ targetData: TargetData) throws {
    targetsByCanonical[targetData.target.canonicalID] = targetData
    targetsByID[targetData.targetID] = targetData
    highestTargetID = max(highestTargetID, targetData.targetID)
    highestSeq = max(highestSeq, targetData.sequenceNumber)
  }

  func updateTargetData(_ targetData: TargetData) throws {
    try addTargetData(targetData)
  }

  func removeTargetData(_ targetData: TargetData) throws {
    targetsByCanonical.removeValue(forKey: targetData.target.canonicalID)
    targetsByID.removeValue(forKey: targetData.targetID)
    keysByTarget.removeValue(forKey: targetData.targetID)
  }

  func targetData(for target: Target) throws -> TargetData? {
    targetsByCanonical[target.canonicalID]
  }

  func addMatchingKeys(_ keys: Set<DocumentKey>, forTargetID targetID: Int32) throws {
    keysByTarget[targetID, default: []].formUnion(keys)
  }

  func removeMatchingKeys(_ keys: Set<DocumentKey>, forTargetID targetID: Int32) throws {
    keysByTarget[targetID]?.subtract(keys)
  }

  func removeMatchingKeys(forTargetID targetID: Int32) throws {
    keysByTarget.removeValue(forKey: targetID)
  }

  func matchingKeys(forTargetID targetID: Int32) throws -> Set<DocumentKey> {
    keysByTarget[targetID] ?? []
  }

  func containsKey(_ key: DocumentKey) throws -> Bool {
    keysByTarget.values.contains(where: { $0.contains(key) })
  }

  func lastRemoteSnapshotVersion() throws -> SnapshotVersion { lastSnapshotVer }

  func setLastRemoteSnapshotVersion(_ version: SnapshotVersion) throws { lastSnapshotVer = version }

  func allTargetData() throws -> [TargetData] { Array(targetsByID.values) }
}

final class MemoryBundleCache: BundleCache {
  private var bundles: [String: BundleMetadata] = [:]
  private var namedQueries: [String: NamedQuery] = [:]

  func bundleMetadata(forBundleID bundleID: String) throws -> BundleMetadata? {
    bundles[bundleID]
  }

  func saveBundleMetadata(_ metadata: BundleMetadata) throws {
    bundles[metadata.bundleID] = metadata
  }

  func namedQuery(forName name: String) throws -> NamedQuery? {
    namedQueries[name]
  }

  func saveNamedQuery(_ query: NamedQuery) throws {
    namedQueries[query.name] = query
  }
}

final class MemoryPersistence: PersistenceBackend {
  let eagerGC: Bool
  let remoteDocumentCache: any RemoteDocumentCache = MemoryRemoteDocumentCache()
  let targetCache: any TargetCache = MemoryTargetCache()
  let bundleCache: any BundleCache = MemoryBundleCache()
  private var queues: [String: MemoryMutationQueue] = [:]
  private var overlays: [String: MemoryDocumentOverlayCache] = [:]
  private var indexes: [FieldIndex] = []

  init(eagerGC: Bool) {
    self.eagerGC = eagerGC
  }

  func mutationQueue(for user: User) -> any MutationQueue {
    let uid = user.uid ?? ""
    if let q = queues[uid] { return q }
    let q = MemoryMutationQueue()
    queues[uid] = q
    return q
  }

  func overlayCache(for user: User) -> any DocumentOverlayCache {
    let uid = user.uid ?? ""
    if let ov = overlays[uid] { return ov }
    let ov = MemoryDocumentOverlayCache()
    overlays[uid] = ov
    return ov
  }

  func runTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    try block()
  }

  func runReadTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    try block()
  }

  func addFieldIndex(_ index: FieldIndex) throws {
    indexes.append(index)
  }

  func fieldIndexes(for collectionGroup: String) throws -> [FieldIndex] {
    indexes.filter { FirestoreCompare.utf8Equal($0.collectionGroup, collectionGroup) }
  }

  func updateIndexEntries(for docs: [MutableDocument], user: User) throws {}

  func documentsMatchingIndex(for target: Target, user: User) throws -> [DocumentKey]? { nil }

  func backfillIndexes(for user: User) throws -> Int { 0 }

  func triggerLruGC(targetByteSize: Int64, activeTargets: Set<Int32>, pinnedKeys: Set<DocumentKey>) throws -> Int {
    let all = try remoteDocumentCache.allKeys()
    let allTargets = try targetCache.allTargetData()
    // Estimate memory cache bytes; skip GC if below targetByteSize threshold.
    let estimatedBytes = Int64(all.count * 256 + allTargets.count * 128)
    if targetByteSize > 0 && estimatedBytes < targetByteSize {
      return 0
    }
    for td in allTargets where !activeTargets.contains(td.targetID) {
      try targetCache.removeTargetData(td)
    }
    var toRemove: [DocumentKey] = []
    for k in all {
      if pinnedKeys.contains(k) { continue }
      if try targetCache.containsKey(k) { continue }
      toRemove.append(k)
    }
    try remoteDocumentCache.removeAll(toRemove)
    return toRemove.count
  }

  func close() {}
}
