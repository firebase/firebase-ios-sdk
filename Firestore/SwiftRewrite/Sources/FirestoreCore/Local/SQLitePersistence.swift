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
//   C++:     Firestore/core/src/local/leveldb_persistence.{h,cc}
//   Android: firebase-firestore/.../local/SQLitePersistence.java, EncodedPath.java
//   Web:     packages/firestore/src/local/indexeddb_persistence.ts
// Swift divergence: native Apple SQLite3 WAL persistence (`libsqlite3`) using
// `SQLITE_OPEN_FULLMUTEX`, `PRAGMA busy_timeout` before WAL/locking acquisition, and preservation
// of stricter iOS file protection classes (`.complete` and `.completeUnlessOpen`).

import Foundation
import SQLite3

private final class TraceBox {
  let callback: @Sendable (String) -> Void
  init(_ callback: @escaping @Sendable (String) -> Void) {
    self.callback = callback
  }
}

protocol SQLiteRollbackObserver: AnyObject {
  func invalidateInMemoryCacheAfterRollback()
}

/// Core SQLite persistence layer wrapping `libsqlite3` with WAL mode, savepoint-isolated nested
/// write transactions, re-entrant prepared statement caching, and O(1) user tracking caches.
public final class SQLitePersistence {
  // SAFETY: SQLite defines `SQLITE_TRANSIENT` as the sentinel pointer value `(sqlite3_destructor_type)-1`.
  static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
  static let staticDestructor: sqlite3_destructor_type? = nil
  static let maxBatchChunkSize = 500
  private static let maxCachedStatements = 128

  private enum TrackingState {
    case empty
    case knownCount(Int)
    case nonEmptyUnknownCount
  }

  private enum ActiveTransactionMode {
    case none
    case read
    case write
  }

  /// Database file location on disk, or `nil` for an in-memory SQLite store.
  public let fileURL: URL?
  private var db: OpaquePointer?
  var rawDB: OpaquePointer? { db }
  private var traceBox: TraceBox?
  private var statementCache: [String: OpaquePointer] = [:]
  private var transactionDepth: Int = 0
  private var transactionMode: ActiveTransactionMode = .none
  private struct WeakRollbackObserver {
    weak var value: (any SQLiteRollbackObserver)?
  }

  private var pendingPassiveCheckpoint: Bool = false
  private var needsSidecarBackupCheck: Bool = false
  private(set) var rollbackGeneration: Int = 0
  private var rollbackObservers: [WeakRollbackObserver] = []
  private var cachedNextGlobalBatchID: Int32?
  private var overlayStateByUser: [RawUTF8Key: TrackingState] = [:]
  private var mutationStateByUser: [RawUTF8Key: TrackingState] = [:]

  /// Opens (or creates) a SQLite persistence database at `fileURL`, or in memory when `nil`,
  /// configuring WAL mode, PRAGMAs, file protection, and schema migrations.
  public init(fileURL: URL?) throws {
    self.fileURL = fileURL
    let path = fileURL?.path ?? ":memory:"

    var flags: Int32 = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
    #if os(iOS) || os(tvOS) || os(visionOS)
      switch Self.existingFileProtection(for: fileURL) {
      case .complete:
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETE
      case .completeUnlessOpen:
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETEUNLESSOPEN
      default:
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
      }
    #endif

    var handle: OpaquePointer?
    let rc = sqlite3_open_v2(path, &handle, flags, nil)
    guard rc == SQLITE_OK, let opened = handle else {
      let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed"
      if let handle { sqlite3_close_v2(handle) }
      throw SQLiteError.openFailed(code: rc, message: msg)
    }
    db = opened
    needsSidecarBackupCheck = (fileURL != nil)

    try configurePragmas(isInMemory: fileURL == nil)
    try SQLiteSchema(persistence: self).runMigrations()
    if let fileURL {
      excludeFromBackup(fileURL)
    }
  }

  deinit {
    close()
  }

  #if os(iOS) || os(tvOS) || os(visionOS)
    /// Inspects `URL.resourceValues(forKeys: [.fileProtectionKey])` on the database file and its
    /// parent directory so opening SQLite preserves stricter `.complete` or `.completeUnlessOpen`
    /// protection without invoking Required-Reason file timestamp APIs.
    private static func existingFileProtection(for fileURL: URL?) -> URLFileProtection? {
      guard let fileURL else { return nil }
      let candidates = [fileURL, fileURL.deletingLastPathComponent()]
      for url in candidates {
        if let values = try? url.resourceValues(forKeys: [.fileProtectionKey]),
           let protection = values.fileProtection,
           protection == .complete || protection == .completeUnlessOpen {
          return protection
        }
      }
      return nil
    }
  #endif

  /// Finalizes cached statements, invalidates sibling caches, and closes the SQLite handle.
  public func close() {
    if let db {
      for stmt in statementCache.values {
        sqlite3_finalize(stmt)
      }
      statementCache.removeAll()
      overlayStateByUser.removeAll()
      mutationStateByUser.removeAll()
      cachedNextGlobalBatchID = nil
      transactionDepth = 0
      transactionMode = .none
      pendingPassiveCheckpoint = false
      rollbackGeneration &+= 1
      notifyRollbackObservers()
      let previousTraceBox = traceBox
      withExtendedLifetime(previousTraceBox) {
        _ = sqlite3_trace_v2(db, 0, nil, nil)
      }
      traceBox = nil
      sqlite3_db_release_memory(db)
      sqlite3_close_v2(db)
      self.db = nil
    }
  }

