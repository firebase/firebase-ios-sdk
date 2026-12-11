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
import ObjectiveC
import XCTest

// MARK: - Private Test Support Helpers

private extension FirestoreClient {
  func auditFieldIndexes(for collectionGroup: String) throws -> [FieldIndex] {
    try localStore.testingFieldIndexes(for: collectionGroup)
  }

  var auditActiveListenerCount: Int {
    queryCanonicalByListenerToken.count
  }
}

/// One-shot async signal callable from synchronous callbacks and safely awaitable with a bounded
/// timeout.
private final class AuditAsyncSignal: @unchecked Sendable {
  private let lock = NSLock()
  private var signaled = false
  private var waiters: [Int: CheckedContinuation<Bool, Never>] = [:]
  private var nextWaiterID = 1

  func signal() {
    let toResume: [CheckedContinuation<Bool, Never>] = {
      lock.lock()
      defer { lock.unlock() }
      signaled = true
      let list = Array(waiters.values)
      waiters.removeAll()
      return list
    }()
    for cont in toResume {
      cont.resume(returning: true)
    }
  }

  func wait(timeoutSeconds: Double) async -> Bool {
    if isSignaled() { return true }
    let waiterID = allocateWaiterID()
    let timeoutNanos = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000)
    return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
      let alreadySignaled = registerWaiter(id: waiterID, cont: cont)
      if alreadySignaled {
        cont.resume(returning: true)
        return
      }
      Task {
        try? await Task.sleep(nanoseconds: timeoutNanos)
        self.timeoutWaiter(id: waiterID)
      }
    }
  }

  private func isSignaled() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return signaled
  }

  private func allocateWaiterID() -> Int {
    lock.lock()
    defer { lock.unlock() }
    let id = nextWaiterID
    nextWaiterID += 1
    return id
  }

  private func registerWaiter(id: Int, cont: CheckedContinuation<Bool, Never>) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if signaled { return true }
    waiters[id] = cont
    return false
  }

  private func timeoutWaiter(id: Int) {
    let cont: CheckedContinuation<Bool, Never>? = {
      lock.lock()
      defer { lock.unlock() }
      return waiters.removeValue(forKey: id)
    }()
    cont?.resume(returning: false)
  }
}

/// Custom `InputStream` whose `hasBytesAvailable` transiently returns `false` before EOF,
/// mirroring pipe and socket streams that require reading until `read(_:maxLength:)` returns `0`.
private final class TransientUnavailableInputStream: InputStream, @unchecked Sendable {
  private let payload: [UInt8]
  private let chunkSize: Int
  private var offset: Int = 0
  private var checkCount: Int = 0
  private var currentStatus: Stream.Status = .notOpen

  init(data: Data, chunkSize: Int = 16) {
    payload = Array(data)
    self.chunkSize = max(1, chunkSize)
    super.init(data: Data())
  }

  override func open() {
    currentStatus = .open
  }

  override func close() {
    currentStatus = .closed
  }

  override var streamStatus: Stream.Status {
    currentStatus
  }

  override var streamError: (any Error)? {
    nil
  }

  override var hasBytesAvailable: Bool {
    checkCount += 1
    // Return false on the second poll while unread bytes still remain, reproducing
    // the premature-EOF truncation bug when readers gate their loop on `hasBytesAvailable`.
    if checkCount == 2 && offset < payload.count {
      return false
    }
    return offset < payload.count
  }

  override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
    guard currentStatus == .open else { return -1 }
    guard offset < payload.count else {
      currentStatus = .atEnd
      return 0
    }
    let remaining = payload.count - offset
    let toCopy = min(len, min(chunkSize, remaining))
    for i in 0 ..< toCopy {
      buffer[i] = payload[offset + i]
    }
    offset += toCopy
    if offset >= payload.count {
      currentStatus = .atEnd
    }
    return toCopy
  }

  override func getBuffer(_ buffer: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
                          length len: UnsafeMutablePointer<Int>) -> Bool {
    false
  }
}

/// Helper that dynamically constructs an `NSNumber` subclass whose `objCType` is `"L"`
/// (`unsigned long` on 64-bit Apple platforms) and whose `uint64Value` is `UInt64.max`.
private enum UnsignedLongNSNumberFactory {
  private nonisolated(unsafe) static let typePointer: UnsafePointer<CChar> = {
    let ptr = UnsafeMutablePointer<CChar>.allocate(capacity: 2)
    ptr[0] = CChar(UInt8(ascii: "L"))
    ptr[1] = 0
    return UnsafePointer(ptr)
  }()

  private static let subclass: AnyClass = {
    let name = "FSTAuditUnsignedLongMaxNumber"
    if let existing = objc_lookUpClass(name) {
      return existing
    }
    let cls: AnyClass = objc_allocateClassPair(NSNumber.self, name, 0)!
    let impType: @convention(c) (AnyObject, Selector) -> UnsafePointer<CChar> = { _, _ in
      UnsignedLongNSNumberFactory.typePointer
    }
    let impU64: @convention(c) (AnyObject, Selector) -> UInt64 = { _, _ in
      UInt64.max
    }
    let impI64: @convention(c) (AnyObject, Selector) -> Int64 = { _, _ in
      -1
    }
    let impDouble: @convention(c) (AnyObject, Selector) -> Double = { _, _ in
      Double(UInt64.max)
    }
    class_addMethod(
      cls,
      #selector(getter: NSValue.objCType),
      unsafeBitCast(impType, to: IMP.self),
      "*@:"
    )
    class_addMethod(
      cls,
      #selector(getter: NSNumber.uint64Value),
      unsafeBitCast(impU64, to: IMP.self),
      "Q@:"
    )
    class_addMethod(
      cls,
      #selector(getter: NSNumber.int64Value),
      unsafeBitCast(impI64, to: IMP.self),
      "q@:"
    )
    class_addMethod(
      cls,
      #selector(getter: NSNumber.doubleValue),
      unsafeBitCast(impDouble, to: IMP.self),
      "d@:"
    )
    objc_registerClassPair(cls)
    return cls
  }()

  static func makeMaxValue() -> NSNumber {
    // swiftformat:disable:next redundantInit
    (subclass as! NSNumber.Type).init()
  }
}

private struct AuditDynamicCodingKey: CodingKey, Hashable {
  var stringValue: String
  var intValue: Int?

  init(stringValue: String) {
    self.stringValue = stringValue
    intValue = nil
  }

  init?(intValue: Int) {
    stringValue = String(intValue)
    self.intValue = intValue
  }
}

// MARK: - Facade, Codable, UserDataConverter, Value/BSON, and SwiftUI Audit Tests

final class FacadeAndCodableAuditTests: XCTestCase {
  // MARK: - Shared Helpers

  private func hasEngine(_ db: Firestore) -> Bool {
    db.lock.lock()
    defer { db.lock.unlock() }
    return db._engine != nil
  }

  private func makeTempDir(prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("audit-\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func makeMemoryFirestore(projectID: String = "audit-project",
                                   databaseID: String = "(default)",
                                   dispatchQueue: DispatchQueue =
                                     DispatchQueue(
                                       label: "audit.firestore.callback.\(UUID().uuidString)"
                                     ),
                                   transport: AuditControllableTransport =
                                     AuditControllableTransport(
                                     )) -> (Firestore, AuditControllableTransport) {
    let settings = FirestoreSettings()
    settings.cacheSettings = MemoryCacheSettings()
    settings.dispatchQueue = dispatchQueue
    let db = Firestore(
      projectID: projectID,
      databaseID: databaseID,
      settings: settings,
      transport: transport
    )
    return (db, transport)
  }

  private func makeSQLiteFirestore(projectID: String = "audit-project",
                                   databaseID: String = "(default)",
                                   persistenceKey: String = "audit-app",
                                   directory: URL,
                                   dispatchQueue: DispatchQueue =
                                     DispatchQueue(
                                       label: "audit.firestore.sqlite.\(UUID().uuidString)"
                                     ),
                                   transport: AuditControllableTransport =
                                     AuditControllableTransport(
                                     )) -> (Firestore, AuditControllableTransport) {
    let settings = FirestoreSettings()
    settings.cacheSettings = PersistentCacheSettings()
    settings.persistenceDirectoryURL = directory
    settings.dispatchQueue = dispatchQueue
    let db = Firestore(
      projectID: projectID,
      databaseID: databaseID,
      persistenceKey: persistenceKey,
      settings: settings,
      transport: transport
    )
    return (db, transport)
  }

  private static func makeWriteAckBytes(commitSeconds: Int64, token: Data = Data([0x01])) -> Data {
    var w = ProtobufWriter()
    w.writeBytes(fieldNumber: 2, value: token)
    w.writeMessage(fieldNumber: 3) { wr in
      wr.writeMessage(fieldNumber: 1) { ts in
        ts.writeInt64(fieldNumber: 1, value: commitSeconds)
      }
    }
    w.writeMessage(fieldNumber: 4) { ts in
      ts.writeInt64(fieldNumber: 1, value: commitSeconds)
    }
    return w.data
  }

  private static func makeBundleElement(_ json: String) -> Data {
    let payload = Data(json.utf8)
    var out = Data("\(payload.count)".utf8)
    out.append(payload)
    return out
  }

  private static func makeBundleData(projectID: String,
                                     bundleID: String,
                                     docIDs: [String],
                                     corruptAfterFirstDoc: Bool = false) -> Data {
    var body = Data()
    for (idx, docID) in docIDs.enumerated() {
      let name = "projects/\(projectID)/databases/(default)/documents/items/\(docID)"
      let dm =
        #"{"documentMetadata":{"name":"\#(name)","readTime":"2024-01-01T00:00:01Z","exists":true}}"#
      let doc =
        #"{"document":{"name":"\#(name)","fields":{"v":{"integerValue":"\#(idx + 1)"}},"updateTime":"2024-01-01T00:00:01Z"}}"#
      body.append(makeBundleElement(dm))
      body.append(makeBundleElement(doc))
      if corruptAfterFirstDoc && idx == 0 {
        body.append(Data("5{bad!".utf8))
        break
      }
    }
    let totalDocs = corruptAfterFirstDoc ? max(2, docIDs.count) : docIDs.count
    let meta =
      #"{"metadata":{"id":"\#(bundleID)","version":1,"createTime":"2024-01-01T00:00:01Z","totalDocuments":\#(totalDocs),"totalBytes":"\#(body.count)"}}"#
    var full = makeBundleElement(meta)
    full.append(body)
    return full
  }

  private func assertRejectsInvalidArgumentOrError(_ description: String,
                                                   file: StaticString = #filePath,
                                                   line: UInt = #line,
                                                   _ block: @escaping () throws -> Void) {
    var swiftError: (any Error)?
    let objcException = catchObjCException {
      do {
        try block()
      } catch {
        swiftError = error
      }
    }
    if let objcException {
      XCTAssertEqual(
        objcException.domain,
        "FIRInvalidArgumentException",
        "\(description): expected FIRInvalidArgumentException, got \(objcException.domain)",
        file: file,
        line: line
      )
      return
    }
    XCTAssertNotNil(
      swiftError,
      "\(description): expected Swift error or FIRInvalidArgumentException",
      file: file,
      line: line
    )
  }

  // MARK: - P0-23: Post-terminate ensureEngine() resurrection

  func testP0_23_ListenerRemoveAfterTerminateDoesNotResurrectEngine() async throws {
    let tempDir = try makeTempDir(prefix: "p0-23-remove")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let (db, _) = makeSQLiteFirestore(directory: tempDir)
    let docRef = db.collection("items").document("d1")
    let docReg = docRef.addSnapshotListener { _, _ in }
    let queryReg = db.collection("items").addSnapshotListener { _, _ in }
    let syncReg = db.addSnapshotsInSyncListener {}

    await db.drainPendingOperations()
    try await Task.sleep(nanoseconds: 50_000_000)
    XCTAssertTrue(hasEngine(db), "Engine should be initialized after attaching listeners")

    try await withAuditTimeout(seconds: 2.0, description: "P0-23 terminate") {
      try await db.terminate()
    }
    XCTAssertTrue(db.isTerminated)
    XCTAssertFalse(hasEngine(db), "Engine must be nil immediately after terminate()")

    // Standard view-teardown / deinit cleanup calls remove() after terminate().
    docReg.remove()
    queryReg.remove()
    syncReg.remove()
    await db.drainPendingOperations()
    try await Task.sleep(nanoseconds: 50_000_000)

    XCTAssertFalse(
      hasEngine(db),
      "ListenerRegistration.remove() after terminate() must not resurrect FirestoreClient"
    )
    // If SQLite was reopened by a resurrected engine, clearPersistence() fails with
    // failedPrecondition.
    try await withAuditTimeout(seconds: 2.0, description: "P0-23 clearPersistence after remove") {
      try await db.clearPersistence()
    }
  }

  func testP0_23_PostTerminateOperationsDoNotResurrectEngine() async throws {
    let transport = AuditControllableTransport()
    await transport.setOpenBidiHook { _, _ in
      throw TransportError.connectionClosed("closed")
    }
    let (db, _) = makeMemoryFirestore(transport: transport)
    let ref = db.collection("items").document("d1")

    try await db.disableNetwork()
    try await withAuditTimeout(seconds: 2.0, description: "P0-23 terminate") {
      try await db.terminate()
    }
    XCTAssertFalse(hasEngine(db))

    let setRejected: Bool = try await withAuditTimeout(
      seconds: 2.0,
      description: "P0-23 post-terminate setData"
    ) {
      do {
        try await ref.setData(["k": "v"])
        return false
      } catch {
        return true
      }
    }
    XCTAssertTrue(setRejected, "Post-terminate setData() must fail")
    XCTAssertFalse(hasEngine(db), "Post-terminate setData() must not resurrect _engine")

    let getRejected: Bool = try await withAuditTimeout(
      seconds: 2.0,
      description: "P0-23 post-terminate getDocument"
    ) {
      do {
        _ = try await ref.getDocument(source: .cache)
        return false
      } catch {
        return true
      }
    }
    XCTAssertTrue(getRejected, "Post-terminate getDocument() must fail")
    XCTAssertFalse(hasEngine(db), "Post-terminate getDocument() must not resurrect _engine")

    let waitRejected: Bool = try await withAuditTimeout(
      seconds: 2.0,
      description: "P0-23 post-terminate waitForPendingWrites"
    ) {
      do {
        try await db.waitForPendingWrites()
        return false
      } catch {
        return true
      }
    }
    XCTAssertTrue(waitRejected, "Post-terminate waitForPendingWrites() must fail")
    XCTAssertFalse(
      hasEngine(db),
      "Post-terminate waitForPendingWrites() must not resurrect _engine"
    )

    _ = catchObjCException {
      _ = ref.addSnapshotListener { _, _ in }
    }
    await db.drainPendingOperations()
    XCTAssertFalse(hasEngine(db), "Post-terminate addSnapshotListener() must not resurrect _engine")
  }

  // MARK: - P0-24: ensureEngine() must call engine.start() on restart

  func testP0_24_RestartedFirestoreStartsWritePipelineForPersistedMutations() async throws {
    let tempDir = try makeTempDir(prefix: "p0-24-restart")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    // Session 1: write a document while offline so the mutation persists in SQLite.
    let (db1, _) = makeSQLiteFirestore(
      projectID: "p0-24-proj",
      databaseID: "(default)",
      persistenceKey: "p0-24-app",
      directory: tempDir
    )
    try await db1.disableNetwork()
    db1.collection("offline").document("doc1").setData(["msg": "persisted"], completion: nil)
    await db1.drainPendingOperations()

    let snap1 = try await db1.collection("offline").document("doc1").getDocument(source: .cache)
    XCTAssertTrue(snap1.exists)
    XCTAssertTrue(snap1.metadata.hasPendingWrites)
    try await db1.terminate()

    // Session 2: reopen the same SQLite file online and perform only a read (no new write).
    let transport2 = AuditControllableTransport(
      requiresWriteStreamHandshakeAck: false,
      supportsAutoReconnect: true
    )
    let (db2, _) = makeSQLiteFirestore(
      projectID: "p0-24-proj",
      databaseID: "(default)",
      persistenceKey: "p0-24-app",
      directory: tempDir,
      transport: transport2
    )
    let sentWriteCount: Int
    do {
      sentWriteCount = try await withAuditTimeout(
        seconds: 2.0,
        description: "P0-24 session 2 startup write drain"
      ) {
        let snap2 = try await db2.collection("offline").document("doc1").getDocument(source: .cache)
        XCTAssertTrue(snap2.exists)
        XCTAssertEqual(snap2.get("msg") as? String, "persisted")

        let deadline = Date().addingTimeInterval(0.6)
        while Date() < deadline {
          let payloads = await transport2.sentPayloadsByPath[FirestoreClient.writeRPCPath] ?? []
          if payloads.count >= 2 {
            return payloads.count
          }
          try await Task.sleep(nanoseconds: 10_000_000)
        }
        return (await transport2.sentPayloadsByPath[FirestoreClient.writeRPCPath] ?? []).count
      }
    } catch {
      try? await db2.terminate()
      throw error
    }

    try await db2.terminate()
    XCTAssertGreaterThanOrEqual(
      sentWriteCount,
      2,
      "Restarting Firestore on a SQLite store with pending writes must call engine.start() to send the handshake and persisted mutation batch"
    )
  }

  // MARK: - P0-27: ObjC NSException unwinding in ListenerTokenBox and runTransaction

  func testP0_27_ListenerTokenBoxObjCExceptionDoesNotDeadlockRemoval() {
    let box = ListenerTokenBox()
    _ = box.setTokenOrAlreadyRemoved(42)

    let caught = catchObjCException {
      box.invokeIfActive {
        NSException(name: .genericException, reason: "boom", userInfo: nil).raise()
      }
    }
    XCTAssertNotNil(caught, "Expected ObjC NSException to propagate out of invokeIfActive")

    // NSRecursiveLock permits re-locking on the throwing thread, so call markRemoved()
    // on a separate queue to detect whether callbackLock was leaked during unwinding.
    let removedSem = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
      _ = box.markRemoved()
      removedSem.signal()
    }
    let result = removedSem.wait(timeout: .now() + 1.0)
    XCTAssertEqual(
      result,
      .success,
      "ListenerTokenBox.markRemoved() deadlocked because ObjC NSException unwinding skipped callbackLock.unlock()"
    )
  }

