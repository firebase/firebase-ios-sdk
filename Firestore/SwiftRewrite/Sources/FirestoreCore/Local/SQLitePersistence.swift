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
/// Enqueues every actor job onto a serial `DispatchQueue` via `queue.async`, which works
/// uniformly from iOS 15 / macOS 11 through modern Apple OSes and preserves full libdispatch
/// happens-before visibility under ThreadSanitizer.
final class FirestoreWorkerExecutor: SerialExecutor {
  private let queue: DispatchQueue

  init(label: String) {
    self.queue = DispatchQueue(label: label, qos: .userInitiated)
  }

  func enqueue(_ job: UnownedJob) {
    let executor = asUnownedSerialExecutor()
    queue.async {
      job.runSynchronously(on: executor)
    }
  }

  func asUnownedSerialExecutor() -> UnownedSerialExecutor {
    UnownedSerialExecutor(ordinary: self)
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
  private static let escapeByte: UInt8 = 0x01
  private static let encodedNullByte: UInt8 = 0x10
  private static let encodedEscapeByte: UInt8 = 0x11
  private static let encodedSeparatorByte: UInt8 = 0x01

  public static func encode(_ path: ResourcePath) -> String {
    if path.segments.isEmpty {
      return "\u{01}\u{01}"
    }
    var bytes: [UInt8] = []
    var totalLen = 0
    for segment in path.segments { totalLen += segment.utf8.count + 2 }
    bytes.reserveCapacity(totalLen)
    for segment in path.segments {
      for b in segment.utf8 {
        if b == escapeByte {
          bytes.append(escapeByte)
          bytes.append(encodedEscapeByte)
        } else if b == 0x00 {
          bytes.append(escapeByte)
          bytes.append(encodedNullByte)
        } else {
          bytes.append(b)
        }
      }
      bytes.append(escapeByte)
      bytes.append(encodedSeparatorByte)
    }
    return String(decoding: bytes, as: UTF8.self)
  }

  public static func decode(_ encoded: String) throws -> ResourcePath {
    if let result = try encoded.utf8.withContiguousStorageIfAvailable({ buf in
      try decodeUTF8(buf)
    }) {
      return result
    }
    let arr = Array(encoded.utf8)
    return try arr.withUnsafeBufferPointer { try decodeUTF8($0) }
  }

  internal static func decodeUTF8(_ buf: UnsafeBufferPointer<UInt8>) throws -> ResourcePath {
    let count = buf.count
    guard count >= 2,
      buf[count - 2] == escapeByte,
      buf[count - 1] == encodedSeparatorByte
    else {
      throw SQLiteError.invalidEncodedPath("Missing trailing separator")
    }
    if count == 2 {
      return ResourcePath([])
    }
    var segments: [String] = []
    segments.reserveCapacity(4)
    var segStart = 0
    var scratch: [UInt8] = []
    var hasEscape = false
    var i = 0
    while i < count {
      let b = buf[i]
      if b == escapeByte {
        guard i + 1 < count else {
          throw SQLiteError.invalidEncodedPath("Truncated escape sequence")
        }
        let next = buf[i + 1]
        if next == encodedSeparatorByte {
          if hasEscape {
            if i > segStart {
              scratch.append(contentsOf: UnsafeBufferPointer(rebasing: buf[segStart..<i]))
            }
            segments.append(String(decoding: scratch, as: UTF8.self))
            scratch.removeAll(keepingCapacity: true)
            hasEscape = false
          } else {
            let slice = UnsafeBufferPointer(rebasing: buf[segStart..<i])
            segments.append(String(decoding: slice, as: UTF8.self))
          }
          i &+= 2
          segStart = i
        } else if next == encodedEscapeByte || next == encodedNullByte {
          if !hasEscape {
            hasEscape = true
            scratch.removeAll(keepingCapacity: true)
          }
          if i > segStart {
            scratch.append(contentsOf: UnsafeBufferPointer(rebasing: buf[segStart..<i]))
          }
          scratch.append(next == encodedEscapeByte ? escapeByte : 0x00)
          i &+= 2
          segStart = i
        } else {
          throw SQLiteError.invalidEncodedPath("Unknown escape code: \(next)")
        }
      } else {
        i &+= 1
      }
    }
    return ResourcePath(segments)
  }

  /// Fast path for `getDocumentsInCollection`: decodes only the final document ID segment when
  /// the encoded path begins with the known encoded collection prefix.
  internal static func decodeDocumentKey(
    _ buf: UnsafeBufferPointer<UInt8>,
    knownCollectionPrefixUTF8 prefixLen: Int,
    parentSegments: [String]
  ) throws -> DocumentKey {
    let count = buf.count
    if count >= prefixLen + 2,
      buf[count - 2] == escapeByte,
      buf[count - 1] == encodedSeparatorByte
    {
      let tailStart = prefixLen
      let tailEnd = count - 2
      var needsUnescape = false
      var i = tailStart
      while i < tailEnd {
        if buf[i] == escapeByte {
          needsUnescape = true
          break
        }
        i &+= 1
      }
      if !needsUnescape {
        let docID = String(decoding: UnsafeBufferPointer(rebasing: buf[tailStart..<tailEnd]), as: UTF8.self)
        var segs = parentSegments
        segs.append(docID)
        return DocumentKey(path: ResourcePath(segs))
      }
    }
    return DocumentKey(path: try decodeUTF8(buf))
  }

  /// Computes the exclusive upper bound for prefix range queries on non-empty encoded paths.
  public static func prefixSuccessor(_ encoded: String) throws -> String {
    var bytes = Array(encoded.utf8)
    guard bytes.count >= 2,
      bytes[bytes.count - 2] == escapeByte,
      bytes[bytes.count - 1] == encodedSeparatorByte
    else {
      throw SQLiteError.invalidEncodedPath("EncodedPath must end with separator 0x01 0x01")
    }
    guard bytes.count > 2 else {
      throw SQLiteError.invalidEncodedPath("Cannot compute prefixSuccessor of empty root path")
    }
    bytes[bytes.count - 1] = 0x02
    return String(decoding: bytes, as: UTF8.self)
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
  internal static let staticDestructor: sqlite3_destructor_type? = nil
  internal static let maxBatchChunkSize = 500
  private static let maxCachedStatements = 128

  private enum TrackingState {
    case empty
    case knownCount(Int)
    case nonEmptyUnknownCount
  }

  public let fileURL: URL?
  private var db: OpaquePointer?
  internal var rawDB: OpaquePointer? { db }
  private var traceBox: TraceBox?
  private var statementCache: [String: OpaquePointer] = [:]
  private var transactionDepth: Int = 0
  private var pendingTruncateCheckpoint: Bool = false
  internal private(set) var rollbackGeneration: Int = 0
  private var overlayStateByUser: [String: TrackingState] = [:]
  private var mutationStateByUser: [String: TrackingState] = [:]
  /// In-memory per-user pending mutation count for O(1) `hasPendingWrites` checks.
  public private(set) var pendingMutationCountByUser: [String: Int] = [:]

  public init(fileURL: URL?) throws {
    self.fileURL = fileURL
    let path = fileURL?.path ?? ":memory:"

    var flags: Int32 = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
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
      for stmt in statementCache.values {
        sqlite3_finalize(stmt)
      }
      statementCache.removeAll()
      overlayStateByUser.removeAll()
      mutationStateByUser.removeAll()
      transactionDepth = 0
      sqlite3_trace_v2(db, 0, nil, nil)
      traceBox = nil
      sqlite3_db_release_memory(db)
      sqlite3_close_v2(db)
      self.db = nil
    }
  }

  /// Prepares (or reuses from the persistent cache) a SQLite statement, automatically
  /// resetting and clearing bindings (or finalizing if uncached) upon exit.
  @inline(__always)
  internal func withPreparedStatement<R>(
    _ sql: String,
    cache: Bool = true,
    _ body: (OpaquePointer) throws -> R
  ) throws -> R {
    guard let db else {
      throw SQLiteError.prepareFailed(code: SQLITE_MISUSE, message: "Database closed", sql: sql)
    }
    let stmt: OpaquePointer
    let isCached: Bool
    if cache, let existing = statementCache[sql] {
      stmt = existing
      isCached = true
    } else {
      var prepared: OpaquePointer?
      let flags: UInt32 = cache ? UInt32(SQLITE_PREPARE_PERSISTENT) : 0
      let rc = sqlite3_prepare_v3(db, sql, -1, flags, &prepared, nil)
      guard rc == SQLITE_OK, let prepared else {
        throw SQLiteError.prepareFailed(
          code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
      }
      stmt = prepared
      if cache && statementCache.count < Self.maxCachedStatements {
        statementCache[sql] = stmt
        isCached = true
      } else {
        isCached = false
      }
    }
    defer {
      if isCached {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
      } else {
        sqlite3_finalize(stmt)
      }
    }
    return try body(stmt)
  }

  private func stepCachedControlStatement(_ sql: String) throws {
    try withPreparedStatement(sql) { stmt in
      let rc = sqlite3_step(stmt)
      guard rc == SQLITE_DONE else {
        let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite step failed"
        throw SQLiteError.stepFailed(code: rc, message: msg)
      }
    }
  }

  /// Runs `block` inside a re-entrant `BEGIN IMMEDIATE` write transaction.
  public func runTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    if transactionDepth > 0 {
      transactionDepth += 1
      defer { transactionDepth -= 1 }
      return try block()
    }
    try stepCachedControlStatement("BEGIN IMMEDIATE;")
    transactionDepth = 1
    do {
      let result = try block()
      try stepCachedControlStatement("COMMIT;")
      transactionDepth = 0
      if pendingTruncateCheckpoint {
        pendingTruncateCheckpoint = false
        checkpointWAL(truncate: true)
      }
      return result
    } catch {
      try? stepCachedControlStatement("ROLLBACK;")
      transactionDepth = 0
      pendingTruncateCheckpoint = false
      invalidateTrackingAfterRollback()
      throw error
    }
  }

  /// Runs `block` inside a re-entrant `BEGIN DEFERRED` read transaction to amortize
  /// SQLite pager acquisition and Apple purgeable-cache page locks across multi-statement reads.
  public func runReadTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    if transactionDepth > 0 {
      transactionDepth += 1
      defer { transactionDepth -= 1 }
      return try block()
    }
    try stepCachedControlStatement("BEGIN DEFERRED;")
    transactionDepth = 1
    do {
      let result = try block()
      try stepCachedControlStatement("COMMIT;")
      transactionDepth = 0
      if pendingTruncateCheckpoint {
        pendingTruncateCheckpoint = false
        checkpointWAL(truncate: true)
      }
      return result
    } catch {
      try? stepCachedControlStatement("ROLLBACK;")
      transactionDepth = 0
      pendingTruncateCheckpoint = false
      invalidateTrackingAfterRollback()
      throw error
    }
  }

