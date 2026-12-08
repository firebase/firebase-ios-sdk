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
//   C++:     Firestore/core/src/local/reference_delegate.h, reference_set.{h,cc},
//            listen_sequence.h, memory_eager_reference_delegate.{h,cc},
//            memory_lru_reference_delegate.{h,cc}, leveldb_lru_reference_delegate.{h,cc}
//   Android: firebase-firestore/.../local/ReferenceDelegate.java, ReferenceSet.java,
//            MemoryEagerReferenceDelegate.java, MemoryLruReferenceDelegate.java,
//            SQLiteLruReferenceDelegate.java
//   Web:     packages/firestore/src/local/reference_set.ts, lru_garbage_collector_impl.ts

import Foundation
import SQLite3

/// Tracks in-memory document references held by active query views and limbo resolutions,
/// mirroring C++ `ReferenceSet` and Android `ReferenceSet.java`.
final class ReferenceSet {
  private var keysByTarget: [Int32: Set<DocumentKey>] = [:]
  private var targetsByKey: [DocumentKey: Set<Int32>] = [:]

  var isEmpty: Bool {
    targetsByKey.isEmpty
  }

  func addReference(_ key: DocumentKey, forTargetID targetID: Int32) {
    keysByTarget[targetID, default: []].insert(key)
    targetsByKey[key, default: []].insert(targetID)
  }

  func addReferences(_ keys: Set<DocumentKey>, forTargetID targetID: Int32) {
    guard !keys.isEmpty else { return }
    var targetKeys = keysByTarget[targetID] ?? []
    for key in keys {
      targetKeys.insert(key)
      targetsByKey[key, default: []].insert(targetID)
    }
    keysByTarget[targetID] = targetKeys
  }

  func removeReference(_ key: DocumentKey, forTargetID targetID: Int32) {
    if var targetKeys = keysByTarget[targetID] {
      targetKeys.remove(key)
      if targetKeys.isEmpty {
        keysByTarget.removeValue(forKey: targetID)
      } else {
        keysByTarget[targetID] = targetKeys
      }
    }
    if var keyTargets = targetsByKey[key] {
      keyTargets.remove(targetID)
      if keyTargets.isEmpty {
        targetsByKey.removeValue(forKey: key)
      } else {
        targetsByKey[key] = keyTargets
      }
    }
  }

  func removeReferences(_ keys: Set<DocumentKey>, forTargetID targetID: Int32) {
    guard !keys.isEmpty else { return }
    for key in keys {
      removeReference(key, forTargetID: targetID)
    }
  }

  @discardableResult
  func removeReferences(forTargetID targetID: Int32) -> Set<DocumentKey> {
    guard let removed = keysByTarget.removeValue(forKey: targetID) else {
      return []
    }
    for key in removed {
      if var keyTargets = targetsByKey[key] {
        keyTargets.remove(targetID)
        if keyTargets.isEmpty {
          targetsByKey.removeValue(forKey: key)
        } else {
          targetsByKey[key] = keyTargets
        }
      }
    }
    return removed
  }

  func removeAllReferences() {
    keysByTarget.removeAll(keepingCapacity: false)
    targetsByKey.removeAll(keepingCapacity: false)
  }

  func referencedKeys(forTargetID targetID: Int32) -> Set<DocumentKey> {
    keysByTarget[targetID] ?? []
  }

  func containsKey(_ key: DocumentKey) -> Bool {
    guard let targets = targetsByKey[key] else { return false }
    return !targets.isEmpty
  }

  var allReferencedKeys: Set<DocumentKey> {
    Set(targetsByKey.keys)
  }
}

/// Monotonic in-memory listen sequence generator initialized from persistence globals, mirroring
/// C++ `core/listen_sequence.h` and Android `core/ListenSequence.java`.
final class ListenSequence {
  private(set) var previousSequenceNumber: Int64

  init(initialSequenceNumber: Int64) {
    previousSequenceNumber = initialSequenceNumber
  }

  func next() -> Int64 {
    previousSequenceNumber += 1
    return previousSequenceNumber
  }

  func advance(to minimum: Int64) {
    if minimum > previousSequenceNumber {
      previousSequenceNumber = minimum
    }
  }
}