  func testP0_27_RunTransactionObjCExceptionDoesNotLeakContinuationOrAbort() {
    // Runs in AuditCrashProbe subprocess because an uncaught NSException on
    // transactionWorkerQueue aborts the process with SIGABRT on unmodified HEAD.
    assertCrashProbeExitsCleanly("run-transaction-objc-exception")
  }

  // MARK: - P0-28: setData(from:merge: true) with sentinel-only nested struct

  func testP0_28_CodableMergeSentinelOnlyNestedStructPreservesSiblingFields() async throws {
    struct ServerTimestampMeta: Encodable {
      @ServerTimestamp var updatedAt: FirebaseFirestore.Timestamp? = nil
    }
    struct DeleteAndIncrementMeta: Encodable {
      let obsolete: FieldValue = .delete()
      let hits: FieldValue = .increment(Int64(5))
      @ServerTimestamp var updatedAt: FirebaseFirestore.Timestamp? = nil
    }
    struct EmptyMeta: Encodable {}
    struct DocTimestampPatch: Encodable {
      let meta: ServerTimestampMeta
    }
    struct DocCombinedPatch: Encodable {
      let meta: DeleteAndIncrementMeta
    }
    struct DocEmptyMetaPatch: Encodable {
      let meta: EmptyMeta
    }

    let dbID = DatabaseID(projectID: "audit-project")
    let encoder = Firestore.Encoder()

    let tsParsed = try encoder.encodeToParsedData(
      DocTimestampPatch(meta: ServerTimestampMeta()),
      databaseID: dbID,
      allowDelete: true,
      collectMask: true
    )
    XCTAssertFalse(
      tsParsed.fieldMask?.contains(FirestoreCore.FieldPath(["meta"])) ?? false,
      "Sentinel-only nested struct must not add parent map 'meta' to the merge fieldMask"
    )
    XCTAssertNil(
      tsParsed.data.value(for: FirestoreCore.FieldPath(["meta"])),
      "Sentinel-only nested struct must not emit an empty map for 'meta'"
    )
    XCTAssertTrue(
      tsParsed.transforms.contains {
        $0.fieldPath == FirestoreCore.FieldPath(["meta", "updatedAt"]) && $0
          .operation == .serverTimestamp
      },
      "Expected serverTimestamp transform at meta.updatedAt"
    )

    let emptyParsed = try encoder.encodeToParsedData(
      DocEmptyMetaPatch(meta: EmptyMeta()),
      databaseID: dbID,
      allowDelete: true,
      collectMask: true
    )
    XCTAssertTrue(
      emptyParsed.fieldMask?.contains(FirestoreCore.FieldPath(["meta"])) ?? false,
      "Genuinely empty nested struct must still include 'meta' in merge fieldMask"
    )

    // Verify end-to-end local cache application preserves sibling fields inside `meta`.
    let (db, _) = makeMemoryFirestore()
    try await db.disableNetwork()
    let ref = db.collection("docs").document("d1")
    ref.setData([
      "meta": [
        "author": "alice",
        "version": 3,
        "obsolete": "remove-me",
        "hits": 10,
      ],
    ], completion: nil)
    try ref.setData(from: DocCombinedPatch(meta: DeleteAndIncrementMeta()), merge: true)
    await db.drainPendingOperations()

    let snap = try await ref.getDocument(source: .cache)
    XCTAssertTrue(snap.exists)
    XCTAssertEqual(snap.get("meta.author") as? String, "alice")
    XCTAssertEqual((snap.get("meta.version") as? NSNumber)?.int64Value, 3)
    XCTAssertNil(snap.get("meta.obsolete"))
    XCTAssertEqual((snap.get("meta.hits") as? NSNumber)?.int64Value, 15)
    XCTAssertNotNil(snap
      .get("meta.updatedAt", serverTimestampBehavior: .estimate) as? FirebaseFirestore.Timestamp)
    try await db.terminate()
  }

  // MARK: - P0-29: UserDataConverter.parseMap inside arrays

  func testP0_29_FieldValueSentinelsInsideArrayNestedMapsAreRejected() async throws {
    let dbID = DatabaseID(projectID: "audit-project")
    let (db, _) = makeMemoryFirestore()
    try await db.disableNetwork()
    let ref = db.collection("items").document("d1")

    let setPayloads: [(String, [String: Any])] = [
      ("serverTimestamp in array map", ["arr": [["ts": FieldValue.serverTimestamp()]]]),
      ("increment in array map", ["arr": [["inc": FieldValue.increment(Int64(1))]]]),
      ("arrayUnion in array map", ["arr": [["u": FieldValue.arrayUnion([1])]]]),
      (
        "deeply nested serverTimestamp in array map",
        ["arr": [["nested": ["ts": FieldValue.serverTimestamp()]]]]
      ),
    ]
    for (label, payload) in setPayloads {
      XCTAssertThrowsError(
        try UserDataConverter.parseSetData(payload, databaseID: dbID),
        "parseSetData must reject \(label)"
      )
      let ex = catchObjCException {
        ref.setData(payload, completion: nil)
      }
      XCTAssertEqual(
        ex?.domain,
        "FIRInvalidArgumentException",
        "setData must raise FIRInvalidArgumentException for \(label)"
      )
    }

    let deletePayload: [String: Any] = ["arr": [["del": FieldValue.delete()]]]
    XCTAssertThrowsError(
      try UserDataConverter.parseMergeData(deletePayload, databaseID: dbID),
      "parseMergeData must reject FieldValue.delete() inside an array-nested map"
    )
    let deleteEx = catchObjCException {
      ref.setData(deletePayload, merge: true, completion: nil)
    }
    XCTAssertEqual(
      deleteEx?.domain,
      "FIRInvalidArgumentException",
      "setData(merge: true) must raise FIRInvalidArgumentException for FieldValue.delete() inside an array-nested map"
    )
    try await db.terminate()
  }

  // MARK: - P0-30: Decimal and NSDecimalNumber encoding & decoding

  func testP0_30_DecimalAndNSDecimalNumberEncodeAndDecodeAsNumbers() throws {
    struct DecimalModel: Codable, Equatable {
      let amount: Decimal
    }

    let encoder = Firestore.Encoder()
    let encoded = try encoder.encode(DecimalModel(amount: Decimal(string: "12.34")!))
    XCTAssertNil(
      encoded["amount"] as? [String: Any],
      "Decimal must encode as a numeric value, not a 5-key struct dictionary"
    )
    let encodedNum = try XCTUnwrap(
      encoded["amount"] as? NSNumber,
      "Expected Decimal to encode as numeric NSNumber/Double, got \(String(describing: encoded["amount"]))"
    )
    XCTAssertEqual(encodedNum.doubleValue, 12.34, accuracy: 1e-9)

    let parsed = try encoder.encodeToParsedData(
      DecimalModel(amount: Decimal(string: "12.34")!),
      databaseID: DatabaseID(projectID: "audit-project"),
      allowDelete: false,
      collectMask: false
    )
    if case let .double(d)? = parsed.data.value(for: FirestoreCore.FieldPath(["amount"])) {
      XCTAssertEqual(d, 12.34, accuracy: 1e-9)
    } else {
      XCTFail(
        "Expected .double(12.34) for Decimal in encodeToParsedData, got \(String(describing: parsed.data.value(for: FirestoreCore.FieldPath(["amount"]))))"
      )
    }

    let decoder = Firestore.Decoder()
    let decodedDouble = try decoder.decode(DecimalModel.self, from: ["amount": 12.34])
    XCTAssertEqual(
      NSDecimalNumber(decimal: decodedDouble.amount).doubleValue,
      12.34,
      accuracy: 1e-9
    )

    let decodedInt = try decoder.decode(DecimalModel.self, from: ["amount": 42])
    XCTAssertEqual(decodedInt.amount, Decimal(42))

    let dbID = DatabaseID(projectID: "audit-project")
    let parsedND = try UserDataConverter.parseSetData(
      ["amount": NSDecimalNumber(string: "99.5")],
      databaseID: dbID
    )
    XCTAssertEqual(parsedND.data.value(for: FirestoreCore.FieldPath(["amount"])), .double(99.5))

    var refs: [DocumentReferenceValue: DocumentReference] = [:]
    let decodedND = try UserDataConverter.parseValueForDecoding(
      NSDecimalNumber(string: "99.5"),
      databaseID: dbID,
      passthroughRefs: &refs
    )
    XCTAssertEqual(decodedND, .double(99.5))
  }

  // MARK: - P0-31: Blob.compare(_:) on Data slices

  func testP0_31_BlobSliceCompareAndEquality() {
    assertCrashProbeExitsCleanly("blob-slice-compare")

    let slice = Data([0, 1, 2, 3])[1 ..< 3]
    let lhs = Blob(bytes: slice)
    let rhs = Blob(bytes: Data([1, 2]))
    XCTAssertEqual(lhs, rhs)
    XCTAssertEqual(lhs.bytes.startIndex, 0, "Blob must normalize sliced Data to zero-based storage")
    if lhs.bytes.startIndex == 0 {
      XCTAssertEqual(lhs.compare(rhs), .orderedSame)
    }
  }

