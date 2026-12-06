// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/leveldb_target_cache.{h,cc}
//   Android: firebase-firestore/.../local/SQLiteTargetCache.java
//   Web:     packages/firestore/src/local/indexeddb_target_cache.ts
// Swift divergence: persists both `target_proto` (via `LocalSerializer`) and explicit
// `last_limbo_free_snapshot_version_{seconds,nanos}` columns so `QueryEngine` incremental
// execution survives process restarts without full collection scans.

import Foundation
import SQLite3

/// SQLite implementation of `TargetCache`.
final class SQLiteTargetCache: TargetCache {
  private let sqlite: SQLitePersistence
  private let localSerializer: LocalSerializer
  private var inMemoryTargetsByCanonical: [String: TargetData] = [:]
  private var highestTargetID: Int32 = 0
  private var highestSeq: Int64 = 0
  private var lastSnapVer: SnapshotVersion = .zero

  init(sqlite: SQLitePersistence, localSerializer: LocalSerializer) {
    self.sqlite = sqlite
    self.localSerializer = localSerializer
    loadGlobals()
  }

  private func loadGlobals() {
    guard let db = sqlite.rawDB else { return }
    let sql = """
      SELECT highest_target_id, highest_listen_sequence_number,
             last_remote_snapshot_version_seconds, last_remote_snapshot_version_nanos
      FROM target_globals LIMIT 1;
      """
    var stmt: OpaquePointer?
    if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
      defer { sqlite3_finalize(stmt) }
      if sqlite3_step(stmt) == SQLITE_ROW {
        highestTargetID = sqlite3_column_int(stmt, 0)
        highestSeq = sqlite3_column_int64(stmt, 1)
        lastSnapVer = Timestamp(
          seconds: sqlite3_column_int64(stmt, 2),
          nanoseconds: sqlite3_column_int(stmt, 3)
        )
      }
    }
  }

  private func saveGlobals() {
    guard sqlite.rawDB != nil else { return }
    let sql = """
      UPDATE target_globals
      SET highest_target_id = ?1,
          highest_listen_sequence_number = ?2,
          last_remote_snapshot_version_seconds = ?3,
          last_remote_snapshot_version_nanos = ?4,
          target_count = ?5;
      """
    try? sqlite.withPreparedStatement(sql) { stmt in
      sqlite3_bind_int(stmt, 1, highestTargetID)
      sqlite3_bind_int64(stmt, 2, highestSeq)
      sqlite3_bind_int64(stmt, 3, lastSnapVer.seconds)
      sqlite3_bind_int(stmt, 4, lastSnapVer.nanoseconds)
      sqlite3_bind_int64(stmt, 5, Int64(inMemoryTargetsByCanonical.count))
      _ = sqlite3_step(stmt)
    }
  }

  func allocateTargetID() throws -> Int32 {
    highestTargetID += 2
    saveGlobals()
    return highestTargetID
  }

  func nextSequenceNumber() throws -> Int64 {
    highestSeq += 1
    saveGlobals()
    return highestSeq
  }

  func addTargetData(_ targetData: TargetData) throws {
    let prevCount = inMemoryTargetsByCanonical.count
    let prevHighestID = highestTargetID
    let prevHighestSeq = highestSeq
    inMemoryTargetsByCanonical[targetData.target.canonicalID] = targetData
    highestTargetID = max(highestTargetID, targetData.targetID)
    highestSeq = max(highestSeq, targetData.sequenceNumber)
    let globalsChanged =
      inMemoryTargetsByCanonical.count != prevCount
      || highestTargetID != prevHighestID
      || highestSeq != prevHighestSeq
    guard sqlite.rawDB != nil else { return }
    let protoBytes = try localSerializer.encodeTargetData(targetData)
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
      targetData.target.canonicalID.withCString { cidC in
        targetData.resumeToken.withUnsafeBytes { tokRaw in
          protoBytes.withUnsafeBytes { protoRaw in
            sqlite3_bind_int(stmt, 1, targetData.targetID)
            sqlite3_bind_text(stmt, 2, cidC, -1, SQLitePersistence.staticDestructor)
            sqlite3_bind_int64(stmt, 3, targetData.snapshotVersion.seconds)
            sqlite3_bind_int(stmt, 4, targetData.snapshotVersion.nanoseconds)
            _ = sqlite3_bind_blob(stmt, 5, tokRaw.baseAddress, Int32(tokRaw.count), SQLitePersistence.staticDestructor)
            sqlite3_bind_int64(stmt, 6, targetData.sequenceNumber)
            sqlite3_bind_int64(stmt, 7, targetData.lastLimboFreeSnapshotVersion.seconds)
            sqlite3_bind_int(stmt, 8, targetData.lastLimboFreeSnapshotVersion.nanoseconds)
            _ = sqlite3_bind_blob(stmt, 9, protoRaw.baseAddress, Int32(protoRaw.count), SQLitePersistence.staticDestructor)
            _ = sqlite3_step(stmt)
          }
        }
      }
    }
    if globalsChanged {
      saveGlobals()
    }
  }

  func updateTargetData(_ targetData: TargetData) throws {
    try addTargetData(targetData)
  }

  func removeTargetData(_ targetData: TargetData) throws {
    inMemoryTargetsByCanonical.removeValue(forKey: targetData.target.canonicalID)
    try removeMatchingKeys(forTargetID: targetData.targetID)
    guard sqlite.rawDB != nil else { return }
    let sql = "DELETE FROM targets WHERE target_id = ?1;"
    try sqlite.withPreparedStatement(sql) { stmt in
      sqlite3_bind_int(stmt, 1, targetData.targetID)
      _ = sqlite3_step(stmt)
    }
    saveGlobals()
  }

  func targetData(for target: Target) throws -> TargetData? {
    if let cached = inMemoryTargetsByCanonical[target.canonicalID] {
      return cached
    }
    guard sqlite.rawDB != nil else { return nil }
    let sql = """
      SELECT target_id, snapshot_version_seconds, snapshot_version_nanos,
             resume_token, last_listen_sequence_number,
             last_limbo_free_snapshot_version_seconds, last_limbo_free_snapshot_version_nanos
      FROM targets WHERE canonical_id = ?1 LIMIT 1;
      """
    return try sqlite.withPreparedStatement(sql) { stmt in
      target.canonicalID.withCString { cidC in
        sqlite3_bind_text(stmt, 1, cidC, -1, SQLitePersistence.staticDestructor)
        if sqlite3_step(stmt) == SQLITE_ROW {
          let tid = sqlite3_column_int(stmt, 0)
          let snap = Timestamp(seconds: sqlite3_column_int64(stmt, 1), nanoseconds: sqlite3_column_int(stmt, 2))
          let tok: Data
          if let ptr = sqlite3_column_blob(stmt, 3) {
            tok = Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, 3)))
          } else {
            tok = Data()
          }
          let seq = sqlite3_column_int64(stmt, 4)
          let limboFree = Timestamp(seconds: sqlite3_column_int64(stmt, 5), nanoseconds: sqlite3_column_int(stmt, 6))
          let td = TargetData(
            target: target,
            targetID: tid,
            sequenceNumber: seq,
            snapshotVersion: snap,
            lastLimboFreeSnapshotVersion: limboFree,
            resumeToken: tok
          )
          inMemoryTargetsByCanonical[target.canonicalID] = td
          return td
        }
        return nil
      }
    }
  }

  func addMatchingKeys(_ keys: Set<DocumentKey>, forTargetID targetID: Int32) throws {
    guard sqlite.rawDB != nil, !keys.isEmpty else { return }
    let sql = "INSERT OR IGNORE INTO target_documents (target_id, path, sequence_number) VALUES (?1, ?2, ?3);"
    try sqlite.withPreparedStatement(sql) { stmt in
      sqlite3_bind_int(stmt, 1, targetID)
      sqlite3_bind_int64(stmt, 3, highestSeq)
      for key in keys {
        let enc = EncodedPath.encode(key.path)
        enc.withCString { pathC in
          sqlite3_bind_text(stmt, 2, pathC, -1, SQLitePersistence.staticDestructor)
          _ = sqlite3_step(stmt)
          sqlite3_reset(stmt)
        }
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
        enc.withCString { pathC in
          sqlite3_bind_text(stmt, 2, pathC, -1, SQLitePersistence.staticDestructor)
          _ = sqlite3_step(stmt)
          sqlite3_reset(stmt)
        }
      }
    }
  }

  func removeMatchingKeys(forTargetID targetID: Int32) throws {
    guard sqlite.rawDB != nil else { return }
    let sql = "DELETE FROM target_documents WHERE target_id = ?1;"
    try sqlite.withPreparedStatement(sql) { stmt in
      sqlite3_bind_int(stmt, 1, targetID)
      _ = sqlite3_step(stmt)
    }
  }

  func matchingKeys(forTargetID targetID: Int32) throws -> Set<DocumentKey> {
    guard sqlite.rawDB != nil else { return [] }
    let sql = "SELECT path FROM target_documents WHERE target_id = ?1;"
    return try sqlite.withPreparedStatement(sql) { stmt in
      sqlite3_bind_int(stmt, 1, targetID)
      var out: Set<DocumentKey> = []
      while sqlite3_step(stmt) == SQLITE_ROW {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { continue }
        let resPath = try EncodedPath.decodeUTF8(
          UnsafeBufferPointer(start: rawPtr, count: Int(sqlite3_column_bytes(stmt, 0))))
        out.insert(DocumentKey(path: resPath))
      }
      return out
    }
  }

  func containsKey(_ key: DocumentKey) throws -> Bool {
    guard sqlite.rawDB != nil else { return false }
    let sql = "SELECT target_id FROM target_documents WHERE path = ?1 LIMIT 1;"
    let enc = EncodedPath.encode(key.path)
    return try sqlite.withPreparedStatement(sql) { stmt in
      enc.withCString { pathC in
        sqlite3_bind_text(stmt, 1, pathC, -1, SQLitePersistence.staticDestructor)
        return sqlite3_step(stmt) == SQLITE_ROW
      }
    }
  }

  func lastRemoteSnapshotVersion() throws -> SnapshotVersion { lastSnapVer }

  func setLastRemoteSnapshotVersion(_ version: SnapshotVersion) throws {
    lastSnapVer = version
    saveGlobals()
  }

  func allTargetData() throws -> [TargetData] {
    guard sqlite.rawDB != nil else { return Array(inMemoryTargetsByCanonical.values) }
    let sql = "SELECT target_proto FROM targets WHERE target_id >= 0;"
    let out: [TargetData] = (try? sqlite.withPreparedStatement(sql) { stmt in
      var rows: [TargetData] = []
      while sqlite3_step(stmt) == SQLITE_ROW {
        if let ptr = sqlite3_column_blob(stmt, 0) {
          let len = Int(sqlite3_column_bytes(stmt, 0))
          if len > 0, let decoded = try? localSerializer.decodeTargetData(Data(bytes: ptr, count: len)) {
            rows.append(decoded)
            inMemoryTargetsByCanonical[decoded.target.canonicalID] = decoded
          }
        }
      }
      return rows
    }) ?? []
    return out.isEmpty ? Array(inMemoryTargetsByCanonical.values) : out
  }

  func clearInMemoryCaches() {
    inMemoryTargetsByCanonical.removeAll(keepingCapacity: false)
  }
}
