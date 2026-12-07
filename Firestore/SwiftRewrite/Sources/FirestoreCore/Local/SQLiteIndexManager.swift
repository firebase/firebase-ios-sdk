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
//   C++:     Firestore/core/src/local/leveldb_index_manager.{h,cc}
//   Android: firebase-firestore/.../local/SQLiteIndexManager.java
//   Web:     packages/firestore/src/local/indexeddb_index_manager.ts
// Swift divergence: serializes `FieldIndex` configurations as protobuf bytes via `LocalSerializer`,
// tracks per-(index_id, uid) backfill offsets in `index_state`, and evaluates ordered directional
// byte-prefix ranges with SQL `LIMIT` pushdown over `index_entries`.

import Foundation
import SQLite3

/// SQLite composite index manager (`index_configuration`, `index_state`, `index_entries`).
final class SQLiteIndexManager {
  private struct FieldIndexConfigKey: Hashable {
    let group: RawUTF8Key
    let segments: [FieldIndexSegment]
  }

  struct BackfilledIndexMatch {
    let index: FieldIndex
    let type: IndexType
    let offset: IndexOffset
  }

  let sqlite: SQLitePersistence
  let localSerializer: LocalSerializer
  private var cachedRollbackGen: Int = -1
  private var hasAnyIndexesCache: Bool?
  private var indexesByGroupCache: [RawUTF8Key: [FieldIndex]] = [:]
  private var nextIndexSequenceNumber: Int64?
  private var indexAutoCreationEnabled: Bool = false

  init(sqlite: SQLitePersistence, localSerializer: LocalSerializer) {
    self.sqlite = sqlite
    self.localSerializer = localSerializer
    cachedRollbackGen = sqlite.rollbackGeneration
  }

  func setIndexAutoCreationEnabled(_ enabled: Bool) {
    indexAutoCreationEnabled = enabled
  }

  func clearInMemoryCaches() {
    hasAnyIndexesCache = nil
    indexesByGroupCache.removeAll(keepingCapacity: false)
    nextIndexSequenceNumber = nil
  }

  private func syncCacheWithRollbackGeneration() {
    if cachedRollbackGen != sqlite.rollbackGeneration {
      cachedRollbackGen = sqlite.rollbackGeneration
      hasAnyIndexesCache = nil
      indexesByGroupCache.removeAll()
      nextIndexSequenceNumber = nil
    }
  }

  private func requireOpenDB(sql: String) throws {
    guard sqlite.rawDB != nil else {
      throw SQLiteError.prepareFailed(code: SQLITE_MISUSE, message: "Database closed", sql: sql)
    }
  }

  private func allocateIndexSequenceNumber() throws -> Int64 {
    syncCacheWithRollbackGeneration()
    if let next = nextIndexSequenceNumber {
      nextIndexSequenceNumber = next + 1
      return next
    }
    let sql = "SELECT COALESCE(MAX(sequence_number), 0) + 1 FROM index_state;"
    let next: Int64 = try sqlite.withPreparedStatement(sql) { stmt in
      if try sqlite.stepRow(stmt) {
        return sqlite3_column_int64(stmt, 0)
      }
      return 1
    }
    nextIndexSequenceNumber = next + 1
    return next
  }

  private func hasAnyIndexes() throws -> Bool {
    syncCacheWithRollbackGeneration()
    if let cached = hasAnyIndexesCache {
      return cached
    }
    guard sqlite.rawDB != nil else { return false }
    let sql = "SELECT 1 FROM index_configuration WHERE collection_group >= '' LIMIT 1;"
    let exists = try sqlite.withPreparedStatement(sql) { stmt in
      try sqlite.stepRow(stmt)
    }
    hasAnyIndexesCache = exists
    return exists
  }