  // MARK: - P0-32: nonConformingFloat strategies and Float overflow

  func testP0_32_NonConformingFloatStrategiesAndFloatOverflow() throws {
    struct DoubleBox: Codable {
      let v: Double
    }
    struct FloatBox: Codable {
      let v: Float
    }

    // (a) .throw encoding strategy must reject NaN and +/-Infinity for Double and Float.
    let throwingEncoder = Firestore.Encoder()
    throwingEncoder.nonConformingFloatEncodingStrategy = .throw
    for badDouble in [Double.nan, Double.infinity, -Double.infinity] {
      do {
        _ = try throwingEncoder.encode(DoubleBox(v: badDouble))
        XCTFail("Expected EncodingError.invalidValue for Double(\(badDouble)) under .throw")
      } catch EncodingError.invalidValue {
        // Expected.
      }
    }
    for badFloat in [Float.nan, Float.infinity, -Float.infinity] {
      do {
        _ = try throwingEncoder.encode(FloatBox(v: badFloat))
        XCTFail("Expected EncodingError.invalidValue for Float(\(badFloat)) under .throw")
      } catch EncodingError.invalidValue {
        // Expected.
      }
    }

    // (b) .convertToString encoding strategy must write configured string tokens.
    let stringEncoder = Firestore.Encoder()
    stringEncoder.nonConformingFloatEncodingStrategy = .convertToString(
      positiveInfinity: "+INF",
      negativeInfinity: "-INF",
      nan: "NaN"
    )
    XCTAssertEqual(try stringEncoder.encode(DoubleBox(v: .infinity))["v"] as? String, "+INF")
    XCTAssertEqual(try stringEncoder.encode(DoubleBox(v: -.infinity))["v"] as? String, "-INF")
    XCTAssertEqual(try stringEncoder.encode(DoubleBox(v: .nan))["v"] as? String, "NaN")
    XCTAssertEqual(try stringEncoder.encode(FloatBox(v: .nan))["v"] as? String, "NaN")

    // (c) .throw decoding strategy must reject raw NaN/Infinity; .convertFromString must decode
    // tokens.
    let throwingDecoder = Firestore.Decoder()
    throwingDecoder.nonConformingFloatDecodingStrategy = .throw
    for raw in [Double.nan, Double.infinity, -Double.infinity] {
      do {
        _ = try throwingDecoder.decode(DoubleBox.self, from: ["v": raw])
        XCTFail("Expected DecodingError.dataCorrupted for raw \(raw) under .throw")
      } catch DecodingError.dataCorrupted {
        // Expected.
      }
    }

    let stringDecoder = Firestore.Decoder()
    stringDecoder.nonConformingFloatDecodingStrategy = .convertFromString(
      positiveInfinity: "+INF",
      negativeInfinity: "-INF",
      nan: "NaN"
    )
    XCTAssertEqual(try stringDecoder.decode(DoubleBox.self, from: ["v": "+INF"]).v, .infinity)
    XCTAssertEqual(try stringDecoder.decode(DoubleBox.self, from: ["v": "-INF"]).v, -.infinity)
    XCTAssertTrue(try stringDecoder.decode(DoubleBox.self, from: ["v": "NaN"]).v.isNaN)
    XCTAssertEqual(try stringDecoder.decode(FloatBox.self, from: ["v": "+INF"]).v, .infinity)
    XCTAssertTrue(try stringDecoder.decode(FloatBox.self, from: ["v": "NaN"]).v.isNaN)

    // (d) Decoding Double(1e300) into Float must throw DecodingError.dataCorrupted rather than
    // overflow.
    do {
      let overflowed = try throwingDecoder.decode(FloatBox.self, from: ["v": 1e300])
      XCTFail(
        "Expected DecodingError.dataCorrupted when decoding 1e300 as Float, got \(overflowed.v)"
      )
    } catch DecodingError.dataCorrupted {
      // Expected.
    }
  }

  // MARK: - P0-33: Optional decoding on missing documents

  func testP0_33_OptionalDecodingOnNonExistentDocumentReturnsNil() async throws {
    struct SimpleModel: Codable, Equatable {
      let name: String
    }

    let (db, _) = makeMemoryFirestore()
    try await db.disableNetwork()
    let ref = db.collection("missing").document("doc1")

    // Direct DocumentSnapshot with document == nil.
    let missingSnap = DocumentSnapshot(
      firestore: db,
      key: ref.key,
      document: nil,
      metadata: SnapshotMetadata.shared(hasPendingWrites: false, isFromCache: true)
    )
    let optionalDirect = try missingSnap.data(as: SimpleModel?.self)
    XCTAssertNil(
      optionalDirect,
      "DocumentSnapshot.data(as: Model?.self) on a missing document must return nil"
    )

    do {
      _ = try missingSnap.data(as: SimpleModel.self)
      XCTFail(
        "DocumentSnapshot.data(as: Model.self) on a missing document must throw DecodingError.valueNotFound"
      )
    } catch DecodingError.valueNotFound {
      // Expected.
    }

    // End-to-end getDocument(as: Model?.self) with a cached .noDocument tombstone.
    let engine = try db.ensureEngine()
    let version = SnapshotVersion(seconds: 10, nanoseconds: 0)
    try await engine.applyRemoteDocuments(
      [MutableDocument(key: ref.key, state: .noDocument, version: version, readTime: version)],
      snapshotVersion: version
    )

    let optionalFetched = try await ref.getDocument(as: SimpleModel?.self, source: .cache)
    XCTAssertNil(
      optionalFetched,
      "DocumentReference.getDocument(as: Model?.self) on a missing document must return nil"
    )

    do {
      _ = try await ref.getDocument(as: SimpleModel.self, source: .cache)
      XCTFail(
        "DocumentReference.getDocument(as: Model.self) on a missing document must throw DecodingError.valueNotFound"
      )
    } catch DecodingError.valueNotFound {
      // Expected.
    }

    let cbDone = AuditAsyncSignal()
    let cbResult = TestLockedBox<Result<SimpleModel?, any Error>?>(nil)
    ref.getDocument(as: SimpleModel?.self, source: .cache) { result in
      cbResult.set(result)
      cbDone.signal()
    }
    let cbCompleted = await cbDone.wait(timeoutSeconds: 2.0)
    XCTAssertTrue(cbCompleted)
    if let outcome = cbResult.get() {
      switch outcome {
      case let .success(value):
        XCTAssertNil(
          value,
          "Callback getDocument(as: Model?.self) on a missing document must return .success(nil)"
        )
      case let .failure(error):
        XCTFail("Callback getDocument(as: Model?.self) on a missing document threw \(error)")
      }
    }

    try await db.terminate()
  }

  // MARK: - P1-42: Firestore.settings defensive copy

  func testP1_42_FirestoreSettingsDefensiveCopiesOnInitGetAndSet() {
    let initial = FirestoreSettings()
    initial.host = "initial.example.com"
    initial.cacheSettings = MemoryCacheSettings()
    let db = Firestore(projectID: "p1-42", settings: initial)

    // (a) Mutating the settings passed to init must not mutate db.settings.
    initial.host = "mutated-after-init.example.com"
    XCTAssertEqual(db.settings.host, "initial.example.com")

    // (b) Mutating the settings returned by db.settings getter must not mutate db.settings.
    let readCopy = db.settings
    readCopy.host = "mutated-after-get.example.com"
    XCTAssertEqual(db.settings.host, "initial.example.com")

    // (c) Mutating a settings object after assigning db.settings must not mutate db.settings.
    let assigned = FirestoreSettings()
    assigned.host = "assigned.example.com"
    assigned.isSSLEnabled = true
    assigned.cacheSettings = MemoryCacheSettings()
    db.settings = assigned
    assigned.isSSLEnabled = false
    XCTAssertTrue(db.settings.isSSLEnabled)
  }

  // MARK: - P1-44: SerialTaskQueue ordering and addSnapshotsInSyncListener synchronization

  func testP1_44_AsyncWritesAndClearPersistenceDrainPendingCallbackQueue() async throws {
    // Part 1: Callback setData(["v": 1]) followed immediately by async setData(["v": 2]).
    let transport = AuditControllableTransport(requiresWriteStreamHandshakeAck: false)
    let sendCount = TestLockedBox<Int>(0)
    await transport.setSendHook { [weak transport] _, path, _ in
      guard path == FirestoreClient.writeRPCPath, let transport else { return }
      var current = 0
      sendCount.mutate { count in
        count += 1
        current = count
      }
      // First write payload is the handshake; subsequent payloads are mutation batches.
      if current >= 2, let stream = await transport.latestBidiStream(forPath: path) {
        let ack = FacadeAndCodableAuditTests.makeWriteAckBytes(commitSeconds: Int64(100 + current))
        stream.push(.message(ack))
      }
    }
    let (db, _) = makeMemoryFirestore(transport: transport)
    _ = try db.ensureEngine()
    let ref = db.collection("order").document("d1")

    // Stall operationQueue briefly so callback setData(["v": 1]) is genuinely queued when async
    // setData(["v": 2]) begins.
    db.enqueueOperation {
      try? await Task.sleep(nanoseconds: 120_000_000)
    }
    ref.setData(["v": 1], completion: nil)

    let finalValue: Int64? = try await withAuditTimeout(
      seconds: 2.0,
      description: "P1-44 async setData ordering"
    ) {
      try await ref.setData(["v": 2])
      await db.drainPendingOperations()
      try await db.waitForPendingWrites()
      let snap = try await ref.getDocument(source: .cache)
      return (snap.get("v") as? NSNumber)?.int64Value
    }
    XCTAssertEqual(
      finalValue,
      2,
      "Async setData([\"v\": 2]) must drain pending callback setData([\"v\": 1]) so v=2 wins deterministically"
    )
    try await db.terminate()

    // Part 2: Callback terminate(completion: nil) followed immediately by async clearPersistence().
    let tempDir = try makeTempDir(prefix: "p1-44-clear")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (dbSQLite, _) = makeSQLiteFirestore(directory: tempDir)
    try await dbSQLite.disableNetwork()

    dbSQLite.enqueueOperation {
      try? await Task.sleep(nanoseconds: 120_000_000)
    }
    dbSQLite.terminate(completion: nil)

    try await withAuditTimeout(
      seconds: 2.0,
      description: "P1-44 clearPersistence after queued terminate"
    ) {
      try await dbSQLite.clearPersistence()
    }
  }

  func testP1_44_AddSnapshotsInSyncListenerSynchronizesRemovalWithCallback() async throws {
    let callbackQueue = DispatchQueue(label: "audit.p1-44.sync.callback")
    let (db, _) = makeMemoryFirestore(dispatchQueue: callbackQueue)
    try await db.disableNetwork()

    let entered = AuditAsyncSignal()
    let exited = AuditAsyncSignal()
    let removeReturned = TestLockedBox<Bool>(false)
    let callbackObservedPostRemove = TestLockedBox<Bool>(false)

    let reg = db.addSnapshotsInSyncListener {
      entered.signal()
      Thread.sleep(forTimeInterval: 0.15)
      if removeReturned.get() {
        callbackObservedPostRemove.set(true)
      }
      exited.signal()
    }

    let didEnter = await entered.wait(timeoutSeconds: 2.0)
    XCTAssertTrue(didEnter, "Expected initial snapshotsInSync callback")
    reg.remove()
    removeReturned.set(true)
    let didExit = await exited.wait(timeoutSeconds: 2.0)
    XCTAssertTrue(didExit, "Expected in-flight callback to finish")

    XCTAssertFalse(
      callbackObservedPostRemove.get(),
      "ListenerRegistration.remove() returned before the active snapshotsInSync callback completed"
    )
    try await db.terminate()
  }

  // MARK: - P1-45: Terminated-client API contract

  func testP1_45_TerminatedClientRejectsCallbacksEmptyBatchAndGetQuery() async throws {
    let (db, _) = makeMemoryFirestore()
    try await db.disableNetwork()
    try await db.terminate()

    let ref = db.collection("items").document("d1")
    let query = db.collection("items")

    // (a) Callback getDocument and getDocuments must raise FIRIllegalStateException or fail
    // promptly without hanging.
    let docSignal = AuditAsyncSignal()
    let docErr = TestLockedBox<(any Error)?>(nil)
    let docEx = catchObjCException {
      ref.getDocument(source: .cache) { _, err in
        docErr.set(err)
        docSignal.signal()
      }
    }
    if let docEx {
      XCTAssertEqual(docEx.domain, "FIRIllegalStateException")
    } else {
      let didComplete = await docSignal.wait(timeoutSeconds: 0.5)
      XCTAssertTrue(
        didComplete,
        "getDocument(completion:) on a terminated client hung indefinitely"
      )
      XCTAssertNotNil(docErr.get())
    }

    let querySignal = AuditAsyncSignal()
    let queryErr = TestLockedBox<(any Error)?>(nil)
    let queryEx = catchObjCException {
      query.getDocuments(source: .cache) { _, err in
        queryErr.set(err)
        querySignal.signal()
      }
    }
    if let queryEx {
      XCTAssertEqual(queryEx.domain, "FIRIllegalStateException")
    } else {
      let didComplete = await querySignal.wait(timeoutSeconds: 0.5)
      XCTAssertTrue(
        didComplete,
        "getDocuments(completion:) on a terminated client hung indefinitely"
      )
      XCTAssertNotNil(queryErr.get())
    }

    // (b) Empty WriteBatch.commit() on a terminated client must fail rather than silently succeed.
    let batchSignal = AuditAsyncSignal()
    let batchErr = TestLockedBox<(any Error)?>(nil)
    let batchEx = catchObjCException {
      db.batch().commit { err in
        batchErr.set(err)
        batchSignal.signal()
      }
    }
    if let batchEx {
      XCTAssertEqual(batchEx.domain, "FIRIllegalStateException")
    } else {
      let didComplete = await batchSignal.wait(timeoutSeconds: 0.5)
      XCTAssertTrue(didComplete)
      XCTAssertNotNil(
        batchErr.get(),
        "Empty WriteBatch.commit(completion:) on a terminated client must fail"
      )
    }

    let asyncBatchRejected: Bool = try await withAuditTimeout(
      seconds: 2.0,
      description: "P1-45 async empty batch commit on terminated client"
    ) {
      do {
        try await db.batch().commit()
        return false
      } catch {
        return true
      }
    }
    XCTAssertTrue(
      asyncBatchRejected,
      "Async empty WriteBatch.commit() on a terminated client must throw"
    )

    // (c) getQuery(named:) on a terminated client must raise FIRIllegalStateException rather than
    // returning nil.
    let getQueryEx = catchObjCException {
      db.getQuery(named: "q") { _ in }
    }
    XCTAssertEqual(
      getQueryEx?.domain,
      "FIRIllegalStateException",
      "getQuery(named:completion:) on a terminated client must raise FIRIllegalStateException"
    )
  }