  /// Prepares (or checks out from the persistent cache) a SQLite statement, automatically
  /// resetting and returning it to the cache (or finalizing if uncached or checked out
  /// re-entrantly) upon exit so nested calls with the same SQL never clobber an active cursor.
  @inline(__always)
  func withPreparedStatement<R>(_ sql: String,
                                cache: Bool = true,
                                _ body: (OpaquePointer) throws -> R) throws -> R {
    guard let db else {
      throw SQLiteError.prepareFailed(code: SQLITE_MISUSE, message: "Database closed", sql: sql)
    }
    let stmt: OpaquePointer
    if cache, let existing = statementCache.removeValue(forKey: sql) {
      stmt = existing
    } else {
      var prepared: OpaquePointer?
      let flags: UInt32 = cache ? UInt32(SQLITE_PREPARE_PERSISTENT) : 0
      let rc = sqlite3_prepare_v3(db, sql, -1, flags, &prepared, nil)
      guard rc == SQLITE_OK, let prepared else {
        throw SQLiteError.prepareFailed(
          code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql
        )
      }
      stmt = prepared
    }
    defer {
      if cache, self.db != nil, statementCache[sql] == nil,
         statementCache.count < Self.maxCachedStatements {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        statementCache[sql] = stmt
      } else {
        sqlite3_finalize(stmt)
      }
    }
    return try body(stmt)
  }

  private func stepCachedControlStatement(_ sql: String, cache: Bool = true) throws {
    try withPreparedStatement(sql, cache: cache) { stmt in
      try stepDone(stmt, isWrite: false)
    }
  }

  /// Runs `block` inside a `BEGIN IMMEDIATE` write transaction, using `SAVEPOINT` isolation for
  /// nested write transactions and throwing if invoked inside a `BEGIN DEFERRED` read transaction.
  public func runTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    if transactionDepth > 0 {
      if transactionMode == .read {
        throw SQLiteError.execFailed(
          code: SQLITE_MISUSE,
          message: "Cannot start write transaction '\(label)' inside an active read transaction",
          sql: "BEGIN IMMEDIATE;"
        )
      }
      let spName = "sp_\(transactionDepth)"
      let cacheSP = transactionDepth <= 4
      try stepCachedControlStatement("SAVEPOINT \(spName);", cache: cacheSP)
      transactionDepth += 1
      defer { transactionDepth -= 1 }
      do {
        let result = try block()
        try stepCachedControlStatement("RELEASE SAVEPOINT \(spName);", cache: cacheSP)
        return result
      } catch {
        try? stepCachedControlStatement("ROLLBACK TO SAVEPOINT \(spName);", cache: cacheSP)
        try? stepCachedControlStatement("RELEASE SAVEPOINT \(spName);", cache: cacheSP)
        invalidateTrackingAfterRollback()
        throw error
      }
    }
    try stepCachedControlStatement("BEGIN IMMEDIATE;")
    transactionDepth = 1
    transactionMode = .write
    do {
      let result = try block()
      try stepCachedControlStatement("COMMIT;")
      transactionDepth = 0
      transactionMode = .none
      ensureSidecarsExcludedFromBackupIfNeeded()
      if pendingPassiveCheckpoint {
        pendingPassiveCheckpoint = false
        checkpointWAL(truncate: false)
      }
      return result
    } catch {
      try? stepCachedControlStatement("ROLLBACK;")
      transactionDepth = 0
      transactionMode = .none
      pendingPassiveCheckpoint = false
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
    transactionMode = .read
    do {
      let result = try block()
      try stepCachedControlStatement("COMMIT;")
      transactionDepth = 0
      transactionMode = .none
      if pendingPassiveCheckpoint {
        pendingPassiveCheckpoint = false
        checkpointWAL(truncate: false)
      }
      return result
    } catch {
      try? stepCachedControlStatement("ROLLBACK;")
      transactionDepth = 0
      transactionMode = .none
      pendingPassiveCheckpoint = false
      invalidateTrackingAfterRollback()
      throw error
    }
  }

  func registerRollbackObserver(_ observer: any SQLiteRollbackObserver) {
    rollbackObservers.removeAll { $0.value == nil }
    rollbackObservers.append(WeakRollbackObserver(value: observer))
  }

  private func notifyRollbackObservers() {
    rollbackObservers.removeAll { $0.value == nil }
    for entry in rollbackObservers {
      entry.value?.invalidateInMemoryCacheAfterRollback()
    }
  }

  private func invalidateTrackingAfterRollback() {
    rollbackGeneration &+= 1
    cachedNextGlobalBatchID = nil
    overlayStateByUser.removeAll()
    mutationStateByUser.removeAll()
    notifyRollbackObservers()
  }

