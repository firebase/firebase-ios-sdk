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
final class SQLiteTargetCache: TargetCache {
  private let sqlite: SQLitePersistence
  private let localSerializer: LocalSerializer
  private var cachedRollbackGen: Int
  private var globalsLoaded: Bool = false
  private var inMemoryTargetsByTarget: [ExactTargetKey: TargetData] = [:]
  private var highestTargetID: Int32 = 0
  private var highestSeq: Int64 = 0
  private var lastSnapVer: SnapshotVersion = .zero
  private var targetCount: Int64 = 0

  init(sqlite: SQLitePersistence, localSerializer: LocalSerializer) {
    self.sqlite = sqlite
    self.localSerializer = localSerializer
    cachedRollbackGen = sqlite.rollbackGeneration
  }

  private func syncWithRollbackGeneration() {
    if cachedRollbackGen != sqlite.rollbackGeneration {
      cachedRollbackGen = sqlite.rollbackGeneration
      inMemoryTargetsByTarget.removeAll()
      globalsLoaded = false
    }
  }

  private func ensureGlobalsLoaded() throws {
    syncWithRollbackGeneration()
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
        highestSeq = sqlite3_column_int64(stmt, 1)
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
    guard sqlite.rawDB != nil else { return }
    let sql = """
    UPDATE target_globals
    SET highest_target_id = ?1,
        highest_listen_sequence_number = ?2,
        last_remote_snapshot_version_seconds = ?3,
        last_remote_snapshot_version_nanos = ?4,
        target_count = ?5;
    """
    try sqlite.withPreparedStatement(sql) { stmt in
      sqlite3_bind_int(stmt, 1, highestID)
      sqlite3_bind_int64(stmt, 2, highestSeq)
      sqlite3_bind_int64(stmt, 3, lastSnapVer.seconds)
      sqlite3_bind_int(stmt, 4, lastSnapVer.nanoseconds)
      sqlite3_bind_int64(stmt, 5, targetCount)
      try sqlite.stepDone(stmt)
    }
  }

  func allocateTargetID() throws -> Int32 {
    try ensureGlobalsLoaded()
    let nextID = highestTargetID + 2
    try saveGlobals(
      highestID: nextID,
      highestSeq: highestSeq,
      lastSnapVer: lastSnapVer,
      targetCount: targetCount
    )
    highestTargetID = nextID
    return nextID
  }

  func nextSequenceNumber() throws -> Int64 {
    try ensureGlobalsLoaded()
    let nextSeq = highestSeq + 1
    try saveGlobals(
      highestID: highestTargetID,
      highestSeq: nextSeq,
      lastSnapVer: lastSnapVer,
      targetCount: targetCount
    )
    highestSeq = nextSeq
    return nextSeq
  }

  private func targetRowExists(targetID: Int32) throws -> Bool {
    let sql = "SELECT 1 FROM targets WHERE target_id = ?1 LIMIT 1;"
    return try sqlite.withPreparedStatement(sql) { stmt in
      sqlite3_bind_int(stmt, 1, targetID)
      return try sqlite.stepRow(stmt)
    }
  }