/// Manages document reference lifecycles for garbage collection (eager or LRU), mirroring
/// Android `ReferenceDelegate.java` and C++ `local/reference_delegate.h`.
protocol ReferenceDelegate: AnyObject {
  var currentSequenceNumber: Int64 { get }
  func setInMemoryPins(_ pins: ReferenceSet)
  func onTransactionStarted()
  func onTransactionCommitted() throws
  func onTransactionRolledBack()
  func addReference(_ key: DocumentKey) throws
  func removeReference(_ key: DocumentKey) throws
  func removeMutationReference(_ key: DocumentKey) throws
  func removeTarget(_ targetData: TargetData) throws
  func updateLimboDocument(_ key: DocumentKey) throws
  func markDocumentKeys(_ keys: [DocumentKey]) throws
  func removeDocumentSentinels(_ keys: [DocumentKey]) throws
}

/// Extended `ReferenceDelegate` protocol implemented by LRU-capable persistence backends so
/// `LruGarbageCollector` executes a single shared GC algorithm across Memory and SQLite.
protocol LruDelegate: ReferenceDelegate {
  func estimatedByteSize() throws -> Int64
  func allTargets() throws -> [TargetData]
  func orphanedDocumentSequenceNumbers() throws -> [(key: DocumentKey, sequenceNumber: Int64)]
  func removeTargets(upTo sequenceNumber: Int64,
                     activeTargets: Set<Int32>,
                     maxCount: Int) throws -> (targetsRemoved: Int, releasedKeys: Set<DocumentKey>)
  func removeOrphanedDocuments(upTo sequenceNumber: Int64,
                               pinnedKeys: Set<DocumentKey>,
                               initialOrphans: [(key: DocumentKey, sequenceNumber: Int64)],
                               remainingInitialBudget: Int,
                               releasedKeys: Set<DocumentKey>) throws -> Int
  func didCompleteLruCollection(removedCount: Int)
}

/// Eager garbage-collection delegate for in-memory persistence, evicting unreferenced documents
/// at transaction commit (mirrors `MemoryEagerReferenceDelegate.java`).
final class MemoryEagerReferenceDelegate: ReferenceDelegate {
  private unowned let persistence: MemoryPersistence
  private weak var inMemoryPins: ReferenceSet?
  private var orphanedDocuments: Set<DocumentKey> = []

  init(persistence: MemoryPersistence) {
    self.persistence = persistence
  }

  var currentSequenceNumber: Int64 { -1 }

  func setInMemoryPins(_ pins: ReferenceSet) {
    inMemoryPins = pins
  }

  func onTransactionStarted() {}

  func onTransactionCommitted() throws {
    guard !orphanedDocuments.isEmpty else { return }
    let candidates = orphanedDocuments
    orphanedDocuments.removeAll(keepingCapacity: false)
    let pendingMutationKeys = try persistence.allPendingMutationKeys()
    var toRemove: [DocumentKey] = []
    for key in candidates {
      if isReferenced(key, pendingMutationKeys: pendingMutationKeys) { continue }
      toRemove.append(key)
    }
    if !toRemove.isEmpty {
      try persistence.remoteDocumentCache.removeAll(toRemove)
    }
  }

  func onTransactionRolledBack() {
    orphanedDocuments.removeAll(keepingCapacity: false)
  }

  func addReference(_ key: DocumentKey) throws {
    orphanedDocuments.remove(key)
  }

  func removeReference(_ key: DocumentKey) throws {
    orphanedDocuments.insert(key)
  }

  func removeMutationReference(_ key: DocumentKey) throws {
    orphanedDocuments.insert(key)
  }

  func removeTarget(_ targetData: TargetData) throws {
    let keys = try persistence.targetCache.matchingKeys(forTargetID: targetData.targetID)
    orphanedDocuments.formUnion(keys)
    try persistence.targetCache.removeTargetData(targetData)
  }

  func updateLimboDocument(_ key: DocumentKey) throws {
    let pending = try persistence.allPendingMutationKeys()
    if isReferenced(key, pendingMutationKeys: pending) {
      orphanedDocuments.remove(key)
    } else {
      orphanedDocuments.insert(key)
    }
  }

  func markDocumentKeys(_ keys: [DocumentKey]) throws {
    // Eager GC tracks references via targets, views, and mutations rather than sentinel timestamps.
    _ = keys
  }

  func removeDocumentSentinels(_ keys: [DocumentKey]) throws {
    _ = keys
  }

  func recordOrphanedCandidates(_ keys: Set<DocumentKey>) {
    orphanedDocuments.formUnion(keys)
  }

  private func isReferenced(_ key: DocumentKey, pendingMutationKeys: Set<DocumentKey>) -> Bool {
    if pendingMutationKeys.contains(key) { return true }
    if inMemoryPins?.containsKey(key) == true { return true }
    if (try? persistence.targetCache.containsKey(key)) == true { return true }
    return false
  }
}

