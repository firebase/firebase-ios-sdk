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
import Foundation
import os
import XCTest

/// Representative port of shipping `firebase-ios-sdk/Firestore/Example/Tests/Integration/API/`
/// exercising ONLY `@testable import FirebaseFirestore` (public Swift + `@objc(FIR...)` API
/// surface)
/// against the live Cloud Firestore Emulator over `NWConnectionHTTP2Transport`.
final class PublicAPIIntegrationTests: XCTestCase {
  private var createdInstances: [Firestore] = []
  private var tempDirs: [URL] = []

  override func tearDown() async throws {
    for fs in createdInstances {
      try? await fs.terminate()
    }
    createdInstances.removeAll()
    for dir in tempDirs {
      try? FileManager.default.removeItem(at: dir)
    }
    tempDirs.removeAll()
  }

  private func resolvedBackend() throws -> (
    host: String,
    sslEnabled: Bool,
    defaultProjectID: String,
    defaultDatabaseID: String,
    isRemote: Bool
  ) {
    let env = ProcessInfo.processInfo.environment
    let dbID =
      (env["TARGET_DATABASE_ID"].flatMap { $0.isEmpty ? nil : $0 })
        ?? (env["DATABASE_ID"].flatMap { $0.isEmpty ? nil : $0 })
        ?? "(default)"
    if let backend = env["TARGET_BACKEND"]?.lowercased(), !backend.isEmpty, backend != "emulator" {
      let host: String
      switch backend {
      case "nightly":
        host = env["DATASTORE_HOST"] ?? "nam5-test-firestore.sandbox.googleapis.com"
      case "prod":
        host = env["DATASTORE_HOST"] ?? "firestore.googleapis.com"
      case "qa":
        host = env["DATASTORE_HOST"] ?? "staging-firestore.sandbox.googleapis.com"
      default:
        throw XCTSkip("Unsupported TARGET_BACKEND: \(backend)")
      }
      let pid = env["PROJECT_ID"] ?? (backend == "nightly" ? "firestore-sdk-nightly" : "test-db")
      return (host, true, pid, dbID, true)
    }
    guard let raw = env["FIRESTORE_EMULATOR_HOST"], !raw.isEmpty else {
      throw XCTSkip("FIRESTORE_EMULATOR_HOST or TARGET_BACKEND not set")
    }
    return (raw, false, "demo-pub-\(UUID().uuidString.prefix(8).lowercased())", dbID, false)
  }

  private func isRunningRemotely() -> Bool {
    (try? resolvedBackend().isRemote) ?? false
  }

  private func uniqueName(_ prefix: String) -> String {
    "\(prefix)-\(UUID().uuidString.prefix(8).lowercased())"
  }

