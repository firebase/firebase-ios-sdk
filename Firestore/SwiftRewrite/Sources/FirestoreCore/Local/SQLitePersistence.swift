// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/leveldb_persistence.{h,cc}
//   Android: firebase-firestore/.../local/SQLitePersistence.java, EncodedPath.java
//   Web:     packages/firestore/src/local/indexeddb_persistence.ts
// Swift divergence: native Apple SQLite3 WAL persistence (`libsqlite3`) with exclusive locking
// and `SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION`, plus a non-cooperative
// serial `DispatchQueue` executor (`FirestoreWorkerExecutor`) so synchronous disk I/O never blocks
// Swift Concurrency's cooperative thread pool.

import Dispatch
import Foundation
import SQLite3

/// Serial actor executor backed by a dedicated non-cooperative `DispatchQueue` so synchronous
/// `libsqlite3` disk I/O never starves Swift Concurrency's cooperative thread pool.
///
/// Uses `DispatchSerialQueue` directly on iOS 17+/macOS 14+/tvOS 17+/visionOS 1+ and a
/// `SerialExecutor` wrapper over a serial `DispatchQueue` on iOS 15-16/macOS 11-13.
final class FirestoreWorkerExecutor: SerialExecutor {
  private let queue: DispatchQueue

  init(label: String) {
    if #available(iOS 17.0, macOS 14.0, tvOS 17.0, visionOS 1.0, *) {
      self.queue = DispatchSerialQueue(label: label, qos: .userInitiated)
    } else {
      self.queue = DispatchQueue(label: label, qos: .userInitiated)
    }
  }

  func enqueue(_ job: UnownedJob) {
    let executor = asUnownedSerialExecutor()
    queue.async {
      job.runSynchronously(on: executor)
    }
  }

  func asUnownedSerialExecutor() -> UnownedSerialExecutor {
    if #available(iOS 17.0, macOS 14.0, tvOS 17.0, visionOS 1.0, *),
      let serialQueue = queue as? DispatchSerialQueue
    {
      return serialQueue.asUnownedSerialExecutor()
    }
    return UnownedSerialExecutor(ordinary: self)
  }
}

public enum SQLiteError: Error, Sendable, Equatable {
  case openFailed(code: Int32, message: String)
  case execFailed(code: Int32, message: String, sql: String)
  case prepareFailed(code: Int32, message: String, sql: String)
  case stepFailed(code: Int32, message: String)
  case walNotEnabled(actual: String)
  case invalidEncodedPath(String)
}

/// Firestore SQLite EncodedPath helper matching Android `EncodedPath.java:78-208`.
/// Escapes `0x01` -> `0x01 0x11`, `0x00` -> `0x01 0x10`, separates segments with `0x01 0x01`,
/// and always terminates with `0x01 0x01` (including for `ResourcePath([])`).
public enum EncodedPath {
  private static let escapeScalar = UnicodeScalar(0x01)!
  private static let encodedNull = UnicodeScalar(0x10)!
  private static let encodedEscape = UnicodeScalar(0x11)!
  private static let encodedSeparator = UnicodeScalar(0x01)!

  public static func encode(_ path: ResourcePath) -> String {
    var out = ""
    out.reserveCapacity(max(2, path.segments.count * 12))
    for segment in path.segments {
      for scalar in segment.unicodeScalars {
        if scalar.value == 0x01 {
          out.unicodeScalars.append(escapeScalar)
          out.unicodeScalars.append(encodedEscape)
        } else if scalar.value == 0x00 {
          out.unicodeScalars.append(escapeScalar)
          out.unicodeScalars.append(encodedNull)
        } else {
          out.unicodeScalars.append(scalar)
        }
      }
      out.unicodeScalars.append(escapeScalar)
      out.unicodeScalars.append(encodedSeparator)
    }
    if path.segments.isEmpty {
      out.unicodeScalars.append(escapeScalar)
      out.unicodeScalars.append(encodedSeparator)
    }
    return out
  }

  public static func decode(_ encoded: String) throws -> ResourcePath {
    let scalars = Array(encoded.unicodeScalars)
    guard scalars.count >= 2,
      scalars[scalars.count - 2] == escapeScalar,
      scalars[scalars.count - 1] == encodedSeparator
    else {
      throw SQLiteError.invalidEncodedPath("Missing trailing separator")
    }
    if scalars.count == 2 {
      return ResourcePath([])
    }
    var segments: [String] = []
    var current = String.UnicodeScalarView()
    var i = 0
    while i < scalars.count {
      let s = scalars[i]
      if s == escapeScalar {
        guard i + 1 < scalars.count else {
          throw SQLiteError.invalidEncodedPath("Truncated escape sequence")
        }
        let next = scalars[i + 1]
        if next == encodedSeparator {
          segments.append(String(current))
          current = String.UnicodeScalarView()
        } else if next == encodedEscape {
          current.append(escapeScalar)
        } else if next == encodedNull {
          current.append(UnicodeScalar(0x00)!)
        } else {
          throw SQLiteError.invalidEncodedPath("Unknown escape code: \(next.value)")
        }
        i += 2
      } else {
        current.append(s)
        i += 1
      }
    }
    return ResourcePath(segments)
  }

