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
    for k in keys {
      docs.removeValue(forKey: k)
    }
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

  func getDocumentsInCollection(_ path: ResourcePath,
                                sinceReadTime: SnapshotVersion) throws
    -> [DocumentKey: MutableDocument] {
    var out: [DocumentKey: MutableDocument] = [:]
    for (k, d) in docs
      where k.collectionPath == path && (sinceReadTime == .zero || d.readTime > sinceReadTime) {
      out[k] = d
    }
    return out
  }

  func getDocumentsInCollectionGroup(_ collectionGroup: String,
                                     sinceReadTime: SnapshotVersion) throws
    -> [DocumentKey: MutableDocument] {
    var out: [DocumentKey: MutableDocument] = [:]
    for (k, d) in docs
      where FirestoreCompare.utf8Equal(k.collectionGroup, collectionGroup)
      && (sinceReadTime == .zero || d.readTime > sinceReadTime) {
      out[k] = d
    }
    return out
  }

  func allKeys() throws -> [DocumentKey] {
    Array(docs.keys)
  }

  func estimatedByteSize() -> Int64 {
    var total: Int64 = 0
    for (k, doc) in docs {
      total += 128 + Int64(k.canonicalString.utf8.count)
      if doc.isFoundDocument {
        total += Self.estimateObjectBytes(doc.data.fields)
      }
    }
    return total
  }

  private static func estimateObjectBytes(_ fields: [RawUTF8Key: FirestoreValue]) -> Int64 {
    var sum: Int64 = 32
    for (k, v) in fields {
      sum += 32 + Int64(k.rawValue.utf8.count) + estimateValueBytes(v)
    }
    return sum
  }

  private static func estimateValueBytes(_ value: FirestoreValue) -> Int64 {
    switch value {
    case .null, .boolean: return 8
    case .integer, .double: return 16
    case .timestamp, .geoPoint: return 24
    case let .serverTimestamp(_, prev):
      return 32 + (prev.map(estimateValueBytes) ?? 0)
    case let .string(s): return 24 + Int64(s.utf8.count)
    case let .bytes(d): return 24 + Int64(d.count)
    case let .reference(r): return 32 + Int64(r.key.canonicalString.utf8.count)
    case let .vector(v): return 24 + Int64(v.values.count * 8)
    case let .array(arr):
      return arr.reduce(24) { $0 + estimateValueBytes($1) }
    case let .map(m):
      return estimateObjectBytes(m)
    }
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

  func removeOverlays(for keys: Set<DocumentKey>) throws {
    for k in keys {
      if let removed = overlays.removeValue(forKey: k) {
        byBatch[removed.largestBatchID]?.remove(k)
        if byBatch[removed.largestBatchID]?.isEmpty == true {
          byBatch.removeValue(forKey: removed.largestBatchID)
        }
      }
    }
  }

  func getOverlays(inCollection path: ResourcePath,
                   sinceBatchID: Int32) throws -> [DocumentKey: Overlay] {
    var out: [DocumentKey: Overlay] = [:]
    for (k, ov) in overlays where k.collectionPath == path && ov.largestBatchID > sinceBatchID {
      out[k] = ov
    }
    return out
  }

  func getOverlays(inCollectionGroup group: String,
                   sinceBatchID: Int32) throws -> [DocumentKey: Overlay] {
    var out: [DocumentKey: Overlay] = [:]
    for (k, ov) in overlays
      where FirestoreCompare.utf8Equal(k.collectionGroup, group) && ov
      .largestBatchID > sinceBatchID {
      out[k] = ov
    }
    return out
  }
}

final class MemoryMutationQueue: MutationQueue {
  private var batches: [MutationBatch?] = []
  private var headIndex: Int = 0
  private var batchByID: [Int32: MutationBatch] = [:]
  private var batchIDsByKey: [DocumentKey: [Int32]] = [:]
  private var localNextBatchID: Int32 = 1
  private let batchIDAllocator: (() -> Int32)?
  private var lastAcked: Int32 = -1
  private var streamToken: Data = .init()

  init(batchIDAllocator: (() -> Int32)? = nil) {
    self.batchIDAllocator = batchIDAllocator
  }

