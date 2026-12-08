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
//   C++:     Firestore/core/src/local/leveldb_target_cache.{h,cc}
//   Android: firebase-firestore/.../local/SQLiteTargetCache.java
//   Web:     packages/firestore/src/local/indexeddb_target_cache.ts
// Swift divergence: persists both `target_proto` (via `LocalSerializer`) and explicit
// `last_limbo_free_snapshot_version_{seconds,nanos}` columns, resolves `canonical_id` collisions
// by decoding `target_proto` and verifying exact `Target` equality, and invalidates in-memory
// metadata on SQLite transaction rollbacks.

import Foundation
import SQLite3

/// SQLite implementation of `TargetCache`.
final class SQLiteTargetCache: TargetCache, SQLiteRollbackObserver {
  private static let maxInMemoryTargets = 256

  private let sqlite: SQLitePersistence
  private let localSerializer: LocalSerializer
  private var globalsLoaded: Bool = false
  private var inMemoryTargetsByTarget: [ExactTargetKey: TargetData] = [:]
  private var highestTargetID: Int32 = 0
  private var listenSequence = ListenSequence(initialSequenceNumber: 0)
  private var sequenceNumberDirty: Bool = false
  private var lastSnapVer: SnapshotVersion = .zero
  private var targetCount: Int64 = 0

  init(sqlite: SQLitePersistence, localSerializer: LocalSerializer) {
    self.sqlite = sqlite
    self.localSerializer = localSerializer
    sqlite.registerRollbackObserver(self)
  }

  func invalidateInMemoryCacheAfterRollback() {
    inMemoryTargetsByTarget.removeAll()
    globalsLoaded = false
    sequenceNumberDirty = false
  }

  private func cacheTargetInMemory(_ targetData: TargetData, forKey key: ExactTargetKey) {
    if inMemoryTargetsByTarget[key] == nil,
       inMemoryTargetsByTarget.count >= Self.maxInMemoryTargets {
      inMemoryTargetsByTarget.removeAll(keepingCapacity: true)
    }
    inMemoryTargetsByTarget[key] = targetData
  }

  private func ensureGlobalsLoaded() throws {
    if globalsLoaded { return }
    guard sqlite.rawDB != nil else { return }
    let sql = """
    SELECT highest_target_id, highest_listen_sequence_number,
           last_remote_snapshot_version_seconds, last_remote_snapshot_version_nanos,
           target_count
    FROM target_globals LIMIT 1;
    """
    try sqlite.withPreparedStatement(sql) { stmt in
      if try sqlite.stepRow(stmt) {
        highestTargetID = sqlite3_column_int(stmt, 0)
        listenSequence = ListenSequence(initialSequenceNumber: sqlite3_column_int64(stmt, 1))
        sequenceNumberDirty = false
        lastSnapVer = Timestamp(
          seconds: sqlite3_column_int64(stmt, 2),
          nanoseconds: sqlite3_column_int(stmt, 3)
        )
        targetCount = sqlite3_column_int64(stmt, 4)
      }
    }
    globalsLoaded = true
  }