  /// Computes the exclusive upper bound for prefix range queries on non-empty encoded paths.
  public static func prefixSuccessor(_ encoded: String) throws -> String {
    var scalars = Array(encoded.unicodeScalars)
    guard scalars.count >= 2,
      scalars[scalars.count - 2] == escapeScalar,
      scalars[scalars.count - 1] == encodedSeparator
    else {
      throw SQLiteError.invalidEncodedPath("EncodedPath must end with separator 0x01 0x01")
    }
    guard scalars.count > 2 else {
      throw SQLiteError.invalidEncodedPath("Cannot compute prefixSuccessor of empty root path")
    }
    scalars[scalars.count - 1] = UnicodeScalar(0x02)!
    return String(String.UnicodeScalarView(scalars))
  }
}

private final class TraceBox {
  let callback: @Sendable (String) -> Void
  init(_ callback: @escaping @Sendable (String) -> Void) {
    self.callback = callback
  }
}

/// Core SQLite persistence layer configured per `swift-prototype-architecture-contract.md`.
/// Designed to be owned strictly inside the `WorkerQueue`-isolated engine actor.
public final class SQLitePersistence {
  internal static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
  internal static let maxBatchChunkSize = 500

  public let fileURL: URL?
  private var db: OpaquePointer?
  internal var rawDB: OpaquePointer? { db }
  private var traceBox: TraceBox?
  /// In-memory per-user pending mutation count for O(1) `hasPendingWrites` checks.
  public private(set) var pendingMutationCountByUser: [String: Int] = [:]

  public init(fileURL: URL?) throws {
    self.fileURL = fileURL
    let path = fileURL?.path ?? ":memory:"

    var flags: Int32 = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
    #if os(iOS) || os(tvOS) || os(visionOS)
    flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
    #endif

    var handle: OpaquePointer?
    let rc = sqlite3_open_v2(path, &handle, flags, nil)
    guard rc == SQLITE_OK, let opened = handle else {
      let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed"
      if let handle { sqlite3_close_v2(handle) }
      throw SQLiteError.openFailed(code: rc, message: msg)
    }
    self.db = opened

    try configurePragmas(isInMemory: fileURL == nil)
    try SQLiteSchema(persistence: self).runMigrations()
    if let fileURL {
      excludeFromBackup(fileURL)
    }
  }

  deinit {
    close()
  }

  public func close() {
    if let db {
      sqlite3_trace_v2(db, 0, nil, nil)
      traceBox = nil
      sqlite3_close_v2(db)
      self.db = nil
    }
  }

  /// Installs a `sqlite3_trace_v2(SQLITE_TRACE_STMT)` callback to capture actual SQL statements
  /// executed by `LocalStore` for runtime query-plan auditing.
  public func installSQLTrace(_ callback: (@Sendable (String) -> Void)?) {
    guard let db else { return }
    guard let callback else {
      sqlite3_trace_v2(db, 0, nil, nil)
      traceBox = nil
      return
    }
    let box = TraceBox(callback)
    self.traceBox = box
    let ctx = Unmanaged.passUnretained(box).toOpaque()
    sqlite3_trace_v2(
      db,
      UInt32(SQLITE_TRACE_STMT),
      { _, context, stmtPtr, sqlPtr in
        guard let context else { return 0 }
        let box = Unmanaged<TraceBox>.fromOpaque(context).takeUnretainedValue()
        if let sqlPtr {
          let cstr = sqlPtr.assumingMemoryBound(to: CChar.self)
          box.callback(String(cString: cstr))
        } else if let stmtPtr {
          if let sql = sqlite3_sql(OpaquePointer(stmtPtr)) {
            box.callback(String(cString: sql))
          }
        }
        return 0
      },
      ctx
    )
  }

  private func excludeFromBackup(_ dbURL: URL) {
    var urls = [dbURL]
    let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
    let shmURL = URL(fileURLWithPath: dbURL.path + "-shm")
    if FileManager.default.fileExists(atPath: walURL.path) { urls.append(walURL) }
    if FileManager.default.fileExists(atPath: shmURL.path) { urls.append(shmURL) }
    for var url in urls {
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try? url.setResourceValues(values)
    }
  }

