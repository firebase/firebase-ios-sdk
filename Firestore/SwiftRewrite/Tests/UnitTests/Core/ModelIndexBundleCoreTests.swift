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

import Dispatch
@testable import FirestoreCore
import FirestoreTestSupport
@testable import FirestoreTransport
import Foundation
import XCTest

// MARK: - Concurrency & Actor-Inspection Helpers

// SAFETY: All reads and writes to `value` are serialized by `lock`.
private final class AuditSyncBox<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Value

  init(_ value: Value) {
    self.value = value
  }

  func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
    lock.lock()
    defer { lock.unlock() }
    return try body(&value)
  }
}

/// Cancellable one-shot async gate used to coordinate deterministic actor reentrancy tests
/// without blocking `withThrowingTaskGroup` teardown when a timeout fires.
private actor AuditAsyncGate {
  private var signaled = false
  private var nextWaiterID: UInt64 = 1
  private var waiters: [UInt64: CheckedContinuation<Void, any Error>] = [:]

  func signal() {
    guard !signaled else { return }
    signaled = true
    let pending = waiters.values
    waiters.removeAll()
    for cont in pending {
      cont.resume()
    }
  }

  func wait() async throws {
    if signaled { return }
    try Task.checkCancellation()
    let id = nextWaiterID
    nextWaiterID &+= 1
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
        if signaled {
          cont.resume()
        } else if Task.isCancelled {
          cont.resume(throwing: CancellationError())
        } else {
          waiters[id] = cont
        }
      }
    } onCancel: {
      Task { await self.cancelWaiter(id: id) }
    }
  }

  private func cancelWaiter(id: UInt64) {
    if let cont = waiters.removeValue(forKey: id) {
      cont.resume(throwing: CancellationError())
    }
  }
}

/// Runs `operation` under `withAuditTimeout` while decoupling the inner task from the task group
/// so that if an unfixed API ignores Swift Task cancellation, `withAuditTimeout` still returns
/// promptly instead of hanging inside `withThrowingTaskGroup` teardown.
private func runWithUnblockableTimeout<T: Sendable>(seconds: Double = 2.0,
                                                    description: String,
                                                    onTimeout: (@Sendable () async -> Void)? = nil,
                                                    operation: @escaping @Sendable () async throws
                                                      -> T) async throws -> T {
  let resultBox = AuditSyncBox<Result<T, any Error>?>(nil)
  let done = AuditAsyncGate()
  let runner = Task {
    do {
      let value = try await operation()
      resultBox.withLock { $0 = .success(value) }
    } catch {
      resultBox.withLock { $0 = .failure(error) }
    }
    await done.signal()
  }

  do {
    let resolved = try await withAuditTimeout(seconds: seconds, description: description) {
      try await done.wait()
      guard let outcome = resultBox.withLock({ $0 }) else {
        throw AuditTimeoutError(seconds: seconds, description: description)
      }
      return outcome
    }
    return try resolved.get()
  } catch {
    runner.cancel()
    if let onTimeout {
      await onTimeout()
    }
    throw error
  }
}

/// Actor that delegates execution to an external `UnownedSerialExecutor` without retaining the
/// underlying executor object, enabling non-crashing retention checks via
/// `isKnownUniquelyReferenced`.
private actor WorkerExecutorProbeActor {
  nonisolated let unownedExec: UnownedSerialExecutor

  nonisolated var unownedExecutor: UnownedSerialExecutor {
    unownedExec
  }

  init(unownedExec: UnownedSerialExecutor) {
    self.unownedExec = unownedExec
  }

  func blockUntilReleased(started: AuditAsyncGate, release: DispatchSemaphore) {
    Task.detached { await started.signal() }
    _ = release.wait(timeout: .now() + 2.0)
  }

  func noop() {}
}

private extension FirestoreClient {
  func auditTargetSequenceNumber(for target: Target) throws -> Int64? {
    try localStore.testingTargetData(for: target)?.sequenceNumber
  }

  func auditHasTargetData(for target: Target) throws -> Bool {
    try localStore.testingTargetData(for: target) != nil
  }

  func auditExecuteSQL(_ sql: String) throws {
    try localStore.persistence?.execute(sql)
  }
}

private let auditDefaultDB = DatabaseID(projectID: "p", databaseID: "(default)")
private let auditDefaultSerializer = RemoteSerializer(databaseID: auditDefaultDB)

private func makeFoundDoc(_ key: String,
                          fields: [String: FirestoreValue],
                          versionSeconds: Int64 = 10,
                          readTimeSeconds: Int64? = nil,
                          syncState: MutableDocument
                            .DocumentSyncState = .synced) -> MutableDocument {
  let ver = Timestamp(seconds: versionSeconds, nanoseconds: 0)
  let rt = Timestamp(seconds: readTimeSeconds ?? versionSeconds, nanoseconds: 0)
  return MutableDocument(
    key: DocumentKey(canonical: key),
    state: .found,
    version: ver,
    readTime: rt,
    data: ObjectValue(stringKeyed: fields),
    syncState: syncState
  )
}

private func lexCompare(_ lhs: Data, _ rhs: Data) -> FirestoreCompare.Result {
  let count = min(lhs.count, rhs.count)
  for i in 0 ..< count {
    let a = lhs[lhs.index(lhs.startIndex, offsetBy: i)]
    let b = rhs[rhs.index(rhs.startIndex, offsetBy: i)]
    if a != b {
      return a < b ? .ascending : .descending
    }
  }
  if lhs.count < rhs.count { return .ascending }
  if lhs.count > rhs.count { return .descending }
  return .same
}

private func frameBundleElements(_ jsonElements: [String]) -> Data {
  var out = Data()
  for elem in jsonElements {
    let body = Data(elem.utf8)
    out.append(Data("\(body.count)".utf8))
    out.append(body)
  }
  return out
}

private func encodeWatchTargetChange(typeRaw: Int32,
                                     targetIDs: [Int32] = [],
                                     resumeToken: Data = Data(),
                                     readTime: Timestamp? = nil) -> Data {
  var w = ProtobufWriter()
  w.writeMessage(fieldNumber: 2) { tc in
    tc.writeEnum(fieldNumber: 1, rawValue: typeRaw)
    tc.writePackedInt32(fieldNumber: 2, values: targetIDs)
    tc.writeBytes(fieldNumber: 4, value: resumeToken)
    if let readTime {
      tc.writeMessage(fieldNumber: 6) { auditDefaultSerializer.writeTimestamp(readTime, to: &$0) }
    }
  }
  return w.data
}

private func encodeWatchDocumentChange(key: String,
                                       version: Timestamp,
                                       fields: [String: FirestoreValue],
                                       targetIDs: [Int32],
                                       removedTargetIDs: [Int32] = []) throws -> Data {
  var w = ProtobufWriter()
  try w.writeMessage(fieldNumber: 3) { dc in
    try dc.writeMessage(fieldNumber: 1) { docW in
      try auditDefaultSerializer.writeDocument(
        key: DocumentKey(canonical: key),
        data: ObjectValue(stringKeyed: fields),
        to: &docW
      )
      docW.writeMessage(fieldNumber: 4) { auditDefaultSerializer.writeTimestamp(version, to: &$0) }
    }
    dc.writePackedInt32(fieldNumber: 5, values: targetIDs)
    dc.writePackedInt32(fieldNumber: 6, values: removedTargetIDs)
  }
  return w.data
}

private func encodeWatchExistenceFilter(targetID: Int32, count: Int32) -> Data {
  var w = ProtobufWriter()
  w.writeMessage(fieldNumber: 5) { ef in
    ef.writeInt32(fieldNumber: 1, value: targetID)
    ef.writeInt32(fieldNumber: 2, value: count)
  }
  return w.data
}

private func encodeWriteResponse(commitVersion: Timestamp) -> Data {
  var w = ProtobufWriter()
  w.writeMessage(fieldNumber: 3) { wr in
    wr
      .writeMessage(fieldNumber: 1) { auditDefaultSerializer.writeTimestamp(commitVersion, to: &$0)
      }
  }
  w.writeMessage(fieldNumber: 4) { auditDefaultSerializer.writeTimestamp(commitVersion, to: &$0) }
  return w.data
}

private func decodeListenRequestKind(_ data: Data)
  -> (addTargetID: Int32?, removeTargetID: Int32?) {
  var r = ProtobufReader(data)
  var addID: Int32?
  var remID: Int32?
  while let (fn, wt) = try? r.nextTag() {
    switch fn {
    case 2:
      if wt == .lengthDelimited, var sub = try? r.readSubmessage() {
        var tid: Int32 = 0
        while let (tfn, twt) = try? sub.nextTag() {
          if tfn == 5, twt == .varint, let v = try? sub.readInt32() {
            tid = v
          } else {
            try? sub.skip(wireType: twt)
          }
        }
        addID = tid
      } else {
        try? r.skip(wireType: wt)
      }
    case 3:
      if wt == .varint {
        remID = try? r.readInt32()
      } else {
        try? r.skip(wireType: wt)
      }
    default:
      try? r.skip(wireType: wt)
    }
  }
  return (addID, remID)
}

// MARK: - Audit Regression Tests

final class ModelIndexBundleCoreAuditTests: XCTestCase {
  private static let listenRPCPath = "/google.firestore.v1.Firestore/Listen"
  private static let writeRPCPath = "/google.firestore.v1.Firestore/Write"
  private static let defaultDB = auditDefaultDB
  private static let defaultSerializer = auditDefaultSerializer

  // MARK: - Test Support Builders

  private func replayDocumentChanges(_ changes: [DocumentChange],
                                     onto initial: [MutableDocument],
                                     file: StaticString = #filePath,
                                     line: UInt = #line) -> [MutableDocument] {
    var working = initial
    for (idx, change) in changes.enumerated() {
      switch change.type {
      case .removed:
        guard let oldIndex = change.oldIndex, oldIndex >= 0, oldIndex < working.count else {
          XCTFail(
            "Change[\(idx)] removed \(change.document.key.canonicalString) has out-of-bounds oldIndex \(String(describing: change.oldIndex)) for array count \(working.count)",
            file: file,
            line: line
          )
          return working
        }
        XCTAssertNil(
          change.newIndex,
          "Removed change must have nil newIndex",
          file: file,
          line: line
        )
        XCTAssertEqual(
          working[oldIndex].key, change.document.key,
          "Change[\(idx)] removed oldIndex \(oldIndex) pointed to \(working[oldIndex].key.canonicalString) instead of \(change.document.key.canonicalString)",
          file: file,
          line: line
        )
        working.remove(at: oldIndex)
      case .added:
        XCTAssertNil(change.oldIndex, "Added change must have nil oldIndex", file: file, line: line)
        guard let newIndex = change.newIndex, newIndex >= 0, newIndex <= working.count else {
          XCTFail(
            "Change[\(idx)] added \(change.document.key.canonicalString) has out-of-bounds newIndex \(String(describing: change.newIndex)) for array count \(working.count)",
            file: file,
            line: line
          )
          return working
        }
        working.insert(change.document, at: newIndex)
      case .modified, .metadata:
        guard let oldIndex = change.oldIndex, oldIndex >= 0, oldIndex < working.count else {
          XCTFail(
            "Change[\(idx)] \(change.type) \(change.document.key.canonicalString) has out-of-bounds oldIndex \(String(describing: change.oldIndex)) for array count \(working.count)",
            file: file,
            line: line
          )
          return working
        }
        XCTAssertEqual(
          working[oldIndex].key, change.document.key,
          "Change[\(idx)] \(change.type) oldIndex \(oldIndex) pointed to \(working[oldIndex].key.canonicalString) instead of \(change.document.key.canonicalString)",
          file: file,
          line: line
        )
        working.remove(at: oldIndex)
        guard let newIndex = change.newIndex, newIndex >= 0, newIndex <= working.count else {
          XCTFail(
            "Change[\(idx)] \(change.type) \(change.document.key.canonicalString) has out-of-bounds newIndex \(String(describing: change.newIndex)) for array count \(working.count)",
            file: file,
            line: line
          )
          return working
        }
        working.insert(change.document, at: newIndex)
      }
    }
    return working
  }

  // MARK: - P0 Findings

