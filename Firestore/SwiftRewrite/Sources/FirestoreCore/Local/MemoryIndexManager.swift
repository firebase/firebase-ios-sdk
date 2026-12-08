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
//   C++:     Firestore/core/src/local/memory_index_manager.{h,cc}
//   Android: firebase-firestore/.../local/MemoryIndexManager.java
//   Web:     packages/firestore/src/local/memory_index_manager.ts

import Foundation

/// In-memory `IndexManager` implementation matching Android `MemoryIndexManager.java`
/// (retains configured definitions for API parity while always returning `.none` so queries run
/// directly over in-memory document maps).
final class MemoryIndexManager: IndexManager {
  private var indexes: [FieldIndex] = []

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
    for subTarget in target.subTargets() {
      guard let index = TargetIndexMatcher.buildTargetIndex(for: subTarget) else { continue }
      try addFieldIndex(index)
    }
  }

  func fieldIndexes(for collectionGroup: String) throws -> [FieldIndex] {
    indexes.filter { FirestoreCompare.utf8Equal($0.collectionGroup, collectionGroup) }
  }

  func configuredCollectionGroups() throws -> [String] {
    []
  }

  func groupBackfillState(for collectionGroup: String) throws -> IndexGroupBackfillState? {
    _ = collectionGroup
    return nil
  }

  func updateIndexState(for indexID: Int32, offset: IndexOffset) throws {
    _ = indexID
    _ = offset
  }

  func updateIndexEntries(for docs: [MutableDocument]) throws {
    _ = docs
  }

  func removeIndexEntries(for keys: [DocumentKey]) throws {
    _ = keys
  }

  func indexType(for target: Target) throws -> IndexType {
    _ = target
    return .none
  }

  func indexOffset(for target: Target) throws -> IndexOffset? {
    _ = target
    return nil
  }

  func documentsMatchingIndex(for target: Target) throws -> [DocumentKey]? {
    _ = target
    return nil
  }

  func clear() {
    indexes.removeAll(keepingCapacity: false)
  }
}
