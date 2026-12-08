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

@testable import FirebaseFirestore
@testable import FirestoreCore
import FirestoreTestSupport
@testable import FirestoreTransport
import Foundation
import SQLite3
import XCTest

// MARK: - Local Audit Helpers

private enum LocalAuditError: Error, Sendable {
  case injectedRollback
  case injectedStepFailure
}

/// Thread-safe SQL statement collector for `SQLitePersistence.installSQLTrace`.
// SAFETY: All reads and writes to `statements` are serialized under `lock`.
private final class AuditSQLTraceCollector: @unchecked Sendable {
  private let lock = NSLock()
  private var statements: [String] = []

  func record(_ sql: String) {
    lock.lock()
    statements.append(sql.trimmingCharacters(in: .whitespacesAndNewlines))
    lock.unlock()
  }

  func snapshot() -> [String] {
    lock.lock()
    defer { lock.unlock() }
    return statements
  }

  func clear() {
    lock.lock()
    statements.removeAll()
    lock.unlock()
  }
}

/// Deterministic transport that pauses inside `BidiStream.cancel()` so tests can observe
/// concurrent `clearPersistence()` calls while `Firestore.terminate()` has not yet closed SQLite.
private actor CancelGateTransport: FirestoreTransport {
  private actor GateState {
    private var enteredCancel = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterCancelAndWait() async {
      enteredCancel = true
      let waiters = entryWaiters
      entryWaiters.removeAll()
      for w in waiters {
        w.resume()
      }
      if released { return }
      await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        if released {
          cont.resume()
        } else {
          releaseWaiters.append(cont)
        }
      }
    }

    func waitForCancelEntry() async {
      if enteredCancel || released { return }
      await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        if enteredCancel || released {
          cont.resume()
        } else {
          entryWaiters.append(cont)
        }
      }
    }

    func release() {
      released = true
      let entries = entryWaiters
      entryWaiters.removeAll()
      for w in entries {
        w.resume()
      }
      let releases = releaseWaiters
      releaseWaiters.removeAll()
      for w in releases {
        w.resume()
      }
    }
  }

  // SAFETY: `continuation` and `gate` are thread-safe/actor-isolated references.
  private final class GatedBidiStream: TransportBidiStream, @unchecked Sendable {
    let incoming: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let gate: GateState

    init(gate: GateState) {
      self.gate = gate
      let (stream, cont) = AsyncStream<TransportEvent>.makeStream()
      incoming = stream
      continuation = cont
    }

    func send(_ payload: Data) async throws {}
    func halfClose() async {}

    func cancel() async {
      await gate.enterCancelAndWait()
      continuation.finish()
    }
  }

  nonisolated let requiresWriteStreamHandshakeAck = false
  nonisolated let supportsAutoReconnect = false

  private let gate = GateState()

  func waitForCancelEntry() async {
    await gate.waitForCancelEntry()
  }

  func release() async {
    await gate.release()
  }

  func openBidiStream(path: String,
                      metadata: GRPCMetadata) async throws -> any TransportBidiStream {
    GatedBidiStream(gate: gate)
  }

  func openServerStream(path: String,
                        request: Data,
                        metadata: GRPCMetadata) async throws -> any TransportServerStream {
    throw TransportError.unimplemented("CancelGateTransport.openServerStream unused")
  }

  func unaryCall(path: String,
                 request: Data,
                 metadata: GRPCMetadata) async throws -> (
    response: Data,
    headers: GRPCMetadata,
    trailers: GRPCMetadata
  ) {
    throw TransportError.unimplemented("CancelGateTransport.unaryCall unused")
  }

  func shutdown() async {
    await gate.release()
  }
}

/// Actor-isolated inspection helpers for `FirestoreClient` under Swift 6 strict concurrency.
private extension FirestoreClient {
  func auditContainsInt64InObjectGraph(_ target: Int64) -> Bool {
    var visited: Set<ObjectIdentifier> = []
    func search(_ value: Any, depth: Int) -> Bool {
      if depth > 6 { return false }
      if let v = value as? Int64, v == target { return true }
      if let v = value as? Int, Int64(v) == target { return true }
      if let v = value as? UInt64, target >= 0, v == UInt64(target) { return true }
      let mirror = Mirror(reflecting: value)
      if mirror.displayStyle == .class {
        let oid = ObjectIdentifier(value as AnyObject)
        if !visited.insert(oid).inserted { return false }
      }
      for child in mirror.children {
        if search(child.value, depth: depth + 1) { return true }
      }
      return false
    }
    return search(self, depth: 0)
  }

  func auditLastStreamToken() throws -> Data {
    try localStore.mutationQueue.lastStreamToken()
  }

  func auditHighestAcknowledgedBatchID() throws -> Int32 {
    try localStore.mutationQueue.highestAcknowledgedBatchID()
  }

  func auditExecuteSQL(_ sql: String) throws {
    try localStore.persistence?.execute(sql)
  }

  func auditIsSQLiteOpen() -> Bool {
    localStore.persistence?.rawDB != nil
  }

  func auditTargetID(for target: Target) -> Int32? {
    syncEngine.activeTargetDataByID.values.first(where: { $0.target == target })?.targetID
  }

  func auditActiveTargetSnapshotVersion(for target: Target) -> SnapshotVersion? {
    syncEngine.activeTargetDataByID.values.first(where: { $0.target == target })?.snapshotVersion
  }

  func auditActiveTargetLastLimboFreeVersion(for target: Target) -> SnapshotVersion? {
    syncEngine.activeTargetDataByID.values.first(where: { $0.target == target })?
      .lastLimboFreeSnapshotVersion
  }

  func auditPersistedTargetLastLimboFreeVersion(for target: Target) throws -> SnapshotVersion? {
    try localStore.backend.targetCache.targetData(for: target)?.lastLimboFreeSnapshotVersion
  }

  func auditInsertRemoteDocumentDirectly(_ doc: MutableDocument, readTime: SnapshotVersion) throws {
    try localStore.backend.remoteDocumentCache.add(doc, readTime: readTime)
  }
}

// MARK: - Permanent Local & SQLite Persistence Audit Regression Suite

final class LocalAndSQLiteAuditTests: XCTestCase {
  private let testDatabaseID = DatabaseID(projectID: "audit-project", databaseID: "(default)")

  private func makeTempDir(prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func makeSQLiteLocalStore(fileURL: URL? = nil,
                                    user: User = User(uid: "userA")) throws
    -> (store: LocalStore, sqlite: SQLitePersistence) {
    let sqlite = try SQLitePersistence(fileURL: fileURL)
    let store = LocalStore(persistence: sqlite, initialUser: user, databaseID: testDatabaseID)
    return (store, sqlite)
  }

  private func makeFoundDoc(_ canonicalPath: String,
                            fields: [String: FirestoreValue],
                            versionSeconds: Int64,
                            readTimeSeconds: Int64? = nil,
                            syncState: MutableDocument
                              .DocumentSyncState = .synced) -> MutableDocument {
    let ver = FirestoreCore.Timestamp(seconds: versionSeconds, nanoseconds: 0)
    let rt = FirestoreCore.Timestamp(seconds: readTimeSeconds ?? versionSeconds, nanoseconds: 0)
    return MutableDocument(
      key: DocumentKey(canonical: canonicalPath),
      state: .found,
      version: ver,
      readTime: rt,
      data: ObjectValue(stringKeyed: fields),
      syncState: syncState
    )
  }

  private static func encodeWatchTargetChange(type: WatchTargetChangeType,
                                              targetIDs: [Int32] = [],
                                              resumeToken: Data = Data(),
                                              readTime: SnapshotVersion = .zero,
                                              serializer: FirestoreSerializer) -> Data {
    var outer = ProtobufWriter()
    outer.writeMessage(fieldNumber: 2) { tc in
      tc.writeEnum(fieldNumber: 1, rawValue: type.rawValue)
      for tid in targetIDs {
        tc.writeInt32(fieldNumber: 2, value: tid)
      }
      if !resumeToken.isEmpty {
        tc.writeBytes(fieldNumber: 4, value: resumeToken)
      }
      if readTime != .zero {
        tc.writeMessage(fieldNumber: 6) { ts in
          serializer.writeTimestamp(readTime, to: &ts)
        }
      }
    }
    return outer.data
  }

  private static func encodeWatchDocumentChange(key: DocumentKey,
                                                fields: [String: FirestoreValue],
                                                updateTime: SnapshotVersion,
                                                targetIDs: [Int32],
                                                serializer: FirestoreSerializer) throws -> Data {
    var outer = ProtobufWriter()
    try outer.writeMessage(fieldNumber: 3) { dc in
      try dc.writeMessage(fieldNumber: 1) { docW in
        try serializer.writeDocument(key: key, data: ObjectValue(stringKeyed: fields), to: &docW)
        docW.writeMessage(fieldNumber: 4) { tsW in
          serializer.writeTimestamp(updateTime, to: &tsW)
        }
      }
      for tid in targetIDs {
        dc.writeInt32(fieldNumber: 5, value: tid)
      }
    }
    return outer.data
  }

  // MARK: - P0-14: Composite Index Readiness, User Switch, and Partial Index Merging

  func testP0_14_unbackfilledCompositeIndexReturnsAllMatchingDocuments() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    var docs: [MutableDocument] = []
    for i in 1 ... 10 {
      docs.append(
        makeFoundDoc(
          "items/doc_\(i)",
          fields: ["cat": .string("books"), "score": .integer(Int64(i * 10))],
          versionSeconds: 100 + Int64(i)
        )
      )
    }
    try store.applyRemoteDocuments(
      docs,
      snapshotVersion: FirestoreCore.Timestamp(seconds: 200, nanoseconds: 0)
    )

    // Add a composite index without running backfillIndexes().
    try store.addCompositeIndex(
      FieldIndex(
        collectionGroup: "items",
        segments: [
          FieldIndexSegment(fieldPath: FirestoreCore.FieldPath(["cat"]), kind: .ascending),
          FieldIndexSegment(fieldPath: FirestoreCore.FieldPath(["score"]), kind: .descending),
        ]
      )
    )

    let query = FirestoreCore.Query(
      path: ResourcePath(["items"]),
      filters: [.field(FirestoreCore.FieldPath(["cat"]), .equal, .string("books"))],
      orderBy: [OrderBy(field: FirestoreCore.FieldPath(["score"]), direction: .descending)]
    )
    let results = try store.executeQuery(query)
    XCTAssertEqual(
      results.count,
      10,
      "Querying an unbackfilled composite index must fall back or delta-fill and return all 10 matching documents"
    )
    XCTAssertEqual(results.first?.key, DocumentKey(canonical: "items/doc_10"))
    XCTAssertEqual(results.last?.key, DocumentKey(canonical: "items/doc_1"))
  }

  func testP0_14_postUserChangeCompositeIndexReturnsAllMatchingDocuments() throws {
    let (store, sqlite) = try makeSQLiteLocalStore(user: User(uid: "userA"))
    defer { sqlite.close() }

    var docs: [MutableDocument] = []
    for i in 1 ... 5 {
      docs.append(
        makeFoundDoc(
          "items/doc_\(i)",
          fields: ["cat": .string("books"), "score": .integer(Int64(i))],
          versionSeconds: 100 + Int64(i)
        )
      )
    }
    try store.applyRemoteDocuments(
      docs,
      snapshotVersion: FirestoreCore.Timestamp(seconds: 200, nanoseconds: 0)
    )
    try store.addCompositeIndex(
      FieldIndex(
        collectionGroup: "items",
        segments: [
          FieldIndexSegment(fieldPath: FirestoreCore.FieldPath(["cat"]), kind: .ascending),
          FieldIndexSegment(fieldPath: FirestoreCore.FieldPath(["score"]), kind: .descending),
        ]
      )
    )
    _ = try store.backfillIndexes()

    let query = FirestoreCore.Query(
      path: ResourcePath(["items"]),
      filters: [.field(FirestoreCore.FieldPath(["cat"]), .equal, .string("books"))],
      orderBy: [OrderBy(field: FirestoreCore.FieldPath(["score"]), direction: .descending)]
    )
    XCTAssertEqual(try store.executeQuery(query).count, 5)

    // Switch to userB, who has no index_entries rows yet, and verify cached remote docs remain
    // visible.
    try store.handleUserChange(User(uid: "userB"))
    let resultsBeforeLocalWrite = try store.executeQuery(query)
    XCTAssertEqual(
      resultsBeforeLocalWrite.count,
      5,
      "Switching to userB must not hide cached remote documents behind an unbackfilled per-user index"
    )

    // Add a local overlay for userB and verify both the overlay and remote documents are returned.
    _ = try store.writeLocally(
      [
        .set(
          key: DocumentKey(canonical: "items/local_b"),
          data: ObjectValue(stringKeyed: ["cat": .string("books"), "score": .integer(100)]),
          precondition: .none,
          transforms: []
        ),
      ],
      writeTime: FirestoreCore.Timestamp(seconds: 210, nanoseconds: 0)
    )
    let resultsWithOverlay = try store.executeQuery(query)
    XCTAssertEqual(resultsWithOverlay.count, 6)
    XCTAssertEqual(resultsWithOverlay.first?.key, DocumentKey(canonical: "items/local_b"))
  }

  func testP0_14_partialCompositeIndexMergesNewerRemoteDocuments() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    let t1 = FirestoreCore.Timestamp(seconds: 100, nanoseconds: 0)
    var initialDocs: [MutableDocument] = []
    for i in 1 ... 5 {
      initialDocs.append(
        makeFoundDoc(
          "items/doc_\(i)",
          fields: ["cat": .string("books"), "score": .integer(Int64(i))],
          versionSeconds: 100,
          readTimeSeconds: 100
        )
      )
    }
    try store.applyRemoteDocuments(initialDocs, snapshotVersion: t1)
    try store.addCompositeIndex(
      FieldIndex(
        collectionGroup: "items",
        segments: [
          FieldIndexSegment(fieldPath: FirestoreCore.FieldPath(["cat"]), kind: .ascending),
          FieldIndexSegment(fieldPath: FirestoreCore.FieldPath(["score"]), kind: .descending),
        ]
      )
    )
    _ = try store.backfillIndexes()