  // MARK: - Global Monotonic Batch ID Allocation (mirrors SQLiteMutationQueue.java:122-152)

  /// Allocates the next globally unique `batch_id` across all users in `mutations` and
  /// `mutation_queues`, preventing cross-user batch-ID collisions upon user switch.
  func allocateGlobalBatchID() throws -> Int32 {
    guard db != nil else {
      throw SQLiteError.prepareFailed(
        code: SQLITE_MISUSE,
        message: "Database closed",
        sql: "SELECT MAX(batch_id) FROM mutations;"
      )
    }
    if let nextID = cachedNextGlobalBatchID {
      cachedNextGlobalBatchID = nextID + 1
      return nextID
    }
    let maxMut: Int32 = try withPreparedStatement("SELECT MAX(batch_id) FROM mutations;") { stmt in
      if try stepRow(stmt), sqlite3_column_type(stmt, 0) != SQLITE_NULL {
        return sqlite3_column_int(stmt, 0)
      }
      return 0
    }
    let maxAck: Int32 = try withPreparedStatement(
      "SELECT MAX(last_acknowledged_batch_id) FROM mutation_queues;"
    ) { stmt in
      if try stepRow(stmt), sqlite3_column_type(stmt, 0) != SQLITE_NULL {
        return sqlite3_column_int(stmt, 0)
      }
      return -1
    }
    let allocated = max(maxMut, maxAck, 0) + 1
    cachedNextGlobalBatchID = allocated + 1
    return allocated
  }

  // MARK: - O(1) Overlay & Mutation Tracking (keyed by RawUTF8Key for NFD/NFC isolation)

  private func probeRowExists(sql: String, uid: String) throws -> Bool {
    guard db != nil else { return false }
    return try withPreparedStatement(sql) { stmt in
      try Self.bindUTF8(stmt, index: 1, uid)
      return try stepRow(stmt)
    }
  }

  func invalidateOverlayState(forUID uid: String) {
    overlayStateByUser.removeValue(forKey: RawUTF8Key(uid))
  }

  func hasOverlays(forUID uid: String) throws -> Bool {
    let key = RawUTF8Key(uid)
    if let state = overlayStateByUser[key] {
      switch state {
      case .empty: return false
      case let .knownCount(n): return n > 0
      case .nonEmptyUnknownCount: return true
      }
    }
    let exists = try probeRowExists(
      sql: "SELECT 1 FROM document_overlays WHERE uid = ?1 LIMIT 1;",
      uid: uid
    )
    overlayStateByUser[key] = exists ? .nonEmptyUnknownCount : .empty
    return exists
  }

  func recordOverlaysSaved(uid: String, count: Int) {
    guard count > 0 else { return }
    let key = RawUTF8Key(uid)
    switch overlayStateByUser[key] {
    case .empty:
      overlayStateByUser[key] = .knownCount(count)
    case .knownCount, .nonEmptyUnknownCount, .none:
      overlayStateByUser[key] = .nonEmptyUnknownCount
    }
  }

  func recordOverlaysRemoved(uid: String, deletedRows: Int) throws {
    guard deletedRows > 0 else { return }
    let key = RawUTF8Key(uid)
    switch overlayStateByUser[key] {
    case .empty:
      break
    case let .knownCount(n):
      let remaining = n - deletedRows
      overlayStateByUser[key] = remaining <= 0 ? .empty : .knownCount(remaining)
    case .nonEmptyUnknownCount, .none:
      let exists = try probeRowExists(
        sql: "SELECT 1 FROM document_overlays WHERE uid = ?1 LIMIT 1;",
        uid: uid
      )
      overlayStateByUser[key] = exists ? .nonEmptyUnknownCount : .empty
    }
  }

  func hasPendingMutations(forUID uid: String) throws -> Bool {
    let key = RawUTF8Key(uid)
    if let state = mutationStateByUser[key] {
      switch state {
      case .empty: return false
      case let .knownCount(n): return n > 0
      case .nonEmptyUnknownCount: return true
      }
    }
    let exists = try probeRowExists(
      sql: "SELECT 1 FROM mutations WHERE uid = ?1 LIMIT 1;",
      uid: uid
    )
    mutationStateByUser[key] = exists ? .nonEmptyUnknownCount : .empty
    return exists
  }

  func recordMutationAdded(uid: String) {
    let key = RawUTF8Key(uid)
    switch mutationStateByUser[key] {
    case .empty:
      mutationStateByUser[key] = .knownCount(1)
    case let .knownCount(n):
      mutationStateByUser[key] = .knownCount(n + 1)
    case .nonEmptyUnknownCount, .none:
      mutationStateByUser[key] = .nonEmptyUnknownCount
    }
  }

  func recordMutationRemoved(uid: String, deletedRows: Int) throws {
    guard deletedRows > 0 else { return }
    let key = RawUTF8Key(uid)
    switch mutationStateByUser[key] {
    case .empty:
      break
    case let .knownCount(n):
      let remaining = n - deletedRows
      mutationStateByUser[key] = remaining <= 0 ? .empty : .knownCount(remaining)
    case .nonEmptyUnknownCount, .none:
      let exists = try probeRowExists(
        sql: "SELECT 1 FROM mutations WHERE uid = ?1 LIMIT 1;",
        uid: uid
      )
      mutationStateByUser[key] = exists ? .nonEmptyUnknownCount : .empty
    }
  }

