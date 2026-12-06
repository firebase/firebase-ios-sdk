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
                dirBytes.withUnsafeBytes { raw in
                  _ = sqlite3_bind_blob(insStmt, 4, raw.baseAddress, Int32(raw.count), SQLitePersistence.staticDestructor)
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

  func documentsMatchingIndex(for target: Target, user: User) throws -> [DocumentKey]? {
    guard sqlite.rawDB != nil else { return nil }
    let group = target.collectionGroup ?? target.path.lastSegment ?? ""
    let indexes = try fieldIndexes(for: group)
    guard let matchedIndex = indexes.first(where: { TargetIndexMatcher.matches(target: target, index: $0) }) else {
      return nil
    }
    let uid = user.uid ?? ""
    let (prefix, upperPrefix) = computeEqualityPrefixBounds(target: target, index: matchedIndex)

    let sql: String
    if upperPrefix != nil {
      sql = """
        SELECT document_key FROM index_entries
        WHERE index_id = ?1 AND uid = ?2 AND array_value = X''
          AND directional_value >= ?3 AND directional_value < ?4;
        """
    } else {
      sql = """
        SELECT document_key FROM index_entries
        WHERE index_id = ?1 AND uid = ?2 AND array_value = X'';
        """
    }
    return try sqlite.withPreparedStatement(sql) { stmt in
      try uid.withCString { uidC in
        sqlite3_bind_int(stmt, 1, matchedIndex.indexID)
        sqlite3_bind_text(stmt, 2, uidC, -1, SQLitePersistence.staticDestructor)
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
        if let upperPrefix {
          return try prefix.withUnsafeBytes { pRaw in
            try upperPrefix.withUnsafeBytes { uRaw in
              _ = sqlite3_bind_blob(stmt, 3, pRaw.baseAddress, Int32(pRaw.count), SQLitePersistence.staticDestructor)
              _ = sqlite3_bind_blob(stmt, 4, uRaw.baseAddress, Int32(uRaw.count), SQLitePersistence.staticDestructor)
              return try stepKeys()
            }
          }
        }
        return try stepKeys()
      }
    }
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

  private func computeEqualityPrefixBounds(target: Target, index: FieldIndex) -> (Data, Data?) {
    let flat = target.filters.flatMap { $0.flattenedFieldFilters() }
    var prefix = Data()
    for seg in index.segments where seg.kind != .contains {
      if let eq = flat.first(where: { $0.0 == seg.fieldPath && $0.1 == .equal }) {
        prefix.append(IndexByteEncoder.encode(eq.2, descending: seg.kind == .descending))
      } else {
        break
      }
    }
    guard !prefix.isEmpty else { return (prefix, nil) }
    var up = Array(prefix)
    var carried = false
    for i in stride(from: up.count - 1, through: 0, by: -1) {
      if up[i] < 0xFF {
        up[i] &+= 1
        carried = true
        break
      } else {
        up[i] = 0
      }
    }
    return (prefix, carried ? Data(up) : nil)
  }
}
