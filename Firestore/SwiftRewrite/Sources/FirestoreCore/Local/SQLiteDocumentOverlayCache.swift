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

  func hasOverlays() throws -> Bool {
    try sqlite.hasOverlays(forUID: uid)
  }

  func getOverlay(for key: DocumentKey) throws -> Overlay? {
    guard sqlite.rawDB != nil, try hasOverlays() else { return nil }
    let sql = """
      SELECT largest_batch_id, overlay_mutation
      FROM document_overlays
      WHERE uid = ?1 AND collection_path = ?2 AND document_id = ?3;
      """
    let colEnc = EncodedPath.encode(key.collectionPath)
    let docID = key.documentID
    return try sqlite.withPreparedStatement(sql) { stmt in
      try uid.withCString { uidC in
        try colEnc.withCString { colC in
          try docID.withCString { docC in
            sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
            sqlite3_bind_text(stmt, 2, colC, -1, SQLitePersistence.staticDestructor)
            sqlite3_bind_text(stmt, 3, docC, -1, SQLitePersistence.staticDestructor)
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
        }
      }
    }
  }

  /// Batches lookups by `collection_path` using chunked `document_id IN (...)` statements.
  func getOverlays(for keys: [DocumentKey]) throws -> [DocumentKey: Overlay] {
    guard !keys.isEmpty, sqlite.rawDB != nil, try hasOverlays() else { return [:] }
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
        try fetchOverlayChunk(
          collectionPath: collectionPath,
          encodedCollection: colEnc,
          docIDs: docIDs[start..<end],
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
    docIDs: ArraySlice<String>,
    into out: inout [DocumentKey: Overlay]
  ) throws {
    let placeholders = (0..<docIDs.count).map { "?\($0 + 3)" }.joined(separator: ", ")
    let sql = """
      SELECT document_id, largest_batch_id, overlay_mutation
      FROM document_overlays
      WHERE uid = ?1 AND collection_path = ?2 AND document_id IN (\(placeholders));
      """
    let shouldCache = docIDs.count <= 16 || docIDs.count == SQLitePersistence.maxBatchChunkSize
    try sqlite.withPreparedStatement(sql, cache: shouldCache) { stmt in
      try uid.withCString { uidC in
        try encodedCollection.withCString { colC in
          sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
          sqlite3_bind_text(stmt, 2, colC, -1, SQLitePersistence.staticDestructor)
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
    try sqlite.withPreparedStatement(sql) { stmt in
      try uid.withCString { uidC in
        sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
        sqlite3_bind_int(stmt, 5, largestBatchID)
        for (key, mutation) in overlays {
          let bytes = try serializer.encodeMutationBytes(mutation)
          let colEnc = EncodedPath.encode(key.collectionPath)
          let docID = key.documentID
          let grp = key.collectionGroup
          try colEnc.withCString { colC in
            try docID.withCString { docC in
              try grp.withCString { grpC in
                try bytes.withUnsafeBytes { raw in
                  sqlite3_bind_text(stmt, 2, colC, -1, SQLitePersistence.staticDestructor)
                  sqlite3_bind_text(stmt, 3, docC, -1, SQLitePersistence.staticDestructor)
                  sqlite3_bind_text(stmt, 4, grpC, -1, SQLitePersistence.staticDestructor)
                  _ = sqlite3_bind_blob(stmt, 6, raw.baseAddress, Int32(raw.count), SQLitePersistence.staticDestructor)
                  let step = sqlite3_step(stmt)
                  sqlite3_reset(stmt)
                  guard step == SQLITE_DONE else {
                    throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
                  }
                }
              }
            }
          }
        }
      }
    }
    sqlite.recordOverlaysSaved(uid: uid, count: overlays.count)
  }

  func removeOverlays(forBatchID batchID: Int32) throws {
    guard let db = sqlite.rawDB, try hasOverlays() else { return }
    let sql = "DELETE FROM document_overlays WHERE uid = ?1 AND largest_batch_id = ?2;"
    let deleted: Int = try sqlite.withPreparedStatement(sql) { stmt in
      try uid.withCString { uidC in
        sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
        sqlite3_bind_int(stmt, 2, batchID)
        let step = sqlite3_step(stmt)
        guard step == SQLITE_DONE else {
          throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
        }
        return Int(sqlite3_changes(db))
      }
    }
    try sqlite.recordOverlaysRemoved(uid: uid, deletedRows: deleted)
  }

  func getOverlays(inCollection path: ResourcePath, sinceBatchID: Int32) throws -> [DocumentKey: Overlay] {
    guard sqlite.rawDB != nil, try hasOverlays() else { return [:] }
    let sql = """
      SELECT document_id, largest_batch_id, overlay_mutation
      FROM document_overlays
      WHERE uid = ?1 AND collection_path = ?2 AND largest_batch_id > ?3;
      """
    let colEnc = EncodedPath.encode(path)
    return try sqlite.withPreparedStatement(sql) { stmt in
      try uid.withCString { uidC in
        try colEnc.withCString { colC in
          sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
          sqlite3_bind_text(stmt, 2, colC, -1, SQLitePersistence.staticDestructor)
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
      }
    }
  }

  func getOverlays(inCollectionGroup group: String, sinceBatchID: Int32) throws -> [DocumentKey: Overlay] {
    guard sqlite.rawDB != nil, try hasOverlays() else { return [:] }
    let sql = """
      SELECT collection_path, document_id, largest_batch_id, overlay_mutation
      FROM document_overlays
      WHERE uid = ?1 AND collection_group = ?2 AND largest_batch_id > ?3;
      """
    return try sqlite.withPreparedStatement(sql) { stmt in
      try uid.withCString { uidC in
        try group.withCString { grpC in
          sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
          sqlite3_bind_text(stmt, 2, grpC, -1, SQLitePersistence.staticDestructor)
          sqlite3_bind_int(stmt, 3, sinceBatchID)
          var out: [DocumentKey: Overlay] = [:]
          while sqlite3_step(stmt) == SQLITE_ROW {
            guard let colRaw = sqlite3_column_text(stmt, 0) else { continue }
            let colPath = try EncodedPath.decodeUTF8(
              UnsafeBufferPointer(start: colRaw, count: Int(sqlite3_column_bytes(stmt, 0))))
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
    }
  }
}
