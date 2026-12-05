import Foundation
import SQLite3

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
    try createSchema()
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

  private func createSchema() throws {
    // Standard rowid tables for BLOB payloads (remote_documents, document_overlays, mutations)
    // to avoid SQLite WITHOUT ROWID B-tree bloat on multi-KB document blobs.
    // `collection_path` is stored as an exact-equality column BEFORE `read_time_seconds` so
    // delta queries seek directly in O(Δ) rather than scanning every doc/tombstone in the collection.
    let ddl = """
      CREATE TABLE IF NOT EXISTS remote_documents (
        path TEXT NOT NULL PRIMARY KEY,
        collection_path TEXT NOT NULL,
        collection_group TEXT NOT NULL,
        document_type INTEGER NOT NULL,
        read_time_seconds INTEGER NOT NULL,
        read_time_nanos INTEGER NOT NULL,
        contents BLOB
      );
      CREATE INDEX IF NOT EXISTS idx_remote_docs_collection
        ON remote_documents (collection_path, read_time_seconds, read_time_nanos, path);
      CREATE INDEX IF NOT EXISTS idx_remote_docs_collection_live
        ON remote_documents (collection_path, document_type, read_time_seconds, read_time_nanos, path);
      CREATE INDEX IF NOT EXISTS idx_remote_docs_group
        ON remote_documents (collection_group, read_time_seconds, read_time_nanos, path);

      CREATE TABLE IF NOT EXISTS document_overlays (
        uid TEXT NOT NULL,
        collection_path TEXT NOT NULL,
        document_id TEXT NOT NULL,
        collection_group TEXT NOT NULL,
        largest_batch_id INTEGER NOT NULL,
        overlay_mutation BLOB NOT NULL,
        PRIMARY KEY (uid, collection_path, document_id)
      );
      CREATE INDEX IF NOT EXISTS idx_overlays_collection
        ON document_overlays (uid, collection_path, largest_batch_id);
      CREATE INDEX IF NOT EXISTS idx_overlays_collection_group
        ON document_overlays (uid, collection_group, largest_batch_id, collection_path, document_id);
      CREATE INDEX IF NOT EXISTS idx_overlays_batch
        ON document_overlays (uid, largest_batch_id);

      CREATE TABLE IF NOT EXISTS mutation_queues (
        uid TEXT NOT NULL PRIMARY KEY,
        last_acknowledged_batch_id INTEGER NOT NULL,
        last_stream_token BLOB NOT NULL
      );

      CREATE TABLE IF NOT EXISTS mutations (
        uid TEXT NOT NULL,
        batch_id INTEGER NOT NULL,
        mutations BLOB NOT NULL,
        PRIMARY KEY (uid, batch_id)
      );

      CREATE TABLE IF NOT EXISTS document_mutations (
        uid TEXT NOT NULL,
        path TEXT NOT NULL,
        batch_id INTEGER NOT NULL,
        PRIMARY KEY (uid, path, batch_id)
      ) WITHOUT ROWID;

      CREATE TABLE IF NOT EXISTS collection_parents (
        collection_id TEXT NOT NULL,
        parent TEXT NOT NULL,
        PRIMARY KEY (collection_id, parent)
      ) WITHOUT ROWID;

      CREATE TABLE IF NOT EXISTS targets (
        target_id INTEGER NOT NULL PRIMARY KEY,
        canonical_id TEXT NOT NULL,
        snapshot_version_seconds INTEGER NOT NULL,
        snapshot_version_nanos INTEGER NOT NULL,
        resume_token BLOB NOT NULL,
        last_listen_sequence_number INTEGER NOT NULL,
        target_proto BLOB NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_targets_canonical_id ON targets (canonical_id);

      CREATE TABLE IF NOT EXISTS target_globals (
        highest_target_id INTEGER NOT NULL,
        highest_listen_sequence_number INTEGER NOT NULL,
        last_remote_snapshot_version_seconds INTEGER NOT NULL,
        last_remote_snapshot_version_nanos INTEGER NOT NULL,
        target_count INTEGER NOT NULL
      );

      CREATE TABLE IF NOT EXISTS target_documents (
        target_id INTEGER NOT NULL,
        path TEXT NOT NULL,
        sequence_number INTEGER NOT NULL,
        PRIMARY KEY (target_id, path)
      ) WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS idx_target_documents_doc_target
        ON target_documents (path, target_id);

      CREATE TABLE IF NOT EXISTS index_configuration (
        index_id INTEGER PRIMARY KEY,
        collection_group TEXT NOT NULL,
        index_proto BLOB NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_index_configuration_group
        ON index_configuration (collection_group);

      CREATE TABLE IF NOT EXISTS index_state (
        index_id INTEGER NOT NULL,
        uid TEXT NOT NULL,
        sequence_number INTEGER NOT NULL,
        read_time_seconds INTEGER NOT NULL,
        read_time_nanos INTEGER NOT NULL,
        document_key TEXT NOT NULL,
        largest_batch_id INTEGER NOT NULL,
        PRIMARY KEY (index_id, uid)
      ) WITHOUT ROWID;

      CREATE TABLE IF NOT EXISTS index_entries (
        index_id INTEGER NOT NULL,
        uid TEXT NOT NULL,
        array_value BLOB NOT NULL,
        directional_value BLOB NOT NULL,
        document_key TEXT NOT NULL,
        PRIMARY KEY (index_id, uid, array_value, directional_value, document_key)
      ) WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS idx_index_entries_doc_key
        ON index_entries (uid, document_key, index_id);

      CREATE TABLE IF NOT EXISTS bundles (
        bundle_id TEXT PRIMARY KEY,
        create_time_seconds INTEGER NOT NULL,
        create_time_nanos INTEGER NOT NULL,
        schema_version INTEGER NOT NULL,
        total_documents INTEGER NOT NULL,
        total_bytes INTEGER NOT NULL
      ) WITHOUT ROWID;

      CREATE TABLE IF NOT EXISTS named_queries (
        name TEXT PRIMARY KEY,
        read_time_seconds INTEGER NOT NULL,
        read_time_nanos INTEGER NOT NULL,
        bundled_query_json BLOB NOT NULL
      ) WITHOUT ROWID;
      """
    try execute(ddl)

    // Ensure singleton target_globals row exists (matching Android SQLiteSchema.java:420-429).
    if try querySingleString("SELECT COUNT(*) FROM target_globals;") == "0" {
      try execute(
        "INSERT INTO target_globals (highest_target_id, highest_listen_sequence_number, last_remote_snapshot_version_seconds, last_remote_snapshot_version_nanos, target_count) VALUES (0, 0, 0, 0, 0);"
      )
    }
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
