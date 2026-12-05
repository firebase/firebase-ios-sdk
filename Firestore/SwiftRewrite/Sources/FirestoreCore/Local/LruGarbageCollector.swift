// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/lru_garbage_collector.{h,cc}
//   Android: firebase-firestore/.../local/LruGarbageCollector.java
//   Web:     packages/firestore/src/local/lru_garbage_collector_impl.ts
// Swift divergence: coordinates both eager in-memory orphan eviction and threshold-gated SQLite
// LRU target/document pruning via `PersistenceBackend`.

import Foundation

/// Coordinates LRU and eager orphan garbage collection for `LocalStore`.
final class LruGarbageCollector {
  private let backend: any PersistenceBackend

  init(backend: any PersistenceBackend) {
    self.backend = backend
  }

  /// Evicts unreferenced cached targets and orphaned documents when cache size exceeds `targetByteSize`.
  func collect(
    targetByteSize: Int64,
    activeTargets: Set<Int32>,
    mutationQueue: any MutationQueue
  ) throws -> Int {
    let pendingBatches = try mutationQueue.allMutationBatches()
    var pinned: Set<DocumentKey> = []
    for b in pendingBatches { pinned.formUnion(b.keys) }
    return try backend.triggerLruGC(
      targetByteSize: targetByteSize,
      activeTargets: activeTargets,
      pinnedKeys: pinned
    )
  }

  /// Eagerly evicts candidate documents that are neither pinned by pending mutations nor
  /// referenced by any cached target.
  func collectEagerOrphans(
    candidates: Set<DocumentKey>,
    mutationQueue: any MutationQueue
  ) throws {
    guard !candidates.isEmpty else { return }
    let pendingBatches = try mutationQueue.allMutationBatches()
    var pinned: Set<DocumentKey> = []
    for b in pendingBatches { pinned.formUnion(b.keys) }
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