  private func invalidateTrackingAfterRollback() {
    rollbackGeneration &+= 1
    overlayStateByUser.removeAll()
    mutationStateByUser.removeAll()
  }

  // MARK: - O(1) Overlay & Mutation Tracking

  private func probeRowExists(sql: String, uid: String) throws -> Bool {
    guard db != nil else { return false }
    return try withPreparedStatement(sql) { stmt in
      uid.withCString { cstr in
        sqlite3_bind_text(stmt, 1, cstr, -1, Self.staticDestructor)
        return sqlite3_step(stmt) == SQLITE_ROW
      }
    }
  }

  internal func hasOverlays(forUID uid: String) throws -> Bool {
    if let state = overlayStateByUser[uid] {
      switch state {
      case .empty: return false
      case .knownCount(let n): return n > 0
      case .nonEmptyUnknownCount: return true
      }
    }
    let exists = try probeRowExists(
      sql: "SELECT 1 FROM document_overlays WHERE uid = ?1 LIMIT 1;",
      uid: uid
    )
    overlayStateByUser[uid] = exists ? .nonEmptyUnknownCount : .empty
    return exists
  }

  internal func recordOverlaysSaved(uid: String, count: Int) {
    guard count > 0 else { return }
    switch overlayStateByUser[uid] {
    case .empty:
      overlayStateByUser[uid] = .knownCount(count)
    case .knownCount, .nonEmptyUnknownCount, .none:
      overlayStateByUser[uid] = .nonEmptyUnknownCount
    }
  }

