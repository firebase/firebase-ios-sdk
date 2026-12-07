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

import FirestoreCore
import Foundation
import SQLite3
import XCTest

/// Independent SQLite verification suite that opens the database directly via `libsqlite3`
/// (never trusting SUT inspection helpers or mutable query lists in `Sources/`).
final class SQLiteQueryPlanTests: XCTestCase {
  private func directQuerySingleString(_ db: OpaquePointer, _ sql: String) throws -> String? {
    var stmt: OpaquePointer?
    XCTAssertEqual(
      sqlite3_prepare_v2(db, sql, -1, &stmt, nil),
      SQLITE_OK,
      "Failed to prepare: \(sql)"
    )
    defer { sqlite3_finalize(stmt) }
    let rc = sqlite3_step(stmt)
    if rc == SQLITE_ROW {
      if sqlite3_column_type(stmt, 0) == SQLITE_NULL { return nil }
      if let c = sqlite3_column_text(stmt, 0) { return String(cString: c) }
      return String(sqlite3_column_int64(stmt, 0))
    }
    return nil
  }

  private func directExplain(_ db: OpaquePointer, _ sql: String) -> [String] {
    var stmt: OpaquePointer?
    let explain = "EXPLAIN QUERY PLAN " + sql
    XCTAssertEqual(
      sqlite3_prepare_v2(db, explain, -1, &stmt, nil),
      SQLITE_OK,
      "Failed EXPLAIN: \(sql)"
    )
    defer { sqlite3_finalize(stmt) }
    var rows: [String] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      if let c = sqlite3_column_text(stmt, 3) {
        rows.append(String(cString: c))
      }
    }
    return rows
  }

  private func directExec(_ db: OpaquePointer, _ sql: String) {
    var err: UnsafeMutablePointer<CChar>?
    let rc = sqlite3_exec(db, sql, nil, nil, &err)
    let msg = err.map { String(cString: $0) } ?? ""
    if let err { sqlite3_free(err) }
    XCTAssertEqual(rc, SQLITE_OK, "Direct SQL failed (\(msg)): \(sql)")
  }

  func testPragmasSchemaCompositeIndexesAndTombstoneSkippingVMSteps() throws {
    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("firestore-sqlite-plan-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let dbURL = tmpDir.appendingPathComponent("firestore.sqlite3")
    let persistence = try SQLitePersistence(fileURL: dbURL)

    // Verify all runtime PRAGMAs on the live handle, plus iCloud backup exclusion.
    XCTAssertEqual(try persistence.querySingleString("PRAGMA journal_mode;")?.lowercased(), "wal")
    XCTAssertEqual(
      try persistence.querySingleString("PRAGMA locking_mode;")?.lowercased(),
      "normal"
    )
    XCTAssertEqual(try persistence.querySingleString("PRAGMA synchronous;"), "1")
    XCTAssertEqual(try persistence.querySingleString("PRAGMA temp_store;"), "2")
    XCTAssertEqual(try persistence.querySingleString("PRAGMA cache_size;"), "-4000")
    XCTAssertEqual(try persistence.querySingleString("PRAGMA mmap_size;"), "0")
    XCTAssertEqual(try persistence.querySingleString("PRAGMA auto_vacuum;"), "2")
    XCTAssertEqual(try persistence.querySingleString("SELECT COUNT(*) FROM target_globals;"), "1")
    XCTAssertNil(try persistence.querySingleString("SELECT NULL;"))

    let resourceValues = try dbURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
    XCTAssertEqual(resourceValues.isExcludedFromBackup, true)

    // Close SUT handle and inspect DB independently via raw libsqlite3!
    persistence.close()

    var rawDB: OpaquePointer?
    XCTAssertEqual(sqlite3_open_v2(dbURL.path, &rawDB, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
    let db = try XCTUnwrap(rawDB)
    defer { sqlite3_close_v2(db) }

    // Seed 2,000 old tombstones + 10 recent live docs so ANALYZE has realistic stats
    // and we can measure real SQLITE_STMTSTATUS_VM_STEP for O(Δ) index seeks!
    directExec(db, "BEGIN;")
    var insStmt: OpaquePointer?
    XCTAssertEqual(
      sqlite3_prepare_v2(
        db,
        "INSERT INTO remote_documents (path, collection_path, collection_group, document_type, read_time_seconds, read_time_nanos, contents) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);",
        -1, &insStmt, nil
      ),
      SQLITE_OK
    )
    let colPath = EncodedPath.encode(ResourcePath(["orders"]))
    for i in 0 ..< 2010 {
      sqlite3_reset(insStmt)
      let docPath = EncodedPath.encode(ResourcePath(["orders", "doc_\(String(format: "%05d", i))"]))
      let isLive: Int32 = (i >= 2000) ? 1 : 0
      let readSec: Int64 = (i >= 2000) ? 2_000_000 : Int64(1_000_000 + i)
      sqlite3_bind_text(
        insStmt,
        1,
        docPath,
        -1,
        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
      )
      sqlite3_bind_text(
        insStmt,
        2,
        colPath,
        -1,
        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
      )
      sqlite3_bind_text(
        insStmt,
        3,
        "orders",
        -1,
        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
      )
      sqlite3_bind_int(insStmt, 4, isLive)
      sqlite3_bind_int64(insStmt, 5, readSec)
      sqlite3_bind_int(insStmt, 6, 0)
      sqlite3_bind_zeroblob(insStmt, 7, isLive == 1 ? 64 : 0)
      XCTAssertEqual(sqlite3_step(insStmt), SQLITE_DONE)
    }
    sqlite3_finalize(insStmt)
    directExec(db, "COMMIT;")
    directExec(db, "ANALYZE;")

    // Locked hot queries audited directly via libsqlite3 EXPLAIN QUERY PLAN:
    let lockedHotQueries: [(String, String)] = [
      (
        "remote_docs_collection_delta",
        """
        SELECT path, contents, read_time_seconds, read_time_nanos
        FROM remote_documents
        WHERE collection_path = ?1
          AND (read_time_seconds, read_time_nanos) > (?2, ?3)
        """
      ),
      (
        "remote_docs_collection_live_skip_tombstones",
        """
        SELECT path, contents, read_time_seconds, read_time_nanos
        FROM remote_documents
        WHERE collection_path = ?1 AND document_type = 1
          AND (read_time_seconds, read_time_nanos) > (?2, ?3)
        """
      ),
      (
        "remote_docs_collection_live_cold",
        """
        SELECT path, contents, read_time_seconds, read_time_nanos
        FROM remote_documents
        WHERE collection_path = ?1 AND document_type = 1
        """
      ),
      (
        "remote_docs_collection_group_delta",
        """
        SELECT path, contents, read_time_seconds, read_time_nanos
        FROM remote_documents
        WHERE collection_group = ?1
          AND (read_time_seconds, read_time_nanos) > (?2, ?3)
        """
      ),
      (
        "overlays_for_collection",
        """
        SELECT collection_path, document_id, largest_batch_id, overlay_mutation
        FROM document_overlays
        WHERE uid = ?1 AND collection_path = ?2 AND largest_batch_id > ?3
        """
      ),
      (
        "overlays_for_collection_group",
        """
        SELECT collection_path, document_id, largest_batch_id, overlay_mutation
        FROM document_overlays
        WHERE uid = ?1 AND collection_group = ?2 AND largest_batch_id > ?3
        """
      ),
      (
        "overlays_for_batch_cleanup",
        """
        SELECT collection_path, document_id
        FROM document_overlays
        WHERE uid = ?1 AND largest_batch_id = ?2
        """
      ),
      (
        "mutations_next_for_user",
        """
        SELECT batch_id, mutations
        FROM mutations
        WHERE uid = ?1 AND batch_id > ?2
        ORDER BY batch_id ASC
        LIMIT 1
        """
      ),
      (
        "document_mutations_by_doc",
        """
        SELECT batch_id FROM document_mutations
        WHERE uid = ?1 AND path = ?2
        """
      ),
      (
        "target_documents_by_doc_key",
        """
        SELECT target_id, sequence_number
        FROM target_documents
        WHERE path = ?1
        """
      ),
      (
        "index_entries_by_doc_key",
        """
        SELECT index_id FROM index_entries
        WHERE uid = ?1 AND document_key = ?2
        """
      ),
    ]

    for (name, sql) in lockedHotQueries {
      let plan = directExplain(db, sql)
      let joined = plan.joined(separator: " | ")
      XCTAssertFalse(plan.isEmpty, "Empty EXPLAIN for \(name)")
      XCTAssertFalse(joined.contains("SCAN "), "Hot query '\(name)' did full SCAN: \(joined)")
      XCTAssertFalse(
        joined.contains("USE TEMP B-TREE"),
        "Hot query '\(name)' used TEMP B-TREE: \(joined)"
      )
      XCTAssertTrue(
        joined.contains("SEARCH "),
        "Hot query '\(name)' missing index SEARCH: \(joined)"
      )
    }

    // Prove O(Δ) B-tree seek actually skips all 2,000 old tombstones via SQLITE_STMTSTATUS_VM_STEP!
    var deltaStmt: OpaquePointer?
    XCTAssertEqual(
      sqlite3_prepare_v2(
        db,
        "SELECT path FROM remote_documents WHERE collection_path = ?1 AND (read_time_seconds, read_time_nanos) > (?2, ?3);",
        -1, &deltaStmt, nil
      ),
      SQLITE_OK
    )
    defer { sqlite3_finalize(deltaStmt) }
    sqlite3_bind_text(
      deltaStmt,
      1,
      colPath,
      -1,
      unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    )
    sqlite3_bind_int64(deltaStmt, 2, 1_999_999)
    sqlite3_bind_int(deltaStmt, 3, 500)
    var rows = 0
    while sqlite3_step(deltaStmt) == SQLITE_ROW {
      rows += 1
    }
    let fullscanSteps = sqlite3_stmt_status(deltaStmt, SQLITE_STMTSTATUS_FULLSCAN_STEP, 0)
    let vmSteps = sqlite3_stmt_status(deltaStmt, SQLITE_STMTSTATUS_VM_STEP, 0)
    XCTAssertEqual(rows, 10)
    XCTAssertEqual(fullscanSteps, 0, "Delta query triggered fullscan steps!")
    XCTAssertLessThan(
      vmSteps,
      150,
      "Delta query scanned tombstones instead of seeking (vmSteps=\(vmSteps))"
    )
  }

  func testFirestoreModelCompareUTF8IdentityDoubleBitwiseAndEncodedPathInvariants() throws {
    // 1. NFD vs NFC strings must NOT collide in RawUTF8Key, DocumentKey, or ObjectValue!
    let nfd = "cafe\u{0301}"
    let nfc = "caf\u{00E9}"
    XCTAssertEqual(FirestoreCompare.utf8(nfd, nfc), .ascending)
    XCTAssertNotEqual(RawUTF8Key(nfd), RawUTF8Key(nfc))
    XCTAssertNotEqual(DocumentKey(canonical: "edge/\(nfd)"), DocumentKey(canonical: "edge/\(nfc)"))
    let keySet: Set<DocumentKey> = [
      DocumentKey(canonical: "edge/\(nfd)"),
      DocumentKey(canonical: "edge/\(nfc)"),
    ]
    XCTAssertEqual(keySet.count, 2, "NFD and NFC DocumentKeys collided in Set<DocumentKey>!")
    let obj = ObjectValue([RawUTF8Key(nfd): .integer(1), RawUTF8Key(nfc): .integer(2)])
    XCTAssertEqual(obj.fields.count, 2, "NFD and NFC map keys collided in ObjectValue!")
    XCTAssertEqual(obj.value(for: FieldPath([nfd])), .integer(1))
    XCTAssertEqual(obj.value(for: FieldPath([nfc])), .integer(2))

    // 2. Bitwise Double equality matches C++ DoubleBitwiseEquals (NaN == NaN, -0.0 != +0.0)
    XCTAssertEqual(FirestoreValue.double(.nan), FirestoreValue.double(.nan))
    XCTAssertNotEqual(FirestoreValue.double(-0.0), FirestoreValue.double(0.0))
    XCTAssertEqual(FirestoreValue.compare(.double(-0.0), .double(0.0)), .same)

    // 3. Mixed number precision above 2^53
    XCTAssertEqual(
      FirestoreCompare.mixedNumber(double: 9_007_199_254_740_992.0, int64: 9_007_199_254_740_993),
      .ascending
    )
    XCTAssertEqual(FirestoreCompare.mixedNumber(double: -0.0, int64: 0), .same)
    XCTAssertEqual(FirestoreCompare.mixedNumber(double: .nan, int64: Int64.min), .ascending)

    // 4. Numeric __id<int64>__ DocumentKey ordering vs plain UTF-8 DocumentReferenceValue ordering!
    let kNeg5 = DocumentKey(canonical: "edge/__id-5__")
    let k2 = DocumentKey(canonical: "edge/__id2__")
    let k10 = DocumentKey(canonical: "edge/__id10__")
    XCTAssertTrue(kNeg5 < k2)
    XCTAssertTrue(k2 < k10)
    XCTAssertNil(FirestoreCompare.parseNumericID("__id+5__"))
    XCTAssertNil(FirestoreCompare.parseNumericID("__id05__"))
    XCTAssertNil(FirestoreCompare.parseNumericID("__id-0__"))
    XCTAssertEqual(FirestoreCompare.parseNumericID("__id0__"), 0)

    let db = DatabaseID(projectID: "p", databaseID: "d")
    let ref2 = FirestoreValue.reference(DocumentReferenceValue(databaseID: db, key: k2))
    let ref10 = FirestoreValue.reference(DocumentReferenceValue(databaseID: db, key: k10))
    // Matches C++ CompareReferences: "__id10__" < "__id2__" in raw UTF-8!
    XCTAssertEqual(FirestoreValue.compare(ref10, ref2), .ascending)

    // 5. ServerTimestamp type order sorts strictly between Timestamp and String
    let ts = FirestoreValue.timestamp(Timestamp(seconds: 999, nanoseconds: 0))
    let sts = FirestoreValue.serverTimestamp(
      localWriteTime: Timestamp(seconds: 1, nanoseconds: 0),
      previousValue: nil
    )
    let str = FirestoreValue.string("")
    XCTAssertEqual(FirestoreValue.compare(ts, sts), .ascending)
    XCTAssertEqual(FirestoreValue.compare(sts, str), .ascending)

    // 6. FieldPath serverFormat backtick escaping round-trip
    let fp = try FieldPath.parseServerFormat("`a.b`.`c\\`d`.simple_1")
    XCTAssertEqual(fp.segments, ["a.b", "c`d", "simple_1"])
    XCTAssertEqual(fp.serverFormatString, "`a.b`.`c\\`d`.simple_1")
    XCTAssertThrowsError(try FieldPath.parseServerFormat("a..b"))
    XCTAssertThrowsError(try ResourcePath.parse("a//b"))

    // 7. EncodedPath round-trip including empty root path & special 0x00/0x01 chars
    let emptyEncoded = EncodedPath.encode(ResourcePath([]))
    XCTAssertEqual(emptyEncoded, "\u{01}\u{01}")
    XCTAssertEqual(try EncodedPath.decode(emptyEncoded), ResourcePath([]))
    XCTAssertThrowsError(try EncodedPath.prefixSuccessor(emptyEncoded))

    let tricky = ResourcePath(["col\u{00}a", "doc\u{01}b"])
    let trickyEnc = EncodedPath.encode(tricky)
    XCTAssertEqual(try EncodedPath.decode(trickyEnc), tricky)

    let pA = EncodedPath.encode(ResourcePath(["a"]))
    let pASucc = try EncodedPath.prefixSuccessor(pA)
    let pADoc = EncodedPath.encode(ResourcePath(["a", "doc1"]))
    let pABDoc = EncodedPath.encode(ResourcePath(["a-b", "doc1"]))
    XCTAssertEqual(FirestoreCompare.utf8(pA, pADoc), .ascending)
    XCTAssertEqual(FirestoreCompare.utf8(pADoc, pASucc), .ascending)
    XCTAssertFalse(
      FirestoreCompare.utf8(pA, pABDoc) == .ascending
        && FirestoreCompare.utf8(pABDoc, pASucc) == .ascending
    )
  }
}