  /// Installs a `sqlite3_trace_v2(SQLITE_TRACE_STMT)` callback to capture actual SQL statements
  /// executed by `LocalStore` for runtime query-plan auditing.
  public func installSQLTrace(_ callback: (@Sendable (String) -> Void)?) {
    guard let db else { return }
    let previousBox = traceBox
    guard let callback else {
      withExtendedLifetime(previousBox) {
        _ = sqlite3_trace_v2(db, 0, nil, nil)
      }
      traceBox = nil
      return
    }
    let box = TraceBox(callback)
    // SAFETY: `previousBox` stays alive via `withExtendedLifetime` while `sqlite3_trace_v2`
    // switches the C context pointer, and `box` is stored in `self.traceBox` immediately after so
    // it remains alive for the lifetime of the registered trace callback.
    let ctx = Unmanaged.passUnretained(box).toOpaque()
    withExtendedLifetime(previousBox) {
      _ = sqlite3_trace_v2(
        db,
        UInt32(SQLITE_TRACE_STMT),
        { _, context, stmtPtr, sqlPtr in
          guard let context else { return 0 }
          // SAFETY: `context` was created via `Unmanaged.passUnretained(box).toOpaque()` above and
          // stays alive for the lifetime of the registered trace callback.
          let box = Unmanaged<TraceBox>.fromOpaque(context).takeUnretainedValue()
          if let sqlPtr {
            // SAFETY: SQLite passes a NUL-terminated UTF-8 C string in `sqlPtr`.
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
    traceBox = box
  }

  private func excludeFromBackup(_ dbURL: URL) {
    var urls = [dbURL]
    let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
    let shmURL = URL(fileURLWithPath: dbURL.path + "-shm")
    let walExists = FileManager.default.fileExists(atPath: walURL.path)
    let shmExists = FileManager.default.fileExists(atPath: shmURL.path)
    if walExists { urls.append(walURL) }
    if shmExists { urls.append(shmURL) }
    for var url in urls {
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try? url.setResourceValues(values)
    }
    needsSidecarBackupCheck = !(walExists && shmExists)
  }

  /// Marks lazily created `-wal` and `-shm` sidecar files excluded from iCloud backup on the first
  /// write after open so directly instantiated `SQLitePersistence` handles never back up WAL files.
  func ensureSidecarsExcludedFromBackupIfNeeded() {
    guard needsSidecarBackupCheck, let dbURL = fileURL else { return }
    let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
    let shmURL = URL(fileURLWithPath: dbURL.path + "-shm")
    let fm = FileManager.default
    var markedWal = false
    var markedShm = false
    if fm.fileExists(atPath: walURL.path) {
      var url = walURL
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try? url.setResourceValues(values)
      markedWal = true
    }
    if fm.fileExists(atPath: shmURL.path) {
      var url = shmURL
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try? url.setResourceValues(values)
      markedShm = true
    }
    if markedWal, markedShm {
      needsSidecarBackupCheck = false
    }
  }

  private func configurePragmas(isInMemory: Bool) throws {
    // Configure busy_timeout first so WAL and locking-mode lock acquisitions wait rather than
    // failing immediately with SQLITE_BUSY when another connection is closing concurrently.
    try execute("PRAGMA busy_timeout = 5000;")
    try execute("PRAGMA auto_vacuum = INCREMENTAL;")
    if !isInMemory {
      // Use NORMAL locking mode so POSIX file locks are released after each transaction rather
      // than held across background suspension, preventing iOS 0xdead10cc terminations in shared
      // containers.
      try execute("PRAGMA locking_mode = NORMAL;")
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
    try execute("PRAGMA foreign_keys = OFF;")
  }

  /// Schedules a non-blocking passive WAL checkpoint once the active outer transaction finishes.
  func schedulePassiveCheckpointAfterCommit() {
    if transactionDepth > 0 {
      pendingPassiveCheckpoint = true
    } else {
      checkpointWAL(truncate: false)
    }
  }

  /// Returns the current on-disk `-wal` file size in bytes using `open`/`lseek`/`close` (avoiding
  /// Apple Required-Reason `stat`/`fstat`/`lstat` APIs), or `0` if no WAL file exists.
  func currentWALByteSize() -> Int64 {
    guard let walPath = fileURL.map({ $0.path + "-wal" }) else { return 0 }
    let fd = Darwin.open(walPath, O_RDONLY)
    guard fd >= 0 else { return 0 }
    defer { _ = Darwin.close(fd) }
    let size = Darwin.lseek(fd, 0, SEEK_END)
    return size >= 0 ? Int64(size) : 0
  }

  /// Schedules a non-blocking post-commit passive WAL checkpoint only when the on-disk `-wal`
  /// file currently exceeds `threshold` bytes without invoking Required-Reason `stat(2)` APIs.
  func schedulePassiveCheckpointIfWALExceeds(bytes threshold: Int64) {
    if currentWALByteSize() >= threshold {
      schedulePassiveCheckpointAfterCommit()
    }
  }

  /// Runs a WAL checkpoint to reclaim WAL disk space. Passive checkpoints (`truncate: false`)
  /// never block concurrent readers; truncating checkpoints (`truncate: true`) may wait for
  /// active readers up to `busy_timeout` and should be reserved for idle or shutdown maintenance.
  public func checkpointWAL(truncate: Bool = false) {
    guard let db else { return }
    let mode = truncate ? SQLITE_CHECKPOINT_TRUNCATE : SQLITE_CHECKPOINT_PASSIVE
    let rc = sqlite3_wal_checkpoint_v2(db, nil, mode, nil, nil)
    if truncate, rc == SQLITE_OK {
      needsSidecarBackupCheck = (fileURL != nil)
    }
  }

  /// Returns the current SQLite schema version from `PRAGMA user_version`.
  public func schemaVersion() throws -> Int32 {
    guard let raw = try querySingleString("PRAGMA user_version;"), let ver = Int32(raw) else {
      return 0
    }
    return ver
  }

  /// Reads a value from the `globals` table (returning `Data()` for stored zero-byte BLOBs).
  public func getGlobal(name: String) throws -> Data? {
    guard db != nil else { return nil }
    let sql = "SELECT value FROM globals WHERE name = ?1;"
    return try withPreparedStatement(sql) { stmt in
      try Self.bindUTF8(stmt, index: 1, name)
      if try stepRow(stmt) {
        return try Self.columnBlob(stmt, index: 0)
      }
      return nil
    }
  }

  /// Writes a value into the `globals` table (for example, `"session_token"`).
  public func setGlobal(name: String, value: Data) throws {
    let sql = """
    INSERT INTO globals (name, value) VALUES (?1, ?2)
    ON CONFLICT(name) DO UPDATE SET value = excluded.value;
    """
    try withPreparedStatement(sql) { stmt in
      try Self.bindUTF8(stmt, index: 1, name)
      try Self.withStaticBlob(stmt, index: 2, value) {
        try stepDone(stmt)
      }
    }
  }

  /// Returns whether a named data migration has already been recorded in `data_migrations`.
  public func hasDataMigration(_ name: String) throws -> Bool {
    guard db != nil else { return false }
    let sql = "SELECT 1 FROM data_migrations WHERE migration_name = ?1 LIMIT 1;"
    return try withPreparedStatement(sql) { stmt in
      try Self.bindUTF8(stmt, index: 1, name)
      return try stepRow(stmt)
    }
  }

  /// Records a completed data migration in `data_migrations`.
  public func recordDataMigration(_ name: String) throws {
    let sql = "INSERT OR IGNORE INTO data_migrations (migration_name) VALUES (?1);"
    try withPreparedStatement(sql) { stmt in
      try Self.bindUTF8(stmt, index: 1, name)
      try stepDone(stmt)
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
        code: rc, message: String(cString: sqlite3_errmsg(db)), sql: explainSQL
      )
    }
    defer { sqlite3_finalize(stmt) }
    var details: [String] = []
    try stepRows(stmt) {
      if let detail = try Self.columnUTF8(stmt, index: 3) {
        details.append(detail)
      }
    }
    return details
  }

  /// Executes one or more SQL statements directly via `sqlite3_exec`.
  public func execute(_ sql: String) throws {
    guard let db else {
      throw SQLiteError.execFailed(code: SQLITE_MISUSE, message: "Database closed", sql: sql)
    }
    // SAFETY: `errMsg` is allocated by `sqlite3_exec` when non-nil and freed via `sqlite3_free`.
    var errMsg: UnsafeMutablePointer<CChar>?
    defer {
      if let errMsg { sqlite3_free(errMsg) }
    }
    let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
    if rc != SQLITE_OK {
      let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
      throw SQLiteError.execFailed(code: rc, message: msg, sql: sql)
    }
  }

  /// Runs a SQL query and returns the first column of the first row as a `String`, or `nil`.
  public func querySingleString(_ sql: String) throws -> String? {
    guard let db else {
      throw SQLiteError.prepareFailed(code: SQLITE_MISUSE, message: "Database closed", sql: sql)
    }
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(
        code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql
      )
    }
    defer { sqlite3_finalize(stmt) }
    if try stepRow(stmt) {
      if sqlite3_column_type(stmt, 0) == SQLITE_NULL {
        return nil
      }
      if let str = try Self.columnUTF8(stmt, index: 0) {
        return str
      }
      return String(sqlite3_column_int64(stmt, 0))
    }
    return nil
  }
}

/// Errors raised by `SQLitePersistence` and SQLite-backed caches.
public enum SQLiteError: Error, Sendable, Equatable {
  case openFailed(code: Int32, message: String)
  case execFailed(code: Int32, message: String, sql: String)
  case prepareFailed(code: Int32, message: String, sql: String)
  case bindFailed(code: Int32, message: String, index: Int32)
  case stepFailed(code: Int32, message: String)
  case walNotEnabled(actual: String)
  case invalidEncodedPath(String)
  case unsupportedSchemaVersion(existing: Int32, supported: Int32)
}

// MARK: - Explicit-Length UTF-8, BLOB, and Step Helpers

extension SQLitePersistence {
  @inline(__always)
  private static func checkBind(_ rc: Int32, stmt: OpaquePointer, index: Int32) throws {
    guard rc == SQLITE_OK else {
      let msg = sqlite3_db_handle(stmt).map { String(cString: sqlite3_errmsg($0)) }
        ?? "SQLite bind failed"
      throw SQLiteError.bindFailed(code: rc, message: msg, index: index)
    }
  }

  /// Binds a 32-bit signed integer parameter and throws `SQLiteError.bindFailed` on error.
  @inline(__always)
  static func bindInt(_ stmt: OpaquePointer, index: Int32, _ value: Int32) throws {
    try checkBind(sqlite3_bind_int(stmt, index, value), stmt: stmt, index: index)
  }

  /// Binds a 64-bit signed integer parameter and throws `SQLiteError.bindFailed` on error.
  @inline(__always)
  static func bindInt64(_ stmt: OpaquePointer, index: Int32, _ value: Int64) throws {
    try checkBind(sqlite3_bind_int64(stmt, index, value), stmt: stmt, index: index)
  }

  /// Binds a UTF-8 string using its exact byte length so embedded NUL (`\u{0000}`) bytes are
  /// preserved verbatim rather than truncated at the first NUL byte.
  @inline(__always)
  static func bindUTF8(_ stmt: OpaquePointer, index: Int32, _ value: String) throws {
    if value.isEmpty {
      try checkBind(
        sqlite3_bind_text(stmt, index, "", 0, staticDestructor),
        stmt: stmt,
        index: index
      )
      return
    }
    let bound: Bool? = try value.utf8.withContiguousStorageIfAvailable { buf in
      guard let base = buf.baseAddress else { return false }
      guard let byteCount = Int32(exactly: buf.count) else {
        throw SQLiteError.bindFailed(
          code: SQLITE_TOOBIG,
          message: "UTF-8 bind length \(buf.count) exceeds Int32.max",
          index: index
        )
      }
      // SAFETY: `base` points to `buf.count` valid UTF-8 bytes for the duration of this closure;
      // `transientDestructor` instructs SQLite to copy the bytes immediately before returning.
      let rawPtr = UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self)
      let rc = sqlite3_bind_text(stmt, index, rawPtr, byteCount, transientDestructor)
      try checkBind(rc, stmt: stmt, index: index)
      return true
    }
    if bound != true {
      let bytes = Array(value.utf8)
      try bytes.withUnsafeBufferPointer { buf in
        guard let base = buf.baseAddress else { return }
        guard let byteCount = Int32(exactly: buf.count) else {
          throw SQLiteError.bindFailed(
            code: SQLITE_TOOBIG,
            message: "UTF-8 bind length \(buf.count) exceeds Int32.max",
            index: index
          )
        }
        // SAFETY: `base` points to `buf.count` bytes in `bytes`; `transientDestructor` copies
        // them before returning.
        let rawPtr = UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self)
        let rc = sqlite3_bind_text(stmt, index, rawPtr, byteCount, transientDestructor)
        try checkBind(rc, stmt: stmt, index: index)
      }
    }
  }

  /// Binds a `Data` BLOB using `sqlite3_bind_zeroblob` for empty data and `transientDestructor`
  /// for non-empty data so SQLite never binds `SQLITE_NULL` for empty BLOBs.
  @inline(__always)
  static func bindBlob(_ stmt: OpaquePointer, index: Int32, _ value: Data) throws {
    if value.isEmpty {
      try checkBind(sqlite3_bind_zeroblob(stmt, index, 0), stmt: stmt, index: index)
      return
    }
    try value.withUnsafeBytes { raw in
      guard let byteCount = Int32(exactly: raw.count) else {
        throw SQLiteError.bindFailed(
          code: SQLITE_TOOBIG,
          message: "BLOB bind length \(raw.count) exceeds Int32.max",
          index: index
        )
      }
      let rc = sqlite3_bind_blob(stmt, index, raw.baseAddress, byteCount, transientDestructor)
      try checkBind(rc, stmt: stmt, index: index)
    }
  }

  /// Binds a `Data` BLOB with `staticDestructor` for the duration of `body` to avoid copying
  /// multi-KB document payloads, clearing the binding via `sqlite3_bind_null` in `defer` before
  /// leaving `withUnsafeBytes` so SQLite never retains a dangling pointer.
  @inline(__always)
  static func withStaticBlob<R>(_ stmt: OpaquePointer,
                                index: Int32,
                                _ value: Data,
                                _ body: () throws -> R) throws -> R {
    if value.isEmpty {
      try checkBind(sqlite3_bind_zeroblob(stmt, index, 0), stmt: stmt, index: index)
      defer { _ = sqlite3_bind_null(stmt, index) }
      return try body()
    }
    return try value.withUnsafeBytes { raw in
      guard let byteCount = Int32(exactly: raw.count) else {
        throw SQLiteError.bindFailed(
          code: SQLITE_TOOBIG,
          message: "Static BLOB bind length \(raw.count) exceeds Int32.max",
          index: index
        )
      }
      let rc = sqlite3_bind_blob(stmt, index, raw.baseAddress, byteCount, staticDestructor)
      try checkBind(rc, stmt: stmt, index: index)
      defer { _ = sqlite3_bind_null(stmt, index) }
      return try body()
    }
  }

  /// Reads a TEXT column by calling `sqlite3_column_text` before `sqlite3_column_bytes` per the
  /// SQLite C API contract, preserving embedded NUL bytes and surfacing `SQLITE_NOMEM` errors.
  @inline(__always)
  static func columnUTF8(_ stmt: OpaquePointer, index: Int32) throws -> String? {
    guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
    let ptr = sqlite3_column_text(stmt, index)
    let byteCount = Int(sqlite3_column_bytes(stmt, index))
    if let ptr {
      if byteCount == 0 { return "" }
      // SAFETY: SQLite keeps `ptr` valid for `byteCount` bytes until the next step or reset.
      return String(decoding: UnsafeBufferPointer(start: ptr, count: byteCount), as: UTF8.self)
    }
    let db = sqlite3_db_handle(stmt)
    if byteCount == 0 {
      if let db, sqlite3_errcode(db) == SQLITE_NOMEM {
        throw SQLiteError.stepFailed(
          code: SQLITE_NOMEM,
          message: String(cString: sqlite3_errmsg(db))
        )
      }
      return ""
    }
    let code = db.map { sqlite3_errcode($0) } ?? SQLITE_NOMEM
    let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite column_text failed"
    throw SQLiteError.stepFailed(code: code, message: msg)
  }

  /// Reads a BLOB column by calling `sqlite3_column_blob` before `sqlite3_column_bytes`, returning
  /// `Data()` for zero-byte BLOBs, `nil` for `SQLITE_NULL`, and throwing on OOM allocation errors.
  @inline(__always)
  static func columnBlob(_ stmt: OpaquePointer, index: Int32) throws -> Data? {
    guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
    let ptr = sqlite3_column_blob(stmt, index)
    let byteCount = Int(sqlite3_column_bytes(stmt, index))
    if let ptr {
      if byteCount == 0 { return Data() }
      return Data(bytes: ptr, count: byteCount)
    }
    let db = sqlite3_db_handle(stmt)
    if byteCount == 0 {
      if let db, sqlite3_errcode(db) == SQLITE_NOMEM {
        throw SQLiteError.stepFailed(
          code: SQLITE_NOMEM,
          message: String(cString: sqlite3_errmsg(db))
        )
      }
      return Data()
    }
    let code = db.map { sqlite3_errcode($0) } ?? SQLITE_NOMEM
    let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite column_blob failed"
    throw SQLiteError.stepFailed(code: code, message: msg)
  }

  /// Steps a statement expected to complete with `SQLITE_DONE`, throwing on any SQLite error.
  @inline(__always)
  func stepDone(_ stmt: OpaquePointer, isWrite: Bool = true) throws {
    let rc = sqlite3_step(stmt)
    guard rc == SQLITE_DONE else {
      let msg = rawDB.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite step failed"
      throw SQLiteError.stepFailed(code: rc, message: msg)
    }
    if isWrite {
      ensureSidecarsExcludedFromBackupIfNeeded()
    }
  }

  /// Steps a single-row query statement, returning `true` for `SQLITE_ROW`, `false` for
  /// `SQLITE_DONE`, and throwing `SQLiteError.stepFailed` for any error status.
  @inline(__always)
  func stepRow(_ stmt: OpaquePointer) throws -> Bool {
    let rc = sqlite3_step(stmt)
    if rc == SQLITE_ROW { return true }
    if rc == SQLITE_DONE { return false }
    let msg = rawDB.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite step failed"
    throw SQLiteError.stepFailed(code: rc, message: msg)
  }

  /// Steps through all result rows of a statement, invoking `onRow` for each `SQLITE_ROW` and
  /// throwing `SQLiteError.stepFailed` if iteration terminates with anything other than
  /// `SQLITE_DONE`.
  @inline(__always)
  func stepRows(_ stmt: OpaquePointer, _ onRow: () throws -> Void) throws {
    while true {
      let rc = sqlite3_step(stmt)
      if rc == SQLITE_ROW {
        try onRow()
      } else if rc == SQLITE_DONE {
        return
      } else {
        let msg = rawDB.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite step failed"
        throw SQLiteError.stepFailed(code: rc, message: msg)
      }
    }
  }
}

/// Coordinates all SQLite cache implementations, atomic transactions, and
/// `SQLiteLruReferenceDelegate`
/// behind the `Persistence` protocol (mirrors Android `SQLitePersistence.java`).
final class SQLitePersistenceBackend: Persistence {
  let sqlite: SQLitePersistence
  let serializer: FirestoreSerializer
  let localSerializer: LocalSerializer
  let sqliteRemoteCache: SQLiteRemoteDocumentCache
  let sqliteTargetCache: SQLiteTargetCache
  private let sqliteBundleCache: SQLiteBundleCache
  private let sqliteGlobalsCache: SQLiteGlobalsCache
  private let sharedIndexConfigCache: SQLiteIndexConfigurationCache
  private var sqliteLruDelegate: SQLiteLruReferenceDelegate!

