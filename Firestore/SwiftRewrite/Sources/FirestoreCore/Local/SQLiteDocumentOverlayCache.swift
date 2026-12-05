// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/leveldb_document_overlay_cache.{h,cc}
//   Android: firebase-firestore/.../local/SQLiteDocumentOverlayCache.java
//   Web:     packages/firestore/src/local/indexeddb_document_overlay_cache.ts
// Swift divergence: batches multi-key overlay lookups per collection via chunked `IN (...)`
// prepared statements against the `(uid, collection_path, document_id)` primary key.

import Foundation
import SQLite3

/// SQLite implementation of `DocumentOverlayCache`.
final class SQLiteDocumentOverlayCache: DocumentOverlayCache {
  private let sqlite: SQLitePersistence
  private let uid: String
  private let serializer: FirestoreSerializer

  init(sqlite: SQLitePersistence, uid: String, serializer: FirestoreSerializer) {
    self.sqlite = sqlite
    self.uid = uid
    self.serializer = serializer
  }

  func getOverlay(for key: DocumentKey) throws -> Overlay? {
    guard let db = sqlite.rawDB else { return nil }
    let sql = """
      SELECT largest_batch_id, overlay_mutation
      FROM document_overlays
      WHERE uid = ?1 AND collection_path = ?2 AND document_id = ?3;
      """
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_text(stmt, 2, EncodedPath.encode(key.collectionPath), -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_text(stmt, 3, key.documentID, -1, SQLitePersistence.transientDestructor)
    if sqlite3_step(stmt) == SQLITE_ROW {
      let batchID = sqlite3_column_int(stmt, 0)
      let ptr = sqlite3_column_blob(stmt, 1)
      let len = Int(sqlite3_column_bytes(stmt, 1))
      if let ptr, len > 0 {
        let mut = try serializer.decodeMutationBytes(Data(bytes: ptr, count: len))
        return Overlay(largestBatchID: batchID, mutation: mut)
      }
    }
    return nil
  }

  /// Batches lookups by `collection_path` using chunked `document_id IN (...)` statements.
  func getOverlays(for keys: [DocumentKey]) throws -> [DocumentKey: Overlay] {
    guard !keys.isEmpty, let db = sqlite.rawDB else { return [:] }
    var grouped: [ResourcePath: [String]] = [:]
    for key in Set(keys) {
      grouped[key.collectionPath, default: []].append(key.documentID)
    }
    var out: [DocumentKey: Overlay] = [:]
    let chunkSize = SQLitePersistence.maxBatchChunkSize
    for (collectionPath, docIDs) in grouped {
      let colEnc = EncodedPath.encode(collectionPath)
      var start = 0
      while start < docIDs.count {
        let end = min(start + chunkSize, docIDs.count)
        let slice = docIDs[start..<end]
        try fetchOverlayChunk(
          collectionPath: collectionPath,
          encodedCollection: colEnc,
          docIDs: Array(slice),
          db: db,
          into: &out
        )
        start = end
      }
    }
    return out
  }

  private func fetchOverlayChunk(
    collectionPath: ResourcePath,
    encodedCollection: String,
    docIDs: [String],
    db: OpaquePointer,
    into out: inout [DocumentKey: Overlay]
  ) throws {
    let placeholders = (0..<docIDs.count).map { "?\($0 + 3)" }.joined(separator: ", ")
    let sql = """
      SELECT document_id, largest_batch_id, overlay_mutation
      FROM document_overlays
      WHERE uid = ?1 AND collection_path = ?2 AND document_id IN (\(placeholders));
      """
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_text(stmt, 2, encodedCollection, -1, SQLitePersistence.transientDestructor)
    for (idx, docID) in docIDs.enumerated() {
      sqlite3_bind_text(stmt, Int32(idx + 3), docID, -1, SQLitePersistence.transientDestructor)
    }
    while sqlite3_step(stmt) == SQLITE_ROW {
      let docID = String(cString: sqlite3_column_text(stmt, 0))
      let batchID = sqlite3_column_int(stmt, 1)
      let ptr = sqlite3_column_blob(stmt, 2)
      let len = Int(sqlite3_column_bytes(stmt, 2))
      if let ptr, len > 0 {
        let key = DocumentKey(path: ResourcePath(collectionPath.segments + [docID]))
        let mut = try serializer.decodeMutationBytes(Data(bytes: ptr, count: len))
        out[key] = Overlay(largestBatchID: batchID, mutation: mut)
      }
    }
  }

  func saveOverlays(largestBatchID: Int32, overlays: [DocumentKey: Mutation]) throws {
    guard let db = sqlite.rawDB, !overlays.isEmpty else { return }
    let sql = """
      INSERT INTO document_overlays
        (uid, collection_path, document_id, collection_group, largest_batch_id, overlay_mutation)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6)
      ON CONFLICT(uid, collection_path, document_id) DO UPDATE SET
        collection_group = excluded.collection_group,
        largest_batch_id = excluded.largest_batch_id,
        overlay_mutation = excluded.overlay_mutation;
      """
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    for (key, mutation) in overlays {
      sqlite3_reset(stmt)
      let bytes = try serializer.encodeMutationBytes(mutation)
      sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
      sqlite3_bind_text(stmt, 2, EncodedPath.encode(key.collectionPath), -1, SQLitePersistence.transientDestructor)
      sqlite3_bind_text(stmt, 3, key.documentID, -1, SQLitePersistence.transientDestructor)
      sqlite3_bind_text(stmt, 4, key.collectionGroup, -1, SQLitePersistence.transientDestructor)
      sqlite3_bind_int(stmt, 5, largestBatchID)
      bytes.withUnsafeBytes { raw in
        _ = sqlite3_bind_blob(stmt, 6, raw.baseAddress, Int32(raw.count), SQLitePersistence.transientDestructor)
      }
      let step = sqlite3_step(stmt)
      guard step == SQLITE_DONE else {
        throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
      }
    }
  }

  func removeOverlays(forBatchID batchID: Int32) throws {
    guard let db = sqlite.rawDB else { return }
    let sql = "DELETE FROM document_overlays WHERE uid = ?1 AND largest_batch_id = ?2;"
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_int(stmt, 2, batchID)
    let step = sqlite3_step(stmt)
    guard step == SQLITE_DONE else {
      throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
    }
  }

  func getOverlays(inCollection path: ResourcePath, sinceBatchID: Int32) throws -> [DocumentKey: Overlay] {
    guard let db = sqlite.rawDB else { return [:] }
    let sql = """
      SELECT document_id, largest_batch_id, overlay_mutation
      FROM document_overlays
      WHERE uid = ?1 AND collection_path = ?2 AND largest_batch_id > ?3;
      """
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_text(stmt, 2, EncodedPath.encode(path), -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_int(stmt, 3, sinceBatchID)
    var out: [DocumentKey: Overlay] = [:]
    while sqlite3_step(stmt) == SQLITE_ROW {
      let docID = String(cString: sqlite3_column_text(stmt, 0))
      let batchID = sqlite3_column_int(stmt, 1)
      let ptr = sqlite3_column_blob(stmt, 2)
      let len = Int(sqlite3_column_bytes(stmt, 2))
      if let ptr, len > 0 {
        let key = DocumentKey(path: ResourcePath(path.segments + [docID]))
        let mut = try serializer.decodeMutationBytes(Data(bytes: ptr, count: len))
        out[key] = Overlay(largestBatchID: batchID, mutation: mut)
      }
    }
    return out
  }

  func getOverlays(inCollectionGroup group: String, sinceBatchID: Int32) throws -> [DocumentKey: Overlay] {
    guard let db = sqlite.rawDB else { return [:] }
    let sql = """
      SELECT collection_path, document_id, largest_batch_id, overlay_mutation
      FROM document_overlays
      WHERE uid = ?1 AND collection_group = ?2 AND largest_batch_id > ?3;
      """
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_text(stmt, 2, group, -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_int(stmt, 3, sinceBatchID)
    var out: [DocumentKey: Overlay] = [:]
    while sqlite3_step(stmt) == SQLITE_ROW {
      let colPath = try EncodedPath.decode(String(cString: sqlite3_column_text(stmt, 0)))
      let docID = String(cString: sqlite3_column_text(stmt, 1))
      let batchID = sqlite3_column_int(stmt, 2)
      let ptr = sqlite3_column_blob(stmt, 3)
      let len = Int(sqlite3_column_bytes(stmt, 3))
      if let ptr, len > 0 {
        let key = DocumentKey(path: ResourcePath(colPath.segments + [docID]))
        let mut = try serializer.decodeMutationBytes(Data(bytes: ptr, count: len))
        out[key] = Overlay(largestBatchID: batchID, mutation: mut)
      }
    }
    return out
  }
}
