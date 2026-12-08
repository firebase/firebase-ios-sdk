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

import Foundation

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

final class GlobalBatchIDCounter {
  private var next: Int32 = 1

  func allocate() -> Int32 {
    let id = next
    next += 1
    return id
  }
}