  private func configurePragmas(isInMemory: Bool) throws {
    try execute("PRAGMA auto_vacuum = INCREMENTAL;")
    if !isInMemory {
      // locking_mode = EXCLUSIVE MUST be set before switching journal_mode to WAL.
      try execute("PRAGMA locking_mode = EXCLUSIVE;")
      let mode = try querySingleString("PRAGMA journal_mode = WAL;")?.lowercased() ?? ""
      guard mode == "wal" else {
        throw SQLiteError.walNotEnabled(actual: mode)
      }
    }
    try execute("PRAGMA synchronous = NORMAL;")
    try execute("PRAGMA temp_store = MEMORY;")
    try execute("PRAGMA cache_size = -4000;")
    try execute("PRAGMA mmap_size = 0;")
    try execute("PRAGMA busy_timeout = 5000;")
    try execute("PRAGMA foreign_keys = OFF;")
  }

  /// Returns the current SQLite schema version from `PRAGMA user_version`.
  public func schemaVersion() throws -> Int32 {
    guard let raw = try querySingleString("PRAGMA user_version;"), let ver = Int32(raw) else {
      return 0
    }
    return ver
  }

  /// Reads a value from the `globals` table (for example, `"session_token"`).
  public func getGlobal(name: String) throws -> Data? {
    guard let db else { return nil }
    let sql = "SELECT value FROM globals WHERE name = ?1;"
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, name, -1, Self.transientDestructor)
    if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_blob(stmt, 0) {
      return Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, 0)))
    }
    return nil
  }

  /// Writes a value into the `globals` table (for example, `"session_token"`).
  public func setGlobal(name: String, value: Data) throws {
    guard let db else { return }
    let sql = """
      INSERT INTO globals (name, value) VALUES (?1, ?2)
      ON CONFLICT(name) DO UPDATE SET value = excluded.value;
      """
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, name, -1, Self.transientDestructor)
    value.withUnsafeBytes { raw in
      _ = sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), Self.transientDestructor)
    }
    let step = sqlite3_step(stmt)
    guard step == SQLITE_DONE else {
      throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
    }
  }

  /// Returns whether a named data migration has already been recorded in `data_migrations`.
  public func hasDataMigration(_ name: String) throws -> Bool {
    guard let db else { return false }
    let sql = "SELECT 1 FROM data_migrations WHERE migration_name = ?1 LIMIT 1;"
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, name, -1, Self.transientDestructor)
    return sqlite3_step(stmt) == SQLITE_ROW
  }

  /// Records a completed data migration in `data_migrations`.
  public func recordDataMigration(_ name: String) throws {
    guard let db else { return }
    let sql = "INSERT OR IGNORE INTO data_migrations (migration_name) VALUES (?1);"
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, name, -1, Self.transientDestructor)
    let step = sqlite3_step(stmt)
    guard step == SQLITE_DONE else {
      throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
    }
  }

  /// Returns the `detail` lines from `EXPLAIN QUERY PLAN <sql>` on the open connection.
  public func explainQueryPlan(_ sql: String) throws -> [String] {
    guard let db else {
      throw SQLiteError.prepareFailed(code: SQLITE_MISUSE, message: "Database closed", sql: sql)
    }
    let explainSQL = "EXPLAIN QUERY PLAN \(sql)"
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, explainSQL, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(
        code: rc, message: String(cString: sqlite3_errmsg(db)), sql: explainSQL)
    }
    defer { sqlite3_finalize(stmt) }
    var details: [String] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      if let cstr = sqlite3_column_text(stmt, 3) {
        details.append(String(cString: cstr))
      }
    }
    return details
  }

  public func execute(_ sql: String) throws {
    guard let db else {
      throw SQLiteError.execFailed(code: SQLITE_MISUSE, message: "Database closed", sql: sql)
    }
    var errMsg: UnsafeMutablePointer<CChar>?
    let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
    if rc != SQLITE_OK {
      let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
      if let errMsg { sqlite3_free(errMsg) }
      throw SQLiteError.execFailed(code: rc, message: msg, sql: sql)
    }
  }

  public func querySingleString(_ sql: String) throws -> String? {
    guard let db else {
      throw SQLiteError.prepareFailed(code: SQLITE_MISUSE, message: "Database closed", sql: sql)
    }
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(
        code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    let step = sqlite3_step(stmt)
    if step == SQLITE_ROW {
      if sqlite3_column_type(stmt, 0) == SQLITE_NULL {
        return nil
      }
      if let cstr = sqlite3_column_text(stmt, 0) {
        return String(cString: cstr)
      }
      return String(sqlite3_column_int64(stmt, 0))
    } else if step == SQLITE_DONE {
      return nil
    } else {
      throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
    }
  }
}
