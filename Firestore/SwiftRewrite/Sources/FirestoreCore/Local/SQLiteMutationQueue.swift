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
  private var cachedRollbackGen: Int = -1
  private var queueRowEnsured = false
  private var cachedNextBatchID: Int32?
  private var cachedLastAckedBatchID: Int32?
  private var cachedLastStreamToken: Data?

  init(sqlite: SQLitePersistence, uid: String, localSerializer: LocalSerializer) {
    self.sqlite = sqlite
    self.uid = uid
    self.localSerializer = localSerializer
    self.cachedRollbackGen = sqlite.rollbackGeneration
  }

  private func syncCacheWithRollbackGeneration() {
    if cachedRollbackGen != sqlite.rollbackGeneration {
      cachedRollbackGen = sqlite.rollbackGeneration
      queueRowEnsured = false
      cachedNextBatchID = nil
      cachedLastAckedBatchID = nil
      cachedLastStreamToken = nil
    }
  }

  func hasPendingMutations() throws -> Bool {
    try sqlite.hasPendingMutations(forUID: uid)
  }

  private func ensureQueueRow() throws {
    syncCacheWithRollbackGeneration()
    if queueRowEnsured { return }
    guard sqlite.rawDB != nil else { return }
    let sql = """
      INSERT OR IGNORE INTO mutation_queues (uid, last_acknowledged_batch_id, last_stream_token)
      VALUES (?1, -1, X'');
      """
    try sqlite.withPreparedStatement(sql) { stmt in
      uid.withCString { uidC in
        sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
        _ = sqlite3_step(stmt)
      }
    }
    queueRowEnsured = true
  }

  private func allocateBatchID() throws -> Int32 {
    syncCacheWithRollbackGeneration()
    if let nextID = cachedNextBatchID {
      cachedNextBatchID = nextID + 1
      return nextID
    }
    guard sqlite.rawDB != nil else { return 1 }
    let sql = "SELECT MAX(batch_id) FROM mutations WHERE uid = ?1;"
    let maxExisting: Int32 = try sqlite.withPreparedStatement(sql) { stmt in
      uid.withCString { uidC in
        sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
        if sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_type(stmt, 0) != SQLITE_NULL {
          return sqlite3_column_int(stmt, 0)
        }
        return 0
      }
    }
    let lastAck = try highestAcknowledgedBatchID()
    let allocated = max(maxExisting, lastAck) + 1
    cachedNextBatchID = allocated + 1
    return allocated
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
    try sqlite.withPreparedStatement(sql) { stmt in
      try uid.withCString { uidC in
        try blob.withUnsafeBytes { raw in
          sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
          sqlite3_bind_int(stmt, 2, batchID)
          _ = sqlite3_bind_blob(stmt, 3, raw.baseAddress, Int32(raw.count), SQLitePersistence.staticDestructor)
          let step = sqlite3_step(stmt)
          guard step == SQLITE_DONE else {
            throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
          }
        }
      }
    }

    let dmSQL = "INSERT OR IGNORE INTO document_mutations (uid, path, batch_id) VALUES (?1, ?2, ?3);"
    try sqlite.withPreparedStatement(dmSQL) { dmStmt in
      uid.withCString { uidC in
        sqlite3_bind_text(dmStmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
        sqlite3_bind_int(dmStmt, 3, batchID)
        for key in batch.keys {
          let enc = EncodedPath.encode(key.path)
          enc.withCString { pathC in
            sqlite3_bind_text(dmStmt, 2, pathC, -1, SQLitePersistence.staticDestructor)
            _ = sqlite3_step(dmStmt)
            sqlite3_reset(dmStmt)
          }
        }
      }
    }
    sqlite.recordMutationAdded(uid: uid)
    return batch
  }

  func lookupMutationBatch(_ batchID: Int32) throws -> MutationBatch? {
    guard sqlite.rawDB != nil, try hasPendingMutations() else { return nil }
    let sql = "SELECT mutations FROM mutations WHERE uid = ?1 AND batch_id = ?2;"
    return try sqlite.withPreparedStatement(sql) { stmt in
      try uid.withCString { uidC in
        sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
        sqlite3_bind_int(stmt, 2, batchID)
        if sqlite3_step(stmt) == SQLITE_ROW {
          return try decodeBatch(stmt: stmt, col: 0)
        }
        return nil
      }
    }
  }

  func nextMutationBatch(after batchID: Int32) throws -> MutationBatch? {
    try nextMutationBatches(after: batchID, limit: 1).first
  }

  func nextMutationBatches(after batchID: Int32, limit: Int) throws -> [MutationBatch] {
    guard limit > 0, sqlite.rawDB != nil, try hasPendingMutations() else { return [] }
    let sql = "SELECT mutations FROM mutations WHERE uid = ?1 AND batch_id > ?2 ORDER BY batch_id ASC LIMIT ?3;"
    return try sqlite.withPreparedStatement(sql) { stmt in
      try uid.withCString { uidC in
        sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
        sqlite3_bind_int(stmt, 2, batchID)
        sqlite3_bind_int(stmt, 3, Int32(limit))
        var out: [MutationBatch] = []
        out.reserveCapacity(limit)
        while sqlite3_step(stmt) == SQLITE_ROW {
          if let b = try decodeBatch(stmt: stmt, col: 0) { out.append(b) }
        }
        return out
      }
    }
  }

  func highestPendingBatchID() throws -> Int32? {
    guard sqlite.rawDB != nil, try hasPendingMutations() else { return nil }
    let sql = "SELECT MAX(batch_id) FROM mutations WHERE uid = ?1;"
    return try sqlite.withPreparedStatement(sql) { stmt in
      uid.withCString { uidC in
        sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
        if sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_type(stmt, 0) != SQLITE_NULL {
          return sqlite3_column_int(stmt, 0)
        }
        return nil
      }
    }
  }

  func allMutationBatches() throws -> [MutationBatch] {
    guard sqlite.rawDB != nil, try hasPendingMutations() else { return [] }
    let sql = "SELECT mutations FROM mutations WHERE uid = ?1 AND batch_id > -1 ORDER BY batch_id ASC;"
    return try sqlite.withPreparedStatement(sql) { stmt in
      try uid.withCString { uidC in
        sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
        var out: [MutationBatch] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
          if let b = try decodeBatch(stmt: stmt, col: 0) { out.append(b) }
        }
        return out
      }
    }
  }

  func allMutationBatchesAffecting(_ keys: Set<DocumentKey>) throws -> [MutationBatch] {
    guard sqlite.rawDB != nil, !keys.isEmpty, try hasPendingMutations() else { return [] }
    var batchIDs: Set<Int32> = []
    let keyList = Array(keys)
    let chunkSize = SQLitePersistence.maxBatchChunkSize

    var start = 0
    while start < keyList.count {
      let end = min(start + chunkSize, keyList.count)
      let slice = keyList[start..<end]
      let placeholders = (0..<slice.count).map { "?\($0 + 2)" }.joined(separator: ", ")
      let sql = "SELECT batch_id FROM document_mutations WHERE uid = ?1 AND path IN (\(placeholders));"
      let shouldCache = slice.count <= 16 || slice.count == chunkSize
      try sqlite.withPreparedStatement(sql, cache: shouldCache) { stmt in
        uid.withCString { uidC in
          sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
          for (offset, key) in slice.enumerated() {
            let enc = EncodedPath.encode(key.path)
            sqlite3_bind_text(stmt, Int32(offset + 2), enc, -1, SQLitePersistence.transientDestructor)
          }
          while sqlite3_step(stmt) == SQLITE_ROW {
            batchIDs.insert(sqlite3_column_int(stmt, 0))
          }
        }
      }
      start = end
    }

    return try fetchBatches(sortedIDs: batchIDs.sorted())
  }

  private func fetchBatches(sortedIDs: [Int32]) throws -> [MutationBatch] {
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
      let shouldCache = slice.count <= 16 || slice.count == chunkSize
      try sqlite.withPreparedStatement(sql, cache: shouldCache) { stmt in
        try uid.withCString { uidC in
          sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
          for (offset, id) in slice.enumerated() {
            sqlite3_bind_int(stmt, Int32(offset + 2), id)
          }
          while sqlite3_step(stmt) == SQLITE_ROW {
            if let b = try decodeBatch(stmt: stmt, col: 0) { out.append(b) }
          }
        }
      }
      start = end
    }
    return out
  }

  func removeMutationBatch(_ batch: MutationBatch) throws {
    guard let db = sqlite.rawDB else { return }
    let sql = "DELETE FROM mutations WHERE uid = ?1 AND batch_id = ?2;"
    let deleted: Int = try sqlite.withPreparedStatement(sql) { stmt in
      uid.withCString { uidC in
        sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
        sqlite3_bind_int(stmt, 2, batch.batchID)
        _ = sqlite3_step(stmt)
        return Int(sqlite3_changes(db))
      }
    }

    let dmSQL = "DELETE FROM document_mutations WHERE uid = ?1 AND path = ?2 AND batch_id = ?3;"
    try sqlite.withPreparedStatement(dmSQL) { dmStmt in
      uid.withCString { uidC in
        sqlite3_bind_text(dmStmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
        sqlite3_bind_int(dmStmt, 3, batch.batchID)
        for key in batch.keys {
          let enc = EncodedPath.encode(key.path)
          enc.withCString { pathC in
            sqlite3_bind_text(dmStmt, 2, pathC, -1, SQLitePersistence.staticDestructor)
            _ = sqlite3_step(dmStmt)
            sqlite3_reset(dmStmt)
          }
        }
      }
    }
    try sqlite.recordMutationRemoved(uid: uid, deletedRows: deleted)
  }

  func highestAcknowledgedBatchID() throws -> Int32 {
    syncCacheWithRollbackGeneration()
    if let cached = cachedLastAckedBatchID {
      return cached
    }
    guard sqlite.rawDB != nil else { return -1 }
    let sql = "SELECT last_acknowledged_batch_id FROM mutation_queues WHERE uid = ?1;"
    let ackID: Int32 = try sqlite.withPreparedStatement(sql) { stmt in
      uid.withCString { uidC in
        sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
        if sqlite3_step(stmt) == SQLITE_ROW {
          return sqlite3_column_int(stmt, 0)
        }
        return -1
      }
    }
    cachedLastAckedBatchID = ackID
    return ackID
  }

  func acknowledgeBatch(_ batch: MutationBatch, streamToken: Data) throws {
    try ensureQueueRow()
    guard sqlite.rawDB != nil else { return }
    let sql = "UPDATE mutation_queues SET last_acknowledged_batch_id = ?1, last_stream_token = ?2 WHERE uid = ?3;"
    try sqlite.withPreparedStatement(sql) { stmt in
      uid.withCString { uidC in
        streamToken.withUnsafeBytes { raw in
          sqlite3_bind_int(stmt, 1, batch.batchID)
          _ = sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), SQLitePersistence.staticDestructor)
          sqlite3_bind_text(stmt, 3, uidC, -1, SQLitePersistence.staticDestructor)
          _ = sqlite3_step(stmt)
        }
      }
    }
    cachedLastAckedBatchID = max(cachedLastAckedBatchID ?? -1, batch.batchID)
    cachedLastStreamToken = streamToken
  }

  func lastStreamToken() throws -> Data {
    syncCacheWithRollbackGeneration()
    if let cached = cachedLastStreamToken {
      return cached
    }
    guard sqlite.rawDB != nil else { return Data() }
    let sql = "SELECT last_stream_token FROM mutation_queues WHERE uid = ?1;"
    let token: Data = try sqlite.withPreparedStatement(sql) { stmt in
      uid.withCString { uidC in
        sqlite3_bind_text(stmt, 1, uidC, -1, SQLitePersistence.staticDestructor)
        if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_blob(stmt, 0) {
          return Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, 0)))
        }
        return Data()
      }
    }
    cachedLastStreamToken = token
    return token
  }

  func setLastStreamToken(_ token: Data) throws {
    try ensureQueueRow()
    guard sqlite.rawDB != nil else { return }
    let sql = "UPDATE mutation_queues SET last_stream_token = ?1 WHERE uid = ?2;"
    try sqlite.withPreparedStatement(sql) { stmt in
      uid.withCString { uidC in
        token.withUnsafeBytes { raw in
          _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), SQLitePersistence.staticDestructor)
          sqlite3_bind_text(stmt, 2, uidC, -1, SQLitePersistence.staticDestructor)
          _ = sqlite3_step(stmt)
        }
      }
    }
    cachedLastStreamToken = token
  }

  private func decodeBatch(stmt: OpaquePointer, col: Int32) throws -> MutationBatch? {
    guard let ptr = sqlite3_column_blob(stmt, col) else { return nil }
    let len = Int(sqlite3_column_bytes(stmt, col))
    guard len > 0 else { return nil }
    return try localSerializer.decodeMutationBatch(Data(bytes: ptr, count: len))
  }
}