  func testP0_11_viewApplyChangesSequentialDocumentChangeIndices() throws {
    let query = Query(
      path: ResourcePath(["items"]),
      orderBy: [OrderBy(field: FieldPath(["rank"]), direction: .ascending)]
    )

    // Small view transition exercising simultaneous remove, add, modify, and reorder across 5 docs.
    let smallView = View(query: query, remoteDocuments: [])
    let initialDocs: [MutableDocument] = [
      makeFoundDoc("items/d1", fields: ["rank": .integer(10)]),
      makeFoundDoc("items/d2", fields: ["rank": .integer(20)]),
      makeFoundDoc("items/d3", fields: ["rank": .integer(30)]),
      makeFoundDoc("items/d4", fields: ["rank": .integer(40)]),
      makeFoundDoc("items/d5", fields: ["rank": .integer(50)]),
    ]
    let initMap = Dictionary(uniqueKeysWithValues: initialDocs.map { ($0.key, $0) })
    let initSnap = try XCTUnwrap(smallView.applyChanges(smallView.computeDocumentChanges(initMap))
      .snapshot)
    let beforeSmall = initSnap.documents
    XCTAssertEqual(
      beforeSmall.map(\.key.canonicalString),
      ["items/d1", "items/d2", "items/d3", "items/d4", "items/d5"]
    )

    let transitionDocs: [DocumentKey: MutableDocument] = [
      DocumentKey(canonical: "items/d1"): MutableDocument(key: DocumentKey(canonical: "items/d1"),
                                                          state: .noDocument),
      DocumentKey(canonical: "items/d2"): MutableDocument(key: DocumentKey(canonical: "items/d2"),
                                                          state: .noDocument),
      DocumentKey(canonical: "items/d6"): makeFoundDoc("items/d6", fields: ["rank": .integer(15)],
                                                       versionSeconds: 20),
      DocumentKey(canonical: "items/d7"): makeFoundDoc("items/d7", fields: ["rank": .integer(35)],
                                                       versionSeconds: 20),
      DocumentKey(canonical: "items/d5"): makeFoundDoc("items/d5", fields: ["rank": .integer(5)],
                                                       versionSeconds: 20),
      DocumentKey(canonical: "items/d3"): makeFoundDoc("items/d3", fields: ["rank": .integer(45)],
                                                       versionSeconds: 20),
    ]
    let smallSnap = try XCTUnwrap(smallView
      .applyChanges(smallView.computeDocumentChanges(transitionDocs)).snapshot)
    let replayedSmall = replayDocumentChanges(smallSnap.documentChanges, onto: beforeSmall)
    XCTAssertEqual(replayedSmall, smallSnap.documents)
    XCTAssertEqual(
      replayedSmall.map(\.key.canonicalString),
      ["items/d5", "items/d6", "items/d7", "items/d4", "items/d3"]
    )

    // Large view (>= 32 docs) exercising the binary-search index path in View.applyChanges.
    let largeView = View(query: query, remoteDocuments: [])
    var largeInitMap: [DocumentKey: MutableDocument] = [:]
    for i in 0 ..< 36 {
      let doc = makeFoundDoc(
        "items/k\(String(format: "%02d", i))",
        fields: ["rank": .integer(Int64(i * 10))]
      )
      largeInitMap[doc.key] = doc
    }
    let largeInitSnap = try XCTUnwrap(largeView
      .applyChanges(largeView.computeDocumentChanges(largeInitMap)).snapshot)
    let beforeLarge = largeInitSnap.documents

    let largeDelta: [DocumentKey: MutableDocument] = [
      DocumentKey(canonical: "items/k00"): MutableDocument(key: DocumentKey(canonical: "items/k00"),
                                                           state: .noDocument),
      DocumentKey(canonical: "items/k01"): MutableDocument(key: DocumentKey(canonical: "items/k01"),
                                                           state: .noDocument),
      DocumentKey(canonical: "items/k02"): MutableDocument(key: DocumentKey(canonical: "items/k02"),
                                                           state: .noDocument),
      DocumentKey(canonical: "items/add1"): makeFoundDoc("items/add1",
                                                         fields: ["rank": .integer(15)],
                                                         versionSeconds: 20),
      DocumentKey(canonical: "items/k35"): makeFoundDoc("items/k35", fields: ["rank": .integer(5)],
                                                        versionSeconds: 20),
      DocumentKey(canonical: "items/k10"): makeFoundDoc("items/k10",
                                                        fields: ["rank": .integer(400)],
                                                        versionSeconds: 20),
    ]
    let largeSnap = try XCTUnwrap(largeView
      .applyChanges(largeView.computeDocumentChanges(largeDelta)).snapshot)
    let replayedLarge = replayDocumentChanges(largeSnap.documentChanges, onto: beforeLarge)
    XCTAssertEqual(replayedLarge, largeSnap.documents)
  }

  func testP0_12_offlineOneShotGetDocumentAndGetDocumentsReturnCachedDataWithoutHanging() async throws {
    let transport = AuditControllableTransport(supportsAutoReconnect: true)
    await transport.setOpenBidiHook { _, _ in
      // Delay briefly so the initial cached snapshot runs while OnlineState is still .unknown,
      // then fail the Watch open to transition OnlineStateTracker from .unknown to .offline.
      try await Task.sleep(nanoseconds: 80_000_000)
      throw TransportError.connectionClosed("Simulated offline network")
    }

    let client = try FirestoreClient(
      databaseID: Self.defaultDB,
      persistenceMode: .memory(eagerGC: false),
      transport: transport
    )
    let docKey = DocumentKey(canonical: "c/d1")
    let cachedDoc = makeFoundDoc("c/d1", fields: ["title": .string("cached")], versionSeconds: 10)
    try await client.applyRemoteDocuments(
      [cachedDoc],
      snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
    )

    let docResult = try await runWithUnblockableTimeout(
      seconds: 2.0,
      description: "P0-12 getDocument(source: .default) offline fallback with cached data",
      onTimeout: { await client.terminate() }
    ) {
      try await client.getDocument(key: docKey, source: .default)
    }
    XCTAssertTrue(docResult.isFromCache)
    XCTAssertEqual(docResult.document.key, docKey)
    XCTAssertEqual(docResult.document.data.value(for: FieldPath(["title"])), .string("cached"))

    // Reset a second fresh client to verify getDocuments(source: .default) as well.
    await client.terminate()

    let transport2 = AuditControllableTransport(supportsAutoReconnect: true)
    await transport2.setOpenBidiHook { _, _ in
      try await Task.sleep(nanoseconds: 80_000_000)
      throw TransportError.connectionClosed("Simulated offline network")
    }
    let client2 = try FirestoreClient(
      databaseID: Self.defaultDB,
      persistenceMode: .memory(eagerGC: false),
      transport: transport2
    )
    try await client2.applyRemoteDocuments(
      [cachedDoc],
      snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
    )

    let querySnap = try await runWithUnblockableTimeout(
      seconds: 2.0,
      description: "P0-12 getDocuments(source: .default) offline fallback with cached data",
      onTimeout: { await client2.terminate() }
    ) {
      try await client2.getDocuments(query: Query(path: ResourcePath(["c"])), source: .default)
    }
    XCTAssertTrue(querySnap.isFromCache)
    XCTAssertEqual(querySnap.documents.map(\.key), [docKey])
    await client2.terminate()
  }

  func testP0_13_syncEngineActorReentrancyAcrossLimboAwaitPreservesConcurrentListener() async throws {
    let transport = AuditControllableTransport(supportsAutoReconnect: false)
    let client = try FirestoreClient(
      databaseID: Self.defaultDB,
      persistenceMode: .memory(eagerGC: false),
      transport: transport
    )
    let limboSendStarted = AuditAsyncGate()
    let releaseLimboSend = AuditAsyncGate()
    let hookArmed = AuditSyncBox(false)
    let hookTriggered = AuditSyncBox(false)

    await transport.setSendHook { _, path, _ in
      guard path == Self.listenRPCPath else { return }
      let shouldSuspend = hookArmed.withLock { armed -> Bool in
        guard armed else { return false }
        return hookTriggered.withLock { already in
          if already { return false }
          already = true
          return true
        }
      }
      if shouldSuspend {
        await limboSendStarted.signal()
        try? await releaseLimboSend.wait()
      }
    }

    let query = Query(path: ResourcePath(["c"]))
    let limboDoc = makeFoundDoc("c/limbo1", fields: ["v": .integer(1)], versionSeconds: 10)
    try await client.applyRemoteDocuments(
      [limboDoc],
      snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
    )

    let listener1Snaps = AuditSyncBox<[ViewSnapshot]>([])
    _ = try await client
      .listen(to: query, includeMetadataChanges: true, source: .default) { result in
        if case let .success(snap) = result {
          listener1Snaps.withLock { $0.append(snap) }
        }
      }
    let maybeWatchStream = await transport.latestBidiStream(forPath: Self.listenRPCPath)
    let watchStream = try XCTUnwrap(maybeWatchStream)

    // Arm the sendHook so the upcoming limbo target Watch send suspends
    // recomputeViewsForRemoteEvent.
    hookArmed.withLock { $0 = true }

    watchStream.push(.message(encodeWatchTargetChange(typeRaw: 1, targetIDs: [2])))
    watchStream.push(.message(encodeWatchTargetChange(
      typeRaw: 3,
      targetIDs: [2],
      resumeToken: Data("rt1".utf8)
    )))
    watchStream.push(.message(encodeWatchTargetChange(
      typeRaw: 0,
      targetIDs: [],
      readTime: Timestamp(seconds: 20, nanoseconds: 0)
    )))

    let listener2Snaps = AuditSyncBox<[ViewSnapshot]>([])

    do {
      try await withAuditTimeout(seconds: 2.0, description: "P0-13 limbo reentrancy sequence") {
        try await limboSendStarted.wait()

        // While recomputeViewsForRemoteEvent is suspended awaiting addLimboRef, attach a second
        // listener to the same canonical query.
        _ = try await client
          .listen(to: query, includeMetadataChanges: true, source: .default) { result in
            if case let .success(snap) = result {
              listener2Snaps.withLock { $0.append(snap) }
            }
          }

        await releaseLimboSend.signal()
        // Allow recomputeViewsForRemoteEvent to finish resuming.
        try await Task.sleep(nanoseconds: 50_000_000)

        // Issue a local write; emitLocalDocChanges runs before write returns so listener 2
        // must immediately observe c/d2 if it was not overwritten by the stale ActiveQueryView.
        _ = try await client.write([
          .set(
            key: DocumentKey(canonical: "c/d2"),
            data: ObjectValue(stringKeyed: ["v": .integer(2)]),
            precondition: .none,
            transforms: []
          ),
        ])
      }
    } catch {
      await releaseLimboSend.signal()
      await client.terminate()
      XCTFail("P0-13 failed: limbo reentrancy setup timed out or threw: \(error)")
      return
    }

    await releaseLimboSend.signal()
    await client.terminate()
    let receivedByListener2 = listener2Snaps.withLock { $0 }
    XCTAssertTrue(
      receivedByListener2.contains(where: { snap in
        snap.documents.contains(where: { $0.key == DocumentKey(canonical: "c/d2") })
      }),
      "Listener 2 must receive updates after recomputeViewsForRemoteEvent resumes"
    )
  }

  func testP0_15_nestedOrInsideAndRejectedByTargetIndexMatcherAndReturnsAllMatches() throws {
    let nestedOrQuery = Query(
      path: ResourcePath(["items"]),
      filters: [
        .and([
          .field(FieldPath(["a"]), .equal, .integer(1)),
          .or([
            .field(FieldPath(["b"]), .equal, .integer(2)),
            .field(FieldPath(["c"]), .equal, .integer(3)),
          ]),
        ]),
      ]
    )
    let target = nestedOrQuery.toTarget()

    let indexABC = FieldIndex(
      collectionGroup: "items",
      segments: [
        FieldIndexSegment(fieldPath: FieldPath(["a"]), kind: .ascending),
        FieldIndexSegment(fieldPath: FieldPath(["b"]), kind: .ascending),
        FieldIndexSegment(fieldPath: FieldPath(["c"]), kind: .ascending),
      ]
    )
    let indexAB = FieldIndex(
      collectionGroup: "items",
      segments: [
        FieldIndexSegment(fieldPath: FieldPath(["a"]), kind: .ascending),
        FieldIndexSegment(fieldPath: FieldPath(["b"]), kind: .ascending),
      ]
    )
    let indexA = FieldIndex(
      collectionGroup: "items",
      segments: [
        FieldIndexSegment(fieldPath: FieldPath(["a"]), kind: .ascending),
      ]
    )

    XCTAssertFalse(
      TargetIndexMatcher.matches(target: target, index: indexABC),
      "TargetIndexMatcher must reject nested .or inside .and against (a, b, c)"
    )
    XCTAssertFalse(
      TargetIndexMatcher.matches(target: target, index: indexAB),
      "TargetIndexMatcher must reject nested .or inside .and against (a, b)"
    )
    XCTAssertFalse(
      TargetIndexMatcher.matches(target: target, index: indexA),
      "TargetIndexMatcher must reject nested .or inside .and against (a)"
    )

    // End-to-end verification through SQLite LocalStore ensuring no OR branch documents are
    // dropped.
    let dbURL = makeAuditTempSQLiteURL(prefix: "p0-15-nested-or")
    defer {
      try? FileManager.default.removeItem(at: dbURL)
      try? FileManager.default.removeItem(atPath: dbURL.path + "-wal")
      try? FileManager.default.removeItem(atPath: dbURL.path + "-shm")
    }
    let sqlite = try SQLitePersistence(fileURL: dbURL)
    defer { sqlite.close() }
    let localStore = LocalStore(
      persistence: sqlite,
      initialUser: .unauthenticated,
      databaseID: Self.defaultDB
    )
    try localStore.addCompositeIndex(indexABC)
    try localStore.applyRemoteDocuments(
      [
        makeFoundDoc(
          "items/matchB",
          fields: ["a": .integer(1), "b": .integer(2), "c": .integer(99)]
        ),
        makeFoundDoc(
          "items/matchC",
          fields: ["a": .integer(1), "b": .integer(99), "c": .integer(3)]
        ),
        makeFoundDoc(
          "items/noMatch",
          fields: ["a": .integer(1), "b": .integer(99), "c": .integer(99)]
        ),
      ],
      snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
    )
    _ = try localStore.backfillIndexes()

    let results = try localStore.executeQuery(nestedOrQuery)
    XCTAssertEqual(
      Set(results.map(\.key.canonicalString)),
      ["items/matchB", "items/matchC"],
      "Nested OR query must return documents matching either branch even when composite index exists"
    )
  }

