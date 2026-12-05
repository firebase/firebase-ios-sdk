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

  init(sqlite: SQLitePersistence, localSerializer: LocalSerializer) {
    self.sqlite = sqlite
    self.localSerializer = localSerializer
  }

  func addFieldIndex(_ index: FieldIndex) throws {
    guard let db = sqlite.rawDB else { return }
    let blob = localSerializer.encodeFieldIndex(index)
    let sql = "INSERT INTO index_configuration (collection_group, index_proto) VALUES (?1, ?2);"
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, index.collectionGroup, -1, SQLitePersistence.transientDestructor)
    blob.withUnsafeBytes { raw in
      _ = sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), SQLitePersistence.transientDestructor)
    }
    let step = sqlite3_step(stmt)
    guard step == SQLITE_DONE else {
      throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
    }
  }

  func fieldIndexes(for collectionGroup: String) throws -> [FieldIndex] {
    guard let db = sqlite.rawDB else { return [] }
    let sql = "SELECT index_id, index_proto FROM index_configuration WHERE collection_group = ?1;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, collectionGroup, -1, SQLitePersistence.transientDestructor)
    var out: [FieldIndex] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      let id = sqlite3_column_int(stmt, 0)
      if let ptr = sqlite3_column_blob(stmt, 1) {
        let len = Int(sqlite3_column_bytes(stmt, 1))
        if len > 0 {
          out.append(try localSerializer.decodeFieldIndex(Data(bytes: ptr, count: len), indexID: id))
        }
      }
    }
    return out
  }

  func configuredCollectionGroups() throws -> [String] {
    guard let db = sqlite.rawDB else { return [] }
    let sql = "SELECT DISTINCT collection_group FROM index_configuration WHERE collection_group >= '';"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }
    var groups: [String] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      groups.append(String(cString: sqlite3_column_text(stmt, 0)))
    }
    return groups
  }

  func updateIndexEntries(for docs: [MutableDocument], user: User) throws {
    guard let db = sqlite.rawDB, !docs.isEmpty else { return }
    let uid = user.uid ?? ""
    var cacheByGroup: [String: [FieldIndex]] = [:]

    let delSQL = "DELETE FROM index_entries WHERE uid = ?1 AND document_key = ?2;"
    var delStmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, delSQL, -1, &delStmt, nil) == SQLITE_OK, let delStmt else { return }
    defer { sqlite3_finalize(delStmt) }

    let insSQL = """
      INSERT OR IGNORE INTO index_entries (index_id, uid, array_value, directional_value, document_key)
      VALUES (?1, ?2, ?3, ?4, ?5);
      """
    var insStmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, insSQL, -1, &insStmt, nil) == SQLITE_OK, let insStmt else { return }
    defer { sqlite3_finalize(insStmt) }

    for doc in docs {
      let encodedDocKey = EncodedPath.encode(doc.key.path)
      sqlite3_reset(delStmt)
      sqlite3_bind_text(delStmt, 1, uid, -1, SQLitePersistence.transientDestructor)
      sqlite3_bind_text(delStmt, 2, encodedDocKey, -1, SQLitePersistence.transientDestructor)
      _ = sqlite3_step(delStmt)

      guard doc.isFoundDocument else { continue }
      let group = doc.key.collectionGroup
      let indexes: [FieldIndex]
      if let cached = cacheByGroup[group] {
        indexes = cached
      } else {
        indexes = try fieldIndexes(for: group)
        cacheByGroup[group] = indexes
      }
      for idx in indexes {
        guard let dirBytes = encodeDirectionalValue(for: doc, index: idx) else { continue }
        sqlite3_reset(insStmt)
        sqlite3_bind_int(insStmt, 1, idx.indexID)
        sqlite3_bind_text(insStmt, 2, uid, -1, SQLitePersistence.transientDestructor)
        sqlite3_bind_zeroblob(insStmt, 3, 0)
        dirBytes.withUnsafeBytes { raw in
          _ = sqlite3_bind_blob(insStmt, 4, raw.baseAddress, Int32(raw.count), SQLitePersistence.transientDestructor)
        }
        sqlite3_bind_text(insStmt, 5, encodedDocKey, -1, SQLitePersistence.transientDestructor)
        _ = sqlite3_step(insStmt)
      }
    }
  }

  func documentsMatchingIndex(for target: Target, user: User) throws -> [DocumentKey]? {
    guard let db = sqlite.rawDB else { return nil }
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
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_int(stmt, 1, matchedIndex.indexID)
    sqlite3_bind_text(stmt, 2, uid, -1, SQLitePersistence.transientDestructor)
    if let upperPrefix {
      prefix.withUnsafeBytes { raw in
        _ = sqlite3_bind_blob(stmt, 3, raw.baseAddress, Int32(raw.count), SQLitePersistence.transientDestructor)
      }
      upperPrefix.withUnsafeBytes { raw in
        _ = sqlite3_bind_blob(stmt, 4, raw.baseAddress, Int32(raw.count), SQLitePersistence.transientDestructor)
      }
    }
    var keys: [DocumentKey] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      let pathStr = String(cString: sqlite3_column_text(stmt, 0))
      keys.append(DocumentKey(path: try EncodedPath.decode(pathStr)))
    }
    return keys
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