  func addTargetData(_ targetData: TargetData) throws {
    try ensureGlobalsLoaded()
    guard sqlite.rawDB != nil else { return }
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
      last_limbo_free_snapshot_version_seconds = excluded.last_limbo_free_snapshot_version_seconds,
      last_limbo_free_snapshot_version_nanos = excluded.last_limbo_free_snapshot_version_nanos,
      target_proto = excluded.target_proto;
    """
    try sqlite.withPreparedStatement(sql) { stmt in
      sqlite3_bind_int(stmt, 1, targetData.targetID)
      SQLitePersistence.bindUTF8(stmt, index: 2, targetData.target.canonicalID)
      sqlite3_bind_int64(stmt, 3, targetData.snapshotVersion.seconds)
      sqlite3_bind_int(stmt, 4, targetData.snapshotVersion.nanoseconds)
      SQLitePersistence.bindBlob(stmt, index: 5, targetData.resumeToken)
      sqlite3_bind_int64(stmt, 6, targetData.sequenceNumber)
      sqlite3_bind_int64(stmt, 7, targetData.lastLimboFreeSnapshotVersion.seconds)
      sqlite3_bind_int(stmt, 8, targetData.lastLimboFreeSnapshotVersion.nanoseconds)
      try SQLitePersistence.withStaticBlob(stmt, index: 9, protoBytes) {
        try sqlite.stepDone(stmt)
      }
    }

    let nextTargetCount = existed ? targetCount : (targetCount + 1)
    let nextHighestID = max(highestTargetID, targetData.targetID)
    let nextHighestSeq = max(highestSeq, targetData.sequenceNumber)
    if nextTargetCount != targetCount || nextHighestID != highestTargetID || nextHighestSeq !=
      highestSeq {
      try saveGlobals(
        highestID: nextHighestID,
        highestSeq: nextHighestSeq,
        lastSnapVer: lastSnapVer,
        targetCount: nextTargetCount
      )
      targetCount = nextTargetCount
      highestTargetID = nextHighestID
      highestSeq = nextHighestSeq
    }
    inMemoryTargetsByTarget[ExactTargetKey(target: targetData.target)] = targetData
  }

  func updateTargetData(_ targetData: TargetData) throws {
    try addTargetData(targetData)
  }

  func removeTargetData(_ targetData: TargetData) throws {
    try ensureGlobalsLoaded()
    try removeMatchingKeys(forTargetID: targetData.targetID)
    guard let db = sqlite.rawDB else { return }
    let sql = "DELETE FROM targets WHERE target_id = ?1;"
    let deleted: Int64 = try sqlite.withPreparedStatement(sql) { stmt in
      sqlite3_bind_int(stmt, 1, targetData.targetID)
      try sqlite.stepDone(stmt)
      return Int64(sqlite3_changes(db))
    }
    let nextTargetCount = max(0, targetCount - deleted)
    if deleted > 0 {
      try saveGlobals(
        highestID: highestTargetID,
        highestSeq: highestSeq,
        lastSnapVer: lastSnapVer,
        targetCount: nextTargetCount
      )
      targetCount = nextTargetCount
    }
    inMemoryTargetsByTarget.removeValue(forKey: ExactTargetKey(target: targetData.target))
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
      SQLitePersistence.bindUTF8(stmt, index: 1, target.canonicalID)
      var matched: TargetData?
      try sqlite.stepRows(stmt) {
        if matched != nil { return }
        guard let protoBlob = SQLitePersistence.columnBlob(stmt, index: 7),
              !protoBlob.isEmpty else {
          return
        }
        let decoded = try localSerializer.decodeTargetData(protoBlob)
        guard ExactTargetKey(target: decoded.target) == targetKey else {
          return
        }
        let tid = sqlite3_column_int(stmt, 0)
        let snap = Timestamp(
          seconds: sqlite3_column_int64(stmt, 1),
          nanoseconds: sqlite3_column_int(stmt, 2)
        )
        let tok = SQLitePersistence.columnBlob(stmt, index: 3) ?? Data()
        let seq = sqlite3_column_int64(stmt, 4)
        let limboFree = Timestamp(
          seconds: sqlite3_column_int64(stmt, 5),
          nanoseconds: sqlite3_column_int(stmt, 6)
        )
        let td = TargetData(
          target: decoded.target,
          targetID: tid,
          sequenceNumber: seq,
          snapshotVersion: snap,
          lastLimboFreeSnapshotVersion: limboFree,
          resumeToken: tok
        )
        matched = td
      }
      if let matched {
        inMemoryTargetsByTarget[targetKey] = matched
      }
      return matched
    }
  }

  func addMatchingKeys(_ keys: Set<DocumentKey>, forTargetID targetID: Int32) throws {
    guard sqlite.rawDB != nil, !keys.isEmpty else { return }
    try ensureGlobalsLoaded()
    let sql =
      "INSERT OR IGNORE INTO target_documents (target_id, path, sequence_number) VALUES (?1, ?2, ?3);"
    try sqlite.withPreparedStatement(sql) { stmt in
      sqlite3_bind_int(stmt, 1, targetID)
      sqlite3_bind_int64(stmt, 3, highestSeq)
      for key in keys {
        let enc = EncodedPath.encode(key.path)
        SQLitePersistence.bindUTF8(stmt, index: 2, enc)
        try sqlite.stepDone(stmt)
        sqlite3_reset(stmt)
      }
    }
  }

  func removeMatchingKeys(_ keys: Set<DocumentKey>, forTargetID targetID: Int32) throws {
    guard sqlite.rawDB != nil, !keys.isEmpty else { return }
    let sql = "DELETE FROM target_documents WHERE target_id = ?1 AND path = ?2;"
    try sqlite.withPreparedStatement(sql) { stmt in
      sqlite3_bind_int(stmt, 1, targetID)
      for key in keys {
        let enc = EncodedPath.encode(key.path)
        SQLitePersistence.bindUTF8(stmt, index: 2, enc)
        try sqlite.stepDone(stmt)
        sqlite3_reset(stmt)
      }
    }
  }

  func removeMatchingKeys(forTargetID targetID: Int32) throws {
    guard sqlite.rawDB != nil else { return }
    let sql = "DELETE FROM target_documents WHERE target_id = ?1;"
    try sqlite.withPreparedStatement(sql) { stmt in
      sqlite3_bind_int(stmt, 1, targetID)
      try sqlite.stepDone(stmt)
    }
  }

  func matchingKeys(forTargetID targetID: Int32) throws -> Set<DocumentKey> {
    guard sqlite.rawDB != nil else { return [] }
    let sql = "SELECT path FROM target_documents WHERE target_id = ?1;"
    return try sqlite.withPreparedStatement(sql) { stmt in
      sqlite3_bind_int(stmt, 1, targetID)
      var out: Set<DocumentKey> = []
      try sqlite.stepRows(stmt) {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return }
        // SAFETY: SQLite guarantees `rawPtr` is valid for `sqlite3_column_bytes(stmt, 0)` bytes until next step.
        let resPath = try EncodedPath.decodeUTF8(
          UnsafeBufferPointer(start: rawPtr, count: Int(sqlite3_column_bytes(stmt, 0)))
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
      SQLitePersistence.bindUTF8(stmt, index: 1, enc)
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
      highestSeq: highestSeq,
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
        if let blob = SQLitePersistence.columnBlob(stmt, index: 0), !blob.isEmpty {
          let decoded = try localSerializer.decodeTargetData(blob)
          rows.append(decoded)
          inMemoryTargetsByTarget[ExactTargetKey(target: decoded.target)] = decoded
        }
      }
      return rows
    }
  }

  func clearInMemoryCaches() {
    inMemoryTargetsByTarget.removeAll(keepingCapacity: false)
    globalsLoaded = false
  }
}