  func testP0_19_indexByteEncoderReferenceSegmentOrderingAndInt64MaxVsDouble2Pow63() {
    let dbA = DatabaseID(projectID: "p", databaseID: "(default)")
    let dbB = DatabaseID(projectID: "p2", databaseID: "(default)")

    // (a) Prefix references inside arrays and with low-byte segments must preserve
    // FirestoreValue.compare order.
    let refParent = FirestoreValue.reference(
      DocumentReferenceValue(databaseID: dbA, key: DocumentKey(canonical: "a/b"))
    )
    let refSubDigit = FirestoreValue.reference(
      DocumentReferenceValue(databaseID: dbA, key: DocumentKey(canonical: "a/b/0/x"))
    )
    let arr1 = FirestoreValue.array([refParent, .map([:])])
    let arr2 = FirestoreValue.array([refSubDigit, .null])
    XCTAssertEqual(FirestoreValue.compare(arr1, arr2), .ascending)
    XCTAssertEqual(
      lexCompare(
        IndexByteEncoder.encode(arr1, descending: false),
        IndexByteEncoder.encode(arr2, descending: false)
      ),
      .ascending,
      "Array containing prefix ref must sort before array containing longer subcollection ref"
    )
    XCTAssertEqual(
      lexCompare(
        IndexByteEncoder.encode(arr1, descending: true),
        IndexByteEncoder.encode(arr2, descending: true)
      ),
      .descending
    )

    let refControlChild = FirestoreValue.reference(
      DocumentReferenceValue(
        databaseID: dbA,
        key: DocumentKey(path: ResourcePath(["a", "b", "\u{01}", "x"]))
      )
    )
    XCTAssertEqual(FirestoreValue.compare(refParent, refControlChild), .ascending)
    XCTAssertEqual(
      lexCompare(
        IndexByteEncoder.encode(refParent, descending: false),
        IndexByteEncoder.encode(refControlChild, descending: false)
      ),
      .ascending,
      "Parent reference must sort before child reference even when subcollection starts with byte 0x01"
    )

    // Verify segment boundary separation and database distinction.
    let refSplit1 = FirestoreValue.reference(
      DocumentReferenceValue(databaseID: dbA, key: DocumentKey(path: ResourcePath(["a/b", "c"])))
    )
    let refSplit2 = FirestoreValue.reference(
      DocumentReferenceValue(databaseID: dbA, key: DocumentKey(path: ResourcePath(["a", "b/c"])))
    )
    let refPrefixSibling = FirestoreValue.reference(
      DocumentReferenceValue(databaseID: dbA, key: DocumentKey(canonical: "a/bc"))
    )
    let refOtherDB = FirestoreValue.reference(
      DocumentReferenceValue(databaseID: dbB, key: DocumentKey(canonical: "a/b"))
    )
    XCTAssertNotEqual(
      IndexByteEncoder.encode(refSplit1, descending: false),
      IndexByteEncoder.encode(refSplit2, descending: false)
    )
    XCTAssertEqual(
      lexCompare(
        IndexByteEncoder.encode(refParent, descending: false),
        IndexByteEncoder.encode(refPrefixSibling, descending: false)
      ),
      FirestoreValue.compare(refParent, refPrefixSibling)
    )
    XCTAssertEqual(
      lexCompare(
        IndexByteEncoder.encode(refParent, descending: false),
        IndexByteEncoder.encode(refOtherDB, descending: false)
      ),
      FirestoreValue.compare(refParent, refOtherDB)
    )

    // (b) Int64.max (2^63 - 1) must encode strictly less than Double(2^63) (9223372036854775808.0).
    let intMax = FirestoreValue.integer(Int64.max)
    let doubleTwoPow63 = FirestoreValue.double(9_223_372_036_854_775_808.0)
    XCTAssertEqual(FirestoreValue.compare(intMax, doubleTwoPow63), .ascending)

    let encIntAsc = IndexByteEncoder.encode(intMax, descending: false)
    let encDblAsc = IndexByteEncoder.encode(doubleTwoPow63, descending: false)
    XCTAssertNotEqual(
      encIntAsc,
      encDblAsc,
      "Int64.max and Double(2^63) must not encode to identical bytes"
    )
    XCTAssertEqual(lexCompare(encIntAsc, encDblAsc), .ascending)

    let encIntDesc = IndexByteEncoder.encode(intMax, descending: true)
    let encDblDesc = IndexByteEncoder.encode(doubleTwoPow63, descending: true)
    XCTAssertEqual(lexCompare(encIntDesc, encDblDesc), .descending)
  }

  func testP0_20_bundleReaderOverflowCrashProbesExitCleanly() {
    assertCrashProbeExitsCleanly("bundle-length-overflow")
    assertCrashProbeExitsCleanly("bundle-timestamp-year-overflow")
    assertCrashProbeExitsCleanly("bundle-timestamp-tz-overflow")
    assertCrashProbeExitsCleanly("bundle-timestamp-hour-overflow")
  }

  // MARK: - P1 Findings

  func testP1_22_mutationApplyToLocalViewResetsVersionToZeroOnSetPatchDelete() {
    let key = DocumentKey(canonical: "c/d1")
    let v1 = Timestamp(seconds: 100, nanoseconds: 0)
    let writeTime = Timestamp(seconds: 200, nanoseconds: 0)
    let baseDoc = makeFoundDoc("c/d1", fields: ["a": .integer(1)], versionSeconds: 100)

    var setDoc = baseDoc
    let setMutation = Mutation.set(
      key: key,
      data: ObjectValue(stringKeyed: ["a": .integer(2)]),
      precondition: .none,
      transforms: []
    )
    setMutation.applyToLocalView(&setDoc, previousMask: nil, localWriteTime: writeTime)
    XCTAssertEqual(setDoc.syncState, .hasLocalMutations)
    XCTAssertEqual(setDoc.version, .zero)
    XCTAssertFalse(Precondition.updateTime(v1).isValid(for: setDoc))

    var patchDoc = baseDoc
    let patchMutation = Mutation.patch(
      key: key,
      data: ObjectValue(stringKeyed: ["b": .integer(3)]),
      mask: [FieldPath(["b"])],
      precondition: .exists(true),
      transforms: []
    )
    patchMutation.applyToLocalView(&patchDoc, previousMask: [], localWriteTime: writeTime)
    XCTAssertEqual(patchDoc.syncState, .hasLocalMutations)
    XCTAssertEqual(patchDoc.version, .zero)
    XCTAssertFalse(Precondition.updateTime(v1).isValid(for: patchDoc))

    var deleteDoc = baseDoc
    let deleteMutation = Mutation.delete(key: key, precondition: .none)
    deleteMutation.applyToLocalView(&deleteDoc, previousMask: nil, localWriteTime: writeTime)
    XCTAssertEqual(deleteDoc.state, .noDocument)
    XCTAssertEqual(deleteDoc.syncState, .hasLocalMutations)
    XCTAssertEqual(deleteDoc.version, .zero)
  }

  func testP1_23_mutationCalculateOverlayPromotesNestedDeleteParentAndKeepsEmptyPatch() throws {
    let key = DocumentKey(canonical: "c/d1")
    let writeTime = Timestamp(seconds: 200, nanoseconds: 0)

    // (a) Patching foo.bar = 1 then deleting foo.bar must preserve empty parent map {foo: {}} in
    // overlay.
    let remoteDoc = makeFoundDoc("c/d1", fields: ["x": .integer(1)], versionSeconds: 100)
    var localDoc = remoteDoc
    let addNested = Mutation.patch(
      key: key,
      data: ObjectValue(stringKeyed: ["foo": .map([RawUTF8Key("bar"): .integer(1)])]),
      mask: [FieldPath(["foo", "bar"])],
      precondition: .none,
      transforms: []
    )
    let mask1 = addNested.applyToLocalView(&localDoc, previousMask: [], localWriteTime: writeTime)

    let deleteNested = Mutation.patch(
      key: key,
      data: ObjectValue(),
      mask: [FieldPath(["foo", "bar"])],
      precondition: .none,
      transforms: []
    )
    let mask2 = deleteNested.applyToLocalView(
      &localDoc,
      previousMask: mask1,
      localWriteTime: writeTime
    )
    XCTAssertEqual(localDoc.data.value(for: FieldPath(["foo"])), .map([:]))

    let overlay = try XCTUnwrap(Mutation.calculateOverlay(document: localDoc, mutatedMask: mask2))
    var replayed = remoteDoc
    overlay.applyToLocalView(&replayed, previousMask: [], localWriteTime: writeTime)
    XCTAssertEqual(
      replayed.data.value(for: FieldPath(["foo"])),
      .map([:]),
      "Replaying collapsed overlay onto remote doc must preserve empty parent map {foo: {}}"
    )

    // (b) Empty-mask PatchMutation (e.g. setData([:], merge: true)) on a missing doc must produce a
    // non-nil overlay.
    let missingDoc = MutableDocument(key: key, state: .noDocument, version: .zero)
    var createdDoc = missingDoc
    let emptyMerge = Mutation.patch(
      key: key,
      data: ObjectValue(),
      mask: [],
      precondition: .none,
      transforms: []
    )
    let emptyMask = emptyMerge.applyToLocalView(
      &createdDoc,
      previousMask: [],
      localWriteTime: writeTime
    )
    XCTAssertTrue(createdDoc.isFoundDocument)
    XCTAssertTrue(createdDoc.hasLocalMutations)

    let emptyOverlay = Mutation.calculateOverlay(document: createdDoc, mutatedMask: emptyMask)
    XCTAssertNotNil(
      emptyOverlay,
      "Empty-mask PatchMutation creating a missing doc must produce an overlay"
    )
    if let emptyOverlay {
      var replayedCreated = missingDoc
      emptyOverlay.applyToLocalView(&replayedCreated, previousMask: [], localWriteTime: writeTime)
      XCTAssertTrue(replayedCreated.isFoundDocument)
      XCTAssertEqual(replayedCreated.data, ObjectValue())
    }
  }

  func testP1_24_arrayUnionAndArrayRemoveUseExactValueEqualityForNumbersAndSignedZero() {
    let field = FieldPath(["arr"])
    let writeTime = Timestamp(seconds: 50, nanoseconds: 0)

    let unionDoubleOne = FieldTransform(fieldPath: field, operation: .arrayUnion([.double(1.0)]))
    let removeDoubleOne = FieldTransform(fieldPath: field, operation: .arrayRemove([.double(1.0)]))
    let intOneArray = FirestoreValue.array([.integer(1)])

    XCTAssertEqual(
      unionDoubleOne.applyToLocalView(previousValue: intOneArray, localWriteTime: writeTime),
      .array([.integer(1), .double(1.0)]),
      "arrayUnion([1.0]) on [1] must keep both Int64(1) and Double(1.0)"
    )
    XCTAssertEqual(
      removeDoubleOne.applyToLocalView(previousValue: intOneArray, localWriteTime: writeTime),
      .array([.integer(1)]),
      "arrayRemove([1.0]) on [1] must not remove Int64(1)"
    )
    XCTAssertEqual(
      unionDoubleOne.applyToRemoteDocument(previousValue: intOneArray, transformResult: nil),
      .array([.integer(1), .double(1.0)])
    )
    XCTAssertEqual(
      removeDoubleOne.applyToRemoteDocument(previousValue: intOneArray, transformResult: nil),
      .array([.integer(1)])
    )

    let unionPosZero = FieldTransform(fieldPath: field, operation: .arrayUnion([.double(0.0)]))
    let removePosZero = FieldTransform(fieldPath: field, operation: .arrayRemove([.double(0.0)]))
    let negZeroArray = FirestoreValue.array([.double(-0.0)])

    XCTAssertEqual(
      unionPosZero.applyToLocalView(previousValue: negZeroArray, localWriteTime: writeTime),
      .array([.double(-0.0), .double(0.0)]),
      "arrayUnion([+0.0]) on [-0.0] must keep both signed zeros"
    )
    XCTAssertEqual(
      removePosZero.applyToLocalView(previousValue: negZeroArray, localWriteTime: writeTime),
      .array([.double(-0.0)]),
      "arrayRemove([+0.0]) on [-0.0] must not remove -0.0"
    )
  }

  func testP1_25_decimal128NumericOrderingEqualityNaNAndMinMaxTransforms() {
    let dec2 = FirestoreValue.decimal128("2")
    let dec10 = FirestoreValue.decimal128("10")
    let dec1_0 = FirestoreValue.decimal128("1.0")
    let dec1_00 = FirestoreValue.decimal128("1.00")

    XCTAssertEqual(
      FirestoreValue.compare(dec2, dec10), .ascending,
      "Decimal128 must compare numerically (2 < 10), not lexicographically"
    )
    XCTAssertEqual(
      dec1_0, dec1_00,
      "Decimal128 equality must compare numerically (1.0 == 1.00)"
    )
    XCTAssertEqual(FirestoreValue.compare(dec1_0, dec1_00), .same)
    XCTAssertEqual(
      dec2.typeOrder, FirestoreValue.integer(2).typeOrder,
      "Decimal128 must share numeric typeOrder rather than map typeOrder"
    )
    XCTAssertEqual(FirestoreValue.compare(FirestoreValue.decimal128("5"), .integer(10)), .ascending)

    let field = FieldPath(["n"])
    let writeTime = Timestamp(seconds: 10, nanoseconds: 0)

    let minDec2 = FieldTransform(fieldPath: field, operation: .minimum(dec2))
    XCTAssertEqual(
      minDec2.applyToLocalView(previousValue: dec10, localWriteTime: writeTime),
      dec2
    )
    let minDec5 = FieldTransform(fieldPath: field, operation: .minimum(.decimal128("5")))
    XCTAssertEqual(
      minDec5.applyToLocalView(previousValue: .integer(10), localWriteTime: writeTime),
      .decimal128("5")
    )
    let maxDec5 = FieldTransform(fieldPath: field, operation: .maximum(.decimal128("5")))
    XCTAssertEqual(
      maxDec5.applyToLocalView(previousValue: .integer(10), localWriteTime: writeTime),
      .integer(10)
    )

    // Strict shipping Quadruple::Parse accepts exact "NaN" as Decimal128 NaN (preserved by
    // minimum/maximum transforms) and rejects non-canonical spellings ("-NaN", "+NaN", "nan")
    // as normal non-numeric maps (which minimum/maximum overwrite with the numeric operand).
    let minInt10 = FieldTransform(fieldPath: field, operation: .minimum(.integer(10)))
    let maxInt10 = FieldTransform(fieldPath: field, operation: .maximum(.integer(10)))
    let validNaN = FirestoreValue.decimal128("NaN")
    XCTAssertEqual(
      minInt10.applyToLocalView(previousValue: validNaN, localWriteTime: writeTime),
      validNaN,
      "minimum should preserve Decimal128(\"NaN\") as NaN"
    )
    XCTAssertEqual(
      maxInt10.applyToLocalView(previousValue: validNaN, localWriteTime: writeTime),
      validNaN,
      "maximum should preserve Decimal128(\"NaN\") as NaN"
    )
    for invalidNaNSpelling in ["-NaN", "+NaN", "nan"] {
      let malformedVal = FirestoreValue.decimal128(invalidNaNSpelling)
      XCTAssertEqual(malformedVal.mapType, .normal)
      XCTAssertEqual(
        minInt10.applyToLocalView(previousValue: malformedVal, localWriteTime: writeTime),
        .integer(10),
        "malformed Decimal128(\(invalidNaNSpelling)) must be treated as non-numeric"
      )
      XCTAssertEqual(
        maxInt10.applyToLocalView(previousValue: malformedVal, localWriteTime: writeTime),
        .integer(10),
        "malformed Decimal128(\(invalidNaNSpelling)) must be treated as non-numeric"
      )
    }
  }

