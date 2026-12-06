// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/leveldb_remote_document_cache.{h,cc}
//   Android: firebase-firestore/.../local/SQLiteRemoteDocumentCache.java
//   Web:     packages/firestore/src/local/indexeddb_remote_document_cache.ts
// Swift divergence: uses chunked `IN (?1, ..., ?N)` prepared statements (chunks of 500) and
// `LocalSerializer` binary protobuf payloads via `libsqlite3`.

import Foundation
import SQLite3

/// SQLite implementation of `RemoteDocumentCache`.
final class SQLiteRemoteDocumentCache: RemoteDocumentCache {
  private let sqlite: SQLitePersistence
  private let localSerializer: LocalSerializer

  init(sqlite: SQLitePersistence, localSerializer: LocalSerializer) {
    self.sqlite = sqlite
    self.localSerializer = localSerializer
  }

  func add(_ doc: MutableDocument, readTime: SnapshotVersion) throws {
    guard let db = sqlite.rawDB else {
      throw SQLiteError.execFailed(code: SQLITE_MISUSE, message: "DB closed", sql: "add")
    }
    let encodedPath = EncodedPath.encode(doc.key.path)
    let encodedCollection = EncodedPath.encode(doc.key.collectionPath)
    let payload = try localSerializer.encodeMaybeDocument(doc)

    let sql = """
      INSERT INTO remote_documents
        (path, collection_path, collection_group, document_type, read_time_seconds, read_time_nanos, contents)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
      ON CONFLICT(path) DO UPDATE SET
        collection_path = excluded.collection_path,
        collection_group = excluded.collection_group,
        document_type = excluded.document_type,
        read_time_seconds = excluded.read_time_seconds,
        read_time_nanos = excluded.read_time_nanos,
        contents = excluded.contents;
      """
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }

    sqlite3_bind_text(stmt, 1, encodedPath, -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_text(stmt, 2, encodedCollection, -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_text(stmt, 3, doc.key.collectionGroup, -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_int(stmt, 4, doc.state.rawValue)
    sqlite3_bind_int64(stmt, 5, readTime.seconds)
    sqlite3_bind_int(stmt, 6, readTime.nanoseconds)
    payload.withUnsafeBytes { raw in
      _ = sqlite3_bind_blob(stmt, 7, raw.baseAddress, Int32(raw.count), SQLitePersistence.transientDestructor)
    }
    let step = sqlite3_step(stmt)
    guard step == SQLITE_DONE else {
      throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
    }
  }

  func removeAll(_ keys: [DocumentKey]) throws {
    guard !keys.isEmpty, let db = sqlite.rawDB else { return }
    let chunkSize = SQLitePersistence.maxBatchChunkSize
    var start = 0
    while start < keys.count {
      let end = min(start + chunkSize, keys.count)
      let slice = keys[start..<end]
      let placeholders = (1...slice.count).map { "?\($0)" }.joined(separator: ", ")
      let sql = "DELETE FROM remote_documents WHERE path IN (\(placeholders));"
      var stmt: OpaquePointer?
      let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
      guard rc == SQLITE_OK, let stmt else {
        throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
      }
      defer { sqlite3_finalize(stmt) }
      for (offset, key) in slice.enumerated() {
        let enc = EncodedPath.encode(key.path)
        sqlite3_bind_text(stmt, Int32(offset + 1), enc, -1, SQLitePersistence.transientDestructor)
      }
      let step = sqlite3_step(stmt)
      guard step == SQLITE_DONE else {
        throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
      }
      start = end
    }
  }

  func get(_ key: DocumentKey) throws -> MutableDocument {
    guard let db = sqlite.rawDB else { return MutableDocument(key: key, state: .invalid) }
    let sql = "SELECT document_type, read_time_seconds, read_time_nanos, contents FROM remote_documents WHERE path = ?1;"
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    let enc = EncodedPath.encode(key.path)
    sqlite3_bind_text(stmt, 1, enc, -1, SQLitePersistence.transientDestructor)
    if sqlite3_step(stmt) == SQLITE_ROW {
      return try decodeRow(key: key, stmt: stmt, colOffset: 0)
    }
    return MutableDocument(key: key, state: .invalid)
  }

  /// Batches lookups into chunked `WHERE path IN (?1, ..., ?N)` queries (`O(ceil(N/500))`
  /// statements, each using the primary-key B-tree index with zero full-table scans).
  func getAll(_ keys: [DocumentKey]) throws -> [DocumentKey: MutableDocument] {
    guard !keys.isEmpty else { return [:] }
    guard let db = sqlite.rawDB else {
      var invalid: [DocumentKey: MutableDocument] = [:]
      for k in keys { invalid[k] = MutableDocument(key: k, state: .invalid) }
      return invalid
    }

    var out: [DocumentKey: MutableDocument] = [:]
    out.reserveCapacity(keys.count)
    for k in keys {
      out[k] = MutableDocument(key: k, state: .invalid)
    }

    let uniqueKeys = Array(Set(keys))
    let chunkSize = SQLitePersistence.maxBatchChunkSize
    var start = 0
    while start < uniqueKeys.count {
      let end = min(start + chunkSize, uniqueKeys.count)
      let slice = uniqueKeys[start..<end]
      try fetchChunk(Array(slice), db: db, into: &out)
      start = end
    }
    return out
  }

  private func fetchChunk(
    _ chunk: [DocumentKey],
    db: OpaquePointer,
    into out: inout [DocumentKey: MutableDocument]
  ) throws {
    let placeholders = (1...chunk.count).map { "?\($0)" }.joined(separator: ", ")
    let sql = """
      SELECT path, document_type, read_time_seconds, read_time_nanos, contents
      FROM remote_documents
      WHERE path IN (\(placeholders));
      """
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    for (offset, key) in chunk.enumerated() {
      let enc = EncodedPath.encode(key.path)
      sqlite3_bind_text(stmt, Int32(offset + 1), enc, -1, SQLitePersistence.transientDestructor)
    }
    while sqlite3_step(stmt) == SQLITE_ROW {
      let pathStr = String(cString: sqlite3_column_text(stmt, 0))
      let key = DocumentKey(path: try EncodedPath.decode(pathStr))
      out[key] = try decodeRow(key: key, stmt: stmt, colOffset: 1)
    }
  }

  func getDocumentsInCollection(
    _ path: ResourcePath,
    sinceReadTime: SnapshotVersion
  ) throws -> [DocumentKey: MutableDocument] {
    guard let db = sqlite.rawDB else { return [:] }
    let colEnc = EncodedPath.encode(path)
    let sql: String
    if sinceReadTime == .zero {
      sql = """
        SELECT path, document_type, read_time_seconds, read_time_nanos, contents
        FROM remote_documents
        WHERE collection_path = ?1;
        """
    } else {
      sql = """
        SELECT path, document_type, read_time_seconds, read_time_nanos, contents
        FROM remote_documents
        WHERE collection_path = ?1
          AND (read_time_seconds > ?2 OR (read_time_seconds = ?2 AND read_time_nanos > ?3));
        """
    }
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, colEnc, -1, SQLitePersistence.transientDestructor)
    if sinceReadTime != .zero {
      sqlite3_bind_int64(stmt, 2, sinceReadTime.seconds)
      sqlite3_bind_int(stmt, 3, sinceReadTime.nanoseconds)
    }
    let prefixUTF8Count = colEnc.utf8.count
    let parentSegments = path.segments
    var out: [DocumentKey: MutableDocument] = [:]
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard let rawPtr = sqlite3_column_text(stmt, 0) else { continue }
      let byteCount = Int(sqlite3_column_bytes(stmt, 0))
      let buf = UnsafeBufferPointer(start: rawPtr, count: byteCount)
      let key = try EncodedPath.decodeDocumentKey(
        buf,
        knownCollectionPrefixUTF8: prefixUTF8Count,
        parentSegments: parentSegments
      )
      out[key] = try decodeRow(key: key, stmt: stmt, colOffset: 1)
    }
    return out
  }

