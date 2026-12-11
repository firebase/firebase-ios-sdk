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

import FirebaseCore
@testable import FirebaseFirestore
import FirebaseSwiftFirestoreObjCExceptionCatcher
import Foundation

// TODO: Clean up `@_exported import XCTest` once the 8 shipping Swift integration test files under
// `Firestore/Swift/Tests/Integration/` add explicit `import XCTest` statements instead of relying
// on the Xcode/CocoaPods ObjC bridging header.
@_exported import XCTest

enum FSTBackendEdition: Int {
  case standard
  case enterprise
}

enum FSTTargetBackend: Int {
  case prod
  case nightly
  case emulator
  case qa
}

enum FSTExceptionCatcher {
  static func catchException(_ block: @escaping () -> Void) throws {
    var err: NSError?
    if !fst_catch_objc_exception(block, &err) {
      throw err ?? NSError(domain: "NSException", code: -114, userInfo: nil)
    }
  }
}

enum FSTNSExceptionUtil {
  static func testForException(_ block: @escaping () -> Any,
                               reasonContains expected: String) -> Bool {
    var err: NSError?
    let succeeded = fst_catch_objc_exception({ _ = block() }, &err)
    guard !succeeded, let err else { return false }
    let reason = (err.userInfo["ExceptionReason"] as? String) ?? err.localizedDescription
    return reason.contains(expected)
  }
}

final class FSTEventAccumulator<EventType: AnyObject>: NSObject, @unchecked Sendable {
  private weak var testCase: XCTestCase?
  private let lock = NSLock()
  private var events: [EventType] = []
  private var maxEvents = 0
  private var expectation: XCTestExpectation?
  private var rejectAdditionalEvents = false

  init(forTest testCase: XCTestCase) {
    self.testCase = testCase
    super.init()
  }

  static func accumulator(forTest testCase: XCTestCase) -> FSTEventAccumulator<EventType> {
    FSTEventAccumulator(forTest: testCase)
  }

  var valueEventHandler: (EventType?, Error?) -> Void {
    return { [weak self] value, error in
      guard let self else { return }
      if let error {
        XCTFail("Unexpected error in event accumulator: \(error)")
        return
      }
      guard let value else { return }
      self.lock.lock()
      let reject = self.rejectAdditionalEvents
      self.events.append(value)
      let exp = self.expectation
      let shouldFulfill = exp != nil && self.events.count >= self.maxEvents
      if shouldFulfill {
        self.expectation = nil
      }
      self.lock.unlock()
      if reject {
        XCTFail("Received unexpected additional event: \(value)")
      }
      if shouldFulfill {
        exp?.fulfill()
      }
    }
  }

  func awaitEvents(_ count: Int, name: String) -> [EventType] {
    lock.lock()
    if events.count >= count {
      let result = Array(events.prefix(count))
      events.removeFirst(count)
      lock.unlock()
      return result
    }
    maxEvents = count
    let exp = XCTestExpectation(description: "Waiting for \(count) event(s): \(name)")
    expectation = exp
    lock.unlock()

    let timeout: TimeInterval = FSTIntegrationTestCase.isRunningAgainstEmulator() ? 10.0 : 25.0
    let waitResult = XCTWaiter.wait(for: [exp], timeout: timeout)
    if waitResult != .completed {
      XCTFail("Timed out waiting for \(count) event(s): \(name)")
    }

    lock.lock()
    defer { lock.unlock() }
    let take = min(count, events.count)
    let result = Array(events.prefix(take))
    events.removeFirst(take)
    return result
  }

  @discardableResult
  func awaitEvent(withName name: String) -> EventType {
    let items = awaitEvents(1, name: name)
    if let first = items.first {
      return first
    }
    fatalError("Timed out waiting for event '\(name)' — no event available to return")
  }

  func awaitLocalEvent() -> EventType {
    while true {
      let event = awaitEvent(withName: "local event")
      if let snap = event as? DocumentSnapshot, snap.metadata.hasPendingWrites {
        return event
      }
      if let snap = event as? QuerySnapshot, snap.metadata.hasPendingWrites {
        return event
      }
    }
  }

