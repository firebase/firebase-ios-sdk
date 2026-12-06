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
    let collectionGroup = doc.key.collectionGroup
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
    try sqlite.withPreparedStatement(sql) { stmt in
      try encodedPath.withCString { pathC in
        try encodedCollection.withCString { colC in
          try collectionGroup.withCString { grpC in
            try payload.withUnsafeBytes { raw in
              sqlite3_bind_text(stmt, 1, pathC, -1, SQLitePersistence.staticDestructor)
              sqlite3_bind_text(stmt, 2, colC, -1, SQLitePersistence.staticDestructor)
              sqlite3_bind_text(stmt, 3, grpC, -1, SQLitePersistence.staticDestructor)
              sqlite3_bind_int(stmt, 4, doc.state.rawValue)
              sqlite3_bind_int64(stmt, 5, readTime.seconds)
              sqlite3_bind_int(stmt, 6, readTime.nanoseconds)
              _ = sqlite3_bind_blob(stmt, 7, raw.baseAddress, Int32(raw.count), SQLitePersistence.staticDestructor)
              let step = sqlite3_step(stmt)
              guard step == SQLITE_DONE else {
                throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
              }
            }
          }
        }
      }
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
      let shouldCache = slice.count <= 16 || slice.count == chunkSize
      try sqlite.withPreparedStatement(sql, cache: shouldCache) { stmt in
        for (offset, key) in slice.enumerated() {
          let enc = EncodedPath.encode(key.path)
          sqlite3_bind_text(stmt, Int32(offset + 1), enc, -1, SQLitePersistence.transientDestructor)
        }
        let step = sqlite3_step(stmt)
        guard step == SQLITE_DONE else {
          throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
        }
      }
      start = end
    }
  }

  func get(_ key: DocumentKey) throws -> MutableDocument {
    guard sqlite.rawDB != nil else { return MutableDocument(key: key, state: .invalid) }
    let sql = "SELECT document_type, read_time_seconds, read_time_nanos, contents FROM remote_documents WHERE path = ?1;"
    let enc = EncodedPath.encode(key.path)
    return try sqlite.withPreparedStatement(sql) { stmt in
      try enc.withCString { cstr in
        sqlite3_bind_text(stmt, 1, cstr, -1, SQLitePersistence.staticDestructor)
        if sqlite3_step(stmt) == SQLITE_ROW {
          return try decodeRow(key: key, stmt: stmt, colOffset: 0)
        }
        return MutableDocument(key: key, state: .invalid)
      }
    }
  }

  /// Batches lookups into chunked `WHERE path IN (?1, ..., ?N)` queries (`O(ceil(N/500))`
  /// statements, each using the primary-key B-tree index with zero full-table scans).
  func getAll(_ keys: [DocumentKey]) throws -> [DocumentKey: MutableDocument] {
    guard !keys.isEmpty else { return [:] }
    guard sqlite.rawDB != nil else {
      var invalid: [DocumentKey: MutableDocument] = [:]
      for k in keys { invalid[k] = MutableDocument(key: k, state: .invalid) }
      return invalid
    }

    var out: [DocumentKey: MutableDocument] = [:]
    out.reserveCapacity(keys.count)
    for k in keys {
      out[k] = MutableDocument(key: k, state: .invalid)
    }

    let uniqueKeys = keys.count == 1 ? keys : Array(Set(keys))
    let chunkSize = SQLitePersistence.maxBatchChunkSize
    var start = 0
    while start < uniqueKeys.count {
      let end = min(start + chunkSize, uniqueKeys.count)
      try fetchChunk(uniqueKeys[start..<end], into: &out)
      start = end
    }
    return out
  }

  private func fetchChunk(
    _ chunk: ArraySlice<DocumentKey>,
    into out: inout [DocumentKey: MutableDocument]
  ) throws {
    let placeholders = (1...chunk.count).map { "?\($0)" }.joined(separator: ", ")
    let sql = """
      SELECT path, document_type, read_time_seconds, read_time_nanos, contents
      FROM remote_documents
      WHERE path IN (\(placeholders));
      """
    let shouldCache = chunk.count <= 16 || chunk.count == SQLitePersistence.maxBatchChunkSize
    try sqlite.withPreparedStatement(sql, cache: shouldCache) { stmt in
      for (offset, key) in chunk.enumerated() {
        let enc = EncodedPath.encode(key.path)
        sqlite3_bind_text(stmt, Int32(offset + 1), enc, -1, SQLitePersistence.transientDestructor)
      }
      while sqlite3_step(stmt) == SQLITE_ROW {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { continue }
        let byteCount = Int(sqlite3_column_bytes(stmt, 0))
        let resPath = try EncodedPath.decodeUTF8(UnsafeBufferPointer(start: rawPtr, count: byteCount))
        let key = DocumentKey(path: resPath)
        out[key] = try decodeRow(key: key, stmt: stmt, colOffset: 1)
      }
    }
  }

  func getDocumentsInCollection(
    _ path: ResourcePath,
    sinceReadTime: SnapshotVersion
  ) throws -> [DocumentKey: MutableDocument] {
    guard sqlite.rawDB != nil else { return [:] }
    let colEnc = EncodedPath.encode(path)
    let sql: String
    if sinceReadTime == .zero {
      sql = """
        SELECT path, document_type, read_time_seconds, read_time_nanos, contents
        FROM remote_documents
        WHERE collection_path = ?1 AND document_type = 1;
        """
    } else {
      sql = """
        SELECT path, document_type, read_time_seconds, read_time_nanos, contents
        FROM remote_documents
        WHERE collection_path = ?1
          AND (read_time_seconds, read_time_nanos) > (?2, ?3);
        """
    }
    let prefixUTF8Count = colEnc.utf8.count
    let parentSegments = path.segments
    return try sqlite.withPreparedStatement(sql) { stmt in
      try colEnc.withCString { colC in
        sqlite3_bind_text(stmt, 1, colC, -1, SQLitePersistence.staticDestructor)
        if sinceReadTime != .zero {
          sqlite3_bind_int64(stmt, 2, sinceReadTime.seconds)
          sqlite3_bind_int(stmt, 3, sinceReadTime.nanoseconds)
        }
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
    }
  }

  func getDocumentsInCollectionGroup(
    _ collectionGroup: String,
    sinceReadTime: SnapshotVersion
  ) throws -> [DocumentKey: MutableDocument] {
    guard sqlite.rawDB != nil else { return [:] }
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
          AND (read_time_seconds, read_time_nanos) > (?2, ?3);
        """
    }
    return try sqlite.withPreparedStatement(sql) { stmt in
      try collectionGroup.withCString { grpC in
        sqlite3_bind_text(stmt, 1, grpC, -1, SQLitePersistence.staticDestructor)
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
    }
  }

  func allKeys() throws -> [DocumentKey] {
    guard sqlite.rawDB != nil else { return [] }
    let sql = "SELECT path FROM remote_documents WHERE path >= '';"
    return try sqlite.withPreparedStatement(sql) { stmt in
      var out: [DocumentKey] = []
      while sqlite3_step(stmt) == SQLITE_ROW {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { continue }
        let byteCount = Int(sqlite3_column_bytes(stmt, 0))
        out.append(DocumentKey(path: try EncodedPath.decodeUTF8(UnsafeBufferPointer(start: rawPtr, count: byteCount))))
      }
      return out
    }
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