  private func makeFirestore(projectID: String? = nil,
                             databaseID: String? = nil,
                             persistenceEnabled: Bool = true) throws -> Firestore {
    let backend = try resolvedBackend()
    let pid = projectID ?? backend.defaultProjectID
    let did = databaseID ?? backend.defaultDatabaseID
    let settings = FirestoreSettings()
    settings.host = backend.host
    settings.isSSLEnabled = backend.sslEnabled
    settings.isPersistenceEnabled = persistenceEnabled
    if persistenceEnabled {
      let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("fs-pub-int-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      settings.persistenceDirectoryURL = dir
      tempDirs.append(dir)
    }
    let fs = Firestore(projectID: pid, databaseID: did, settings: settings)
    createdInstances.append(fs)
    return fs
  }

  // MARK: - 1. Option A @objc(FIR...) Runtime Metadata & Selectors

  func testOptionAObjCRuntimeClassNamesAndSelectors() {
    XCTAssertEqual(NSStringFromClass(Firestore.self), "FIRFirestore")
    XCTAssertEqual(NSStringFromClass(FirestoreSettings.self), "FIRFirestoreSettings")
    XCTAssertEqual(NSStringFromClass(CollectionReference.self), "FIRCollectionReference")
    XCTAssertEqual(NSStringFromClass(DocumentReference.self), "FIRDocumentReference")
    XCTAssertEqual(NSStringFromClass(Query.self), "FIRQuery")
    XCTAssertEqual(NSStringFromClass(DocumentSnapshot.self), "FIRDocumentSnapshot")
    XCTAssertEqual(NSStringFromClass(QueryDocumentSnapshot.self), "FIRQueryDocumentSnapshot")
    XCTAssertEqual(NSStringFromClass(QuerySnapshot.self), "FIRQuerySnapshot")
    XCTAssertEqual(NSStringFromClass(SnapshotMetadata.self), "FIRSnapshotMetadata")
    XCTAssertEqual(NSStringFromClass(DocumentChange.self), "FIRDocumentChange")
    XCTAssertEqual(NSStringFromClass(FieldValue.self), "FIRFieldValue")
    XCTAssertEqual(NSStringFromClass(Filter.self), "FIRFilter")
    XCTAssertEqual(NSStringFromClass(WriteBatch.self), "FIRWriteBatch")
    XCTAssertEqual(NSStringFromClass(Transaction.self), "FIRTransaction")
    XCTAssertEqual(NSStringFromClass(TransactionOptions.self), "FIRTransactionOptions")
    XCTAssertEqual(NSStringFromClass(AggregateField.self), "FIRAggregateField")
    XCTAssertEqual(NSStringFromClass(AggregateQuery.self), "FIRAggregateQuery")
    XCTAssertEqual(NSStringFromClass(AggregateQuerySnapshot.self), "FIRAggregateQuerySnapshot")
    XCTAssertEqual(NSStringFromClass(LoadBundleTaskProgress.self), "FIRLoadBundleTaskProgress")

    let fs = Firestore(projectID: "demo-objc")
    XCTAssertTrue(fs.responds(to: NSSelectorFromString("collectionWithPath:")))
    XCTAssertTrue(fs.responds(to: NSSelectorFromString("documentWithPath:")))
    XCTAssertTrue(fs.responds(to: NSSelectorFromString("collectionGroupWithID:")))
    XCTAssertTrue(fs.responds(to: NSSelectorFromString("useEmulatorWithHost:port:")))
    XCTAssertTrue(fs.responds(to: NSSelectorFromString("batch")))

    let col = fs.collection("cities")
    XCTAssertTrue(col.responds(to: NSSelectorFromString("documentWithAutoID")))
    XCTAssertTrue(col.responds(to: NSSelectorFromString("documentWithPath:")))
    XCTAssertTrue(col.responds(to: NSSelectorFromString("queryWhereField:isEqualTo:")))
    XCTAssertTrue(col.responds(to: NSSelectorFromString("queryOrderedByField:descending:")))
    XCTAssertTrue(col.responds(to: NSSelectorFromString("queryLimitedTo:")))
    XCTAssertTrue(col.responds(to: NSSelectorFromString("queryLimitedToLast:")))

    XCTAssertTrue(FieldValue.responds(to: NSSelectorFromString("fieldValueForDelete")))
    XCTAssertTrue(FieldValue.responds(to: NSSelectorFromString("fieldValueForServerTimestamp")))
    XCTAssertTrue(FieldValue.responds(to: NSSelectorFromString("fieldValueForArrayUnion:")))
    XCTAssertTrue(FieldValue.responds(to: NSSelectorFromString("fieldValueForIntegerIncrement:")))
    XCTAssertTrue(AggregateField.responds(to: NSSelectorFromString("aggregateFieldForCount")))
    XCTAssertTrue(AggregateField.responds(to: NSSelectorFromString("aggregateFieldForSumOfField:")))
    XCTAssertTrue(AggregateField
      .responds(to: NSSelectorFromString("aggregateFieldForAverageOfField:")))
  }

  // MARK: - 2. CRUD, Merge, MergeFields, Dotted Update, Delete, Types (FIRDatabaseTests / FIRTypeTests / FIRFieldsTests)

  func testCRUDMergeMergeFieldsDottedUpdateAndDelete() async throws {
    let db = try makeFirestore()
    let colName = uniqueName("cities")
    let col = db.collection(colName)
    let doc = col.document("sf")

    XCTAssertEqual(doc.documentID, "sf")
    XCTAssertEqual(doc.path, "\(colName)/sf")
    XCTAssertEqual(doc.parent.collectionID, colName)
    XCTAssertEqual(col.document().documentID.count, 20)

    // Non-existent doc
    let missing = try await doc.getDocument(source: .server)
    XCTAssertFalse(missing.exists)
    XCTAssertNil(missing.data())

    // Updating non-existent doc fails with NOT_FOUND
    do {
      try await doc.updateData(["name": "San Francisco"])
      XCTFail("Expected updateData on missing document to fail")
    } catch let err as NSError {
      XCTAssertEqual(err.domain, FirestoreErrorDomain)
      XCTAssertEqual(err.code, FirestoreErrorCode.notFound.rawValue)
    }

    // Set + overwrite
    try await doc.setData([
      "name": "San Francisco",
      "state": "CA",
      "meta": ["population": 800_000, "coastal": true],
    ])
    let snap1 = try await doc.getDocument(source: .server)
    XCTAssertTrue(snap1.exists)
    XCTAssertEqual(snap1["name"] as? String, "San Francisco")
    XCTAssertEqual(snap1["meta.population"] as? Int64, 800_000)
    XCTAssertEqual(snap1["meta.coastal"] as? Bool, true)

    // Merge: true preserves untouched fields
    try await doc.setData(["country": "USA", "meta": ["population": 870_000]], merge: true)
    let snap2 = try await doc.getDocument(source: .server)
    XCTAssertEqual(snap2["name"] as? String, "San Francisco")
    XCTAssertEqual(snap2["country"] as? String, "USA")
    XCTAssertEqual(snap2["meta.population"] as? Int64, 870_000)
    XCTAssertEqual(snap2["meta.coastal"] as? Bool, true)

    // MergeFields updates only specified fields
    try await doc.setData(
      ["name": "Ignored", "state": "California", "extra": 123],
      mergeFields: ["state"]
    )
    let snap3 = try await doc.getDocument(source: .server)
    XCTAssertEqual(snap3["name"] as? String, "San Francisco")
    XCTAssertEqual(snap3["state"] as? String, "California")
    XCTAssertNil(snap3["extra"])

    // Dotted updateData + FieldPath with literal dot + FieldValue.delete()
    try await doc.updateData([
      "meta.population": 880_000,
      FieldPath(["a.b", "c"]): "literal-dot",
      "country": FieldValue.delete(),
    ])
    let snap4 = try await doc.getDocument(source: .server)
    XCTAssertEqual(snap4["meta.population"] as? Int64, 880_000)
    XCTAssertEqual(snap4[FieldPath(["a.b", "c"])] as? String, "literal-dot")
    XCTAssertNil(snap4["country"])

    // Delete
    try await doc.delete()
    let deleted = try await doc.getDocument(source: .server)
    XCTAssertFalse(deleted.exists)
  }

  func testAllFirestoreValueTypesRoundTrip() async throws {
    let db = try makeFirestore()
    let otherCol = uniqueName("other")
    let otherRef = db.collection(otherCol).document("target")
    let doc = db.collection(uniqueName("types")).document("all")
    let ts = Timestamp(seconds: 1_700_000_123, nanoseconds: 456_000_000)
    let bytes = Data([0x00, 0x01, 0xFE, 0xFF])
    let gp = GeoPoint(latitude: 37.7749, longitude: -122.4194)
    let vec = FieldValue.vector([1.5, -2.25, 3.0])

    try await doc.setData([
      "nullVal": NSNull(),
      "boolTrue": true,
      "boolFalse": false,
      "intVal": Int64(42),
      "doubleVal": 3.14159,
      "stringVal": "hello 🌍",
      "bytesVal": bytes,
      "timestampVal": ts,
      "geoVal": gp,
      "refVal": otherRef,
      "vecVal": vec,
      "arrayVal": [1, "two", true, NSNull()],
      "nestedMap": ["k": "v"],
    ])

    let snap = try await doc.getDocument(source: .server)
    XCTAssertTrue(snap["nullVal"] is NSNull)
    XCTAssertEqual(snap["boolTrue"] as? Bool, true)
    XCTAssertEqual(snap["boolFalse"] as? Bool, false)
    XCTAssertEqual(snap["intVal"] as? Int64, 42)
    XCTAssertEqual(snap["doubleVal"] as? Double ?? 0, 3.14159, accuracy: 1e-9)
    XCTAssertEqual(snap["stringVal"] as? String, "hello 🌍")
    XCTAssertEqual(snap["bytesVal"] as? Data, bytes)
    XCTAssertEqual(snap["timestampVal"] as? Timestamp, ts)
    XCTAssertEqual(snap["geoVal"] as? GeoPoint, gp)
    XCTAssertEqual((snap["refVal"] as? DocumentReference)?.path, "\(otherCol)/target")
    XCTAssertEqual((snap["vecVal"] as? VectorValue)?.array, [1.5, -2.25, 3.0])
    XCTAssertEqual(snap["nestedMap.k"] as? String, "v")
  }

  // MARK: - 3. WriteBatch (FIRWriteBatchTests)

  func testWriteBatchAtomicCommitAndFailure() async throws {
    let db = try makeFirestore()
    let col = db.collection(uniqueName("batches"))
    let d1 = col.document("d1")
    let d2 = col.document("d2")
    let d3 = col.document("d3")

    // Empty batch succeeds
    try await db.batch().commit()

    // Seed d2 & d3
    try await d2.setData(["v": 1, "keep": true])
    try await d3.setData(["bye": true])

    let batch = db.batch()
    batch.setData(["created": true], forDocument: d1)
    batch.setData(["v": 2], forDocument: d2, merge: true)
    batch.updateData(["extra": "ok"], forDocument: d2)
    batch.deleteDocument(d3)
    try await batch.commit()

    let s1 = try await d1.getDocument(source: .server)
    let s2 = try await d2.getDocument(source: .server)
    let s3 = try await d3.getDocument(source: .server)
    XCTAssertEqual(s1["created"] as? Bool, true)
    XCTAssertEqual(s2["v"] as? Int64, 2)
    XCTAssertEqual(s2["keep"] as? Bool, true)
    XCTAssertEqual(s2["extra"] as? String, "ok")
    XCTAssertFalse(s3.exists)

    // Atomic failure when updating missing doc in batch
    let badBatch = db.batch()
    badBatch.setData(["shouldNotCommit": true], forDocument: d1)
    badBatch.updateData(["x": 1], forDocument: col.document("does-not-exist"))
    do {
      try await badBatch.commit()
      XCTFail("Expected failing batch to throw")
    } catch let err as NSError {
      XCTAssertEqual(err.domain, FirestoreErrorDomain)
      XCTAssertEqual(err.code, FirestoreErrorCode.notFound.rawValue)
    }
    let s1After = try await d1.getDocument(source: .server)
    XCTAssertNil(s1After["shouldNotCommit"])
  }

  // MARK: - 4. Transactions (FIRDatabaseTests transaction slice)

  func testTransactionReadModifyWriteAndReadAfterWriteGuard() async throws {
    let db = try makeFirestore()
    let counterCol = db.collection(uniqueName("counters"))
    let counterRef = counterCol.document("c1")
    let logRef = counterCol.document("log")
    try await counterRef.setData(["count": 10])

    let newCount: Int64 = try await db.runTransaction { tx in
      let snap = try await tx.getDocument(counterRef)
      let current = (snap["count"] as? Int64) ?? 0
      let updated = current + 5
      tx.updateData(["count": updated], forDocument: counterRef)
      tx.setData(["last": updated], forDocument: logRef)
      return updated
    }
    XCTAssertEqual(newCount, 15)

    let afterCounter = try await counterRef.getDocument(source: .server)
    let afterLog = try await logRef.getDocument(source: .server)
    XCTAssertEqual(afterCounter["count"] as? Int64, 15)
    XCTAssertEqual(afterLog["last"] as? Int64, 15)

    // Read-after-write inside transaction must throw invalidArgument
    do {
      _ = try await db.runTransaction(withOptions: TransactionOptions(maxAttempts: 1)) { tx in
        tx.setData(["x": 1], forDocument: logRef)
        _ = try await tx.getDocument(counterRef)
        return 0
      }
      XCTFail("Expected read-after-write to fail")
    } catch let err as NSError {
      XCTAssertEqual(err.domain, FirestoreErrorDomain)
      XCTAssertEqual(err.code, FirestoreErrorCode.invalidArgument.rawValue)
    }
  }

  // MARK: - 5. FieldValue Transforms & ServerTimestampBehavior (FIRArrayTransform / FIRNumericTransform / FIRServerTimestampTests)

  func testFieldValueTransformsAndServerTimestampBehaviors() async throws {
    let db = try makeFirestore()
    let doc = db.collection(uniqueName("transforms")).document("t1")

    try await doc.setData([
      "tags": ["a", "b"],
      "count": 10,
      "score": 1.5,
      "ts": FieldValue.serverTimestamp(),
    ])
    let s1 = try await doc.getDocument(source: .server)
    let firstTS = try XCTUnwrap(s1["ts"] as? Timestamp)
    XCTAssertGreaterThan(firstTS.seconds, 1_500_000_000)

    try await doc.updateData([
      "tags": FieldValue.arrayUnion(["b", "c", "d"]),
      "count": FieldValue.increment(Int64(5)),
      "score": FieldValue.increment(2.25),
    ])
    let s2 = try await doc.getDocument(source: .server)
    XCTAssertEqual(s2["tags"] as? [String], ["a", "b", "c", "d"])
    XCTAssertEqual(s2["count"] as? Int64, 15)
    XCTAssertEqual(s2["score"] as? Double ?? 0, 3.75, accuracy: 1e-9)

    try await doc.updateData([
      "tags": FieldValue.arrayRemove(["b", "d"]),
    ])
    let s3 = try await doc.getDocument(source: .server)
    XCTAssertEqual(s3["tags"] as? [String], ["a", "c"])

    // Verify ServerTimestampBehavior (.none / .estimate / .previous) while offline!
    try await db.disableNetwork()
    doc.updateData(["ts": FieldValue.serverTimestamp()], completion: nil)
    try await Task.sleep(nanoseconds: 100_000_000)

    let pendingSnap = try await doc.getDocument(source: .cache)
    XCTAssertTrue(pendingSnap.metadata.hasPendingWrites)
    XCTAssertTrue(pendingSnap.get("ts", serverTimestampBehavior: .none) is NSNull)
    let estimated = pendingSnap.get("ts", serverTimestampBehavior: .estimate) as? Timestamp
    XCTAssertNotNil(estimated)
    let previous = pendingSnap.get("ts", serverTimestampBehavior: .previous) as? Timestamp
    XCTAssertEqual(previous, firstTS)

    try await db.enableNetwork()
    try await db.waitForPendingWrites()
    let committedSnap = try await doc.getDocument(source: .server)
    let secondTS = try XCTUnwrap(committedSnap["ts"] as? Timestamp)
    XCTAssertGreaterThanOrEqual(secondTS, firstTS)
  }

  // MARK: - 6. Queries, Composite Filters, CollectionGroup & Cursors (FIRQueryTests / FIRCursorTests)

  func testQueriesFiltersCollectionGroupAndCursors() async throws {
    let db = try makeFirestore()
    let col = db.collection(uniqueName("cities"))
    let remote = isRunningRemotely()

    let seed: [(String, [String: Any])] = [
      ("sf", ["name": "San Francisco", "state": "CA", "pop": 870, "tags": ["west", "tech"]]),
      ("la", ["name": "Los Angeles", "state": "CA", "pop": 3900, "tags": ["west", "film"]]),
      ("nyc", ["name": "New York", "state": "NY", "pop": 8400, "tags": ["east", "finance"]]),
      ("bos", ["name": "Boston", "state": "MA", "pop": 680, "tags": ["east", "tech"]]),
      ("sea", ["name": "Seattle", "state": "WA", "pop": 740, "tags": ["west", "tech"]]),
    ]
    let batch = db.batch()
    for (id, data) in seed {
      batch.setData(data, forDocument: col.document(id))
    }
    try await batch.commit()

    // Filter + order + limit (requires composite index on production)
    if !remote {
      let westTech = try await col
        .whereField("tags", arrayContains: "tech")
        .order(by: "pop", descending: true)
        .getDocuments(source: .server)
      XCTAssertEqual(westTech.documents.map(\.documentID), ["sf", "sea", "bos"])

      // Composite OR filter with orderBy (requires composite index on production)
      let caOrNy = try await col
        .whereFilter(
          Filter.orFilter([
            Filter.whereField("state", isEqualTo: "NY"),
            Filter.whereField("state", isEqualTo: "MA"),
          ])
        )
        .order(by: "pop")
        .getDocuments(source: .server)
      XCTAssertEqual(caOrNy.documents.map(\.documentID), ["bos", "nyc"])
    } else {
      let westTech = try await col
        .whereField("tags", arrayContains: "tech")
        .getDocuments(source: .server)
      XCTAssertEqual(Set(westTech.documents.map(\.documentID)), ["sf", "sea", "bos"])

      let caOrNy = try await col
        .whereFilter(
          Filter.orFilter([
            Filter.whereField("state", isEqualTo: "NY"),
            Filter.whereField("state", isEqualTo: "MA"),
          ])
        )
        .getDocuments(source: .server)
      XCTAssertEqual(Set(caOrNy.documents.map(\.documentID)), ["bos", "nyc"])
    }

    // `in` and `arrayContainsAny`
    let inStates = try await col
      .whereField("state", in: ["WA", "NY"])
      .getDocuments(source: .server)
    XCTAssertEqual(Set(inStates.documents.map(\.documentID)), ["sea", "nyc"])

    // limit(toLast:)
    let top2Asc = try await col
      .order(by: "pop")
      .limit(toLast: 2)
      .getDocuments(source: .server)
    XCTAssertEqual(top2Asc.documents.map(\.documentID), ["la", "nyc"])

    // Cursor pagination with start(afterDocument:) and end(at:)
    let page1 = try await col.order(by: "pop").limit(to: 2).getDocuments(source: .server)
    XCTAssertEqual(page1.documents.map(\.documentID), ["bos", "sea"])
    let page2 = try await col.order(by: "pop").start(afterDocument: page1.documents.last!)
      .limit(to: 2).getDocuments(source: .server)
    XCTAssertEqual(page2.documents.map(\.documentID), ["sf", "la"])
    let bounded = try await col.order(by: "pop").start(at: [740]).end(before: [3900])
      .getDocuments(source: .server)
    XCTAssertEqual(bounded.documents.map(\.documentID), ["sea", "sf"])

    // Document ID filter
    let byID = try await col
      .whereField(FieldPath.documentID(), in: ["sf", "bos"])
      .getDocuments(source: .server)
    XCTAssertEqual(Set(byID.documents.map(\.documentID)), ["sf", "bos"])

    // Collection group query across subcollections (unindexed CG orderBy requires single-field CG
    // exemption on prod)
    let cgName = uniqueName("landmarks")
    let sub1 = col.document("sf").collection(cgName).document("ggb")
    let sub2 = col.document("nyc").collection(cgName).document("sol")
    try await sub1.setData(["name": "Golden Gate", "kind": "bridge"])
    try await sub2.setData(["name": "Statue of Liberty", "kind": "monument"])

    if !remote {
      let allLandmarks = try await db.collectionGroup(cgName)
        .order(by: "name")
        .getDocuments(source: .server)
      XCTAssertEqual(allLandmarks.documents.map(\.documentID), ["ggb", "sol"])
    } else {
      let allLandmarks = try await db.collectionGroup(cgName)
        .getDocuments(source: .server)
      XCTAssertEqual(Set(allLandmarks.documents.map(\.documentID)), ["ggb", "sol"])
    }
  }

  // MARK: - 7. FirestoreSource & Real-Time Listeners / AsyncSequence (FIRFirestoreSourceTests / FIRListenerRegistrationTests)

  func testFirestoreSourceAndRealtimeSnapshotsAsyncStream() async throws {
    let db = try makeFirestore()
    let streamCol = uniqueName("stream_items")
    let col = db.collection(streamCol)
    let doc = col.document("item1")

    // Cache miss throws unavailable
    do {
      _ = try await doc.getDocument(source: .cache)
      XCTFail("Expected cache miss to throw unavailable")
    } catch let err as NSError {
      XCTAssertEqual(err.domain, FirestoreErrorDomain)
      XCTAssertEqual(err.code, FirestoreErrorCode.unavailable.rawValue)
    }

    // Listen via AsyncThrowingStream on a second client pointing at same project/database
    let db2 = try makeFirestore(
      projectID: db.databaseID.projectID,
      databaseID: db.databaseID.databaseID,
      persistenceEnabled: false
    )
    if #available(macOS 15.0, iOS 18.0, tvOS 18.0, visionOS 2.0, *) {
      let streamTask = Task<[Int64], any Error> {
        var observed: [Int64] = []
        for try await snap in db2.collection(streamCol).order(by: "seq").snapshots {
          let seqs = snap.documents.compactMap { $0["seq"] as? Int64 }
          if !seqs.isEmpty {
            observed = seqs
            if seqs == [1, 2] { break }
          }
        }
        return observed
      }
      defer { streamTask.cancel() }

      try await Task.sleep(nanoseconds: 200_000_000)
      try await col.document("a").setData(["seq": 1])
      try await col.document("b").setData(["seq": 2])
      let observed = try await withThrowingTaskGroup(of: [Int64].self) { group in
        group.addTask { try await streamTask.value }
        group.addTask {
          try await Task.sleep(nanoseconds: 10_000_000_000)
          throw NSError(
            domain: "PublicAPIIntegrationTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for snapshots AsyncSequence"]
          )
        }
        let result = try await group.next() ?? []
        group.cancelAll()
        return result
      }
      XCTAssertEqual(observed, [1, 2])
    } else {
      try await col.document("a").setData(["seq": 1])
      try await col.document("b").setData(["seq": 2])
    }