  func awaitRemoteEvent() -> EventType {
    while true {
      let event = awaitEvent(withName: "remote event")
      if let snap = event as? DocumentSnapshot,
         !snap.metadata.hasPendingWrites && !snap.metadata.isFromCache {
        return event
      }
      if let snap = event as? QuerySnapshot,
         !snap.metadata.hasPendingWrites && !snap.metadata.isFromCache {
        return event
      }
    }
  }

  func assertNoAdditionalEvents() {
    lock.lock()
    rejectAdditionalEvents = true
    let leftover = events.count
    lock.unlock()
    if leftover > 0 {
      XCTFail("Expected no additional events, but found \(leftover) buffered event(s).")
    }
  }
}

extension XCTestCase {
  func defaultExpectationWaitSeconds() -> Double {
    FSTIntegrationTestCase.isRunningAgainstEmulator() ? 10.0 : 25.0
  }

  func awaitExpectations() {
    waitForExpectations(timeout: defaultExpectationWaitSeconds())
  }

  func awaitExpectation(_ expectation: XCTestExpectation) {
    let result = XCTWaiter.wait(for: [expectation], timeout: defaultExpectationWaitSeconds())
    if result != .completed {
      XCTFail("Timed out waiting for expectation: \(expectation.expectationDescription)")
    }
  }

  func awaitExpectations(_ expectations: [XCTestExpectation]) {
    let result = XCTWaiter.wait(for: expectations, timeout: defaultExpectationWaitSeconds())
    if result != .completed {
      XCTFail("Timed out waiting for expectations.")
    }
  }

  func completionForExpectation(withName name: String) -> (Error?) -> Void {
    let exp = expectation(description: name)
    return completionForExpectation(exp)
  }

  func completionForExpectation(_ expectation: XCTestExpectation) -> (Error?) -> Void {
    return { error in
      XCTAssertNil(error, "Unexpected error: \(String(describing: error))")
      expectation.fulfill()
    }
  }
}

open class FSTIntegrationTestCase: XCTestCase {
  private var _db: Firestore?

  var db: Firestore {
    get { _db! }
    set { _db = newValue }
  }

  var eventAccumulator: FSTEventAccumulator<AnyObject>!
  var firestores: [Firestore] = []

  private var createdApps: [FirebaseApp] = []
  private var tempRootURL: URL!

