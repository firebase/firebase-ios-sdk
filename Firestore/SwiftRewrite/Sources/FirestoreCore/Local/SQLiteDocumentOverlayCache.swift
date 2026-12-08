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
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      try SQLitePersistence.bindUTF8(stmt, index: 2, colEnc)
      try SQLitePersistence.bindUTF8(stmt, index: 3, docID)
      if try sqlite.stepRow(stmt) {
        let batchID = sqlite3_column_int(stmt, 0)
        if let mut = try decodeOverlayMutation(stmt: stmt, col: 1) {
          return Overlay(largestBatchID: batchID, mutation: mut)
        }
      }
      return nil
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
          docIDs: docIDs[start ..< end],
          into: &out
        )
        start = end
      }
    }
    return out
  }

  private func fetchOverlayChunk(collectionPath: ResourcePath,
                                 encodedCollection: String,
                                 docIDs: ArraySlice<String>,
                                 into out: inout [DocumentKey: Overlay]) throws {
    let placeholders = (0 ..< docIDs.count).map { "?\($0 + 3)" }.joined(separator: ", ")
    let sql = """
    SELECT document_id, largest_batch_id, overlay_mutation
    FROM document_overlays
    WHERE uid = ?1 AND collection_path = ?2 AND document_id IN (\(placeholders));
    """
    let shouldCache = docIDs.count <= 16 || docIDs.count == SQLitePersistence.maxBatchChunkSize
    try sqlite.withPreparedStatement(sql, cache: shouldCache) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      try SQLitePersistence.bindUTF8(stmt, index: 2, encodedCollection)
      for (idx, docID) in docIDs.enumerated() {
        try SQLitePersistence.bindUTF8(stmt, index: Int32(idx + 3), docID)
      }
      try sqlite.stepRows(stmt) {
        guard let docID = try SQLitePersistence.columnUTF8(stmt, index: 0) else { return }
        let batchID = sqlite3_column_int(stmt, 1)
        if let mut = try decodeOverlayMutation(stmt: stmt, col: 2) {
          let key = DocumentKey(path: ResourcePath(collectionPath.segments + [docID]))
          out[key] = Overlay(largestBatchID: batchID, mutation: mut)
        }
      }
    }
  }

  func saveOverlays(largestBatchID: Int32, overlays: [DocumentKey: Mutation]) throws {
    guard sqlite.rawDB != nil else {
      throw SQLiteError.prepareFailed(
        code: SQLITE_MISUSE,
        message: "Database closed",
        sql: "INSERT INTO document_overlays"
      )
    }
    guard !overlays.isEmpty else { return }
    let sql = """
    INSERT INTO document_overlays
      (uid, collection_path, document_id, collection_group, largest_batch_id, overlay_mutation)
    VALUES (?1, ?2, ?3, ?4, ?5, ?6)
    ON CONFLICT(uid, collection_path, document_id) DO UPDATE SET
      collection_group = excluded.collection_group,
      largest_batch_id = excluded.largest_batch_id,
      overlay_mutation = excluded.overlay_mutation;
    """
    do {
      try sqlite.withPreparedStatement(sql) { stmt in
        try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
        try SQLitePersistence.bindInt(stmt, index: 5, largestBatchID)
        for (key, mutation) in overlays {
          let encoded = try serializer.encodeMutationBytes(mutation)
          let bytes = LocalBlobCompression.compressIfBeneficial(encoded)
          let colEnc = EncodedPath.encode(key.collectionPath)
          try SQLitePersistence.bindUTF8(stmt, index: 2, colEnc)
          try SQLitePersistence.bindUTF8(stmt, index: 3, key.documentID)
          try SQLitePersistence.bindUTF8(stmt, index: 4, key.collectionGroup)
          try SQLitePersistence.withStaticBlob(stmt, index: 6, bytes) {
            try sqlite.stepDone(stmt)
          }
          sqlite3_reset(stmt)
        }
      }
    } catch {
      // Invalidate cached `.empty` state in case earlier rows committed before a mid-loop error.
      sqlite.invalidateOverlayState(forUID: uid)
      throw error
    }
    sqlite.recordOverlaysSaved(uid: uid, count: overlays.count)
  }

  func removeOverlays(forBatchID batchID: Int32) throws {
    guard let db = sqlite.rawDB else {
      throw SQLiteError.prepareFailed(
        code: SQLITE_MISUSE,
        message: "Database closed",
        sql: "DELETE FROM document_overlays WHERE uid = ?1 AND largest_batch_id = ?2;"
      )
    }
    guard try hasOverlays() else { return }
    let sql = "DELETE FROM document_overlays WHERE uid = ?1 AND largest_batch_id = ?2;"
    let deleted: Int = try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      try SQLitePersistence.bindInt(stmt, index: 2, batchID)
      try sqlite.stepDone(stmt)
      return Int(sqlite3_changes(db))
    }
    try sqlite.recordOverlaysRemoved(uid: uid, deletedRows: deleted)
  }

  func removeOverlays(for keys: Set<DocumentKey>) throws {
    guard let db = sqlite.rawDB else {
      throw SQLiteError.prepareFailed(
        code: SQLITE_MISUSE,
        message: "Database closed",
        sql: "DELETE FROM document_overlays"
      )
    }
    guard !keys.isEmpty, try hasOverlays() else { return }
    let sql = """
    DELETE FROM document_overlays
    WHERE uid = ?1 AND collection_path = ?2 AND document_id = ?3;
    """
    var totalDeleted = 0
    try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      for key in keys {
        let colEnc = EncodedPath.encode(key.collectionPath)
        try SQLitePersistence.bindUTF8(stmt, index: 2, colEnc)
        try SQLitePersistence.bindUTF8(stmt, index: 3, key.documentID)
        try sqlite.stepDone(stmt)
        totalDeleted += Int(sqlite3_changes(db))
        sqlite3_reset(stmt)
      }
    }
    try sqlite.recordOverlaysRemoved(uid: uid, deletedRows: totalDeleted)
  }

  func getOverlays(inCollection path: ResourcePath,
                   sinceBatchID: Int32) throws -> [DocumentKey: Overlay] {
    guard sqlite.rawDB != nil, try hasOverlays() else { return [:] }
    let sql = """
    SELECT document_id, largest_batch_id, overlay_mutation
    FROM document_overlays
    WHERE uid = ?1 AND collection_path = ?2 AND largest_batch_id > ?3;
    """
    let colEnc = EncodedPath.encode(path)
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      try SQLitePersistence.bindUTF8(stmt, index: 2, colEnc)
      try SQLitePersistence.bindInt(stmt, index: 3, sinceBatchID)
      var out: [DocumentKey: Overlay] = [:]
      try sqlite.stepRows(stmt) {
        guard let docID = try SQLitePersistence.columnUTF8(stmt, index: 0) else { return }
        let batchID = sqlite3_column_int(stmt, 1)
        if let mut = try decodeOverlayMutation(stmt: stmt, col: 2) {
          let key = DocumentKey(path: ResourcePath(path.segments + [docID]))
          out[key] = Overlay(largestBatchID: batchID, mutation: mut)
        }
      }
      return out
    }
  }

  func getOverlays(inCollectionGroup group: String,
                   sinceBatchID: Int32) throws -> [DocumentKey: Overlay] {
    guard sqlite.rawDB != nil, try hasOverlays() else { return [:] }
    let sql = """
    SELECT collection_path, document_id, largest_batch_id, overlay_mutation
    FROM document_overlays
    WHERE uid = ?1 AND collection_group = ?2 AND largest_batch_id > ?3;
    """
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      try SQLitePersistence.bindUTF8(stmt, index: 2, group)
      try SQLitePersistence.bindInt(stmt, index: 3, sinceBatchID)
      var out: [DocumentKey: Overlay] = [:]
      try sqlite.stepRows(stmt) {
        guard let colRaw = sqlite3_column_text(stmt, 0) else { return }
        let colLen = Int(sqlite3_column_bytes(stmt, 0))
        // SAFETY: SQLite keeps `colRaw` valid for `colLen` bytes until the next `sqlite3_step`.
        let colPath = try EncodedPath.decodeUTF8(
          UnsafeBufferPointer(start: colRaw, count: colLen)
        )
        guard let docID = try SQLitePersistence.columnUTF8(stmt, index: 1) else { return }
        let batchID = sqlite3_column_int(stmt, 2)
        if let mut = try decodeOverlayMutation(stmt: stmt, col: 3) {
          let key = DocumentKey(path: ResourcePath(colPath.segments + [docID]))
          out[key] = Overlay(largestBatchID: batchID, mutation: mut)
        }
      }
      return out
    }
  }

  /// Bounded overlay lookup for incremental index backfilling, ordered by
  /// `(largest_batch_id, collection_path, document_id)` via `idx_overlays_collection_group`.
  /// Completes any partial final mutation batch with a second query so backfilling never skips
  /// documents sharing `lastLargestBatchID` (mirrors Android `SQLiteDocumentOverlayCache.java`).
  func getOverlays(inCollectionGroup group: String,
                   sinceBatchID: Int32,
                   count: Int) throws -> [DocumentKey: Overlay] {
    guard sqlite.rawDB != nil, count > 0, try hasOverlays() else { return [:] }
    let sqlLimit = Int32(clamping: count)
    let firstSQL = """
    SELECT collection_path, document_id, largest_batch_id, overlay_mutation
    FROM document_overlays
    WHERE uid = ?1 AND collection_group = ?2 AND largest_batch_id > ?3
    ORDER BY largest_batch_id ASC, collection_path ASC, document_id ASC
    LIMIT ?4;
    """
    var out: [DocumentKey: Overlay] = [:]
    var lastCollectionPath: String?
    var lastDocumentID: String?
    var lastBatchID: Int32 = -1
    var rowCount = 0

    try sqlite.withPreparedStatement(firstSQL) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      try SQLitePersistence.bindUTF8(stmt, index: 2, group)
      try SQLitePersistence.bindInt(stmt, index: 3, sinceBatchID)
      try SQLitePersistence.bindInt(stmt, index: 4, sqlLimit)
      try sqlite.stepRows(stmt) {
        guard let colRaw = sqlite3_column_text(stmt, 0) else { return }
        let colLen = Int(sqlite3_column_bytes(stmt, 0))
        // SAFETY: SQLite keeps `colRaw` valid for `colLen` bytes until the next `sqlite3_step`.
        let colBuf = UnsafeBufferPointer(start: colRaw, count: colLen)
        let colPath = try EncodedPath.decodeUTF8(colBuf)
        let colEncoded = String(decoding: colBuf, as: UTF8.self)
        guard let docID = try SQLitePersistence.columnUTF8(stmt, index: 1) else { return }
        let batchID = sqlite3_column_int(stmt, 2)
        lastCollectionPath = colEncoded
        lastDocumentID = docID
        lastBatchID = batchID
        rowCount += 1
        if let mut = try decodeOverlayMutation(stmt: stmt, col: 3) {
          let key = DocumentKey(path: ResourcePath(colPath.segments + [docID]))
          out[key] = Overlay(largestBatchID: batchID, mutation: mut)
        }
      }
    }

    guard rowCount >= count, let tailCol = lastCollectionPath, let tailDocID = lastDocumentID else {
      return out
    }

    let completionSQL = """
    SELECT collection_path, document_id, largest_batch_id, overlay_mutation
    FROM document_overlays
    WHERE uid = ?1 AND collection_group = ?2 AND largest_batch_id = ?3
      AND (collection_path > ?4 OR (collection_path = ?4 AND document_id > ?5));
    """
    try sqlite.withPreparedStatement(completionSQL) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      try SQLitePersistence.bindUTF8(stmt, index: 2, group)
      try SQLitePersistence.bindInt(stmt, index: 3, lastBatchID)
      try SQLitePersistence.bindUTF8(stmt, index: 4, tailCol)
      try SQLitePersistence.bindUTF8(stmt, index: 5, tailDocID)
      try sqlite.stepRows(stmt) {
        guard let colRaw = sqlite3_column_text(stmt, 0) else { return }
        let colLen = Int(sqlite3_column_bytes(stmt, 0))
        // SAFETY: SQLite keeps `colRaw` valid for `colLen` bytes until the next `sqlite3_step`.
        let colPath = try EncodedPath.decodeUTF8(
          UnsafeBufferPointer(start: colRaw, count: colLen)
        )
        guard let docID = try SQLitePersistence.columnUTF8(stmt, index: 1) else { return }
        let batchID = sqlite3_column_int(stmt, 2)
        if let mut = try decodeOverlayMutation(stmt: stmt, col: 3) {
          let key = DocumentKey(path: ResourcePath(colPath.segments + [docID]))
          out[key] = Overlay(largestBatchID: batchID, mutation: mut)
        }
      }
    }
    return out
  }

  private func decodeOverlayMutation(stmt: OpaquePointer, col: Int32) throws -> Mutation? {
    guard let blob = try SQLitePersistence.columnBlob(stmt, index: col), !blob.isEmpty else {
      return nil
    }
    let rawData = try LocalBlobCompression.decompressDataIfNeeded(blob)
    return try serializer.decodeMutationBytes(rawData)
  }
}
