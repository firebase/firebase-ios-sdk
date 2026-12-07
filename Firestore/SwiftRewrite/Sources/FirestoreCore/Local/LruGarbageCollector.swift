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
//   C++:     Firestore/core/src/local/lru_garbage_collector.{h,cc}
//   Android: firebase-firestore/.../local/LruGarbageCollector.java
//   Web:     packages/firestore/src/local/lru_garbage_collector_impl.ts
// Swift divergence: coordinates both eager in-memory orphan eviction and sequence-number-based
// LRU target/document pruning via `PersistenceBackend`.

import Foundation

/// Configuration parameters for LRU garbage collection (mirrors `LruParams` in C++/Android).
public struct LruParams: Sendable, Equatable {
  /// Default persistent cache threshold (100 MiB, matching shipping Firestore SDKs).
  public static let defaultCacheSizeBytes: Int64 = 100 * 1024 * 1024

  /// Sentinel cache size disabling LRU garbage collection (`FirestoreCacheSizeUnlimited == -1`).
  public static let cacheSizeUnlimited: Int64 = -1

  /// Parameters with LRU garbage collection disabled.
  public static let disabled = LruParams(minBytesThreshold: cacheSizeUnlimited)

  /// Minimum cache size in bytes before LRU collection triggers; negative values disable GC.
  public let minBytesThreshold: Int64
  /// Percentage of cached sequence numbers eligible for eviction per GC run (default 10%).
  public let percentileToCollect: Int
  /// Hard cap on the number of sequence numbers collected per GC run (default 1,000).
  public let maximumSequenceNumbersToCollect: Int

  /// Creates LRU garbage collection parameters.
  public init(minBytesThreshold: Int64 = LruParams.defaultCacheSizeBytes,
              percentileToCollect: Int = 10,
              maximumSequenceNumbersToCollect: Int = 1000) {
    self.minBytesThreshold = minBytesThreshold
    self.percentileToCollect = max(0, min(100, percentileToCollect))
    self.maximumSequenceNumbersToCollect = max(0, maximumSequenceNumbersToCollect)
  }

  /// Returns `true` when LRU garbage collection is enabled (`minBytesThreshold >= 0`).
  public var isEnabled: Bool {
    minBytesThreshold >= 0
  }
}

/// Rolling max-heap tracking the `maxElements` smallest sequence numbers observed across all
/// cached targets and orphaned documents (mirrors `RollingSequenceNumberBuffer` in
/// `lru_garbage_collector.cc:57-90`).
struct RollingSequenceNumberBuffer {
  private var heap: [Int64] = []
  private let maxElements: Int

  init(maxElements: Int) {
    self.maxElements = max(0, maxElements)
    if self.maxElements > 0 {
      heap.reserveCapacity(self.maxElements)
    }
  }

  mutating func add(_ sequenceNumber: Int64) {
    guard maxElements > 0 else { return }
    if heap.count < maxElements {
      heap.append(sequenceNumber)
      siftUp(heap.count - 1)
    } else if let highest = heap.first, sequenceNumber < highest {
      heap[0] = sequenceNumber
      siftDown(0)
    }
  }

  var maxValue: Int64? {
    heap.first
  }

  private mutating func siftUp(_ startIdx: Int) {
    var child = startIdx
    while child > 0 {
      let parent = (child - 1) >> 1
      if heap[child] > heap[parent] {
        heap.swapAt(child, parent)
        child = parent
      } else {
        break
      }
    }
  }

  private mutating func siftDown(_ startIdx: Int) {
    var parent = startIdx
    let count = heap.count
    while true {
      let left = (parent << 1) + 1
      if left >= count { break }
      let right = left + 1
      var largest = left
      if right < count, heap[right] > heap[left] {
        largest = right
      }
      if heap[largest] > heap[parent] {
        heap.swapAt(parent, largest)
        parent = largest
      } else {
        break
      }
    }
  }
}

/// Coordinates LRU and eager orphan garbage collection for `LocalStore`.
final class LruGarbageCollector {
  private let backend: any PersistenceBackend

  init(backend: any PersistenceBackend) {
    self.backend = backend
  }

  /// Evicts the least-recently-used inactive targets and orphaned documents when cache size
  /// exceeds `targetByteSize`, returning `0` immediately when `targetByteSize < 0` (unlimited).
  func collect(targetByteSize: Int64,
               activeTargets: Set<Int32>,
               pinnedDocumentKeys: Set<DocumentKey> = [],
               mutationQueue: any MutationQueue) throws -> Int {
    guard targetByteSize >= 0 else { return 0 }
    return try collect(
      params: LruParams(minBytesThreshold: targetByteSize),
      activeTargets: activeTargets,
      pinnedDocumentKeys: pinnedDocumentKeys,
      mutationQueue: mutationQueue
    )
  }

  /// Runs LRU garbage collection using `params`, preserving active targets, active view/limbo
  /// pins (`pinnedDocumentKeys`), and all users' pending mutation base documents.
  func collect(params: LruParams,
               activeTargets: Set<Int32>,
               pinnedDocumentKeys: Set<DocumentKey> = [],
               mutationQueue: any MutationQueue) throws -> Int {
    guard params.isEnabled else { return 0 }
    guard params.percentileToCollect > 0, params.maximumSequenceNumbersToCollect > 0 else {
      return 0
    }
    var pinned = pinnedDocumentKeys
    try pinned.formUnion(backend.allPendingMutationKeys())
    let currentBatches = try mutationQueue.allMutationBatches()
    for b in currentBatches {
      pinned.formUnion(b.keys)
    }
    return try backend.triggerLruGC(
      params: params,
      activeTargets: activeTargets,
      pinnedKeys: pinned
    )
  }

  /// Eagerly evicts candidate documents that are neither pinned by any user's pending mutations
  /// nor referenced by any cached target.
  func collectEagerOrphans(candidates: Set<DocumentKey>,
                           mutationQueue: any MutationQueue) throws {
    guard !candidates.isEmpty else { return }
    var pinned = try backend.allPendingMutationKeys()
    let pendingBatches = try mutationQueue.allMutationBatches()
    for b in pendingBatches {
      pinned.formUnion(b.keys)
    }
    var toRemove: [DocumentKey] = []
    for k in candidates {
      if pinned.contains(k) { continue }
      if try backend.targetCache.containsKey(k) { continue }
      toRemove.append(k)
    }
    if !toRemove.isEmpty {
      try backend.remoteDocumentCache.removeAll(toRemove)
    }
  }
}
