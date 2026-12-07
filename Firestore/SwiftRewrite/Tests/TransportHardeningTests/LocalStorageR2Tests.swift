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

@testable import FirestoreCore
import Foundation
import SQLite3
import XCTest

private final class SQLTraceCollector: @unchecked Sendable {
  private let lock = NSLock()
  private var statements: [String] = []

  func append(_ sql: String) {
    lock.lock()
    statements.append(sql)
    lock.unlock()
  }

  func snapshot() -> [String] {
    lock.lock()
    defer { lock.unlock() }
    return statements
  }
}

final class LocalStorageR2Tests: XCTestCase {
  private let testDBID = DatabaseID(projectID: "r2-test-project", databaseID: "(default)")

  private func makeTempDBURL() -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "firestore-r2-\(UUID().uuidString)",
      isDirectory: true
    )
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("main.sqlite3")
  }

  func testSQLiteSchemaVersionGlobalsAndDataMigrationsPersistAcrossReopen() throws {
    let dbURL = makeTempDBURL()
    defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

    do {
      let persistence = try SQLitePersistence(fileURL: dbURL)
      XCTAssertEqual(try persistence.schemaVersion(), SQLiteSchema.currentVersion)
      XCTAssertGreaterThanOrEqual(try persistence.schemaVersion(), 1)

      let token = Data([0xDE, 0xAD, 0xBE, 0xEF])
      try persistence.setGlobal(name: "session_token", value: token)
      XCTAssertEqual(try persistence.getGlobal(name: "session_token"), token)

      XCTAssertFalse(try persistence.hasDataMigration("BUILD_OVERLAYS"))
      try persistence.recordDataMigration("BUILD_OVERLAYS")
      XCTAssertTrue(try persistence.hasDataMigration("BUILD_OVERLAYS"))
      persistence.close()
    }

    let reopened = try SQLitePersistence(fileURL: dbURL)
    defer { reopened.close() }
    XCTAssertEqual(try reopened.schemaVersion(), SQLiteSchema.currentVersion)
    XCTAssertEqual(try reopened.getGlobal(name: "session_token"), Data([0xDE, 0xAD, 0xBE, 0xEF]))
    XCTAssertTrue(try reopened.hasDataMigration("BUILD_OVERLAYS"))
  }

  func testLocalSerializerProtobufRoundTripsNFDNFCKeysIEEE754AndTargets() throws {
    let remote = FirestoreSerializer(databaseID: testDBID)
    let local = LocalSerializer(remoteSerializer: remote)

    let nfd = "cafe\u{0301}"
    let nfc = "caf\u{00E9}"
    let key = DocumentKey(path: ResourcePath(["col", "doc1"]))
    let doc = MutableDocument(
      key: key,
      state: .found,
      version: Timestamp(seconds: 123, nanoseconds: 456),
      readTime: Timestamp(seconds: 125, nanoseconds: 0),
      data: ObjectValue([
        RawUTF8Key(nfd): .string("nfd-value"),
        RawUTF8Key(nfc): .string("nfc-value"),
        RawUTF8Key("negZero"): .double(-0.0),
        RawUTF8Key("posZero"): .double(0.0),
        RawUTF8Key("nanVal"): .double(.nan),
        RawUTF8Key("vec"): .vector(VectorValue([1.5, -2.25])),
        RawUTF8Key("st"): .serverTimestamp(
          localWriteTime: Timestamp(seconds: 99, nanoseconds: 1),
          previousValue: .integer(7)
        ),
      ]),
      syncState: .hasLocalMutations
    )

    let encodedDoc = try local.encodeMaybeDocument(doc)
    let decodedDoc = try local.decodeMaybeDocument(
      encodedDoc,
      key: key,
      state: .found,
      readTime: Timestamp(seconds: 125, nanoseconds: 0)
    )
    XCTAssertEqual(decodedDoc.version, doc.version)
    XCTAssertEqual(decodedDoc.syncState, .hasLocalMutations)
    XCTAssertEqual(decodedDoc.data.fields[RawUTF8Key(nfd)], .string("nfd-value"))
    XCTAssertEqual(decodedDoc.data.fields[RawUTF8Key(nfc)], .string("nfc-value"))
    if case let .double(dNeg) = decodedDoc.data.fields[RawUTF8Key("negZero")] {
      XCTAssertEqual(dNeg.bitPattern, (-0.0 as Double).bitPattern)
    } else {
      XCTFail("Missing negZero")
    }
    if case let .double(dNaN) = decodedDoc.data.fields[RawUTF8Key("nanVal")] {
      XCTAssertTrue(dNaN.isNaN)
    } else {
      XCTFail("Missing nanVal")
    }
    XCTAssertEqual(decodedDoc.data.fields[RawUTF8Key("vec")], .vector(VectorValue([1.5, -2.25])))
    XCTAssertEqual(
      decodedDoc.data.fields[RawUTF8Key("st")],
      .serverTimestamp(
        localWriteTime: Timestamp(seconds: 99, nanoseconds: 1),
        previousValue: .integer(7)
      )
    )

    // TargetData round-trip with filters, orderBy, bounds, and lastLimboFreeSnapshotVersion
    let target = Target(
      path: ResourcePath(["items"]),
      collectionGroup: nil,
      filters: [
        .and([
          .field(FieldPath(["status"]), .equal, .string("active")),
          .field(FieldPath(["score"]), .greaterThanOrEqual, .integer(10)),
        ]),
      ],
      orderBy: [OrderBy(field: FieldPath(["score"]), direction: .descending)],
      limit: 25,
      startAt: Bound(position: [.integer(100)], inclusive: true),
      endAt: Bound(position: [.integer(10)], inclusive: false)
    )
    let td = TargetData(
      target: target,
      targetID: 4,
      sequenceNumber: 12,
      snapshotVersion: Timestamp(seconds: 200, nanoseconds: 5),
      lastLimboFreeSnapshotVersion: Timestamp(seconds: 199, nanoseconds: 9),
      resumeToken: Data([0x01, 0x02, 0x03])
    )
    let decodedTD = try local.decodeTargetData(local.encodeTargetData(td))
    XCTAssertEqual(decodedTD, td)

    // BundledQuery round-trip
    let bq = BundledQuery(target: target, limitType: .last)
    let decodedBQ = try local.decodeBundledQuery(local.encodeBundledQuery(bq))
    XCTAssertEqual(decodedBQ, bq)

    // FieldIndex round-trip
    let idx = FieldIndex(
      indexID: 7,
      collectionGroup: "items",
      segments: [
        FieldIndexSegment(fieldPath: FieldPath(["tags"]), kind: .contains),
        FieldIndexSegment(fieldPath: FieldPath(["score"]), kind: .descending),
      ]
    )
    let decodedIdx = try local.decodeFieldIndex(local.encodeFieldIndex(idx), indexID: 7)
    XCTAssertEqual(decodedIdx, idx)
  }

  func testBatchedSQLiteLookupsAndExplainQueryPlanHaveZeroFullScans() throws {
    let dbURL = makeTempDBURL()
    defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

    let persistence = try SQLitePersistence(fileURL: dbURL)
    defer { persistence.close() }
    let localStore = LocalStore(
      persistence: persistence,
      initialUser: .unauthenticated,
      databaseID: testDBID
    )

    // Seed 650 documents so `getAll` spans 2 chunks of 500 (ceil(650/500) = 2).
    var docs: [MutableDocument] = []
    docs.reserveCapacity(650)
    for i in 0 ..< 650 {
      let key = DocumentKey(path: ResourcePath(["batchCol", String(format: "doc-%04d", i)]))
      docs.append(
        MutableDocument(
          key: key,
          state: .found,
          version: Timestamp(seconds: 10, nanoseconds: 0),
          readTime: Timestamp(seconds: 10, nanoseconds: 0),
          data: ObjectValue(["i": .integer(Int64(i))])
        )
      )
    }
    _ = try localStore.applyRemoteDocuments(
      docs,
      snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
    )

    // Trace SQL while reading all 650 keys via localDocuments / applyRemoteDocuments.
    let collector = SQLTraceCollector()
    persistence.installSQLTrace { sql in
      collector.append(sql)
    }
    // Re-applying 650 same-version docs calls `remoteDocumentCache.getAll(650 keys)` once.
    _ = try localStore.applyRemoteDocuments(
      docs,
      snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
    )
    persistence.installSQLTrace(nil)
    let tracedSQL = collector.snapshot()

    let remoteSelects = tracedSQL
      .filter { $0.contains("FROM remote_documents") && $0.contains("WHERE path IN") }
    XCTAssertEqual(
      remoteSelects.count,
      2,
      "650 keys must execute ceil(650/500) = 2 batched SELECT statements, got \(remoteSelects.count)"
    )

    // Verify EXPLAIN QUERY PLAN for both batched IN lookup and delta read_time query uses indexes
    // (0 SCAN, 0 TEMP B-TREE).
    let planIn = try explainQueryPlan(
      persistence: persistence,
      sql: "SELECT path, document_type, read_time_seconds, read_time_nanos, contents FROM remote_documents WHERE path IN ('a', 'b', 'c');"
    )
    XCTAssertFalse(planIn.contains("SCAN "), "Batched IN query must not full-table SCAN: \(planIn)")
    XCTAssertFalse(
      planIn.contains("USE TEMP B-TREE"),
      "Batched IN query must not use temp B-tree: \(planIn)"
    )

    let planDelta = try explainQueryPlan(
      persistence: persistence,
      sql: """
      SELECT path, document_type, read_time_seconds, read_time_nanos, contents
      FROM remote_documents
      WHERE collection_path = 'x'
        AND (read_time_seconds > 10 OR (read_time_seconds = 10 AND read_time_nanos > 0));
      """
    )
    XCTAssertFalse(
      planDelta.contains("SCAN "),
      "Delta read_time query must not full-table SCAN: \(planDelta)"
    )
    XCTAssertFalse(
      planDelta.contains("USE TEMP B-TREE"),
      "Delta read_time query must not use temp B-tree: \(planDelta)"
    )
  }

  func testQueryEngineUsesIncrementalRemoteKeysAndFallsBackOnNeedsRefill() throws {
    let dbURL = makeTempDBURL()
    defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

    let persistence = try SQLitePersistence(fileURL: dbURL)
    defer { persistence.close() }
    let localStore = LocalStore(
      persistence: persistence,
      initialUser: .unauthenticated,
      databaseID: testDBID
    )

    // Seed 20 documents at readTime = 10s, with rank 0..19.
    var initialDocs: [MutableDocument] = []
    for i in 0 ..< 20 {
      let key = DocumentKey(path: ResourcePath(["scores", String(format: "d%02d", i)]))
      initialDocs.append(
        MutableDocument(
          key: key,
          state: .found,
          version: Timestamp(seconds: 10, nanoseconds: 0),
          readTime: Timestamp(seconds: 10, nanoseconds: 0),
          data: ObjectValue(["rank": .integer(Int64(i))])
        )
      )
    }
    _ = try localStore.applyRemoteDocuments(
      initialDocs,
      snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
    )

    // Register a synced target with `lastLimboFreeSnapshotVersion = 10s` and remote keys for top 2.
    let query = Query(
      path: ResourcePath(["scores"]),
      orderBy: [OrderBy(field: FieldPath(["rank"]), direction: .ascending)],
      limit: 2,
      limitType: .first
    )
    let k0 = DocumentKey(path: ResourcePath(["scores", "d00"]))
    let k1 = DocumentKey(path: ResourcePath(["scores", "d01"]))
    try localStore.backend.runTransaction("seedSyncedTarget") {
      let targetID = try localStore.backend.targetCache.allocateTargetID()
      let seq = try localStore.backend.targetCache.nextSequenceNumber()
      let syncedTarget = TargetData(
        target: query.toTarget(),
        targetID: targetID,
        sequenceNumber: seq,
        snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0),
        lastLimboFreeSnapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
      )
      try localStore.backend.targetCache.addTargetData(syncedTarget)
      try localStore.backend.targetCache.addMatchingKeys([k0, k1], forTargetID: targetID)
    }

    // Execute query with SQL tracing: must use incremental `WHERE path IN` + `read_time_seconds >`
    // delta, NOT full scan.
    let collector = SQLTraceCollector()
    persistence.installSQLTrace { sql in
      collector.append(sql)
    }
    let incrementalResults = try localStore.executeQuery(query)
    persistence.installSQLTrace(nil)
    let tracedSQL = collector.snapshot()

    XCTAssertEqual(incrementalResults.map(\.key), [k0, k1])
    XCTAssertTrue(
      tracedSQL.contains(where: { $0.contains("WHERE path IN") }),
      "Expected incremental remote-key batched lookup, SQL was: \(tracedSQL)"
    )
    XCTAssertTrue(
      tracedSQL
        .contains(where: { $0.contains("read_time_seconds") && $0.contains("read_time_nanos") }),
      "Expected delta sinceReadTime query, SQL was: \(tracedSQL)"
    )
    XCTAssertFalse(
      tracedSQL.contains(where: { $0.contains("document_type = 1") }),
      "Incremental QueryEngine must skip full collection scan when limbo-free version is valid"
    )

    // Now locally mutate `d01` (at the limit edge) so its rank jumps to 100 -> `needsRefill` MUST
    // fall back to full scan
    // and return [d00, d02]!
    _ = try localStore.writeLocally(
      [
        .patch(
          key: k1,
          data: ObjectValue(["rank": .integer(100)]),
          mask: [FieldPath(["rank"])],
          precondition: .none,
          transforms: []
        ),
      ],
      writeTime: Timestamp(seconds: 15, nanoseconds: 0)
    )

    let refilledResults = try localStore.executeQuery(query)
    let k2 = DocumentKey(path: ResourcePath(["scores", "d02"]))
    XCTAssertEqual(refilledResults.map(\.key), [k0, k2])
  }

  func testOverlayTrackingAcrossUpsertOverwriteAckRejectUserSwitchAndReopen() throws {
    let dbURL = makeTempDBURL()
    defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

    let keyA = DocumentKey(path: ResourcePath(["items", "a"]))
    let query = Query(path: ResourcePath(["items"]))

    do {
      let persistence = try SQLitePersistence(fileURL: dbURL)
      defer { persistence.close() }
      let store = LocalStore(
        persistence: persistence,
        initialUser: User(uid: "alice"),
        databaseID: testDBID
      )

      // 1. Empty store: reading should execute zero document_overlays queries after initial probe.
      _ = try store.executeQuery(query)
      let probeCollector = SQLTraceCollector()
      persistence.installSQLTrace { probeCollector.append($0) }
      _ = try store.executeQuery(query)
      persistence.installSQLTrace(nil)
      XCTAssertFalse(
        probeCollector.snapshot().contains(where: { $0.contains("document_overlays") }),
        "Expected O(1) overlay short-circuit when no overlays exist"
      )

      // 2. Write two overlapping batches to the same key for alice.
      let b1 = try store.writeLocally(
        [.set(
          key: keyA,
          data: ObjectValue(["v": .integer(1)]),
          precondition: .none,
          transforms: []
        )],
        writeTime: Timestamp(seconds: 10, nanoseconds: 0)
      )
      let b2 = try store.writeLocally(
        [.set(
          key: keyA,
          data: ObjectValue(["v": .integer(2)]),
          precondition: .none,
          transforms: []
        )],
        writeTime: Timestamp(seconds: 11, nanoseconds: 0)
      )
      XCTAssertEqual(
        try store.executeQuery(query).first?.data.value(for: FieldPath(["v"])),
        .integer(2)
      )

      // 3. Switch to bob: bob has no overlays and must not see alice's overlay.
      try store.handleUserChange(User(uid: "bob"))
      XCTAssertTrue(try store.executeQuery(query).isEmpty)

      // 4. Switch back to alice, ack b1 (b2 overlay still active!).
      try store.handleUserChange(User(uid: "alice"))
      try store.acknowledgeBatch(batchID: b1, commitVersion: Timestamp(seconds: 20, nanoseconds: 0))
      XCTAssertEqual(
        try store.executeQuery(query).first?.data.value(for: FieldPath(["v"])),
        .integer(2)
      )

      // 5. Reject b2 -> overlay removed, remote doc v=1 remains, and O(1) short-circuit resumes.
      try store.rejectBatch(batchID: b2)
      XCTAssertEqual(
        try store.executeQuery(query).first?.data.value(for: FieldPath(["v"])),
        .integer(1)
      )

      // 6. Write b3 and leave unacked across DB close & reopen.
      _ = try store.writeLocally(
        [.set(
          key: keyA,
          data: ObjectValue(["v": .integer(3)]),
          precondition: .none,
          transforms: []
        )],
        writeTime: Timestamp(seconds: 30, nanoseconds: 0)
      )
    }

    // 7. Reopen DB: must detect persisted overlay for alice and return v=3.
    let reopened = try SQLitePersistence(fileURL: dbURL)
    defer { reopened.close() }
    let reopenedStore = LocalStore(
      persistence: reopened,
      initialUser: User(uid: "alice"),
      databaseID: testDBID
    )
    XCTAssertEqual(
      try reopenedStore.executeQuery(query).first?.data.value(for: FieldPath(["v"])),
      .integer(3)
    )
  }

  private func explainQueryPlan(persistence: SQLitePersistence, sql: String) throws -> String {
    let details = try persistence.explainQueryPlan(sql)
    XCTAssertFalse(details.isEmpty, "EXPLAIN QUERY PLAN returned no rows for: \(sql)")
    return details.joined(separator: "\n")
  }
}
