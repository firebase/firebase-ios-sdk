// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/leveldb_index_manager.{h,cc}
//   Android: firebase-firestore/.../local/SQLiteIndexManager.java
//   Web:     packages/firestore/src/local/indexeddb_index_manager.ts
// Swift divergence: serializes `FieldIndex` configurations as protobuf bytes via `LocalSerializer`
// and evaluates ordered directional byte-prefix ranges over `index_entries`.

import Foundation
import SQLite3

/// SQLite composite index manager (`index_configuration`, `index_state`, `index_entries`).
final class SQLiteIndexManager {
  private let sqlite: SQLitePersistence
  private let localSerializer: LocalSerializer
  private var cachedRollbackGen: Int = -1
  private var hasAnyIndexesCache: Bool?
  private var indexesByGroupCache: [String: [FieldIndex]] = [:]

  init(sqlite: SQLitePersistence, localSerializer: LocalSerializer) {
    self.sqlite = sqlite
    self.localSerializer = localSerializer
    self.cachedRollbackGen = sqlite.rollbackGeneration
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
      sqlite3_step(stmt) == SQLITE_ROW
    }
    hasAnyIndexesCache = exists
    return exists
  }

  func addFieldIndex(_ index: FieldIndex) throws {
    guard let db = sqlite.rawDB else { return }
    let blob = localSerializer.encodeFieldIndex(index)
    let sql = "INSERT INTO index_configuration (collection_group, index_proto) VALUES (?1, ?2);"
    try sqlite.withPreparedStatement(sql) { stmt in
      try index.collectionGroup.withCString { grpC in
        try blob.withUnsafeBytes { raw in
          sqlite3_bind_text(stmt, 1, grpC, -1, SQLitePersistence.staticDestructor)
          _ = sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), SQLitePersistence.staticDestructor)
          let step = sqlite3_step(stmt)
          guard step == SQLITE_DONE else {
            throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
          }
        }
      }
    }
    syncCacheWithRollbackGeneration()
    hasAnyIndexesCache = true
    indexesByGroupCache.removeValue(forKey: index.collectionGroup)
  }

  func fieldIndexes(for collectionGroup: String) throws -> [FieldIndex] {
    guard sqlite.rawDB != nil else { return [] }
    guard try hasAnyIndexes() else { return [] }
    if let cached = indexesByGroupCache[collectionGroup] {
      return cached
    }
    let sql = "SELECT index_id, index_proto FROM index_configuration WHERE collection_group = ?1;"
    let out: [FieldIndex] = try sqlite.withPreparedStatement(sql) { stmt in
      try collectionGroup.withCString { grpC in
        sqlite3_bind_text(stmt, 1, grpC, -1, SQLitePersistence.staticDestructor)
        var result: [FieldIndex] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
          let id = sqlite3_column_int(stmt, 0)
          if let ptr = sqlite3_column_blob(stmt, 1) {
            let len = Int(sqlite3_column_bytes(stmt, 1))
            if len > 0 {
              result.append(try localSerializer.decodeFieldIndex(Data(bytes: ptr, count: len), indexID: id))
            }
          }
        }
        return result
      }
    }
    indexesByGroupCache[collectionGroup] = out
    return out
  }

  func configuredCollectionGroups() throws -> [String] {
    guard sqlite.rawDB != nil, try hasAnyIndexes() else { return [] }
    let sql = "SELECT DISTINCT collection_group FROM index_configuration WHERE collection_group >= '';"
    return try sqlite.withPreparedStatement(sql) { stmt in
      var groups: [String] = []
      while sqlite3_step(stmt) == SQLITE_ROW {
        groups.append(String(cString: sqlite3_column_text(stmt, 0)))
      }
      return groups
    }
  }

  func updateIndexEntries(for docs: [MutableDocument], user: User) throws {
    guard sqlite.rawDB != nil, !docs.isEmpty else { return }
    guard try hasAnyIndexes() else { return }
    let uid = user.uid ?? ""
    var cacheByGroup: [String: [FieldIndex]] = [:]

    let delSQL = "DELETE FROM index_entries WHERE uid = ?1 AND document_key = ?2;"
    let insSQL = """
      INSERT OR IGNORE INTO index_entries (index_id, uid, array_value, directional_value, document_key)
      VALUES (?1, ?2, ?3, ?4, ?5);
      """
    try sqlite.withPreparedStatement(delSQL) { delStmt in
      try sqlite.withPreparedStatement(insSQL) { insStmt in
        try uid.withCString { uidC in
          sqlite3_bind_text(delStmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
          sqlite3_bind_text(insStmt, 2, uidC, -1, SQLitePersistence.staticDestructor)
          sqlite3_bind_zeroblob(insStmt, 3, 0)

          for doc in docs {
            let encodedDocKey = EncodedPath.encode(doc.key.path)
            encodedDocKey.withCString { keyC in
              sqlite3_bind_text(delStmt, 2, keyC, -1, SQLitePersistence.staticDestructor)
              _ = sqlite3_step(delStmt)
              sqlite3_reset(delStmt)
            }

            guard doc.isFoundDocument else { continue }
            let group = doc.key.collectionGroup
            let indexes: [FieldIndex]
            if let cached = cacheByGroup[group] {
              indexes = cached
            } else {
              indexes = try fieldIndexes(for: group)
              cacheByGroup[group] = indexes
            }
            guard !indexes.isEmpty else { continue }
            encodedDocKey.withCString { keyC in
              sqlite3_bind_text(insStmt, 5, keyC, -1, SQLitePersistence.staticDestructor)
              for idx in indexes {
                guard let dirBytes = encodeDirectionalValue(for: doc, index: idx) else { continue }
                sqlite3_bind_int(insStmt, 1, idx.indexID)
                let arrayValues = encodeArrayValues(for: doc, index: idx)
                guard !arrayValues.isEmpty else { continue }
                dirBytes.withUnsafeBytes { dirRaw in
                  _ = sqlite3_bind_blob(insStmt, 4, dirRaw.baseAddress, Int32(dirRaw.count), SQLitePersistence.staticDestructor)
                  for arrBytes in arrayValues {
                    if arrBytes.isEmpty {
                      sqlite3_bind_zeroblob(insStmt, 3, 0)
                      _ = sqlite3_step(insStmt)
                      sqlite3_reset(insStmt)
                    } else {
                      arrBytes.withUnsafeBytes { arrRaw in
                        _ = sqlite3_bind_blob(insStmt, 3, arrRaw.baseAddress, Int32(arrRaw.count), SQLitePersistence.staticDestructor)
                        _ = sqlite3_step(insStmt)
                        sqlite3_reset(insStmt)
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  }

  func documentsMatchingIndex(for target: Target, user: User) throws -> [DocumentKey]? {
    guard sqlite.rawDB != nil else { return nil }
    let group = target.collectionGroup ?? target.path.lastSegment ?? ""
    let indexes = try fieldIndexes(for: group)
    guard let matchedIndex = indexes.first(where: { TargetIndexMatcher.matches(target: target, index: $0) }) else {
      return nil
    }
    let uid = user.uid ?? ""
    let arrayValue = computeArrayValueBound(target: target, index: matchedIndex)
    guard let bounds = computeIndexBounds(target: target, index: matchedIndex) else {
      return []
    }

    let sql: String
    switch (bounds.lower != nil, bounds.upper != nil) {
    case (true, true):
      sql = """
        SELECT document_key FROM index_entries
        WHERE index_id = ?1 AND uid = ?2 AND array_value = ?3
          AND directional_value >= ?4 AND directional_value < ?5
        ORDER BY directional_value ASC, document_key ASC;
        """
    case (true, false):
      sql = """
        SELECT document_key FROM index_entries
        WHERE index_id = ?1 AND uid = ?2 AND array_value = ?3
          AND directional_value >= ?4
        ORDER BY directional_value ASC, document_key ASC;
        """
    case (false, true):
      sql = """
        SELECT document_key FROM index_entries
        WHERE index_id = ?1 AND uid = ?2 AND array_value = ?3
          AND directional_value < ?4
        ORDER BY directional_value ASC, document_key ASC;
        """
    case (false, false):
      sql = """
        SELECT document_key FROM index_entries
        WHERE index_id = ?1 AND uid = ?2 AND array_value = ?3
        ORDER BY directional_value ASC, document_key ASC;
        """
    }
    return try sqlite.withPreparedStatement(sql) { stmt in
      try uid.withCString { uidC in
        sqlite3_bind_int(stmt, 1, matchedIndex.indexID)
        sqlite3_bind_text(stmt, 2, uidC, -1, SQLitePersistence.staticDestructor)
        return try arrayValue.withUnsafeBytes { arrRaw in
          if arrayValue.isEmpty {
            sqlite3_bind_zeroblob(stmt, 3, 0)
          } else {
            _ = sqlite3_bind_blob(stmt, 3, arrRaw.baseAddress, Int32(arrRaw.count), SQLitePersistence.staticDestructor)
          }
          func stepKeys() throws -> [DocumentKey] {
            var keys: [DocumentKey] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
              guard let rawPtr = sqlite3_column_text(stmt, 0) else { continue }
              let resPath = try EncodedPath.decodeUTF8(
                UnsafeBufferPointer(start: rawPtr, count: Int(sqlite3_column_bytes(stmt, 0))))
              keys.append(DocumentKey(path: resPath))
            }
            return keys
          }
          if let lower = bounds.lower, let upper = bounds.upper {
            return try lower.withUnsafeBytes { lRaw in
              try upper.withUnsafeBytes { uRaw in
                _ = sqlite3_bind_blob(stmt, 4, lRaw.baseAddress, Int32(lRaw.count), SQLitePersistence.staticDestructor)
                _ = sqlite3_bind_blob(stmt, 5, uRaw.baseAddress, Int32(uRaw.count), SQLitePersistence.staticDestructor)
                return try stepKeys()
              }
            }
          } else if let lower = bounds.lower {
            return try lower.withUnsafeBytes { lRaw in
              _ = sqlite3_bind_blob(stmt, 4, lRaw.baseAddress, Int32(lRaw.count), SQLitePersistence.staticDestructor)
              return try stepKeys()
            }
          } else if let upper = bounds.upper {
            return try upper.withUnsafeBytes { uRaw in
              _ = sqlite3_bind_blob(stmt, 4, uRaw.baseAddress, Int32(uRaw.count), SQLitePersistence.staticDestructor)
              return try stepKeys()
            }
          }
          return try stepKeys()
        }
      }
    }
  }

  private func encodeArrayValues(for doc: MutableDocument, index: FieldIndex) -> [Data] {
    guard let containsSeg = index.segments.first(where: { $0.kind == .contains }) else {
      return [Data()]
    }
    guard case .array(let elems) = doc.data.value(for: containsSeg.fieldPath), !elems.isEmpty else {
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
    let flat = target.filters.flatMap { $0.flattenedFieldFilters() }
    if let ac = flat.first(where: { $0.0 == containsSeg.fieldPath && $0.1 == .arrayContains }) {
      return IndexByteEncoder.encode(ac.2, descending: false)
    }
    return Data()
  }

  /// Half-open `[lower, upper)` bounds over `index_entries.directional_value`.
  /// Returns `nil` when the query bounds are unsatisfiable (for example, `lower >= upper` or NaN inequality).
  private func computeIndexBounds(target: Target, index: FieldIndex) -> (lower: Data?, upper: Data?)? {
    let flat = target.filters.flatMap { $0.flattenedFieldFilters() }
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
          && ($0.1 == .lessThan || $0.1 == .lessThanOrEqual || $0.1 == .greaterThan || $0.1 == .greaterThanOrEqual)
      }
      for (_, op, rhs) in ineqs {
        if case .double(let d) = rhs, d.isNaN {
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
