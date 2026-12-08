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

final class MemoryTargetCache: TargetCache {
  private var targetsByTarget: [ExactTargetKey: TargetData] = [:]
  private var targetsByID: [Int32: TargetData] = [:]
  private var keysByTarget: [Int32: Set<DocumentKey>] = [:]
  private var targetsByKey: [DocumentKey: Set<Int32>] = [:]
  private var highestTargetID: Int32 = 0
  private var highestSeq: Int64 = 0
  private var lastSnapshotVer: SnapshotVersion = .zero
  weak var referenceDelegate: (any ReferenceDelegate)?

  init() {}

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
      try referenceDelegate?.addReference(k)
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
      try referenceDelegate?.removeReference(k)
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

  func clear() {
    targetsByTarget.removeAll(keepingCapacity: false)
    targetsByID.removeAll(keepingCapacity: false)
    keysByTarget.removeAll(keepingCapacity: false)
    targetsByKey.removeAll(keepingCapacity: false)
  }
}
