// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/leveldb_mutation_queue.{h,cc}
//   Android: firebase-firestore/.../local/SQLiteMutationQueue.java
//   Web:     packages/firestore/src/local/indexeddb_mutation_queue.ts
// Swift divergence: encodes `MutationBatch` directly with `LocalSerializer` (`WriteBatch` proto)
// and batches `allMutationBatchesAffecting` via chunked `IN (...)` queries.

import Foundation
import SQLite3

/// SQLite implementation of `MutationQueue`.
final class SQLiteMutationQueue: MutationQueue {
  private let sqlite: SQLitePersistence
  private let uid: String
  private let localSerializer: LocalSerializer

  init(sqlite: SQLitePersistence, uid: String, localSerializer: LocalSerializer) {
    self.sqlite = sqlite
    self.uid = uid
    self.localSerializer = localSerializer
  }

  private func ensureQueueRow() throws {
    guard let db = sqlite.rawDB else { return }
    let sql = """
      INSERT OR IGNORE INTO mutation_queues (uid, last_acknowledged_batch_id, last_stream_token)
      VALUES (?1, -1, X'');
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
    _ = sqlite3_step(stmt)
  }

  private func allocateBatchID() throws -> Int32 {
    guard let db = sqlite.rawDB else { return 1 }
    let sql = "SELECT MAX(batch_id) FROM mutations WHERE uid = ?1;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 1 }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
    var maxExisting: Int32 = 0
    if sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_type(stmt, 0) != SQLITE_NULL {
      maxExisting = sqlite3_column_int(stmt, 0)
    }
    let lastAck = try highestAcknowledgedBatchID()
    return max(maxExisting, lastAck) + 1
  }

  func addMutationBatch(
    localWriteTime: Timestamp,
    baseMutations: [Mutation],
    mutations: [Mutation]
  ) throws -> MutationBatch {
    try ensureQueueRow()
    let batchID = try allocateBatchID()
    let batch = MutationBatch(
      batchID: batchID,
      localWriteTime: localWriteTime,
      baseMutations: baseMutations,
      mutations: mutations
    )
    guard let db = sqlite.rawDB else { return batch }

    let blob = try localSerializer.encodeMutationBatch(batch)
    let sql = "INSERT INTO mutations (uid, batch_id, mutations) VALUES (?1, ?2, ?3);"
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_int(stmt, 2, batchID)
    blob.withUnsafeBytes { raw in
      _ = sqlite3_bind_blob(stmt, 3, raw.baseAddress, Int32(raw.count), SQLitePersistence.transientDestructor)
    }
    let step = sqlite3_step(stmt)
    guard step == SQLITE_DONE else {
      throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
    }

    let dmSQL = "INSERT OR IGNORE INTO document_mutations (uid, path, batch_id) VALUES (?1, ?2, ?3);"
    var dmStmt: OpaquePointer?
    if sqlite3_prepare_v2(db, dmSQL, -1, &dmStmt, nil) == SQLITE_OK, let dmStmt {
      defer { sqlite3_finalize(dmStmt) }
      for key in batch.keys {
        sqlite3_reset(dmStmt)
        sqlite3_bind_text(dmStmt, 1, uid, -1, SQLitePersistence.transientDestructor)
        sqlite3_bind_text(dmStmt, 2, EncodedPath.encode(key.path), -1, SQLitePersistence.transientDestructor)
        sqlite3_bind_int(dmStmt, 3, batchID)
        _ = sqlite3_step(dmStmt)
      }
    }
    return batch
  }

  func lookupMutationBatch(_ batchID: Int32) throws -> MutationBatch? {
    guard let db = sqlite.rawDB else { return nil }
    let sql = "SELECT mutations FROM mutations WHERE uid = ?1 AND batch_id = ?2;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_int(stmt, 2, batchID)
    if sqlite3_step(stmt) == SQLITE_ROW {
      return try decodeBatch(stmt: stmt, col: 0)
    }
    return nil
  }

  func nextMutationBatch(after batchID: Int32) throws -> MutationBatch? {
    guard let db = sqlite.rawDB else { return nil }
    let sql = "SELECT mutations FROM mutations WHERE uid = ?1 AND batch_id > ?2 ORDER BY batch_id ASC LIMIT 1;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_int(stmt, 2, batchID)
    if sqlite3_step(stmt) == SQLITE_ROW {
      return try decodeBatch(stmt: stmt, col: 0)
    }
    return nil
  }

  func allMutationBatches() throws -> [MutationBatch] {
    guard let db = sqlite.rawDB else { return [] }
    let sql = "SELECT mutations FROM mutations WHERE uid = ?1 AND batch_id > -1 ORDER BY batch_id ASC;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
    var out: [MutationBatch] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      if let b = try decodeBatch(stmt: stmt, col: 0) { out.append(b) }
    }
    return out
  }

  func allMutationBatchesAffecting(_ keys: Set<DocumentKey>) throws -> [MutationBatch] {
    guard let db = sqlite.rawDB, !keys.isEmpty else { return [] }
    var batchIDs: Set<Int32> = []
    let keyList = Array(keys)
    let chunkSize = SQLitePersistence.maxBatchChunkSize

    var start = 0
    while start < keyList.count {
      let end = min(start + chunkSize, keyList.count)
      let slice = keyList[start..<end]
      let placeholders = (0..<slice.count).map { "?\($0 + 2)" }.joined(separator: ", ")
      let sql = "SELECT batch_id FROM document_mutations WHERE uid = ?1 AND path IN (\(placeholders));"
      var stmt: OpaquePointer?
      guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
      defer { sqlite3_finalize(stmt) }
      sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
      for (offset, key) in slice.enumerated() {
        let enc = EncodedPath.encode(key.path)
        sqlite3_bind_text(stmt, Int32(offset + 2), enc, -1, SQLitePersistence.transientDestructor)
      }
      while sqlite3_step(stmt) == SQLITE_ROW {
        batchIDs.insert(sqlite3_column_int(stmt, 0))
      }
      start = end
    }

    return try fetchBatches(sortedIDs: batchIDs.sorted(), db: db)
  }

  private func fetchBatches(sortedIDs: [Int32], db: OpaquePointer) throws -> [MutationBatch] {
    guard !sortedIDs.isEmpty else { return [] }
    var out: [MutationBatch] = []
    out.reserveCapacity(sortedIDs.count)
    let chunkSize = SQLitePersistence.maxBatchChunkSize
    var start = 0
    while start < sortedIDs.count {
      let end = min(start + chunkSize, sortedIDs.count)
      let slice = sortedIDs[start..<end]
      let placeholders = (0..<slice.count).map { "?\($0 + 2)" }.joined(separator: ", ")
      let sql = "SELECT mutations FROM mutations WHERE uid = ?1 AND batch_id IN (\(placeholders)) ORDER BY batch_id ASC;"
      var stmt: OpaquePointer?
      guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return out }
      defer { sqlite3_finalize(stmt) }
      sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
      for (offset, id) in slice.enumerated() {
        sqlite3_bind_int(stmt, Int32(offset + 2), id)
      }
      while sqlite3_step(stmt) == SQLITE_ROW {
        if let b = try decodeBatch(stmt: stmt, col: 0) { out.append(b) }
      }
      start = end
    }
    return out
  }

  func removeMutationBatch(_ batch: MutationBatch) throws {
    guard let db = sqlite.rawDB else { return }
    let sql = "DELETE FROM mutations WHERE uid = ?1 AND batch_id = ?2;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_int(stmt, 2, batch.batchID)
    _ = sqlite3_step(stmt)

    let dmSQL = "DELETE FROM document_mutations WHERE uid = ?1 AND path = ?2 AND batch_id = ?3;"
    var dmStmt: OpaquePointer?
    if sqlite3_prepare_v2(db, dmSQL, -1, &dmStmt, nil) == SQLITE_OK, let dmStmt {
      defer { sqlite3_finalize(dmStmt) }
      for key in batch.keys {
        sqlite3_reset(dmStmt)
        sqlite3_bind_text(dmStmt, 1, uid, -1, SQLitePersistence.transientDestructor)
        sqlite3_bind_text(dmStmt, 2, EncodedPath.encode(key.path), -1, SQLitePersistence.transientDestructor)
        sqlite3_bind_int(dmStmt, 3, batch.batchID)
        _ = sqlite3_step(dmStmt)
      }
    }
  }

  func highestAcknowledgedBatchID() throws -> Int32 {
    guard let db = sqlite.rawDB else { return -1 }
    let sql = "SELECT last_acknowledged_batch_id FROM mutation_queues WHERE uid = ?1;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return -1 }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
    if sqlite3_step(stmt) == SQLITE_ROW {
      return sqlite3_column_int(stmt, 0)
    }
    return -1
  }

  func acknowledgeBatch(_ batch: MutationBatch, streamToken: Data) throws {
    try ensureQueueRow()
    guard let db = sqlite.rawDB else { return }
    let sql = "UPDATE mutation_queues SET last_acknowledged_batch_id = ?1, last_stream_token = ?2 WHERE uid = ?3;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_int(stmt, 1, batch.batchID)
    streamToken.withUnsafeBytes { raw in
      _ = sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), SQLitePersistence.transientDestructor)
    }
    sqlite3_bind_text(stmt, 3, uid, -1, SQLitePersistence.transientDestructor)
    _ = sqlite3_step(stmt)
  }

  func lastStreamToken() throws -> Data {
    guard let db = sqlite.rawDB else { return Data() }
    let sql = "SELECT last_stream_token FROM mutation_queues WHERE uid = ?1;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return Data() }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, SQLitePersistence.transientDestructor)
    if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_blob(stmt, 0) {
      return Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, 0)))
    }
    return Data()
  }

  func setLastStreamToken(_ token: Data) throws {
    try ensureQueueRow()
    guard let db = sqlite.rawDB else { return }
    let sql = "UPDATE mutation_queues SET last_stream_token = ?1 WHERE uid = ?2;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    token.withUnsafeBytes { raw in
      _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), SQLitePersistence.transientDestructor)
    }
    sqlite3_bind_text(stmt, 2, uid, -1, SQLitePersistence.transientDestructor)
    _ = sqlite3_step(stmt)
  }

  private func decodeBatch(stmt: OpaquePointer, col: Int32) throws -> MutationBatch? {
    guard let ptr = sqlite3_column_blob(stmt, col) else { return nil }
    let len = Int(sqlite3_column_bytes(stmt, col))
    guard len > 0 else { return nil }
    return try localSerializer.decodeMutationBatch(Data(bytes: ptr, count: len))
  }
}