  internal func recordOverlaysRemoved(uid: String, deletedRows: Int) throws {
    guard deletedRows > 0 else { return }
    switch overlayStateByUser[uid] {
    case .empty:
      break
    case .knownCount(let n):
      let remaining = n - deletedRows
      overlayStateByUser[uid] = remaining <= 0 ? .empty : .knownCount(remaining)
    case .nonEmptyUnknownCount, .none:
      let exists = try probeRowExists(
        sql: "SELECT 1 FROM document_overlays WHERE uid = ?1 LIMIT 1;",
        uid: uid
      )
      overlayStateByUser[uid] = exists ? .nonEmptyUnknownCount : .empty
    }
  }

  internal func hasPendingMutations(forUID uid: String) throws -> Bool {
    if let state = mutationStateByUser[uid] {
      switch state {
      case .empty: return false
      case .knownCount(let n): return n > 0
      case .nonEmptyUnknownCount: return true
      }
    }
    let exists = try probeRowExists(
      sql: "SELECT 1 FROM mutations WHERE uid = ?1 LIMIT 1;",
      uid: uid
    )
    mutationStateByUser[uid] = exists ? .nonEmptyUnknownCount : .empty
    return exists
  }

  internal func recordMutationAdded(uid: String) {
    switch mutationStateByUser[uid] {
    case .empty:
      mutationStateByUser[uid] = .knownCount(1)
    case .knownCount(let n):
      mutationStateByUser[uid] = .knownCount(n + 1)
    case .nonEmptyUnknownCount, .none:
      mutationStateByUser[uid] = .nonEmptyUnknownCount
    }
  }

