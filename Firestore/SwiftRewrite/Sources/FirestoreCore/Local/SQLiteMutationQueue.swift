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
//   C++:     Firestore/core/src/local/leveldb_mutation_queue.{h,cc}
//   Android: firebase-firestore/.../local/SQLiteMutationQueue.java
//   Web:     packages/firestore/src/local/indexeddb_mutation_queue.ts
// Swift divergence: encodes `MutationBatch` directly with `LocalSerializer` (`WriteBatch` proto),
// allocates globally monotonic `batch_id`s on `SQLitePersistence`, and batches
// `allMutationBatchesAffecting` via chunked `IN (...)` queries.

import Foundation
import SQLite3

/// SQLite implementation of `MutationQueue`.
final class SQLiteMutationQueue: MutationQueue {
  private let sqlite: SQLitePersistence
  private let uid: String
  private let localSerializer: LocalSerializer
  private var cachedRollbackGen: Int
  private var queueRowEnsured = false
  private var cachedLastAckedBatchID: Int32?
  private var cachedLastStreamToken: Data?

  init(sqlite: SQLitePersistence, uid: String, localSerializer: LocalSerializer) {
    self.sqlite = sqlite
    self.uid = uid
    self.localSerializer = localSerializer
    cachedRollbackGen = sqlite.rollbackGeneration
  }

  private func syncCacheWithRollbackGeneration() {
    if cachedRollbackGen != sqlite.rollbackGeneration {
      cachedRollbackGen = sqlite.rollbackGeneration
      queueRowEnsured = false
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
    let sql = """
    INSERT OR IGNORE INTO mutation_queues (uid, last_acknowledged_batch_id, last_stream_token)
    VALUES (?1, -1, X'');
    """
    try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      try sqlite.stepDone(stmt)
    }
    queueRowEnsured = true
  }

  func addMutationBatch(localWriteTime: Timestamp,
                        baseMutations: [Mutation],
                        mutations: [Mutation]) throws -> MutationBatch {
    try ensureQueueRow()
    let batchID = try sqlite.allocateGlobalBatchID()
    let batch = MutationBatch(
      batchID: batchID,
      localWriteTime: localWriteTime,
      baseMutations: baseMutations,
      mutations: mutations
    )

    let blob = try localSerializer.encodeMutationBatch(batch)
    let sql = "INSERT INTO mutations (uid, batch_id, mutations) VALUES (?1, ?2, ?3);"
    try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      try SQLitePersistence.bindInt(stmt, index: 2, batchID)
      try SQLitePersistence.withStaticBlob(stmt, index: 3, blob) {
        try sqlite.stepDone(stmt)
      }
    }

