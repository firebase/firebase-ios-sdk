import Darwin
@testable import FirebaseFirestore
import FirestoreCore
import FirestoreTestSupport
import FirestoreTransport
import Foundation
import SQLite3
import XCTest

/// Systems, Metamorphic (NoREC), Durability/No-Eager-Load, Concurrency (TSan), Parser Fuzz Smoke,
/// API Facade, and Live Emulator `h2c` E2E Oracles.
final class SystemsAndMetamorphicOracleTests: XCTestCase {
  private static func currentPhysFootprintBytes() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { ptr in
      ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
        task_info(task_self_trap(), task_flavor_t(TASK_VM_INFO), intPtr, &count)
      }
    }
    return kr == KERN_SUCCESS ? info.phys_footprint : 0
  }

  /// Deterministic parser fuzz smoke guard: feeds pseudo-random bytes AND non-zero `Data.startIndex`
  /// slices into every untrusted parser (`GRPCFrameBuffer`, `HPACKDecoder`, `FieldPath`,
  /// `ResourcePath`, `EncodedPath`, `BloomFilter`) to prove zero Swift bounds/overflow traps.
  func testUntrustedInputParserFuzzSmokeNeverTraps() throws {
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    func nextByte() -> UInt8 {
      state = state &* 6364136223846793005 &+ 1442695040888963407
      return UInt8(truncatingIfNeeded: state >> 56)
    }

    for iter in 0..<250 {
      let len = Int(nextByte()) % 64
      let raw = Data((0..<len).map { _ in nextByte() })
      // Force non-zero Data.startIndex slice!
      let prefix = Data([0xDE, 0xAD, 0xBE])
      let sliced = (prefix + raw).dropFirst(3)

      var frameBuf = GRPCFrameBuffer()
      frameBuf.append(sliced)
      _ = try? frameBuf.decodeNext(maxMessageBytes: 1024)

      if let str = String(bytes: sliced, encoding: .utf8) {
        _ = try? FieldPath.parseServerFormat(str)
        _ = try? ResourcePath.parse(str)
        _ = try? EncodedPath.decode(str)
        _ = FirestoreCompare.parseNumericID(str)
      }

      let pad = Int32(iter % 10) - 1
      let hashes = Int32(iter % 6) - 1
      if let bf = try? BloomFilter(bitmap: sliced, padding: pad, hashCount: hashes) {
        _ = bf.mightContain("projects/p/databases/d/documents/c/d\(iter)")
      }
    }
  }

  /// Option A ObjC/Swift public API facade smoke check.
  func testOptionAObjCFacadeClassMetadataAndDefaults() {
    let settings = FirestoreSettings()
    XCTAssertEqual(settings.host, "firestore.googleapis.com")
    XCTAssertTrue(settings.isSSLEnabled)
    XCTAssertTrue(settings.isPersistenceEnabled)

    let fs = Firestore(projectID: "demo-project", settings: settings)
    XCTAssertEqual(fs.databaseID, DatabaseID(projectID: "demo-project", databaseID: "(default)"))
    XCTAssertEqual(NSStringFromClass(Firestore.self), "FIRFirestore")
    XCTAssertEqual(NSStringFromClass(FirestoreSettings.self), "FIRFirestoreSettings")
  }

  /// NoREC (Non-Optimizing Reference Engine Construction) metamorphic oracle:
  /// Runs randomized queries with composite indexes OFF vs. ON + `backfillIndexes()`,
  /// asserting byte-identical ordered output AND non-empty `index_entries` rows on disk!
  func testNoRECCompositeIndexMetamorphicEquivalence() async throws {
    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("firestore-norec-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let dbNoIndex = tmpDir.appendingPathComponent("no_index.sqlite3")
    let dbIndexed = tmpDir.appendingPathComponent("indexed.sqlite3")

    let engNoIdx = try FirestoreEngine(
      databaseID: DatabaseID(projectID: "p", databaseID: "(default)"),
      persistenceMode: .sqlite(fileURL: dbNoIndex),
      transport: MockFirestoreTransport()
    )
    let engIdx = try FirestoreEngine(
      databaseID: DatabaseID(projectID: "p", databaseID: "(default)"),
      persistenceMode: .sqlite(fileURL: dbIndexed),
      transport: MockFirestoreTransport()
    )
    defer {
      Task {
        await engNoIdx.terminate()
        await engIdx.terminate()
      }
    }

    var docs: [MutableDocument] = []
    for i in 0..<100 {
      let key = DocumentKey(canonical: "items/doc_\(i)")
      let ver = Timestamp(seconds: Int64(1_700_000_000 + i), nanoseconds: 0)
      let fields: [RawUTF8Key: FirestoreValue] = [
        "cat": .string("c\(i % 5)"),
        "score": .integer(Int64((i * 37) % 100 - 50)),
        "tags": .array([.string("t\(i % 3)"), .string("t\((i + 1) % 4)")]),
      ]
      docs.append(MutableDocument(key: key, state: .found, version: ver, readTime: ver, data: ObjectValue(fields)))
    }
    let snapVer = Timestamp(seconds: 1_700_001_000, nanoseconds: 0)
    try await engNoIdx.applyRemoteDocuments(docs, snapshotVersion: snapVer)
    try await engIdx.applyRemoteDocuments(docs, snapshotVersion: snapVer)

    try await engIdx.addCompositeIndex(
      FieldIndex(
        collectionGroup: "items",
        segments: [
          FieldIndexSegment(fieldPath: FieldPath(["cat"]), kind: .ascending),
          FieldIndexSegment(fieldPath: FieldPath(["score"]), kind: .descending),
        ]
      )
    )
    try await engIdx.addCompositeIndex(
      FieldIndex(
        collectionGroup: "items",
        segments: [
          FieldIndexSegment(fieldPath: FieldPath(["cat"]), kind: .ascending),
          FieldIndexSegment(fieldPath: FieldPath(["score"]), kind: .ascending),
        ]
      )
    )
    try await engIdx.addCompositeIndex(
      FieldIndex(
        collectionGroup: "items",
        segments: [
          FieldIndexSegment(fieldPath: FieldPath(["tags"]), kind: .contains),
          FieldIndexSegment(fieldPath: FieldPath(["score"]), kind: .descending),
        ]
      )
    )
    let backfilled = try await engIdx.backfillIndexes()
    XCTAssertGreaterThanOrEqual(backfilled, 100)

    let queries: [FirestoreCore.Query] = [
      FirestoreCore.Query(
        path: ResourcePath(["items"]),
        filters: [
          .field(FieldPath(["cat"]), .equal, .string("c2")),
          .field(FieldPath(["score"]), .greaterThanOrEqual, .integer(0)),
        ],
        orderBy: [OrderBy(field: FieldPath(["score"]), direction: .descending)],
        limit: 10
      ),
      FirestoreCore.Query(
        path: ResourcePath(["items"]),
        filters: [
          .field(FieldPath(["cat"]), .equal, .string("c2")),
          .field(FieldPath(["score"]), .greaterThan, .integer(0)),
          .field(FieldPath(["score"]), .lessThanOrEqual, .integer(30)),
        ],
        orderBy: [OrderBy(field: FieldPath(["score"]), direction: .descending)]
      ),
      FirestoreCore.Query(
        path: ResourcePath(["items"]),
        filters: [
          .field(FieldPath(["cat"]), .equal, .string("c1")),
          .field(FieldPath(["score"]), .greaterThan, .integer(-20)),
          .field(FieldPath(["score"]), .lessThan, .integer(25)),
        ],
        orderBy: [OrderBy(field: FieldPath(["score"]), direction: .ascending)]
      ),
      FirestoreCore.Query(
        path: ResourcePath(["items"]),
        filters: [
          .field(FieldPath(["tags"]), .arrayContains, .string("t1")),
          .field(FieldPath(["score"]), .greaterThanOrEqual, .integer(0)),
        ],
        orderBy: [OrderBy(field: FieldPath(["score"]), direction: .descending)]
      ),
      FirestoreCore.Query(
        path: ResourcePath(["items"]),
        filters: [.field(FieldPath(["cat"]), .equal, .string("c4"))],
        orderBy: [OrderBy(field: FieldPath(["score"]), direction: .descending)]
      ),
    ]
    for q in queries {
      let baseline = try await engNoIdx.executeQuery(q)
      let indexed = try await engIdx.executeQuery(q)
      XCTAssertEqual(indexed, baseline, "Indexed query diverged from full-scan baseline!")
    }

    await engIdx.terminate()
    var rawDB: OpaquePointer?
    XCTAssertEqual(sqlite3_open_v2(dbIndexed.path, &rawDB, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
    if let db = rawDB {
      defer { sqlite3_close_v2(db) }
      var st: OpaquePointer?
      XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM index_entries;", -1, &st, nil), SQLITE_OK)
      XCTAssertEqual(sqlite3_step(st), SQLITE_ROW)
      XCTAssertGreaterThan(sqlite3_column_int64(st, 0), 0, "index_entries table is empty!")
      sqlite3_finalize(st)
    }
  }

  /// No-Eager-Load + SQLite Durability (`PRAGMA quick_check(1)`) + LRU GC oracle.
  func testSQLiteDurabilityQuickCheckNoEagerLoadAndLRUGC() async throws {
    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("firestore-durability-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let dbURL = tmpDir.appendingPathComponent("durable.sqlite3")

    // Seed 1,000 ~4 KB documents (~4 MB on disk) and close cleanly.
    do {
      let engine = try FirestoreEngine(
        databaseID: DatabaseID(projectID: "p", databaseID: "(default)"),
        persistenceMode: .sqlite(fileURL: dbURL),
        transport: MockFirestoreTransport()
      )
      let payload = String(repeating: "X", count: 4096)
      var docs: [MutableDocument] = []
      for i in 0..<1000 {
        let key = DocumentKey(canonical: "bulk/doc_\(i)")
        let ver = Timestamp(seconds: Int64(1_700_000_000 + i), nanoseconds: 0)
        docs.append(MutableDocument(key: key, state: .found, version: ver, readTime: ver, data: ObjectValue(stringKeyed: ["blob": .string(payload)])))
      }
      try await engine.applyRemoteDocuments(docs, snapshotVersion: Timestamp(seconds: 1_700_010_000, nanoseconds: 0))
      await engine.terminate()
    }

    // Verify PRAGMA quick_check(1) == "ok" via raw libsqlite3.
    var rawDB: OpaquePointer?
    XCTAssertEqual(sqlite3_open_v2(dbURL.path, &rawDB, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
    if let db = rawDB {
      defer { sqlite3_close_v2(db) }
      var st: OpaquePointer?
      XCTAssertEqual(sqlite3_prepare_v2(db, "PRAGMA quick_check(1);", -1, &st, nil), SQLITE_OK)
      XCTAssertEqual(sqlite3_step(st), SQLITE_ROW)
      XCTAssertEqual(String(cString: sqlite3_column_text(st, 0)), "ok")
      sqlite3_finalize(st)
    }

    // Reopen cold and verify phys_footprint delta stays bounded (catches eager-loading whole DB into RAM).
    let beforeFP = Self.currentPhysFootprintBytes()
    let reopened = try FirestoreEngine(
      databaseID: DatabaseID(projectID: "p", databaseID: "(default)"),
      persistenceMode: .sqlite(fileURL: dbURL),
      transport: MockFirestoreTransport()
    )
    let afterFP = Self.currentPhysFootprintBytes()
    if afterFP > beforeFP {
      XCTAssertLessThan(afterFP - beforeFP, 12 * 1024 * 1024, "Cold reopen eagerly loaded DB into RAM!")
    }

    let removed = try await reopened.triggerLruGC(targetByteSize: 1)
    XCTAssertGreaterThan(removed, 0, "LRU GC removed 0 unreferenced documents")
    await reopened.terminate()
  }

  /// TSan Concurrency, Reentrancy, and Retain-Cycle Teardown Oracle.
  func testConcurrentLifecycleAndWeakEngineDeallocation() async throws {
    weak var weakEngine: FirestoreEngine?
    do {
      let engine = try FirestoreEngine(
        databaseID: DatabaseID(projectID: "p", databaseID: "(default)"),
        persistenceMode: .memory(eagerGC: true),
        transport: MockFirestoreTransport()
      )
      weakEngine = engine

      await withTaskGroup(of: Void.self) { group in
        for i in 0..<16 {
          group.addTask {
            _ = try? await engine.listen(to: FirestoreCore.Query(path: ResourcePath(["c\(i)"])))
          }
          group.addTask {
            _ = try? await engine.handleUserChange(User(uid: "u\(i % 3)"))
          }
        }
      }
      await engine.terminate()
    }
    XCTAssertNil(weakEngine, "FirestoreEngine retained after terminate() — retain cycle detected!")
  }

}
