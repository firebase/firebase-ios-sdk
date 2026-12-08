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
        if byBatch[existing.largestBatchID]?.isEmpty == true {
          byBatch.removeValue(forKey: existing.largestBatchID)
        }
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