/// LRU reference delegate for in-memory persistence, storing sentinel sequence numbers in memory
/// (mirrors `MemoryLruReferenceDelegate.java`).
final class MemoryLruReferenceDelegate: LruDelegate {
  private unowned let persistence: MemoryPersistence
  private weak var inMemoryPins: ReferenceSet?
  private var documentSequenceNumbers: [DocumentKey: Int64] = [:]
  private var activeTransactionSequenceNumber: Int64?

  init(persistence: MemoryPersistence) {
    self.persistence = persistence
  }

  var currentSequenceNumber: Int64 {
    if let active = activeTransactionSequenceNumber {
      return active
    }
    return (try? persistence.targetCache.nextSequenceNumber()) ?? 0
  }

  func setInMemoryPins(_ pins: ReferenceSet) {
    inMemoryPins = pins
  }

  func onTransactionStarted() {
    if activeTransactionSequenceNumber == nil {
      activeTransactionSequenceNumber = try? persistence.targetCache.nextSequenceNumber()
    }
  }

  func onTransactionCommitted() throws {
    activeTransactionSequenceNumber = nil
  }

  func onTransactionRolledBack() {
    activeTransactionSequenceNumber = nil
  }

  func addReference(_ key: DocumentKey) throws {
    documentSequenceNumbers[key] = currentSequenceNumber
  }

  func removeReference(_ key: DocumentKey) throws {
    documentSequenceNumbers[key] = currentSequenceNumber
  }

  func removeMutationReference(_ key: DocumentKey) throws {
    documentSequenceNumbers[key] = currentSequenceNumber
  }

  func removeTarget(_ targetData: TargetData) throws {
    let seq = currentSequenceNumber
    let updated = TargetData(
      target: targetData.target,
      targetID: targetData.targetID,
      sequenceNumber: seq,
      snapshotVersion: targetData.snapshotVersion,
      lastLimboFreeSnapshotVersion: targetData.lastLimboFreeSnapshotVersion,
      resumeToken: targetData.resumeToken,
      expectedCount: targetData.expectedCount
    )
    try persistence.targetCache.updateTargetData(updated)
  }

  func updateLimboDocument(_ key: DocumentKey) throws {
    documentSequenceNumbers[key] = currentSequenceNumber
  }

  func markDocumentKeys(_ keys: [DocumentKey]) throws {
    guard !keys.isEmpty else { return }
    let seq = currentSequenceNumber
    for key in keys {
      documentSequenceNumbers[key] = seq
    }
  }

  func removeDocumentSentinels(_ keys: [DocumentKey]) throws {
    for key in keys {
      documentSequenceNumbers.removeValue(forKey: key)
    }
  }

  func clear() {
    documentSequenceNumbers.removeAll(keepingCapacity: false)
    activeTransactionSequenceNumber = nil
  }

  // MARK: - LruDelegate

  func estimatedByteSize() throws -> Int64 {
    let targetCount = try persistence.targetCache.allTargetData().count
    return persistence.memoryRemoteCache.estimatedByteSize() + Int64(targetCount * 128)
  }

  func allTargets() throws -> [TargetData] {
    try persistence.targetCache.allTargetData()
  }

  func orphanedDocumentSequenceNumbers() throws -> [(key: DocumentKey, sequenceNumber: Int64)] {
    let all = try persistence.remoteDocumentCache.allKeys()
    var orphans: [(DocumentKey, Int64)] = []
    for key in all {
      if try !persistence.targetCache.containsKey(key) {
        orphans.append((key, documentSequenceNumbers[key] ?? 0))
      }
    }
    return orphans
  }

