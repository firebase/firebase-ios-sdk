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

import Foundation
import SQLite3

/// Shared in-memory cache of `index_configuration` metadata across per-user `SQLiteIndexManager`
/// instances on the same `SQLitePersistence`, invalidated automatically on rollback.
final class SQLiteIndexConfigurationCache: SQLiteRollbackObserver {
  var hasAnyIndexesCache: Bool?
  var indexesByGroupCache: [RawUTF8Key: [FieldIndex]] = [:]
  var nextIndexSequenceNumber: Int64?

  init(sqlite: SQLitePersistence) {
    sqlite.registerRollbackObserver(self)
  }

  func invalidateInMemoryCacheAfterRollback() {
    hasAnyIndexesCache = nil
    indexesByGroupCache.removeAll()
    nextIndexSequenceNumber = nil
  }

  func clearInMemoryCaches() {
    hasAnyIndexesCache = nil
    indexesByGroupCache.removeAll(keepingCapacity: false)
    nextIndexSequenceNumber = nil
  }
}

/// Per-user SQLite composite index manager (`index_configuration`, `index_state`, `index_entries`)
/// mirroring Android `SQLiteIndexManager.java`.
final class SQLiteIndexManager: IndexManager {
  private struct FieldIndexConfigKey: Hashable {
    let group: RawUTF8Key
    let segments: [FieldIndexSegment]
  }

  struct MatchedIndex {
    let index: FieldIndex
    let type: IndexType
    let offset: IndexOffset
  }

  let sqlite: SQLitePersistence
  let localSerializer: LocalSerializer
  let uid: String
  let configCache: SQLiteIndexConfigurationCache
  private var indexAutoCreationEnabled: Bool = false

  init(sqlite: SQLitePersistence,
       localSerializer: LocalSerializer,
       uid: String = "",
       configCache: SQLiteIndexConfigurationCache? = nil) {
    self.sqlite = sqlite
    self.localSerializer = localSerializer
    self.uid = uid
    self.configCache = configCache ?? SQLiteIndexConfigurationCache(sqlite: sqlite)
  }

  func setIndexAutoCreationEnabled(_ enabled: Bool) {
    indexAutoCreationEnabled = enabled
  }

  func clearInMemoryCaches() {
    configCache.clearInMemoryCaches()
  }

  private func requireOpenDB(sql: String) throws {
    guard sqlite.rawDB != nil else {
      throw SQLiteError.prepareFailed(code: SQLITE_MISUSE, message: "Database closed", sql: sql)
    }
  }

  private func allocateIndexSequenceNumber() throws -> Int64 {
    if let next = configCache.nextIndexSequenceNumber {
      configCache.nextIndexSequenceNumber = next + 1
      return next
    }
    let sql = "SELECT COALESCE(MAX(sequence_number), 0) + 1 FROM index_state;"
    let next: Int64 = try sqlite.withPreparedStatement(sql) { stmt in
      if try sqlite.stepRow(stmt) {
        return sqlite3_column_int64(stmt, 0)
      }
      return 1
    }
    configCache.nextIndexSequenceNumber = next + 1
    return next
  }

  private func hasAnyIndexes() throws -> Bool {
    if let cached = configCache.hasAnyIndexesCache {
      return cached
    }
    guard sqlite.rawDB != nil else { return false }
    let sql = "SELECT 1 FROM index_configuration WHERE collection_group >= '' LIMIT 1;"
    let exists = try sqlite.withPreparedStatement(sql) { stmt in
      try sqlite.stepRow(stmt)
    }
    configCache.hasAnyIndexesCache = exists
    return exists
  }