  // MARK: - P1-48: FirestoreSettings & useEmulator validations

  func testP1_48_SettingsAndEmulatorValidations() {
    // (a) Disabling SSL against default host firestore.googleapis.com must be rejected.
    let (dbSSL, _) = makeMemoryFirestore()
    let insecureSettings = FirestoreSettings()
    insecureSettings.isSSLEnabled = false
    let sslEx = catchObjCException {
      dbSSL.settings = insecureSettings
    }
    XCTAssertNotNil(
      sslEx,
      "Applying isSSLEnabled = false with default host firestore.googleapis.com must raise an exception"
    )
    if let domain = sslEx?.domain {
      XCTAssertTrue(
        domain == "FIRIllegalStateException" || domain == "FIRInvalidArgumentException",
        "Expected FIRIllegalStateException or FIRInvalidArgumentException, got \(domain)"
      )
    }

    // (b) cacheSizeBytes < 1 MiB (and != FirestoreCacheSizeUnlimited) must raise
    // FIRInvalidArgumentException.
    let badCacheSettings = FirestoreSettings()
    for invalidSize: Int64 in [512, 0, -2] {
      let cacheEx = catchObjCException {
        badCacheSettings.cacheSizeBytes = invalidSize
      }
      XCTAssertEqual(
        cacheEx?.domain,
        "FIRInvalidArgumentException",
        "cacheSizeBytes = \(invalidSize) must raise FIRInvalidArgumentException"
      )
    }
    let validCacheSettings = FirestoreSettings()
    XCTAssertNil(catchObjCException {
      validCacheSettings.cacheSizeBytes = FirestoreCacheSizeUnlimited
    })
    XCTAssertNil(catchObjCException { validCacheSettings.cacheSizeBytes = 1_048_576 })

    // (c) useEmulator must reject empty host and out-of-range ports.
    let invalidEmulatorArgs: [(String, Int)] = [
      ("", 8080),
      ("localhost", 0),
      ("localhost", -1),
      ("localhost", 70000),
    ]
    for (host, port) in invalidEmulatorArgs {
      let (dbEmu, _) = makeMemoryFirestore()
      let emuEx = catchObjCException {
        dbEmu.useEmulator(withHost: host, port: port)
      }
      XCTAssertEqual(
        emuEx?.domain,
        "FIRInvalidArgumentException",
        "useEmulator(withHost: \"\(host)\", port: \(port)) must raise FIRInvalidArgumentException"
      )
    }
  }

  // MARK: - P1-49: sanitizePathComponent collision & traversal safety

  func testP1_49_SanitizePathComponentPreventsCollisionsAndTraversal() {
    let dbColon = Firestore(projectID: "proj", databaseID: "a:b")
    let dbUnderscore = Firestore(projectID: "proj", databaseID: "a_b")
    XCTAssertNotEqual(
      dbColon.resolvePersistenceFileURLLocked().standardizedFileURL,
      dbUnderscore.resolvePersistenceFileURLLocked().standardizedFileURL,
      "Database IDs 'a:b' and 'a_b' must not collide onto the same persistence file URL"
    )

    let customRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
      "p1-49-root",
      isDirectory: true
    )
    let customSettings = FirestoreSettings()
    customSettings.persistenceDirectoryURL = customRoot
    let dbCustom1 = Firestore(
      projectID: "c",
      databaseID: "d",
      persistenceKey: "a_b",
      settings: customSettings
    )
    let dbCustom2 = Firestore(
      projectID: "b_c",
      databaseID: "d",
      persistenceKey: "a",
      settings: customSettings
    )
    XCTAssertNotEqual(
      dbCustom1.resolvePersistenceFileURLLocked().standardizedFileURL,
      dbCustom2.resolvePersistenceFileURLLocked().standardizedFileURL,
      "Distinct (persistenceKey, projectID) pairs must not collide in persistenceDirectoryURL"
    )

    XCTAssertNotEqual(Firestore.sanitizePathComponent(".."), "..")
    XCTAssertNotEqual(Firestore.sanitizePathComponent("."), ".")

    let dbSafe = Firestore(projectID: "proj-boundary", databaseID: "normal")
    let projectRoot = dbSafe.resolvePersistenceFileURLLocked()
      .deletingLastPathComponent() // sqlite_beta
      .deletingLastPathComponent() // normal
      .deletingLastPathComponent() // proj-boundary
      .standardizedFileURL