  func removeTargets(upTo sequenceNumber: Int64,
                     activeTargets: Set<Int32>,
                     maxCount: Int) throws
    -> (targetsRemoved: Int, releasedKeys: Set<DocumentKey>) {
    let allTargets = try persistence.targetCache.allTargetData()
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
      if td.sequenceNumber > sequenceNumber { break }
      if targetsRemoved >= maxCount { break }
      try releasedKeys.formUnion(persistence.targetCache.matchingKeys(forTargetID: td.targetID))
      try persistence.targetCache.removeTargetData(td)
      targetsRemoved += 1
    }
    return (targetsRemoved, releasedKeys)
  }

  func removeOrphanedDocuments(upTo sequenceNumber: Int64,
                               pinnedKeys: Set<DocumentKey>,
                               initialOrphans: [(key: DocumentKey, sequenceNumber: Int64)],
                               remainingInitialBudget: Int,
                               releasedKeys: Set<DocumentKey>) throws -> Int {
    var allPinned = pinnedKeys
    if let pins = inMemoryPins {
      allPinned.formUnion(pins.allReferencedKeys)
    }

    var toRemove: [DocumentKey] = []
    var toRemoveSet: Set<DocumentKey> = []

    let eligibleInitialOrphans = initialOrphans
      .filter { $0.sequenceNumber <= sequenceNumber && !allPinned.contains($0.key) }
      .sorted { lhs, rhs in
        if lhs.sequenceNumber != rhs.sequenceNumber {
          return lhs.sequenceNumber < rhs.sequenceNumber
        }
        return lhs.key < rhs.key
      }
    for entry in eligibleInitialOrphans.prefix(max(0, remainingInitialBudget)) {
      if toRemoveSet.insert(entry.key).inserted {
        toRemove.append(entry.key)
      }
    }

    for key in releasedKeys {
      if allPinned.contains(key) || toRemoveSet.contains(key) { continue }
      if try persistence.targetCache.containsKey(key) { continue }
      let seq = documentSequenceNumbers[key] ?? 0
      if seq <= sequenceNumber, toRemoveSet.insert(key).inserted {
        toRemove.append(key)
      }
    }

    if !toRemove.isEmpty {
      try persistence.remoteDocumentCache.removeAll(toRemove)
      for key in toRemove {
        documentSequenceNumbers.removeValue(forKey: key)
      }
    }
    return toRemove.count
  }

  func didCompleteLruCollection(removedCount: Int) {
    _ = removedCount
  }
}

/// LRU reference delegate for SQLite persistence, maintaining a per-transaction `ListenSequence`
/// in memory and paginating orphan deletion in 100-document batches (mirrors
/// `SQLiteLruReferenceDelegate.java`).
final class SQLiteLruReferenceDelegate: LruDelegate {
  /// Batch size for paginated orphan deletion, matching Android
  /// `SQLiteLruReferenceDelegate.REMOVE_ORPHANED_DOCUMENTS_BATCH_SIZE`.
  static let removeOrphanedDocumentsBatchSize = 100

  private unowned let backend: SQLitePersistenceBackend
  private weak var inMemoryPins: ReferenceSet?
  private var activeTransactionSequenceNumber: Int64?

  init(backend: SQLitePersistenceBackend) {
    self.backend = backend
  }

  var currentSequenceNumber: Int64 {
    if let active = activeTransactionSequenceNumber {
      return active
    }
    return (try? backend.sqliteTargetCache.nextInMemorySequenceNumber()) ?? 0
  }

  func setInMemoryPins(_ pins: ReferenceSet) {
    inMemoryPins = pins
  }

  func onTransactionStarted() {
    if activeTransactionSequenceNumber == nil {
      activeTransactionSequenceNumber =
        try? backend.sqliteTargetCache.nextInMemorySequenceNumber()
    }
  }

  func onTransactionCommitted() throws {
    activeTransactionSequenceNumber = nil
    try backend.sqliteTargetCache.flushSequenceNumberIfDirty()
  }

  func onTransactionRolledBack() {
    activeTransactionSequenceNumber = nil
  }

  func addReference(_ key: DocumentKey) throws {
    try writeSentinel(for: key)
  }

  func removeReference(_ key: DocumentKey) throws {
    try writeSentinel(for: key)
  }

  func removeMutationReference(_ key: DocumentKey) throws {
    try writeSentinel(for: key)
  }

  func removeTarget(_ targetData: TargetData) throws {
    let seq = currentSequenceNumber
    let updated = TargetData(
      target: targetData.target,
      targetID: targetData.targetID,
      sequenceNumber: seq,
      snapshotVersion: targetData.snapshotVersion,
      lastLimboFreeSnapshotVersion: targetData.lastLimboFreeSnapshotVersion,
      resumeToken: targetData.resumeToken,
      expectedCount: targetData.expectedCount
    )
    try backend.sqliteTargetCache.updateTargetData(updated)
  }

  func updateLimboDocument(_ key: DocumentKey) throws {
    try writeSentinel(for: key)
  }

  func markDocumentKeys(_ keys: [DocumentKey]) throws {
    guard !keys.isEmpty else { return }
    let seq = currentSequenceNumber
    try backend.sqliteTargetCache.writeDocumentSentinels(for: keys, sequenceNumber: seq)
  }

  func removeDocumentSentinels(_ keys: [DocumentKey]) throws {
    guard !keys.isEmpty else { return }
    try backend.sqliteTargetCache.removeDocumentSentinels(for: keys)
  }