    let dmSQL =
      "INSERT OR IGNORE INTO document_mutations (uid, path, batch_id) VALUES (?1, ?2, ?3);"
    try sqlite.withPreparedStatement(dmSQL) { dmStmt in
      try SQLitePersistence.bindUTF8(dmStmt, index: 1, uid)
      try SQLitePersistence.bindInt(dmStmt, index: 3, batchID)
      for key in batch.keys {
        let enc = EncodedPath.encode(key.path)
        try SQLitePersistence.bindUTF8(dmStmt, index: 2, enc)
        try sqlite.stepDone(dmStmt)
        sqlite3_reset(dmStmt)
      }
    }
    sqlite.recordMutationAdded(uid: uid)
    return batch
  }

  func lookupMutationBatch(_ batchID: Int32) throws -> MutationBatch? {
    guard sqlite.rawDB != nil, try hasPendingMutations() else { return nil }
    let sql = "SELECT mutations FROM mutations WHERE uid = ?1 AND batch_id = ?2;"
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      try SQLitePersistence.bindInt(stmt, index: 2, batchID)
      if try sqlite.stepRow(stmt) {
        return try decodeBatch(stmt: stmt, col: 0)
      }
      return nil
    }
  }

  func nextMutationBatch(after batchID: Int32) throws -> MutationBatch? {
    try nextMutationBatches(after: batchID, limit: 1).first
  }

  func nextMutationBatches(after batchID: Int32, limit: Int) throws -> [MutationBatch] {
    guard limit > 0, sqlite.rawDB != nil, try hasPendingMutations() else { return [] }
    let sqlLimit = Int32(clamping: limit)
    let sql = """
    SELECT mutations FROM mutations
    WHERE uid = ?1 AND batch_id > ?2 ORDER BY batch_id ASC LIMIT ?3;
    """
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      try SQLitePersistence.bindInt(stmt, index: 2, batchID)
      try SQLitePersistence.bindInt(stmt, index: 3, sqlLimit)
      var out: [MutationBatch] = []
      out.reserveCapacity(min(limit, 64))
      try sqlite.stepRows(stmt) {
        if let b = try decodeBatch(stmt: stmt, col: 0) { out.append(b) }
      }
      return out
    }
  }

  func highestPendingBatchID() throws -> Int32? {
    guard sqlite.rawDB != nil, try hasPendingMutations() else { return nil }
    let sql = "SELECT MAX(batch_id) FROM mutations WHERE uid = ?1;"
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      if try sqlite.stepRow(stmt), sqlite3_column_type(stmt, 0) != SQLITE_NULL {
        return sqlite3_column_int(stmt, 0)
      }
      return nil
    }
  }

  func allMutationBatches() throws -> [MutationBatch] {
    guard sqlite.rawDB != nil, try hasPendingMutations() else { return [] }
    let sql =
      "SELECT mutations FROM mutations WHERE uid = ?1 AND batch_id > -1 ORDER BY batch_id ASC;"
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      var out: [MutationBatch] = []
      try sqlite.stepRows(stmt) {
        if let b = try decodeBatch(stmt: stmt, col: 0) { out.append(b) }
      }
      return out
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
      let slice = keyList[start ..< end]
      let placeholders = (0 ..< slice.count).map { "?\($0 + 2)" }.joined(separator: ", ")
      let sql =
        "SELECT batch_id FROM document_mutations WHERE uid = ?1 AND path IN (\(placeholders));"
      let shouldCache = slice.count <= 16 || slice.count == chunkSize
      try sqlite.withPreparedStatement(sql, cache: shouldCache) { stmt in
        try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
        for (offset, key) in slice.enumerated() {
          let enc = EncodedPath.encode(key.path)
          try SQLitePersistence.bindUTF8(stmt, index: Int32(offset + 2), enc)
        }
        try sqlite.stepRows(stmt) {
          batchIDs.insert(sqlite3_column_int(stmt, 0))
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
      let slice = sortedIDs[start ..< end]
      let placeholders = (0 ..< slice.count).map { "?\($0 + 2)" }.joined(separator: ", ")
      let sql = """
      SELECT mutations FROM mutations
      WHERE uid = ?1 AND batch_id IN (\(placeholders)) ORDER BY batch_id ASC;
      """
      let shouldCache = slice.count <= 16 || slice.count == chunkSize
      try sqlite.withPreparedStatement(sql, cache: shouldCache) { stmt in
        try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
        for (offset, id) in slice.enumerated() {
          try SQLitePersistence.bindInt(stmt, index: Int32(offset + 2), id)
        }
        try sqlite.stepRows(stmt) {
          if let b = try decodeBatch(stmt: stmt, col: 0) { out.append(b) }
        }
      }
      start = end
    }
    return out
  }

  func removeMutationBatch(_ batch: MutationBatch) throws {
    guard let db = sqlite.rawDB else {
      throw SQLiteError.prepareFailed(
        code: SQLITE_MISUSE,
        message: "Database closed",
        sql: "DELETE FROM mutations WHERE uid = ?1 AND batch_id = ?2;"
      )
    }
    let sql = "DELETE FROM mutations WHERE uid = ?1 AND batch_id = ?2;"
    let deleted: Int = try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      try SQLitePersistence.bindInt(stmt, index: 2, batch.batchID)
      try sqlite.stepDone(stmt)
      return Int(sqlite3_changes(db))
    }

    let dmSQL = "DELETE FROM document_mutations WHERE uid = ?1 AND path = ?2 AND batch_id = ?3;"
    try sqlite.withPreparedStatement(dmSQL) { dmStmt in
      try SQLitePersistence.bindUTF8(dmStmt, index: 1, uid)
      try SQLitePersistence.bindInt(dmStmt, index: 3, batch.batchID)
      for key in batch.keys {
        let enc = EncodedPath.encode(key.path)
        try SQLitePersistence.bindUTF8(dmStmt, index: 2, enc)
        try sqlite.stepDone(dmStmt)
        sqlite3_reset(dmStmt)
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
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      if try sqlite.stepRow(stmt) {
        return sqlite3_column_int(stmt, 0)
      }
      return -1
    }
    cachedLastAckedBatchID = ackID
    return ackID
  }

  func acknowledgeBatch(_ batch: MutationBatch, streamToken: Data) throws {
    try ensureQueueRow()
    let sql = """
    UPDATE mutation_queues
    SET last_acknowledged_batch_id = MAX(last_acknowledged_batch_id, ?1), last_stream_token = ?2
    WHERE uid = ?3;
    """
    try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt(stmt, index: 1, batch.batchID)
      try SQLitePersistence.bindUTF8(stmt, index: 3, uid)
      try SQLitePersistence.withStaticBlob(stmt, index: 2, streamToken) {
        try sqlite.stepDone(stmt)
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
      try SQLitePersistence.bindUTF8(stmt, index: 1, uid)
      if try sqlite.stepRow(stmt), let blob = try SQLitePersistence.columnBlob(stmt, index: 0) {
        return blob
      }
      return Data()
    }
    cachedLastStreamToken = token
    return token
  }

  func setLastStreamToken(_ token: Data) throws {
    try ensureQueueRow()
    let sql = "UPDATE mutation_queues SET last_stream_token = ?1 WHERE uid = ?2;"
    try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 2, uid)
      try SQLitePersistence.withStaticBlob(stmt, index: 1, token) {
        try sqlite.stepDone(stmt)
      }
    }
    cachedLastStreamToken = token
  }

  private func decodeBatch(stmt: OpaquePointer, col: Int32) throws -> MutationBatch? {
    guard let blob = try SQLitePersistence.columnBlob(stmt, index: col), !blob.isEmpty else {
      return nil
    }
    return try localSerializer.decodeMutationBatch(blob)
  }
}