  var remoteDocumentCache: any RemoteDocumentCache { sqliteRemoteCache }
  var targetCache: any TargetCache { sqliteTargetCache }
  var bundleCache: any BundleCache { sqliteBundleCache }
  var globalsCache: any GlobalsCache { sqliteGlobalsCache }
  var referenceDelegate: any ReferenceDelegate { sqliteLruDelegate }

  private var queues: [RawUTF8Key: SQLiteMutationQueue] = [:]
  private var overlays: [RawUTF8Key: SQLiteDocumentOverlayCache] = [:]
  private var indexManagers: [RawUTF8Key: SQLiteIndexManager] = [:]
  private var transactionDepth: Int = 0

  init(sqlite: SQLitePersistence, serializer: FirestoreSerializer) {
    self.sqlite = sqlite
    self.serializer = serializer
    let localSer = LocalSerializer(remoteSerializer: serializer)
    localSerializer = localSer
    sqliteRemoteCache = SQLiteRemoteDocumentCache(sqlite: sqlite, localSerializer: localSer)
    sqliteTargetCache = SQLiteTargetCache(sqlite: sqlite, localSerializer: localSer)
    sqliteBundleCache = SQLiteBundleCache(sqlite: sqlite, localSerializer: localSer)
    sqliteGlobalsCache = SQLiteGlobalsCache(sqlite: sqlite)
    sharedIndexConfigCache = SQLiteIndexConfigurationCache(sqlite: sqlite)
    sqliteLruDelegate = SQLiteLruReferenceDelegate(backend: self)
  }