  private func writeSentinel(for key: DocumentKey) throws {
    try backend.sqliteTargetCache.writeDocumentSentinels(
      for: [key],
      sequenceNumber: currentSequenceNumber
    )
  }

  // MARK: - LruDelegate

  func estimatedByteSize() throws -> Int64 {
    let pageCount = try Int64(backend.sqlite.querySingleString("PRAGMA page_count;") ?? "") ?? 0
    let freelistCount =
      try Int64(backend.sqlite.querySingleString("PRAGMA freelist_count;") ?? "") ?? 0
    let pageSize = try Int64(backend.sqlite.querySingleString("PRAGMA page_size;") ?? "") ?? 4096
    let livePages = max(0, pageCount - freelistCount)
    return livePages * pageSize + backend.sqlite.currentWALByteSize()
  }

  func allTargets() throws -> [TargetData] {
    try backend.targetCache.allTargetData()
  }

  func orphanedDocumentSequenceNumbers() throws -> [(key: DocumentKey, sequenceNumber: Int64)] {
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
    return try backend.sqlite.withPreparedStatement(sql) { stmt in
      var orphans: [(DocumentKey, Int64)] = []
      try backend.sqlite.stepRows(stmt) {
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
    return try backend.sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, enc)
      if try backend.sqlite.stepRow(stmt) {
        return sqlite3_column_int64(stmt, 0)
      }
      return 0
    }
  }

  func removeTargets(upTo sequenceNumber: Int64,
                     activeTargets: Set<Int32>,
                     maxCount: Int) throws
    -> (targetsRemoved: Int, releasedKeys: Set<DocumentKey>) {
    let allTargets = try backend.targetCache.allTargetData()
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
      if td.sequenceNumber > sequenceNumber { break }
      if targetsRemoved >= maxCount { break }
      let matched = try backend.targetCache.matchingKeys(forTargetID: td.targetID)
      releasedKeys.formUnion(matched)
      try backend.targetCache.removeTargetData(td)
      targetsRemoved += 1
    }
    return (targetsRemoved, releasedKeys)
  }

  func removeOrphanedDocuments(upTo sequenceNumber: Int64,
                               pinnedKeys: Set<DocumentKey>,
                               initialOrphans: [(key: DocumentKey, sequenceNumber: Int64)],
                               remainingInitialBudget: Int,
                               releasedKeys: Set<DocumentKey>) throws -> Int {
    var allPinned = pinnedKeys
    if let pins = inMemoryPins {
      allPinned.formUnion(pins.allReferencedKeys)
    }

    var toDelete: [DocumentKey] = []
    var toDeleteSet: Set<DocumentKey> = []

    let eligibleInitialOrphans = initialOrphans
      .filter { $0.sequenceNumber <= sequenceNumber && !allPinned.contains($0.key) }
      .sorted { lhs, rhs in
        if lhs.sequenceNumber != rhs.sequenceNumber {
          return lhs.sequenceNumber < rhs.sequenceNumber
        }
        return lhs.key < rhs.key
      }
    for entry in eligibleInitialOrphans.prefix(max(0, remainingInitialBudget)) {
      if toDeleteSet.insert(entry.key).inserted {
        toDelete.append(entry.key)
      }
    }

    for key in releasedKeys {
      if allPinned.contains(key) || toDeleteSet.contains(key) { continue }
      if try backend.targetCache.containsKey(key) { continue }
      let seq = try sentinelSequenceNumber(for: key)
      if seq <= sequenceNumber, toDeleteSet.insert(key).inserted {
        toDelete.append(key)
      }
    }

    guard !toDelete.isEmpty else { return 0 }

    // Paginate SQLite orphan removal into bounded chunks matching Android
    // `REMOVE_ORPHANED_DOCUMENTS_BATCH_SIZE = 100`.
    var start = 0
    while start < toDelete.count {
      let end = min(start + Self.removeOrphanedDocumentsBatchSize, toDelete.count)
      let batch = Array(toDelete[start ..< end])
      try backend.remoteDocumentCache.removeAll(batch)
      try backend.removeIndexEntriesAcrossAllUsers(for: batch)
      try backend.sqliteTargetCache.removeDocumentSentinels(for: batch)
      start = end
    }
    return toDelete.count
  }

  func didCompleteLruCollection(removedCount: Int) {
    guard removedCount > 0 else { return }
    try? backend.sqlite.execute("PRAGMA incremental_vacuum(256);")
    backend.sqlite.checkpointWAL(truncate: false)
  }
}