    // Populate cache then go offline: .cache and .default succeed, .server fails with unavailable
    let onlineSnap = try await col.document("a").getDocument(source: .server)
    XCTAssertFalse(onlineSnap.metadata.isFromCache)

    try await db.disableNetwork()
    let cachedSnap = try await col.document("a").getDocument(source: .cache)
    XCTAssertTrue(cachedSnap.metadata.isFromCache)
    XCTAssertEqual(cachedSnap["seq"] as? Int64, 1)

    let defaultOfflineSnap = try await col.document("a").getDocument(source: .default)
    XCTAssertTrue(defaultOfflineSnap.metadata.isFromCache)

    do {
      _ = try await col.document("a").getDocument(source: .server)
      XCTFail("Expected .server get while offline to throw unavailable")
    } catch let err as NSError {
      XCTAssertEqual(err.domain, FirestoreErrorDomain)
      XCTAssertEqual(err.code, FirestoreErrorCode.unavailable.rawValue)
    }
    try await db.enableNetwork()
  }

  // MARK: - 8. Aggregates & Bundles (FIRAggregateTests / FIRBundlesTests)

  func testAggregateQueryAndBundlesPublicAPI() async throws {
    let db = try makeFirestore()
    let col = db.collection(uniqueName("sales"))
    let remote = isRunningRemotely()
    try await col.document("s1").setData(["region": "west", "amount": 10])
    try await col.document("s2").setData(["region": "west", "amount": 20])
    try await col.document("s3").setData(["region": "west", "amount": 30])
    try await col.document("s4").setData(["region": "east", "amount": 999])

    let westQuery = col.whereField("region", isEqualTo: "west")
    let countSnap = try await westQuery.count.getAggregation(source: .server)
    XCTAssertEqual(countSnap.count, NSNumber(value: 3))

    let sumField = AggregateField.sum("amount")
    let avgField = AggregateField.average("amount")
    // Filtered sum/avg requires a composite index on production; unfiltered sum/avg uses the
    // single-field index.
    let aggQuery = remote ? col : westQuery
    let aggSnap = try await aggQuery
      .aggregate([.count(), sumField, avgField])
      .getAggregation(source: .server)
    if remote {
      XCTAssertEqual(aggSnap.count, NSNumber(value: 4))
      XCTAssertEqual(aggSnap.value(forField: sumField) as? Int64, 1059)
      XCTAssertEqual(aggSnap.value(forField: avgField) as? Double ?? 0, 264.75, accuracy: 1e-9)
    } else {
      XCTAssertEqual(aggSnap.count, NSNumber(value: 3))
      XCTAssertEqual(aggSnap.value(forField: sumField) as? Int64, 60)
      XCTAssertEqual(aggSnap.value(forField: avgField) as? Double ?? 0, 20.0, accuracy: 1e-9)
    }

    // Public loadBundle + getQuery(named:)
    let pid = db.databaseID.projectID
    let did = db.databaseID.databaseID
    func frame(_ json: String) -> Data {
      let bytes = Data(json.utf8)
      return Data("\(bytes.count)".utf8) + bytes
    }
    let namedQueryJSON =
      "{\"namedQuery\":{\"name\":\"featured\",\"readTime\":\"2026-01-01T00:00:05Z\","
        + "\"bundledQuery\":{\"parent\":\"projects/\(pid)/databases/\(did)/documents\","
        + "\"structuredQuery\":{\"from\":[{\"collectionId\":\"articles\"}]},"
        + "\"limitType\":\"FIRST\"}}}"
    let docMetaJSON =
      "{\"documentMetadata\":{\"name\":\"projects/\(pid)/databases/\(did)/documents/articles/a1\","
        + "\"readTime\":\"2026-01-01T00:00:05Z\",\"exists\":true,\"queries\":[\"featured\"]}}"
    let docJSON =
      "{\"document\":{\"name\":\"projects/\(pid)/databases/\(did)/documents/articles/a1\","
        + "\"fields\":{\"title\":{\"stringValue\":\"Swift Native\"}},"
        + "\"createTime\":\"2026-01-01T00:00:01Z\",\"updateTime\":\"2026-01-01T00:00:04Z\"}}"
    let body = frame(namedQueryJSON) + frame(docMetaJSON) + frame(docJSON)
    let metaJSON =
      "{\"metadata\":{\"id\":\"pub-bundle-1\",\"createTime\":\"2026-01-01T00:00:05Z\","
        + "\"version\":1,\"totalDocuments\":1,\"totalBytes\":\(body.count)}}"
    let bundleData = frame(metaJSON) + body

    let progress = try await db.loadBundle(bundleData)
    XCTAssertEqual(progress.state, .success)
    XCTAssertEqual(progress.documentsLoaded, 1)

    let rawNamedQ = await db.getQuery(named: "featured")
    let namedQ = try XCTUnwrap(rawNamedQ)
    let cachedDocs = try await namedQ.getDocuments(source: .cache)
    XCTAssertEqual(cachedDocs.count, 1)
    XCTAssertEqual(cachedDocs.documents.first?["title"] as? String, "Swift Native")
  }

  // MARK: - 9. Direct FirestoreValue Codable Support (@DocumentID, @ServerTimestamp, @ExplicitNull)

  private struct Address: Codable, Equatable, Sendable {
    var city: String
    var zipCode: Int
  }

  private struct Player: Codable, Equatable, Sendable {
    @DocumentID var id: String?
    var displayName: String
    var health: Int64
    var ratio: Double
    var location: GeoPoint
    var embedding: VectorValue
    var avatarBytes: Data
    var address: Address
    @ExplicitNull var nickname: String?
    @ServerTimestamp var createdAt: Date?
  }

  func testDirectCodableRoundTripWithPropertyWrappers() async throws {
    let db = try makeFirestore()
    let col = db.collection(uniqueName("players"))

    let input = Player(
      id: "ignored-on-write",
      displayName: "Ada",
      health: 100,
      ratio: 0.75,
      location: GeoPoint(latitude: 51.5074, longitude: -0.1278),
      embedding: VectorValue([0.1, 0.2, 0.3]),
      avatarBytes: Data([0xDE, 0xAD, 0xBE, 0xEF]),
      address: Address(city: "London", zipCode: 10001),
      nickname: nil,
      createdAt: nil
    )

    let ref = try col.addDocument(from: input)
    try await db.waitForPendingWrites()

    // Verify @DocumentID was NOT written as a field, @ExplicitNull WAS written as NSNull, and
    // @ServerTimestamp resolved.
    let rawSnap = try await ref.getDocument(source: .server)
    XCTAssertNil(rawSnap["id"])
    XCTAssertTrue(rawSnap["nickname"] is NSNull)
    XCTAssertTrue(rawSnap["createdAt"] is Timestamp)

    let decoded = try await ref.getDocument(as: Player.self, source: .server)
    XCTAssertEqual(decoded.id, ref.documentID)
    XCTAssertEqual(decoded.displayName, "Ada")
    XCTAssertEqual(decoded.health, 100)
    XCTAssertEqual(decoded.ratio, 0.75, accuracy: 1e-9)
    XCTAssertEqual(decoded.location, input.location)
    XCTAssertEqual(decoded.embedding, input.embedding)
    XCTAssertEqual(decoded.avatarBytes, input.avatarBytes)
    XCTAssertEqual(decoded.address, input.address)
    XCTAssertNil(decoded.nickname)
    XCTAssertNotNil(decoded.createdAt)

    // Snake-case encoding/decoding strategy
    struct Profile: Codable, Equatable {
      var firstName: String
      var loginCount: Int
    }
    let snakeEnc = Firestore.Encoder()
    snakeEnc.keyEncodingStrategy = .convertToSnakeCase
    let snakeDec = Firestore.Decoder()
    snakeDec.keyDecodingStrategy = .convertFromSnakeCase

    let profRef = db.collection(uniqueName("profiles")).document("p1")
    try profRef.setData(from: Profile(firstName: "Grace", loginCount: 7), encoder: snakeEnc)
    try await db.waitForPendingWrites()
    let rawProf = try await profRef.getDocument(source: .server)
    XCTAssertEqual(rawProf["first_name"] as? String, "Grace")
    XCTAssertEqual(rawProf["login_count"] as? Int64, 7)
    let decodedProf = try await profRef.getDocument(
      as: Profile.self,
      decoder: snakeDec,
      source: .server
    )
    XCTAssertEqual(decodedProf, Profile(firstName: "Grace", loginCount: 7))

    // @DocumentID ignores conflicting fields and populates from document reference (matching
    // shipping SDK)
    let conflictRef = col.document("conflict")
    try await conflictRef.setData([
      "id": "real-field-conflict",
      "displayName": "Bad",
      "health": 1,
      "ratio": 1.0,
      "location": GeoPoint(latitude: 0, longitude: 0),
      "embedding": VectorValue([1.0]),
      "avatarBytes": Data(),
      "address": ["city": "X", "zipCode": 1],
      "nickname": NSNull(),
      "createdAt": NSNull(),
    ])
    let decodedConflict = try await conflictRef.getDocument(as: Player.self, source: .server)
    XCTAssertEqual(decodedConflict.id, "conflict")
  }

  // MARK: - 10. Live Production Security Rules PERMISSION_DENIED Enforcement

  func testProductionSecurityRulesPermissionDeniedAcrossAllRPCs() async throws {
    let env = ProcessInfo.processInfo.environment
    guard env["TARGET_BACKEND"]?.lowercased() == "prod",
          env["DATABASE_ID"] == "swift-rewrite-test"
    else {
      throw XCTSkip(
        "Requires TARGET_BACKEND=prod and DATABASE_ID=swift-rewrite-test with restricted sub-path rules"
      )
    }

    let db = try makeFirestore()
    let deniedCol = db.collection("swift_rewrite_denied")
    let deniedDoc = deniedCol.document(uniqueName("doc"))
    let authOnlyDoc = db.collection("swift_rewrite_auth_only").document(uniqueName("doc"))

    // 1. Server read -> PERMISSION_DENIED
    do {
      _ = try await deniedDoc.getDocument(source: .server)
      XCTFail("Expected server read on denied path to throw permissionDenied")
    } catch let err as NSError {
      XCTAssertEqual(err.domain, FirestoreErrorDomain)
      XCTAssertEqual(err.code, FirestoreErrorCode.permissionDenied.rawValue)
    }

    // 2. WriteStream setData -> PERMISSION_DENIED + local optimistic cache rolled back
    do {
      try await deniedDoc.setData(["secret": "should-be-rejected"])
      XCTFail("Expected setData on denied path to throw permissionDenied")
    } catch let err as NSError {
      XCTAssertEqual(err.domain, FirestoreErrorDomain)
      XCTAssertEqual(err.code, FirestoreErrorCode.permissionDenied.rawValue)
    }
    do {
      _ = try await deniedDoc.getDocument(source: .cache)
      XCTFail("Expected rolled-back denied write to be absent from cache")
    } catch let err as NSError {
      XCTAssertEqual(err.domain, FirestoreErrorDomain)
      XCTAssertEqual(err.code, FirestoreErrorCode.unavailable.rawValue)
    }

    // 3. WatchStream listener -> PERMISSION_DENIED without breaking sibling allowed listener
    let allowedDoc = db.collection(uniqueName("allowed")).document("ok")
    try await allowedDoc.setData(["ok": true])

    let deniedExp = expectation(description: "denied listener error")
    let deniedReg = deniedDoc.addSnapshotListener { snap, err in
      XCTAssertNil(snap)
      let nsErr = err as NSError?
      XCTAssertEqual(nsErr?.domain, FirestoreErrorDomain)
      XCTAssertEqual(nsErr?.code, FirestoreErrorCode.permissionDenied.rawValue)
      deniedExp.fulfill()
    }
    await fulfillment(of: [deniedExp], timeout: 15.0)
    deniedReg.remove()

    let allowedSnap = try await allowedDoc.getDocument(source: .server)
    XCTAssertEqual(allowedSnap["ok"] as? Bool, true)

    // 4. Transaction -> PERMISSION_DENIED (permanent error, single attempt)
    let txAttempts = OSAllocatedUnfairLock(initialState: 0)
    do {
      _ = try await db.runTransaction(withOptions: TransactionOptions(maxAttempts: 3)) { tx in
        txAttempts.withLock { $0 += 1 }
        _ = try await tx.getDocument(deniedDoc)
        return 0
      }
      XCTFail("Expected transaction on denied path to throw permissionDenied")
    } catch let err as NSError {
      XCTAssertEqual(err.domain, FirestoreErrorDomain)
      XCTAssertEqual(err.code, FirestoreErrorCode.permissionDenied.rawValue)
    }
    XCTAssertEqual(
      txAttempts.withLock { $0 },
      1,
      "Permanent PERMISSION_DENIED should not retry transaction"
    )

    // 5. RunAggregationQuery -> PERMISSION_DENIED
    do {
      _ = try await deniedCol.count.getAggregation(source: .server)
      XCTFail("Expected aggregation on denied path to throw permissionDenied")
    } catch let err as NSError {
      XCTAssertEqual(err.domain, FirestoreErrorDomain)
      XCTAssertEqual(err.code, FirestoreErrorCode.permissionDenied.rawValue)
    }

    // 6. Auth-required path without auth token -> PERMISSION_DENIED
    do {
      _ = try await authOnlyDoc.getDocument(source: .server)
      XCTFail("Expected unauthenticated read on auth-only path to throw permissionDenied")
    } catch let err as NSError {
      XCTAssertEqual(err.domain, FirestoreErrorDomain)
      XCTAssertEqual(err.code, FirestoreErrorCode.permissionDenied.rawValue)
    }
  }
}
