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
    self.percentileToCollect = max(1, min(100, percentileToCollect))
    self.maximumSequenceNumbersToCollect = max(1, maximumSequenceNumbersToCollect)
  }

  /// Returns `true` when LRU garbage collection is enabled (`minBytesThreshold >= 0`).
  public var isEnabled: Bool {
    minBytesThreshold >= 0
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
               mutationQueue: any MutationQueue) throws -> Int {
    guard targetByteSize >= 0 else { return 0 }
    return try collect(
      params: LruParams(minBytesThreshold: targetByteSize),
      activeTargets: activeTargets,
      mutationQueue: mutationQueue
    )
  }

  /// Runs LRU garbage collection using `params`, preserving active targets and all users'
  /// pending mutation base documents.
  func collect(params: LruParams,
               activeTargets: Set<Int32>,
               mutationQueue: any MutationQueue) throws -> Int {
    guard params.isEnabled else { return 0 }
    var pinned = try backend.allPendingMutationKeys()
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
