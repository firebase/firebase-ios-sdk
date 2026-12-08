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

/// In-memory persistence backend mirroring Android `MemoryPersistence` / `Memory*Cache`.
final class MemoryRemoteDocumentCache: RemoteDocumentCache {
  private var docs: [DocumentKey: MutableDocument] = [:]

  func add(_ doc: MutableDocument, readTime: SnapshotVersion) throws {
    var stored = doc
    stored.readTime = readTime
    docs[doc.key] = stored
  }

  func removeAll(_ keys: [DocumentKey]) throws {
    for k in keys {
      docs.removeValue(forKey: k)
    }
  }

  func get(_ key: DocumentKey) throws -> MutableDocument {
    docs[key] ?? MutableDocument(key: key, state: .invalid)
  }

  func getAll(_ keys: [DocumentKey]) throws -> [DocumentKey: MutableDocument] {
    var out: [DocumentKey: MutableDocument] = [:]
    for k in keys {
      out[k] = docs[k] ?? MutableDocument(key: k, state: .invalid)
    }
    return out
  }

  func getDocumentsInCollection(_ path: ResourcePath,
                                sinceReadTime: SnapshotVersion) throws
    -> [DocumentKey: MutableDocument] {
    var out: [DocumentKey: MutableDocument] = [:]
    for (k, d) in docs
      where k.collectionPath == path && (sinceReadTime == .zero || d.readTime > sinceReadTime) {
      out[k] = d
    }
    return out
  }

  func getDocumentsInCollectionGroup(_ collectionGroup: String,
                                     sinceReadTime: SnapshotVersion) throws
    -> [DocumentKey: MutableDocument] {
    var out: [DocumentKey: MutableDocument] = [:]
    for (k, d) in docs
      where FirestoreCompare.utf8Equal(k.collectionGroup, collectionGroup)
      && (sinceReadTime == .zero || d.readTime > sinceReadTime) {
      out[k] = d
    }
    return out
  }

  func getDocumentsMatchingQuery(_ query: Query,
                                 offset: IndexOffset,
                                 context: QueryContext?) throws
    -> [DocumentKey: MutableDocument] {
    var out: [DocumentKey: MutableDocument] = [:]
    let isFullScan = (offset == .none)
    let matchesScope: (DocumentKey) -> Bool
    if let cg = query.collectionGroup {
      matchesScope = { FirestoreCompare.utf8Equal($0.collectionGroup, cg) }
    } else {
      let path = query.path
      matchesScope = { $0.collectionPath == path }
    }
    for (k, d) in docs where matchesScope(k) {
      if isFullScan
        || d.readTime > offset.readTime
        || (d.readTime == offset.readTime && k > offset.documentKey) {
        context?.incrementDocumentReadCount()
        out[k] = d
      }
    }
    return out
  }

  func allKeys() throws -> [DocumentKey] {
    Array(docs.keys)
  }

  func clear() {
    docs.removeAll(keepingCapacity: false)
  }

  func estimatedByteSize() -> Int64 {
    var total: Int64 = 0
    for (k, doc) in docs {
      total += 128 + Int64(k.canonicalString.utf8.count)
      if doc.isFoundDocument {
        total += Self.estimateObjectBytes(doc.data.fields)
      }
    }
    return total
  }

  private static func estimateObjectBytes(_ fields: [RawUTF8Key: FirestoreValue]) -> Int64 {
    var sum: Int64 = 32
    for (k, v) in fields {
      sum += 32 + Int64(k.rawValue.utf8.count) + estimateValueBytes(v)
    }
    return sum
  }

  private static func estimateValueBytes(_ value: FirestoreValue) -> Int64 {
    switch value {
    case .null, .boolean: return 8
    case .integer, .double: return 16
    case .timestamp, .geoPoint: return 24
    case let .serverTimestamp(_, prev):
      return 32 + (prev.map(estimateValueBytes) ?? 0)
    case let .string(s): return 24 + Int64(s.utf8.count)
    case let .bytes(d): return 24 + Int64(d.count)
    case let .reference(r): return 32 + Int64(r.key.canonicalString.utf8.count)
    case let .vector(v): return 24 + Int64(v.values.count * 8)
    case let .array(arr):
      return arr.reduce(24) { $0 + estimateValueBytes($1) }
    case let .map(m):
      return estimateObjectBytes(m)
    }
  }
}
