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

import Foundation

/// In-memory `Persistence` coordinating caches, shared global batch-ID allocation, and either
/// eager or LRU reference delegation (mirrors `MemoryPersistence.java`).
final class MemoryPersistence: Persistence {
  let eagerGC: Bool
  let memoryRemoteCache = MemoryRemoteDocumentCache()
  private let memoryTargetCache = MemoryTargetCache()
  private let memoryBundleCache = MemoryBundleCache()
  private let memoryGlobalsCache = MemoryGlobalsCache()
  private let memoryIndexManager = MemoryIndexManager()
  private let batchIDCounter = GlobalBatchIDCounter()

  private var eagerDelegate: MemoryEagerReferenceDelegate?
  private var lruDelegate: MemoryLruReferenceDelegate?
  private var queues: [RawUTF8Key: MemoryMutationQueue] = [:]
  private var overlays: [RawUTF8Key: MemoryDocumentOverlayCache] = [:]
  private var transactionDepth: Int = 0

  var remoteDocumentCache: any RemoteDocumentCache { memoryRemoteCache }
  var targetCache: any TargetCache { memoryTargetCache }
  var bundleCache: any BundleCache { memoryBundleCache }
  var globalsCache: any GlobalsCache { memoryGlobalsCache }
  var referenceDelegate: any ReferenceDelegate {
    if let eagerDelegate { return eagerDelegate }
    return lruDelegate!
  }

  init(eagerGC: Bool) {
    self.eagerGC = eagerGC
    if eagerGC {
      let delegate = MemoryEagerReferenceDelegate(persistence: self)
      eagerDelegate = delegate
      memoryTargetCache.referenceDelegate = delegate
    } else {
      let delegate = MemoryLruReferenceDelegate(persistence: self)
      lruDelegate = delegate
      memoryTargetCache.referenceDelegate = delegate
    }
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

  func indexManager(for user: User) -> any IndexManager {
    _ = user
    return memoryIndexManager
  }

  func runTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    _ = label
    let isOutermost = (transactionDepth == 0)
    transactionDepth += 1
    if isOutermost {
      referenceDelegate.onTransactionStarted()
    }
    do {
      let result = try block()
      if isOutermost {
        try referenceDelegate.onTransactionCommitted()
      }
      transactionDepth -= 1
      return result
    } catch {
      transactionDepth -= 1
      if isOutermost {
        referenceDelegate.onTransactionRolledBack()
      }
      throw error
    }
  }

  func runReadTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    _ = label
    return try block()
  }

  func allPendingMutationKeys() throws -> Set<DocumentKey> {
    var out: Set<DocumentKey> = []
    for q in queues.values {
      out.formUnion(q.pendingDocumentKeys())
    }
    return out
  }

  func close() {
    queues.removeAll(keepingCapacity: false)
    overlays.removeAll(keepingCapacity: false)
    memoryIndexManager.clear()
    lruDelegate?.clear()
    eagerDelegate?.onTransactionRolledBack()
    memoryRemoteCache.clear()
    memoryTargetCache.clear()
    memoryBundleCache.clear()
    memoryGlobalsCache.clear()
  }
}