  func hasPendingMutations() throws -> Bool {
    headIndex < batches.count
  }

  func addMutationBatch(localWriteTime: Timestamp,
                        baseMutations: [Mutation],
                        mutations: [Mutation]) throws -> MutationBatch {
    let id: Int32
    if let batchIDAllocator {
      id = batchIDAllocator()
    } else {
      id = localNextBatchID
      localNextBatchID += 1
    }
    let batch = MutationBatch(
      batchID: id,
      localWriteTime: localWriteTime,
      baseMutations: baseMutations,
      mutations: mutations
    )
    batches.append(batch)
    batchByID[id] = batch
    for key in batch.keys {
      batchIDsByKey[key, default: []].append(id)
    }
    return batch
  }

  func lookupMutationBatch(_ batchID: Int32) throws -> MutationBatch? {
    batchByID[batchID]
  }

  func nextMutationBatch(after batchID: Int32) throws -> MutationBatch? {
    let idx = firstIndexAfter(batchID)
    return idx < batches.count ? batches[idx] : nil
  }

  func nextMutationBatches(after batchID: Int32, limit: Int) throws -> [MutationBatch] {
    guard limit > 0, headIndex < batches.count else { return [] }
    let start = firstIndexAfter(batchID)
    guard start < batches.count else { return [] }
    let end = min(start + min(limit, batches.count - start), batches.count)
    var out: [MutationBatch] = []
    out.reserveCapacity(end - start)
    for i in start ..< end {
      if let b = batches[i] { out.append(b) }
    }
    return out
  }

  func highestPendingBatchID() throws -> Int32? {
    guard headIndex < batches.count else { return nil }
    return batches.last?.flatMap { $0.batchID }
  }

  func allMutationBatches() throws -> [MutationBatch] {
    guard headIndex < batches.count else { return [] }
    var out: [MutationBatch] = []
    out.reserveCapacity(batches.count - headIndex)
    for i in headIndex ..< batches.count {
      if let b = batches[i] { out.append(b) }
    }
    return out
  }

  func allMutationBatchesAffecting(_ keys: Set<DocumentKey>) throws -> [MutationBatch] {
    guard !keys.isEmpty, headIndex < batches.count else { return [] }
    if keys.count == 1, let onlyKey = keys.first {
      guard let ids = batchIDsByKey[onlyKey], !ids.isEmpty else { return [] }
      var out: [MutationBatch] = []
      out.reserveCapacity(ids.count)
      for id in ids {
        if let batch = batchByID[id] { out.append(batch) }
      }
      return out
    }
    var matchingIDs: Set<Int32> = []
    for key in keys {
      if let ids = batchIDsByKey[key] {
        matchingIDs.formUnion(ids)
      }
    }
    guard !matchingIDs.isEmpty else { return [] }
    var out: [MutationBatch] = []
    out.reserveCapacity(matchingIDs.count)
    for id in matchingIDs.sorted() {
      if let batch = batchByID[id] { out.append(batch) }
    }
    return out
  }

  func removeMutationBatch(_ batch: MutationBatch) throws {
    guard batchByID.removeValue(forKey: batch.batchID) != nil else { return }
    for key in batch.keys {
      if var ids = batchIDsByKey[key] {
        ids.removeAll(where: { $0 == batch.batchID })
        if ids.isEmpty {
          batchIDsByKey.removeValue(forKey: key)
        } else {
          batchIDsByKey[key] = ids
        }
      }
    }
    if headIndex < batches.count, let head = batches[headIndex], head.batchID == batch.batchID {
      // Clear the removed slot immediately so acknowledged batch payloads are released right away.
      batches[headIndex] = nil
      headIndex += 1
      if headIndex == batches.count {
        batches.removeAll(keepingCapacity: batches.capacity <= 1024)
        headIndex = 0
      } else if headIndex >= 64 && headIndex * 2 >= batches.count {
        batches.removeFirst(headIndex)
        headIndex = 0
      }
    } else if let idx = exactIndex(of: batch.batchID) {
      batches.remove(at: idx)
    }
  }