  private func saveGlobals(highestID: Int32,
                           highestSeq: Int64,
                           lastSnapVer: SnapshotVersion,
                           targetCount: Int64) throws {
    let sql = """
    UPDATE target_globals
    SET highest_target_id = ?1,
        highest_listen_sequence_number = ?2,
        last_remote_snapshot_version_seconds = ?3,
        last_remote_snapshot_version_nanos = ?4,
        target_count = ?5;
    """
    try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt(stmt, index: 1, highestID)
      try SQLitePersistence.bindInt64(stmt, index: 2, highestSeq)
      try SQLitePersistence.bindInt64(stmt, index: 3, lastSnapVer.seconds)
      try SQLitePersistence.bindInt(stmt, index: 4, lastSnapVer.nanoseconds)
      try SQLitePersistence.bindInt64(stmt, index: 5, targetCount)
      try sqlite.stepDone(stmt)
    }
    sequenceNumberDirty = false
  }

  func allocateTargetID() throws -> Int32 {
    try ensureGlobalsLoaded()
    let nextID = highestTargetID + 2
    try saveGlobals(
      highestID: nextID,
      highestSeq: listenSequence.previousSequenceNumber,
      lastSnapVer: lastSnapVer,
      targetCount: targetCount
    )
    highestTargetID = nextID
    return nextID
  }

  /// Advances the in-memory `ListenSequence` without issuing an immediate `UPDATE target_globals`,
  /// deferring persistence to `flushSequenceNumberIfDirty()` at transaction commit.
  func nextInMemorySequenceNumber() throws -> Int64 {
    try ensureGlobalsLoaded()
    let nextSeq = listenSequence.next()
    sequenceNumberDirty = true
    return nextSeq
  }

  /// Persists the in-memory `ListenSequence` to `target_globals` once per transaction when dirty.
  func flushSequenceNumberIfDirty() throws {
    guard sequenceNumberDirty, globalsLoaded, sqlite.rawDB != nil else { return }
    try saveGlobals(
      highestID: highestTargetID,
      highestSeq: listenSequence.previousSequenceNumber,
      lastSnapVer: lastSnapVer,
      targetCount: targetCount
    )
  }

  func nextSequenceNumber() throws -> Int64 {
    try ensureGlobalsLoaded()
    let nextSeq = listenSequence.next()
    try saveGlobals(
      highestID: highestTargetID,
      highestSeq: nextSeq,
      lastSnapVer: lastSnapVer,
      targetCount: targetCount
    )
    return nextSeq
  }

  private func targetRowExists(targetID: Int32) throws -> Bool {
    let sql = "SELECT 1 FROM targets WHERE target_id = ?1 LIMIT 1;"
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt(stmt, index: 1, targetID)
      return try sqlite.stepRow(stmt)
    }
  }

  func addTargetData(_ targetData: TargetData) throws {
    try sqlite.runTransaction("addTargetData") {
      try ensureGlobalsLoaded()
      let protoBytes = try localSerializer.encodeTargetData(targetData)
      let existed = try targetRowExists(targetID: targetData.targetID)

      let sql = """
      INSERT INTO targets
        (target_id, canonical_id, snapshot_version_seconds, snapshot_version_nanos,
         resume_token, last_listen_sequence_number,
         last_limbo_free_snapshot_version_seconds, last_limbo_free_snapshot_version_nanos,
         target_proto)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
      ON CONFLICT(target_id) DO UPDATE SET
        canonical_id = excluded.canonical_id,
        snapshot_version_seconds = excluded.snapshot_version_seconds,
        snapshot_version_nanos = excluded.snapshot_version_nanos,
        resume_token = excluded.resume_token,
        last_listen_sequence_number = excluded.last_listen_sequence_number,
        last_limbo_free_snapshot_version_seconds =
          excluded.last_limbo_free_snapshot_version_seconds,
        last_limbo_free_snapshot_version_nanos = excluded.last_limbo_free_snapshot_version_nanos,
        target_proto = excluded.target_proto;
      """
      try sqlite.withPreparedStatement(sql) { stmt in
        try SQLitePersistence.bindInt(stmt, index: 1, targetData.targetID)
        try SQLitePersistence.bindUTF8(stmt, index: 2, targetData.target.canonicalID)
        try SQLitePersistence.bindInt64(stmt, index: 3, targetData.snapshotVersion.seconds)
        try SQLitePersistence.bindInt(stmt, index: 4, targetData.snapshotVersion.nanoseconds)
        try SQLitePersistence.bindBlob(stmt, index: 5, targetData.resumeToken)
        try SQLitePersistence.bindInt64(stmt, index: 6, targetData.sequenceNumber)
        try SQLitePersistence.bindInt64(
          stmt,
          index: 7,
          targetData.lastLimboFreeSnapshotVersion.seconds
        )
        try SQLitePersistence.bindInt(
          stmt,
          index: 8,
          targetData.lastLimboFreeSnapshotVersion.nanoseconds
        )
        try SQLitePersistence.withStaticBlob(stmt, index: 9, protoBytes) {
          try sqlite.stepDone(stmt)
        }
      }

      let nextTargetCount = existed ? targetCount : (targetCount + 1)
      let nextHighestID = max(highestTargetID, targetData.targetID)
      let currentHighestSeq = listenSequence.previousSequenceNumber
      let nextHighestSeq = max(currentHighestSeq, targetData.sequenceNumber)
      if nextTargetCount != targetCount || nextHighestID != highestTargetID
        || nextHighestSeq != currentHighestSeq || sequenceNumberDirty {
        try saveGlobals(
          highestID: nextHighestID,
          highestSeq: nextHighestSeq,
          lastSnapVer: lastSnapVer,
          targetCount: nextTargetCount
        )
        targetCount = nextTargetCount
        highestTargetID = nextHighestID
        listenSequence.advance(to: nextHighestSeq)
      }
      cacheTargetInMemory(targetData, forKey: ExactTargetKey(target: targetData.target))
    }
  }

  func updateTargetData(_ targetData: TargetData) throws {
    try addTargetData(targetData)
  }

  func removeTargetData(_ targetData: TargetData) throws {
    try sqlite.runTransaction("removeTargetData") {
      try ensureGlobalsLoaded()
      try removeMatchingKeys(forTargetID: targetData.targetID)
      guard let db = sqlite.rawDB else {
        throw SQLiteError.prepareFailed(
          code: SQLITE_MISUSE,
          message: "Database closed",
          sql: "DELETE FROM targets WHERE target_id = ?1;"
        )
      }
      let sql = "DELETE FROM targets WHERE target_id = ?1;"
      let deleted: Int64 = try sqlite.withPreparedStatement(sql) { stmt in
        try SQLitePersistence.bindInt(stmt, index: 1, targetData.targetID)
        try sqlite.stepDone(stmt)
        return Int64(sqlite3_changes(db))
      }
      let nextTargetCount = max(0, targetCount - deleted)
      if deleted > 0 {
        try saveGlobals(
          highestID: highestTargetID,
          highestSeq: listenSequence.previousSequenceNumber,
          lastSnapVer: lastSnapVer,
          targetCount: nextTargetCount
        )
        targetCount = nextTargetCount
      }
      inMemoryTargetsByTarget.removeValue(forKey: ExactTargetKey(target: targetData.target))
    }
  }

  func targetData(for target: Target) throws -> TargetData? {
    guard sqlite.rawDB != nil else { return nil }
    try ensureGlobalsLoaded()
    let targetKey = ExactTargetKey(target: target)
    if let cached = inMemoryTargetsByTarget[targetKey] {
      return cached
    }
    let sql = """
    SELECT target_id, snapshot_version_seconds, snapshot_version_nanos,
           resume_token, last_listen_sequence_number,
           last_limbo_free_snapshot_version_seconds, last_limbo_free_snapshot_version_nanos,
           target_proto
    FROM targets WHERE canonical_id = ?1;
    """
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, target.canonicalID)
      var matched: TargetData?
      while try sqlite.stepRow(stmt) {
        guard let protoBlob = try SQLitePersistence.columnBlob(stmt, index: 7),
              !protoBlob.isEmpty else {
          continue
        }
        let decoded = try localSerializer.decodeTargetData(protoBlob)
        guard ExactTargetKey(target: decoded.target) == targetKey else {
          continue
        }
        let tid = sqlite3_column_int(stmt, 0)
        let snap = Timestamp(
          seconds: sqlite3_column_int64(stmt, 1),
          nanoseconds: sqlite3_column_int(stmt, 2)
        )
        let tok = try SQLitePersistence.columnBlob(stmt, index: 3) ?? Data()
        let seq = sqlite3_column_int64(stmt, 4)
        let limboFree = Timestamp(
          seconds: sqlite3_column_int64(stmt, 5),
          nanoseconds: sqlite3_column_int(stmt, 6)
        )
        matched = TargetData(
          target: decoded.target,
          targetID: tid,
          sequenceNumber: seq,
          snapshotVersion: snap,
          lastLimboFreeSnapshotVersion: limboFree,
          resumeToken: tok
        )
        break
      }
      if let matched {
        cacheTargetInMemory(matched, forKey: targetKey)
      }
      return matched
    }
  }

  func addMatchingKeys(_ keys: Set<DocumentKey>, forTargetID targetID: Int32) throws {
    guard !keys.isEmpty else { return }
    try sqlite.runTransaction("addMatchingKeys") {
      try ensureGlobalsLoaded()
      let sql =
        "INSERT OR IGNORE INTO target_documents (target_id, path, sequence_number) "
          + "VALUES (?1, ?2, ?3);"
      try sqlite.withPreparedStatement(sql) { stmt in
        try SQLitePersistence.bindInt(stmt, index: 1, targetID)
        try SQLitePersistence.bindInt64(stmt, index: 3, listenSequence.previousSequenceNumber)
        for key in keys {
          let enc = EncodedPath.encode(key.path)
          try SQLitePersistence.bindUTF8(stmt, index: 2, enc)
          try sqlite.stepDone(stmt)
          sqlite3_reset(stmt)
        }
      }
    }
  }

  func removeMatchingKeys(_ keys: Set<DocumentKey>, forTargetID targetID: Int32) throws {
    guard !keys.isEmpty else { return }
    try sqlite.runTransaction("removeMatchingKeys") {
      let sql = "DELETE FROM target_documents WHERE target_id = ?1 AND path = ?2;"
      try sqlite.withPreparedStatement(sql) { stmt in
        try SQLitePersistence.bindInt(stmt, index: 1, targetID)
        for key in keys {
          let enc = EncodedPath.encode(key.path)
          try SQLitePersistence.bindUTF8(stmt, index: 2, enc)
          try sqlite.stepDone(stmt)
          sqlite3_reset(stmt)
        }
      }
    }
  }

  func removeMatchingKeys(forTargetID targetID: Int32) throws {
    let sql = "DELETE FROM target_documents WHERE target_id = ?1;"
    try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt(stmt, index: 1, targetID)
      try sqlite.stepDone(stmt)
    }
  }

  /// Writes `target_id = 0` LRU sentinel sequence-number rows for `keys` in `target_documents`.
  func writeDocumentSentinels(for keys: [DocumentKey], sequenceNumber: Int64) throws {
    guard !keys.isEmpty else { return }
    let sql = """
    INSERT OR REPLACE INTO target_documents (target_id, path, sequence_number)
    VALUES (0, ?1, ?2);
    """
    try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt64(stmt, index: 2, sequenceNumber)
      for key in keys {
        let enc = EncodedPath.encode(key.path)
        try SQLitePersistence.bindUTF8(stmt, index: 1, enc)
        try sqlite.stepDone(stmt)
        sqlite3_reset(stmt)
      }
    }
  }

  /// Removes `target_id = 0` LRU sentinel rows for evicted or deleted documents.
  func removeDocumentSentinels(for keys: [DocumentKey]) throws {
    guard !keys.isEmpty else { return }
    let chunkSize = SQLitePersistence.maxBatchChunkSize
    var start = 0
    while start < keys.count {
      let end = min(start + chunkSize, keys.count)
      let slice = keys[start ..< end]
      let placeholders = (1 ... slice.count).map { "?\($0)" }.joined(separator: ", ")
      let sql = "DELETE FROM target_documents WHERE target_id = 0 AND path IN (\(placeholders));"
      let shouldCache = slice.count <= 16 || slice.count == chunkSize
      try sqlite.withPreparedStatement(sql, cache: shouldCache) { stmt in
        for (offset, key) in slice.enumerated() {
          let enc = EncodedPath.encode(key.path)
          try SQLitePersistence.bindUTF8(stmt, index: Int32(offset + 1), enc)
        }
        try sqlite.stepDone(stmt)
      }
      start = end
    }
  }

  func matchingKeys(forTargetID targetID: Int32) throws -> Set<DocumentKey> {
    guard sqlite.rawDB != nil else { return [] }
    let sql = "SELECT path FROM target_documents WHERE target_id = ?1;"
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt(stmt, index: 1, targetID)
      var out: Set<DocumentKey> = []
      try sqlite.stepRows(stmt) {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return }
        let byteCount = Int(sqlite3_column_bytes(stmt, 0))
        // SAFETY: SQLite keeps `rawPtr` valid for `byteCount` bytes until the next `sqlite3_step`.
        let resPath = try EncodedPath.decodeUTF8(
          UnsafeBufferPointer(start: rawPtr, count: byteCount)
        )
        out.insert(DocumentKey(path: resPath))
      }
      return out
    }
  }

  func containsKey(_ key: DocumentKey) throws -> Bool {
    guard sqlite.rawDB != nil else { return false }
    let sql = "SELECT target_id FROM target_documents WHERE path = ?1 AND target_id != 0 LIMIT 1;"
    let enc = EncodedPath.encode(key.path)
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, enc)
      return try sqlite.stepRow(stmt)
    }
  }

  func lastRemoteSnapshotVersion() throws -> SnapshotVersion {
    try ensureGlobalsLoaded()
    return lastSnapVer
  }

  func setLastRemoteSnapshotVersion(_ version: SnapshotVersion) throws {
    try ensureGlobalsLoaded()
    try saveGlobals(
      highestID: highestTargetID,
      highestSeq: listenSequence.previousSequenceNumber,
      lastSnapVer: version,
      targetCount: targetCount
    )
    lastSnapVer = version
  }

  func allTargetData() throws -> [TargetData] {
    guard sqlite.rawDB != nil else { return [] }
    try ensureGlobalsLoaded()
    let sql = "SELECT target_proto FROM targets WHERE target_id >= 0;"
    return try sqlite.withPreparedStatement(sql) { stmt in
      var rows: [TargetData] = []
      try sqlite.stepRows(stmt) {
        if let blob = try SQLitePersistence.columnBlob(stmt, index: 0), !blob.isEmpty {
          let decoded = try localSerializer.decodeTargetData(blob)
          rows.append(decoded)
        }
      }
      return rows
    }
  }

  func clearInMemoryCaches() {
    inMemoryTargetsByTarget.removeAll(keepingCapacity: false)
    globalsLoaded = false
    sequenceNumberDirty = false
  }
}