  func addFieldIndex(_ index: FieldIndex) throws {
    try requireOpenDB(sql: "INSERT INTO index_configuration")
    let existing = try fieldIndexes(for: index.collectionGroup)
    if existing.contains(where: { $0.segments == index.segments }) {
      return
    }
    let blob = localSerializer.encodeFieldIndex(index)
    let sql = "INSERT INTO index_configuration (collection_group, index_proto) VALUES (?1, ?2);"
    try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, index.collectionGroup)
      try SQLitePersistence.withStaticBlob(stmt, index: 2, blob) {
        try sqlite.stepDone(stmt)
      }
    }
    syncCacheWithRollbackGeneration()
    hasAnyIndexesCache = true
    indexesByGroupCache.removeValue(forKey: RawUTF8Key(index.collectionGroup))
  }

  func createTargetIndexes(for target: Target) throws {
    guard let index = TargetIndexMatcher.buildTargetIndex(for: target) else { return }
    try addFieldIndex(index)
  }

  func deleteAllFieldIndexes() throws {
    try requireOpenDB(sql: "DELETE FROM index_configuration;")
    try sqlite.runTransaction("deleteAllFieldIndexes") {
      try sqlite.execute("DELETE FROM index_entries;")
      try sqlite.execute("DELETE FROM index_state;")
      try sqlite.execute("DELETE FROM index_configuration;")
    }
    syncCacheWithRollbackGeneration()
    hasAnyIndexesCache = false
    indexesByGroupCache.removeAll(keepingCapacity: false)
  }

  func configureFieldIndexes(_ indexes: [FieldIndex]) throws {
    try requireOpenDB(sql: "configureFieldIndexes")
    // Deduplicate incoming configurations using raw UTF-8 collection group keys so NFD and NFC
    // collection groups with identical segments remain distinct.
    var seenByGroup: [RawUTF8Key: [[FieldIndexSegment]]] = [:]
    var deduplicated: [FieldIndex] = []
    deduplicated.reserveCapacity(indexes.count)
    for index in indexes {
      let groupKey = RawUTF8Key(index.collectionGroup)
      if seenByGroup[groupKey]?.contains(index.segments) == true {
        continue
      }
      seenByGroup[groupKey, default: []].append(index.segments)
      deduplicated.append(index)
    }

    try sqlite.runTransaction("configureFieldIndexes") {
      let existingRows = try loadAllIndexConfigurations()
      var existingByKey: [FieldIndexConfigKey: [Int32]] = [:]
      for existing in existingRows {
        let key = FieldIndexConfigKey(
          group: RawUTF8Key(existing.collectionGroup),
          segments: existing.segments
        )
        existingByKey[key, default: []].append(existing.indexID)
      }

      var desiredKeys: Set<FieldIndexConfigKey> = []
      desiredKeys.reserveCapacity(deduplicated.count)
      var toInsert: [FieldIndex] = []
      for index in deduplicated {
        let key = FieldIndexConfigKey(
          group: RawUTF8Key(index.collectionGroup),
          segments: index.segments
        )
        desiredKeys.insert(key)
        if existingByKey[key] == nil {
          toInsert.append(index)
        }
      }

      var toDeleteIDs: [Int32] = []
      for (key, ids) in existingByKey {
        if !desiredKeys.contains(key) {
          toDeleteIDs.append(contentsOf: ids)
        } else if ids.count > 1 {
          toDeleteIDs.append(contentsOf: ids.dropFirst())
        }
      }

      if !toDeleteIDs.isEmpty {
        try deleteFieldIndexes(ids: toDeleteIDs)
      }

      if !toInsert.isEmpty {
        let insertSQL =
          "INSERT INTO index_configuration (collection_group, index_proto) VALUES (?1, ?2);"
        try sqlite.withPreparedStatement(insertSQL) { stmt in
          for index in toInsert {
            let blob = localSerializer.encodeFieldIndex(index)
            try SQLitePersistence.bindUTF8(stmt, index: 1, index.collectionGroup)
            try SQLitePersistence.withStaticBlob(stmt, index: 2, blob) {
              try sqlite.stepDone(stmt)
            }
            sqlite3_reset(stmt)
          }
        }
      }
    }
    syncCacheWithRollbackGeneration()
    hasAnyIndexesCache = !deduplicated.isEmpty
    indexesByGroupCache.removeAll(keepingCapacity: false)
  }

  private func loadAllIndexConfigurations() throws -> [FieldIndex] {
    let sql = "SELECT index_id, index_proto FROM index_configuration;"
    return try sqlite.withPreparedStatement(sql) { stmt in
      var out: [FieldIndex] = []
      try sqlite.stepRows(stmt) {
        let id = sqlite3_column_int(stmt, 0)
        if let blob = try SQLitePersistence.columnBlob(stmt, index: 1), !blob.isEmpty {
          try out.append(localSerializer.decodeFieldIndex(blob, indexID: id))
        }
      }
      return out
    }
  }

  private func deleteFieldIndexes(ids: [Int32]) throws {
    let tables = ["index_entries", "index_state", "index_configuration"]
    for table in tables {
      let sql = "DELETE FROM \(table) WHERE index_id = ?1;"
      try sqlite.withPreparedStatement(sql) { stmt in
        for id in ids {
          try SQLitePersistence.bindInt(stmt, index: 1, id)
          try sqlite.stepDone(stmt)
          sqlite3_reset(stmt)
        }
      }
    }
  }

  func fieldIndexes(for collectionGroup: String) throws -> [FieldIndex] {
    guard sqlite.rawDB != nil else { return [] }
    guard try hasAnyIndexes() else { return [] }
    let cacheKey = RawUTF8Key(collectionGroup)
    if let cached = indexesByGroupCache[cacheKey] {
      return cached
    }
    let sql = "SELECT index_id, index_proto FROM index_configuration WHERE collection_group = ?1;"
    let out: [FieldIndex] = try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, collectionGroup)
      var result: [FieldIndex] = []
      try sqlite.stepRows(stmt) {
        let id = sqlite3_column_int(stmt, 0)
        if let blob = try SQLitePersistence.columnBlob(stmt, index: 1), !blob.isEmpty {
          try result.append(localSerializer.decodeFieldIndex(blob, indexID: id))
        }
      }
      return result
    }
    indexesByGroupCache[cacheKey] = out
    return out
  }

  func configuredCollectionGroups() throws -> [String] {
    guard sqlite.rawDB != nil, try hasAnyIndexes() else { return [] }
    let sql =
      "SELECT DISTINCT collection_group FROM index_configuration WHERE collection_group >= '';"
    return try sqlite.withPreparedStatement(sql) { stmt in
      var groups: [String] = []
      try sqlite.stepRows(stmt) {
        if let grp = try SQLitePersistence.columnUTF8(stmt, index: 0) {
          groups.append(grp)
        }
      }
      return groups
    }
  }

  /// Returns the earliest backfill offset, whether every configured index in `collectionGroup`
  /// already has an `index_state` row for `user`, and the lowest `sequence_number` across those
  /// indexes (used for round-robin group scheduling).
  func groupBackfillState(for collectionGroup: String,
                          user: User) throws -> (
    indexes: [FieldIndex],
    offset: IndexOffset,
    allHaveState: Bool,
    minSequenceNumber: Int64
  )? {
    let indexes = try fieldIndexes(for: collectionGroup)
    guard !indexes.isEmpty else { return nil }
    let uid = user.uid ?? ""
    var minOffset: IndexOffset?
    var minBatchID: Int32?
    var minSeq = Int64.max

    for idx in indexes {
      guard let state = try readIndexStateWithSequence(indexID: idx.indexID, uid: uid) else {
        return (indexes, .none, false, 0)
      }
      minSeq = min(minSeq, state.sequenceNumber)
      if let currentMin = minOffset {
        if Self.encodedOffsetPrecedes(state.offset, currentMin) {
          minOffset = state.offset
        }
      } else {
        minOffset = state.offset
      }
      if let curBatch = minBatchID {
        minBatchID = min(curBatch, state.offset.largestBatchID)
      } else {
        minBatchID = state.offset.largestBatchID
      }
    }
    let resolvedMin = minOffset ?? .none
    let combined = IndexOffset(
      readTime: resolvedMin.readTime,
      documentKey: resolvedMin.documentKey,
      largestBatchID: minBatchID ?? -1
    )
    return (indexes, combined, true, minSeq == Int64.max ? 0 : minSeq)
  }

  private static func encodedOffsetPrecedes(_ lhs: IndexOffset, _ rhs: IndexOffset) -> Bool {
    if lhs.readTime != rhs.readTime {
      return lhs.readTime < rhs.readTime
    }
    return FirestoreCompare.utf8Less(
      EncodedPath.encode(lhs.documentKey.path),
      EncodedPath.encode(rhs.documentKey.path)
    )
  }

  /// Persists the per-`(index_id, uid)` backfill watermark in `index_state`.
  func updateIndexState(for indexID: Int32, user: User, offset: IndexOffset) throws {
    try requireOpenDB(sql: "INSERT INTO index_state")
    let uid = user.uid ?? ""
    let seq = try allocateIndexSequenceNumber()
    let encodedKey = EncodedPath.encode(offset.documentKey.path)
    let sql = """
    INSERT INTO index_state
      (index_id, uid, sequence_number, read_time_seconds, read_time_nanos,
       document_key, largest_batch_id)
    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
    ON CONFLICT(index_id, uid) DO UPDATE SET
      sequence_number = excluded.sequence_number,
      read_time_seconds = excluded.read_time_seconds,
      read_time_nanos = excluded.read_time_nanos,
      document_key = excluded.document_key,
      largest_batch_id = excluded.largest_batch_id;
    """
    try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt(stmt, index: 1, indexID)
      try SQLitePersistence.bindUTF8(stmt, index: 2, uid)
      try SQLitePersistence.bindInt64(stmt, index: 3, seq)
      try SQLitePersistence.bindInt64(stmt, index: 4, offset.readTime.seconds)
      try SQLitePersistence.bindInt(stmt, index: 5, offset.readTime.nanoseconds)
      try SQLitePersistence.bindUTF8(stmt, index: 6, encodedKey)
      try SQLitePersistence.bindInt(stmt, index: 7, offset.largestBatchID)
      try sqlite.stepDone(stmt)
    }
  }

  /// Returns the coverage classification of the highest-specificity backfilled composite index
  /// for `target` and `user`, or `.none` if no backfilled index can serve `target`.
  func indexType(for target: Target, user: User) throws -> IndexType {
    try bestBackfilledIndex(for: target, uid: user.uid ?? "")?.type ?? .none
  }

  /// Returns the backfilled `IndexOffset` for a matching composite index and `user`, or `nil`
  /// when no matching index exists or the index has not been backfilled for `user`.
  func indexOffset(for target: Target, user: User) throws -> IndexOffset? {
    try bestBackfilledIndex(for: target, uid: user.uid ?? "")?.offset
  }

  func readIndexStateWithSequence(indexID: Int32, uid: String) throws
    -> (sequenceNumber: Int64, offset: IndexOffset)? {
    guard sqlite.rawDB != nil else { return nil }
    let sql = """
    SELECT sequence_number, read_time_seconds, read_time_nanos, document_key, largest_batch_id
    FROM index_state WHERE index_id = ?1 AND uid = ?2;
    """
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt(stmt, index: 1, indexID)
      try SQLitePersistence.bindUTF8(stmt, index: 2, uid)
      guard try sqlite.stepRow(stmt) else {
        return nil
      }
      let seq = sqlite3_column_int64(stmt, 0)
      let sec = sqlite3_column_int64(stmt, 1)
      let nanos = sqlite3_column_int(stmt, 2)
      let docKey: DocumentKey
      if let rawPtr = sqlite3_column_text(stmt, 3) {
        let len = Int(sqlite3_column_bytes(stmt, 3))
        if len >= 2 {
          // SAFETY: SQLite keeps `rawPtr` valid for `len` bytes until the statement resets.
          let path = try EncodedPath.decodeUTF8(UnsafeBufferPointer(start: rawPtr, count: len))
          docKey = DocumentKey(path: path)
        } else {
          docKey = DocumentKey(path: ResourcePath([]))
        }
      } else {
        docKey = DocumentKey(path: ResourcePath([]))
      }
      let batchID = sqlite3_column_int(stmt, 4)
      let offset = IndexOffset(
        readTime: Timestamp(seconds: sec, nanoseconds: nanos),
        documentKey: docKey,
        largestBatchID: batchID
      )
      return (seq, offset)
    }
  }

  func updateIndexEntries(for docs: [MutableDocument], user: User) throws {
    try requireOpenDB(sql: "DELETE FROM index_entries")
    guard !docs.isEmpty else { return }
    guard try hasAnyIndexes() else { return }
    let uid = user.uid ?? ""
    var cacheByGroup: [RawUTF8Key: [FieldIndex]] = [:]
    var indexedDocs: [(doc: MutableDocument, indexes: [FieldIndex])] = []
    indexedDocs.reserveCapacity(docs.count)

    for doc in docs {
      let group = doc.key.collectionGroup
      let groupKey = RawUTF8Key(group)
      let indexes: [FieldIndex]
      if let cached = cacheByGroup[groupKey] {
        indexes = cached
      } else {
        indexes = try fieldIndexes(for: group)
        cacheByGroup[groupKey] = indexes
      }
      if !indexes.isEmpty {
        indexedDocs.append((doc, indexes))
      }
    }
    guard !indexedDocs.isEmpty else { return }

    let delSQL = "DELETE FROM index_entries WHERE uid = ?1 AND document_key = ?2;"
    let insSQL = """
    INSERT OR IGNORE INTO index_entries
      (index_id, uid, array_value, directional_value, document_key)
    VALUES (?1, ?2, ?3, ?4, ?5);
    """
    try sqlite.withPreparedStatement(delSQL) { delStmt in
      try sqlite.withPreparedStatement(insSQL) { insStmt in
        try SQLitePersistence.bindUTF8(delStmt, index: 1, uid)
        try SQLitePersistence.bindUTF8(insStmt, index: 2, uid)

        for entry in indexedDocs {
          let encodedDocKey = EncodedPath.encode(entry.doc.key.path)
          try SQLitePersistence.bindUTF8(delStmt, index: 2, encodedDocKey)
          try sqlite.stepDone(delStmt)
          sqlite3_reset(delStmt)

          guard entry.doc.isFoundDocument else { continue }
          try insertIndexEntries(
            for: entry.doc,
            encodedDocKey: encodedDocKey,
            indexes: entry.indexes,
            insStmt: insStmt
          )
        }
      }
    }
  }

  private func insertIndexEntries(for doc: MutableDocument,
                                  encodedDocKey: String,
                                  indexes: [FieldIndex],
                                  insStmt: OpaquePointer) throws {
    try SQLitePersistence.bindUTF8(insStmt, index: 5, encodedDocKey)
    for idx in indexes {
      guard let dirBytes = encodeDirectionalValue(for: doc, index: idx) else { continue }
      try SQLitePersistence.bindInt(insStmt, index: 1, idx.indexID)
      let arrayValues = encodeArrayValues(for: doc, index: idx)
      guard !arrayValues.isEmpty else { continue }
      try SQLitePersistence.withStaticBlob(insStmt, index: 4, dirBytes) {
        for arrBytes in arrayValues {
          try SQLitePersistence.withStaticBlob(insStmt, index: 3, arrBytes) {
            try sqlite.stepDone(insStmt)
          }
          sqlite3_reset(insStmt)
        }
      }
    }
  }

  /// Removes all `index_entries` rows across all users for documents evicted by LRU GC.
  func removeIndexEntries(for keys: [DocumentKey]) throws {
    try requireOpenDB(sql: "DELETE FROM index_entries")
    guard !keys.isEmpty else { return }
    guard try hasAnyIndexes() else { return }
    let chunkSize = SQLitePersistence.maxBatchChunkSize
    var start = 0
    while start < keys.count {
      let end = min(start + chunkSize, keys.count)
      let slice = keys[start ..< end]
      let placeholders = (1 ... slice.count).map { "?\($0)" }.joined(separator: ", ")
      let sql = "DELETE FROM index_entries WHERE document_key IN (\(placeholders));"
      let shouldCache = slice.count <= 16 || slice.count == chunkSize
      try sqlite.withPreparedStatement(sql, cache: shouldCache) { stmt in
        for (offset, key) in slice.enumerated() {
          let enc = EncodedPath.encode(key.path)
          try SQLitePersistence.bindUTF8(stmt, index: Int32(offset + 1), enc)
        }
        try sqlite.stepDone(stmt)
      }
      start = end
    }
  }

  private func encodeArrayValues(for doc: MutableDocument, index: FieldIndex) -> [Data] {
    guard let containsSeg = index.segments.first(where: { $0.kind == .contains }) else {
      return [Data()]
    }
    guard case let .array(elems) = doc.data.value(for: containsSeg.fieldPath), !elems.isEmpty else {
      return []
    }
    var seen: Set<Data> = []
    var out: [Data] = []
    out.reserveCapacity(elems.count)
    for elem in elems {
      let encoded = IndexByteEncoder.encode(elem, descending: false)
      if seen.insert(encoded).inserted {
        out.append(encoded)
      }
    }
    return out
  }

  private func encodeDirectionalValue(for doc: MutableDocument, index: FieldIndex) -> Data? {
    var dirBytes = Data()
    for seg in index.segments where seg.kind != .contains {
      guard let val = doc.data.value(for: seg.fieldPath) else {
        return nil
      }
      dirBytes.append(IndexByteEncoder.encode(val, descending: seg.kind == .descending))
    }
    return dirBytes
  }
}