  private func firstIndexAfter(_ batchID: Int32) -> Int {
    var low = headIndex
    var high = batches.count
    while low < high {
      let mid = low + ((high - low) >> 1)
      let midID = batches[mid]?.batchID ?? Int32.min
      if midID <= batchID {
        low = mid + 1
      } else {
        high = mid
      }
    }
    return low
  }

  private func exactIndex(of batchID: Int32) -> Int? {
    var low = headIndex
    var high = batches.count
    while low < high {
      let mid = low + ((high - low) >> 1)
      guard let midID = batches[mid]?.batchID else {
        low = mid + 1
        continue
      }
      if midID < batchID {
        low = mid + 1
      } else if midID > batchID {
        high = mid
      } else {
        return mid
      }
    }
    return nil
  }

  func highestAcknowledgedBatchID() throws -> Int32 { lastAcked }

  func acknowledgeBatch(_ batch: MutationBatch, streamToken: Data) throws {
    lastAcked = max(lastAcked, batch.batchID)
    self.streamToken = streamToken
  }

  func lastStreamToken() throws -> Data { streamToken }

  func setLastStreamToken(_ token: Data) throws { streamToken = token }

  func pendingDocumentKeys() -> Set<DocumentKey> {
    Set(batchIDsByKey.keys)
  }
}

final class MemoryTargetCache: TargetCache {
  private var targetsByTarget: [ExactTargetKey: TargetData] = [:]
  private var targetsByID: [Int32: TargetData] = [:]
  private var keysByTarget: [Int32: Set<DocumentKey>] = [:]
  private var targetsByKey: [DocumentKey: Set<Int32>] = [:]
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
    targetsByTarget[ExactTargetKey(target: targetData.target)] = targetData
    targetsByID[targetData.targetID] = targetData
    highestTargetID = max(highestTargetID, targetData.targetID)
    highestSeq = max(highestSeq, targetData.sequenceNumber)
  }

  func updateTargetData(_ targetData: TargetData) throws {
    try addTargetData(targetData)
  }

  func removeTargetData(_ targetData: TargetData) throws {
    targetsByTarget.removeValue(forKey: ExactTargetKey(target: targetData.target))
    targetsByID.removeValue(forKey: targetData.targetID)
    try removeMatchingKeys(forTargetID: targetData.targetID)
  }

  func targetData(for target: Target) throws -> TargetData? {
    targetsByTarget[ExactTargetKey(target: target)]
  }

  func addMatchingKeys(_ keys: Set<DocumentKey>, forTargetID targetID: Int32) throws {
    guard !keys.isEmpty else { return }
    keysByTarget[targetID, default: []].formUnion(keys)
    for k in keys {
      targetsByKey[k, default: []].insert(targetID)
    }
  }

  func removeMatchingKeys(_ keys: Set<DocumentKey>, forTargetID targetID: Int32) throws {
    guard !keys.isEmpty else { return }
    keysByTarget[targetID]?.subtract(keys)
    for k in keys {
      targetsByKey[k]?.remove(targetID)
      if targetsByKey[k]?.isEmpty == true {
        targetsByKey.removeValue(forKey: k)
      }
    }
  }

  func removeMatchingKeys(forTargetID targetID: Int32) throws {
    guard let removed = keysByTarget.removeValue(forKey: targetID) else { return }
    for k in removed {
      targetsByKey[k]?.remove(targetID)
      if targetsByKey[k]?.isEmpty == true {
        targetsByKey.removeValue(forKey: k)
      }
    }
  }

  func matchingKeys(forTargetID targetID: Int32) throws -> Set<DocumentKey> {
    keysByTarget[targetID] ?? []
  }

  func containsKey(_ key: DocumentKey) throws -> Bool {
    !(targetsByKey[key]?.isEmpty ?? true)
  }

  func lastRemoteSnapshotVersion() throws -> SnapshotVersion { lastSnapshotVer }

  func setLastRemoteSnapshotVersion(_ version: SnapshotVersion) throws { lastSnapshotVer = version }

  func allTargetData() throws -> [TargetData] { Array(targetsByID.values) }
}

