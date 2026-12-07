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
//   C++:     Firestore/core/src/local/memory_persistence.{h,cc}
//   Android: firebase-firestore/.../local/MemoryPersistence.java
//   Web:     packages/firestore/src/local/memory_persistence.ts
// Swift divergence: coordinates in-memory caches, shared global batch-ID allocation, eager GC
// transaction-commit eviction, and LRU GC over document sentinels behind `PersistenceBackend`.

import Foundation

final class MemoryPersistence: PersistenceBackend {
  let eagerGC: Bool
  private let memoryRemoteCache = MemoryRemoteDocumentCache()
  private let memoryTargetCache: MemoryTargetCache
  private let memoryBundleCache = MemoryBundleCache()
  private let eagerGCState = MemoryEagerGCState()
  private let batchIDCounter = GlobalBatchIDCounter()
  var remoteDocumentCache: any RemoteDocumentCache { memoryRemoteCache }
  var targetCache: any TargetCache { memoryTargetCache }
  var bundleCache: any BundleCache { memoryBundleCache }
  private var queues: [RawUTF8Key: MemoryMutationQueue] = [:]
  private var overlays: [RawUTF8Key: MemoryDocumentOverlayCache] = [:]
  private var indexes: [FieldIndex] = []
  private var documentSequenceNumbers: [DocumentKey: Int64] = [:]
  private var transactionDepth: Int = 0

  init(eagerGC: Bool) {
    self.eagerGC = eagerGC
    memoryTargetCache = MemoryTargetCache(eagerGCState: eagerGC ? eagerGCState : nil)
  }

  func mutationQueue(for user: User) -> any MutationQueue {
    let key = RawUTF8Key(user.uid ?? "")
    if let q = queues[key] { return q }
    let counter = batchIDCounter
    let q = MemoryMutationQueue {
      counter.allocate()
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
    _ = label
    transactionDepth += 1
    do {
      let result = try block()
      transactionDepth -= 1
      if transactionDepth == 0, eagerGC, !eagerGCState.orphanedCandidates.isEmpty {
        try collectCommittedEagerOrphans()
      }
      return result
    } catch {
      transactionDepth -= 1
      if transactionDepth == 0 {
        eagerGCState.orphanedCandidates.removeAll(keepingCapacity: false)
      }
      throw error
    }
  }

  func runReadTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    _ = label
    return try block()
  }

  private func collectCommittedEagerOrphans() throws {
    let candidates = eagerGCState.orphanedCandidates
    eagerGCState.orphanedCandidates.removeAll(keepingCapacity: false)
    guard !candidates.isEmpty else { return }
    let pinned = try allPendingMutationKeys()
    var toRemove: [DocumentKey] = []
    for key in candidates {
      if pinned.contains(key) { continue }
      if try memoryTargetCache.containsKey(key) { continue }
      toRemove.append(key)
    }
    if !toRemove.isEmpty {
      try memoryRemoteCache.removeAll(toRemove)
      for key in toRemove {
        documentSequenceNumbers.removeValue(forKey: key)
      }
    }
  }

  func addFieldIndex(_ index: FieldIndex) throws {
    let exists = indexes.contains {
      FirestoreCompare.utf8Equal($0.collectionGroup, index.collectionGroup)
        && $0.segments == index.segments
    }
    if !exists {
      indexes.append(index)
    }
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

  func createTargetIndexes(for target: Target) throws {
    guard let index = TargetIndexMatcher.buildTargetIndex(for: target) else { return }
    try addFieldIndex(index)
  }

  func fieldIndexes(for collectionGroup: String) throws -> [FieldIndex] {
    indexes.filter { FirestoreCompare.utf8Equal($0.collectionGroup, collectionGroup) }
  }

  func updateIndexEntries(for docs: [MutableDocument], user: User) throws {}

  func indexType(for target: Target, user: User) throws -> IndexType { .none }

  func indexOffset(for target: Target, user: User) throws -> IndexOffset? { nil }

  func documentsMatchingIndex(for target: Target, user: User) throws -> [DocumentKey]? { nil }

  func backfillIndexes(for user: User, maxDocuments: Int) throws -> Int {
    _ = user
    _ = maxDocuments
    return 0
  }

  func touchDocumentKeys(_ keys: [DocumentKey]) throws {
    guard !eagerGC, !keys.isEmpty else { return }
    let seq = try memoryTargetCache.nextSequenceNumber()
    for key in keys {
      documentSequenceNumbers[key] = seq
    }
  }

  func removeDocumentSentinels(for keys: [DocumentKey]) throws {
    for key in keys {
      documentSequenceNumbers.removeValue(forKey: key)
    }
  }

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
    guard params.isEnabled else { return 0 }
    guard params.percentileToCollect > 0, params.maximumSequenceNumbersToCollect > 0 else {
      return 0
    }
    let all = try remoteDocumentCache.allKeys()
    let allTargets = try targetCache.allTargetData()
    let estimatedBytes = memoryRemoteCache.estimatedByteSize() + Int64(allTargets.count * 128)
    if params.minBytesThreshold > 0, estimatedBytes < params.minBytesThreshold {
      return 0
    }

    var initialOrphans: [(key: DocumentKey, sequenceNumber: Int64)] = []
    for key in all {
      if try !memoryTargetCache.containsKey(key) {
        initialOrphans.append((key, documentSequenceNumbers[key] ?? 0))
      }
    }

    let totalPopulation = allTargets.count + initialOrphans.count
    guard totalPopulation > 0 else { return 0 }

    let desiredCount = max(1, (totalPopulation * params.percentileToCollect) / 100)
    let sequenceNumbersToCollect = min(params.maximumSequenceNumbersToCollect, desiredCount)
    guard sequenceNumbersToCollect > 0 else { return 0 }

    var buffer = RollingSequenceNumberBuffer(maxElements: sequenceNumbersToCollect)
    for td in allTargets {
      buffer.add(td.sequenceNumber)
    }
    for orphan in initialOrphans {
      buffer.add(orphan.sequenceNumber)
    }
    guard let upperBoundSeq = buffer.maxValue else { return 0 }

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
      try releasedKeys.formUnion(memoryTargetCache.matchingKeys(forTargetID: td.targetID))
      try memoryTargetCache.removeTargetData(td)
      targetsRemoved += 1
    }

    let allPinned = try pinnedKeys.union(allPendingMutationKeys())
    var toRemove: [DocumentKey] = []
    var toRemoveSet: Set<DocumentKey> = []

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
      if toRemoveSet.insert(entry.key).inserted {
        toRemove.append(entry.key)
      }
    }

    for key in releasedKeys {
      if allPinned.contains(key) || toRemoveSet.contains(key) { continue }
      if try memoryTargetCache.containsKey(key) { continue }
      let seq = documentSequenceNumbers[key] ?? 0
      if seq <= upperBoundSeq, toRemoveSet.insert(key).inserted {
        toRemove.append(key)
      }
    }

    if !toRemove.isEmpty {
      try remoteDocumentCache.removeAll(toRemove)
      for key in toRemove {
        documentSequenceNumbers.removeValue(forKey: key)
      }
    }
    return toRemove.count
  }

  func close() {
    queues.removeAll(keepingCapacity: false)
    overlays.removeAll(keepingCapacity: false)
    indexes.removeAll(keepingCapacity: false)
    documentSequenceNumbers.removeAll(keepingCapacity: false)
    eagerGCState.orphanedCandidates.removeAll(keepingCapacity: false)
    memoryRemoteCache.clear()
    memoryTargetCache.clear()
    memoryBundleCache.clear()
  }
}