  func mutationQueue(for user: User) -> any MutationQueue {
    let uid = user.uid ?? ""
    let key = RawUTF8Key(uid)
    if let q = queues[key] { return q }
    let q = SQLiteMutationQueue(sqlite: sqlite, uid: uid, localSerializer: localSerializer)
    queues[key] = q
    return q
  }

  func overlayCache(for user: User) -> any DocumentOverlayCache {
    let uid = user.uid ?? ""
    let key = RawUTF8Key(uid)
    if let ov = overlays[key] { return ov }
    let ov = SQLiteDocumentOverlayCache(sqlite: sqlite, uid: uid, serializer: serializer)
    overlays[key] = ov
    return ov
  }

  func indexManager(for user: User) -> any IndexManager {
    let uid = user.uid ?? ""
    let key = RawUTF8Key(uid)
    if let mgr = indexManagers[key] { return mgr }
    let mgr = SQLiteIndexManager(
      sqlite: sqlite,
      localSerializer: localSerializer,
      uid: uid,
      configCache: sharedIndexConfigCache
    )
    indexManagers[key] = mgr
    return mgr
  }

  func removeIndexEntriesAcrossAllUsers(for keys: [DocumentKey]) throws {
    guard !keys.isEmpty else { return }
    let mgr = indexManagers.values.first ?? SQLiteIndexManager(
      sqlite: sqlite,
      localSerializer: localSerializer,
      uid: "",
      configCache: sharedIndexConfigCache
    )
    try mgr.removeIndexEntries(for: keys)
  }