  func testP1_26_indexByteEncoderVectorNaNOrderingAndServerTimestampTypeDistinctness() {
    // (a) Vector containing Double.nan must sort before -Infinity and 0.0, matching
    // FirestoreValue.compare.
    let vecNaN = FirestoreValue.vector(VectorValue([.nan]))
    let vecNegNaN = FirestoreValue.vector(VectorValue([-.nan]))
    let vecNegInf = FirestoreValue.vector(VectorValue([-.infinity]))
    let vecZero = FirestoreValue.vector(VectorValue([0.0]))
    let vecPosInf = FirestoreValue.vector(VectorValue([.infinity]))

    XCTAssertEqual(FirestoreValue.compare(vecNaN, vecNegInf), .ascending)
    let encNaN = IndexByteEncoder.encode(vecNaN, descending: false)
    let encNegNaN = IndexByteEncoder.encode(vecNegNaN, descending: false)
    let encNegInf = IndexByteEncoder.encode(vecNegInf, descending: false)
    let encZero = IndexByteEncoder.encode(vecZero, descending: false)
    let encPosInf = IndexByteEncoder.encode(vecPosInf, descending: false)

    XCTAssertEqual(encNaN, encNegNaN, "All NaN vector elements must canonicalize identically")
    XCTAssertEqual(lexCompare(encNaN, encNegInf), .ascending)
    XCTAssertEqual(lexCompare(encNaN, encZero), .ascending)
    XCTAssertEqual(lexCompare(encNaN, encPosInf), .ascending)
    XCTAssertEqual(
      lexCompare(
        IndexByteEncoder.encode(vecNaN, descending: true),
        IndexByteEncoder.encode(vecZero, descending: true)
      ),
      .descending
    )

    // (b) .serverTimestamp must encode strictly between .timestamp and .string.
    let ts = Timestamp(seconds: 1_700_000_000, nanoseconds: 500)
    let committed = FirestoreValue.timestamp(ts)
    let pending = FirestoreValue.serverTimestamp(localWriteTime: ts, previousValue: nil)
    let maxCommitted = FirestoreValue.timestamp(Timestamp(
      seconds: 253_402_300_799,
      nanoseconds: 999_999_999
    ))
    let emptyString = FirestoreValue.string("")

    let encCommitted = IndexByteEncoder.encode(committed, descending: false)
    let encPending = IndexByteEncoder.encode(pending, descending: false)
    let encMaxCommitted = IndexByteEncoder.encode(maxCommitted, descending: false)
    let encEmptyString = IndexByteEncoder.encode(emptyString, descending: false)

    XCTAssertNotEqual(
      encCommitted,
      encPending,
      ".serverTimestamp must not collide with .timestamp bytes"
    )
    XCTAssertEqual(lexCompare(encMaxCommitted, encPending), .ascending)
    XCTAssertEqual(lexCompare(encPending, encEmptyString), .ascending)
  }

  func testP1_27_bundleReaderStrictValidationRejectsMalformedBundlesAndValues() throws {
    let reader = BundleReader(databaseID: Self.defaultDB)
    let validMeta1 =
      #"{"metadata":{"id":"b1","createTime":"2024-01-01T00:00:00Z","version":1,"totalDocuments":1,"totalBytes":0}}"#
    let validMeta0 =
      #"{"metadata":{"id":"b0","createTime":"2024-01-01T00:00:00Z","version":1,"totalDocuments":0,"totalBytes":0}}"#
    let validDocMeta =
      #"{"documentMetadata":{"name":"projects/p/databases/(default)/documents/c/d1","readTime":"2024-01-01T00:00:01Z","exists":true}}"#
    let validDoc =
      #"{"document":{"name":"projects/p/databases/(default)/documents/c/d1","fields":{"a":{"integerValue":"1"}},"createTime":"2024-01-01T00:00:01Z","updateTime":"2024-01-01T00:00:01Z"}}"#

    func assertBundleInvalid(_ elements: [String], _ message: String, line: UInt = #line) {
      let data = frameBundleElements(elements)
      XCTAssertThrowsError(try reader.parse(data), message, line: line)
    }

    // (a) documentMetadata(exists: true) at EOF or without following document element must throw.
    assertBundleInvalid(
      [validMeta1, validDocMeta],
      "(a) Dangling documentMetadata(exists: true) at EOF must throw"
    )
    let secondDocMeta =
      #"{"documentMetadata":{"name":"projects/p/databases/(default)/documents/c/d2","readTime":"2024-01-01T00:00:01Z","exists":false}}"#
    assertBundleInvalid(
      [validMeta1, validDocMeta, secondDocMeta],
      "(a) documentMetadata(exists: true) followed by non-document element must throw"
    )

    // (b) documents.count != metadata.totalDocuments must throw.
    let metaExpectingTwo =
      #"{"metadata":{"id":"b2","createTime":"2024-01-01T00:00:00Z","version":1,"totalDocuments":2,"totalBytes":0}}"#
    assertBundleInvalid(
      [metaExpectingTwo, validDocMeta, validDoc],
      "(b) Mismatch between totalDocuments and actual document count must throw"
    )

    // (c) Non-metadata first element or duplicate metadata elements must throw.
    assertBundleInvalid(
      [validDocMeta, validDoc, validMeta1],
      "(c) Bundle whose first element is not metadata must throw"
    )
    assertBundleInvalid(
      [validMeta0, validMeta0],
      "(c) Bundle containing duplicate metadata elements must throw"
    )

    // (d) Malformed timestamps and missing required createTime / readTime must throw.
    let badTimestamps = [
      "2024-01-01T00:00:00.-5Z",
      "2024-02-30T00:00:00Z",
      "2023-02-29T00:00:00Z",
      "2024-01-01T00:00:00+25:00",
      "2024-01-01T00:00:00",
    ]
    for badTS in badTimestamps {
      let badMeta =
        #"{"metadata":{"id":"bad-ts","createTime":"\#(badTS)","version":1,"totalDocuments":0,"totalBytes":0}}"#
      assertBundleInvalid([badMeta], "(d) Invalid timestamp \(badTS) must throw")
    }
    let missingCreateTimeMeta =
      #"{"metadata":{"id":"no-ct","version":1,"totalDocuments":0,"totalBytes":0}}"#
    assertBundleInvalid([missingCreateTimeMeta], "(d) Missing metadata.createTime must throw")
    let missingReadTimeDocMeta =
      #"{"documentMetadata":{"name":"projects/p/databases/(default)/documents/c/d1","exists":false}}"#
    assertBundleInvalid(
      [validMeta1, missingReadTimeDocMeta],
      "(d) Missing documentMetadata.readTime must throw"
    )
    let missingReadTimeNamedQuery =
      #"{"namedQuery":{"name":"q-no-rt","bundledQuery":{"parent":"projects/p/databases/(default)/documents","limitType":"FIRST","structuredQuery":{"from":[{"collectionId":"c"}]}}}}"#
    assertBundleInvalid(
      [validMeta0, missingReadTimeNamedQuery],
      "(d) Missing namedQuery.readTime must throw (matching C++ bundle_serializer.cc:345)"
    )

    // (e) Invalid base64 in bytesValue must throw rather than silently decoding to empty Data().
    let badBytesDoc =
      #"{"document":{"name":"projects/p/databases/(default)/documents/c/d1","fields":{"b":{"bytesValue":"!!!not-base64!!!"}},"createTime":"2024-01-01T00:00:01Z","updateTime":"2024-01-01T00:00:01Z"}}"#
    assertBundleInvalid(
      [validMeta1, validDocMeta, badBytesDoc],
      "(e) Invalid base64 bytesValue must throw"
    )

    // (f) JSON boolean vs integer NSNumber conflation must be rejected.
    let boolAsIntDoc =
      #"{"document":{"name":"projects/p/databases/(default)/documents/c/d1","fields":{"n":{"integerValue":true}},"createTime":"2024-01-01T00:00:01Z","updateTime":"2024-01-01T00:00:01Z"}}"#
    assertBundleInvalid(
      [validMeta1, validDocMeta, boolAsIntDoc],
      "(f) integerValue with JSON boolean must throw"
    )
    let intAsBoolDoc =
      #"{"document":{"name":"projects/p/databases/(default)/documents/c/d1","fields":{"flag":{"booleanValue":1}},"createTime":"2024-01-01T00:00:01Z","updateTime":"2024-01-01T00:00:01Z"}}"#
    assertBundleInvalid(
      [validMeta1, validDocMeta, intAsBoolDoc],
      "(f) booleanValue with JSON number must throw"
    )

    // (g) Cross-database namedQuery.bundledQuery.parent must throw instead of defaulting to local
    // root.
    let crossDBQuery =
      #"{"namedQuery":{"name":"q1","readTime":"2024-01-01T00:00:01Z","bundledQuery":{"parent":"projects/other/databases/(default)/documents","limitType":"FIRST","structuredQuery":{"from":[{"collectionId":"c"}]}}}}"#
    assertBundleInvalid(
      [validMeta0, crossDBQuery],
      "(g) Cross-database namedQuery parent must throw"
    )

    // (h) Unsupported select/offset must throw, and empty startAt/endAt values must not produce
    // empty Bounds.
    let selectQuery =
      #"{"namedQuery":{"name":"q-sel","readTime":"2024-01-01T00:00:01Z","bundledQuery":{"parent":"projects/p/databases/(default)/documents","limitType":"FIRST","structuredQuery":{"from":[{"collectionId":"c"}],"select":{"fields":[{"fieldPath":"a"}]}}}}}"#
    assertBundleInvalid(
      [validMeta0, selectQuery],
      "(h) Unsupported structuredQuery.select must throw"
    )

    let offsetQuery =
      #"{"namedQuery":{"name":"q-off","readTime":"2024-01-01T00:00:01Z","bundledQuery":{"parent":"projects/p/databases/(default)/documents","limitType":"FIRST","structuredQuery":{"from":[{"collectionId":"c"}],"offset":5}}}}"#
    assertBundleInvalid(
      [validMeta0, offsetQuery],
      "(h) Unsupported structuredQuery.offset must throw"
    )

    let emptyBoundsQuery =
      #"{"namedQuery":{"name":"q-bounds","readTime":"2024-01-01T00:00:01Z","bundledQuery":{"parent":"projects/p/databases/(default)/documents","limitType":"FIRST","structuredQuery":{"from":[{"collectionId":"c"}],"startAt":{"values":[],"before":true},"endAt":{"values":[],"before":false}}}}}"#
    let parsedBounds = try reader.parse(frameBundleElements([validMeta0, emptyBoundsQuery]))
    let nq = try XCTUnwrap(parsedBounds.namedQueries.first)
    XCTAssertNil(
      nq.bundledQuery.target.startAt,
      "(h) Empty startAt.values must decode as nil Bound"
    )
    XCTAssertNil(nq.bundledQuery.target.endAt, "(h) Empty endAt.values must decode as nil Bound")
  }

  func testP1_28_fieldPathAndResourcePathCombiningMarkScalarBoundaries() throws {
    // FieldPath dot separator immediately followed by combining acute accent U+0301.
    let parsedDot = try FieldPath.parseServerFormat("a.\u{0301}b")
    XCTAssertEqual(parsedDot, FieldPath(["a", "\u{0301}b"]))
    XCTAssertEqual(FieldPath(dotted: "a.\u{0301}b"), FieldPath(["a", "\u{0301}b"]))

    // Backtick and backslash followed by combining accent must be escaped and round-trip cleanly.
    let backtickCombining = FieldPath(["`\u{0301}"])
    let escapedBacktick = backtickCombining.serverFormatString
    XCTAssertEqual(try FieldPath.parseServerFormat(escapedBacktick), backtickCombining)

    let backslashCombining = FieldPath(["\\\u{0301}"])
    let escapedBackslash = backslashCombining.serverFormatString
    XCTAssertEqual(try FieldPath.parseServerFormat(escapedBackslash), backslashCombining)

    let quotedCombining = try FieldPath.parseServerFormat("`a\u{0301}`")
    XCTAssertEqual(quotedCombining, FieldPath(["a\u{0301}"]))

    // ResourcePath slash immediately followed by combining mark must still split segments and
    // reject "//".
    XCTAssertEqual(try ResourcePath.parse("a/\u{0301}b"), ResourcePath(["a", "\u{0301}b"]))
    XCTAssertEqual(ResourcePath(canonical: "a/\u{0301}b"), ResourcePath(["a", "\u{0301}b"]))
    XCTAssertThrowsError(
      try ResourcePath.parse("a//\u{0301}b"),
      "ResourcePath.parse must reject '//' even when followed by a combining mark"
    )
  }