    for maliciousDB in ["..", "../escape", "."] {
      let dbTraverse = Firestore(projectID: "proj-boundary", databaseID: maliciousDB)
      let resolved = dbTraverse.resolvePersistenceFileURLLocked().standardizedFileURL
      XCTAssertTrue(
        resolved.path.hasPrefix(projectRoot.path + "/"),
        "Database ID '\(maliciousDB)' traversed outside project persistence root: \(resolved.path)"
      )
    }
  }

  // MARK: - P1-50: PersistentCacheIndexManager & setIndexConfiguration

  func testP1_50_SetIndexConfigurationOverridesAndDeleteAllIndexesClearsSQLite() async throws {
    let tempDir = try makeTempDir(prefix: "p1-50-indexes")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let (db, _) = makeSQLiteFirestore(directory: tempDir)
    try await db.disableNetwork()

    func applyIndexJSON(_ json: String) async throws -> (any Error)? {
      try await withAuditTimeout(seconds: 2.0, description: "P1-50 setIndexConfiguration") {
        await withCheckedContinuation { (cont: CheckedContinuation<(any Error)?, Never>) in
          db.setIndexConfiguration(json) { err in
            cont.resume(returning: err)
          }
        }
      }
    }

    let json1 = """
    {
      "indexes": [
        {
          "collectionGroup": "items",
          "queryScope": "COLLECTION",
          "fields": [
            {"fieldPath": "a", "order": "ASCENDING"},
            {"fieldPath": "b", "order": "DESCENDING"}
          ]
        }
      ]
    }
    """
    let err1 = try await applyIndexJSON(json1)
    XCTAssertNil(err1)
    let engine = try db.ensureEngine()
    let itemsAfter1 = try await engine.auditFieldIndexes(for: "items")
    XCTAssertEqual(itemsAfter1.count, 1)

    // (a) Second setIndexConfiguration with different JSON must OVERRIDE, removing prior 'items'
    // index.
    let json2 = """
    {
      "indexes": [
        {
          "collectionGroup": "orders",
          "queryScope": "COLLECTION",
          "fields": [
            {"fieldPath": "total", "order": "DESCENDING"}
          ]
        }
      ]
    }
    """
    let err2 = try await applyIndexJSON(json2)
    XCTAssertNil(err2)
    let itemsAfter2 = try await engine.auditFieldIndexes(for: "items")
    let ordersAfter2 = try await engine.auditFieldIndexes(for: "orders")
    XCTAssertTrue(
      itemsAfter2.isEmpty,
      "setIndexConfiguration must override previous indexes rather than appending additively"
    )
    XCTAssertEqual(ordersAfter2.count, 1)

    // (b) persistentCacheIndexManager.deleteAllIndexes() must actually delete configured SQLite
    // indexes.
    let manager = try XCTUnwrap(db.persistentCacheIndexManager)
    manager.deleteAllIndexes()
    await db.drainPendingOperations()
    let ordersAfterDelete = try await engine.auditFieldIndexes(for: "orders")
    XCTAssertTrue(
      ordersAfterDelete.isEmpty,
      "PersistentCacheIndexManager.deleteAllIndexes() must remove configured indexes from SQLiteIndexManager"
    )

    // (c) Backtick-quoted server-format fieldPath in index JSON must parse as a single segment.
    let backtickJSON = """
    {
      "indexes": [
        {
          "collectionGroup": "escaped",
          "queryScope": "COLLECTION",
          "fields": [
            {"fieldPath": "`a.b`", "order": "ASCENDING"},
            {"fieldPath": "`x*y`", "order": "DESCENDING"}
          ]
        }
      ]
    }
    """
    let errBacktick = try await applyIndexJSON(backtickJSON)
    XCTAssertNil(errBacktick, "Backtick-quoted field paths in index JSON must parse cleanly")
    let escapedIndexes = try await engine.auditFieldIndexes(for: "escaped")
    XCTAssertEqual(escapedIndexes.count, 1)
    XCTAssertEqual(
      escapedIndexes.first?.segments.first?.fieldPath,
      FirestoreCore.FieldPath(["a.b"])
    )
    XCTAssertEqual(escapedIndexes.first?.segments.last?.fieldPath, FirestoreCore.FieldPath(["x*y"]))
    try await db.terminate()

    // (c) With MemoryCacheSettings (persistent cache disabled), setIndexConfiguration must be a
    // clean no-op.
    let (memDB, _) = makeMemoryFirestore()
    let memErr: (any Error)? = try await withAuditTimeout(
      seconds: 2.0,
      description: "P1-50 setIndexConfiguration memory no-op"
    ) {
      await withCheckedContinuation { (cont: CheckedContinuation<(any Error)?, Never>) in
        memDB.setIndexConfiguration("{}") { err in
          cont.resume(returning: err)
        }
      }
    }
    XCTAssertNil(
      memErr,
      "setIndexConfiguration must succeed as a no-op when persistent cache is disabled"
    )
    try await memDB.terminate()
  }

  // MARK: - P1-51: Snapshot metadata validation, value equality, NSCopying, lazy .snapshots

  func testP1_51_DocumentChangesWithMetadataThrowsWhenExcluded() async throws {
    let (db, _) = makeMemoryFirestore()
    try await db.disableNetwork()
    let col = db.collection("items")
    col.document("d1").setData(["name": "one"], completion: nil)
    await db.drainPendingOperations()

    let snapWithoutMeta: QuerySnapshot = try await withAuditTimeout(
      seconds: 2.0,
      description: "P1-51 listener without metadata changes"
    ) {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<
        QuerySnapshot,
        any Error
      >) in
        let resumed = TestLockedBox<Bool>(false)
        let regBox = TestLockedBox<(any ListenerRegistration)?>(nil)
        let reg = col.addSnapshotListener(includeMetadataChanges: false) { snap, err in
          var shouldResume = false
          resumed.mutate { flag in
            if !flag {
              flag = true
              shouldResume = true
            }
          }
          guard shouldResume else { return }
          regBox.get()?.remove()
          if let err {
            cont.resume(throwing: err)
          } else if let snap {
            cont.resume(returning: snap)
          }
        }
        regBox.set(reg)
      }
    }

    let ex = catchObjCException {
      _ = snapWithoutMeta.documentChanges(includeMetadataChanges: true)
    }
    XCTAssertEqual(
      ex?.domain,
      "FIRInvalidArgumentException",
      "Calling documentChanges(includeMetadataChanges: true) on a snapshot excluding metadata changes must raise FIRInvalidArgumentException"
    )
    try await db.terminate()
  }

  func testP1_51_QuerySnapshotDocumentChangeAndFilterValueEquality() async throws {
    let (db, _) = makeMemoryFirestore()
    try await db.disableNetwork()
    let col = db.collection("items")
    col.document("d1").setData(["v": 1], completion: nil)
    await db.drainPendingOperations()

    let snap1 = try await col.getDocuments(source: .cache)
    let snap2 = try await col.getDocuments(source: .cache)
    XCTAssertTrue(snap1.isEqual(snap2), "Identical QuerySnapshots must compare equal by value")
    XCTAssertEqual(snap1.hash, snap2.hash)

    let dc1 = try XCTUnwrap(snap1.documentChanges.first)
    let dc2 = try XCTUnwrap(snap2.documentChanges.first)
    XCTAssertTrue(dc1.isEqual(dc2), "Identical DocumentChanges must compare equal by value")
    XCTAssertEqual(dc1.hash, dc2.hash)

    let f1 = FirebaseFirestore.Filter.whereField("a", isEqualTo: 1)
    let f2 = FirebaseFirestore.Filter.whereField("a", isEqualTo: 1)
    XCTAssertTrue(f1.isEqual(f2), "Identical field Filters must compare equal by value")
    XCTAssertEqual(f1.hash, f2.hash)

    let c1 = FirebaseFirestore.Filter.orFilter([
      FirebaseFirestore.Filter.whereField("a", isEqualTo: 1),
      FirebaseFirestore.Filter.whereField("b", isEqualTo: "x"),
    ])
    let c2 = FirebaseFirestore.Filter.orFilter([
      FirebaseFirestore.Filter.whereField("a", isEqualTo: 1),
      FirebaseFirestore.Filter.whereField("b", isEqualTo: "x"),
    ])
    XCTAssertTrue(c1.isEqual(c2), "Identical composite Filters must compare equal by value")
    XCTAssertEqual(c1.hash, c2.hash)

    try await db.terminate()
  }

  func testP1_51_BSONAndSentinelTypesConformToNSCopying() {
    let values: [(String, NSObject)] = [
      ("MinKey", MinKey.shared),
      ("MaxKey", MaxKey.shared),
      ("RegexValue", RegexValue(pattern: "^abc$", options: "i")),
      ("Int32Value", Int32Value(7)),
      ("Decimal128Value", Decimal128Value("1.23")),
      ("BSONObjectId", BSONObjectId("507f1f77bcf86cd799439011")),
      ("BSONTimestamp", BSONTimestamp(seconds: 100, increment: 2)),
    ]
    for (name, value) in values {
      guard let copying = value as? NSCopying else {
        XCTFail("\(name) must conform to NSCopying")
        continue
      }
      let copied = copying.copy(with: nil)
      XCTAssertTrue(value.isEqual(copied), "\(name).copy(with: nil) must produce an equal object")
    }
  }

  func testP1_51_SnapshotsAsyncSequenceIsLazyAndDoesNotLeakListeners() async throws {
    guard #available(macOS 15.0, iOS 18.0, tvOS 18.0, visionOS 2.0, *) else {
      throw XCTSkip("Snapshots AsyncSequence requires macOS 15.0 / iOS 18.0+")
    }
    let (db, _) = makeMemoryFirestore()
    try await db.disableNetwork()
    let engine = try db.ensureEngine()

    var docSeq: Optional = db.collection("items").document("d1").snapshots
    var querySeq: Optional = db.collection("items").snapshots
    await db.drainPendingOperations()

    let eagerCount = await engine.auditActiveListenerCount
    XCTAssertEqual(
      eagerCount,
      0,
      "Creating .snapshots without iterating must be lazy and attach 0 listeners (active=\(eagerCount))"
    )

    // Dropping uniterated sequences must also leave 0 leaked listeners (no
    // continuation/registration retain cycle).
    docSeq = nil
    querySeq = nil
    _ = (docSeq, querySeq)
    await db.drainPendingOperations()

    let afterDropCount = await engine.auditActiveListenerCount
    XCTAssertEqual(
      afterDropCount,
      0,
      "Dropping uniterated .snapshots sequences must leave 0 leaked listeners (active=\(afterDropCount))"
    )
    try await db.terminate()
  }

  // MARK: - P1-52: Query & Filter validations

  func testP1_52_QueryLimitInt32SaturationAndNoOverflowTrap() throws {
    assertCrashProbeExitsCleanly("query-limit-int32-overflow")

    let (db, _) = makeMemoryFirestore()
    let col = db.collection("items")
    let serializer = RemoteSerializer(databaseID: db.databaseID)

    for (label, builder) in [
      ("limit(to: Int.max)", { col.limit(to: Int.max) }),
      ("limit(toLast: Int.max)", { col.order(by: "x").limit(toLast: Int.max) }),
      ("limit(to: Int32.max + 100)", { col.limit(to: Int(Int32.max) + 100) }),
    ] {
      var builtQuery: FirebaseFirestore.Query?
      let ex = catchObjCException {
        builtQuery = builder()
      }
      if let ex {
        XCTAssertEqual(
          ex.domain,
          "FIRInvalidArgumentException",
          "\(label) raised unexpected exception \(ex.domain)"
        )
      } else if let q = builtQuery {
        if let rawLimit = q.coreQuery.limit {
          XCTAssertLessThanOrEqual(
            rawLimit,
            Int(Int32.max),
            "\(label) must saturate or reject limits above Int32.max instead of storing \(rawLimit)"
          )
          if rawLimit <= Int(Int32.max) {
            XCTAssertNoThrow(try serializer.encodeTargetBytes(query: q.coreQuery, targetID: 2))
          }
        }
      }
    }
  }

  func testP1_52_AsyncGetDocumentsRejectsLimitToLastWithoutOrderBy() async throws {
    let (db, _) = makeMemoryFirestore()
    try await db.disableNetwork()
    let invalidQuery = db.collection("items").limit(toLast: 5)

    do {
      _ = try await invalidQuery.getDocuments(source: .cache)
      XCTFail(
        "Async getDocuments() on limit(toLast:) without order(by:) must fail with invalidArgument"
      )
    } catch {
      let nsErr = error as NSError
      XCTAssertEqual(nsErr.domain, FirestoreErrorDomain)
      XCTAssertEqual(nsErr.code, FirestoreErrorCode.invalidArgument.rawValue)
    }
    try await db.terminate()
  }

  func testP1_52_CursorValuesOnUnorderedQueryThrowsInvalidArgument() {
    let (db, _) = makeMemoryFirestore()
    let col = db.collection("items")

    for (label, call) in [
      ("start(at:)", { _ = col.start(at: ["val"]) }),
      ("start(after:)", { _ = col.start(after: ["val"]) }),
      ("end(at:)", { _ = col.end(at: ["val"]) }),
      ("end(before:)", { _ = col.end(before: ["val"]) }),
    ] {
      let ex = catchObjCException(call)
      XCTAssertEqual(
        ex?.domain,
        "FIRInvalidArgumentException",
        "\(label) with values on a query without explicit order(by:) must raise FIRInvalidArgumentException"
      )
    }
  }

  func testP1_52_EmptyCompositeFiltersAreStrippedAndMatchAllDocs() async throws {
    let (db, _) = makeMemoryFirestore()
    try await db.disableNetwork()
    let col = db.collection("items")
    col.document("d1").setData(["a": 1], completion: nil)
    col.document("d2").setData(["a": 2], completion: nil)
    await db.drainPendingOperations()

    let orEmptyQuery = col.whereFilter(FirebaseFirestore.Filter.orFilter([]))
    XCTAssertTrue(orEmptyQuery.coreQuery.filters.isEmpty, "Empty orFilter([]) must be stripped")
    let orSnap = try await orEmptyQuery.getDocuments(source: .cache)
    XCTAssertEqual(orSnap.count, 2, "whereFilter(orFilter([])) must match all documents")

    let andEmptyQuery = col.whereFilter(FirebaseFirestore.Filter.andFilter([]))
    XCTAssertTrue(andEmptyQuery.coreQuery.filters.isEmpty, "Empty andFilter([]) must be stripped")
    let andSnap = try await andEmptyQuery.getDocuments(source: .cache)
    XCTAssertEqual(andSnap.count, 2)

    let nestedEmpty = col.whereFilter(
      FirebaseFirestore.Filter.andFilter([
        FirebaseFirestore.Filter.orFilter([]),
        FirebaseFirestore.Filter.whereField("a", isEqualTo: 1),
      ])
    )
    let nestedSnap = try await nestedEmpty.getDocuments(source: .cache)
    XCTAssertEqual(nestedSnap.count, 1)
    XCTAssertEqual(nestedSnap.documents.first?.documentID, "d1")
    try await db.terminate()
  }

  func testP1_52_NSPredicateModifierAndEmptyCompoundValidation() {
    let (db, _) = makeMemoryFirestore()
    let col = db.collection("items")

    let anyEx = catchObjCException {
      _ = col.filter(using: NSPredicate(format: "ANY tags == 'a'"))
    }
    XCTAssertEqual(
      anyEx?.domain,
      "FIRInvalidArgumentException",
      "Comparison predicate with non-.direct modifier (ANY) must raise FIRInvalidArgumentException"
    )

    let emptyAndEx = catchObjCException {
      _ = col.filter(using: NSCompoundPredicate(andPredicateWithSubpredicates: []))
    }
    XCTAssertEqual(
      emptyAndEx?.domain,
      "FIRInvalidArgumentException",
      "Empty AND NSCompoundPredicate must raise FIRInvalidArgumentException"
    )
  }

  func testP1_52_CrossDatabaseDocumentIDFilterAndNestedArrayContainsAny() {
    let (db1, _) = makeMemoryFirestore(projectID: "proj-one")
    let (db2, _) = makeMemoryFirestore(projectID: "proj-two")
    let col = db1.collection("c")

    let crossDBEx = catchObjCException {
      _ = col.whereField(
        FirebaseFirestore.FieldPath.documentID(),
        isEqualTo: db2.collection("c").document("d")
      )
    }
    XCTAssertEqual(
      crossDBEx?.domain,
      "FIRInvalidArgumentException",
      "Querying FieldPath.documentID() with a DocumentReference from another database must raise FIRInvalidArgumentException"
    )

    let nestedArrayEx = catchObjCException {
      _ = col.whereField("tags", arrayContainsAny: [[1, 2]])
    }
    XCTAssertEqual(
      nestedArrayEx?.domain,
      "FIRInvalidArgumentException",
      "arrayContainsAny with nested array elements must raise FIRInvalidArgumentException"
    )
  }

  // MARK: - P1-53: LoadBundleTask & AggregateField

  func testP1_53_LoadBundleInputStreamReadsPastTransientHasBytesAvailableFalse() async throws {
    let (db, _) = makeMemoryFirestore(projectID: "bundle-stream-proj")
    try await db.disableNetwork()
    let bundleBytes = Self.makeBundleData(
      projectID: "bundle-stream-proj",
      bundleID: "stream-bundle-1",
      docIDs: ["d1", "d2"]
    )
    let stream = TransientUnavailableInputStream(data: bundleBytes, chunkSize: 16)

    let progress = try await withAuditTimeout(
      seconds: 2.0,
      description: "P1-53 loadBundle(InputStream)"
    ) {
      try await db.loadBundle(stream)
    }
    XCTAssertEqual(progress.state, .success)
    XCTAssertEqual(progress.documentsLoaded, 2)

    let snap = try await db.collection("items").document("d2").getDocument(source: .cache)
    XCTAssertTrue(snap.exists)
    XCTAssertEqual((snap.get("v") as? NSNumber)?.int64Value, 2)
    try await db.terminate()
  }

  func testP1_53_LoadBundleTaskObserverCancellationOrderingAndErrorProgress() async throws {
    let serialQueue = DispatchQueue(label: "audit.p1-53.bundle.callbacks")
    let (db, _) = makeMemoryFirestore(projectID: "bundle-task-proj", dispatchQueue: serialQueue)
    try await db.disableNetwork()

    // 1. removeAllObservers() must also cancel the completion observer.
    let validBundle = Self.makeBundleData(
      projectID: "bundle-task-proj",
      bundleID: "bundle-cancel-1",
      docIDs: ["d1"]
    )
    let completionFired = TestLockedBox<Bool>(false)
    db.enqueueOperation {
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    let cancelTask = db.loadBundle(validBundle) { _, _ in
      completionFired.set(true)
    }
    cancelTask.removeAllObservers()
    await db.drainPendingOperations()
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      serialQueue.async { cont.resume() }
    }
    XCTAssertFalse(
      completionFired.get(),
      "LoadBundleTask.removeAllObservers() must suppress the completion handler"
    )

    // 2. Observers must fire in deterministic registration order.
    let orderBundle = Self.makeBundleData(
      projectID: "bundle-task-proj",
      bundleID: "bundle-order-2",
      docIDs: ["d2"]
    )
    let observedOrder = TestLockedBox<[Int]>([])
    let doneSignal = AuditAsyncSignal()
    db.enqueueOperation {
      try? await Task.sleep(nanoseconds: 60_000_000)
    }
    let orderTask = db.loadBundle(orderBundle) { _, _ in
      doneSignal.signal()
    }
    for idx in 0 ..< 12 {
      orderTask.addObserver { progress in
        if progress.state == .success {
          observedOrder.mutate { $0.append(idx) }
        }
      }
    }
    let orderDone = await doneSignal.wait(timeoutSeconds: 2.0)
    XCTAssertTrue(orderDone)
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      serialQueue.async { cont.resume() }
    }
    XCTAssertEqual(
      observedOrder.get(),
      Array(0 ..< 12),
      "LoadBundleTask observers must be notified in registration order"
    )

    // 3. Failing a partially loaded bundle must preserve non-zero documentsLoaded and bytesLoaded.
    let partialCorruptBundle = Self.makeBundleData(
      projectID: "bundle-task-proj",
      bundleID: "bundle-partial-3",
      docIDs: ["d3", "d4"],
      corruptAfterFirstDoc: true
    )
    let errorProgressBox = TestLockedBox<FirebaseFirestore.LoadBundleTaskProgress?>(nil)
    let errSignal = AuditAsyncSignal()
    _ = db.loadBundle(partialCorruptBundle) { progress, _ in
      errorProgressBox.set(progress)
      errSignal.signal()
    }
    let errDone = await errSignal.wait(timeoutSeconds: 2.0)
    XCTAssertTrue(errDone)
    let errProgress = try XCTUnwrap(errorProgressBox.get())
    XCTAssertEqual(errProgress.state, .error)
    XCTAssertEqual(
      errProgress.documentsLoaded,
      1,
      "Failed LoadBundleTaskProgress must preserve documentsLoaded from partial progress"
    )
    XCTAssertGreaterThan(
      errProgress.bytesLoaded,
      0,
      "Failed LoadBundleTaskProgress must preserve bytesLoaded from partial progress"
    )
    try await db.terminate()
  }

  func testP1_53_AggregateFieldInvalidDottedPathsThrowInvalidArgument() {
    for badPath in ["a..b", ".bad", "bad.", "", "a/b", "a*b"] {
      let sumEx = catchObjCException {
        _ = FirebaseFirestore.AggregateField.sum(badPath)
      }
      XCTAssertEqual(
        sumEx?.domain,
        "FIRInvalidArgumentException",
        "AggregateField.sum(\"\(badPath)\") must raise FIRInvalidArgumentException"
      )

      let avgEx = catchObjCException {
        _ = FirebaseFirestore.AggregateField.average(badPath)
      }
      XCTAssertEqual(
        avgEx?.domain,
        "FIRInvalidArgumentException",
        "AggregateField.average(\"\(badPath)\") must raise FIRInvalidArgumentException"
      )
    }
  }

  // MARK: - P1-54: Codable key strategies

  func testP1_54_CodableKeyStrategiesCustomSnakeCaseDictionaryAndSuper() throws {
    // (a) decoder.keyDecodingStrategy = .custom must be invoked.
    struct CustomDecModel: Decodable, Equatable {
      let firstName: String
    }
    let customDec = Firestore.Decoder()
    customDec.keyDecodingStrategy = .custom { path in
      if path.last?.stringValue == "fn" {
        return AuditDynamicCodingKey(stringValue: "firstName")
      }
      return path.last!
    }
    let decodedCustom = try customDec.decode(CustomDecModel.self, from: ["fn": "Ada"])
    XCTAssertEqual(decodedCustom.firstName, "Ada")

    // (b) encoder.keyEncodingStrategy = .convertToSnakeCase acronym & leading underscore handling.
    struct SnakeEncModel: Encodable {
      let myURLProperty: String
      let _leadingCap: Int
      let _leading: Int
    }
    let snakeEnc = Firestore.Encoder()
    snakeEnc.keyEncodingStrategy = .convertToSnakeCase
    let encodedSnake = try snakeEnc.encode(
      SnakeEncModel(myURLProperty: "https://example.com", _leadingCap: 1, _leading: 2)
    )
    XCTAssertEqual(encodedSnake["my_url_property"] as? String, "https://example.com")
    XCTAssertEqual((encodedSnake["_leading_cap"] as? NSNumber)?.intValue, 1)
    XCTAssertEqual((encodedSnake["_leading"] as? NSNumber)?.intValue, 2)

    // (c) decoder.keyDecodingStrategy = .convertFromSnakeCase underscores, uppercase segment 0, and
    // allKeys.
    struct SnakeDecModel: Decodable, Equatable {
      let _leadingKey_: Int
      let upperCase: Int
      let ___: Int
    }
    struct AllKeysProbe: Decodable {
      let keys: [String]
      init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AuditDynamicCodingKey.self)
        keys = c.allKeys.map(\.stringValue).sorted()
      }
    }
    let snakeDec = Firestore.Decoder()
    snakeDec.keyDecodingStrategy = .convertFromSnakeCase
    let decodedSnake = try snakeDec.decode(
      SnakeDecModel.self,
      from: ["_leading_key_": 10, "UPPER_case": 20, "___": 30]
    )
    XCTAssertEqual(decodedSnake, SnakeDecModel(_leadingKey_: 10, upperCase: 20, ___: 30))

    let probed = try snakeDec.decode(AllKeysProbe.self, from: ["_leading_key_": 1, "UPPER_case": 2])
    XCTAssertEqual(probed.keys, ["_leadingKey_", "upperCase"])

    // (d) Dictionary<String, Int> keys must NOT be converted by snake_case strategies.
    struct DictHolder: Codable, Equatable {
      let myMap: [String: Int]
    }
    let encodedDict = try snakeEnc.encode(DictHolder(myMap: ["myKey": 1]))
    let innerMap = try XCTUnwrap(encodedDict["my_map"] as? [String: Any])
    XCTAssertEqual((innerMap["myKey"] as? NSNumber)?.intValue, 1)
    XCTAssertNil(
      innerMap["my_key"],
      "Dictionary<String, Int> keys must not be snake-cased on encode"
    )

    let decodedDict = try snakeDec.decode(DictHolder.self, from: ["my_map": ["my_key": 7]])
    XCTAssertEqual(decodedDict.myMap["my_key"], 7)
    XCTAssertNil(
      decodedDict.myMap["myKey"],
      "Dictionary<String, Int> keys must not be camel-cased on decode"
    )

    // (e) superEncoder() / superDecoder() must apply key conversion to "super".
    struct SuperPayload: Codable, Equatable {
      let x: Int
    }
    struct SuperWrapper: Codable, Equatable {
      let inner: SuperPayload
      enum CodingKeys: String, CodingKey { case tag }

      init(inner: SuperPayload) { self.inner = inner }

      init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let sd = try c.superDecoder()
        inner = try SuperPayload(from: sd)
      }

      func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        let se = c.superEncoder()
        try inner.encode(to: se)
      }
    }

    let upperEnc = Firestore.Encoder()
    upperEnc.keyEncodingStrategy = .custom { path in
      AuditDynamicCodingKey(stringValue: path.last!.stringValue.uppercased())
    }
    let superEncoded = try upperEnc.encode(SuperWrapper(inner: SuperPayload(x: 9)))
    XCTAssertNotNil(
      superEncoded["SUPER"],
      "superEncoder() must convert the 'super' key using keyEncodingStrategy"
    )

    let lowerDec = Firestore.Decoder()
    lowerDec.keyDecodingStrategy = .custom { path in
      AuditDynamicCodingKey(stringValue: path.last!.stringValue.lowercased())
    }
    let superDecoded = try lowerDec.decode(SuperWrapper.self, from: ["SUPER": ["X": 9]])
    XCTAssertEqual(superDecoded.inner.x, 9)
  }

  // MARK: - P1-55: Codable container protocol defects

  func testP1_55_ServerTimestampPreviousUnkeyedProbingAndRepeatedNestedContainer() throws {
    // (a) ServerTimestampBehavior.previous decoding non-Timestamp previous values.
    struct PreviousFieldsModel: Decodable, Equatable {
      let status: String
      let count: Int
    }
    let (db, _) = makeMemoryFirestore()
    let ref = db.collection("items").document("d1")
    let nowTS = FirestoreCore.Timestamp(seconds: 1000, nanoseconds: 0)
    let obj = ObjectValue([
      RawUTF8Key("status"): .serverTimestamp(localWriteTime: nowTS,
                                             previousValue: .string("draft")),
      RawUTF8Key("count"): .serverTimestamp(localWriteTime: nowTS, previousValue: .integer(7)),
    ])
    let doc = MutableDocument(key: ref.key, state: .found, data: obj)
    let snap = DocumentSnapshot(
      firestore: db,
      key: ref.key,
      document: doc,
      metadata: SnapshotMetadata.shared(hasPendingWrites: true, isFromCache: true)
    )
    let decodedPrev = try snap.data(as: PreviousFieldsModel.self, with: .previous)
    XCTAssertEqual(decodedPrev, PreviousFieldsModel(status: "draft", count: 7))

    // (b) _FirestoreUnkeyedDecodingContainer: failed decode must not advance currentIndex,
    // and decodeNil() at isAtEnd must throw DecodingError.valueNotFound.
    struct UnkeyedProbe: Decodable {
      let first: String
      let second: Int
      enum CodingKeys: String, CodingKey { case items }

      init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var u = try c.nestedUnkeyedContainer(forKey: .items)
        let wrongType = try? u.decode(Int.self)
        XCTAssertNil(wrongType)
        first = try u.decode(String.self)
        second = try u.decode(Int.self)
      }
    }
    struct EmptyUnkeyedDecodeNilProbe: Decodable {
      let threwValueNotFound: Bool
      enum CodingKeys: String, CodingKey { case items }

      init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var u = try c.nestedUnkeyedContainer(forKey: .items)
        do {
          _ = try u.decodeNil()
          threwValueNotFound = false
        } catch DecodingError.valueNotFound {
          threwValueNotFound = true
        }
      }
    }
    let decoder = Firestore.Decoder()
    let probed = try decoder.decode(UnkeyedProbe.self, from: ["items": ["hello", 42]])
    XCTAssertEqual(probed.first, "hello")
    XCTAssertEqual(probed.second, 42)

    let emptyNilProbe = try decoder.decode(
      EmptyUnkeyedDecodeNilProbe.self,
      from: ["items": [Any]()]
    )
    XCTAssertTrue(
      emptyNilProbe.threwValueNotFound,
      "UnkeyedDecodingContainer.decodeNil() at isAtEnd must throw DecodingError.valueNotFound"
    )

    // (c) Calling nestedContainer(keyedBy:forKey:) twice for the same key must merge rather than
    // overwrite.
    struct RepeatedNestedModel: Encodable {
      enum Outer: String, CodingKey { case nested, list }
      enum Inner: String, CodingKey { case a, b }

      func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Outer.self)
        var n1 = c.nestedContainer(keyedBy: Inner.self, forKey: .nested)
        try n1.encode(1, forKey: .a)
        var n2 = c.nestedContainer(keyedBy: Inner.self, forKey: .nested)
        try n2.encode(2, forKey: .b)

        var l1 = c.nestedUnkeyedContainer(forKey: .list)
        try l1.encode(10)
        var l2 = c.nestedUnkeyedContainer(forKey: .list)
        try l2.encode(20)
      }
    }
    let encoder = Firestore.Encoder()
    let encoded = try encoder.encode(RepeatedNestedModel())
    let nestedMap = try XCTUnwrap(encoded["nested"] as? [String: Any])
    XCTAssertEqual((nestedMap["a"] as? NSNumber)?.intValue, 1)
    XCTAssertEqual((nestedMap["b"] as? NSNumber)?.intValue, 2)
    let listArr = try XCTUnwrap(encoded["list"] as? [Any])
    XCTAssertEqual(listArr.compactMap { ($0 as? NSNumber)?.intValue }, [10, 20])
  }

  // MARK: - P1-56: Direct encodeToParsedData write validations

  func testP1_56_DirectEncodeToParsedDataEnforcesAllWriteValidations() async throws {
    let (db1, transport1) = makeMemoryFirestore(projectID: "proj-a")
    let (db2, _) = makeMemoryFirestore(projectID: "proj-b")
    try await db1.disableNetwork()
    let encoder = Firestore.Encoder()

    // (a) Cross-database DocumentReference inside setData(from:).
    struct RefHolder: Encodable {
      let ref: DocumentReference
    }
    XCTAssertThrowsError(
      try db1.collection("c").document("d").setData(
        from: RefHolder(ref: db2.collection("c").document("other"))
      ),
      "Encoding a cross-database DocumentReference via setData(from:) must throw"
    )

    // (b) WriteBatch and Transaction setData(from:forDocument:) must reject cross-database
    // documents.
    struct SimpleDoc: Encodable {
      let v: Int
    }
    let otherDoc = db2.collection("c").document("d")
    assertRejectsInvalidArgumentOrError("WriteBatch.setData(from:forDocument: otherDBDoc)") {
      try db1.batch().setData(from: SimpleDoc(v: 1), forDocument: otherDoc)
    }
    let txCtx = TransactionContext(
      databaseID: db1.databaseID,
      transport: transport1,
      metadata: GRPCMetadata()
    )
    let tx = Transaction(firestore: db1, context: txCtx)
    assertRejectsInvalidArgumentOrError("Transaction.setData(from:forDocument: otherDBDoc)") {
      try tx.setData(from: SimpleDoc(v: 1), forDocument: otherDoc)
    }

    // (c) Direct nested arrays and nested arrays inside arrayUnion via setData(from:).
    struct NestedArrayDoc: Encodable {
      let matrix: [[Int]]
    }
    struct ArrayUnionNestedDoc: Encodable {
      let tags: FieldValue
    }
    XCTAssertThrowsError(
      try encoder.encodeToParsedData(
        NestedArrayDoc(matrix: [[1, 2]]),
        databaseID: db1.databaseID,
        allowDelete: false,
        collectMask: false
      ),
      "Encoding [[Int]] via encodeToParsedData must throw"
    )
    XCTAssertThrowsError(
      try encoder.encodeToParsedData(
        ArrayUnionNestedDoc(tags: .arrayUnion([[1, 2]])),
        databaseID: db1.databaseID,
        allowDelete: false,
        collectMask: false
      ),
      "Encoding FieldValue.arrayUnion([[1, 2]]) via encodeToParsedData must throw"
    )

    // (d) Top-level no-op Encodable and top-level FieldValue.serverTimestamp() must throw.
    struct NoOpEncodable: Encodable {
      func encode(to encoder: any Encoder) throws {}
    }
    XCTAssertThrowsError(
      try encoder.encodeToParsedData(
        NoOpEncodable(),
        databaseID: db1.databaseID,
        allowDelete: false,
        collectMask: false
      ),
      "Top-level no-op Encodable must throw"
    )
    XCTAssertThrowsError(
      try encoder.encodeToParsedData(
        FieldValue.serverTimestamp(),
        databaseID: db1.databaseID,
        allowDelete: false,
        collectMask: false
      ),
      "Top-level FieldValue.serverTimestamp() must throw instead of emitting an empty map with root FieldPath([]) transform"
    )

    // (e) Empty "" and reserved "__foo__" keys must throw; Timestamp must truncate to microseconds.
    struct EmptyKeyDoc: Encodable {
      func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: AuditDynamicCodingKey.self)
        try c.encode(1, forKey: AuditDynamicCodingKey(stringValue: ""))
      }
    }
    struct ReservedKeyDoc: Encodable {
      let __foo__: Int
    }
    XCTAssertThrowsError(
      try encoder.encodeToParsedData(
        EmptyKeyDoc(),
        databaseID: db1.databaseID,
        allowDelete: false,
        collectMask: false
      ),
      "Empty field key \"\" must throw in encodeToParsedData"
    )
    XCTAssertThrowsError(
      try encoder.encodeToParsedData(
        ReservedKeyDoc(__foo__: 1),
        databaseID: db1.databaseID,
        allowDelete: false,
        collectMask: false
      ),
      "Reserved field key \"__foo__\" must throw in encodeToParsedData"
    )

    struct TimestampDoc: Encodable {
      let ts: FirebaseFirestore.Timestamp
    }
    let parsedTS = try encoder.encodeToParsedData(
      TimestampDoc(ts: FirebaseFirestore.Timestamp(seconds: 100, nanoseconds: 123_456_789)),
      databaseID: db1.databaseID,
      allowDelete: false,
      collectMask: false
    )
    XCTAssertEqual(
      parsedTS.data.value(for: FirestoreCore.FieldPath(["ts"])),
      .timestamp(FirestoreCore.Timestamp(seconds: 100, nanoseconds: 123_456_000)),
      "Encoded Timestamp must truncate sub-microsecond nanoseconds to microsecond precision"
    )
    try await db1.terminate()
  }

  // MARK: - P1-57: SwiftUI FirestoreQueryObservable @MainActor isolation

  func testP1_57_FirestoreQueryObservableIsolatesPublishedMutationsToMainThread() throws {
    let sourceURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent(
        "Sources/FirebaseFirestore/PropertyWrapper/FirestoreQueryObservable.swift"
      )
    let source = try String(contentsOf: sourceURL, encoding: .utf8)

    let hasMainActorClass =
      source.range(
        of: #"@MainActor[\s\S]{0,120}\bclass\s+FirestoreQueryObservable\b"#,
        options: .regularExpression
      ) != nil
    let dispatchesToMain = source.contains("DispatchQueue.main")
      || source.contains("Task { @MainActor")
      || source.contains("MainActor.run")

    XCTAssertTrue(
      hasMainActorClass && dispatchesToMain,
      "FirestoreQueryObservable must isolate @Published mutations onto @MainActor and dispatch snapshot listener callbacks onto the main thread"
    )
  }

  // MARK: - P1-58: BSON/extended types (Blob, MinKey/MaxKey, Decimal128Value)

  func testP1_58_BlobMinKeyMaxKeyAndDecimal128Semantics() throws {
    // (a) Blob(bytes:) must convert to .bytes in UserDataConverter and Firestore.Encoder/Decoder.
    let dbID = DatabaseID(projectID: "audit-project")
    let rawBytes = Data([1, 2, 3, 4])
    let parsedBlob = try UserDataConverter.parseSetData(
      ["b": Blob(bytes: rawBytes)],
      databaseID: dbID
    )
    XCTAssertEqual(parsedBlob.data.value(for: FirestoreCore.FieldPath(["b"])), .bytes(rawBytes))

    struct BlobModel: Codable, Equatable {
      let b: Blob
    }
    let encoder = Firestore.Encoder()
    let encodedParsed = try encoder.encodeToParsedData(
      BlobModel(b: Blob(bytes: rawBytes)),
      databaseID: dbID,
      allowDelete: false,
      collectMask: false
    )
    XCTAssertEqual(
      encodedParsed.data.value(for: FirestoreCore.FieldPath(["b"])),
      .bytes(rawBytes),
      "Firestore.Encoder must encode Blob as .bytes rather than a {subtype, bytes} map"
    )
    let decoder = Firestore.Decoder()
    let decodedBlob = try decoder.decode(BlobModel.self, from: ["b": rawBytes])
    XCTAssertEqual(decodedBlob.b, Blob(bytes: rawBytes))

    // (b) MinKey / MaxKey JSON Codable round-trip must use explicit marker keys and reject empty
    // {}.
    let jsonEncoder = JSONEncoder()
    let jsonDecoder = JSONDecoder()

    let minJSON = try jsonEncoder.encode(MinKey.shared)
    let minObj = try XCTUnwrap(JSONSerialization.jsonObject(with: minJSON) as? [String: Any])
    XCTAssertEqual(minObj["isFirestoreMinKey"] as? Bool, true)
    let minRoundTripped = try jsonDecoder.decode(MinKey.self, from: minJSON)
    XCTAssertEqual(minRoundTripped, MinKey.shared)
    XCTAssertThrowsError(try jsonDecoder.decode(MinKey.self, from: Data("{}".utf8)))
    XCTAssertThrowsError(try jsonDecoder.decode(MinKey.self, from: Data("42".utf8)))

    let maxJSON = try jsonEncoder.encode(MaxKey.shared)
    let maxObj = try XCTUnwrap(JSONSerialization.jsonObject(with: maxJSON) as? [String: Any])
    XCTAssertEqual(maxObj["isFirestoreMaxKey"] as? Bool, true)
    let maxRoundTripped = try jsonDecoder.decode(MaxKey.self, from: maxJSON)
    XCTAssertEqual(maxRoundTripped, MaxKey.shared)
    XCTAssertThrowsError(try jsonDecoder.decode(MaxKey.self, from: Data("{}".utf8)))
    XCTAssertThrowsError(try jsonDecoder.decode(MaxKey.self, from: Data("42".utf8)))

    // (c) Decimal128Value strict lexical equality and IEEE 754-2008 exponent range [-6143, 6144].
    XCTAssertFalse(
      Decimal128Value("1.23abc").isEqual(Decimal128Value("1.23")),
      "Decimal128Value must not ignore trailing non-numeric characters"
    )
    XCTAssertFalse(
      Decimal128Value("1 23").isEqual(Decimal128Value("1")),
      "Decimal128Value must not ignore whitespace-separated trailing digits"
    )
    let bigA = Decimal128Value("1e200")
    let bigB = Decimal128Value("10e199")
    XCTAssertTrue(
      bigA.isEqual(bigB),
      "1e200 and 10e199 must compare equal in IEEE 754-2008 Decimal128"
    )
    XCTAssertEqual(bigA.hash, bigB.hash, "Equal Decimal128Values must produce identical hashes")

    let zeroExp = Decimal128Value("0e500")
    let zeroPlain = Decimal128Value("0")
    XCTAssertTrue(zeroExp.isEqual(zeroPlain))
    XCTAssertEqual(zeroExp.hash, zeroPlain.hash)

    // (d) Public MinKey()/MaxKey() initializers and full BSON Codable round-trips.
    XCTAssertEqual(MinKey(), MinKey.shared)
    XCTAssertEqual(MaxKey(), MaxKey.shared)

    struct AllBSONModel: Codable, Equatable {
      var minKey: MinKey
      var maxKey: MaxKey
      var i32: Int32Value
      var dec: Decimal128Value
      var oid: BSONObjectId
      var ts: BSONTimestamp
      var rx: RegexValue
      var blobSub0: Blob
      var blobSub128: Blob
    }
    let sample = AllBSONModel(
      minKey: MinKey(),
      maxKey: MaxKey(),
      i32: Int32Value(-42),
      dec: Decimal128Value("1.23e45"),
      oid: BSONObjectId("507f191e810c19729de860ec"),
      ts: BSONTimestamp(seconds: 123, increment: 456),
      rx: RegexValue(pattern: "^foo$", options: "im"),
      blobSub0: Blob(bytes: Data([1, 2, 3])),
      blobSub128: Blob(bsonBinary: Data([4, 5, 6]), subtype: 128)
    )
    let encodedBSON = try encoder.encodeToParsedData(
      sample,
      databaseID: dbID,
      allowDelete: false,
      collectMask: true
    )
    let decodedFromObj = try decoder.decode(
      AllBSONModel.self,
      fromValue: .map(encodedBSON.data.fields),
      firestore: makeMemoryFirestore().0,
      documentReference: nil
    )
    XCTAssertEqual(decodedFromObj, sample)

    let encodedDict = try encoder.encode(sample)
    let decodedFromDict = try decoder.decode(AllBSONModel.self, from: encodedDict)
    XCTAssertEqual(decodedFromDict, sample)
  }

  // MARK: - P2-35: PersistentCacheSettings & PersistentCacheIndexManager exception names

  func testP2_35_CacheSettingsAndIndexManagerExceptionNames() async throws {
    let settingsEx = catchObjCException {
      _ = PersistentCacheSettings(sizeBytes: NSNumber(value: 100))
    }
    XCTAssertEqual(
      settingsEx?.domain,
      "FIRInvalidArgumentException",
      "PersistentCacheSettings(sizeBytes: 100) must raise FIRInvalidArgumentException"
    )

    let tempDir = try makeTempDir(prefix: "p2-35-index-mgr")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let (db, _) = makeSQLiteFirestore(directory: tempDir)
    let mgr = try XCTUnwrap(db.persistentCacheIndexManager)
    try await db.terminate()

    for (label, call) in [
      ("enableIndexAutoCreation", { mgr.enableIndexAutoCreation() }),
      ("disableIndexAutoCreation", { mgr.disableIndexAutoCreation() }),
      ("deleteAllIndexes", { mgr.deleteAllIndexes() }),
    ] {
      let ex = catchObjCException(call)
      XCTAssertEqual(
        ex?.domain,
        "FIRIllegalStateException",
        "PersistentCacheIndexManager.\(label)() on a terminated client must raise FIRIllegalStateException"
      )
    }
  }

  // MARK: - P2-36: clearPersistence() error mapping

  func testP2_36_ClearPersistenceMapsFilesystemErrorsToFirestoreErrorDomain() async throws {
    let tempDir = try makeTempDir(prefix: "p2-36-clear-err")
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempDir.path)
      try? FileManager.default.removeItem(at: tempDir)
    }

    let (db, _) = makeSQLiteFirestore(directory: tempDir)
    try await db.disableNetwork()
    try await db.terminate()

    // Make the parent directory read-only so unlinking the SQLite file fails with EACCES.
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: tempDir.path)

    do {
      try await db.clearPersistence()
      XCTFail("Expected clearPersistence() to fail when persistence directory is read-only")
    } catch {
      let nsErr = error as NSError
      XCTAssertEqual(
        nsErr.domain,
        FirestoreErrorDomain,
        "clearPersistence() must map filesystem errors to FirestoreErrorDomain instead of leaking \(nsErr.domain)"
      )
    }
  }

  // MARK: - P2-37: Reference/batch/indexManager factories mark Firestore started

  func testP2_37_FactoriesMarkFirestoreStartedAndBlockSettingsMutation() {
    let factories: [(String, (Firestore) -> Void)] = [
      ("collection", { _ = $0.collection("c") }),
      ("document", { _ = $0.document("c/d") }),
      ("collectionGroup", { _ = $0.collectionGroup("c") }),
      ("batch", { _ = $0.batch() }),
      ("persistentCacheIndexManager", { _ = $0.persistentCacheIndexManager }),
    ]

    for (label, invoke) in factories {
      let settings = FirestoreSettings()
      settings.cacheSettings = PersistentCacheSettings()
      let db = Firestore(
        projectID: "p2-37-\(label)",
        settings: settings,
        transport: AuditControllableTransport()
      )
      invoke(db)

      let newSettings = FirestoreSettings()
      newSettings.host = "mutated.example.com"
      let ex = catchObjCException {
        db.settings = newSettings
      }
      XCTAssertEqual(
        ex?.domain,
        "FIRIllegalStateException",
        "Calling \(label) must mark Firestore started so mutating db.settings raises FIRIllegalStateException"
      )
    }
  }

  // MARK: - P2-38: Error mapping, settings equality, and CollectionReference != Query

  func testP2_38_ErrorMapperSettingsEqualityAndCollectionQueryDistinctness() {
    // (a) FirestoreErrorMapper must map all internal FirestoreCore errors into
    // FirestoreErrorDomain.
    let internalErrors: [(String, any Error)] = [
      ("SQLiteError", SQLiteError.stepFailed(code: 13, message: "database or disk is full")),
      ("ProtobufWireError", ProtobufWireError.truncated),
      ("SerializerError", SerializerError.invalidProto("bad wire payload")),
      ("BloomFilterError", BloomFilterError.invalidPadding(9)),
    ]
    for (name, err) in internalErrors {
      let mapped = FirestoreErrorMapper.map(err)
      XCTAssertEqual(
        mapped.domain,
        FirestoreErrorDomain,
        "FirestoreErrorMapper must map \(name) into FirestoreErrorDomain instead of \(mapped.domain)"
      )
    }

    // (b) FirestoreSettings.isEqual and hash must distinguish dispatchQueue,
    // persistenceDirectoryURL, and cacheSettings.
    let s1 = FirestoreSettings()
    let s2 = FirestoreSettings()
    s1.dispatchQueue = DispatchQueue(label: "audit.p2-38.q1")
    s2.dispatchQueue = DispatchQueue(label: "audit.p2-38.q2")
    XCTAssertFalse(
      s1.isEqual(s2),
      "FirestoreSettings with different dispatchQueues must not be equal"
    )

    let d1 = FirestoreSettings()
    let d2 = FirestoreSettings()
    d1.persistenceDirectoryURL = URL(fileURLWithPath: "/tmp/audit-dir-a")
    d2.persistenceDirectoryURL = URL(fileURLWithPath: "/tmp/audit-dir-b")
    XCTAssertFalse(
      d1.isEqual(d2),
      "FirestoreSettings with different persistenceDirectoryURLs must not be equal"
    )

    let c1 = FirestoreSettings()
    let c2 = FirestoreSettings()
    c1.cacheSettings = PersistentCacheSettings(sizeBytes: NSNumber(value: 2 * 1024 * 1024))
    c2.cacheSettings = MemoryCacheSettings()
    XCTAssertFalse(c1.isEqual(c2))
    XCTAssertNotEqual(c1.hash, c2.hash, "FirestoreSettings.hash should incorporate cacheSettings")

    // (c) CollectionReference must not compare equal to a plain Query or limited Query.
    let (db, _) = makeMemoryFirestore()
    let col = db.collection("c")
    let limited = col.limit(to: 10)
    let plainQuery = FirebaseFirestore.Query(
      firestore: db,
      coreQuery: FirestoreCore.Query(path: ResourcePath(["c"]))
    )
    XCTAssertFalse(col.isEqual(limited))
    XCTAssertFalse(
      col.isEqual(plainQuery),
      "CollectionReference must not compare equal to plain Query"
    )
    XCTAssertFalse(
      plainQuery.isEqual(col),
      "Plain Query must not compare equal to CollectionReference"
    )
  }

  // MARK: - P2-39: Firestore.Decoder contract parity

  func testP2_39_FirestoreDecoderContractParity() throws {
    let decoder = Firestore.Decoder()

    // (a) Legacy base64 string decoding under default .blob strategy must succeed.
    struct BlobFieldModel: Decodable {
      let raw: Data
    }
    let expectedBytes = Data([0xDE, 0xAD, 0xBE, 0xEF])
    let decodedLegacy = try decoder.decode(
      BlobFieldModel.self,
      from: ["raw": expectedBytes.base64EncodedString()]
    )
    XCTAssertEqual(decodedLegacy.raw, expectedBytes)

    // (b) decodeNil(forKey:) on a missing key must throw DecodingError.keyNotFound.
    struct DecodeNilMissingProbe: Decodable {
      let threwKeyNotFound: Bool
      enum CodingKeys: String, CodingKey { case absent }

      init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        do {
          _ = try c.decodeNil(forKey: .absent)
          threwKeyNotFound = false
        } catch DecodingError.keyNotFound {
          threwKeyNotFound = true
        }
      }
    }
    let nilProbe = try decoder.decode(DecodeNilMissingProbe.self, from: [String: Any]())
    XCTAssertTrue(
      nilProbe.threwKeyNotFound,
      "decodeNil(forKey:) on missing key must throw DecodingError.keyNotFound"
    )

    // (c) superDecoder(forKey:) on a missing key must return a .null-backed decoder without
    // throwing immediately.
    struct SuperDecoderMissingProbe: Decodable {
      let superWasNull: Bool
      enum CodingKeys: String, CodingKey { case missingSuper }

      init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let sd = try c.superDecoder(forKey: .missingSuper)
        superWasNull = try sd.singleValueContainer().decodeNil()
      }
    }
    let superProbe = try decoder.decode(SuperDecoderMissingProbe.self, from: [String: Any]())
    XCTAssertTrue(superProbe.superWasNull)

    // (d) Decoding .null into non-optional Int must throw DecodingError.valueNotFound.
    struct IntHolder: Decodable {
      let n: Int
    }
    do {
      _ = try decoder.decode(IntHolder.self, from: ["n": NSNull()])
      XCTFail("Expected DecodingError.valueNotFound when decoding null into non-optional Int")
    } catch DecodingError.valueNotFound {
      // Expected.
    }

    // (e) Decoding invalid URL string or non-exact Double (1.5) into Int must throw
    // DecodingError.dataCorrupted.
    struct URLHolder: Decodable {
      let u: URL
    }
    do {
      _ = try decoder.decode(URLHolder.self, from: ["u": ""])
      XCTFail("Expected DecodingError.dataCorrupted for invalid URL string")
    } catch DecodingError.dataCorrupted {
      // Expected.
    }

    do {
      _ = try decoder.decode(IntHolder.self, from: ["n": 1.5])
      XCTFail("Expected DecodingError.dataCorrupted when decoding 1.5 into Int")
    } catch DecodingError.dataCorrupted {
      // Expected.
    }
  }

  // MARK: - P2-40: UserDataConverter edge cases, crash probes, VectorValue JSON, GeoPoint -0.0, Timestamp(date:)

  func testP2_40_UserDataConverterEdgeCases() throws {
    let dbID = DatabaseID(projectID: "audit-project")

    // Reject reserved "__" and "___" field names.
    XCTAssertThrowsError(try UserDataConverter.parseSetData(["__": 1], databaseID: dbID))
    XCTAssertThrowsError(try UserDataConverter.parseSetData(["___": 1], databaseID: dbID))

    // Reject empty field keys inside query filter maps.
    XCTAssertThrowsError(
      try UserDataConverter.parseQueryValue(["": 1], databaseID: dbID),
      "Empty field key inside query filter map must be rejected"
    )

    // Reject UInt64.max in parseValueForDecoding instead of wrapping to -1.
    var refs: [DocumentReferenceValue: DocumentReference] = [:]
    XCTAssertThrowsError(
      try UserDataConverter.parseValueForDecoding(
        NSNumber(value: UInt64.max),
        databaseID: dbID,
        passthroughRefs: &refs
      ),
      "parseValueForDecoding must reject UInt64.max instead of wrapping to -1"
    )

    // Reject NSNumber with objCType == "L" and UInt64.max instead of wrapping to -1.
    let unsignedLongMax = UnsignedLongNSNumberFactory.makeMaxValue()
    XCTAssertEqual(String(cString: unsignedLongMax.objCType), "L")
    XCTAssertThrowsError(
      try UserDataConverter.parseSetData(["n": unsignedLongMax], databaseID: dbID),
      "parseSetData must reject unsigned long (objCType 'L') values > Int64.max"
    )

    // Preserve NFD vs NFC distinction when filtering transforms against mergeFields.
    // Because NFD ("cafe\u{0301}") and NFC ("caf\u{00E9}") have distinct UTF-8 bytes, requesting
    // mergeFields: [NFC] against an input containing only NFD must NOT match NFD (it must throw
    // missing-field rather than silently including the NFD serverTimestamp transform).
    let nfc = "caf\u{00E9}"
    let nfd = "cafe\u{0301}"
    XCTAssertThrowsError(
      try UserDataConverter.parseMergeData(
        [nfd: ["ts": FieldValue.serverTimestamp()], "other": 1],
        mergeFields: [FirebaseFirestore.FieldPath([nfc])],
        databaseID: dbID
      ),
      "parseMergeData must compare mergeFields using raw UTF-8 equality so NFC mask does not match NFD key"
    )

    // Overlapping updateData dotted prefixes must either be rejected or produce a deterministic
    // structure.
    var hasBOutcomes: Set<Bool> = []
    var threwCount = 0
    for i in 0 ..< 24 {
      let key = "prefix_\(i)"
      let input: [AnyHashable: Any] = [key: ["x": 1], "\(key).b": 2]
      do {
        let parsed = try UserDataConverter.parseUpdateData(input, databaseID: dbID)
        let hasB = parsed.data.value(for: FirestoreCore.FieldPath([key, "b"])) != nil
        hasBOutcomes.insert(hasB)
      } catch {
        threwCount += 1
      }
    }
    XCTAssertTrue(
      threwCount == 24 || (threwCount == 0 && hasBOutcomes.count == 1),
      "parseUpdateData produced non-deterministic results on overlapping dotted prefixes (threw=\(threwCount), hasBOutcomes=\(hasBOutcomes))"
    )
  }

  func testP2_40_CrashProbesCyclicDictAndTimestampOverflow() {
    assertCrashProbeExitsCleanly("user-data-cyclic-dict")
    assertCrashProbeExitsCleanly("standalone-timestamp-overflow")
  }

  func testP2_40_VectorValueJSONGeoPointNegativeZeroAndTimestampTruncation() throws {
    // VectorValue JSON Codable must encode/decode {"array": [1.0, 2.0]}.
    let encodedVec = try JSONEncoder().encode(FirebaseFirestore.VectorValue([1.0, 2.0]))
    let jsonObj = try JSONSerialization.jsonObject(with: encodedVec)
    let dict = try XCTUnwrap(
      jsonObj as? [String: [Double]],
      "VectorValue JSON encoding must be an object {\"array\": [...]}, got \(jsonObj)"
    )
    XCTAssertEqual(dict["array"], [1.0, 2.0])

    let decodedVec = try JSONDecoder().decode(
      FirebaseFirestore.VectorValue.self,
      from: Data(#"{"array":[1.0,2.0]}"#.utf8)
    )
    XCTAssertEqual(decodedVec.array, [1.0, 2.0])

    // GeoPoint(-0.0, 0.0) vs GeoPoint(0.0, 0.0) must match FIRGeoPoint.mm bitwise equality.
    let negZeroLat = FirebaseFirestore.GeoPoint(latitude: -0.0, longitude: 0.0)
    let posZeroLat = FirebaseFirestore.GeoPoint(latitude: 0.0, longitude: 0.0)
    XCTAssertFalse(
      negZeroLat.isEqual(posZeroLat),
      "GeoPoint(-0.0, 0.0) and GeoPoint(0.0, 0.0) must compare unequal matching FIRGeoPoint.mm"
    )
    XCTAssertTrue(negZeroLat.isEqual(FirebaseFirestore.GeoPoint(latitude: -0.0, longitude: 0.0)))
    XCTAssertEqual(negZeroLat.hash, FirebaseFirestore.GeoPoint(latitude: -0.0, longitude: 0.0).hash)

    // Standalone Timestamp(date:) must truncate nanoseconds toward zero matching FIRTimestamp.m.
    // Foundation.Date stores Double seconds since 2001-01-01 (1 ULP ≈ 119.209ns near epoch 1970),
    // so these exact Date instances carry 953.674ns, 0.0ns, 953.674ns, and 123_456_835.746ns;
    // truncating produces 953 / 0 / 953 / 123_456_835 whereas the old .rounded() bug gave 954 / 1 /
    // 954 / 123_456_836.
    let ts1 = FirebaseFirestore.Timestamp(date: Date(timeIntervalSince1970: 1.0000009))
    XCTAssertEqual(ts1.seconds, 1)
    XCTAssertEqual(ts1.nanoseconds, 953)

    let ts2 = FirebaseFirestore.Timestamp(date: Date(timeIntervalSince1970: 1.0000000009))
    XCTAssertEqual(ts2.seconds, 1)
    XCTAssertEqual(
      ts2.nanoseconds,
      0,
      "Timestamp(date:) must truncate fractional ns to 0 instead of rounding up"
    )

    let ts3 = FirebaseFirestore.Timestamp(date: Date(timeIntervalSince1970: 0.0000009999))
    XCTAssertEqual(ts3.seconds, 0)
    XCTAssertEqual(
      ts3.nanoseconds,
      953,
      "Timestamp(date:) must truncate 953.674ns to 953 instead of rounding to 954"
    )

    let ts4 = FirebaseFirestore.Timestamp(date: Date(timeIntervalSince1970: 1.1234567899))
    XCTAssertEqual(ts4.seconds, 1)
    XCTAssertEqual(ts4.nanoseconds, 123_456_835)
  }

  // MARK: - P2-41: Encoder codingPath preservation and empty .custom strategies

  func testP2_41_EncoderCodingPathAndEmptyCustomStrategies() throws {
    // (a) .convertToSnakeCase must preserve original Swift CodingKey in error codingPath and child
    // encoder codingPath.
    struct InnerOverflow: Encodable {
      let tooLarge: UInt64
    }
    struct OuterCamel: Encodable {
      let myNestedBox: InnerOverflow
    }
    let snakeEnc = Firestore.Encoder()
    snakeEnc.keyEncodingStrategy = .convertToSnakeCase
    do {
      _ = try snakeEnc.encode(OuterCamel(myNestedBox: InnerOverflow(tooLarge: UInt64.max)))
      XCTFail("Expected EncodingError.invalidValue for UInt64.max")
    } catch let EncodingError.invalidValue(_, context) {
      XCTAssertEqual(
        context.codingPath.map(\.stringValue),
        ["myNestedBox", "tooLarge"],
        "Error codingPath must preserve original Swift CodingKeys rather than snake_case wire keys"
      )
    }

    let observedPath = TestLockedBox<[String]>([])
    struct PathObserver: Encodable {
      let box: TestLockedBox<[String]>
      func encode(to encoder: any Encoder) throws {
        box.set(encoder.codingPath.map(\.stringValue))
        var c = encoder.singleValueContainer()
        try c.encode(1)
      }
    }
    struct OuterObserver: Encodable {
      let myNestedBox: PathObserver
    }
    _ = try snakeEnc.encode(OuterObserver(myNestedBox: PathObserver(box: observedPath)))
    XCTAssertEqual(observedPath.get(), ["myNestedBox"])

    // (b) .custom date/data encoding closures that write nothing must emit {} rather than omitting
    // fields.
    struct DateAndDataDoc: Encodable {
      let createdAt: Date
      let payload: Data
    }
    let emptyCustomEnc = Firestore.Encoder()
    emptyCustomEnc.dateEncodingStrategy = .custom { _, _ in }
    emptyCustomEnc.dataEncodingStrategy = .custom { _, _ in }

    let encoded = try emptyCustomEnc.encode(DateAndDataDoc(
      createdAt: Date(timeIntervalSince1970: 1),
      payload: Data([1, 2])
    ))
    let dateMap = try XCTUnwrap(
      encoded["createdAt"] as? [String: Any],
      "Empty custom DateEncodingStrategy closure must emit {} rather than omitting the field"
    )
    XCTAssertTrue(dateMap.isEmpty)

    let dataMap = try XCTUnwrap(
      encoded["payload"] as? [String: Any],
      "Empty custom DataEncodingStrategy closure must emit {} rather than omitting the field"
    )
    XCTAssertTrue(dataMap.isEmpty)

    let parsed = try emptyCustomEnc.encodeToParsedData(
      DateAndDataDoc(createdAt: Date(timeIntervalSince1970: 1), payload: Data([1, 2])),
      databaseID: DatabaseID(projectID: "audit-project"),
      allowDelete: false,
      collectMask: false
    )
    XCTAssertEqual(parsed.data.value(for: FirestoreCore.FieldPath(["createdAt"])), .map([:]))
    XCTAssertEqual(parsed.data.value(for: FirestoreCore.FieldPath(["payload"])), .map([:]))
  }
}