  /// Inserts an `INITIAL_STATE` row (`sequence_number = 0`, `offset = .none`) for a newly created
  /// index so it participates immediately in query planning while waiting for backfill.
  private func seedInitialIndexState(indexID: Int32) throws {
    let sql = """
    INSERT OR IGNORE INTO index_state
      (index_id, uid, sequence_number, read_time_seconds, read_time_nanos,
       document_key, largest_batch_id)
    VALUES (?1, ?2, 0, 0, 0, '', -1);
    """
    try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt(stmt, index: 1, indexID)
      try SQLitePersistence.bindUTF8(stmt, index: 2, uid)
      try sqlite.stepDone(stmt)
    }
  }

  func addFieldIndex(_ index: FieldIndex) throws {
    try requireOpenDB(sql: "INSERT INTO index_configuration")
    let existing = try fieldIndexes(for: index.collectionGroup)
    if existing.contains(where: { $0.segments == index.segments }) {
      return
    }
    let blob = localSerializer.encodeFieldIndex(index)
    let sql = "INSERT INTO index_configuration (collection_group, index_proto) VALUES (?1, ?2);"
    try sqlite.runTransaction("addFieldIndex") {
      try sqlite.withPreparedStatement(sql) { stmt in
        try SQLitePersistence.bindUTF8(stmt, index: 1, index.collectionGroup)
        try SQLitePersistence.withStaticBlob(stmt, index: 2, blob) {
          try sqlite.stepDone(stmt)
        }
      }
      if let db = sqlite.rawDB {
        let newID = Int32(sqlite3_last_insert_rowid(db))
        try seedInitialIndexState(indexID: newID)
      }
    }
    configCache.hasAnyIndexesCache = true
    configCache.indexesByGroupCache.removeValue(forKey: RawUTF8Key(index.collectionGroup))
  }

  func createTargetIndexes(for target: Target) throws {
    for subTarget in target.subTargets() {
      let currentType = try indexType(for: subTarget)
      if currentType == .none || currentType == .partial {
        guard let index = TargetIndexMatcher.buildTargetIndex(for: subTarget) else { continue }
        try addFieldIndex(index)
      }
    }
  }

  func deleteAllFieldIndexes() throws {
    try requireOpenDB(sql: "DELETE FROM index_configuration;")
    try sqlite.runTransaction("deleteAllFieldIndexes") {
      try sqlite.execute("DELETE FROM index_entries;")
      try sqlite.execute("DELETE FROM index_state;")
      try sqlite.execute("DELETE FROM index_configuration;")
    }
    configCache.hasAnyIndexesCache = false
    configCache.indexesByGroupCache.removeAll(keepingCapacity: false)
  }

  func configureFieldIndexes(_ indexes: [FieldIndex]) throws {
    try requireOpenDB(sql: "configureFieldIndexes")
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
        var insertedIDs: [Int32] = []
        try sqlite.withPreparedStatement(insertSQL) { stmt in
          for index in toInsert {
            let blob = localSerializer.encodeFieldIndex(index)
            try SQLitePersistence.bindUTF8(stmt, index: 1, index.collectionGroup)
            try SQLitePersistence.withStaticBlob(stmt, index: 2, blob) {
              try sqlite.stepDone(stmt)
            }
            if let db = sqlite.rawDB {
              insertedIDs.append(Int32(sqlite3_last_insert_rowid(db)))
            }
            sqlite3_reset(stmt)
          }
        }
        for id in insertedIDs {
          try seedInitialIndexState(indexID: id)
        }
      }
    }
    configCache.hasAnyIndexesCache = !deduplicated.isEmpty
    configCache.indexesByGroupCache.removeAll(keepingCapacity: false)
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
    if let cached = configCache.indexesByGroupCache[cacheKey] {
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
    configCache.indexesByGroupCache[cacheKey] = out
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

  func groupBackfillState(for collectionGroup: String) throws -> IndexGroupBackfillState? {
    let indexes = try fieldIndexes(for: collectionGroup)
    guard !indexes.isEmpty else { return nil }
    var minOffset: IndexOffset?
    var minBatchID: Int32?
    var minSeq = Int64.max

    for idx in indexes {
      guard let state = try readIndexStateWithSequence(indexID: idx.indexID, uid: uid) else {
        return IndexGroupBackfillState(
          group: collectionGroup,
          indexes: indexes,
          offset: .none,
          allHaveState: false,
          minSequenceNumber: 0
        )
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
    return IndexGroupBackfillState(
      group: collectionGroup,
      indexes: indexes,
      offset: combined,
      allHaveState: true,
      minSequenceNumber: minSeq == Int64.max ? 0 : minSeq
    )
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

  func updateIndexState(for indexID: Int32, offset: IndexOffset) throws {
    try updateIndexState(for: indexID, uid: uid, offset: offset)
  }

  func updateIndexState(for indexID: Int32, user: User, offset: IndexOffset) throws {
    try updateIndexState(for: indexID, uid: user.uid ?? "", offset: offset)
  }

  private func updateIndexState(for indexID: Int32, uid targetUID: String,
                                offset: IndexOffset) throws {
    try requireOpenDB(sql: "INSERT INTO index_state")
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
      try SQLitePersistence.bindUTF8(stmt, index: 2, targetUID)
      try SQLitePersistence.bindInt64(stmt, index: 3, seq)
      try SQLitePersistence.bindInt64(stmt, index: 4, offset.readTime.seconds)
      try SQLitePersistence.bindInt(stmt, index: 5, offset.readTime.nanoseconds)
      try SQLitePersistence.bindUTF8(stmt, index: 6, encodedKey)
      try SQLitePersistence.bindInt(stmt, index: 7, offset.largestBatchID)
      try sqlite.stepDone(stmt)
    }
  }

  func readIndexStateWithSequence(indexID: Int32, uid targetUID: String) throws
    -> (sequenceNumber: Int64, offset: IndexOffset)? {
    guard sqlite.rawDB != nil else { return nil }
    let sql = """
    SELECT sequence_number, read_time_seconds, read_time_nanos, document_key, largest_batch_id
    FROM index_state WHERE index_id = ?1 AND uid = ?2;
    """
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt(stmt, index: 1, indexID)
      try SQLitePersistence.bindUTF8(stmt, index: 2, targetUID)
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

  func updateIndexEntries(for docs: [MutableDocument]) throws {
    try requireOpenDB(sql: "DELETE FROM index_entries")
    guard !docs.isEmpty else { return }
    guard try hasAnyIndexes() else { return }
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
    let encoder = IndexByteEncoder()
    for seg in index.segments where seg.kind != .contains {
      guard let val = doc.data.value(for: seg.fieldPath) else {
        return nil
      }
      FirestoreIndexValueWriter.writeIndexValue(val, encoder: encoder.forKind(seg.kind))
    }
    return encoder.encodedData()
  }
}

extension SQLiteIndexManager {
  /// Returns the coverage classification of configured composite indexes for `target`, handling
  /// DNF `OR` sub-targets and returning `.partial` for limited `OR` queries (mirrors Android
  /// `SQLiteIndexManager.getIndexType`).
  func indexType(for target: Target) throws -> IndexType {
    let subTargets = target.subTargets()
    var result: IndexType = .full
    for subTarget in subTargets {
      guard let match = try bestIndex(forConjunctiveTarget: subTarget) else {
        return .none
      }
      if match.type == .partial {
        result = .partial
      }
    }
    if target.limit != nil && subTargets.count > 1 && result == .full {
      return .partial
    }
    return result
  }

  /// Returns the minimum `IndexOffset` across the indexes serving all DNF sub-targets of `target`
  /// (mirrors Android `SQLiteIndexManager.getMinOffset(Target)`).
  func indexOffset(for target: Target) throws -> IndexOffset? {
    let subTargets = target.subTargets()
    var minOffset: IndexOffset?
    var maxBatchID: Int32 = -1
    var sawAny = false
    for subTarget in subTargets {
      guard let match = try bestIndex(forConjunctiveTarget: subTarget) else {
        return nil
      }
      if !sawAny {
        minOffset = match.offset
        maxBatchID = match.offset.largestBatchID
        sawAny = true
      } else if let current = minOffset {
        if match.offset.readTime < current.readTime
          || (match.offset.readTime == current.readTime
            && match.offset.documentKey < current.documentKey) {
          minOffset = match.offset
        }
        maxBatchID = max(maxBatchID, match.offset.largestBatchID)
      }
    }
    guard let resolved = minOffset else { return nil }
    return IndexOffset(
      readTime: resolved.readTime,
      documentKey: resolved.documentKey,
      largestBatchID: maxBatchID
    )
  }

  /// Executes `target` over `index_entries`, supporting DNF `OR` sub-target `UNION`, `IN`,
  /// `NOT_IN`, `NOT_EQUAL`, `ARRAY_CONTAINS_ANY`, `startAt`/`endAt` cursor bounds, and SQL
  /// `LIMIT` pushdown (mirrors Android `SQLiteIndexManager.getDocumentsMatchingTarget`).
  func documentsMatchingIndex(for target: Target) throws -> [DocumentKey]? {
    guard sqlite.rawDB != nil else { return nil }
    let subTargets = target.subTargets()
    var matchedSubTargets: [(target: Target, match: MatchedIndex)] = []
    matchedSubTargets.reserveCapacity(subTargets.count)

    for subTarget in subTargets {
      guard let match = try bestIndex(forConjunctiveTarget: subTarget) else {
        return nil
      }
      matchedSubTargets.append((subTarget, match))
    }

    // Fast path for the common single-conjunctive-target query without OR/IN/NOT_IN expansion,
    // preserving numeric-ID boundary tie resolution for SQL LIMIT pushdown.
    if matchedSubTargets.count == 1 {
      let (singleTarget, singleMatch) = matchedSubTargets[0]
      if singleTarget.notInValues(for: singleMatch.index) == nil {
        let arrayVals = singleTarget.arrayValues(for: singleMatch.index)
        let arrayCount = arrayVals?.count ?? 1
        if arrayCount == 0 { return [] }
        if !hasUnsatisfiableFilters(singleTarget) {
          let lower = singleTarget.lowerBound(for: singleMatch.index)
          let upper = singleTarget.upperBound(for: singleMatch.index)
          let encodedLowers = encodeBound(singleMatch.index, target: singleTarget, bound: lower)
          let encodedUppers = encodeBound(singleMatch.index, target: singleTarget, bound: upper)
          if encodedLowers.isEmpty || encodedUppers.isEmpty { return [] }
          if arrayCount == 1, encodedLowers.count == 1, encodedUppers.count == 1 {
            return try executeSingleRangeQuery(
              target: singleTarget,
              match: singleMatch,
              arrayValue: arrayVals.map { IndexByteEncoder.encode($0[0], descending: false) }
                ?? Data(),
              lowerBound: encodedLowers[0],
              lowerInclusive: lower.inclusive,
              upperBound: encodedUppers[0],
              upperInclusive: upper.inclusive
            )
          }
        } else {
          return []
        }
      }
    }

    // General path: UNION across DNF sub-targets, IN / ARRAY_CONTAINS_ANY expansions, and
    // NOT_IN / NOT_EQUAL exclusions.
    enum SQLBindValue {
      case int32(Int32)
      case utf8(String)
      case blob(Data)
    }

    var subQueries: [String] = []
    var bindings: [SQLBindValue] = []

    for (subTarget, match) in matchedSubTargets {
      if hasUnsatisfiableFilters(subTarget) {
        continue
      }
      let index = match.index
      let arrayValues = subTarget.arrayValues(for: index)
      if let arrayValues, arrayValues.isEmpty {
        continue
      }
      let lower = subTarget.lowerBound(for: index)
      let upper = subTarget.upperBound(for: index)
      let encodedLowers = encodeBound(index, target: subTarget, bound: lower)
      let encodedUppers = encodeBound(index, target: subTarget, bound: upper)
      if encodedLowers.isEmpty || encodedUppers.isEmpty {
        continue
      }
      let lowerOp = lower.inclusive ? ">=" : ">"
      let upperOp = upper.inclusive ? "<=" : "<"

      let arrayEncoded: [Data]
      if let arrayValues {
        arrayEncoded = arrayValues.map { IndexByteEncoder.encode($0, descending: false) }
      } else {
        arrayEncoded = [Data()]
      }

      let boundCount = max(encodedLowers.count, encodedUppers.count)
      var branchSelects: [String] = []
      var branchBindings: [SQLBindValue] = []
      for arrBytes in arrayEncoded {
        for i in 0 ..< boundCount {
          let lb = encodedLowers[i % encodedLowers.count]
          let ub = encodedUppers[i % encodedUppers.count]
          if ub.lexicographicallyPrecedes(lb)
            || (lb == ub && (!lower.inclusive || !upper.inclusive)) {
            continue
          }
          branchSelects.append(
            "SELECT document_key, directional_value FROM index_entries "
              + "WHERE index_id = ? AND uid = ? AND array_value = ? "
              + "AND directional_value \(lowerOp) ? AND directional_value \(upperOp) ?"
          )
          branchBindings.append(.int32(index.indexID))
          branchBindings.append(.utf8(uid))
          branchBindings.append(.blob(arrBytes))
          branchBindings.append(.blob(lb))
          branchBindings.append(.blob(ub))
        }
      }
      guard !branchSelects.isEmpty else { continue }

      var branchSQL = branchSelects.joined(separator: " UNION ")
      if let notInPairs = subTarget.notInValues(for: index) {
        let dirSegments = index.segments.filter { $0.kind != .contains }
        let encodedNotIn = encodeNotInPrefixes(
          dirSegments: dirSegments,
          pairs: notInPairs
        )
        if !encodedNotIn.isEmpty {
          if notInPairs.count == dirSegments.count {
            let placeholders = Array(repeating: "?", count: encodedNotIn.count)
              .joined(separator: ", ")
            branchSQL =
              "SELECT document_key, directional_value FROM (\(branchSQL)) "
                + "WHERE directional_value NOT IN (\(placeholders))"
            for bytes in encodedNotIn {
              branchBindings.append(.blob(bytes))
            }
          } else {
            var clauses: [String] = []
            for bytes in encodedNotIn {
              if let succ = bytePrefixSuccessor(bytes) {
                clauses.append("NOT (directional_value >= ? AND directional_value < ?)")
                branchBindings.append(.blob(bytes))
                branchBindings.append(.blob(succ))
              } else {
                clauses.append("directional_value < ?")
                branchBindings.append(.blob(bytes))
              }
            }
            branchSQL =
              "SELECT document_key, directional_value FROM (\(branchSQL)) "
                + "WHERE \(clauses.joined(separator: " AND "))"
          }
        }
      }

      // Guard SQLite's 999 bind parameter limit cleanly by falling back to full scan if exceeded.
      if bindings.count + branchBindings.count >= 990 {
        return nil
      }
      subQueries.append(branchSQL)
      bindings.append(contentsOf: branchBindings)
    }

    guard !subQueries.isEmpty else { return [] }

    let keyDir = (target.keyOrder == .descending) ? "DESC" : "ASC"
    let unionSQL =
      subQueries.joined(separator: " UNION ")
        + " ORDER BY directional_value ASC, document_key \(keyDir)"
    var fullSQL = "SELECT DISTINCT document_key FROM (\(unionSQL))"
    let applyLimit = (subTargets.count == 1)
      && matchedSubTargets[0].match.type == .full
      && !hasCursorOnKeyField(target)
      && (target.limit ?? 0) > 0
    if applyLimit, let limit = target.limit {
      fullSQL += " LIMIT ?"
      bindings.append(.int32(Int32(clamping: limit)))
    }
    fullSQL += ";"

    return try sqlite.withPreparedStatement(fullSQL, cache: false) { stmt in
      for (idx, val) in bindings.enumerated() {
        let paramIndex = Int32(idx + 1)
        switch val {
        case let .int32(v):
          try SQLitePersistence.bindInt(stmt, index: paramIndex, v)
        case let .utf8(s):
          try SQLitePersistence.bindUTF8(stmt, index: paramIndex, s)
        case let .blob(d):
          try SQLitePersistence.bindBlob(stmt, index: paramIndex, d)
        }
      }
      var keys: [DocumentKey] = []
      try sqlite.stepRows(stmt) {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return }
        let pathLen = Int(sqlite3_column_bytes(stmt, 0))
        // SAFETY: SQLite keeps `rawPtr` valid for `pathLen` bytes until the next `sqlite3_step`.
        let resPath = try EncodedPath.decodeUTF8(
          UnsafeBufferPointer(start: rawPtr, count: pathLen)
        )
        keys.append(DocumentKey(path: resPath))
      }
      return keys
    }
  }

  private func executeSingleRangeQuery(target: Target,
                                       match: MatchedIndex,
                                       arrayValue: Data,
                                       lowerBound: Data,
                                       lowerInclusive: Bool,
                                       upperBound: Data,
                                       upperInclusive: Bool) throws -> [DocumentKey] {
    if upperBound.lexicographicallyPrecedes(lowerBound)
      || (lowerBound == upperBound && (!lowerInclusive || !upperInclusive)) {
      return []
    }
    let canApplySQLLimit = match.type == .full && !hasCursorOnKeyField(target)
    let limit = canApplySQLLimit
      ? target.limit.flatMap { $0 > 0 ? Int32(clamping: $0) : nil }
      : nil
    let keyDescending = (target.keyOrder == .descending)
    let lowerOp = lowerInclusive ? ">=" : ">"
    let upperOp = upperInclusive ? "<=" : "<"
    let keyDir = keyDescending ? "DESC" : "ASC"
    let limitClause = limit != nil ? " LIMIT ?6" : ""
    let sql = """
    SELECT document_key, directional_value FROM index_entries
    WHERE index_id = ?1 AND uid = ?2 AND array_value = ?3
      AND directional_value \(lowerOp) ?4 AND directional_value \(upperOp) ?5
    ORDER BY directional_value ASC, document_key \(keyDir)\(limitClause);
    """

    let rows: [(key: DocumentKey, dirValue: Data)] = try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt(stmt, index: 1, match.index.indexID)
      try SQLitePersistence.bindUTF8(stmt, index: 2, uid)
      try SQLitePersistence.bindBlob(stmt, index: 3, arrayValue)
      try SQLitePersistence.bindBlob(stmt, index: 4, lowerBound)
      try SQLitePersistence.bindBlob(stmt, index: 5, upperBound)
      if let limit {
        try SQLitePersistence.bindInt(stmt, index: 6, limit)
      }
      var collected: [(DocumentKey, Data)] = []
      try sqlite.stepRows(stmt) {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return }
        let pathLen = Int(sqlite3_column_bytes(stmt, 0))
        // SAFETY: SQLite keeps `rawPtr` valid for `pathLen` bytes until the next `sqlite3_step`.
        let resPath = try EncodedPath.decodeUTF8(
          UnsafeBufferPointer(start: rawPtr, count: pathLen)
        )
        let dirVal = try SQLitePersistence.columnBlob(stmt, index: 1) ?? Data()
        collected.append((DocumentKey(path: resPath), dirVal))
      }
      return collected
    }

    guard let limit, rows.count == Int(limit), let lastDirValue = rows.last?.dirValue else {
      return rows.map(\.key)
    }

    // Resolve numeric `__id<int64>__` tie-groups at the LIMIT boundary using
    // `ResourcePath.compare`.
    let tieStart = rows.firstIndex(where: { $0.dirValue == lastDirValue }) ?? rows.count
    let returnedTieHasNumeric = rows[tieStart...].contains { Self.hasNumericSegment($0.key) }
    let needsBoundaryResolve: Bool
    if returnedTieHasNumeric {
      needsBoundaryResolve = true
    } else {
      needsBoundaryResolve = try boundaryTieGroupHasNumericID(
        indexID: match.index.indexID,
        uid: uid,
        arrayValue: arrayValue,
        directionalValue: lastDirValue,
        target: target
      )
    }
    guard needsBoundaryResolve else {
      return rows.map(\.key)
    }

    var tieKeys = try fetchBoundaryTieKeys(
      indexID: match.index.indexID,
      uid: uid,
      arrayValue: arrayValue,
      directionalValue: lastDirValue
    )
    tieKeys.sort { a, b in
      let cmp = ResourcePath.compare(a.path, b.path)
      return keyDescending ? (cmp == .descending) : (cmp == .ascending)
    }
    let slotsForTie = Int(limit) - tieStart
    var resolvedKeys = rows[..<tieStart].map(\.key)
    resolvedKeys.append(contentsOf: tieKeys.prefix(slotsForTie))
    return resolvedKeys
  }

  /// Selects the best configured `FieldIndex` for a conjunctive `subTarget`. Indexes without an
  /// explicit `index_state` row for `uid` default to `IndexOffset.none` (`INITIAL_STATE`),
  /// matching Android `SQLiteIndexManager.java:155-158`.
  func bestIndex(forConjunctiveTarget target: Target) throws -> MatchedIndex? {
    let group = target.collectionGroup ?? target.path.lastSegment ?? ""
    let indexes = try fieldIndexes(for: group)
    guard !indexes.isEmpty else { return nil }
    var best: MatchedIndex?
    for idx in indexes {
      let type = TargetIndexMatcher.indexType(target: target, index: idx)
      guard type != .none else { continue }
      let offset = try readIndexStateWithSequence(indexID: idx.indexID, uid: uid)?.offset ?? .none
      if let current = best {
        let betterType = (type == .full && current.type == .partial)
        let sameTypeMoreSpecific =
          (type == current.type && idx.segments.count > current.index.segments.count)
        if betterType || sameTypeMoreSpecific {
          best = MatchedIndex(index: idx, type: type, offset: offset)
        }
      } else {
        best = MatchedIndex(index: idx, type: type, offset: offset)
      }
    }
    return best
  }

  private func hasUnsatisfiableFilters(_ target: Target) -> Bool {
    for (_, op, rhs) in target.conjunctiveFieldFilters() {
      switch op {
      case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
        if case let .double(d) = rhs, d.isNaN { return true }
        if let decStr = rhs.decimal128String,
           let decNum = Decimal128Number.parse(decStr),
           decNum.isNaN {
          return true
        }
      case .notIn:
        guard case let .array(elems) = rhs else { return true }
        if elems.contains(where: { if case .null = $0 { return true }; return false }) {
          return true
        }
      case .in, .arrayContainsAny:
        guard case let .array(elems) = rhs, !elems.isEmpty else { return true }
      default:
        break
      }
    }
    return false
  }

  private func hasCursorOnKeyField(_ target: Target) -> Bool {
    if let startAt = target.startAt, startAt.position.count >= target.orderBy.count,
       target.orderBy.last?.field.isKeyFieldPath == true {
      return true
    }
    if let endAt = target.endAt, endAt.position.count >= target.orderBy.count,
       target.orderBy.last?.field.isKeyFieldPath == true {
      return true
    }
    return false
  }

  private func encodeBound(_ index: FieldIndex, target: Target, bound: IndexBound) -> [Data] {
    let dirSegments = index.segments.filter { $0.kind != .contains }
    guard bound.values.count == dirSegments.count else { return [] }
    var encoders = [IndexByteEncoder()]
    let flatFilters = target.conjunctiveFieldFilters()

    for (seg, boundVal) in zip(dirSegments, bound.values) {
      if case let .value(.array(elems)) = boundVal,
         flatFilters
         .contains(where: { $0.0 == seg.fieldPath && $0.1 == .in && $0.2 == .array(elems) }) {
        guard !elems.isEmpty else { return [] }
        let prefixes = encoders
        var expanded: [IndexByteEncoder] = []
        expanded.reserveCapacity(prefixes.count * elems.count)
        for elem in elems {
          for prefix in prefixes {
            let clone = IndexByteEncoder()
            clone.seed(prefix.encodedBytes())
            FirestoreIndexValueWriter.writeIndexValue(elem, encoder: clone.forKind(seg.kind))
            expanded.append(clone)
          }
        }
        encoders = expanded
      } else {
        for encoder in encoders {
          FirestoreIndexValueWriter.writeIndexBoundValue(
            boundVal,
            encoder: encoder.forKind(seg.kind)
          )
        }
      }
    }
    return encoders.map { $0.encodedData() }
  }

  private func encodeNotInPrefixes(dirSegments: [FieldIndexSegment],
                                   pairs: [(fieldPath: FieldPath, value: FirestoreValue)])
    -> [Data] {
    var encoders = [IndexByteEncoder()]
    for (idx, pair) in pairs.enumerated() {
      guard idx < dirSegments.count else { break }
      let seg = dirSegments[idx]
      if case let .array(elems) = pair.value {
        guard !elems.isEmpty else { return [] }
        let prefixes = encoders
        var expanded: [IndexByteEncoder] = []
        expanded.reserveCapacity(prefixes.count * elems.count)
        for elem in elems {
          for prefix in prefixes {
            let clone = IndexByteEncoder()
            clone.seed(prefix.encodedBytes())
            FirestoreIndexValueWriter.writeIndexValue(elem, encoder: clone.forKind(seg.kind))
            expanded.append(clone)
          }
        }
        encoders = expanded
      } else {
        for encoder in encoders {
          FirestoreIndexValueWriter.writeIndexValue(pair.value, encoder: encoder.forKind(seg.kind))
        }
      }
    }
    return encoders.map { $0.encodedData() }
  }

  private static func hasNumericSegment(_ key: DocumentKey) -> Bool {
    key.path.segments.contains { FirestoreCompare.parseNumericID($0) != nil }
  }

  private func boundaryTieGroupHasNumericID(indexID: Int32,
                                            uid: String,
                                            arrayValue: Data,
                                            directionalValue: Data,
                                            target: Target) throws -> Bool {
    if target.collectionGroup == nil {
      let colEnc = EncodedPath.encode(target.path)
      let low = colEnc + "__id"
      let high = colEnc + "__ie"
      let sql = """
      SELECT 1 FROM index_entries
      WHERE index_id = ?1 AND uid = ?2 AND array_value = ?3 AND directional_value = ?4
        AND document_key >= ?5 AND document_key < ?6
      LIMIT 1;
      """
      return try sqlite.withPreparedStatement(sql) { stmt in
        try SQLitePersistence.bindInt(stmt, index: 1, indexID)
        try SQLitePersistence.bindUTF8(stmt, index: 2, uid)
        try SQLitePersistence.bindBlob(stmt, index: 3, arrayValue)
        try SQLitePersistence.bindBlob(stmt, index: 4, directionalValue)
        try SQLitePersistence.bindUTF8(stmt, index: 5, low)
        try SQLitePersistence.bindUTF8(stmt, index: 6, high)
        return try sqlite.stepRow(stmt)
      }
    }
    let sql = """
    SELECT 1 FROM index_entries
    WHERE index_id = ?1 AND uid = ?2 AND array_value = ?3 AND directional_value = ?4
      AND instr(document_key, '__id') > 0
    LIMIT 1;
    """
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt(stmt, index: 1, indexID)
      try SQLitePersistence.bindUTF8(stmt, index: 2, uid)
      try SQLitePersistence.bindBlob(stmt, index: 3, arrayValue)
      try SQLitePersistence.bindBlob(stmt, index: 4, directionalValue)
      return try sqlite.stepRow(stmt)
    }
  }

  private func fetchBoundaryTieKeys(indexID: Int32,
                                    uid: String,
                                    arrayValue: Data,
                                    directionalValue: Data) throws -> [DocumentKey] {
    let sql = """
    SELECT document_key FROM index_entries
    WHERE index_id = ?1 AND uid = ?2 AND array_value = ?3 AND directional_value = ?4;
    """
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt(stmt, index: 1, indexID)
      try SQLitePersistence.bindUTF8(stmt, index: 2, uid)
      try SQLitePersistence.bindBlob(stmt, index: 3, arrayValue)
      try SQLitePersistence.bindBlob(stmt, index: 4, directionalValue)
      var keys: [DocumentKey] = []
      try sqlite.stepRows(stmt) {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return }
        let pathLen = Int(sqlite3_column_bytes(stmt, 0))
        // SAFETY: SQLite keeps `rawPtr` valid for `pathLen` bytes until the next `sqlite3_step`.
        let resPath = try EncodedPath.decodeUTF8(
          UnsafeBufferPointer(start: rawPtr, count: pathLen)
        )
        keys.append(DocumentKey(path: resPath))
      }
      return keys
    }
  }

  private func bytePrefixSuccessor(_ prefix: Data) -> Data? {
    guard !prefix.isEmpty else { return nil }
    var up = Array(prefix)
    for i in stride(from: up.count - 1, through: 0, by: -1) {
      if up[i] < 0xFF {
        up[i] &+= 1
        return Data(up)
      } else {
        up[i] = 0
      }
    }
    return nil
  }
}