  func testP1_29_workerExecutorCheckIsolatedAndRetainsSelfForQueuedJobs() async throws {
    // Verify checkIsolated() does not trap inside a FirestoreWorkerExecutor-backed actor (in
    // subprocess
    // so an unfixed Swift 6 default SerialExecutor.checkIsolated() SIGTRAP cannot kill xctest).
    assertCrashProbeExitsCleanly("worker-executor-check-isolated")

    // Verify enqueue(_:) retains self while jobs are queued/running and releases cleanly afterward.
    var executor = FirestoreWorkerExecutor(label: "com.google.firebase.firestore.audit.p1_29")
    let actor = WorkerExecutorProbeActor(unownedExec: executor.asUnownedSerialExecutor())
    let started = AuditAsyncGate()
    let release = DispatchSemaphore(value: 0)

    let task1 = Task.detached {
      await actor.blockUntilReleased(started: started, release: release)
    }
    try await withAuditTimeout(
      seconds: 2.0,
      description: "P1-29 wait for first executor job to start"
    ) {
      try await started.wait()
    }

    let task2 = Task.detached {
      await actor.noop()
    }
    try await Task.sleep(nanoseconds: 50_000_000)

    let uniquelyReferencedWhileQueued = isKnownUniquelyReferenced(&executor)
    release.signal()

    try await withAuditTimeout(seconds: 2.0, description: "P1-29 drain queued executor jobs") {
      await task1.value
      await task2.value
    }
    try await Task.sleep(nanoseconds: 50_000_000)
    let uniquelyReferencedAfterDrain = isKnownUniquelyReferenced(&executor)

    XCTAssertFalse(
      uniquelyReferencedWhileQueued,
      "FirestoreWorkerExecutor.enqueue must strongly retain self while jobs are executing or queued"
    )
    XCTAssertTrue(
      uniquelyReferencedAfterDrain,
      "FirestoreWorkerExecutor must release self with no retain cycle once queued jobs finish"
    )
  }

