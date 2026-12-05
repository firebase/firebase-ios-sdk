// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/leveldb_migrations.{h,cc}
//   Android: firebase-firestore/.../local/SQLiteSchema.java
//   Web:     packages/firestore/src/local/indexeddb_schema.ts
// Swift divergence: native SQLite schema starts at `PRAGMA user_version = 1` in the dedicated
// `sqlite_beta/main.sqlite3` store (Path 3A) rather than replaying Android's historical v1..v17 DDL.

import Foundation
import SQLite3

/// Versioned SQLite schema manager and incremental migration runner.
public struct SQLiteSchema {
  /// Current schema version recorded in `PRAGMA user_version`.
  public static let currentVersion: Int32 = 1

  private let persistence: SQLitePersistence

  public init(persistence: SQLitePersistence) {
    self.persistence = persistence
  }

  /// Reads `PRAGMA user_version` and runs any required schema migrations up to `currentVersion`.
  public func runMigrations() throws {
    let existingVersion = try persistence.schemaVersion()
    if existingVersion < 1 {
      try migrateToVersion1()
    }
  }

  private func migrateToVersion1() throws {
    try createCoreTables()
    try createTargetAndIndexTables()
    try createBundleAndGlobalsTables()
    try ensureV1ColumnsIfUpgradingPreVersionedStore()
    try ensureTargetGlobalsSingletonRow()
    try persistence.execute("PRAGMA user_version = \(Self.currentVersion);")
  }

  private func createCoreTables() throws {
    // Standard rowid tables for BLOB payloads (remote_documents, document_overlays, mutations)
    // avoid SQLite WITHOUT ROWID B-tree bloat on multi-KB document blobs.
    // `collection_path` precedes `read_time_seconds` in `idx_remote_docs_collection` so delta
    // queries seek directly in O(delta) without scanning unrelated documents.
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
      """
    try persistence.execute(ddl)
  }

  private func createTargetAndIndexTables() throws {
    let ddl = """
      CREATE TABLE IF NOT EXISTS targets (
        target_id INTEGER NOT NULL PRIMARY KEY,
        canonical_id TEXT NOT NULL,
        snapshot_version_seconds INTEGER NOT NULL,
        snapshot_version_nanos INTEGER NOT NULL,
        resume_token BLOB NOT NULL,
        last_listen_sequence_number INTEGER NOT NULL,
        last_limbo_free_snapshot_version_seconds INTEGER NOT NULL DEFAULT 0,
        last_limbo_free_snapshot_version_nanos INTEGER NOT NULL DEFAULT 0,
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
      """
    try persistence.execute(ddl)
  }

  private func createBundleAndGlobalsTables() throws {
    let ddl = """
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
        bundled_query_proto BLOB NOT NULL
      ) WITHOUT ROWID;

      CREATE TABLE IF NOT EXISTS globals (
        name TEXT PRIMARY KEY,
        value BLOB NOT NULL
      ) WITHOUT ROWID;

      CREATE TABLE IF NOT EXISTS data_migrations (
        migration_name TEXT PRIMARY KEY
      ) WITHOUT ROWID;
      """
    try persistence.execute(ddl)
  }

  private func ensureV1ColumnsIfUpgradingPreVersionedStore() throws {
    if !(try tableHasColumn(table: "targets", column: "last_limbo_free_snapshot_version_seconds")) {
      try persistence.execute(
        "ALTER TABLE targets ADD COLUMN last_limbo_free_snapshot_version_seconds INTEGER NOT NULL DEFAULT 0;"
      )
    }
    if !(try tableHasColumn(table: "targets", column: "last_limbo_free_snapshot_version_nanos")) {
      try persistence.execute(
        "ALTER TABLE targets ADD COLUMN last_limbo_free_snapshot_version_nanos INTEGER NOT NULL DEFAULT 0;"
      )
    }
    if !(try tableHasColumn(table: "named_queries", column: "bundled_query_proto")) {
      try persistence.execute(
        "ALTER TABLE named_queries ADD COLUMN bundled_query_proto BLOB NOT NULL DEFAULT X'';"
      )
    }
  }

  private func ensureTargetGlobalsSingletonRow() throws {
    if try persistence.querySingleString("SELECT COUNT(*) FROM target_globals;") == "0" {
      try persistence.execute(
        """
        INSERT INTO target_globals (
          highest_target_id,
          highest_listen_sequence_number,
          last_remote_snapshot_version_seconds,
          last_remote_snapshot_version_nanos,
          target_count
        ) VALUES (0, 0, 0, 0, 0);
        """
      )
    }
  }

  private func tableHasColumn(table: String, column: String) throws -> Bool {
    guard let db = persistence.rawDB else { return false }
    let sql = "PRAGMA table_info(\(table));"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
      return false
    }
    defer { sqlite3_finalize(stmt) }
    while sqlite3_step(stmt) == SQLITE_ROW {
      if let cstr = sqlite3_column_text(stmt, 1), String(cString: cstr) == column {
        return true
      }
    }
    return false
  }
}