final class MemoryBundleCache: BundleCache {
  private var bundles: [RawUTF8Key: BundleMetadata] = [:]
  private var namedQueries: [RawUTF8Key: NamedQuery] = [:]

  func bundleMetadata(forBundleID bundleID: String) throws -> BundleMetadata? {
    bundles[RawUTF8Key(bundleID)]
  }

  func saveBundleMetadata(_ metadata: BundleMetadata) throws {
    bundles[RawUTF8Key(metadata.bundleID)] = metadata
  }

  func namedQuery(forName name: String) throws -> NamedQuery? {
    namedQueries[RawUTF8Key(name)]
  }

  func saveNamedQuery(_ query: NamedQuery) throws {
    namedQueries[RawUTF8Key(query.name)] = query
  }
}

final class MemoryPersistence: PersistenceBackend {
  let eagerGC: Bool
  private let memoryRemoteCache = MemoryRemoteDocumentCache()
  var remoteDocumentCache: any RemoteDocumentCache { memoryRemoteCache }
  let targetCache: any TargetCache = MemoryTargetCache()
  let bundleCache: any BundleCache = MemoryBundleCache()
  private var queues: [RawUTF8Key: MemoryMutationQueue] = [:]
  private var overlays: [RawUTF8Key: MemoryDocumentOverlayCache] = [:]
  private var indexes: [FieldIndex] = []
  private var nextGlobalBatchID: Int32 = 1

  init(eagerGC: Bool) {
    self.eagerGC = eagerGC
  }

  private func allocateGlobalBatchID() -> Int32 {
    let id = nextGlobalBatchID
    nextGlobalBatchID += 1
    return id
  }

  func mutationQueue(for user: User) -> any MutationQueue {
    let key = RawUTF8Key(user.uid ?? "")
    if let q = queues[key] { return q }
    let q = MemoryMutationQueue { [self] in
      self.allocateGlobalBatchID()
    }
    queues[key] = q
    return q
  }

  func overlayCache(for user: User) -> any DocumentOverlayCache {
    let key = RawUTF8Key(user.uid ?? "")
    if let ov = overlays[key] { return ov }
    let ov = MemoryDocumentOverlayCache()
    overlays[key] = ov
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

  func configureFieldIndexes(_ indexes: [FieldIndex]) throws {
    self.indexes = indexes
  }

  func deleteAllFieldIndexes() throws {
    indexes.removeAll()
  }

  func setIndexAutoCreationEnabled(_ enabled: Bool) {
    _ = enabled
  }

  func fieldIndexes(for collectionGroup: String) throws -> [FieldIndex] {
    indexes.filter { FirestoreCompare.utf8Equal($0.collectionGroup, collectionGroup) }
  }

  func updateIndexEntries(for docs: [MutableDocument], user: User) throws {}

  func indexOffset(for target: Target, user: User) throws -> IndexOffset? { nil }

  func documentsMatchingIndex(for target: Target, user: User) throws -> [DocumentKey]? { nil }

  func backfillIndexes(for user: User) throws -> Int { 0 }

  func allPendingMutationKeys() throws -> Set<DocumentKey> {
    var out: Set<DocumentKey> = []
    for q in queues.values {
      out.formUnion(q.pendingDocumentKeys())
    }
    return out
  }

  func triggerLruGC(params: LruParams,
                    activeTargets: Set<Int32>,
                    pinnedKeys: Set<DocumentKey>) throws -> Int {
    if params.minBytesThreshold < 0 {
      return 0
    }
    let all = try remoteDocumentCache.allKeys()
    let allTargets = try targetCache.allTargetData()
    let estimatedBytes = memoryRemoteCache.estimatedByteSize() + Int64(allTargets.count * 128)
    if params.minBytesThreshold > 0 && estimatedBytes < params.minBytesThreshold {
      return 0
    }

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
    var toRemove: [DocumentKey] = []
    for k in all {
      if allPinned.contains(k) { continue }
      if try targetCache.containsKey(k) { continue }
      toRemove.append(k)
    }
    try remoteDocumentCache.removeAll(toRemove)
    return toRemove.count
  }

  func close() {}
}
