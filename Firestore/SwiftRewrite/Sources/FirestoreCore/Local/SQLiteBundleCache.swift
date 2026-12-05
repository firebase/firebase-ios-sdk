// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/leveldb_bundle_cache.{h,cc}
//   Android: firebase-firestore/.../local/SQLiteBundleCache.java
//   Web:     packages/firestore/src/local/indexeddb_bundle_cache.ts
// Swift divergence: persists full `BundledQuery` protobuf bytes (including filters, ordering,
// bounds, and limit type) via `LocalSerializer` into `named_queries.bundled_query_proto`.

import Foundation
import SQLite3

/// SQLite implementation of `BundleCache`.
final class SQLiteBundleCache: BundleCache {
  private let sqlite: SQLitePersistence
  private let localSerializer: LocalSerializer
  private var inMemoryNamedQueries: [String: NamedQuery] = [:]

  init(sqlite: SQLitePersistence, localSerializer: LocalSerializer) {
    self.sqlite = sqlite
    self.localSerializer = localSerializer
  }

  func bundleMetadata(forBundleID bundleID: String) throws -> BundleMetadata? {
    guard let db = sqlite.rawDB else { return nil }
    let sql = """
      SELECT create_time_seconds, create_time_nanos, schema_version, total_documents, total_bytes
      FROM bundles WHERE bundle_id = ?1;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, bundleID, -1, SQLitePersistence.transientDestructor)
    if sqlite3_step(stmt) == SQLITE_ROW {
      let sec = sqlite3_column_int64(stmt, 0)
      let nanos = sqlite3_column_int(stmt, 1)
      let ver = sqlite3_column_int(stmt, 2)
      let docs = sqlite3_column_int(stmt, 3)
      let bytes = sqlite3_column_int64(stmt, 4)
      return BundleMetadata(
        bundleID: bundleID,
        schemaVersion: ver,
        createTime: Timestamp(seconds: sec, nanoseconds: nanos),
        totalDocuments: docs,
        totalBytes: bytes
      )
    }
    return nil
  }

  func saveBundleMetadata(_ metadata: BundleMetadata) throws {
    guard let db = sqlite.rawDB else { return }
    let sql = """
      INSERT INTO bundles (bundle_id, create_time_seconds, create_time_nanos, schema_version, total_documents, total_bytes)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6)
      ON CONFLICT(bundle_id) DO UPDATE SET
        create_time_seconds = excluded.create_time_seconds,
        create_time_nanos = excluded.create_time_nanos,
        schema_version = excluded.schema_version,
        total_documents = excluded.total_documents,
        total_bytes = excluded.total_bytes;
      """
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, metadata.bundleID, -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_int64(stmt, 2, metadata.createTime.seconds)
    sqlite3_bind_int(stmt, 3, metadata.createTime.nanoseconds)
    sqlite3_bind_int(stmt, 4, metadata.schemaVersion)
    sqlite3_bind_int(stmt, 5, metadata.totalDocuments)
    sqlite3_bind_int64(stmt, 6, metadata.totalBytes)
    let step = sqlite3_step(stmt)
    guard step == SQLITE_DONE else {
      throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
    }
  }

  func namedQuery(forName name: String) throws -> NamedQuery? {
    if let cached = inMemoryNamedQueries[name] { return cached }
    guard let db = sqlite.rawDB else { return nil }
    let sql = "SELECT read_time_seconds, read_time_nanos, bundled_query_proto FROM named_queries WHERE name = ?1;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, name, -1, SQLitePersistence.transientDestructor)
    if sqlite3_step(stmt) == SQLITE_ROW {
      let sec = sqlite3_column_int64(stmt, 0)
      let nanos = sqlite3_column_int(stmt, 1)
      let ptr = sqlite3_column_blob(stmt, 2)
      let len = Int(sqlite3_column_bytes(stmt, 2))
      if let ptr, len > 0 {
        let bundled = try localSerializer.decodeBundledQuery(Data(bytes: ptr, count: len))
        let named = NamedQuery(
          name: name,
          bundledQuery: bundled,
          readTime: Timestamp(seconds: sec, nanoseconds: nanos)
        )
        inMemoryNamedQueries[name] = named
        return named
      }
    }
    return nil
  }

  func saveNamedQuery(_ query: NamedQuery) throws {
    inMemoryNamedQueries[query.name] = query
    guard let db = sqlite.rawDB else { return }
    let protoBytes = try localSerializer.encodeBundledQuery(query.bundledQuery)
    let sql = """
      INSERT INTO named_queries (name, read_time_seconds, read_time_nanos, bundled_query_proto)
      VALUES (?1, ?2, ?3, ?4)
      ON CONFLICT(name) DO UPDATE SET
        read_time_seconds = excluded.read_time_seconds,
        read_time_nanos = excluded.read_time_nanos,
        bundled_query_proto = excluded.bundled_query_proto;
      """
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, query.name, -1, SQLitePersistence.transientDestructor)
    sqlite3_bind_int64(stmt, 2, query.readTime.seconds)
    sqlite3_bind_int(stmt, 3, query.readTime.nanoseconds)
    protoBytes.withUnsafeBytes { raw in
      _ = sqlite3_bind_blob(stmt, 4, raw.baseAddress, Int32(raw.count), SQLitePersistence.transientDestructor)
    }
    let step = sqlite3_step(stmt)
    guard step == SQLITE_DONE else {
      throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
    }
  }
}