  func getDocumentsInCollectionGroup(
    _ collectionGroup: String,
    sinceReadTime: SnapshotVersion
  ) throws -> [DocumentKey: MutableDocument] {
    guard let db = sqlite.rawDB else { return [:] }
    let sql: String
    if sinceReadTime == .zero {
      sql = """
        SELECT path, document_type, read_time_seconds, read_time_nanos, contents
        FROM remote_documents
        WHERE collection_group = ?1;
        """
    } else {
      sql = """
        SELECT path, document_type, read_time_seconds, read_time_nanos, contents
        FROM remote_documents
        WHERE collection_group = ?1
          AND (read_time_seconds > ?2 OR (read_time_seconds = ?2 AND read_time_nanos > ?3));
        """
    }
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, collectionGroup, -1, SQLitePersistence.transientDestructor)
    if sinceReadTime != .zero {
      sqlite3_bind_int64(stmt, 2, sinceReadTime.seconds)
      sqlite3_bind_int(stmt, 3, sinceReadTime.nanoseconds)
    }
    var out: [DocumentKey: MutableDocument] = [:]
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard let rawPtr = sqlite3_column_text(stmt, 0) else { continue }
      let byteCount = Int(sqlite3_column_bytes(stmt, 0))
      let resPath = try EncodedPath.decodeUTF8(UnsafeBufferPointer(start: rawPtr, count: byteCount))
      let key = DocumentKey(path: resPath)
      out[key] = try decodeRow(key: key, stmt: stmt, colOffset: 1)
    }
    return out
  }

  func allKeys() throws -> [DocumentKey] {
    guard let db = sqlite.rawDB else { return [] }
    let sql = "SELECT path FROM remote_documents WHERE path >= '';"
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    var out: [DocumentKey] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      guard let rawPtr = sqlite3_column_text(stmt, 0) else { continue }
      let byteCount = Int(sqlite3_column_bytes(stmt, 0))
      out.append(DocumentKey(path: try EncodedPath.decodeUTF8(UnsafeBufferPointer(start: rawPtr, count: byteCount))))
    }
    return out
  }

  private func decodeRow(key: DocumentKey, stmt: OpaquePointer, colOffset: Int32) throws -> MutableDocument {
    let typeRaw = sqlite3_column_int(stmt, colOffset)
    let readSec = sqlite3_column_int64(stmt, colOffset + 1)
    let readNanos = sqlite3_column_int(stmt, colOffset + 2)
    let state = MutableDocument.State(rawValue: typeRaw) ?? .invalid
    let readTime = Timestamp(seconds: readSec, nanoseconds: readNanos)

    let blobPtr = sqlite3_column_blob(stmt, colOffset + 3)
    let blobLen = Int(sqlite3_column_bytes(stmt, colOffset + 3))
    guard let blobPtr, blobLen > 0 else {
      return MutableDocument(key: key, state: state, version: .zero, readTime: readTime)
    }
    return try localSerializer.decodeMaybeDocument(
      Data(bytes: blobPtr, count: blobLen),
      key: key,
      state: state,
      readTime: readTime
    )
  }
}
