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
  private let sqlite: SQLitePersistence
  private let localSerializer: LocalSerializer
  private var cachedRollbackGen: Int = -1
  private var hasAnyIndexesCache: Bool?
  private var indexesByGroupCache: [RawUTF8Key: [FieldIndex]] = [:]
  private var nextIndexSequenceNumber: Int64 = 1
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
  }

  private func syncCacheWithRollbackGeneration() {
    if cachedRollbackGen != sqlite.rollbackGeneration {
      cachedRollbackGen = sqlite.rollbackGeneration
      hasAnyIndexesCache = nil
      indexesByGroupCache.removeAll()
    }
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
    guard sqlite.rawDB != nil else { return }
    let existing = try fieldIndexes(for: index.collectionGroup)
    if existing.contains(where: { $0.segments == index.segments }) {
      return
    }
    let blob = localSerializer.encodeFieldIndex(index)
    let sql = "INSERT INTO index_configuration (collection_group, index_proto) VALUES (?1, ?2);"
    try sqlite.withPreparedStatement(sql) { stmt in
      SQLitePersistence.bindUTF8(stmt, index: 1, index.collectionGroup)
      try SQLitePersistence.withStaticBlob(stmt, index: 2, blob) {
        try sqlite.stepDone(stmt)
      }
    }
    syncCacheWithRollbackGeneration()
    hasAnyIndexesCache = true
    indexesByGroupCache.removeValue(forKey: RawUTF8Key(index.collectionGroup))
  }

  func deleteAllFieldIndexes() throws {
    guard sqlite.rawDB != nil else { return }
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
    guard sqlite.rawDB != nil else { return }
    try sqlite.runTransaction("configureFieldIndexes") {
      try sqlite.execute("DELETE FROM index_entries;")
      try sqlite.execute("DELETE FROM index_state;")
      try sqlite.execute("DELETE FROM index_configuration;")
      clearInMemoryCaches()
      var seenByGroup: [String: [[FieldIndexSegment]]] = [:]
      for index in indexes {
        if seenByGroup[index.collectionGroup]?.contains(index.segments) == true {
          continue
        }
        seenByGroup[index.collectionGroup, default: []].append(index.segments)
        let blob = localSerializer.encodeFieldIndex(index)
        let sql = "INSERT INTO index_configuration (collection_group, index_proto) VALUES (?1, ?2);"
        try sqlite.withPreparedStatement(sql) { stmt in
          SQLitePersistence.bindUTF8(stmt, index: 1, index.collectionGroup)
          try SQLitePersistence.withStaticBlob(stmt, index: 2, blob) {
            try sqlite.stepDone(stmt)
          }
        }
      }
    }
    syncCacheWithRollbackGeneration()
    hasAnyIndexesCache = !indexes.isEmpty
    indexesByGroupCache.removeAll(keepingCapacity: false)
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
      SQLitePersistence.bindUTF8(stmt, index: 1, collectionGroup)
      var result: [FieldIndex] = []
      try sqlite.stepRows(stmt) {
        let id = sqlite3_column_int(stmt, 0)
        if let blob = SQLitePersistence.columnBlob(stmt, index: 1), !blob.isEmpty {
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
        if let grp = SQLitePersistence.columnUTF8(stmt, index: 0) {
          groups.append(grp)
        }
      }
      return groups
    }
  }

  /// Persists the per-`(index_id, uid)` backfill watermark in `index_state`.
  func updateIndexState(for indexID: Int32, user: User, offset: IndexOffset) throws {
    guard sqlite.rawDB != nil else { return }
    let uid = user.uid ?? ""
    let seq = nextIndexSequenceNumber
    nextIndexSequenceNumber += 1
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
      sqlite3_bind_int(stmt, 1, indexID)
      SQLitePersistence.bindUTF8(stmt, index: 2, uid)
      sqlite3_bind_int64(stmt, 3, seq)
      sqlite3_bind_int64(stmt, 4, offset.readTime.seconds)
      sqlite3_bind_int(stmt, 5, offset.readTime.nanoseconds)
      SQLitePersistence.bindUTF8(stmt, index: 6, encodedKey)
      sqlite3_bind_int(stmt, 7, offset.largestBatchID)
      try sqlite.stepDone(stmt)
    }
  }

  /// Returns the backfilled `IndexOffset` for a matching composite index and `user`, or `nil`
  /// when no matching index exists or the index has not been backfilled for `user`.
  func indexOffset(for target: Target, user: User) throws -> IndexOffset? {
    guard let matchedIndex = try matchingIndex(for: target) else {
      return nil
    }
    return try readIndexState(indexID: matchedIndex.indexID, uid: user.uid ?? "")
  }

  private func readIndexState(indexID: Int32, uid: String) throws -> IndexOffset? {
    guard sqlite.rawDB != nil else { return nil }
    let sql = """
    SELECT read_time_seconds, read_time_nanos, document_key, largest_batch_id
    FROM index_state WHERE index_id = ?1 AND uid = ?2;
    """
    return try sqlite.withPreparedStatement(sql) { stmt in
      sqlite3_bind_int(stmt, 1, indexID)
      SQLitePersistence.bindUTF8(stmt, index: 2, uid)
      guard try sqlite.stepRow(stmt) else {
        return nil
      }
      let sec = sqlite3_column_int64(stmt, 0)
      let nanos = sqlite3_column_int(stmt, 1)
      let docKey: DocumentKey
      if let rawPtr = sqlite3_column_text(stmt, 2) {
        let len = Int(sqlite3_column_bytes(stmt, 2))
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
      let batchID = sqlite3_column_int(stmt, 3)
      return IndexOffset(
        readTime: Timestamp(seconds: sec, nanoseconds: nanos),
        documentKey: docKey,
        largestBatchID: batchID
      )
    }
  }

  func updateIndexEntries(for docs: [MutableDocument], user: User) throws {
    guard sqlite.rawDB != nil, !docs.isEmpty else { return }
    guard try hasAnyIndexes() else { return }
    let uid = user.uid ?? ""
    var cacheByGroup: [RawUTF8Key: [FieldIndex]] = [:]

    let delSQL = "DELETE FROM index_entries WHERE uid = ?1 AND document_key = ?2;"
    let insSQL = """
    INSERT OR IGNORE INTO index_entries
      (index_id, uid, array_value, directional_value, document_key)
    VALUES (?1, ?2, ?3, ?4, ?5);
    """
    try sqlite.withPreparedStatement(delSQL) { delStmt in
      try sqlite.withPreparedStatement(insSQL) { insStmt in
        SQLitePersistence.bindUTF8(delStmt, index: 1, uid)
        SQLitePersistence.bindUTF8(insStmt, index: 2, uid)

        for doc in docs {
          let encodedDocKey = EncodedPath.encode(doc.key.path)
          SQLitePersistence.bindUTF8(delStmt, index: 2, encodedDocKey)
          try sqlite.stepDone(delStmt)
          sqlite3_reset(delStmt)

          guard doc.isFoundDocument else { continue }
          let group = doc.key.collectionGroup
          let groupKey = RawUTF8Key(group)
          let indexes: [FieldIndex]
          if let cached = cacheByGroup[groupKey] {
            indexes = cached
          } else {
            indexes = try fieldIndexes(for: group)
            cacheByGroup[groupKey] = indexes
          }
          guard !indexes.isEmpty else { continue }
          try insertIndexEntries(
            for: doc,
            encodedDocKey: encodedDocKey,
            indexes: indexes,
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
    SQLitePersistence.bindUTF8(insStmt, index: 5, encodedDocKey)
    for idx in indexes {
      guard let dirBytes = encodeDirectionalValue(for: doc, index: idx) else { continue }
      sqlite3_bind_int(insStmt, 1, idx.indexID)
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
    guard sqlite.rawDB != nil, !keys.isEmpty else { return }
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
          SQLitePersistence.bindUTF8(stmt, index: Int32(offset + 1), enc)
        }
        try sqlite.stepDone(stmt)
      }
      start = end
    }
  }

  func documentsMatchingIndex(for target: Target, user: User) throws -> [DocumentKey]? {
    guard sqlite.rawDB != nil else { return nil }
    guard let matchedIndex = try matchingIndex(for: target) else {
      return nil
    }
    let uid = user.uid ?? ""
    guard try (readIndexState(indexID: matchedIndex.indexID, uid: uid)) != nil else {
      return nil
    }
    let arrayValue = computeArrayValueBound(target: target, index: matchedIndex)
    guard let bounds = computeIndexBounds(target: target, index: matchedIndex) else {
      return []
    }

    let limit = target.limit.flatMap { $0 > 0 ? Int32(clamping: $0) : nil }
    let sql = buildIndexSelectSQL(
      hasLower: bounds.lower != nil,
      hasUpper: bounds.upper != nil,
      hasLimit: limit != nil
    )
    return try sqlite.withPreparedStatement(sql) { stmt in
      sqlite3_bind_int(stmt, 1, matchedIndex.indexID)
      SQLitePersistence.bindUTF8(stmt, index: 2, uid)
      SQLitePersistence.bindBlob(stmt, index: 3, arrayValue)
      var nextBind: Int32 = 4
      if let lower = bounds.lower {
        SQLitePersistence.bindBlob(stmt, index: nextBind, lower)
        nextBind += 1
      }
      if let upper = bounds.upper {
        SQLitePersistence.bindBlob(stmt, index: nextBind, upper)
        nextBind += 1
      }
      if let limit {
        sqlite3_bind_int(stmt, nextBind, limit)
      }
      var keys: [DocumentKey] = []
      try sqlite.stepRows(stmt) {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return }
        // SAFETY: SQLite keeps `rawPtr` valid for `sqlite3_column_bytes(stmt, 0)` bytes until next step.
        let resPath = try EncodedPath.decodeUTF8(
          UnsafeBufferPointer(start: rawPtr, count: Int(sqlite3_column_bytes(stmt, 0)))
        )
        keys.append(DocumentKey(path: resPath))
      }
      return keys
    }
  }

  private func buildIndexSelectSQL(hasLower: Bool, hasUpper: Bool, hasLimit: Bool) -> String {
    var whereClause = "WHERE index_id = ?1 AND uid = ?2 AND array_value = ?3"
    var nextParam = 4
    if hasLower {
      whereClause += " AND directional_value >= ?\(nextParam)"
      nextParam += 1
    }
    if hasUpper {
      whereClause += " AND directional_value < ?\(nextParam)"
      nextParam += 1
    }
    let limitClause = hasLimit ? " LIMIT ?\(nextParam)" : ""
    return """
    SELECT document_key FROM index_entries
    \(whereClause)
    ORDER BY directional_value ASC, document_key ASC\(limitClause);
    """
  }

  private func matchingIndex(for target: Target) throws -> FieldIndex? {
    guard !containsOrFilter(target.filters) else { return nil }
    let group = target.collectionGroup ?? target.path.lastSegment ?? ""
    let indexes = try fieldIndexes(for: group)
    return indexes.first(where: { TargetIndexMatcher.matches(target: target, index: $0) })
  }

  private func containsOrFilter(_ filters: [Filter]) -> Bool {
    for f in filters {
      switch f {
      case .or:
        return true
      case let .and(sub):
        if containsOrFilter(sub) { return true }
      case .field:
        continue
      }
    }
    return false
  }

  private func collectConjunctiveFieldFilters(_ filters: [Filter]) -> [(
    FieldPath,
    FilterOperator,
    FirestoreValue
  )]? {
    var out: [(FieldPath, FilterOperator, FirestoreValue)] = []
    for f in filters {
      switch f {
      case let .field(fp, op, rhs):
        out.append((fp, op, rhs))
      case let .and(sub):
        guard let nested = collectConjunctiveFieldFilters(sub) else { return nil }
        out.append(contentsOf: nested)
      case .or:
        return nil
      }
    }
    return out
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

  private func computeArrayValueBound(target: Target, index: FieldIndex) -> Data {
    guard let containsSeg = index.segments.first(where: { $0.kind == .contains }) else {
      return Data()
    }
    guard let flat = collectConjunctiveFieldFilters(target.filters) else {
      return Data()
    }
    if let ac = flat.first(where: { $0.0 == containsSeg.fieldPath && $0.1 == .arrayContains }) {
      return IndexByteEncoder.encode(ac.2, descending: false)
    }
    return Data()
  }

  /// Half-open `[lower, upper)` bounds over `index_entries.directional_value`.
  /// Returns `nil` when the query bounds are unsatisfiable (for example, `lower >= upper` or NaN
  /// inequality).
  private func computeIndexBounds(target: Target,
                                  index: FieldIndex) -> (lower: Data?, upper: Data?)? {
    guard let flat = collectConjunctiveFieldFilters(target.filters) else {
      return nil
    }
    let dirSegments = index.segments.filter { $0.kind != .contains }
    var prefix = Data()
    var segIdx = 0
    while segIdx < dirSegments.count {
      let seg = dirSegments[segIdx]
      if let eq = flat.first(where: { $0.0 == seg.fieldPath && $0.1 == .equal }) {
        prefix.append(IndexByteEncoder.encode(eq.2, descending: seg.kind == .descending))
        segIdx += 1
      } else {
        break
      }
    }

    var lower: Data? = prefix.isEmpty ? nil : prefix
    var upper: Data? = prefix.isEmpty ? nil : bytePrefixSuccessor(prefix)

    if segIdx < dirSegments.count {
      let seg = dirSegments[segIdx]
      let isDesc = (seg.kind == .descending)
      let ineqs = flat.filter {
        $0.0 == seg.fieldPath
          &&
          ($0.1 == .lessThan || $0.1 == .lessThanOrEqual || $0.1 == .greaterThan || $0
            .1 == .greaterThanOrEqual)
      }
      for (_, op, rhs) in ineqs {
        if case let .double(d) = rhs, d.isNaN {
          return nil
        }
        var bound = prefix
        bound.append(IndexByteEncoder.encode(rhs, descending: isDesc))
        let succ = bytePrefixSuccessor(bound)

        // Translate operator to half-open [lower, upper) accounting for descending bit-inversion.
        switch (op, isDesc) {
        case (.greaterThanOrEqual, false), (.lessThanOrEqual, true):
          lower = maxLower(lower, bound)
        case (.greaterThan, false), (.lessThan, true):
          if let succ {
            lower = maxLower(lower, succ)
          } else {
            return nil
          }
        case (.lessThan, false), (.greaterThan, true):
          upper = minUpper(upper, bound)
        case (.lessThanOrEqual, false), (.greaterThanOrEqual, true):
          if let succ {
            upper = minUpper(upper, succ)
          }
        default:
          break
        }
      }
    }

    if let l = lower, let u = upper, !lexLess(l, u) {
      return nil
    }
    return (lower, upper)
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

  private func lexLess(_ a: Data, _ b: Data) -> Bool {
    a.lexicographicallyPrecedes(b)
  }

  private func maxLower(_ cur: Data?, _ cand: Data) -> Data {
    guard let cur else { return cand }
    return lexLess(cur, cand) ? cand : cur
  }

  private func minUpper(_ cur: Data?, _ cand: Data) -> Data {
    guard let cur else { return cand }
    return lexLess(cand, cur) ? cand : cur
  }
}