    // Insert a newer remote document at T2 > T1 directly into remote_documents bypassing index
    // backfill.
    let t2 = FirestoreCore.Timestamp(seconds: 200, nanoseconds: 0)
    let newerDoc = makeFoundDoc(
      "items/doc_t2",
      fields: ["cat": .string("books"), "score": .integer(99)],
      versionSeconds: 200,
      readTimeSeconds: 200
    )
    try store.backend.remoteDocumentCache.add(newerDoc, readTime: t2)

    let query = FirestoreCore.Query(
      path: ResourcePath(["items"]),
      filters: [.field(FirestoreCore.FieldPath(["cat"]), .equal, .string("books"))],
      orderBy: [OrderBy(field: FirestoreCore.FieldPath(["score"]), direction: .descending)]
    )
    let results = try store.executeQuery(query)
    XCTAssertEqual(
      results.count,
      6,
      "Partial composite index must merge documents written after the backfilled index offset"
    )
    XCTAssertTrue(results.contains(where: { $0.key == newerDoc.key }))
  }

  // MARK: - P0-16: Target Canonical ID Precision, NFD/NFC, and SQLiteTargetCache Collisions

  func testP0_16_doubleAndGeoPointPrecisionQueriesProduceDistinctCanonicalAndTargetIDs() throws {
    let dbURL = makeAuditTempSQLiteURL(prefix: "p0-16-precision")
    defer {
      for suffix in ["", "-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
      }
    }

    let sqlite = try SQLitePersistence(fileURL: dbURL)
    defer { sqlite.close() }
    let localSer =
      LocalSerializer(remoteSerializer: FirestoreSerializer(databaseID: testDatabaseID))
    let cache = SQLiteTargetCache(sqlite: sqlite, localSerializer: localSer)

    // Double precision beyond %g's 6 significant digits.
    let tDouble1 = FirestoreCore.Query(
      path: ResourcePath(["items"]),
      filters: [.field(FirestoreCore.FieldPath(["x"]), .equal, .double(1.0000001))]
    ).toTarget()
    let tDouble2 = FirestoreCore.Query(
      path: ResourcePath(["items"]),
      filters: [.field(FirestoreCore.FieldPath(["x"]), .equal, .double(1.0000002))]
    ).toTarget()
    XCTAssertNotEqual(
      tDouble1.canonicalID,
      tDouble2.canonicalID,
      "Distinct double filter values 1.0000001 and 1.0000002 must produce distinct canonical IDs"
    )

    let dID1 = try cache.allocateTargetID()
    try cache.addTargetData(TargetData(target: tDouble1, targetID: dID1, sequenceNumber: 1))
    XCTAssertNil(
      try cache.targetData(for: tDouble2),
      "Target for x == 1.0000002 must not resolve to target for x == 1.0000001"
    )
    let dID2 = try cache.allocateTargetID()
    try cache.addTargetData(TargetData(target: tDouble2, targetID: dID2, sequenceNumber: 2))
    XCTAssertNotEqual(dID1, dID2)
    XCTAssertEqual(try cache.targetData(for: tDouble1)?.targetID, dID1)
    XCTAssertEqual(try cache.targetData(for: tDouble2)?.targetID, dID2)

    // GeoPoint coordinates differing past %g's 6 significant digits.
    let tGeo1 = FirestoreCore.Query(
      path: ResourcePath(["places"]),
      filters: [
        .field(
          FirestoreCore.FieldPath(["loc"]),
          .equal,
          .geoPoint(FirestoreCore.GeoPoint(latitude: 37.1234561, longitude: -122.1234561))
        ),
      ]
    ).toTarget()
    let tGeo2 = FirestoreCore.Query(
      path: ResourcePath(["places"]),
      filters: [
        .field(
          FirestoreCore.FieldPath(["loc"]),
          .equal,
          .geoPoint(FirestoreCore.GeoPoint(latitude: 37.1234562, longitude: -122.1234561))
        ),
      ]
    ).toTarget()
    XCTAssertNotEqual(
      tGeo1.canonicalID,
      tGeo2.canonicalID,
      "Distinct GeoPoint coordinates must produce distinct canonical IDs"
    )

    let gID1 = try cache.allocateTargetID()
    try cache.addTargetData(TargetData(target: tGeo1, targetID: gID1, sequenceNumber: 3))
    XCTAssertNil(try cache.targetData(for: tGeo2))
  }

  func testP0_16_nfdAndNfcTargetsDoNotCollideInMemoryOrSQLiteTargetCache() throws {
    let nfd = "cafe\u{0301}"
    let nfc = "caf\u{00E9}"
    let tNFD = FirestoreCore.Query(
      path: ResourcePath(["items"]),
      filters: [.field(FirestoreCore.FieldPath(["name"]), .equal, .string(nfd))]
    ).toTarget()
    let tNFC = FirestoreCore.Query(
      path: ResourcePath(["items"]),
      filters: [.field(FirestoreCore.FieldPath(["name"]), .equal, .string(nfc))]
    ).toTarget()
    XCTAssertNotEqual(tNFD, tNFC)

    // MemoryTargetCache
    let memCache = MemoryTargetCache()
    let memID1 = try memCache.allocateTargetID()
    try memCache.addTargetData(TargetData(target: tNFD, targetID: memID1, sequenceNumber: 1))
    XCTAssertNil(
      try memCache.targetData(for: tNFC),
      "MemoryTargetCache must not collapse NFD and NFC targets"
    )
    let memID2 = try memCache.allocateTargetID()
    try memCache.addTargetData(TargetData(target: tNFC, targetID: memID2, sequenceNumber: 2))
    XCTAssertEqual(try memCache.targetData(for: tNFD)?.targetID, memID1)
    XCTAssertEqual(try memCache.targetData(for: tNFC)?.targetID, memID2)

    // SQLiteTargetCache (both warm in-memory lookup and cold disk lookup)
    let dbURL = makeAuditTempSQLiteURL(prefix: "p0-16-nfd")
    defer {
      for suffix in ["", "-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
      }
    }
    let localSer =
      LocalSerializer(remoteSerializer: FirestoreSerializer(databaseID: testDatabaseID))

    var sqlID1: Int32 = 0
    var sqlID2: Int32 = 0
    do {
      let sqlite = try SQLitePersistence(fileURL: dbURL)
      defer { sqlite.close() }
      let sqlCache = SQLiteTargetCache(sqlite: sqlite, localSerializer: localSer)
      sqlID1 = try sqlCache.allocateTargetID()
      try sqlCache.addTargetData(TargetData(target: tNFD, targetID: sqlID1, sequenceNumber: 1))
      XCTAssertNil(
        try sqlCache.targetData(for: tNFC),
        "SQLiteTargetCache must not collapse NFD and NFC targets in memory"
      )
      sqlID2 = try sqlCache.allocateTargetID()
      try sqlCache.addTargetData(TargetData(target: tNFC, targetID: sqlID2, sequenceNumber: 2))
      XCTAssertEqual(try sqlCache.targetData(for: tNFD)?.targetID, sqlID1)
      XCTAssertEqual(try sqlCache.targetData(for: tNFC)?.targetID, sqlID2)
    }

    do {
      let reopened = try SQLitePersistence(fileURL: dbURL)
      defer { reopened.close() }
      let coldCache = SQLiteTargetCache(sqlite: reopened, localSerializer: localSer)
      XCTAssertEqual(try coldCache.targetData(for: tNFD)?.targetID, sqlID1)
      XCTAssertEqual(try coldCache.targetData(for: tNFC)?.targetID, sqlID2)
    }
  }

  func testP0_16_sqliteTargetCacheResolvesCanonicalIDCollisionsByExactTargetEquality() throws {
    // `.integer(1)` and `.string("1")` produce the same canonicalID string
    // `"items|f:code==1|ob:__name__asc"`.
    let tInt = FirestoreCore.Query(
      path: ResourcePath(["items"]),
      filters: [.field(FirestoreCore.FieldPath(["code"]), .equal, .integer(1))]
    ).toTarget()
    let tStr = FirestoreCore.Query(
      path: ResourcePath(["items"]),
      filters: [.field(FirestoreCore.FieldPath(["code"]), .equal, .string("1"))]
    ).toTarget()
    XCTAssertNotEqual(tInt, tStr)

    let dbURL = makeAuditTempSQLiteURL(prefix: "p0-16-collision")
    defer {
      for suffix in ["", "-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
      }
    }
    let localSer =
      LocalSerializer(remoteSerializer: FirestoreSerializer(databaseID: testDatabaseID))

    do {
      let sqlite = try SQLitePersistence(fileURL: dbURL)
      defer { sqlite.close() }
      let cache = SQLiteTargetCache(sqlite: sqlite, localSerializer: localSer)
      try cache.addTargetData(
        TargetData(target: tInt, targetID: 2, sequenceNumber: 1, resumeToken: Data([0xAA]))
      )
      XCTAssertNil(
        try cache.targetData(for: tStr),
        "SQLiteTargetCache must verify exact Target equality when canonical_id collides"
      )
      try cache.addTargetData(
        TargetData(target: tStr, targetID: 4, sequenceNumber: 2, resumeToken: Data([0xBB]))
      )
      XCTAssertEqual(try cache.targetData(for: tInt)?.targetID, 2)
      XCTAssertEqual(try cache.targetData(for: tStr)?.targetID, 4)
    }

    // Reopen cold so lookup must query SQLite rather than any warm dictionary.
    do {
      let reopened = try SQLitePersistence(fileURL: dbURL)
      defer { reopened.close() }
      let coldCache = SQLiteTargetCache(sqlite: reopened, localSerializer: localSer)
      let foundInt = try coldCache.targetData(for: tInt)
      let foundStr = try coldCache.targetData(for: tStr)
      XCTAssertEqual(foundInt?.targetID, 2)
      XCTAssertEqual(foundInt?.resumeToken, Data([0xAA]))
      XCTAssertEqual(foundStr?.targetID, 4)
      XCTAssertEqual(foundStr?.resumeToken, Data([0xBB]))
    }
  }

  // MARK: - P0-17: Stale Overlay Cleanup in LocalDocumentsView.recalculateAndSaveOverlays

  func testP0_17_recalculateOverlaysDeletesStaleOverlayAfterBatchRejection() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    let key = DocumentKey(canonical: "c/d1")
    // Batch 1 creates c/d1 locally (absent remotely); Batch 2 patches c/d1 with precondition
    // exists(true).
    let b1 = try store.writeLocally(
      [
        .set(
          key: key,
          data: ObjectValue(stringKeyed: ["a": .integer(1)]),
          precondition: .none,
          transforms: []
        ),
      ],
      writeTime: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0)
    )
    _ = try store.writeLocally(
      [
        .patch(
          key: key,
          data: ObjectValue(stringKeyed: ["b": .integer(2)]),
          mask: [FirestoreCore.FieldPath(["b"])],
          precondition: .exists(true),
          transforms: []
        ),
      ],
      writeTime: FirestoreCore.Timestamp(seconds: 11, nanoseconds: 0)
    )

    // Rejecting Batch 1 leaves only Batch 2 (whose exists(true) precondition fails on the absent
    // remote doc),
    // so the collapsed overlay recalculates to nil and must be removed from document_overlays.
    try store.rejectBatch(batchID: b1)

    XCTAssertNil(
      try store.overlayCache.getOverlay(for: key),
      "Stale overlay must be deleted when recalculateAndSaveOverlays computes nil"
    )
    XCTAssertEqual(
      try sqlite.querySingleString("SELECT COUNT(*) FROM document_overlays;"),
      "0",
      "document_overlays row must be deleted from SQLite"
    )
    let localDoc = try store.localDocuments.getDocument(key)
    XCTAssertFalse(
      localDoc.isFoundDocument,
      "Reading c/d1 locally must not retain rejected fields from a stale overlay"
    )
  }

  func testP0_17_recalculateOverlaysDeletesStaleOverlayAfterRemoteDeletionNoResurrection() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    let key = DocumentKey(canonical: "c/d1")
    try store.applyRemoteDocuments(
      [makeFoundDoc("c/d1", fields: ["a": .integer(1)], versionSeconds: 10)],
      snapshotVersion: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0)
    )

    // Queue a patch requiring the document to exist.
    _ = try store.writeLocally(
      [
        .patch(
          key: key,
          data: ObjectValue(stringKeyed: ["b": .integer(2)]),
          mask: [FirestoreCore.FieldPath(["b"])],
          precondition: .exists(true),
          transforms: []
        ),
      ],
      writeTime: FirestoreCore.Timestamp(seconds: 15, nanoseconds: 0)
    )

    // Deliver a remote deletion before the patch is acknowledged.
    let v2 = FirestoreCore.Timestamp(seconds: 20, nanoseconds: 0)
    try store.applyRemoteDocuments(
      [MutableDocument(key: key, state: .noDocument, version: v2, readTime: v2)],
      snapshotVersion: v2
    )

    XCTAssertNil(
      try store.overlayCache.getOverlay(for: key),
      "Stale patch overlay must be removed once the remote document is deleted"
    )
    XCTAssertEqual(try sqlite.querySingleString("SELECT COUNT(*) FROM document_overlays;"), "0")

    let localDoc = try store.localDocuments.getDocument(key)
    XCTAssertFalse(
      localDoc.isFoundDocument,
      "Local read must not resurrect a remotely deleted document via a stale overlay"
    )
  }

  // MARK: - P0-18: Cache Size Unlimited, Settings Forwarding, LRU Ordering, Cross-User & Index GC

  func testP0_18_unlimitedCacheSizeDoesNotWipeCacheOnTriggerLruGC() throws {
    // Verify SQLite LocalStore respects FirestoreCacheSizeUnlimited (-1).
    let (sqlStore, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    let docs = (1 ... 10).map {
      makeFoundDoc("items/d\($0)", fields: ["v": .integer(Int64($0))], versionSeconds: Int64($0))
    }
    try sqlStore.applyRemoteDocuments(
      docs,
      snapshotVersion: FirestoreCore.Timestamp(seconds: 100, nanoseconds: 0)
    )
    let tid = try sqlStore.backend.targetCache.allocateTargetID()
    let target = FirestoreCore.Query(path: ResourcePath(["items"])).toTarget()
    try sqlStore.backend.targetCache.addTargetData(
      TargetData(target: target, targetID: tid, sequenceNumber: 1)
    )
    try sqlStore.backend.targetCache.addMatchingKeys(Set(docs.map(\.key)), forTargetID: tid)

    let sqlRemoved = try sqlStore.triggerLruGC(targetByteSize: FirestoreCacheSizeUnlimited)
    XCTAssertEqual(
      sqlRemoved,
      0,
      "triggerLruGC with FirestoreCacheSizeUnlimited (-1) must not evict cached documents in SQLite"
    )
    XCTAssertEqual(try sqlStore.backend.remoteDocumentCache.allKeys().count, 10)
    XCTAssertNotNil(try sqlStore.backend.targetCache.targetData(for: target))

    // Verify Memory LocalStore also respects FirestoreCacheSizeUnlimited (-1).
    let memStore = LocalStore(memoryEagerGC: false, initialUser: User(uid: "u1"))
    try memStore.applyRemoteDocuments(
      docs,
      snapshotVersion: FirestoreCore.Timestamp(seconds: 100, nanoseconds: 0)
    )
    let memRemoved = try memStore.triggerLruGC(targetByteSize: FirestoreCacheSizeUnlimited)
    XCTAssertEqual(
      memRemoved,
      0,
      "triggerLruGC with FirestoreCacheSizeUnlimited (-1) must not evict cached documents in memory mode"
    )
    XCTAssertEqual(try memStore.backend.remoteDocumentCache.allKeys().count, 10)
  }

  func testP0_18_firestoreForwardsCacheSizeBytesDownToClient() async throws {
    let tmpDir = try makeTempDir(prefix: "p0-18-settings")
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    // Case 1: Modern PersistentCacheSettings(sizeBytes:).
    let customPersistentBytes: Int64 = 2_345_678
    let settings1 = FirestoreSettings()
    settings1
      .cacheSettings = PersistentCacheSettings(sizeBytes: NSNumber(value: customPersistentBytes))
    settings1.persistenceDirectoryURL = tmpDir
    let fs1 = FirebaseFirestore.Firestore(
      projectID: "p0-18-a",
      databaseID: "(default)",
      persistenceKey: "p0-18-a",
      initialUser: .unauthenticated,
      settings: settings1,
      transport: MockFirestoreTransport()
    )
    let engine1 = try fs1.ensureEngine()
    let forwardedPersistent = await engine1.auditContainsInt64InObjectGraph(customPersistentBytes)
    try await fs1.terminate()
    XCTAssertTrue(
      forwardedPersistent,
      "Firestore must forward PersistentCacheSettings.sizeBytes (\(customPersistentBytes)) to FirestoreClient/LocalStore"
    )

    // Case 2: Deprecated FirestoreSettings.cacheSizeBytes.
    let customDeprecatedBytes: Int64 = 3_456_789
    let settings2 = FirestoreSettings()
    settings2.cacheSizeBytes = customDeprecatedBytes
    settings2.persistenceDirectoryURL = tmpDir
    let fs2 = FirebaseFirestore.Firestore(
      projectID: "p0-18-b",
      databaseID: "(default)",
      persistenceKey: "p0-18-b",
      initialUser: .unauthenticated,
      settings: settings2,
      transport: MockFirestoreTransport()
    )
    let engine2 = try fs2.ensureEngine()
    let forwardedDeprecated = await engine2.auditContainsInt64InObjectGraph(customDeprecatedBytes)
    try await fs2.terminate()
    XCTAssertTrue(
      forwardedDeprecated,
      "Firestore must forward FirestoreSettings.cacheSizeBytes (\(customDeprecatedBytes)) to FirestoreClient/LocalStore"
    )
  }

  func testP0_18_triggerLruGCEvictsOldestSequenceNumbersFirstRatherThanWipingAllTargets() throws {
    let dbURL = makeAuditTempSQLiteURL(prefix: "p0-18-lru-order")
    defer {
      for suffix in ["", "-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
      }
    }
    let (store, sqlite) = try makeSQLiteLocalStore(fileURL: dbURL)
    defer { sqlite.close() }

    let payload = String(repeating: "A", count: 2048)
    var targets: [Target] = []
    var docs: [MutableDocument] = []
    for i in 1 ... 20 {
      let key = DocumentKey(canonical: "col_\(i)/doc_\(i)")
      docs.append(
        makeFoundDoc(
          key.canonicalString,
          fields: ["blob": .string(payload)],
          versionSeconds: Int64(i)
        )
      )
      let target = FirestoreCore.Query(path: ResourcePath(["col_\(i)"])).toTarget()
      targets.append(target)
    }
    try store.applyRemoteDocuments(
      docs,
      snapshotVersion: FirestoreCore.Timestamp(seconds: 100, nanoseconds: 0)
    )

    for (idx, target) in targets.enumerated() {
      let tid = try store.backend.targetCache.allocateTargetID()
      let seq = Int64(idx + 1)
      try store.backend.targetCache.addTargetData(
        TargetData(target: target, targetID: tid, sequenceNumber: seq)
      )
      try store.backend.targetCache.addMatchingKeys([docs[idx].key], forTargetID: tid)
    }

    let removed = try store.triggerLruGC(targetByteSize: 1, activeTargets: [])
    XCTAssertGreaterThan(removed, 0, "LRU GC should evict the oldest unreferenced documents")
    XCTAssertNil(
      try store.backend.targetCache.targetData(for: targets[0]),
      "Oldest target (sequenceNumber = 1) should be evicted first"
    )
    XCTAssertNotNil(
      try store.backend.targetCache.targetData(for: targets[19]),
      "Most recently used target (sequenceNumber = 20) must be retained rather than wiping all inactive targets"
    )
    XCTAssertTrue(
      try store.backend.remoteDocumentCache.get(docs[19].key).isFoundDocument,
      "Document referenced by the newest cached target must remain cached"
    )
  }

  func testP0_18_triggerLruGCPreservesOtherUsersPendingMutationBaseDocuments() throws {
    let dbURL = makeAuditTempSQLiteURL(prefix: "p0-18-multiuser")
    defer {
      for suffix in ["", "-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
      }
    }
    let (store, sqlite) = try makeSQLiteLocalStore(fileURL: dbURL, user: User(uid: "userA"))
    defer { sqlite.close() }

    let key = DocumentKey(canonical: "c/d1")
    try store.applyRemoteDocuments(
      [makeFoundDoc("c/d1", fields: ["base": .string("keep")], versionSeconds: 10)],
      snapshotVersion: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0)
    )
    // User A queues an unacknowledged patch depending on c/d1's base remote document.
    _ = try store.writeLocally(
      [
        .patch(
          key: key,
          data: ObjectValue(stringKeyed: ["patched": .integer(1)]),
          mask: [FirestoreCore.FieldPath(["patched"])],
          precondition: .exists(true),
          transforms: []
        ),
      ],
      writeTime: FirestoreCore.Timestamp(seconds: 20, nanoseconds: 0)
    )

    // Switch to User B and trigger LRU GC.
    try store.handleUserChange(User(uid: "userB"))
    _ = try store.triggerLruGC(targetByteSize: 1, activeTargets: [])

    let baseAfterGC = try store.backend.remoteDocumentCache.get(key)
    XCTAssertTrue(
      baseAfterGC.isFoundDocument,
      "LRU GC under User B must not evict base document c/d1 pinned by User A's pending mutation"
    )

    // Switching back to User A must still produce the full merged local view.
    try store.handleUserChange(User(uid: "userA"))
    let mergedDoc = try store.localDocuments.getDocument(key)
    XCTAssertEqual(mergedDoc.data.value(for: FirestoreCore.FieldPath(["base"])), .string("keep"))
    XCTAssertEqual(mergedDoc.data.value(for: FirestoreCore.FieldPath(["patched"])), .integer(1))
  }

  func testP0_18_triggerLruGCCleansUpOrphanedIndexEntries() throws {
    let dbURL = makeAuditTempSQLiteURL(prefix: "p0-18-index-gc")
    defer {
      for suffix in ["", "-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
      }
    }
    let (store, sqlite) = try makeSQLiteLocalStore(fileURL: dbURL)
    defer { sqlite.close() }

    let docs = (1 ... 5).map {
      makeFoundDoc(
        "items/d\($0)",
        fields: ["cat": .string("books"), "score": .integer(Int64($0))],
        versionSeconds: Int64($0)
      )
    }
    try store.applyRemoteDocuments(
      docs,
      snapshotVersion: FirestoreCore.Timestamp(seconds: 50, nanoseconds: 0)
    )
    try store.addCompositeIndex(
      FieldIndex(
        collectionGroup: "items",
        segments: [
          FieldIndexSegment(fieldPath: FirestoreCore.FieldPath(["cat"]), kind: .ascending),
          FieldIndexSegment(fieldPath: FirestoreCore.FieldPath(["score"]), kind: .descending),
        ]
      )
    )
    _ = try store.backfillIndexes()
    XCTAssertEqual(try sqlite.querySingleString("SELECT COUNT(*) FROM index_entries;"), "5")

    let removed = try store.triggerLruGC(targetByteSize: 1, activeTargets: [])
    XCTAssertGreaterThan(removed, 0)

    let orphanedIndexRows = try sqlite.querySingleString(
      """
      SELECT COUNT(*) FROM index_entries ie
      WHERE NOT EXISTS (SELECT 1 FROM remote_documents rd WHERE rd.path = ie.document_key);
      """
    )
    XCTAssertEqual(
      orphanedIndexRows,
      "0",
      "Evicting documents from remote_documents during triggerLruGC must delete corresponding index_entries rows"
    )
  }

  // MARK: - P1-34: LocalStore.computeBaseMutations and Recursive ServerTimestamp Unwrapping

  func testP1_34_computeBaseMutationsHandlesAbsentIncrementFieldAndUsesExistsPrecondition() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    // Part 1: Increment on an initially absent field must produce a base mutation setting count = 0
    // with precondition .exists(true).
    let keyAbsent = DocumentKey(canonical: "c/absent_counter")
    try store.applyRemoteDocuments(
      [makeFoundDoc("c/absent_counter", fields: ["label": .string("init")], versionSeconds: 10)],
      snapshotVersion: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0)
    )
    let b1 = try store.writeLocally(
      [
        .patch(
          key: keyAbsent,
          data: ObjectValue(),
          mask: [],
          precondition: .exists(true),
          transforms: [
            FieldTransform(
              fieldPath: FirestoreCore.FieldPath(["count"]),
              operation: .increment(.integer(1))
            ),
          ]
        ),
      ],
      writeTime: FirestoreCore.Timestamp(seconds: 20, nanoseconds: 0)
    )

    let batch1 = try XCTUnwrap(store.mutationQueue.lookupMutationBatch(b1))
    XCTAssertEqual(
      batch1.baseMutations.count,
      1,
      "Increment transform on an initially absent field must compute a base mutation with integer(0)"
    )
    if let base = batch1.baseMutations.first {
      XCTAssertEqual(
        base.precondition,
        .exists(true),
        "Computed base mutation must carry precondition .exists(true)"
      )
      if case let .patch(_, data, mask, _, _) = base {
        XCTAssertTrue(mask.contains(FirestoreCore.FieldPath(["count"])))
        XCTAssertEqual(data.value(for: FirestoreCore.FieldPath(["count"])), .integer(0))
      } else {
        XCTFail("Expected computed base mutation to be a .patch, got \(base)")
      }
    }

    // Part 2: Pending patch with increment on existing doc must not resurrect the doc if Watch
    // deletes it.
    let keyDel = DocumentKey(canonical: "c/deleted_counter")
    try store.applyRemoteDocuments(
      [makeFoundDoc("c/deleted_counter", fields: ["count": .integer(10)], versionSeconds: 10)],
      snapshotVersion: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0)
    )
    let b2 = try store.writeLocally(
      [
        .patch(
          key: keyDel,
          data: ObjectValue(),
          mask: [],
          precondition: .exists(true),
          transforms: [
            FieldTransform(
              fieldPath: FirestoreCore.FieldPath(["count"]),
              operation: .increment(.integer(5))
            ),
          ]
        ),
      ],
      writeTime: FirestoreCore.Timestamp(seconds: 25, nanoseconds: 0)
    )
    let batch2 = try XCTUnwrap(store.mutationQueue.lookupMutationBatch(b2))
    XCTAssertEqual(batch2.baseMutations.first?.precondition, .exists(true))

    let vDel = FirestoreCore.Timestamp(seconds: 30, nanoseconds: 0)
    let viewAfterDelete = try store.applyRemoteDocuments(
      [MutableDocument(key: keyDel, state: .noDocument, version: vDel, readTime: vDel)],
      snapshotVersion: vDel
    )
    XCTAssertFalse(
      viewAfterDelete[keyDel]?.isFoundDocument ?? false,
      "Applying a remote deletion while an exists(true) increment patch is pending must not resurrect the document"
    )
  }

  func testP1_34_computeBaseMutationsHandlesSetMutationWithIncrementTransform() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    let key = DocumentKey(canonical: "c/set_inc")
    try store.applyRemoteDocuments(
      [makeFoundDoc("c/set_inc", fields: ["count": .integer(10)], versionSeconds: 10)],
      snapshotVersion: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0)
    )

    let batchID = try store.writeLocally(
      [
        .set(
          key: key,
          data: ObjectValue(stringKeyed: ["label": .string("updated")]),
          precondition: .none,
          transforms: [
            FieldTransform(
              fieldPath: FirestoreCore.FieldPath(["count"]),
              operation: .increment(.integer(1))
            ),
          ]
        ),
      ],
      writeTime: FirestoreCore.Timestamp(seconds: 20, nanoseconds: 0)
    )

    let batch = try XCTUnwrap(store.mutationQueue.lookupMutationBatch(batchID))
    XCTAssertEqual(
      batch.baseMutations.count,
      1,
      ".set mutation containing an .increment transform must compute a base mutation"
    )
    if case let .patch(_, data, _, precondition, _) = batch.baseMutations.first {
      XCTAssertEqual(precondition, .exists(true))
      XCTAssertEqual(data.value(for: FirestoreCore.FieldPath(["count"])), .integer(10))
    } else {
      XCTFail("Expected base .patch mutation for .set with .increment transform")
    }
  }

  func testP1_34_serverTimestampTransformRecursivelyUnwrapsNestedPreviousValues() {
    let t0 = FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0)
    let t1 = FirestoreCore.Timestamp(seconds: 20, nanoseconds: 0)
    let t2 = FirestoreCore.Timestamp(seconds: 30, nanoseconds: 0)

    let doubleWrapped: FirestoreValue = .serverTimestamp(
      localWriteTime: t1,
      previousValue: .serverTimestamp(
        localWriteTime: t0,
        previousValue: .integer(5)
      )
    )
    let transform = FieldTransform(
      fieldPath: FirestoreCore.FieldPath(["ts"]),
      operation: .serverTimestamp
    )
    let applied = transform.applyToLocalView(previousValue: doubleWrapped, localWriteTime: t2)

    XCTAssertEqual(
      applied,
      .serverTimestamp(localWriteTime: t2, previousValue: .integer(5)),
      "ServerTimestamp transform must unwrap nested serverTimestamp sentinels recursively to the underlying value"
    )
  }

  // MARK: - P1-35: WireFieldPredicate Empty-String Field Name

  func testP1_35_wireFieldPredicateMatchesDocumentWithEmptyStringFieldName() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    let key = DocumentKey(canonical: "c/empty_field_doc")
    let doc = MutableDocument(
      key: key,
      state: .found,
      version: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0),
      readTime: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0),
      data: ObjectValue([RawUTF8Key(""): .string("hello")])
    )
    try store.applyRemoteDocuments(
      [doc],
      snapshotVersion: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0)
    )

    let query = FirestoreCore.Query(
      path: ResourcePath(["c"]),
      filters: [.field(FirestoreCore.FieldPath([""]), .equal, .string("hello"))]
    )

    // Verify WireFieldPredicate directly on encoded MaybeDocument bytes.
    let serializer = FirestoreSerializer(databaseID: testDatabaseID)
    let localSer = LocalSerializer(remoteSerializer: serializer)
    let encoded = try localSer.encodeMaybeDocument(doc)
    let predicate = try XCTUnwrap(WireFieldPredicate.extract(from: query))
    let mightMatch = encoded.withUnsafeBytes { raw in
      predicate.mightMatch(
        maybeDocumentBytes: raw.bindMemory(to: UInt8.self),
        serializer: serializer
      )
    }
    XCTAssertTrue(
      mightMatch,
      "WireFieldPredicate must match documents with an empty-string field key whose proto3 field-1 tag is omitted"
    )

    // Verify end-to-end SQLite LocalStore query execution returns the document.
    let results = try store.executeQuery(query)
    XCTAssertEqual(results.map(\.key), [key])
  }

  // MARK: - P1-36: Swallowed SQLite Step Errors Across SQLite Caches

  func testP1_36_sqliteMutationQueuePropagatesStepErrorsAndPreservesTrackingState() throws {
    let sqlite = try SQLitePersistence(fileURL: nil)
    defer { sqlite.close() }
    let serializer = FirestoreSerializer(databaseID: testDatabaseID)
    let localSer = LocalSerializer(remoteSerializer: serializer)
    let queue = SQLiteMutationQueue(sqlite: sqlite, uid: "u1", localSerializer: localSer)
    let key = DocumentKey(canonical: "c/d1")
    let sampleMutation = Mutation.set(
      key: key,
      data: ObjectValue(stringKeyed: ["a": .integer(1)]),
      precondition: .none,
      transforms: []
    )

    // 1. Trigger error on mutation_queues INSERT (ensureQueueRow) during setLastStreamToken.
    try sqlite.execute(
      "CREATE TRIGGER fail_mq_ins BEFORE INSERT ON mutation_queues BEGIN SELECT RAISE(ABORT, 'injected_io_error'); END;"
    )
    XCTAssertThrowsError(
      try queue.setLastStreamToken(Data([0x01])),
      "SQLiteMutationQueue.ensureQueueRow must propagate sqlite3_step failure"
    )
    try sqlite.execute("DROP TRIGGER fail_mq_ins;")

    // After transient ensureQueueRow failure clears, setLastStreamToken must still create the queue
    // row.
    try queue.setLastStreamToken(Data([0x02]))
    XCTAssertEqual(
      try sqlite.querySingleString("SELECT COUNT(*) FROM mutation_queues WHERE uid = 'u1';"),
      "1",
      "queueRowEnsured must not stay poisoned as true after a failed INSERT"
    )

    // 2. Trigger error on document_mutations INSERT during addMutationBatch.
    try sqlite.execute(
      "CREATE TRIGGER fail_dm_ins BEFORE INSERT ON document_mutations BEGIN SELECT RAISE(ABORT, 'injected_io_error'); END;"
    )
    XCTAssertThrowsError(
      try queue.addMutationBatch(
        localWriteTime: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0),
        baseMutations: [],
        mutations: [sampleMutation]
      ),
      "SQLiteMutationQueue.addMutationBatch must throw when INSERT INTO document_mutations fails"
    )
    try sqlite.execute("DROP TRIGGER fail_dm_ins;")

    // Clean out any partial batch from unfixed behavior, then insert a clean batch.
    try sqlite.execute("DELETE FROM mutations; DELETE FROM document_mutations;")
    let cleanQueue = SQLiteMutationQueue(sqlite: sqlite, uid: "u2", localSerializer: localSer)
    let batch = try cleanQueue.addMutationBatch(
      localWriteTime: FirestoreCore.Timestamp(seconds: 20, nanoseconds: 0),
      baseMutations: [],
      mutations: [sampleMutation]
    )

    // 3. Trigger error on mutation_queues UPDATE during acknowledgeBatch.
    try sqlite.execute(
      "CREATE TRIGGER fail_mq_upd BEFORE UPDATE ON mutation_queues BEGIN SELECT RAISE(ABORT, 'injected_io_error'); END;"
    )
    XCTAssertThrowsError(
      try cleanQueue.acknowledgeBatch(batch, streamToken: Data([0xAA])),
      "SQLiteMutationQueue.acknowledgeBatch must throw when UPDATE mutation_queues fails"
    )
    try sqlite.execute("DROP TRIGGER fail_mq_upd;")

    // 4. Trigger error on mutations DELETE during removeMutationBatch; tracking state must stay
    // pending.
    try sqlite.execute(
      "CREATE TRIGGER fail_mut_del BEFORE DELETE ON mutations BEGIN SELECT RAISE(ABORT, 'injected_io_error'); END;"
    )
    XCTAssertThrowsError(
      try cleanQueue.removeMutationBatch(batch),
      "SQLiteMutationQueue.removeMutationBatch must throw when DELETE FROM mutations fails"
    )
    try sqlite.execute("DROP TRIGGER fail_mut_del;")
    XCTAssertTrue(
      try cleanQueue.hasPendingMutations(),
      "Failed removeMutationBatch must not mark mutationStateByUser as empty while row remains in SQLite"
    )
  }

  func testP1_36_sqliteTargetCacheIndexManagerAndRemoteCachePropagateStepErrors() throws {
    let sqlite = try SQLitePersistence(fileURL: nil)
    defer { sqlite.close() }
    let serializer = FirestoreSerializer(databaseID: testDatabaseID)
    let localSer = LocalSerializer(remoteSerializer: serializer)

    let targetCache = SQLiteTargetCache(sqlite: sqlite, localSerializer: localSer)
    let indexManager = SQLiteIndexManager(sqlite: sqlite, localSerializer: localSer)
    let remoteCache = SQLiteRemoteDocumentCache(sqlite: sqlite, localSerializer: localSer)

    // 1. SQLiteTargetCache.addTargetData with BEFORE INSERT trigger on targets.
    let target = FirestoreCore.Query(path: ResourcePath(["items"])).toTarget()
    try sqlite.execute(
      "CREATE TRIGGER fail_targets_ins BEFORE INSERT ON targets BEGIN SELECT RAISE(ABORT, 'injected_io_error'); END;"
    )
    XCTAssertThrowsError(
      try targetCache.addTargetData(TargetData(target: target, targetID: 2, sequenceNumber: 1)),
      "SQLiteTargetCache.addTargetData must throw when INSERT INTO targets fails"
    )
    try sqlite.execute("DROP TRIGGER fail_targets_ins;")

    // 2. SQLiteTargetCache.addMatchingKeys with BEFORE INSERT trigger on target_documents.
    try sqlite.execute(
      "CREATE TRIGGER fail_td_ins BEFORE INSERT ON target_documents BEGIN SELECT RAISE(ABORT, 'injected_io_error'); END;"
    )
    XCTAssertThrowsError(
      try targetCache.addMatchingKeys([DocumentKey(canonical: "items/d1")], forTargetID: 2),
      "SQLiteTargetCache.addMatchingKeys must throw when INSERT INTO target_documents fails"
    )
    try sqlite.execute("DROP TRIGGER fail_td_ins;")

    // 3. SQLiteIndexManager.updateIndexEntries with BEFORE INSERT trigger on index_entries.
    try indexManager.addFieldIndex(
      FieldIndex(
        collectionGroup: "items",
        segments: [FieldIndexSegment(
          fieldPath: FirestoreCore.FieldPath(["score"]),
          kind: .ascending
        )]
      )
    )
    let doc = makeFoundDoc("items/d1", fields: ["score": .integer(42)], versionSeconds: 10)
    try sqlite.execute(
      "CREATE TRIGGER fail_ie_ins BEFORE INSERT ON index_entries BEGIN SELECT RAISE(ABORT, 'injected_io_error'); END;"
    )
    XCTAssertThrowsError(
      try indexManager.updateIndexEntries(for: [doc], user: User(uid: "u1")),
      "SQLiteIndexManager.updateIndexEntries must throw when INSERT INTO index_entries fails"
    )
    try sqlite.execute("DROP TRIGGER fail_ie_ins;")

    // 4. SQLiteRemoteDocumentCache.add with BEFORE INSERT trigger on remote_documents.
    try sqlite.execute(
      "CREATE TRIGGER fail_rd_ins BEFORE INSERT ON remote_documents BEGIN SELECT RAISE(ABORT, 'injected_io_error'); END;"
    )
    XCTAssertThrowsError(
      try remoteCache.add(doc, readTime: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0)),
      "SQLiteRemoteDocumentCache.add must throw when INSERT INTO remote_documents fails"
    )
    try sqlite.execute("DROP TRIGGER fail_rd_ins;")
  }

  // MARK: - P1-37: SQLiteTargetCache & SQLiteBundleCache Rollback Invalidation and target_count

  func testP1_37_sqliteTargetCacheInvalidatesInMemoryStateAfterRollback() throws {
    let sqlite = try SQLitePersistence(fileURL: nil)
    defer { sqlite.close() }
    let localSer =
      LocalSerializer(remoteSerializer: FirestoreSerializer(databaseID: testDatabaseID))
    let targetCache = SQLiteTargetCache(sqlite: sqlite, localSerializer: localSer)

    let initialSnapVer = FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0)
    try sqlite.runTransaction("seed") {
      try targetCache.setLastRemoteSnapshotVersion(initialSnapVer)
    }

    let rolledBackTarget = FirestoreCore.Query(path: ResourcePath(["rolled_back"])).toTarget()
    let rolledBackSnapVer = FirestoreCore.Timestamp(seconds: 999, nanoseconds: 0)
    XCTAssertThrowsError(
      try sqlite.runTransaction("abort-target") {
        let tid = try targetCache.allocateTargetID()
        try targetCache.addTargetData(
          TargetData(target: rolledBackTarget, targetID: tid, sequenceNumber: 1)
        )
        try targetCache.setLastRemoteSnapshotVersion(rolledBackSnapVer)
        throw LocalAuditError.injectedRollback
      }
    )

    XCTAssertNil(
      try targetCache.targetData(for: rolledBackTarget),
      "SQLiteTargetCache must invalidate rolled-back targets from its in-memory cache"
    )
    XCTAssertEqual(
      try targetCache.lastRemoteSnapshotVersion(),
      initialSnapVer,
      "SQLiteTargetCache must restore lastRemoteSnapshotVersion after transaction rollback"
    )
  }

  func testP1_37_sqliteBundleCacheInvalidatesOnRollbackAndBackendClose() throws {
    let sqlite = try SQLitePersistence(fileURL: nil)
    let serializer = FirestoreSerializer(databaseID: testDatabaseID)
    let backend = SQLitePersistenceBackend(sqlite: sqlite, serializer: serializer)
    defer { backend.close() }

    let meta = BundleMetadata(
      bundleID: "rolled-back-bundle",
      schemaVersion: 1,
      createTime: FirestoreCore.Timestamp(seconds: 50, nanoseconds: 0),
      totalDocuments: 1,
      totalBytes: 128
    )
    let rolledBackQuery = NamedQuery(
      name: "rolled-back-query",
      bundledQuery: BundledQuery(
        target: FirestoreCore.Query(path: ResourcePath(["items"])).toTarget(),
        limitType: .first
      ),
      readTime: FirestoreCore.Timestamp(seconds: 50, nanoseconds: 0)
    )

    XCTAssertThrowsError(
      try backend.runTransaction("abort-bundle") {
        try backend.bundleCache.saveBundleMetadata(meta)
        try backend.bundleCache.saveNamedQuery(rolledBackQuery)
        throw LocalAuditError.injectedRollback
      }
    )

    XCTAssertNil(try backend.bundleCache.bundleMetadata(forBundleID: meta.bundleID))
    XCTAssertNil(
      try backend.bundleCache.namedQuery(forName: rolledBackQuery.name),
      "SQLiteBundleCache must not return rolled-back NamedQuery from in-memory cache"
    )

    // Save a committed NamedQuery, close the backend, and verify in-memory cache is cleared.
    let committedQuery = NamedQuery(
      name: "committed-query",
      bundledQuery: BundledQuery(
        target: FirestoreCore.Query(path: ResourcePath(["committed"])).toTarget(),
        limitType: .first
      ),
      readTime: FirestoreCore.Timestamp(seconds: 60, nanoseconds: 0)
    )
    try backend.runTransaction("commit-bundle") {
      try backend.bundleCache.saveNamedQuery(committedQuery)
    }
    XCTAssertNotNil(try backend.bundleCache.namedQuery(forName: committedQuery.name))

    backend.close()
    XCTAssertNil(
      try backend.bundleCache.namedQuery(forName: committedQuery.name),
      "SQLitePersistenceBackend.close() must clear SQLiteBundleCache in-memory state"
    )
  }

  func testP1_37_sqliteTargetGlobalsPreservesPersistedTargetCountAcrossRestart() throws {
    let dbURL = makeAuditTempSQLiteURL(prefix: "p1-37-target-count")
    defer {
      for suffix in ["", "-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
      }
    }
    let localSer =
      LocalSerializer(remoteSerializer: FirestoreSerializer(databaseID: testDatabaseID))

    // Session 1: persist 5 targets.
    do {
      let sqlite = try SQLitePersistence(fileURL: dbURL)
      defer { sqlite.close() }
      let cache = SQLiteTargetCache(sqlite: sqlite, localSerializer: localSer)
      try sqlite.runTransaction("seed-5") {
        for i in 1 ... 5 {
          let tid = try cache.allocateTargetID()
          let seq = try cache.nextSequenceNumber()
          let target = FirestoreCore.Query(path: ResourcePath(["col_\(i)"])).toTarget()
          try cache.addTargetData(TargetData(target: target, targetID: tid, sequenceNumber: seq))
        }
      }
      XCTAssertEqual(try sqlite.querySingleString("SELECT target_count FROM target_globals;"), "5")
    }

    // Session 2: reopen fresh and add 1 new target; target_count must advance to 6 rather than
    // resetting to 1.
    do {
      let reopened = try SQLitePersistence(fileURL: dbURL)
      defer { reopened.close() }
      let cache = SQLiteTargetCache(sqlite: reopened, localSerializer: localSer)
      try reopened.runTransaction("add-6th") {
        let tid = try cache.allocateTargetID()
        let seq = try cache.nextSequenceNumber()
        let target = FirestoreCore.Query(path: ResourcePath(["col_6"])).toTarget()
        try cache.addTargetData(TargetData(target: target, targetID: tid, sequenceNumber: seq))
      }
      XCTAssertEqual(
        try reopened.querySingleString("SELECT target_count FROM target_globals;"),
        "6",
        "Persisting a new target after restart must increment target_globals.target_count to 6"
      )
    }
  }

  // MARK: - P1-38: Nested Transaction Isolation and Read-to-Write Escalation Guard

  func testP1_38_nestedWriteTransactionInsideReadTransactionThrows() throws {
    let sqlite = try SQLitePersistence(fileURL: nil)
    defer { sqlite.close() }

    XCTAssertThrowsError(
      try sqlite.runReadTransaction("outer-read") {
        try sqlite.runTransaction("inner-write") {
          try sqlite.setGlobal(name: "escalated", value: Data([0x01]))
        }
      },
      "Nesting a write runTransaction inside a BEGIN DEFERRED runReadTransaction must throw"
    )
    XCTAssertNil(try sqlite.getGlobal(name: "escalated"))
  }

  func testP1_38_failedNestedWriteTransactionDoesNotCommitPartialWrites() throws {
    let sqlite = try SQLitePersistence(fileURL: nil)
    defer { sqlite.close() }

    // Mirror SyncEngine.commitWatchSnapshot catching an inner runTransaction failure.
    // Either rolling back the inner block via SAVEPOINT or poisoning the outer transaction
    // is valid; in both cases the failed inner write must never be committed.
    do {
      try sqlite.runTransaction("outer-write") {
        try sqlite.setGlobal(name: "outer_key", value: Data([0x01]))
        do {
          try sqlite.runTransaction("inner-write") {
            try sqlite.setGlobal(name: "inner_partial", value: Data([0x02]))
            throw LocalAuditError.injectedRollback
          }
        } catch LocalAuditError.injectedRollback {
          // Outer caller catches inner failure.
        }
      }
    } catch {
      // Poisoning and rolling back the outer transaction is an acceptable ACID strategy.
    }

    XCTAssertNil(
      try sqlite.getGlobal(name: "inner_partial"),
      "Partial write performed inside a failed nested runTransaction must never be committed"
    )
  }

  // MARK: - P1-39: Embedded NUL Byte Preservation Across SQLite Caches

  func testP1_39_sqliteDocumentOverlayCachePreservesEmbeddedNulBytes() throws {
    let sqlite = try SQLitePersistence(fileURL: nil)
    defer { sqlite.close() }
    let serializer = FirestoreSerializer(databaseID: testDatabaseID)
    let overlayCache = SQLiteDocumentOverlayCache(sqlite: sqlite, uid: "u1", serializer: serializer)

    let keyA = DocumentKey(path: ResourcePath(["c", "doc\u{00}a"]))
    let keyB = DocumentKey(path: ResourcePath(["c", "doc\u{00}b"]))
    let mutA = Mutation.set(
      key: keyA,
      data: ObjectValue(stringKeyed: ["v": .integer(1)]),
      precondition: .none,
      transforms: []
    )
    let mutB = Mutation.set(
      key: keyB,
      data: ObjectValue(stringKeyed: ["v": .integer(2)]),
      precondition: .none,
      transforms: []
    )

    try overlayCache.saveOverlays(largestBatchID: 1, overlays: [keyA: mutA, keyB: mutB])

    XCTAssertEqual(
      try sqlite.querySingleString("SELECT COUNT(*) FROM document_overlays;"),
      "2",
      "Document IDs differing after an embedded NUL byte must be stored as two distinct overlay rows"
    )
    XCTAssertEqual(try overlayCache.getOverlay(for: keyA)?.mutation, mutA)
    XCTAssertEqual(try overlayCache.getOverlay(for: keyB)?.mutation, mutB)

    let inCollection = try overlayCache.getOverlays(
      inCollection: ResourcePath(["c"]),
      sinceBatchID: -1
    )
    XCTAssertEqual(inCollection.count, 2)
    XCTAssertEqual(inCollection[keyA]?.mutation, mutA)
    XCTAssertEqual(inCollection[keyB]?.mutation, mutB)
  }

  func testP1_39_sqliteBundleMutationAndTargetCachesPreserveEmbeddedNulBytes() throws {
    let dbURL = makeAuditTempSQLiteURL(prefix: "p1-39-nul")
    defer {
      for suffix in ["", "-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
      }
    }
    let serializer = FirestoreSerializer(databaseID: testDatabaseID)
    let localSer = LocalSerializer(remoteSerializer: serializer)

    // 1. SQLiteBundleCache (bundleID and namedQuery name containing embedded NUL).
    let b1 = BundleMetadata(
      bundleID: "b\u{00}1",
      schemaVersion: 1,
      createTime: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0),
      totalDocuments: 1,
      totalBytes: 100
    )
    let b2 = BundleMetadata(
      bundleID: "b\u{00}2",
      schemaVersion: 1,
      createTime: FirestoreCore.Timestamp(seconds: 20, nanoseconds: 0),
      totalDocuments: 2,
      totalBytes: 200
    )
    let q1 = NamedQuery(
      name: "q\u{00}1",
      bundledQuery: BundledQuery(target: FirestoreCore.Query(path: ResourcePath(["c1"]))
        .toTarget()),
      readTime: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0)
    )
    let q2 = NamedQuery(
      name: "q\u{00}2",
      bundledQuery: BundledQuery(target: FirestoreCore.Query(path: ResourcePath(["c2"]))
        .toTarget()),
      readTime: FirestoreCore.Timestamp(seconds: 20, nanoseconds: 0)
    )

    // 2. SQLiteTargetCache (canonical_id containing embedded NUL).
    let t1 = FirestoreCore.Query(
      path: ResourcePath(["items"]),
      filters: [.field(FirestoreCore.FieldPath(["tag"]), .equal, .string("t\u{00}1"))]
    ).toTarget()
    let t2 = FirestoreCore.Query(
      path: ResourcePath(["items"]),
      filters: [.field(FirestoreCore.FieldPath(["tag"]), .equal, .string("t\u{00}2"))]
    ).toTarget()

    do {
      let sqlite = try SQLitePersistence(fileURL: dbURL)
      defer { sqlite.close() }

      let bundleCache = SQLiteBundleCache(sqlite: sqlite, localSerializer: localSer)
      try bundleCache.saveBundleMetadata(b1)
      try bundleCache.saveBundleMetadata(b2)
      try bundleCache.saveNamedQuery(q1)
      try bundleCache.saveNamedQuery(q2)
      XCTAssertEqual(try sqlite.querySingleString("SELECT COUNT(*) FROM bundles;"), "2")
      XCTAssertEqual(try sqlite.querySingleString("SELECT COUNT(*) FROM named_queries;"), "2")

      // 3. SQLiteMutationQueue (uid containing embedded NUL).
      let mq1 = SQLiteMutationQueue(sqlite: sqlite, uid: "u\u{00}1", localSerializer: localSer)
      let mq2 = SQLiteMutationQueue(sqlite: sqlite, uid: "u\u{00}2", localSerializer: localSer)
      _ = try mq1.addMutationBatch(
        localWriteTime: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0),
        baseMutations: [],
        mutations: [.set(
          key: DocumentKey(canonical: "c/u1"),
          data: ObjectValue(),
          precondition: .none,
          transforms: []
        )]
      )
      _ = try mq2.addMutationBatch(
        localWriteTime: FirestoreCore.Timestamp(seconds: 11, nanoseconds: 0),
        baseMutations: [],
        mutations: [.set(
          key: DocumentKey(canonical: "c/u2"),
          data: ObjectValue(),
          precondition: .none,
          transforms: []
        )]
      )
      XCTAssertEqual(
        try sqlite.querySingleString("SELECT COUNT(DISTINCT uid) FROM mutations;"),
        "2"
      )
      XCTAssertEqual(
        try Set(mq1.allMutationBatches().flatMap(\.keys)),
        [DocumentKey(canonical: "c/u1")]
      )
      XCTAssertEqual(
        try Set(mq2.allMutationBatches().flatMap(\.keys)),
        [DocumentKey(canonical: "c/u2")]
      )

      let targetCache = SQLiteTargetCache(sqlite: sqlite, localSerializer: localSer)
      try targetCache.addTargetData(TargetData(target: t1, targetID: 2, sequenceNumber: 1))
      try targetCache.addTargetData(TargetData(target: t2, targetID: 4, sequenceNumber: 2))
      XCTAssertEqual(
        try sqlite.querySingleString("SELECT COUNT(DISTINCT canonical_id) FROM targets;"),
        "2"
      )
    }

    // Reopen cold to verify round-trip reads do not truncate embedded NUL bytes either.
    do {
      let reopened = try SQLitePersistence(fileURL: dbURL)
      defer { reopened.close() }
      let bundleCache = SQLiteBundleCache(sqlite: reopened, localSerializer: localSer)
      XCTAssertEqual(try bundleCache.bundleMetadata(forBundleID: "b\u{00}1")?.totalDocuments, 1)
      XCTAssertEqual(try bundleCache.bundleMetadata(forBundleID: "b\u{00}2")?.totalDocuments, 2)
      XCTAssertEqual(try bundleCache.namedQuery(forName: "q\u{00}1")?.readTime, q1.readTime)
      XCTAssertEqual(try bundleCache.namedQuery(forName: "q\u{00}2")?.readTime, q2.readTime)

      let targetCache = SQLiteTargetCache(sqlite: reopened, localSerializer: localSer)
      XCTAssertEqual(try targetCache.targetData(for: t1)?.targetID, 2)
      XCTAssertEqual(try targetCache.targetData(for: t2)?.targetID, 4)
    }
  }

  // MARK: - P1-40: busy_timeout Ordering and NSFileProtectionComplete Preservation

  func testP1_40_sqliteOpenWaitsForBusyTimeoutInsteadOfFailingImmediatelyUnderLock() async throws {
    let dbURL = makeAuditTempSQLiteURL(prefix: "p1-40-busy")
    defer {
      for suffix in ["", "-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
      }
    }

    // Create a fresh SQLite database and hold an active BEGIN EXCLUSIVE lock on connection 1.
    var rawConn1: OpaquePointer?
    XCTAssertEqual(
      sqlite3_open_v2(
        dbURL.path,
        &rawConn1,
        SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
        nil
      ),
      SQLITE_OK
    )
    let conn1 = try XCTUnwrap(rawConn1)
    XCTAssertEqual(
      sqlite3_exec(conn1, "BEGIN EXCLUSIVE; CREATE TABLE probe (x INT);", nil, nil, nil),
      SQLITE_OK
    )

    // Schedule connection 1 to commit and close after 150ms.
    let conn1Addr = UInt(bitPattern: conn1)
    let releaseTask = Task.detached {
      try? await Task.sleep(nanoseconds: 150_000_000)
      if let ptr = OpaquePointer(bitPattern: conn1Addr) {
        sqlite3_exec(ptr, "COMMIT;", nil, nil, nil)
        sqlite3_close_v2(ptr)
      }
    }

    // Open connection 2 via SQLitePersistence on a background thread while the lock is held.
    var openError: Error? = nil
    var openedSuccessfully = false
    do {
      openedSuccessfully = try await withAuditTimeout(
        seconds: 3.0,
        description: "SQLitePersistence open waiting on busy_timeout"
      ) {
        try await withCheckedThrowingContinuation { cont in
          DispatchQueue.global(qos: .userInitiated).async {
            do {
              let p2 = try SQLitePersistence(fileURL: dbURL)
              p2.close()
              cont.resume(returning: true)
            } catch {
              cont.resume(throwing: error)
            }
          }
        }
      }
    } catch {
      openError = error
    }

    await releaseTask.value
    if let openError {
      XCTFail(
        "SQLitePersistence failed to wait on busy_timeout while lock was held for 150ms: \(openError)"
      )
    }
    XCTAssertTrue(openedSuccessfully)
  }

  func testP1_40_sqlitePersistencePreservesFileProtectionCompleteAndOrdersBusyTimeoutFirst() throws {
    let sourceURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreCore/Local/SQLitePersistence.swift")
    let source = try String(contentsOf: sourceURL, encoding: .utf8)

    // 1. Verify busy_timeout precedes journal_mode = WAL and locking_mode = NORMAL is active.
    let busyRange = try XCTUnwrap(source.range(of: "PRAGMA busy_timeout"))
    let walRange = try XCTUnwrap(source.range(of: "PRAGMA journal_mode = WAL"))
    XCTAssertLessThan(
      busyRange.lowerBound,
      walRange.lowerBound,
      "PRAGMA busy_timeout must execute before acquiring WAL locks in configurePragmas"
    )
    XCTAssertFalse(
      source.contains("PRAGMA locking_mode = EXCLUSIVE"),
      "SQLitePersistence must use NORMAL locking_mode rather than EXCLUSIVE to avoid iOS 0xdead10cc terminations (ADR-01)"
    )

    let tmpDir = try makeTempDir(prefix: "p1-40-locking-normal")
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let persistence = try SQLitePersistence(fileURL: tmpDir
      .appendingPathComponent("normal.sqlite3"))
    defer { persistence.close() }
    XCTAssertEqual(
      try persistence.querySingleString("PRAGMA locking_mode;")?.lowercased(),
      "normal",
      "On-disk SQLitePersistence must operate in NORMAL locking_mode"
    )

    // 2. Verify iOS file-protection logic inspects existing file/directory protection instead of
    // unconditionally downgrading NSFileProtectionComplete.
    if source.contains("SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION") {
      let checksExistingProtection =
        source.contains("fileProtection")
          || source.contains("FileProtectionType")
          || source.contains("NSFileProtectionComplete")
      XCTAssertTrue(
        checksExistingProtection,
        "SQLitePersistence must check existing file or directory fileProtection so NSFileProtectionComplete is never downgraded"
      )
    }
  }

  // MARK: - P1-41: clearPersistence() Racing with terminate()

  func testP1_41_clearPersistenceDoesNotUnlinkSQLiteFilesWhileTerminateIsInFlight() async throws {
    let tmpDir = try makeTempDir(prefix: "p1-41-clear-race")
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let settings = FirestoreSettings()
    settings.persistenceDirectoryURL = tmpDir
    let gateTransport = CancelGateTransport()

    let db = FirebaseFirestore.Firestore(
      projectID: "p1-41",
      databaseID: "(default)",
      persistenceKey: "p1-41",
      initialUser: .unauthenticated,
      settings: settings,
      transport: gateTransport
    )
    let engine = try db.ensureEngine()
    let dbURL = try XCTUnwrap(db._resolvedPersistenceFileURL)

    // Write a document and open a watch listener so the SQLite file exists and terminate() suspends
    // in closeStreams().
    try await engine.applyRemoteDocuments(
      [makeFoundDoc("c/d1", fields: ["a": .integer(1)], versionSeconds: 10)],
      snapshotVersion: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0)
    )
    _ = try await engine.listen(to: FirestoreCore.Query(path: ResourcePath(["c"])))
    XCTAssertTrue(FileManager.default.fileExists(atPath: dbURL.path))

    let terminateTask = Task {
      try await db.terminate()
    }

    // Pause terminate() inside watchStream.cancel(), strictly before localStore.close() executes.
    try await withAuditTimeout(
      seconds: 2.0,
      description: "wait for terminate() to enter closeStreams()"
    ) {
      await gateTransport.waitForCancelEntry()
    }
    let sqliteStillOpen = await engine.auditIsSQLiteOpen()
    XCTAssertTrue(
      sqliteStillOpen,
      "Expected SQLite handle to still be open while closeStreams() is paused"
    )

    // Concurrently call clearPersistence() while terminate() still holds SQLite open.
    let clearTask = Task<Bool, Never> {
      do {
        try await db.clearPersistence()
        return false
      } catch {
        return true
      }
    }

    try await Task.sleep(nanoseconds: 100_000_000)
    let fileStillPresentWhileOpen = FileManager.default.fileExists(atPath: dbURL.path)

    // Always release the transport gate so terminate() finishes cleanly without hanging.
    await gateTransport.release()
    try await withAuditTimeout(
      seconds: 2.0,
      description: "complete terminate() after releasing gate"
    ) {
      try await terminateTask.value
    }
    let clearThrew: Bool = try await withAuditTimeout(
      seconds: 2.0,
      description: "complete concurrent clearPersistence()"
    ) {
      await clearTask.value
    }

    XCTAssertTrue(
      fileStillPresentWhileOpen,
      "clearPersistence() must not unlink SQLite files while terminate() still has the SQLite handle open"
    )
    // If clearPersistence() rejected with failedPrecondition while terminating, clearing after
    // terminate() must now succeed.
    if clearThrew {
      try await db.clearPersistence()
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: dbURL.path))
  }

  // MARK: - P2-26: Verify-Only Batch Ack and Atomic lastStreamToken Persistence

  func testP2_26_acknowledgeVerifyOnlyBatchDoesNotWritePhantomNoDocument() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    let key = DocumentKey(canonical: "c/uncached")
    let batchID = try store.writeLocally(
      [.verify(key: key, precondition: .exists(true))],
      writeTime: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0)
    )
    let commitVer = FirestoreCore.Timestamp(seconds: 20, nanoseconds: 0)
    let updated = try store.acknowledgeBatchReturningChanges(
      batchID: batchID,
      commitVersion: commitVer,
      mutationResults: [MutationResult(version: commitVer)]
    )

    let cached = try store.backend.remoteDocumentCache.get(key)
    XCTAssertEqual(
      cached.state,
      .invalid,
      "Acknowledging a .verify-only batch on an uncached document must not write a phantom .noDocument tombstone"
    )
    XCTAssertEqual(try sqlite.querySingleString("SELECT COUNT(*) FROM remote_documents;"), "0")
    XCTAssertNotEqual(updated[key]?.state, .noDocument)
  }

  func testP2_26_writeStreamPersistsLastStreamTokenAtomicallyWithAckTransaction() async throws {
    let dbURL = makeAuditTempSQLiteURL(prefix: "p2-26-stream-token")
    defer {
      for suffix in ["", "-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
      }
    }

    let transport = MockFirestoreTransport(requiresWriteStreamHandshakeAck: false)
    let client = try FirestoreClient(
      databaseID: testDatabaseID,
      persistenceMode: .sqlite(fileURL: dbURL),
      transport: transport
    )

    _ = try await client.write([
      .set(
        key: DocumentKey(canonical: "c/d1"),
        data: ObjectValue(stringKeyed: ["a": .integer(1)]),
        precondition: .none,
        transforms: []
      ),
    ])
    let maybeWriteStream = await transport
      .latestStream(forPath: "/google.firestore.v1.Firestore/Write")
    let writeStream = try XCTUnwrap(maybeWriteStream)
    let tokenBeforeAck = try await client.auditLastStreamToken()

    // Force acknowledgeBatchReturningChanges's transaction to roll back via a remote_documents
    // trigger.
    try await client.auditExecuteSQL(
      "CREATE TRIGGER fail_ack_remote BEFORE INSERT ON remote_documents BEGIN SELECT RAISE(ABORT, 'injected_ack_rollback'); END;"
    )

    let serializer = FirestoreSerializer(databaseID: testDatabaseID)
    let newToken = Data([0xDE, 0xAD, 0xBE, 0xEF])
    let commitTime = FirestoreCore.Timestamp(seconds: 500, nanoseconds: 0)
    var respWriter = ProtobufWriter()
    respWriter.writeBytes(fieldNumber: 2, value: newToken)
    respWriter.writeMessage(fieldNumber: 3) { wr in
      wr.writeMessage(fieldNumber: 1) { ts in
        serializer.writeTimestamp(commitTime, to: &ts)
      }
    }
    respWriter.writeMessage(fieldNumber: 4) { ts in
      serializer.writeTimestamp(commitTime, to: &ts)
    }

    let respBytes = respWriter.data
    try await withAuditTimeout(
      seconds: 2.0,
      description: "process WriteResponse under rolled-back ack tx"
    ) {
      await writeStream.pushAndWaitProcessed(.message(respBytes))
    }
    try await client.auditExecuteSQL("DROP TRIGGER fail_ack_remote;")

    let ackedAfterRollback = try await client.auditHighestAcknowledgedBatchID()
    let tokenAfterRollback = try await client.auditLastStreamToken()
    await client.terminate()

    XCTAssertEqual(
      ackedAfterRollback,
      -1,
      "Expected batch acknowledgement transaction to have rolled back"
    )
    XCTAssertEqual(
      tokenAfterRollback,
      tokenBeforeAck,
      "lastStreamToken must be persisted atomically inside the ack transaction and roll back when acknowledgement fails"
    )
  }

  // MARK: - P2-27: Bundled Documents Tombstone Pinning, Version Guard, and Active Target Sync

  func testP2_27_applyBundledDocumentsSkipsTombstonePinningAndEqualVersionOverwrite() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    // 1. Non-existent bundled document (.noDocument) must not be pinned on the bundle umbrella
    // target.
    let foundDoc = makeFoundDoc("items/found", fields: ["v": .integer(1)], versionSeconds: 50)
    let missingDoc = MutableDocument(
      key: DocumentKey(canonical: "items/missing"),
      state: .noDocument,
      version: FirestoreCore.Timestamp(seconds: 50, nanoseconds: 0),
      readTime: FirestoreCore.Timestamp(seconds: 50, nanoseconds: 0)
    )
    try store.applyBundledDocuments([foundDoc, missingDoc], bundleID: "bundle-tombstone")

    let umbrellaTarget = Target(path: ResourcePath(["__bundle__", "docs", "bundle-tombstone"]))
    let umbrellaTD = try XCTUnwrap(store.backend.targetCache.targetData(for: umbrellaTarget))
    let pinnedKeys = try store.backend.targetCache.matchingKeys(forTargetID: umbrellaTD.targetID)
    XCTAssertTrue(pinnedKeys.contains(foundDoc.key))
    XCTAssertFalse(
      pinnedKeys.contains(missingDoc.key),
      "Non-existent bundled .noDocument must not be pinned as a matching key on the umbrella target"
    )

    // 2. Equal-version bundled document must not overwrite an already-synced cached document.
    let existingDoc = makeFoundDoc(
      "items/same_ver",
      fields: ["source": .string("synced_cache")],
      versionSeconds: 100,
      readTimeSeconds: 100,
      syncState: .synced
    )
    try store.applyRemoteDocuments(
      [existingDoc],
      snapshotVersion: FirestoreCore.Timestamp(seconds: 100, nanoseconds: 0)
    )

    let equalVersionBundleDoc = makeFoundDoc(
      "items/same_ver",
      fields: ["source": .string("equal_version_bundle")],
      versionSeconds: 100,
      readTimeSeconds: 120,
      syncState: .synced
    )
    try store.applyBundledDocuments([equalVersionBundleDoc], bundleID: "bundle-equal-ver")

    let storedAfter = try store.backend.remoteDocumentCache.get(existingDoc.key)
    XCTAssertEqual(
      storedAfter.data.value(for: FirestoreCore.FieldPath(["source"])),
      .string("synced_cache"),
      "Equal-version bundled document must not overwrite an already-synced cached document"
    )
  }

  func testP2_27_loadBundleSaveNamedQuerySynchronizesActiveTargetData() async throws {
    let transport = MockFirestoreTransport()
    let client = try FirestoreClient(
      databaseID: testDatabaseID,
      persistenceMode: .memory(eagerGC: false),
      transport: transport
    )

    let query = FirestoreCore.Query(path: ResourcePath(["items"]))
    _ = try await client.listen(to: query)
    let initialActiveSnapVer = await client.auditActiveTargetSnapshotVersion(for: query.toTarget())
    XCTAssertEqual(initialActiveSnapVer, .zero)

    // Construct a minimal length-prefixed JSON bundle containing a namedQuery matching `query` at
    // readTime = 500s.
    let namedQueryElem =
      #"{"namedQuery":{"name":"items-named","readTime":"1970-01-01T00:08:20Z","bundledQuery":{"parent":"projects/audit-project/databases/(default)/documents","limitType":"FIRST","structuredQuery":{"from":[{"collectionId":"items"}]}}}}"#
    let namedQueryFramed = "\(namedQueryElem.utf8.count)\(namedQueryElem)"
    let metaElem =
      #"{"metadata":{"id":"bundle-active-sync","createTime":"1970-01-01T00:08:20Z","version":1,"totalDocuments":0,"totalBytes":\#(namedQueryFramed.utf8.count)}}"#
    let bundleData = Data("\(metaElem.utf8.count)\(metaElem)\(namedQueryFramed)".utf8)

    _ = try await client.loadBundle(bundleData)
    let updatedActiveSnapVer = await client.auditActiveTargetSnapshotVersion(for: query.toTarget())
    await client.terminate()

    XCTAssertEqual(
      updatedActiveSnapVer,
      FirestoreCore.Timestamp(seconds: 500, nanoseconds: 0),
      "Loading a bundle namedQuery for an active target must synchronize activeTargetDataByID"
    )
  }

  // MARK: - P2-28: applyRemoteDocuments Duplicate Key Version Monotonicity and syntheticRemoved

  func testP2_28_applyRemoteDocumentsPreservesVersionMonotonicityForDuplicateKeys() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    let key = DocumentKey(canonical: "c/dup")
    let docV2 = makeFoundDoc("c/dup", fields: ["v": .integer(2)], versionSeconds: 200)
    let docV1 = makeFoundDoc("c/dup", fields: ["v": .integer(1)], versionSeconds: 100)

    let updated = try store.applyRemoteDocuments(
      [docV2, docV1],
      snapshotVersion: FirestoreCore.Timestamp(seconds: 200, nanoseconds: 0)
    )
    let stored = try store.backend.remoteDocumentCache.get(key)

    XCTAssertEqual(
      stored.version,
      FirestoreCore.Timestamp(seconds: 200, nanoseconds: 0),
      "Older duplicate entry in the same applyRemoteDocuments batch must not overwrite a newer version"
    )
    XCTAssertEqual(stored.data.value(for: FirestoreCore.FieldPath(["v"])), .integer(2))
    XCTAssertEqual(updated[key]?.version, FirestoreCore.Timestamp(seconds: 200, nanoseconds: 0))
  }

  func testP2_28_applyRemoteDocumentsRestoresSyntheticNoDocumentInsteadOfInvalid() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    let key = DocumentKey(canonical: "c/limbo_removed")
    try store.applyRemoteDocuments(
      [makeFoundDoc("c/limbo_removed", fields: ["a": .integer(1)], versionSeconds: 100)],
      snapshotVersion: FirestoreCore.Timestamp(seconds: 100, nanoseconds: 0)
    )

    let syntheticNoDoc = MutableDocument(key: key, state: .noDocument, version: .zero)
    let updated = try store.applyRemoteDocuments(
      [syntheticNoDoc],
      snapshotVersion: FirestoreCore.Timestamp(seconds: 200, nanoseconds: 0)
    )

    XCTAssertEqual(
      try store.backend.remoteDocumentCache.get(key).state,
      .invalid,
      "Synthetic noDocument removal must delete the stale remote document from cache"
    )
    XCTAssertEqual(
      updated[key]?.state,
      .noDocument,
      "applyRemoteDocuments must restore the synthetic .noDocument in the returned map rather than returning .invalid"
    )
  }

  // MARK: - P2-29: MemoryRemoteDocumentCache Zero ReadTime and NFD/NFC Key Isolation

  func testP2_29_memoryRemoteDocumentCacheIncludesZeroReadTimeDocumentsOnFullScan() throws {
    let cache = MemoryRemoteDocumentCache()
    let key = DocumentKey(canonical: "items/zero_rt")
    let doc = MutableDocument(
      key: key,
      state: .found,
      version: .zero,
      readTime: .zero,
      data: ObjectValue(stringKeyed: ["x": .integer(1)])
    )
    try cache.add(doc, readTime: .zero)

    let inCollection = try cache.getDocumentsInCollection(
      ResourcePath(["items"]),
      sinceReadTime: .zero
    )
    XCTAssertEqual(
      inCollection[key]?.isFoundDocument,
      true,
      "getDocumentsInCollection(sinceReadTime: .zero) must include documents whose readTime is .zero"
    )

    let inGroup = try cache.getDocumentsInCollectionGroup("items", sinceReadTime: .zero)
    XCTAssertEqual(
      inGroup[key]?.isFoundDocument,
      true,
      "getDocumentsInCollectionGroup(sinceReadTime: .zero) must include documents whose readTime is .zero"
    )
  }

  func testP2_29_nfdAndNfcKeysDoNotCollideInMemoryAndSQLiteCaches() throws {
    let nfd = "cafe\u{0301}"
    let nfc = "caf\u{00E9}"

    // 1. MemoryRemoteDocumentCache + MemoryPersistence user/bundle maps.
    let memRemote = MemoryRemoteDocumentCache()
    let docNFD = makeFoundDoc("\(nfd)/d1", fields: ["form": .string("nfd")], versionSeconds: 10)
    let docNFC = makeFoundDoc("\(nfc)/d1", fields: ["form": .string("nfc")], versionSeconds: 10)
    try memRemote.add(docNFD, readTime: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0))
    try memRemote.add(docNFC, readTime: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0))
    XCTAssertEqual(
      try memRemote.getDocumentsInCollection(ResourcePath([nfd]), sinceReadTime: .zero).count,
      1
    )
    XCTAssertEqual(
      try memRemote.getDocumentsInCollection(ResourcePath([nfc]), sinceReadTime: .zero).count,
      1
    )

    let memPersistence = MemoryPersistence(eagerGC: false)
    let memQ1 = memPersistence.mutationQueue(for: User(uid: nfd))
    let memQ2 = memPersistence.mutationQueue(for: User(uid: nfc))
    XCTAssertFalse(
      memQ1 === memQ2,
      "MemoryPersistence must not collapse NFD and NFC user mutation queues"
    )

    // 2. SQLiteIndexManager.indexesByGroupCache.
    let sqlite = try SQLitePersistence(fileURL: nil)
    defer { sqlite.close() }
    let serializer = FirestoreSerializer(databaseID: testDatabaseID)
    let localSer = LocalSerializer(remoteSerializer: serializer)
    let indexManager = SQLiteIndexManager(sqlite: sqlite, localSerializer: localSer)

    let idxNFD = FieldIndex(
      collectionGroup: nfd,
      segments: [FieldIndexSegment(fieldPath: FirestoreCore.FieldPath(["a"]), kind: .ascending)]
    )
    let idxNFC = FieldIndex(
      collectionGroup: nfc,
      segments: [FieldIndexSegment(fieldPath: FirestoreCore.FieldPath(["b"]), kind: .descending)]
    )
    try indexManager.addFieldIndex(idxNFD)
    try indexManager.addFieldIndex(idxNFC)
    let fetchedNFD = try indexManager.fieldIndexes(for: nfd)
    let fetchedNFC = try indexManager.fieldIndexes(for: nfc)
    XCTAssertEqual(fetchedNFD.map(\.segments), [idxNFD.segments])
    XCTAssertEqual(
      fetchedNFC.map(\.segments),
      [idxNFC.segments],
      "SQLiteIndexManager cache must not collapse NFD and NFC collection group names"
    )

    // 3. SQLiteBundleCache.inMemoryNamedQueries.
    let bundleCache = SQLiteBundleCache(sqlite: sqlite, localSerializer: localSer)
    let nqNFD = NamedQuery(
      name: nfd,
      bundledQuery: BundledQuery(target: FirestoreCore.Query(path: ResourcePath(["c1"]))
        .toTarget()),
      readTime: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0)
    )
    let nqNFC = NamedQuery(
      name: nfc,
      bundledQuery: BundledQuery(target: FirestoreCore.Query(path: ResourcePath(["c2"]))
        .toTarget()),
      readTime: FirestoreCore.Timestamp(seconds: 20, nanoseconds: 0)
    )
    try bundleCache.saveNamedQuery(nqNFD)
    try bundleCache.saveNamedQuery(nqNFC)
    XCTAssertEqual(
      try bundleCache.namedQuery(forName: nfd)?.readTime,
      nqNFD.readTime,
      "SQLiteBundleCache must not collapse NFD and NFC named query keys"
    )
    XCTAssertEqual(try bundleCache.namedQuery(forName: nfc)?.readTime, nqNFC.readTime)

    // 4. SQLitePersistence user tracking maps and SQLitePersistenceBackend per-user maps.
    let backend = SQLitePersistenceBackend(sqlite: sqlite, serializer: serializer)
    let sqlQ_NFD = backend.mutationQueue(for: User(uid: nfd))
    let sqlQ_NFC = backend.mutationQueue(for: User(uid: nfc))
    XCTAssertFalse(
      sqlQ_NFD === sqlQ_NFC,
      "SQLitePersistenceBackend must keep distinct MutationQueue instances for NFD and NFC uids"
    )
    XCTAssertFalse(try sqlite.hasPendingMutations(forUID: nfd))
    _ = try sqlQ_NFC.addMutationBatch(
      localWriteTime: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0),
      baseMutations: [],
      mutations: [.set(
        key: DocumentKey(canonical: "c/d1"),
        data: ObjectValue(),
        precondition: .none,
        transforms: []
      )]
    )
    XCTAssertFalse(
      try sqlite.hasPendingMutations(forUID: nfd),
      "SQLitePersistence mutationStateByUser must not collide between NFD and NFC uids"
    )
    XCTAssertTrue(try sqlite.hasPendingMutations(forUID: nfc))
  }

  // MARK: - P2-30: QueryEngine.needsRefill for hasCommittedMutations and Active TargetData Version

  func testP2_30_queryEngineNeedsRefillTriggersForHasCommittedMutationsEdgeDocument() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    let limboFreeVer = FirestoreCore.Timestamp(seconds: 100, nanoseconds: 0)
    let d1 = makeFoundDoc(
      "items/d1",
      fields: ["score": .integer(10)],
      versionSeconds: 100,
      readTimeSeconds: 100
    )
    // d2 sits at the limit-2 edge with version == limboFreeVer and syncState ==
    // .hasCommittedMutations,
    // after its score increased from 12 to 25 (placing it behind cached d3 at score 15).
    let d2 = makeFoundDoc(
      "items/d2",
      fields: ["score": .integer(25)],
      versionSeconds: 100,
      readTimeSeconds: 100,
      syncState: .hasCommittedMutations
    )
    // d3 exists in cache at an older readTime (< 100) so a delta scan since T=100 cannot discover
    // it.
    let d3 = makeFoundDoc(
      "items/d3",
      fields: ["score": .integer(15)],
      versionSeconds: 90,
      readTimeSeconds: 90
    )

    try store.backend.remoteDocumentCache.add(d1, readTime: limboFreeVer)
    try store.backend.remoteDocumentCache.add(d2, readTime: limboFreeVer)
    try store.backend.remoteDocumentCache.add(
      d3,
      readTime: FirestoreCore.Timestamp(seconds: 90, nanoseconds: 0)
    )

    let query = FirestoreCore.Query(
      path: ResourcePath(["items"]),
      orderBy: [OrderBy(field: FirestoreCore.FieldPath(["score"]), direction: .ascending)],
      limit: 2
    )
    let tid = try store.backend.targetCache.allocateTargetID()
    try store.backend.targetCache.addTargetData(
      TargetData(
        target: query.toTarget(),
        targetID: tid,
        sequenceNumber: 1,
        snapshotVersion: limboFreeVer,
        lastLimboFreeSnapshotVersion: limboFreeVer
      )
    )
    try store.backend.targetCache.addMatchingKeys([d1.key, d2.key], forTargetID: tid)

    let results = try store.executeQuery(query)
    XCTAssertEqual(
      results.map(\.key),
      [d1.key, d3.key],
      "QueryEngine.needsRefill must fall back to full scan when the limit-edge document has hasCommittedMutations"
    )
  }

  func testP2_30_executeQueryUsesActiveInMemoryLastLimboFreeSnapshotVersionDuringThrottleWindow() async throws {
    let dbURL = makeAuditTempSQLiteURL(prefix: "p2-30-limbo-free")
    defer {
      for suffix in ["", "-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
      }
    }
    let transport = MockFirestoreTransport()
    let client = try FirestoreClient(
      databaseID: testDatabaseID,
      persistenceMode: .sqlite(fileURL: dbURL),
      transport: transport
    )
    let serializer = FirestoreSerializer(databaseID: testDatabaseID)

    let query = FirestoreCore.Query(
      path: ResourcePath(["items"]),
      filters: [.field(FirestoreCore.FieldPath(["k"]), .equal, .integer(1))]
    )
    _ = try await client.listen(to: query)
    let maybeTID = await client.auditTargetID(for: query.toTarget())
    let tid = try XCTUnwrap(maybeTID)
    let maybeWatchStream = await transport
      .latestStream(forPath: "/google.firestore.v1.Firestore/Listen")
    let watchStream = try XCTUnwrap(maybeWatchStream)

    // Snapshot 1 at T=1000 transitions the target to synced and persists
    // lastLimboFreeSnapshotVersion = 1000.
    let t1000 = FirestoreCore.Timestamp(seconds: 1000, nanoseconds: 0)
    let addMsg = Self.encodeWatchTargetChange(type: .add, targetIDs: [tid], serializer: serializer)
    let currentMsg = Self.encodeWatchTargetChange(
      type: .current,
      targetIDs: [tid],
      resumeToken: Data([0x01]),
      serializer: serializer
    )
    let snap1Msg = Self.encodeWatchTargetChange(
      type: .noChange,
      resumeToken: Data([0x01]),
      readTime: t1000,
      serializer: serializer
    )
    try await withAuditTimeout(
      seconds: 2.0,
      description: "deliver initial Watch snapshot at T=1000"
    ) {
      await watchStream.pushAndWaitProcessed(.message(addMsg))
      await watchStream.pushAndWaitProcessed(.message(currentMsg))
      await watchStream.pushAndWaitProcessed(.message(snap1Msg))
    }
    let activeLimboFreeAfterSnap1 = await client
      .auditActiveTargetLastLimboFreeVersion(for: query.toTarget())
    XCTAssertEqual(activeLimboFreeAfterSnap1, t1000)

    // Snapshot 2 at T=1010 (within the 300s persistence throttle window) advances active in-memory
    // lastLimboFreeSnapshotVersion to 1010 while persisted targetCache remains at 1000.
    let t1010 = FirestoreCore.Timestamp(seconds: 1010, nanoseconds: 0)
    let docKey1 = DocumentKey(canonical: "items/d1")
    let docMsg = try Self.encodeWatchDocumentChange(
      key: docKey1,
      fields: ["k": .integer(1)],
      updateTime: t1010,
      targetIDs: [tid],
      serializer: serializer
    )
    let snap2Msg = Self.encodeWatchTargetChange(
      type: .noChange,
      resumeToken: Data([0x02]),
      readTime: t1010,
      serializer: serializer
    )
    try await withAuditTimeout(
      seconds: 2.0,
      description: "deliver second Watch snapshot at T=1010"
    ) {
      await watchStream.pushAndWaitProcessed(.message(docMsg))
      await watchStream.pushAndWaitProcessed(.message(snap2Msg))
    }
    let activeLimboFreeAfterSnap2 = await client
      .auditActiveTargetLastLimboFreeVersion(for: query.toTarget())
    let persistedLimboFreeAfterSnap2 = try await client.auditPersistedTargetLastLimboFreeVersion(
      for: query.toTarget()
    )
    XCTAssertEqual(activeLimboFreeAfterSnap2, t1010)
    XCTAssertEqual(persistedLimboFreeAfterSnap2, t1000)

    // Place a probe document at readTime T=1005 (strictly between stale persisted 1000 and active
    // 1010).
    let probeDoc = makeFoundDoc(
      "items/probe_between",
      fields: ["k": .integer(1)],
      versionSeconds: 1005
    )
    try await client.auditInsertRemoteDocumentDirectly(
      probeDoc,
      readTime: FirestoreCore.Timestamp(seconds: 1005, nanoseconds: 0)
    )

    let results = try await client.executeQuery(query)
    await client.terminate()

    XCTAssertEqual(
      results.map(\.key),
      [docKey1],
      "executeQuery must use the active in-memory lastLimboFreeSnapshotVersion (1010) rather than stale persisted 1000"
    )
  }

  // MARK: - P2-31: LocalBlobCompression Over-Long LZ4 Payload Detection

  func testP2_31_localBlobCompressionRejectsPayloadDecompressingBeyondHeaderLength() {
    let original = Data(repeating: 0x41, count: 512)
    var compressed = LocalBlobCompression.compressIfBeneficial(original)
    XCTAssertEqual(compressed.first, LocalBlobCompression.lz4MagicByte)
    XCTAssertGreaterThan(compressed.count, LocalBlobCompression.headerSize)

    // Corrupt the 4-byte little-endian uncompressed-length header downward from 512 to 10 bytes.
    var truncatedHeaderLen = UInt32(10).littleEndian
    let headerBytes = withUnsafeBytes(of: &truncatedHeaderLen) { Data($0) }
    compressed.replaceSubrange(1 ..< 5, with: headerBytes)

    XCTAssertThrowsError(
      try LocalBlobCompression.decompressDataIfNeeded(compressed),
      "decompressIfNeeded must throw when an LZ4 block decompresses to more bytes than the length header claims"
    )
  }

  // MARK: - P2-32: Empty Mutation Batch Rejection

  func testP2_32_writeLocallyRejectsEmptyMutationsArray() throws {
    let (sqlStore, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    XCTAssertThrowsError(
      try sqlStore.writeLocally(
        [],
        writeTime: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0)
      ),
      "LocalStore.writeLocally must reject an empty mutations array in SQLite mode"
    )
    XCTAssertTrue(try sqlStore.mutationQueue.allMutationBatches().isEmpty)

    let memStore = LocalStore(memoryEagerGC: false, initialUser: User(uid: "u1"))
    XCTAssertThrowsError(
      try memStore.writeLocally(
        [],
        writeTime: FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0)
      ),
      "LocalStore.writeLocally must reject an empty mutations array in memory mode"
    )
    XCTAssertTrue(try memStore.mutationQueue.allMutationBatches().isEmpty)
  }

  // MARK: - P2-33: Zero-Byte Global BLOB and Re-Entrant withPreparedStatement

  func testP2_33_sqliteGetGlobalReturnsEmptyDataForZeroByteBlob() throws {
    let sqlite = try SQLitePersistence(fileURL: nil)
    defer { sqlite.close() }

    try sqlite.setGlobal(name: "empty", value: Data())
    let fetched = try sqlite.getGlobal(name: "empty")
    XCTAssertEqual(
      fetched,
      Data(),
      "getGlobal must return empty Data() rather than nil for a stored zero-byte BLOB"
    )
  }

  func testP2_33_sqliteWithPreparedStatementSupportsSafeReentrancyWithSameSQL() throws {
    let sqlite = try SQLitePersistence(fileURL: nil)
    defer { sqlite.close() }

    try sqlite.setGlobal(name: "a", value: Data([1]))
    try sqlite.setGlobal(name: "b", value: Data([2]))
    try sqlite.setGlobal(name: "c", value: Data([3]))

    let sql = "SELECT name FROM globals ORDER BY name ASC;"
    var outerNames: [String] = []
    var innerNames: [String] = []

    try sqlite.withPreparedStatement(sql) { outerStmt in
      while sqlite3_step(outerStmt) == SQLITE_ROW {
        if let ptr = sqlite3_column_text(outerStmt, 0) {
          outerNames.append(String(cString: ptr))
        }
        if outerNames.count == 1 {
          try sqlite.withPreparedStatement(sql) { innerStmt in
            while sqlite3_step(innerStmt) == SQLITE_ROW {
              if let innerPtr = sqlite3_column_text(innerStmt, 0) {
                innerNames.append(String(cString: innerPtr))
              }
            }
          }
        }
        if outerNames.count >= 10 {
          break
        }
      }
    }

    XCTAssertEqual(
      innerNames,
      ["a", "b", "c"],
      "Re-entrant withPreparedStatement call must iterate independently from row 0"
    )
    XCTAssertEqual(
      outerNames,
      ["a", "b", "c"],
      "Re-entrant withPreparedStatement with the same SQL must not reset or corrupt the outer active cursor"
    )
  }

  // MARK: - P2-34: nextMutationBatches Overflow Probe, BLOB Table DDL, Tombstone Skip, and Index LIMIT

  func testP2_34_nextMutationBatchesLimitOverflowDoesNotTrap() {
    assertCrashProbeExitsCleanly("sqlite-next-batches-limit-overflow")
  }

  func testP2_34_sqliteSchemaBlobTablesDoNotUseWithoutRowid() throws {
    let sqlite = try SQLitePersistence(fileURL: nil)
    defer { sqlite.close() }

    let namedQueriesDDL = try XCTUnwrap(
      sqlite.querySingleString(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'named_queries';"
      )
    )
    let globalsDDL = try XCTUnwrap(
      sqlite.querySingleString(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'globals';"
      )
    )

    XCTAssertFalse(
      namedQueriesDDL.uppercased().contains("WITHOUT ROWID"),
      "named_queries stores BLOB payloads and should be a standard rowid table"
    )
    XCTAssertFalse(
      globalsDDL.uppercased().contains("WITHOUT ROWID"),
      "globals stores BLOB payloads and should be a standard rowid table"
    )
  }

  func testP2_34_sqliteDeltaScansExcludeTombstonesAndIndexManagerPushesDownLimit() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    let t100 = FirestoreCore.Timestamp(seconds: 100, nanoseconds: 0)
    let t200 = FirestoreCore.Timestamp(seconds: 200, nanoseconds: 0)
    let liveDocs = (1 ... 20).map {
      makeFoundDoc(
        "items/d\($0)",
        fields: ["cat": .string("books"), "score": .integer(Int64($0))],
        versionSeconds: 200,
        readTimeSeconds: 200
      )
    }
    let tombstone = MutableDocument(
      key: DocumentKey(canonical: "items/tombstone"),
      state: .noDocument,
      version: t200,
      readTime: t200
    )
    try store.applyRemoteDocuments(liveDocs + [tombstone], snapshotVersion: t200)

    let trace = AuditSQLTraceCollector()
    sqlite.installSQLTrace { sql in
      trace.record(sql)
    }

    // 1. Verify delta collection and collection-group scans filter document_type = 1 and skip
    // tombstones.
    let colDelta = try store.backend.remoteDocumentCache.getDocumentsInCollection(
      ResourcePath(["items"]),
      sinceReadTime: t100
    )
    XCTAssertNil(
      colDelta[tombstone.key],
      "Delta collection scan should exclude tombstones (document_type = 1)"
    )
    let colDeltaSQL = trace.snapshot().first {
      $0.contains("FROM remote_documents") && $0.contains("collection_path")
    }
    XCTAssertTrue(
      colDeltaSQL?.replacingOccurrences(of: " ", with: "").contains("document_type=1") == true,
      "Delta collection scan SQL must filter document_type = 1 (sql=\(colDeltaSQL ?? "<none>"))"
    )

    trace.clear()
    let groupDelta = try store.backend.remoteDocumentCache.getDocumentsInCollectionGroup(
      "items",
      sinceReadTime: t100
    )
    XCTAssertNil(
      groupDelta[tombstone.key],
      "Delta collection-group scan should exclude tombstones (document_type = 1)"
    )
    let groupDeltaSQL = trace.snapshot().first {
      $0.contains("FROM remote_documents") && $0.contains("collection_group")
    }
    XCTAssertTrue(
      groupDeltaSQL?.replacingOccurrences(of: " ", with: "").contains("document_type=1") == true,
      "Delta collection-group scan SQL must filter document_type = 1 (sql=\(groupDeltaSQL ?? "<none>"))"
    )

    // 2. Verify SQLiteIndexManager applies SQL LIMIT pushdown for limited indexed queries.
    try store.addCompositeIndex(
      FieldIndex(
        collectionGroup: "items",
        segments: [
          FieldIndexSegment(fieldPath: FirestoreCore.FieldPath(["cat"]), kind: .ascending),
          FieldIndexSegment(fieldPath: FirestoreCore.FieldPath(["score"]), kind: .descending),
        ]
      )
    )
    _ = try store.backfillIndexes()

    trace.clear()
    let limitedQuery = FirestoreCore.Query(
      path: ResourcePath(["items"]),
      filters: [.field(FirestoreCore.FieldPath(["cat"]), .equal, .string("books"))],
      orderBy: [OrderBy(field: FirestoreCore.FieldPath(["score"]), direction: .descending)],
      limit: 3
    )
    let matchedKeys = try XCTUnwrap(
      store.backend.documentsMatchingIndex(for: limitedQuery.toTarget(), user: store.currentUser)
    )
    let indexSelectSQL = trace.snapshot().first { $0.contains("FROM index_entries") }
    XCTAssertTrue(
      indexSelectSQL?.uppercased().contains("LIMIT") == true,
      "SQLiteIndexManager.documentsMatchingIndex must push LIMIT into the index_entries SQL query (sql=\(indexSelectSQL ?? "<none>"))"
    )
    XCTAssertLessThanOrEqual(matchedKeys.count, 3)
  }

  // MARK: - P3-12: MemoryMutationQueue Batch Retention and SQLite -wal Backup Exclusion

  func testP3_12_memoryMutationQueueDoesNotRetainRemovedBatches() throws {
    let queue = MemoryMutationQueue()
    var added: [MutationBatch] = []
    for i in 1 ... 50 {
      let batch = try queue.addMutationBatch(
        localWriteTime: FirestoreCore.Timestamp(seconds: Int64(i), nanoseconds: 0),
        baseMutations: [],
        mutations: [
          .set(
            key: DocumentKey(canonical: "c/d\(i)"),
            data: ObjectValue(stringKeyed: ["payload": .string(String(repeating: "x",
                                                                      count: 1024))]),
            precondition: .none,
            transforms: []
          ),
        ]
      )
      added.append(batch)
    }

    // Acknowledge and remove the first 49 batches while leaving batch 50 pending.
    for batch in added.dropLast() {
      try queue.acknowledgeBatch(batch, streamToken: Data())
      try queue.removeMutationBatch(batch)
    }

    XCTAssertEqual(try queue.allMutationBatches().map(\.batchID), [50])

    // Reflect on internal storage to confirm removed batches 1...49 are no longer retained.
    var retainedBatchIDs: [Int32] = []
    func collectBatches(_ value: Any, depth: Int) {
      if depth > 4 { return }
      if let b = value as? MutationBatch {
        retainedBatchIDs.append(b.batchID)
        return
      }
      let mirror = Mirror(reflecting: value)
      for child in mirror.children {
        collectBatches(child.value, depth: depth + 1)
      }
    }
    collectBatches(queue, depth: 0)

    let staleRetained = retainedBatchIDs.filter { $0 < 50 }
    XCTAssertTrue(
      staleRetained.isEmpty,
      "MemoryMutationQueue retained \(staleRetained.count) acknowledged and removed batches in memory"
    )
  }

  func testP3_12_sqlitePersistenceExcludesLazilyCreatedWALFromBackup() throws {
    let tmpDir = try makeTempDir(prefix: "p3-12-wal-backup")
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let dbURL = tmpDir.appendingPathComponent("direct.sqlite3")
    let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
    let shmURL = URL(fileURLWithPath: dbURL.path + "-shm")

    // Instantiate SQLitePersistence directly (outside FirestoreFacade's directory-level exclusion).
    do {
      let persistence = try SQLitePersistence(fileURL: dbURL)
      defer { persistence.close() }
      try persistence.setGlobal(name: "k", value: Data([1, 2, 3]))

      XCTAssertEqual(
        try dbURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,
        true
      )
      XCTAssertTrue(FileManager.default.fileExists(atPath: walURL.path))
      XCTAssertEqual(
        try walURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,
        true,
        "Directly instantiated SQLitePersistence must exclude its -wal file from iCloud backup"
      )
      if FileManager.default.fileExists(atPath: shmURL.path) {
        XCTAssertEqual(
          try shmURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,
          true
        )
      }
    }

    // Remove the -wal and -shm sidecars and reopen to exercise lazy recreation on first write.
    try? FileManager.default.removeItem(at: walURL)
    try? FileManager.default.removeItem(at: shmURL)

    do {
      let reopened = try SQLitePersistence(fileURL: dbURL)
      defer { reopened.close() }
      try reopened.setGlobal(name: "k2", value: Data([4, 5, 6]))

      XCTAssertTrue(FileManager.default.fileExists(atPath: walURL.path))
      let hasBackupExcludeXattr: (URL) -> Bool = { url in
        getxattr(url.path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, 0) >= 0
      }
      XCTAssertTrue(
        hasBackupExcludeXattr(dbURL),
        "SQLitePersistence must explicitly set backup-exclusion xattr on the main SQLite file"
      )
      XCTAssertTrue(
        hasBackupExcludeXattr(walURL) || hasBackupExcludeXattr(tmpDir),
        "Lazily recreated -wal file (or its parent directory) must be explicitly excluded from iCloud backup"
      )
      if FileManager.default.fileExists(atPath: shmURL.path) {
        XCTAssertTrue(
          hasBackupExcludeXattr(shmURL) || hasBackupExcludeXattr(tmpDir),
          "Lazily recreated -shm file (or its parent directory) must be explicitly excluded from iCloud backup"
        )
      }
    }
  }
}