  override open func setUp() {
    super.setUp()
    _ = Bundle.module
    tempRootURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("fst-swift-int-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: tempRootURL, withIntermediateDirectories: true)
    firestores = []
    createdApps = []
    db = firestore()
    eventAccumulator = FSTEventAccumulator.accumulator(forTest: self)
  }

  override open func tearDown() {
    for fs in firestores {
      terminateFirestore(fs)
    }
    firestores = []
    for app in createdApps {
      deleteApp(app)
    }
    createdApps = []
    _db = nil
    eventAccumulator = nil
    if let dir = tempRootURL {
      try? FileManager.default.removeItem(at: dir)
    }
    super.tearDown()
  }

  class func projectID() -> String {
    if let pid = ProcessInfo.processInfo.environment["PROJECT_ID"], !pid.isEmpty {
      return pid
    }
    if targetBackend() == .nightly {
      return "firestore-sdk-nightly"
    }
    return "test-db"
  }

  private static var enterpriseDatabaseIDOverride: String?

  class func databaseID() -> String {
    if let override = enterpriseDatabaseIDOverride, !override.isEmpty {
      return override
    }
    let env = ProcessInfo.processInfo.environment
    if let dbID = env["TARGET_DATABASE_ID"], !dbID.isEmpty {
      return dbID
    }
    if let dbID = env["DATABASE_ID"], !dbID.isEmpty {
      return dbID
    }
    if backendEdition() == .enterprise && targetBackend() != .emulator {
      if let entDB = env["ENTERPRISE_DATABASE_ID"], !entDB.isEmpty {
        return entDB
      }
      return "enterprise"
    }
    return "(default)"
  }

  class func backendEdition() -> FSTBackendEdition {
    if ProcessInfo.processInfo.environment["BACKEND_EDITION"]?.lowercased() == "enterprise" {
      return .enterprise
    }
    return .standard
  }

  class func switchToEnterpriseMode() {
    let env = ProcessInfo.processInfo.environment
    if let entDB = env["ENTERPRISE_DATABASE_ID"], !entDB.isEmpty {
      enterpriseDatabaseIDOverride = entDB
    } else if targetBackend() != .emulator {
      enterpriseDatabaseIDOverride = "enterprise"
    }
  }

  class func targetBackend() -> FSTTargetBackend {
    let raw = ProcessInfo.processInfo.environment["TARGET_BACKEND"]?.lowercased()
    switch raw {
    case "prod": return .prod
    case "nightly": return .nightly
    case "qa": return .qa
    case "emulator", nil, "": return .emulator
    default: return .emulator
    }
  }

  class func isRunningAgainstEmulator() -> Bool {
    targetBackend() == .emulator
  }

  class func settings() -> FirestoreSettings {
    let s = FirestoreSettings()
    let env = ProcessInfo.processInfo.environment
    switch targetBackend() {
    case .emulator:
      s.host = env["FIRESTORE_EMULATOR_HOST"] ?? "127.0.0.1:8080"
      s.isSSLEnabled = false
    case .nightly:
      s.host =
        env["DATASTORE_HOST"]
          ?? (backendEdition() == .enterprise
            ? "us-central1-test-firestore.sandbox.googleapis.com"
            : "nam5-test-firestore.sandbox.googleapis.com")
      s.isSSLEnabled = true
    case .prod:
      s.host = env["DATASTORE_HOST"] ?? "firestore.googleapis.com"
      s.isSSLEnabled = true
    case .qa:
      s.host = env["DATASTORE_HOST"] ?? "staging-firestore.sandbox.googleapis.com"
      s.isSSLEnabled = true
    }
    return s
  }

  func firestore() -> Firestore {
    firestore(withProjectID: Self.projectID())
  }

  func firestore(withProjectID projectID: String) -> Firestore {
    let appName = "fst-swift-int-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
    let options = FirebaseOptions(
      googleAppID: "1:123456789012:ios:1234567890abcdef",
      gcmSenderID: "123456789012"
    )
    options.projectID = projectID
    options.apiKey = "fake-api-key"
    FirebaseApp.configure(name: appName, options: options)
    let app = FirebaseApp.app(name: appName)!
    createdApps.append(app)
    return firestore(withApp: app)
  }

  func firestore(withApp app: FirebaseApp) -> Firestore {
    let s = Self.settings()
    let instanceDir = tempRootURL.appendingPathComponent("db\(firestores.count)", isDirectory: true)
    s.persistenceDirectoryURL = instanceDir
    let fs = Firestore.firestore(app: app, database: Self.databaseID())
    fs.settings = s
    firestores.append(fs)
    return fs
  }

  func terminateFirestore(_ firestore: Firestore) {
    let exp = XCTestExpectation(description: "terminate")
    firestore.terminate { _ in
      exp.fulfill()
    }
    awaitExpectation(exp)
  }

  func deleteApp(_ app: FirebaseApp) {
    let exp = XCTestExpectation(description: "deleteApp")
    app.delete { ok in
      XCTAssertTrue(ok)
      exp.fulfill()
    }
    awaitExpectation(exp)
  }

  func documentPath() -> String {
    "test-collection/\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
  }

  func documentRef() -> DocumentReference {
    db.document(documentPath())
  }

  func collectionRef() -> CollectionReference {
    db.collection("test-collection-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))")
  }

  func collectionRef(withDocuments documents: [String: [String: Any]]) -> CollectionReference {
    let coll = collectionRef()
    writeAllDocuments(documents, toCollection: firestore().collection(coll.path))
    return coll
  }

  func writeAllDocuments(_ documents: [String: [String: Any]],
                         toCollection collection: CollectionReference) {
    var batch: WriteBatch?
    var count = 0
    var expectations: [XCTestExpectation] = []
    for (docID, data) in documents {
      if batch == nil {
        batch = collection.firestore.batch()
      }
      batch!.setData(data, forDocument: collection.document(docID))
      count += 1
      if count == 400 {
        let exp = XCTestExpectation(description: "WriteBatch commit")
        batch!.commit { err in
          XCTAssertNil(err, "WriteBatch commit failed: \(String(describing: err))")
          exp.fulfill()
        }
        expectations.append(exp)
        batch = nil
        count = 0
      }
    }
    if let batch {
      let exp = XCTestExpectation(description: "WriteBatch commit")
      batch.commit { err in
        XCTAssertNil(err, "WriteBatch commit failed: \(String(describing: err))")
        exp.fulfill()
      }
      expectations.append(exp)
    }
    for exp in expectations {
      awaitExpectation(exp)
    }
  }

  func readerAndWriterOnDocumentRef(_ action: (DocumentReference, DocumentReference) -> Void) {
    let path = documentPath()
    let reader = db
    let writer = firestore()
    action(reader.document(path), writer.document(path))
  }

  @discardableResult
  func readDocument(forRef ref: DocumentReference,
                    source: FirestoreSource = .default) -> DocumentSnapshot {
    var result: DocumentSnapshot?
    let exp = XCTestExpectation(description: "getDocument")
    ref.getDocument(source: source) { snap, err in
      if let err {
        XCTFail("getDocument(\(source)) failed: \(err)")
      }
      result = snap
      exp.fulfill()
    }
    awaitExpectation(exp)
    return result!
  }

  @discardableResult
  func readDocumentSet(forRef query: Query, source: FirestoreSource = .default) -> QuerySnapshot {
    var result: QuerySnapshot?
    let exp = XCTestExpectation(description: "getDocuments")
    query.getDocuments(source: source) { snap, err in
      if let err {
        XCTFail("getDocuments(\(source)) failed: \(err)")
      }
      result = snap
      exp.fulfill()
    }
    awaitExpectation(exp)
    return result!
  }

  func readSnapshot(forRef ref: DocumentReference, requireOnline online: Bool) -> DocumentSnapshot {
    var result: DocumentSnapshot?
    let exp = XCTestExpectation(description: "listener")
    var fulfilled = false
    let reg = ref.addSnapshotListener(includeMetadataChanges: true) { snap, err in
      XCTAssertNil(err)
      if let snap, !fulfilled, !online || !snap.metadata.isFromCache {
        fulfilled = true
        result = snap
        exp.fulfill()
      }
    }
    awaitExpectation(exp)
    reg.remove()
    return result!
  }

  func readSnapshot(forAggregate query: AggregateQuery) -> AggregateQuerySnapshot {
    var result: AggregateQuerySnapshot?
    let exp = XCTestExpectation(description: "aggregate")
    query.getAggregation(source: .server) { snap, err in
      XCTAssertNil(err)
      result = snap
      exp.fulfill()
    }
    awaitExpectation(exp)
    return result!
  }

  func writeDocumentRef(_ ref: DocumentReference, data: [String: Any]) {
    let exp = XCTestExpectation(description: "setData")
    ref.setData(data, completion: completionForExpectation(exp))
    awaitExpectation(exp)
  }

  func updateDocumentRef(_ ref: DocumentReference, data: [AnyHashable: Any]) {
    let exp = XCTestExpectation(description: "updateData")
    ref.updateData(data, completion: completionForExpectation(exp))
    awaitExpectation(exp)
  }

  func deleteDocumentRef(_ ref: DocumentReference) {
    let exp = XCTestExpectation(description: "deleteDocument")
    ref.delete(completion: completionForExpectation(exp))
    awaitExpectation(exp)
  }

  @discardableResult
  func addDocumentRef(_ ref: CollectionReference, data: [String: Any]) -> DocumentReference {
    let exp = XCTestExpectation(description: "addDocument")
    let doc = ref.addDocument(data: data, completion: completionForExpectation(exp))
    awaitExpectation(exp)
    return doc
  }

  func runTransaction(_ db: Firestore,
                      block: @escaping (Transaction, NSErrorPointer) -> Any?,
                      completion: ((Any?, Error?) -> Void)? = nil) {
    let exp = XCTestExpectation(description: "runTransaction")
    db.runTransaction(block) { res, err in
      completion?(res, err)
      exp.fulfill()
    }
    awaitExpectation(exp)
  }

  func mergeDocumentRef(_ ref: DocumentReference, data: [String: Any]) {
    let exp = XCTestExpectation(description: "merge")
    ref.setData(data, merge: true, completion: completionForExpectation(exp))
    awaitExpectation(exp)
  }

  func mergeDocumentRef(_ ref: DocumentReference, data: [String: Any], fields: [Any]) {
    let exp = XCTestExpectation(description: "mergeFields")
    ref.setData(data, mergeFields: fields, completion: completionForExpectation(exp))
    awaitExpectation(exp)
  }

  func commitWriteBatch(_ batch: WriteBatch) {
    let exp = XCTestExpectation(description: "commitWriteBatch")
    batch.commit { err in
      XCTAssertNil(err)
      exp.fulfill()
    }
    awaitExpectation(exp)
  }

  func disableNetwork() {
    let exp = XCTestExpectation(description: "disableNetwork")
    db.disableNetwork(completion: completionForExpectation(exp))
    awaitExpectation(exp)
  }

  func enableNetwork() {
    let exp = XCTestExpectation(description: "enableNetwork")
    db.enableNetwork(completion: completionForExpectation(exp))
    awaitExpectation(exp)
  }

  func checkOnlineAndOfflineCollection(_ collection: Query, query: Query,
                                       matchesResult expectedDocs: [String]) {
    var serverCollErr: Error?
    let exp1 = XCTestExpectation(description: "coll server")
    collection.getDocuments(source: .server) { _, err in serverCollErr = err; exp1.fulfill() }
    awaitExpectation(exp1)
    if let serverCollErr { XCTFail("collection server get failed: \(serverCollErr)"); return }

    var cacheFull: QuerySnapshot?
    let exp2 = XCTestExpectation(description: "cache full")
    query.getDocuments(source: .cache) { s, err in
      if let err { XCTFail("cache full scan failed: \(err)") }
      cacheFull = s; exp2.fulfill()
    }
    awaitExpectation(exp2)

    var server: QuerySnapshot?
    let exp3 = XCTestExpectation(description: "server query")
    query.getDocuments(source: .server) { s, err in
      if let err { XCTFail("server query failed: \(err)") }
      server = s; exp3.fulfill()
    }
    awaitExpectation(exp3)

    var cacheRemote: QuerySnapshot?
    let exp4 = XCTestExpectation(description: "cache remote")
    query.getDocuments(source: .cache) { s, err in
      if let err { XCTFail("cache remote keys failed: \(err)") }
      cacheRemote = s; exp4.fulfill()
    }
    awaitExpectation(exp4)

    guard let server, let cacheFull, let cacheRemote else { return }
    XCTAssertEqual(FIRQuerySnapshotGetIDs(server), FIRQuerySnapshotGetIDs(cacheFull))
    XCTAssertEqual(FIRQuerySnapshotGetIDs(server), FIRQuerySnapshotGetIDs(cacheRemote))
    XCTAssertEqual(FIRQuerySnapshotGetIDs(server), expectedDocs)
  }

  func waitUntil(_ predicate: () -> Bool) {
    let deadline = Date().addingTimeInterval(defaultExpectationWaitSeconds())
    while !predicate() && Date() < deadline {
      RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    if !predicate() {
      XCTFail("Timeout in waitUntil")
    }
  }
}

func FIRQuerySnapshotGetData(_ docs: QuerySnapshot) -> [[String: Any]] {
  docs.documents.map { $0.data() }
}

func FIRQuerySnapshotGetIDs(_ docs: QuerySnapshot) -> [String] {
  docs.documents.map { $0.documentID }
}

func FIRQuerySnapshotGetDocChangesData(_ docs: QuerySnapshot) -> [[Any]] {
  docs.documentChanges.map { [$0.type.rawValue, $0.document.documentID, $0.document.data()] }
}

func FIRDocumentReferenceArrayFromQuerySnapshot(_ docs: QuerySnapshot) -> [DocumentReference] {
  docs.documents.map { $0.reference }
}