  internal func recordMutationRemoved(uid: String, deletedRows: Int) throws {
    guard deletedRows > 0 else { return }
    switch mutationStateByUser[uid] {
    case .empty:
      break
    case .knownCount(let n):
      let remaining = n - deletedRows
      mutationStateByUser[uid] = remaining <= 0 ? .empty : .knownCount(remaining)
    case .nonEmptyUnknownCount, .none:
      let exists = try probeRowExists(
        sql: "SELECT 1 FROM mutations WHERE uid = ?1 LIMIT 1;",
        uid: uid
      )
      mutationStateByUser[uid] = exists ? .nonEmptyUnknownCount : .empty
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
      // Checkpoint every 128 pages (~512 KB) to match `journal_size_limit`, bounding WAL
      // amplification on short live-write bursts without adding per-write fsync overhead.
      try execute("PRAGMA wal_autocheckpoint = 128;")
      try execute("PRAGMA journal_size_limit = 524288;")
    }
    try execute("PRAGMA synchronous = NORMAL;")
    try execute("PRAGMA temp_store = MEMORY;")
    try execute("PRAGMA cache_size = -4000;")
    try execute("PRAGMA mmap_size = 0;")
    try execute("PRAGMA busy_timeout = 5000;")
    try execute("PRAGMA foreign_keys = OFF;")
  }

  /// Schedules a post-commit WAL truncation checkpoint once the active outer transaction finishes.
  internal func scheduleTruncateCheckpointAfterCommit() {
    if transactionDepth > 0 {
      pendingTruncateCheckpoint = true
    } else {
      checkpointWAL(truncate: true)
    }
  }

  /// Schedules a post-commit WAL truncation checkpoint only when the on-disk `-wal` file currently
  /// exceeds `threshold` bytes (checked via lightweight `stat(2)` so small commits pay zero fsync).
  internal func scheduleTruncateCheckpointIfWALExceeds(bytes threshold: Int64) {
    guard let walPath = fileURL.map({ $0.path + "-wal" }) else { return }
    var st = stat()
    if stat(walPath, &st) == 0 && Int64(st.st_size) >= threshold {
      scheduleTruncateCheckpointAfterCommit()
    }
  }

  /// Runs a non-blocking passive (or truncating) WAL checkpoint to reclaim WAL disk space.
  public func checkpointWAL(truncate: Bool = false) {
    guard let db else { return }
    let mode = truncate ? SQLITE_CHECKPOINT_TRUNCATE : SQLITE_CHECKPOINT_PASSIVE
    sqlite3_wal_checkpoint_v2(db, nil, mode, nil, nil)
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
    guard db != nil else { return nil }
    let sql = "SELECT value FROM globals WHERE name = ?1;"
    return try withPreparedStatement(sql) { stmt in
      name.withCString { cstr in
        sqlite3_bind_text(stmt, 1, cstr, -1, Self.staticDestructor)
        if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_blob(stmt, 0) {
          return Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, 0)))
        }
        return nil
      }
    }
  }

  /// Writes a value into the `globals` table (for example, `"session_token"`).
  public func setGlobal(name: String, value: Data) throws {
    guard let db else { return }
    let sql = """
      INSERT INTO globals (name, value) VALUES (?1, ?2)
      ON CONFLICT(name) DO UPDATE SET value = excluded.value;
      """
    try withPreparedStatement(sql) { stmt in
      try name.withCString { cstr in
        sqlite3_bind_text(stmt, 1, cstr, -1, Self.staticDestructor)
        try value.withUnsafeBytes { raw in
          _ = sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), Self.staticDestructor)
          let step = sqlite3_step(stmt)
          guard step == SQLITE_DONE else {
            throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
          }
        }
      }
    }
  }

  /// Returns whether a named data migration has already been recorded in `data_migrations`.
  public func hasDataMigration(_ name: String) throws -> Bool {
    guard db != nil else { return false }
    let sql = "SELECT 1 FROM data_migrations WHERE migration_name = ?1 LIMIT 1;"
    return try withPreparedStatement(sql) { stmt in
      name.withCString { cstr in
        sqlite3_bind_text(stmt, 1, cstr, -1, Self.staticDestructor)
        return sqlite3_step(stmt) == SQLITE_ROW
      }
    }
  }

  /// Records a completed data migration in `data_migrations`.
  public func recordDataMigration(_ name: String) throws {
    guard let db else { return }
    let sql = "INSERT OR IGNORE INTO data_migrations (migration_name) VALUES (?1);"
    try withPreparedStatement(sql) { stmt in
      try name.withCString { cstr in
        sqlite3_bind_text(stmt, 1, cstr, -1, Self.staticDestructor)
        let step = sqlite3_step(stmt)
        guard step == SQLITE_DONE else {
          throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
        }
      }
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