  func runTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    let isOutermost = (transactionDepth == 0)
    transactionDepth += 1
    if isOutermost {
      sqliteLruDelegate.onTransactionStarted()
    }
    do {
      let result = try sqlite.runTransaction(label) {
        let value = try block()
        if isOutermost {
          try sqliteLruDelegate.onTransactionCommitted()
        }
        return value
      }
      transactionDepth -= 1
      return result
    } catch {
      transactionDepth -= 1
      if isOutermost {
        sqliteLruDelegate.onTransactionRolledBack()
      }
      throw error
    }
  }

  func runReadTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    try sqlite.runReadTransaction(label, block)
  }

  func allPendingMutationKeys() throws -> Set<DocumentKey> {
    guard sqlite.rawDB != nil else { return [] }
    let sql = "SELECT DISTINCT path FROM document_mutations WHERE path >= '';"
    return try sqlite.withPreparedStatement(sql) { stmt in
      var out: Set<DocumentKey> = []
      try sqlite.stepRows(stmt) {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return }
        let len = Int(sqlite3_column_bytes(stmt, 0))
        // SAFETY: SQLite keeps `rawPtr` valid for `len` bytes until the next `sqlite3_step`.
        let path = try EncodedPath.decodeUTF8(UnsafeBufferPointer(start: rawPtr, count: len))
        out.insert(DocumentKey(path: path))
      }
      return out
    }
  }

  func close() {
    sqliteRemoteCache.clearHotCache()
    sqliteTargetCache.clearInMemoryCaches()
    sqliteBundleCache.clearInMemoryCaches()
    sqliteGlobalsCache.clearInMemoryCaches()
    sharedIndexConfigCache.clearInMemoryCaches()
    indexManagers.removeAll(keepingCapacity: false)
    queues.removeAll(keepingCapacity: false)
    overlays.removeAll(keepingCapacity: false)
    sqlite.close()
  }
}