  func testP1_30a_mixedCacheAndDefaultListenerTransitionsHydrateAvoidThrowAndResetState() async throws {
    let query = Query(path: ResourcePath(["c"]))

    // Subtest 1: .cache -> .default upgrade must hydrate view.syncedDocuments from persisted
    // targetCache.
    do {
      let transport = MockFirestoreTransport()
      let client = try FirestoreClient(
        databaseID: Self.defaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      let tokInitial = try await client.listen(
        to: query,
        includeMetadataChanges: true,
        source: .default
      )
      let maybeStream = await transport.latestStream(forPath: Self.listenRPCPath)
      let stream = try XCTUnwrap(maybeStream)
      await stream.pushAndWaitProcessed(.message(encodeWatchTargetChange(
        typeRaw: 1,
        targetIDs: [2]
      )))
      try await stream.pushAndWaitProcessed(
        .message(
          encodeWatchDocumentChange(
            key: "c/d1",
            version: Timestamp(seconds: 10, nanoseconds: 0),
            fields: ["v": .integer(1)],
            targetIDs: [2]
          )
        )
      )
      await stream.pushAndWaitProcessed(
        .message(encodeWatchTargetChange(
          typeRaw: 3,
          targetIDs: [2],
          resumeToken: Data("rt10".utf8)
        ))
      )
      await stream.pushAndWaitProcessed(
        .message(encodeWatchTargetChange(
          typeRaw: 0,
          targetIDs: [],
          readTime: Timestamp(seconds: 10, nanoseconds: 0)
        ))
      )

      try await client.unlisten(token: tokInitial)
      await stream.pushAndWaitProcessed(.message(encodeWatchTargetChange(
        typeRaw: 2,
        targetIDs: [2]
      )))

      // Attach .cache listener first, then upgrade with a .default listener.
      let tokCache = try await client.listen(
        to: query,
        includeMetadataChanges: true,
        source: .cache
      )
      let tokDefault = try await client.listen(
        to: query,
        includeMetadataChanges: true,
        source: .default
      )
      await stream.pushAndWaitProcessed(.message(encodeWatchTargetChange(
        typeRaw: 1,
        targetIDs: [2]
      )))
      await stream.pushAndWaitProcessed(.message(encodeWatchExistenceFilter(targetID: 2, count: 1)))
      await stream.pushAndWaitProcessed(
        .message(encodeWatchTargetChange(
          typeRaw: 0,
          targetIDs: [],
          readTime: Timestamp(seconds: 20, nanoseconds: 0)
        ))
      )

      let diag = await client.diagnostics()
      XCTAssertEqual(
        diag.activeTargets[2], Data("rt10".utf8),
        "Upgrading .cache to .default must hydrate syncedDocuments so ExistenceFilter(count: 1) does not trigger a spurious mismatch reset"
      )
      XCTAssertTrue(diag.activeLimboDocs.isEmpty)
      try await client.unlisten(token: tokDefault)
      try await client.unlisten(token: tokCache)
      await client.terminate()
    }

    // Subtest 2: .cache -> .default upgrade when offline with supportsAutoReconnect must not throw
    // synchronously.
    do {
      let offlineTransport = AuditControllableTransport(supportsAutoReconnect: true)
      await offlineTransport.setOpenBidiHook { _, _ in
        throw TransportError.connectionClosed("offline")
      }
      let client = try FirestoreClient(
        databaseID: Self.defaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: offlineTransport
      )
      let tokCache = try await client.listen(
        to: query,
        includeMetadataChanges: true,
        source: .cache
      )
      do {
        let tokDefault = try await client.listen(
          to: query,
          includeMetadataChanges: true,
          source: .default
        )
        try await client.unlisten(token: tokDefault)
      } catch {
        XCTFail(
          "Upgrading .cache to .default with supportsAutoReconnect must not throw synchronously when offline: \(error)"
        )
      }
      try await client.unlisten(token: tokCache)
      await client.terminate()
    }

    // Subtest 3: .default -> .cache -> .default must reset view.current so the new .default
    // listener starts from cache.
    do {
      let transport = MockFirestoreTransport()
      let client = try FirestoreClient(
        databaseID: Self.defaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      let tok1 = try await client.listen(to: query, includeMetadataChanges: true, source: .default)
      let tokCache = try await client.listen(
        to: query,
        includeMetadataChanges: true,
        source: .cache
      )
      let maybeStream = await transport.latestStream(forPath: Self.listenRPCPath)
      let stream = try XCTUnwrap(maybeStream)
      await stream.pushAndWaitProcessed(.message(encodeWatchTargetChange(
        typeRaw: 1,
        targetIDs: [2]
      )))
      try await stream.pushAndWaitProcessed(
        .message(
          encodeWatchDocumentChange(
            key: "c/d1",
            version: Timestamp(seconds: 10, nanoseconds: 0),
            fields: ["v": .integer(1)],
            targetIDs: [2]
          )
        )
      )
      await stream.pushAndWaitProcessed(
        .message(encodeWatchTargetChange(
          typeRaw: 3,
          targetIDs: [2],
          resumeToken: Data("rt10".utf8)
        ))
      )
      await stream.pushAndWaitProcessed(
        .message(encodeWatchTargetChange(
          typeRaw: 0,
          targetIDs: [],
          readTime: Timestamp(seconds: 10, nanoseconds: 0)
        ))
      )

      // Detach the only server-backed listener while keeping the cache listener alive.
      try await client.unlisten(token: tok1)
      await stream.pushAndWaitProcessed(.message(encodeWatchTargetChange(
        typeRaw: 2,
        targetIDs: [2]
      )))

      let tok2Snapshots = AuditSyncBox<[ViewSnapshot]>([])
      let tok2 = try await client
        .listen(to: query, includeMetadataChanges: true, source: .default) { result in
          if case let .success(snap) = result {
            tok2Snapshots.withLock { $0.append(snap) }
          }
        }
      let initialTok2 = try XCTUnwrap(tok2Snapshots.withLock { $0.first })
      XCTAssertTrue(
        initialTok2.isFromCache,
        "Re-attaching a .default listener after Watch target detachment must report isFromCache == true until Watch syncs"
      )
      try await client.unlisten(token: tok2)
      try await client.unlisten(token: tokCache)
      await client.terminate()
    }
  }

  func testP1_30b_mirrorQueryCreateNewQueryViewProcessesLimboChangesToReachSynced() async throws {
    let transport = MockFirestoreTransport()
    let client = try FirestoreClient(
      databaseID: Self.defaultDB,
      persistenceMode: .memory(eagerGC: false),
      transport: transport
    )

    let qFirst = Query(
      path: ResourcePath(["c"]),
      orderBy: [OrderBy(field: FieldPath(["x"]), direction: .ascending)],
      limit: 1,
      limitType: .first
    )
    let qLast = Query(
      path: ResourcePath(["c"]),
      orderBy: [OrderBy(field: FieldPath(["x"]), direction: .descending)],
      limit: 1,
      limitType: .last
    )
    XCTAssertEqual(qFirst.toTarget(), qLast.toTarget())

    let tok1 = try await client.listen(to: qFirst, includeMetadataChanges: true, source: .default)
    let maybeStream = await transport.latestStream(forPath: Self.listenRPCPath)
    let stream = try XCTUnwrap(maybeStream)
    await stream.pushAndWaitProcessed(.message(encodeWatchTargetChange(typeRaw: 1, targetIDs: [2])))
    try await stream.pushAndWaitProcessed(
      .message(
        encodeWatchDocumentChange(
          key: "c/d2",
          version: Timestamp(seconds: 10, nanoseconds: 0),
          fields: ["x": .integer(2)],
          targetIDs: [2]
        )
      )
    )
    await stream.pushAndWaitProcessed(
      .message(encodeWatchTargetChange(typeRaw: 3, targetIDs: [2], resumeToken: Data("rt10".utf8)))
    )
    await stream.pushAndWaitProcessed(
      .message(encodeWatchTargetChange(
        typeRaw: 0,
        targetIDs: [],
        readTime: Timestamp(seconds: 10, nanoseconds: 0)
      ))
    )

    // Populate cache with c/d1 (x = 1) outside target 2's remoteKeys so mirror query qLast puts
    // c/d1 in limbo.
    try await client.applyRemoteDocuments(
      [makeFoundDoc("c/d1", fields: ["x": .integer(1)], versionSeconds: 15)],
      snapshotVersion: Timestamp(seconds: 15, nanoseconds: 0)
    )

    let mirrorSnaps = AuditSyncBox<[ViewSnapshot]>([])
    let tok2 = try await client
      .listen(to: qLast, includeMetadataChanges: true, source: .default) { result in
        if case let .success(snap) = result {
          mirrorSnaps.withLock { $0.append(snap) }
        }
      }

    let diagAfterAttach = await client.diagnostics()
    XCTAssertEqual(
      diagAfterAttach.activeLimboDocs,
      [DocumentKey(canonical: "c/d1")],
      "createNewQueryView must process applyRes.limboChanges and open limbo resolution for c/d1"
    )

    // Resolve limbo target 1 as non-existent on server; mirror query should now settle with
    // isFromCache == false.
    await stream.pushAndWaitProcessed(.message(encodeWatchTargetChange(typeRaw: 1, targetIDs: [1])))
    await stream.pushAndWaitProcessed(.message(encodeWatchTargetChange(typeRaw: 3, targetIDs: [1])))
    await stream.pushAndWaitProcessed(
      .message(encodeWatchTargetChange(
        typeRaw: 0,
        targetIDs: [],
        readTime: Timestamp(seconds: 20, nanoseconds: 0)
      ))
    )

    let lastMirrorSnap = try XCTUnwrap(mirrorSnaps.withLock { $0.last })
    XCTAssertFalse(
      lastMirrorSnap.isFromCache,
      "Mirror query must reach isFromCache == false after limbo resolves"
    )
    XCTAssertEqual(lastMirrorSnap.documents.map(\.key.canonicalString), ["c/d2"])

    try await client.unlisten(token: tok2)
    try await client.unlisten(token: tok1)
    await client.terminate()
  }

  func testP1_30c_mirrorQueryLimboRefcountAndEagerGCUnlistenRelistenReentrancy() async throws {
    // Part 1: Removing one mirror query sharing a target must not cancel limbo refs needed by the
    // surviving query.
    do {
      let transport = MockFirestoreTransport()
      let client = try FirestoreClient(
        databaseID: Self.defaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      let limboKey = DocumentKey(canonical: "c/limbo1")
      try await client.applyRemoteDocuments(
        [makeFoundDoc("c/limbo1", fields: ["x": .integer(1)], versionSeconds: 10)],
        snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
      )

      let qFirst = Query(
        path: ResourcePath(["c"]),
        orderBy: [OrderBy(field: FieldPath(["x"]), direction: .ascending)],
        limit: 1,
        limitType: .first
      )
      let qLast = Query(
        path: ResourcePath(["c"]),
        orderBy: [OrderBy(field: FieldPath(["x"]), direction: .descending)],
        limit: 1,
        limitType: .last
      )

      let tok1 = try await client.listen(to: qFirst, includeMetadataChanges: true, source: .default)
      let qLastSnaps = AuditSyncBox<[ViewSnapshot]>([])
      let tok2 = try await client
        .listen(to: qLast, includeMetadataChanges: true, source: .default) { result in
          if case let .success(snap) = result {
            qLastSnaps.withLock { $0.append(snap) }
          }
        }

      let maybeStream = await transport.latestStream(forPath: Self.listenRPCPath)
      let stream = try XCTUnwrap(maybeStream)
      await stream.pushAndWaitProcessed(.message(encodeWatchTargetChange(
        typeRaw: 1,
        targetIDs: [2]
      )))
      await stream.pushAndWaitProcessed(
        .message(encodeWatchTargetChange(
          typeRaw: 3,
          targetIDs: [2],
          resumeToken: Data("rt10".utf8)
        ))
      )
      await stream.pushAndWaitProcessed(
        .message(encodeWatchTargetChange(
          typeRaw: 0,
          targetIDs: [],
          readTime: Timestamp(seconds: 20, nanoseconds: 0)
        ))
      )
      let diagBeforeUnlisten = await client.diagnostics()
      XCTAssertEqual(diagBeforeUnlisten.activeLimboDocs, [limboKey])

      // Detach qFirst while qLast still needs limbo resolution for c/limbo1.
      try await client.unlisten(token: tok1)
      let diagAfterPartialUnlisten = await client.diagnostics()
      XCTAssertTrue(
        diagAfterPartialUnlisten.activeLimboDocs.contains(limboKey),
        "Unlistening one mirror query must not cancel limbo resolution still owned by the surviving mirror query"
      )

      // Resolving limbo target 1 should transition surviving mirror query qLast to synced.
      await stream.pushAndWaitProcessed(.message(encodeWatchTargetChange(
        typeRaw: 1,
        targetIDs: [1]
      )))
      await stream.pushAndWaitProcessed(.message(encodeWatchTargetChange(
        typeRaw: 3,
        targetIDs: [1]
      )))
      await stream.pushAndWaitProcessed(
        .message(encodeWatchTargetChange(
          typeRaw: 0,
          targetIDs: [],
          readTime: Timestamp(seconds: 30, nanoseconds: 0)
        ))
      )
      XCTAssertEqual(qLastSnaps.withLock { $0.last?.isFromCache }, false)

      try await client.unlisten(token: tok2)
      await client.terminate()
    }

    // Part 2: Under eager GC, unlistening and immediately re-listening while ws.send(removeTarget)
    // suspends must not delete the newly re-listened target's TargetData or evict its documents.
    do {
      let transport = AuditControllableTransport(supportsAutoReconnect: false)
      let client = try FirestoreClient(
        databaseID: Self.defaultDB,
        persistenceMode: .memory(eagerGC: true),
        transport: transport
      )
      let removeStarted = AuditAsyncGate()
      let releaseRemove = AuditAsyncGate()
      let hookTriggered = AuditSyncBox(false)

      await transport.setSendHook { _, path, data in
        guard path == Self.listenRPCPath else { return }
        if decodeListenRequestKind(data).removeTargetID == 2 {
          let isFirst = hookTriggered.withLock { seen -> Bool in
            if seen { return false }
            seen = true
            return true
          }
          if isFirst {
            await removeStarted.signal()
            try? await releaseRemove.wait()
          }
        }
      }

      let query = Query(path: ResourcePath(["c"]))
      let syncedGate = AuditAsyncGate()
      let tok1 = try await client
        .listen(to: query, includeMetadataChanges: true, source: .default) { result in
          if case let .success(snap) = result, !snap.isFromCache {
            Task { await syncedGate.signal() }
          }
        }
      let maybeStream = await transport.latestBidiStream(forPath: Self.listenRPCPath)
      let stream = try XCTUnwrap(maybeStream)
      stream.push(.message(encodeWatchTargetChange(typeRaw: 1, targetIDs: [2])))
      try stream.push(
        .message(
          encodeWatchDocumentChange(
            key: "c/d1",
            version: Timestamp(seconds: 10, nanoseconds: 0),
            fields: ["v": .integer(1)],
            targetIDs: [2]
          )
        )
      )
      stream.push(.message(encodeWatchTargetChange(
        typeRaw: 3,
        targetIDs: [2],
        resumeToken: Data("rt10".utf8)
      )))
      stream.push(.message(encodeWatchTargetChange(
        typeRaw: 0,
        targetIDs: [],
        readTime: Timestamp(seconds: 10, nanoseconds: 0)
      )))

      let tok2: Int32
      do {
        tok2 = try await withAuditTimeout(
          seconds: 2.0,
          description: "P1-30c eager-GC unlisten/relisten race"
        ) {
          try await syncedGate.wait()

          let unlistenTask = Task { try await client.unlisten(token: tok1) }
          try await removeStarted.wait()

          // Immediately re-listen to the same query while unlisten(tok1) is suspended at await
          // ws.send.
          let relistenedToken = try await client.listen(
            to: query,
            includeMetadataChanges: true,
            source: .default
          )
          await releaseRemove.signal()
          try await unlistenTask.value
          return relistenedToken
        }
      } catch {
        await releaseRemove.signal()
        await client.terminate()
        XCTFail("P1-30c eager-GC reentrancy test timed out or failed: \(error)")
        return
      }

      let targetStillCached = try await client.auditHasTargetData(for: query.toTarget())
      XCTAssertTrue(
        targetStillCached,
        "Resuming releaseTargetIfUnused after await ws.send must not remove TargetData for a re-listened target"
      )
      try await client.unlisten(token: tok2)
      await client.terminate()
    }
  }

  func testP1_31_oneShotReadAndWaitForPendingWritesRespectTaskCancellation() async throws {
    // (a) Cancelling a getDocument(source: .server) Task must throw CancellationError promptly and
    // remove its Watch target.
    do {
      let transport = MockFirestoreTransport()
      let client = try FirestoreClient(
        databaseID: Self.defaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      let key = DocumentKey(canonical: "c/d1")

      let readTask = Task {
        try await client.getDocument(key: key, source: .server)
      }
      try await Task.sleep(nanoseconds: 50_000_000)
      let diagBeforeCancel = await client.diagnostics()
      XCTAssertFalse(
        diagBeforeCancel.activeTargets.isEmpty,
        "One-shot read should have opened a Watch target"
      )
      readTask.cancel()

      do {
        _ = try await runWithUnblockableTimeout(
          seconds: 1.0,
          description: "P1-31 getDocument(source: .server) task cancellation",
          onTimeout: { await client.terminate() }
        ) {
          try await readTask.value
        }
        XCTFail("Cancelled getDocument(source: .server) must throw CancellationError")
      } catch is CancellationError {
        // Expected cancellation behavior.
      } catch {
        XCTFail(
          "Expected CancellationError from cancelled getDocument(source: .server), got \(error)"
        )
      }

      // Allow cleanup unlisten task to complete and confirm Watch target was released.
      let deadline = Date().addingTimeInterval(0.5)
      while Date() < deadline, !(await client.diagnostics().activeTargets.isEmpty) {
        try await Task.sleep(nanoseconds: 10_000_000)
      }
      let diagAfterCancel = await client.diagnostics()
      XCTAssertTrue(
        diagAfterCancel.activeTargets.isEmpty,
        "Cancelling getDocument(source: .server) must unlisten its Watch target"
      )
      await client.terminate()
    }

    // (b) Cancelling a waitForPendingWrites() Task with an unacked write must throw
    // CancellationError promptly.
    do {
      let transport = MockFirestoreTransport()
      let client = try FirestoreClient(
        databaseID: Self.defaultDB,
        persistenceMode: .memory(eagerGC: false),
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

      let waitTask = Task {
        try await client.waitForPendingWrites()
      }
      try await Task.sleep(nanoseconds: 50_000_000)
      waitTask.cancel()

      do {
        try await runWithUnblockableTimeout(
          seconds: 1.0,
          description: "P1-31 waitForPendingWrites() task cancellation",
          onTimeout: { await client.terminate() }
        ) {
          try await waitTask.value
        }
        XCTFail("Cancelled waitForPendingWrites() must throw CancellationError")
      } catch is CancellationError {
        // Expected cancellation behavior.
      } catch {
        XCTFail("Expected CancellationError from cancelled waitForPendingWrites(), got \(error)")
      }

      await client.terminate()
    }
  }

  func testP1_32_emitLocalDocChangesRefillsLimitQueryIgnoringStaleRemoteKeys() async throws {
    let transport = MockFirestoreTransport()
    let client = try FirestoreClient(
      databaseID: Self.defaultDB,
      persistenceMode: .memory(eagerGC: false),
      transport: transport
    )

    let t5 = Timestamp(seconds: 5, nanoseconds: 0)
    let t10 = Timestamp(seconds: 10, nanoseconds: 0)

    // Pre-cache doc 3 at version T5 outside target 2's remoteKeys.
    try await client.applyRemoteDocuments(
      [makeFoundDoc("c/d3", fields: ["x": .integer(3)], versionSeconds: 5)],
      snapshotVersion: t5
    )

    let limitQuery = Query(
      path: ResourcePath(["c"]),
      orderBy: [OrderBy(field: FieldPath(["x"]), direction: .ascending)],
      limit: 2,
      limitType: .first
    )
    let snapshots = AuditSyncBox<[ViewSnapshot]>([])
    let token = try await client.listen(
      to: limitQuery,
      includeMetadataChanges: true,
      source: .default
    ) { result in
      if case let .success(snap) = result {
        snapshots.withLock { $0.append(snap) }
      }
    }

    let maybeStream = await transport.latestStream(forPath: Self.listenRPCPath)
    let stream = try XCTUnwrap(maybeStream)
    await stream.pushAndWaitProcessed(.message(encodeWatchTargetChange(typeRaw: 1, targetIDs: [2])))
    try await stream.pushAndWaitProcessed(
      .message(encodeWatchDocumentChange(
        key: "c/d1",
        version: t5,
        fields: ["x": .integer(1)],
        targetIDs: [2]
      ))
    )
    try await stream.pushAndWaitProcessed(
      .message(encodeWatchDocumentChange(
        key: "c/d2",
        version: t5,
        fields: ["x": .integer(2)],
        targetIDs: [2]
      ))
    )
    await stream.pushAndWaitProcessed(
      .message(encodeWatchTargetChange(typeRaw: 3, targetIDs: [2], resumeToken: Data("rt10".utf8)))
    )
    await stream.pushAndWaitProcessed(.message(encodeWatchTargetChange(
      typeRaw: 0,
      targetIDs: [],
      readTime: t10
    )))

    XCTAssertEqual(
      snapshots.withLock { $0.last?.documents.map(\.key.canonicalString) },
      ["c/d1", "c/d2"]
    )
    XCTAssertEqual(snapshots.withLock { $0.last?.isFromCache }, false)

    // Load a bundle updating c/d1 at T9 <= T10 so it moves past the limit edge (x = 10 > x = 2).
    // emitLocalDocChanges must refill using usePreviousResults: false so cached c/d3 (x = 3) enters
    // the limit window.
    let bundleData = frameBundleElements([
      #"{"metadata":{"id":"refill-b1","createTime":"1970-01-01T00:00:09Z","version":1,"totalDocuments":1,"totalBytes":0}}"#,
      #"{"documentMetadata":{"name":"projects/p/databases/(default)/documents/c/d1","readTime":"1970-01-01T00:00:09Z","exists":true}}"#,
      #"{"document":{"name":"projects/p/databases/(default)/documents/c/d1","fields":{"x":{"integerValue":"10"}},"createTime":"1970-01-01T00:00:05Z","updateTime":"1970-01-01T00:00:09Z"}}"#,
    ])
    _ = try await client.loadBundle(bundleData)

    let latestKeys = snapshots.withLock { $0.last?.documents.map(\.key.canonicalString) }
    XCTAssertEqual(
      latestKeys,
      ["c/d2", "c/d3"],
      "emitLocalDocChanges must refill limit queries with usePreviousResults: false so c/d3 replaces c/d1"
    )

    try await client.unlisten(token: token)
    await client.terminate()
  }

  func testP1_33_filterInequalityMatchesNaNInCanonicalTotalOrder() {
    let docNaN = makeFoundDoc("c/nan", fields: ["x": .double(.nan)])
    let docNeg100 = makeFoundDoc("c/neg100", fields: ["x": .integer(-100)])
    let docNegInf = makeFoundDoc("c/neginf", fields: ["x": .double(-.infinity)])

    XCTAssertTrue(Filter.field(FieldPath(["x"]), .lessThan, .integer(0)).matches(docNaN))
    XCTAssertTrue(Filter.field(FieldPath(["x"]), .lessThanOrEqual, .integer(0)).matches(docNaN))
    XCTAssertTrue(Filter.field(FieldPath(["x"]), .lessThan, .double(-.infinity)).matches(docNaN))
    XCTAssertTrue(Filter.field(FieldPath(["x"]), .greaterThan, .double(.nan)).matches(docNeg100))
    XCTAssertTrue(Filter.field(FieldPath(["x"]), .greaterThan, .double(.nan)).matches(docNegInf))
    XCTAssertTrue(Filter.field(FieldPath(["x"]), .lessThanOrEqual, .double(.nan)).matches(docNaN))
    XCTAssertTrue(Filter.field(FieldPath(["x"]), .greaterThanOrEqual, .double(.nan))
      .matches(docNaN))
    XCTAssertFalse(Filter.field(FieldPath(["x"]), .greaterThan, .double(.nan)).matches(docNaN))
    XCTAssertFalse(Filter.field(FieldPath(["x"]), .lessThan, .double(.nan)).matches(docNaN))
  }

  // MARK: - P2 Findings

  func testP2_15_patchMutationAndCalculateOverlayDeterministicWithOverlappingFieldPaths() throws {
    let key = DocumentKey(canonical: "c/d1")
    let writeTime = Timestamp(seconds: 100, nanoseconds: 0)
    let baseDoc = makeFoundDoc(
      "c/d1",
      fields: [
        "a": .map([
          RawUTF8Key("b"): .integer(1),
          RawUTF8Key("c"): .integer(99),
        ]),
      ],
      versionSeconds: 50
    )

    let patchData = ObjectValue(stringKeyed: [
      "a": .map([
        RawUTF8Key("b"): .integer(2),
        RawUTF8Key("d"): .integer(4),
      ]),
    ])
    let overlappingPaths: [FieldPath] = [
      FieldPath(["a"]),
      FieldPath(["a", "b"]),
      FieldPath(["a", "c"]),
      FieldPath(["a", "d"]),
    ]

    // Expected reference result applying sorted FieldPath order.
    var expectedLocal = baseDoc
    for fp in overlappingPaths.sorted() {
      if let val = patchData.value(for: fp) {
        expectedLocal.data.set(val, at: fp)
      } else {
        expectedLocal.data.delete(at: fp)
      }
    }

    // Run 50 distinct hash-bucket layouts by salting Set<FieldPath> with varying dummy keys.
    for iteration in 0 ..< 50 {
      var mask = Set<FieldPath>()
      for salt in 0 ..< iteration {
        mask.insert(FieldPath(["salt_\(salt)"]))
      }
      for fp in overlappingPaths {
        mask.insert(fp)
      }

      var localDoc = baseDoc
      let patch = Mutation.patch(
        key: key,
        data: patchData,
        mask: mask,
        precondition: .none,
        transforms: []
      )
      let outMask = patch.applyToLocalView(&localDoc, previousMask: [], localWriteTime: writeTime)
      XCTAssertEqual(
        localDoc.data,
        expectedLocal.data,
        "Local patch result diverged on permutation \(iteration)"
      )

      var remoteDoc = baseDoc
      patch.applyToRemoteDocument(&remoteDoc, result: MutationResult(version: writeTime))
      XCTAssertEqual(
        remoteDoc.data,
        expectedLocal.data,
        "Remote patch result diverged on permutation \(iteration)"
      )

      let overlay = try XCTUnwrap(Mutation.calculateOverlay(
        document: localDoc,
        mutatedMask: outMask
      ))
      var replayed = baseDoc
      overlay.applyToLocalView(&replayed, previousMask: [], localWriteTime: writeTime)
      XCTAssertEqual(
        replayed.data,
        expectedLocal.data,
        "Overlay replay diverged on permutation \(iteration)"
      )
    }
  }

  func testP2_16_targetIndexMatcherPartialEqualityOrderByOverlapAndDuplicateSegments() {
    // Partial equality prefix index (a ASC) should serve WHERE a == 1 AND b == 2.
    let eqABQuery = Query(
      path: ResourcePath(["items"]),
      filters: [
        .field(FieldPath(["a"]), .equal, .integer(1)),
        .field(FieldPath(["b"]), .equal, .integer(2)),
      ]
    )
    let indexA = FieldIndex(
      collectionGroup: "items",
      segments: [FieldIndexSegment(fieldPath: FieldPath(["a"]), kind: .ascending)]
    )
    XCTAssertTrue(
      TargetIndexMatcher.matches(target: eqABQuery.toTarget(), index: indexA),
      "Partial equality prefix index (a ASC) must match a == 1 AND b == 2"
    )

    // Equality + orderBy overlap: WHERE a == 1 ORDER BY a ASC, b ASC with index (a ASC, b ASC).
    let eqOrderOverlapQuery = Query(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["a"]), .equal, .integer(1))],
      orderBy: [
        OrderBy(field: FieldPath(["a"]), direction: .ascending),
        OrderBy(field: FieldPath(["b"]), direction: .ascending),
      ]
    )
    let indexAB = FieldIndex(
      collectionGroup: "items",
      segments: [
        FieldIndexSegment(fieldPath: FieldPath(["a"]), kind: .ascending),
        FieldIndexSegment(fieldPath: FieldPath(["b"]), kind: .ascending),
      ]
    )
    XCTAssertTrue(
      TargetIndexMatcher.matches(target: eqOrderOverlapQuery.toTarget(), index: indexAB),
      "Index (a ASC, b ASC) must match WHERE a == 1 ORDER BY a ASC, b ASC"
    )

    // Directional index (a ASC) should still serve a == 1 AND tags array-contains "x".
    let eqWithArrayContains = Query(
      path: ResourcePath(["items"]),
      filters: [
        .field(FieldPath(["a"]), .equal, .integer(1)),
        .field(FieldPath(["tags"]), .arrayContains, .string("x")),
      ]
    )
    XCTAssertTrue(
      TargetIndexMatcher.matches(target: eqWithArrayContains.toTarget(), index: indexA),
      "Directional index (a ASC) must serve equality filter even when query also has array-contains"
    )

    // Duplicate segments [a ASC, a DESC] must not be miscounted as matching two distinct equality
    // fields.
    let duplicateIndex = FieldIndex(
      collectionGroup: "items",
      segments: [
        FieldIndexSegment(fieldPath: FieldPath(["a"]), kind: .ascending),
        FieldIndexSegment(fieldPath: FieldPath(["a"]), kind: .descending),
      ]
    )
    XCTAssertFalse(
      TargetIndexMatcher.matches(target: eqABQuery.toTarget(), index: duplicateIndex),
      "Malformed index with duplicate field segments [a ASC, a DESC] must not match distinct equality fields"
    )
  }

  func testP2_17_indexByteEncoderEscapedByteOrderAndCompactTimestampEncoding() {
    // Permanent check: strings and bytes containing 0x00 and 0xFF must maintain strict total byte
    // order.
    let orderedStrings: [FirestoreValue] = [
      .string(""),
      .string("\u{0000}"),
      .string("\u{0000}\u{0000}"),
      .string("\u{0000}\u{0001}"),
      .string("\u{0000}a"),
      .string("\u{0001}"),
      .string("a\u{0000}b"),
      .string("a\u{0001}b"),
      .string("\u{FFFD}"),
    ]
    for i in 0 ..< (orderedStrings.count - 1) {
      let lhs = orderedStrings[i]
      let rhs = orderedStrings[i + 1]
      XCTAssertEqual(FirestoreValue.compare(lhs, rhs), .ascending)
      XCTAssertEqual(
        lexCompare(
          IndexByteEncoder.encode(lhs, descending: false),
          IndexByteEncoder.encode(rhs, descending: false)
        ),
        .ascending
      )
      XCTAssertEqual(
        lexCompare(
          IndexByteEncoder.encode(lhs, descending: true),
          IndexByteEncoder.encode(rhs, descending: true)
        ),
        .descending
      )
    }

    let orderedBlobs: [FirestoreValue] = [
      .bytes(Data()),
      .bytes(Data([0x00])),
      .bytes(Data([0x00, 0x00])),
      .bytes(Data([0x00, 0x01])),
      .bytes(Data([0x00, 0xFF])),
      .bytes(Data([0x01])),
      .bytes(Data([0xFE])),
      .bytes(Data([0xFF])),
      .bytes(Data([0xFF, 0x00])),
      .bytes(Data([0xFF, 0x01])),
      .bytes(Data([0xFF, 0xFF])),
    ]
    for i in 0 ..< (orderedBlobs.count - 1) {
      let lhs = orderedBlobs[i]
      let rhs = orderedBlobs[i + 1]
      XCTAssertEqual(FirestoreValue.compare(lhs, rhs), .ascending)
      XCTAssertEqual(
        lexCompare(
          IndexByteEncoder.encode(lhs, descending: false),
          IndexByteEncoder.encode(rhs, descending: false)
        ),
        .ascending
      )
      XCTAssertEqual(
        lexCompare(
          IndexByteEncoder.encode(lhs, descending: true),
          IndexByteEncoder.encode(rhs, descending: true)
        ),
        .descending
      )
    }

    // Compact fixed-width big-endian timestamp index encoding uses <= 20 bytes (currently 14 bytes)
    // rather than legacy 34-byte double+int64 pairs.
    let encodedTS = IndexByteEncoder.encode(
      .timestamp(Timestamp(seconds: 1_700_000_000, nanoseconds: 123_456_789)),
      descending: false
    )
    XCTAssertLessThanOrEqual(
      encodedTS.count,
      20,
      "Timestamp index encoding should be compact (<= 20 bytes rather than 34-byte double+int64 pairs)"
    )
  }

  func testP2_19_hashUTF8SegmentDelimitersAndOddSegmentDocumentKeyRejection() {
    // Without a segment delimiter in FirestoreCompare.hashUTF8, every split pair collides 100% of
    // the time.
    let splitPairs: [(String, String, String, String)] = [
      ("a", "bc", "ab", "c"),
      ("col", "10", "col1", "0"),
      ("user", "123", "user1", "23"),
      ("foo", "bar", "foob", "ar"),
      ("x", "yz", "xy", "z"),
      ("alpha", "beta", "alphab", "eta"),
      ("p1", "db2", "p1d", "b2"),
      ("k", "001", "k0", "01"),
      ("seg", "ment", "segm", "ent"),
      ("doc", "99", "doc9", "9"),
    ]

    var distinctFieldPathHashes = 0
    var distinctResourcePathHashes = 0
    var distinctDatabaseIDHashes = 0
    for (a1, a2, b1, b2) in splitPairs {
      if FieldPath([a1, a2]).hashValue != FieldPath([b1, b2]).hashValue {
        distinctFieldPathHashes += 1
      }
      if ResourcePath([a1, a2]).hashValue != ResourcePath([b1, b2]).hashValue {
        distinctResourcePathHashes += 1
      }
      if DatabaseID(projectID: a1, databaseID: a2).hashValue != DatabaseID(
        projectID: b1,
        databaseID: b2
      ).hashValue {
        distinctDatabaseIDHashes += 1
      }
    }
    XCTAssertGreaterThanOrEqual(
      distinctFieldPathHashes, 9,
      "FieldPath hashes must include segment delimiters so [a, bc] and [ab, c] do not systematically collide"
    )
    XCTAssertGreaterThanOrEqual(
      distinctResourcePathHashes, 9,
      "ResourcePath hashes must include segment delimiters so [col, 10] and [col1, 0] do not systematically collide"
    )
    XCTAssertGreaterThanOrEqual(
      distinctDatabaseIDHashes, 9,
      "DatabaseID hashes must include segment delimiters so (a, bc) and (ab, c) do not systematically collide"
    )

    // Odd-segment collection paths must be rejected when decoding a DocumentKey.
    XCTAssertThrowsError(
      try Self.defaultSerializer
        .decodeKey("projects/p/databases/(default)/documents/collectionOnly"),
      "Decoding a DocumentKey with an odd number of path segments must throw"
    )
    XCTAssertThrowsError(
      try FieldPath.parseServerFormat(""),
      "Empty FieldPath server format must throw"
    )
    XCTAssertThrowsError(
      try FieldPath.parseServerFormat("a..b"),
      "FieldPath with empty segment must throw"
    )
  }

  func testP2_20_filterCanonicalIDFlattensFlatConjunctionsToMatchQueryFilters() {
    let fA = Filter.field(FieldPath(["a"]), .equal, .integer(1))
    let fB = Filter.field(FieldPath(["b"]), .equal, .integer(2))
    let fC = Filter.field(FieldPath(["c"]), .equal, .integer(3))

    let flatQuery = Query(path: ResourcePath(["items"]), filters: [fA, fB])
    let andQuery = Query(path: ResourcePath(["items"]), filters: [.and([fA, fB])])

    XCTAssertEqual(Filter.and([fA, fB]).canonicalID, fA.canonicalID + fB.canonicalID)
    XCTAssertEqual(flatQuery.canonicalID, andQuery.canonicalID)
    XCTAssertEqual(flatQuery.toTarget().canonicalID, andQuery.toTarget().canonicalID)

    // Non-flat conjunctions containing an .or branch must keep composite grouping distinct.
    let nestedOr = Filter.and([fA, .or([fB, fC])])
    XCTAssertNotEqual(nestedOr.canonicalID, fA.canonicalID + fB.canonicalID + fC.canonicalID)
  }

  func testP2_21_terminatedClientWaitForPendingWritesThrowsAndDoesNotReopenStreams() async throws {
    // Part 1: waitForPendingWrites() on a terminated MemoryPersistence client with pending batches
    // must fail immediately with EngineError.failedPrecondition rather than hanging forever.
    do {
      let transport = AuditControllableTransport(supportsAutoReconnect: false)
      let client = try FirestoreClient(
        databaseID: Self.defaultDB,
        persistenceMode: .memory(eagerGC: false),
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
      await client.terminate()

      do {
        try await runWithUnblockableTimeout(
          seconds: 2.0,
          description: "P2-21 waitForPendingWrites on terminated MemoryPersistence client",
          onTimeout: { await client.terminate() }
        ) {
          try await client.waitForPendingWrites()
        }
        XCTFail(
          "waitForPendingWrites() on a terminated client must throw EngineError.failedPrecondition"
        )
      } catch let err as EngineError {
        if case .failedPrecondition = err {
          // Expected.
        } else {
          XCTFail("Expected EngineError.failedPrecondition, got \(err)")
        }
      } catch {
        XCTFail("Expected EngineError.failedPrecondition, got \(error)")
      }
    }

    // Part 2: enableNetwork() and handleUserChange() after terminate() must not reopen transport
    // streams.
    do {
      let transport = AuditControllableTransport(supportsAutoReconnect: false)
      let client = try FirestoreClient(
        databaseID: Self.defaultDB,
        persistenceMode: .memory(eagerGC: false),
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
      await client.terminate()

      let streamsBefore = await transport.openedBidiStreams.count
      _ = try? await client.enableNetwork()
      _ = try? await client.handleUserChange(User(uid: "u2"))
      let streamsAfter = await transport.openedBidiStreams.count
      XCTAssertEqual(
        streamsAfter, streamsBefore,
        "enableNetwork() and handleUserChange() after terminate() must not open new transport streams"
      )
    }
  }

  func testP2_22_sameUserHandleUserChangePreservesWaitForPendingWritesWaiters() async throws {
    let transport = MockFirestoreTransport()
    let user = User(uid: "u1")
    let client = try FirestoreClient(
      databaseID: Self.defaultDB,
      persistenceMode: .memory(eagerGC: false),
      initialUser: user,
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

    let waiterOutcome = AuditSyncBox<(called: Bool, status: GRPCStatus?)>((false, nil))
    try await client.registerPendingWritesWaiter { status in
      waiterOutcome.withLock { $0 = (true, status) }
    }

    // Simulate a token refresh for the same signed-in user.
    try await client.handleUserChange(User(uid: "u1"))
    let afterSameUserRefresh = waiterOutcome.withLock { $0 }
    XCTAssertFalse(
      afterSameUserRefresh.called,
      "Same-user handleUserChange (token refresh) must not cancel pending waitForPendingWrites waiters"
    )

    // Acknowledge the write on the restarted Write stream; waiter should now succeed cleanly.
    let maybeWriteStream = await transport.latestStream(forPath: Self.writeRPCPath)
    let writeStream = try XCTUnwrap(maybeWriteStream)
    await writeStream.pushAndWaitProcessed(
      .message(encodeWriteResponse(commitVersion: Timestamp(seconds: 20, nanoseconds: 0)))
    )
    let afterAck = waiterOutcome.withLock { $0 }
    XCTAssertTrue(afterAck.called)
    XCTAssertNil(afterAck.status)

    await client.terminate()
  }

  func testP2_23_queryEqualityNormalizesOrderByAndDocumentQueryRequiresEmptyFilters() {
    // (a) Implicit __name__ tiebreaker and inequality orderBy normalization in Query.==.
    let qPlain = Query(path: ResourcePath(["c"]))
    let qExplicitKey = Query(
      path: ResourcePath(["c"]),
      orderBy: [OrderBy(field: .keyFieldPath, direction: .ascending)]
    )
    XCTAssertEqual(qPlain.toTarget(), qExplicitKey.toTarget())
    XCTAssertEqual(qPlain, qExplicitKey, "Query equality must match normalized toTarget() ordering")

    let qIneqImplicit = Query(
      path: ResourcePath(["c"]),
      filters: [.field(FieldPath(["a"]), .greaterThan, .integer(1))]
    )
    let qIneqExplicit = Query(
      path: ResourcePath(["c"]),
      filters: [.field(FieldPath(["a"]), .greaterThan, .integer(1))],
      orderBy: [OrderBy(field: FieldPath(["a"]), direction: .ascending)]
    )
    XCTAssertEqual(qIneqImplicit, qIneqExplicit)

    // (b) Document-path queries with filters are collection/structured queries, not document
    // queries.
    let filteredDocQuery = Query(
      path: ResourcePath(["c", "d"]),
      filters: [.field(FieldPath(["a"]), .equal, .integer(1))]
    )
    XCTAssertFalse(filteredDocQuery.isDocumentQuery)
    XCTAssertFalse(filteredDocQuery.toTarget().isDocumentQuery)
    XCTAssertTrue(Query(path: ResourcePath(["c", "d"])).isDocumentQuery)
  }

  func testP2_24_targetReuseAndReleaseAdvanceTargetDataSequenceNumber() async throws {
    let transport = MockFirestoreTransport()
    let client = try FirestoreClient(
      databaseID: Self.defaultDB,
      persistenceMode: .memory(eagerGC: false),
      transport: transport
    )
    let q1 = Query(path: ResourcePath(["c1"]))
    let q2 = Query(path: ResourcePath(["c2"]))

    let tok1 = try await client.listen(to: q1, includeMetadataChanges: true, source: .default)
    let rawSeqInitial = try await client.auditTargetSequenceNumber(for: q1.toTarget())
    let seqInitial = try XCTUnwrap(rawSeqInitial)

    let tok2 = try await client.listen(to: q2, includeMetadataChanges: true, source: .default)
    let maybeStream = await transport.latestStream(forPath: Self.listenRPCPath)
    let stream = try XCTUnwrap(maybeStream)
    await stream.pushAndWaitProcessed(.message(encodeWatchTargetChange(
      typeRaw: 1,
      targetIDs: [2, 4]
    )))

    try await client.unlisten(token: tok1)
    await stream.pushAndWaitProcessed(.message(encodeWatchTargetChange(typeRaw: 2, targetIDs: [2])))
    let rawSeqAfterRelease = try await client.auditTargetSequenceNumber(for: q1.toTarget())
    let seqAfterRelease = try XCTUnwrap(rawSeqAfterRelease)
    XCTAssertGreaterThan(
      seqAfterRelease, seqInitial,
      "Releasing a target must advance TargetData.sequenceNumber monotonically"
    )

    let tok1Reused = try await client.listen(to: q1, includeMetadataChanges: true, source: .default)
    let rawSeqAfterReuse = try await client.auditTargetSequenceNumber(for: q1.toTarget())
    let seqAfterReuse = try XCTUnwrap(rawSeqAfterReuse)
    XCTAssertGreaterThan(
      seqAfterReuse, seqAfterRelease,
      "Reusing a cached target must advance TargetData.sequenceNumber monotonically"
    )

    try await client.unlisten(token: tok1Reused)
    try await client.unlisten(token: tok2)
    await client.terminate()
  }

  func testP2_25a_loadBundleRollsBackAtomicallyOnMidPersistenceFailure() async throws {
    let dbURL = makeAuditTempSQLiteURL(prefix: "p2-25a-bundle-atomic")
    defer {
      try? FileManager.default.removeItem(at: dbURL)
      try? FileManager.default.removeItem(atPath: dbURL.path + "-wal")
      try? FileManager.default.removeItem(atPath: dbURL.path + "-shm")
    }
    let transport = MockFirestoreTransport()
    let client = try FirestoreClient(
      databaseID: Self.defaultDB,
      persistenceMode: .sqlite(fileURL: dbURL),
      transport: transport
    )

    // Inject a SQLite failure specifically when persisting the final bundles metadata row.
    try await client.auditExecuteSQL("""
    CREATE TRIGGER audit_fail_bundles_insert
    BEFORE INSERT ON bundles
    BEGIN
      SELECT RAISE(ABORT, 'injected mid-bundle failure');
    END;
    """)

    let bundleData = frameBundleElements([
      #"{"metadata":{"id":"atomic-b1","createTime":"2024-01-01T00:00:00Z","version":1,"totalDocuments":1,"totalBytes":0}}"#,
      #"{"namedQuery":{"name":"atomic-q1","readTime":"2024-01-01T00:00:01Z","bundledQuery":{"parent":"projects/p/databases/(default)/documents","limitType":"FIRST","structuredQuery":{"from":[{"collectionId":"items"}]}}}}"#,
      #"{"documentMetadata":{"name":"projects/p/databases/(default)/documents/items/d1","readTime":"2024-01-01T00:00:01Z","exists":true,"queries":["atomic-q1"]}}"#,
      #"{"document":{"name":"projects/p/databases/(default)/documents/items/d1","fields":{"v":{"integerValue":"42"}},"createTime":"2024-01-01T00:00:01Z","updateTime":"2024-01-01T00:00:01Z"}}"#,
    ])

    do {
      _ = try await client.loadBundle(bundleData)
      XCTFail("loadBundle must throw when saving bundle metadata fails")
    } catch {
      // Expected injected SQLite failure.
    }

    let leakedNamedQuery = try await client.namedQuery(named: "atomic-q1")
    XCTAssertNil(leakedNamedQuery, "Failed loadBundle must roll back named queries atomically")

    let leakedDocs = try await client.executeQuery(Query(path: ResourcePath(["items"])))
    XCTAssertTrue(
      leakedDocs.isEmpty,
      "Failed loadBundle must roll back bundled documents atomically"
    )

    await client.terminate()
  }

  func testP2_25b_resendMismatchedTargetsClearsReadTimeAndChecksLivenessAfterAwait() async throws {
    // Part 1: resendMismatchedTargets must clear sentWatchTargetReadTimes when resetting a
    // readTime-resumed target.
    do {
      let transport = MockFirestoreTransport()
      let client = try FirestoreClient(
        databaseID: Self.defaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      let bundleData = frameBundleElements([
        #"{"metadata":{"id":"rt-b1","createTime":"1970-01-01T00:00:04Z","version":1,"totalDocuments":1,"totalBytes":0}}"#,
        #"{"namedQuery":{"name":"rt-q1","readTime":"1970-01-01T00:00:04Z","bundledQuery":{"parent":"projects/p/databases/(default)/documents","limitType":"FIRST","structuredQuery":{"from":[{"collectionId":"c"}]}}}}"#,
        #"{"documentMetadata":{"name":"projects/p/databases/(default)/documents/c/d1","readTime":"1970-01-01T00:00:04Z","exists":true,"queries":["rt-q1"]}}"#,
        #"{"document":{"name":"projects/p/databases/(default)/documents/c/d1","fields":{"v":{"integerValue":"1"}},"createTime":"1970-01-01T00:00:04Z","updateTime":"1970-01-01T00:00:04Z"}}"#,
      ])
      _ = try await client.loadBundle(bundleData)
      let maybeQuery = try await client.namedQuery(named: "rt-q1")
      let query = try XCTUnwrap(maybeQuery)
      let tok = try await client.listen(to: query, includeMetadataChanges: true, source: .default)

      let diagBefore = await client.diagnostics()
      let tid = try XCTUnwrap(diagBefore.activeTargets.keys.first)
      XCTAssertEqual(diagBefore.activeTargetReadTimes[tid], Timestamp(seconds: 4, nanoseconds: 0))

      let maybeStream = await transport.latestStream(forPath: Self.listenRPCPath)
      let stream = try XCTUnwrap(maybeStream)
      await stream.pushAndWaitProcessed(.message(encodeWatchTargetChange(
        typeRaw: 1,
        targetIDs: [tid]
      )))
      await stream.pushAndWaitProcessed(.message(encodeWatchExistenceFilter(
        targetID: tid,
        count: 5
      )))
      await stream.pushAndWaitProcessed(
        .message(encodeWatchTargetChange(
          typeRaw: 0,
          targetIDs: [],
          readTime: Timestamp(seconds: 10, nanoseconds: 0)
        ))
      )

      let diagAfter = await client.diagnostics()
      XCTAssertNil(
        diagAfter.activeTargetReadTimes[tid],
        "resendMismatchedTargets must clear sentWatchTargetReadTimes when resetting a mismatched target"
      )
      try await client.unlisten(token: tok)
      await client.terminate()
    }

    // Part 2: Unlistening a target while resendMismatchedTargets suspends at await
    // ws.send(removeTarget)
    // must not send a zombie addTarget after resuming.
    do {
      let transport = AuditControllableTransport(supportsAutoReconnect: false)
      let client = try FirestoreClient(
        databaseID: Self.defaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      let removeStarted = AuditAsyncGate()
      let releaseRemove = AuditAsyncGate()
      let hookArmed = AuditSyncBox(false)
      let hookTriggered = AuditSyncBox(false)

      await transport.setSendHook { _, path, data in
        guard path == Self.listenRPCPath else { return }
        if decodeListenRequestKind(data).removeTargetID == 2 {
          let shouldSuspend = hookArmed.withLock { armed -> Bool in
            guard armed else { return false }
            return hookTriggered.withLock { seen in
              if seen { return false }
              seen = true
              return true
            }
          }
          if shouldSuspend {
            await removeStarted.signal()
            try? await releaseRemove.wait()
          }
        }
      }

      let query = Query(path: ResourcePath(["c"]))
      let syncedGate = AuditAsyncGate()
      let tok = try await client
        .listen(to: query, includeMetadataChanges: true, source: .default) { result in
          if case let .success(snap) = result, !snap.isFromCache {
            Task { await syncedGate.signal() }
          }
        }
      let maybeStream = await transport.latestBidiStream(forPath: Self.listenRPCPath)
      let stream = try XCTUnwrap(maybeStream)
      stream.push(.message(encodeWatchTargetChange(typeRaw: 1, targetIDs: [2])))
      try stream.push(
        .message(
          encodeWatchDocumentChange(
            key: "c/d1",
            version: Timestamp(seconds: 10, nanoseconds: 0),
            fields: ["v": .integer(1)],
            targetIDs: [2]
          )
        )
      )
      stream.push(.message(encodeWatchTargetChange(
        typeRaw: 3,
        targetIDs: [2],
        resumeToken: Data("rt10".utf8)
      )))
      stream.push(.message(encodeWatchTargetChange(
        typeRaw: 0,
        targetIDs: [],
        readTime: Timestamp(seconds: 10, nanoseconds: 0)
      )))

      let sentCountBeforeResume: Int
      do {
        sentCountBeforeResume = try await withAuditTimeout(
          seconds: 2.0,
          description: "P2-25b resendMismatchedTargets liveness check"
        ) {
          try await syncedGate.wait()
          hookArmed.withLock { $0 = true }

          // Trigger an existence-filter mismatch on target 2.
          stream.push(.message(encodeWatchExistenceFilter(targetID: 2, count: 5)))
          stream.push(.message(encodeWatchTargetChange(
            typeRaw: 0,
            targetIDs: [],
            readTime: Timestamp(seconds: 20, nanoseconds: 0)
          )))

          try await removeStarted.wait()

          // Detach target 2 while resendMismatchedTargets is suspended inside await
          // ws.send(removeTarget).
          try await client.unlisten(token: tok)
          let countAtUnlisten = (await transport.sentPayloadsByPath[Self.listenRPCPath])?.count ?? 0

          await releaseRemove.signal()
          try await Task.sleep(nanoseconds: 50_000_000)
          return countAtUnlisten
        }
      } catch {
        await releaseRemove.signal()
        await client.terminate()
        XCTFail("P2-25b resendMismatchedTargets liveness check timed out or failed: \(error)")
        return
      }

      let allPayloads = (await transport.sentPayloadsByPath[Self.listenRPCPath]) ?? []
      let postResumePayloads = allPayloads.dropFirst(sentCountBeforeResume)
      let zombieAdds = postResumePayloads.compactMap { decodeListenRequestKind($0).addTargetID }
      XCTAssertTrue(
        zombieAdds.isEmpty,
        "resendMismatchedTargets must not send addTarget(\(zombieAdds)) after the target was unlistened during await"
      )
      let diagAfterResume = await client.diagnostics()
      XCTAssertNil(diagAfterResume.activeTargets[2])
      await client.terminate()
    }
  }

  // MARK: - P3 Findings

  func testP3_09_mutableDocumentEqualityIgnoresReadTimeAndGeoPointNormalizesNegativeZero() {
    let docA = makeFoundDoc(
      "c/d1",
      fields: ["a": .integer(1)],
      versionSeconds: 10,
      readTimeSeconds: 10
    )
    let docB = makeFoundDoc(
      "c/d1",
      fields: ["a": .integer(1)],
      versionSeconds: 10,
      readTimeSeconds: 25
    )
    XCTAssertEqual(docA, docB, "MutableDocument equality must ignore readTime")

    let geoNegLat = FirestoreCore.GeoPoint(latitude: -0.0, longitude: 0.0)
    let geoPosZero = FirestoreCore.GeoPoint(latitude: 0.0, longitude: 0.0)
    let geoNegLng = FirestoreCore.GeoPoint(latitude: 0.0, longitude: -0.0)
    XCTAssertEqual(geoNegLat, geoPosZero)
    XCTAssertEqual(geoNegLat.hashValue, geoPosZero.hashValue)
    XCTAssertEqual(geoNegLng, geoPosZero)
    XCTAssertEqual(geoNegLng.hashValue, geoPosZero.hashValue)
  }
}
