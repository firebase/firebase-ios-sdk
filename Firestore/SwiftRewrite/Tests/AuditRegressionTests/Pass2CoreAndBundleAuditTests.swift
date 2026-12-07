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

// MARK: - Concurrency & Wire Helpers

// SAFETY: All reads and writes to `value` are serialized by `lock`.
private final class Pass2LockBox<Value>: @unchecked Sendable {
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

/// Cancellable one-shot async gate for deterministic actor reentrancy tests.
private actor Pass2AsyncGate {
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

private enum Pass2ListenWireOp: Equatable, Sendable {
  case addTarget(Int32)
  case removeTarget(Int32)
  case other
}

private let pass2DefaultDB = DatabaseID(projectID: "p", databaseID: "(default)")
private let pass2DefaultSerializer = FirestoreSerializer(databaseID: pass2DefaultDB)
private let pass2ListenPath = "/google.firestore.v1.Firestore/Listen"
private let pass2BatchGetPath = "/google.firestore.v1.Firestore/BatchGetDocuments"
private let pass2CommitPath = "/google.firestore.v1.Firestore/Commit"

private func pass2MakeFoundDoc(_ key: String,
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

private func pass2FrameBundle(_ jsonElements: [String]) -> Data {
  var out = Data()
  for elem in jsonElements {
    let body = Data(elem.utf8)
    out.append(Data("\(body.count)".utf8))
    out.append(body)
  }
  return out
}

private func pass2DecodeListenWireOp(_ data: Data) -> Pass2ListenWireOp {
  var r = ProtobufReader(data)
  while let (fn, wt) = try? r.nextTag() {
    switch fn {
    case 2:
      if wt == .lengthDelimited, var sub = try? r.readSubmessage() {
        var tid: Int32 = 0
        while let (tfn, twt) = try? sub.nextTag() {
          if tfn == 5, twt == .varint, let v = try? sub.readInt32() {
            tid = v
          } else {
            try? sub.skip(wireType: twt, fieldNumber: tfn)
          }
        }
        return .addTarget(tid)
      }
    case 3:
      if wt == .varint, let tid = try? r.readInt32() {
        return .removeTarget(tid)
      }
    default:
      try? r.skip(wireType: wt, fieldNumber: fn)
    }
  }
  return .other
}

private func pass2EncodeTargetChange(typeRaw: Int32,
                                     targetIDs: [Int32] = [],
                                     resumeToken: Data = Data(),
                                     readTime: Timestamp? = nil) -> Data {
  var w = ProtobufWriter()
  w.writeMessage(fieldNumber: 2) { tc in
    tc.writeEnum(fieldNumber: 1, rawValue: typeRaw)
    tc.writePackedInt32(fieldNumber: 2, values: targetIDs)
    tc.writeBytes(fieldNumber: 4, value: resumeToken)
    if let readTime {
      tc.writeMessage(fieldNumber: 6) { pass2DefaultSerializer.writeTimestamp(readTime, to: &$0) }
    }
  }
  return w.data
}

private func pass2EncodeDocumentChange(key: String,
                                       fields: [String: FirestoreValue],
                                       versionSeconds: Int64,
                                       targetIDs: [Int32],
                                       removedTargetIDs: [Int32] = []) throws -> Data {
  var w = ProtobufWriter()
  try w.writeMessage(fieldNumber: 3) { dc in
    try dc.writeMessage(fieldNumber: 1) { docW in
      try pass2DefaultSerializer.writeDocument(
        key: DocumentKey(canonical: key),
        data: ObjectValue(stringKeyed: fields),
        to: &docW
      )
      let ts = Timestamp(seconds: versionSeconds, nanoseconds: 0)
      docW.writeMessage(fieldNumber: 4) { pass2DefaultSerializer.writeTimestamp(ts, to: &$0) }
    }
    dc.writePackedInt32(fieldNumber: 5, values: targetIDs)
    dc.writePackedInt32(fieldNumber: 6, values: removedTargetIDs)
  }
  return w.data
}

private func pass2EncodeDocumentDelete(key: String,
                                       versionSeconds: Int64,
                                       removedTargetIDs: [Int32]) -> Data {
  var w = ProtobufWriter()
  w.writeMessage(fieldNumber: 4) { dd in
    let encodedKey = pass2DefaultSerializer.encodeKey(DocumentKey(canonical: key))
    dd.writeString(fieldNumber: 1, value: encodedKey)
    let ts = Timestamp(seconds: versionSeconds, nanoseconds: 0)
    dd.writeMessage(fieldNumber: 4) { pass2DefaultSerializer.writeTimestamp(ts, to: &$0) }
    dd.writePackedInt32(fieldNumber: 6, values: removedTargetIDs)
  }
  return w.data
}

private func pass2EncodeBatchGetFoundResponse(key: DocumentKey,
                                              fields: [String: FirestoreValue],
                                              versionSeconds: Int64) throws -> Data {
  let ts = Timestamp(seconds: versionSeconds, nanoseconds: 0)
  var w = ProtobufWriter()
  try w.writeMessage(fieldNumber: 1) { docW in
    try pass2DefaultSerializer.writeDocument(
      key: key,
      data: ObjectValue(stringKeyed: fields),
      to: &docW
    )
    docW.writeMessage(fieldNumber: 4) { pass2DefaultSerializer.writeTimestamp(ts, to: &$0) }
  }
  w.writeMessage(fieldNumber: 4) { pass2DefaultSerializer.writeTimestamp(ts, to: &$0) }
  return w.data
}

private func pass2PollUntil(timeoutSeconds: Double = 1.5,
                            intervalNanos: UInt64 = 5_000_000,
                            _ condition: @escaping @Sendable () async -> Bool) async -> Bool {
  let deadline = Date().addingTimeInterval(timeoutSeconds)
  while Date() < deadline {
    if await condition() { return true }
    try? await Task.sleep(nanoseconds: intervalNanos)
  }
  return await condition()
}

private func pass2WithClientCleanup(_ client: FirestoreClient,
                                    body: @Sendable () async throws -> Void) async throws {
  do {
    try await body()
  } catch {
    await client.terminate()
    throw error
  }
  await client.terminate()
}

/// Transport whose first Watch stream `cancel()` suspends on a gate so concurrent
/// `FirestoreClient.terminate()` calls overlap deterministically across `await closeStreams`.
private actor Pass2SlowCancelTransport: FirestoreTransport {
  final class SlowCancelBidiStream: TransportBidiStream, @unchecked Sendable {
    let incoming: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let onCancel: @Sendable () async -> Void

    init(onCancel: @escaping @Sendable () async -> Void) {
      self.onCancel = onCancel
      var captured: AsyncStream<TransportEvent>.Continuation!
      incoming = AsyncStream<TransportEvent> { cont in
        captured = cont
      }
      continuation = captured
    }

    func send(_ payload: Data) async throws {}
    func halfClose() async {}

    func cancel() async {
      await onCancel()
      continuation.finish()
    }
  }

  nonisolated let requiresWriteStreamHandshakeAck = false
  nonisolated let supportsAutoReconnect = false

  private let cancelEntered: Pass2AsyncGate
  private let releaseCancel: Pass2AsyncGate
  private var pausedOnce = false
  private(set) var cancelCount = 0
  private(set) var shutdownCount = 0

  init(cancelEntered: Pass2AsyncGate, releaseCancel: Pass2AsyncGate) {
    self.cancelEntered = cancelEntered
    self.releaseCancel = releaseCancel
  }

  func openBidiStream(path: String,
                      metadata: GRPCMetadata) async throws -> any TransportBidiStream {
    SlowCancelBidiStream { [weak self] in
      await self?.handleStreamCancel()
    }
  }

  func openServerStream(path: String,
                        request: Data,
                        metadata: GRPCMetadata) async throws -> any TransportServerStream {
    throw TransportError.unimplemented("Pass2SlowCancelTransport.openServerStream unused")
  }

  func unaryCall(path: String,
                 request: Data,
                 metadata: GRPCMetadata) async throws -> (
    response: Data,
    headers: GRPCMetadata,
    trailers: GRPCMetadata
  ) {
    throw TransportError.unimplemented("Pass2SlowCancelTransport.unaryCall unused")
  }

  func shutdown() async {
    shutdownCount += 1
  }

  private func handleStreamCancel() async {
    cancelCount += 1
    let shouldPause = !pausedOnce
    pausedOnce = true
    if shouldPause {
      await cancelEntered.signal()
      try? await releaseCancel.wait()
    }
  }
}

private extension FirestoreClient {
  func pass2ListenAndImmediateUnlisten(query: Query) async throws {
    let tok = try await listen(to: query)
    try await unlisten(token: tok)
  }

  func pass2ActiveTargetData(for target: Target) -> TargetData? {
    activeTargetData(for: target)
  }

  func pass2TargetCacheMatchingKeys(forTargetID tid: Int32) throws -> Set<DocumentKey> {
    try localStore.backend.targetCache.matchingKeys(forTargetID: tid)
  }

  func pass2ExecuteSQL(_ sql: String) throws {
    try localStore.persistence?.execute(sql)
  }

  func pass2IsWatchStreamOpen() -> Bool {
    watchStream != nil
  }

  func pass2WatchStreamGeneration() -> UInt64 {
    remoteState.watchStreamGeneration
  }
}

// MARK: - Pass 2 Core, Model, Bundle & Util Audit Regression Tests

final class Pass2CoreAndBundleAuditTests: XCTestCase {
  // MARK: - P0-07 (CE-01): Query View Identity Collisions

  func testP0_07_ConcurrentCollidingCanonicalIDListenersMaintainDistinctViews() async throws {
    try await withAuditTimeout(seconds: 3.0, description: "P0-07 colliding canonicalID listeners") {
      let transport = MockFirestoreTransport()
      let client = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      try await pass2WithClientCleanup(client) {
        let docs: [MutableDocument] = [
          pass2MakeFoundDoc("items/int42", fields: ["code": .integer(42)]),
          pass2MakeFoundDoc("items/str42", fields: ["code": .string("42")]),
          pass2MakeFoundDoc("items/boolTrue", fields: ["flag": .boolean(true)]),
          pass2MakeFoundDoc("items/strTrue", fields: ["flag": .string("true")]),
          pass2MakeFoundDoc("items/nullVal", fields: ["nilf": .null]),
          pass2MakeFoundDoc("items/strNull", fields: ["nilf": .string("null")]),
          pass2MakeFoundDoc("items/nfd", fields: ["name": .string("cafe\u{0301}")]),
          pass2MakeFoundDoc("items/nfc", fields: ["name": .string("caf\u{00E9}")]),
        ]
        try await client.applyRemoteDocuments(
          docs,
          snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
        )

        let pairs: [(String, Query, String, Query, String)] = [
          (
            "int42 vs str42",
            Query(
              path: ResourcePath(["items"]),
              filters: [.field(FieldPath(["code"]), .equal, .integer(42))]
            ),
            "items/int42",
            Query(
              path: ResourcePath(["items"]),
              filters: [.field(FieldPath(["code"]), .equal, .string("42"))]
            ),
            "items/str42"
          ),
          (
            "boolTrue vs strTrue",
            Query(
              path: ResourcePath(["items"]),
              filters: [.field(FieldPath(["flag"]), .equal, .boolean(true))]
            ),
            "items/boolTrue",
            Query(
              path: ResourcePath(["items"]),
              filters: [.field(FieldPath(["flag"]), .equal, .string("true"))]
            ),
            "items/strTrue"
          ),
          (
            "null vs strNull",
            Query(
              path: ResourcePath(["items"]),
              filters: [.field(FieldPath(["nilf"]), .equal, .null)]
            ),
            "items/nullVal",
            Query(
              path: ResourcePath(["items"]),
              filters: [.field(FieldPath(["nilf"]), .equal, .string("null"))]
            ),
            "items/strNull"
          ),
          (
            "NFD vs NFC",
            Query(
              path: ResourcePath(["items"]),
              filters: [.field(FieldPath(["name"]), .equal, .string("cafe\u{0301}"))]
            ),
            "items/nfd",
            Query(
              path: ResourcePath(["items"]),
              filters: [.field(FieldPath(["name"]), .equal, .string("caf\u{00E9}"))]
            ),
            "items/nfc"
          ),
        ]

        var tokens: [Int32] = []
        for (label, q1, expectedKey1, q2, expectedKey2) in pairs {
          let snaps1 = Pass2LockBox<[ViewSnapshot]>([])
          let snaps2 = Pass2LockBox<[ViewSnapshot]>([])
          let tok1 = try await client.listen(to: q1, includeMetadataChanges: true) { res in
            if case let .success(snap) = res {
              snaps1.withLock { $0.append(snap) }
            }
          }
          let tok2 = try await client.listen(to: q2, includeMetadataChanges: true) { res in
            if case let .success(snap) = res {
              snaps2.withLock { $0.append(snap) }
            }
          }
          tokens.append(contentsOf: [tok1, tok2])

          let keys1 = snaps1.withLock { $0.last?.documents.map(\.key.canonicalString) }
          let keys2 = snaps2.withLock { $0.last?.documents.map(\.key.canonicalString) }
          XCTAssertEqual(keys1, [expectedKey1], "[\(label)] Listener 1 returned wrong docs")
          XCTAssertEqual(keys2, [expectedKey2], "[\(label)] Listener 2 collided with Listener 1")

          let tid1 = await client.pass2ActiveTargetData(for: q1.toTarget())?.targetID
          let tid2 = await client.pass2ActiveTargetData(for: q2.toTarget())?.targetID
          XCTAssertNotNil(tid1, "[\(label)] Listener 1 must allocate an active target")
          XCTAssertNotNil(tid2, "[\(label)] Listener 2 must allocate an active target")
          XCTAssertNotEqual(tid1, tid2, "[\(label)] Distinct queries must not share a target ID")
        }

        let diag = await client.diagnostics()
        XCTAssertEqual(
          diag.activeTargets.count, 8,
          "All 8 distinct colliding-canonicalID queries must open separate Watch targets"
        )

        for tok in tokens {
          try await client.unlisten(token: tok)
        }
      }
    }
  }

  // MARK: - P1-17 (CE-02): Watch Target Release & Limbo Removal Races

  func testP1_17a_UnlistenBeforeBackgroundAddTargetDoesNotSendRemoveOrWedgeTarget() async throws {
    try await withAuditTimeout(seconds: 3.0, description: "P1-17a unlisten before addTarget") {
      let transport = AuditControllableTransport(supportsAutoReconnect: true)
      let client = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      try await pass2WithClientCleanup(client) {
        // Keep one active listener so `watchStream != nil`.
        let keepToken = try await client.listen(to: Query(path: ResourcePath(["keep"])))
        let keepSent = await pass2PollUntil {
          let payloads = await transport.sentPayloadsByPath[pass2ListenPath] ?? []
          return payloads.contains { pass2DecodeListenWireOp($0) == .addTarget(2) }
        }
        XCTAssertTrue(keepSent, "Baseline listener must open Watch stream and send addTarget(2)")

        // Listen + immediately unlisten on the same actor turn BEFORE
        // `startWatchTargetInBackground` can send `addTarget(4)`.
        let ephemeralQuery = Query(path: ResourcePath(["ephemeral"]))
        try await client.pass2ListenAndImmediateUnlisten(query: ephemeralQuery)

        // Allow any scheduled background `startWatchTargetInBackground` task to run and bail out.
        try await Task.sleep(nanoseconds: 50_000_000)

        let wireOpsAfterCancel = (await transport.sentPayloadsByPath[pass2ListenPath] ?? [])
          .map(pass2DecodeListenWireOp)
        XCTAssertFalse(
          wireOpsAfterCancel.contains(.removeTarget(4)),
          "Must not send removeTarget(4) for a target whose addTarget(4) was never transmitted"
        )

        // Re-listen to the same query (reusing cached targetID 4 from MemoryTargetCache).
        let syncedSnap = Pass2LockBox<ViewSnapshot?>(nil)
        let syncedGate = Pass2AsyncGate()
        let relistenToken = try await client.listen(to: ephemeralQuery) { res in
          if case let .success(snap) = res, !snap.isFromCache {
            syncedSnap.withLock { $0 = snap }
            Task { await syncedGate.signal() }
          }
        }

        let add4Sent = await pass2PollUntil {
          let payloads = await transport.sentPayloadsByPath[pass2ListenPath] ?? []
          return payloads.contains { pass2DecodeListenWireOp($0) == .addTarget(4) }
        }
        XCTAssertTrue(add4Sent, "Re-listen must transmit addTarget(4)")

        guard let stream = await transport.latestBidiStream(forPath: pass2ListenPath) else {
          XCTFail("Expected open Watch stream")
          return
        }
        stream.push(.message(pass2EncodeTargetChange(typeRaw: 1, targetIDs: [4])))
        try stream.push(
          .message(
            pass2EncodeDocumentChange(
              key: "ephemeral/doc1",
              fields: ["ok": .boolean(true)],
              versionSeconds: 20,
              targetIDs: [4]
            )
          )
        )
        stream.push(
          .message(
            pass2EncodeTargetChange(
              typeRaw: 3,
              targetIDs: [4],
              resumeToken: Data("r4".utf8)
            )
          )
        )
        stream.push(
          .message(
            pass2EncodeTargetChange(
              typeRaw: 0,
              targetIDs: [],
              readTime: Timestamp(seconds: 20, nanoseconds: 0)
            )
          )
        )

        do {
          try await withAuditTimeout(
            seconds: 1.0,
            description: "P1-17a re-listened targetID 4 should deliver synced snapshot"
          ) {
            try await syncedGate.wait()
          }
        } catch {
          XCTFail("Re-listened targetID 4 remained wedged (isPending == true): \(error)")
        }
        let received = syncedSnap.withLock { $0 }
        XCTAssertEqual(
          received?.documents.map(\.key.canonicalString),
          ["ephemeral/doc1"],
          "Re-listened targetID 4 must not remain wedged in watchAggregator"
        )

        try await client.unlisten(token: relistenToken)
        try await client.unlisten(token: keepToken)
      }
    }
  }

  func testP1_17b_RelistenDuringLimboRemovalAwaitDoesNotCancelNewListener() async throws {
    try await withAuditTimeout(seconds: 3.0, description: "P1-17b relisten during limbo removal") {
      let transport = AuditControllableTransport(supportsAutoReconnect: false)
      let client = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      try await pass2WithClientCleanup(client) {
        // Seed a local doc so it enters limbo (targetID 1) once collection query (targetID 2)
        // becomes current without returning it.
        try await client.applyRemoteDocuments(
          [pass2MakeFoundDoc("col/limbo", fields: ["v": .integer(1)], versionSeconds: 5)],
          snapshotVersion: Timestamp(seconds: 5, nanoseconds: 0)
        )

        let colQuery = Query(path: ResourcePath(["col"]))
        let token1 = try await client.listen(to: colQuery)
        guard let stream = await transport.latestBidiStream(forPath: pass2ListenPath) else {
          XCTFail("Expected Watch stream")
          return
        }

        stream.push(.message(pass2EncodeTargetChange(typeRaw: 1, targetIDs: [2])))
        stream.push(.message(pass2EncodeTargetChange(typeRaw: 3, targetIDs: [2])))
        stream.push(
          .message(
            pass2EncodeTargetChange(
              typeRaw: 0,
              targetIDs: [],
              readTime: Timestamp(seconds: 10, nanoseconds: 0)
            )
          )
        )

        let limboSent = await pass2PollUntil {
          let payloads = await transport.sentPayloadsByPath[pass2ListenPath] ?? []
          return payloads.contains { pass2DecodeListenWireOp($0) == .addTarget(1) }
        }
        XCTAssertTrue(limboSent, "Expected limbo resolution addTarget(1) to be sent")

        // Pause the Watch send for removeTarget(1) inside `releaseTargetIfUnused`.
        let limboRemoveEntered = Pass2AsyncGate()
        let releaseLimboRemove = Pass2AsyncGate()
        let target2Ops = Pass2LockBox<[Pass2ListenWireOp]>([])
        await transport.setSendHook { _, path, data in
          guard path == pass2ListenPath else { return }
          let op = pass2DecodeListenWireOp(data)
          if op == .addTarget(2) || op == .removeTarget(2) {
            target2Ops.withLock { $0.append(op) }
          }
          if op == .removeTarget(1) {
            await limboRemoveEntered.signal()
            try? await releaseLimboRemove.wait()
          }
        }

        let unlistenTask = Task {
          try await client.unlisten(token: token1)
        }
        try await limboRemoveEntered.wait()

        // Interleave a re-listen to the same query (reusing targetID 2) while limbo removal awaits.
        let token2 = try await client.listen(to: colQuery)
        await releaseLimboRemove.signal()
        try await unlistenTask.value

        let ops = target2Ops.withLock { $0 }
        XCTAssertEqual(
          ops.last, .addTarget(2),
          "Late removeTarget(2) must not follow re-listen addTarget(2); ops=\(ops)"
        )

        await transport.setSendHook(nil)
        try await client.unlisten(token: token2)
      }
    }
  }

  func testP1_17c_WatchReconnectMidFlushRemovedLimboTargetsSkipsStaleRemovals() async throws {
    try await withAuditTimeout(
      seconds: 3.0,
      description: "P1-17c reconnect mid-flushRemovedLimboTargets"
    ) {
      let transport = AuditControllableTransport(supportsAutoReconnect: false)
      let client = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      try await pass2WithClientCleanup(client) {
        // Put two documents into limbo (limbo target IDs 1 and 3) on targetID 2.
        try await client.applyRemoteDocuments(
          [
            pass2MakeFoundDoc("col/a", fields: ["v": .integer(1)], versionSeconds: 5),
            pass2MakeFoundDoc("col/b", fields: ["v": .integer(2)], versionSeconds: 5),
          ],
          snapshotVersion: Timestamp(seconds: 5, nanoseconds: 0)
        )

        let colQuery = Query(path: ResourcePath(["col"]))
        let token = try await client.listen(to: colQuery)
        guard let stream1 = await transport.latestBidiStream(forPath: pass2ListenPath) else {
          XCTFail("Expected Watch stream #1")
          return
        }
        let stream1ID = stream1.id

        stream1.push(.message(pass2EncodeTargetChange(typeRaw: 1, targetIDs: [2])))
        stream1.push(.message(pass2EncodeTargetChange(typeRaw: 3, targetIDs: [2])))
        stream1.push(
          .message(
            pass2EncodeTargetChange(
              typeRaw: 0,
              targetIDs: [],
              readTime: Timestamp(seconds: 10, nanoseconds: 0)
            )
          )
        )

        let bothLimboSent = await pass2PollUntil {
          let ops = (await transport.sentPayloadsByPath[pass2ListenPath] ?? [])
            .map(pass2DecodeListenWireOp)
          return ops.contains(.addTarget(1)) && ops.contains(.addTarget(3))
        }
        XCTAssertTrue(bothLimboSent, "Expected limbo targets 1 and 3 to be sent on stream #1")

        // Intercept the first limbo removeTarget on stream #1 and record all ops per stream ID.
        let firstRemoveEntered = Pass2AsyncGate()
        let releaseFirstRemove = Pass2AsyncGate()
        let pausedFirst = Pass2LockBox<Bool>(false)
        let opsByStreamID = Pass2LockBox<[Int: [Pass2ListenWireOp]]>([:])
        await transport.setSendHook { streamID, path, data in
          guard path == pass2ListenPath else { return }
          let op = pass2DecodeListenWireOp(data)
          opsByStreamID.withLock { $0[streamID, default: []].append(op) }
          if streamID == stream1ID && (op == .removeTarget(1) || op == .removeTarget(3)) {
            let shouldPause = pausedFirst.withLock { flag -> Bool in
              if !flag {
                flag = true
                return true
              }
              return false
            }
            if shouldPause {
              await firstRemoveEntered.signal()
              try? await releaseFirstRemove.wait()
            }
          }
        }

        // Delete both docs so `emitLocalDocChanges` enters `flushRemovedLimboTargets([1, 3])`.
        let writeTask = Task {
          _ = try await client.write([
            .delete(key: DocumentKey(canonical: "col/a"), precondition: .none),
            .delete(key: DocumentKey(canonical: "col/b"), precondition: .none),
          ])
        }
        try await firstRemoveEntered.wait()

        // Close stream #1 and open a fresh Watch stream #2 mid-loop.
        try await client.disableNetwork()
        try await client.enableNetwork()

        guard let stream2 = await transport.latestBidiStream(forPath: pass2ListenPath),
              stream2.id != stream1ID
        else {
          XCTFail("Expected a new Watch stream #2 after disableNetwork/enableNetwork")
          await releaseFirstRemove.signal()
          _ = try? await writeTask.value
          return
        }
        let stream2ID = stream2.id

        // Resume the old `flushRemovedLimboTargets` loop.
        await releaseFirstRemove.signal()
        _ = try await writeTask.value

        let stream2Ops = opsByStreamID.withLock { $0[stream2ID] ?? [] }
        XCTAssertFalse(
          stream2Ops.contains(.removeTarget(1)) || stream2Ops.contains(.removeTarget(3)),
          "Stale limbo removeTarget sent onto replacement Watch stream #2; ops=\(stream2Ops)"
        )

        await transport.setSendHook(nil)
        try await client.unlisten(token: token)
      }
    }
  }

  // MARK: - P1-18 (CE-03): One-Shot Server Reads Detach Listener Before Resolving

  func testP1_18_OneShotServerReadsDetachTemporaryListenerBeforeResolving() async throws {
    try await withAuditTimeout(seconds: 3.0, description: "P1-18 one-shot server read detach") {
      let transport = AuditControllableTransport(supportsAutoReconnect: false)
      let client = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .memory(eagerGC: true),
        transport: transport
      )
      try await pass2WithClientCleanup(client) {
        let docKey = DocumentKey(canonical: "items/d1")
        let docQuery = Query(path: docKey.path)
        let colQuery = Query(path: ResourcePath(["items"]))

        // Auto-respond to Watch `removeTarget` with `REMOVE` and to every `addTarget` with a
        // monotonically increasing `rev` so a second server read that reaches Watch sees rev 2.
        let revCounter = Pass2LockBox<Int64>(0)
        await transport.setSendHook { [weak transport] _, path, data in
          guard path == pass2ListenPath,
                let stream = await transport?.latestBidiStream(forPath: pass2ListenPath)
          else {
            return
          }
          switch pass2DecodeListenWireOp(data) {
          case let .removeTarget(tid):
            stream.push(.message(pass2EncodeTargetChange(typeRaw: 2, targetIDs: [tid])))
          case let .addTarget(tid):
            let rev = revCounter.withLock { val -> Int64 in
              val += 1
              return val
            }
            stream.push(.message(pass2EncodeTargetChange(typeRaw: 1, targetIDs: [tid])))
            if let docBytes = try? pass2EncodeDocumentChange(
              key: "items/d1",
              fields: ["rev": .integer(rev)],
              versionSeconds: 100 + rev,
              targetIDs: [tid]
            ) {
              stream.push(.message(docBytes))
            }
            stream.push(
              .message(
                pass2EncodeTargetChange(
                  typeRaw: 3,
                  targetIDs: [tid],
                  resumeToken: Data("tok-\(rev)".utf8)
                )
              )
            )
            stream.push(
              .message(
                pass2EncodeTargetChange(
                  typeRaw: 0,
                  targetIDs: [],
                  readTime: Timestamp(seconds: 100 + rev, nanoseconds: 0)
                )
              )
            )
          case .other:
            break
          }
        }

        // 1. `startGetDocument(source: .server)` must detach its temporary listener BEFORE invoking
        //    the caller callback, and an immediate second `.server` read must receive rev 2.
        let doc1DetachedBeforeCallback = Pass2LockBox<Bool?>(nil)
        let doc1Rev = Pass2LockBox<Int64?>(nil)
        let doc1Gate = Pass2AsyncGate()
        await client.startGetDocument(key: docKey, source: .server) { res in
          if #available(macOS 14.0, iOS 17.0, tvOS 17.0, watchOS 10.0, *) {
            let detached = client.assumeIsolated { isolated in
              isolated.activeTargetData(for: docQuery.toTarget()) == nil
            }
            doc1DetachedBeforeCallback.withLock { $0 = detached }
          }
          if case let .success(tuple) = res,
             case let .integer(v) = tuple.document.data.value(for: FieldPath(["rev"])) {
            doc1Rev.withLock { $0 = v }
          }
          Task { await doc1Gate.signal() }
        }
        try await doc1Gate.wait()
        XCTAssertEqual(doc1Rev.withLock { $0 }, 1)
        XCTAssertEqual(
          doc1DetachedBeforeCallback.withLock { $0 }, true,
          "getDocument(source: .server) must detach listener synchronously before resolving"
        )

        let doc2 = try await client.getDocument(key: docKey, source: .server)
        XCTAssertEqual(
          doc2.document.data.value(for: FieldPath(["rev"])), .integer(2),
          "Back-to-back getDocument(source: .server) must hit the server and return rev 2"
        )

        // 2. Same contract for `startGetDocuments(source: .server)` + back-to-back `getDocuments`.
        let col1DetachedBeforeCallback = Pass2LockBox<Bool?>(nil)
        let col1Rev = Pass2LockBox<Int64?>(nil)
        let col1Gate = Pass2AsyncGate()
        await client.startGetDocuments(query: colQuery, source: .server) { res in
          if #available(macOS 14.0, iOS 17.0, tvOS 17.0, watchOS 10.0, *) {
            let detached = client.assumeIsolated { isolated in
              isolated.activeTargetData(for: colQuery.toTarget()) == nil
            }
            col1DetachedBeforeCallback.withLock { $0 = detached }
          }
          if case let .success(snap) = res,
             let first = snap.documents.first,
             case let .integer(v) = first.data.value(for: FieldPath(["rev"])) {
            col1Rev.withLock { $0 = v }
          }
          Task { await col1Gate.signal() }
        }
        try await col1Gate.wait()
        XCTAssertEqual(col1Rev.withLock { $0 }, 3)
        XCTAssertEqual(
          col1DetachedBeforeCallback.withLock { $0 }, true,
          "getDocuments(source: .server) must detach listener synchronously before resolving"
        )

        let col2 = try await client.getDocuments(query: colQuery, source: .server)
        XCTAssertEqual(
          col2.documents.first?.data.value(for: FieldPath(["rev"])), .integer(4),
          "Back-to-back getDocuments(source: .server) must hit the server and return rev 4"
        )

        await transport.setSendHook(nil)
      }
    }
  }

  // MARK: - P1-20 (CE-05): loadBundle Preserves Live Unpersisted Active TargetData

  private static func makeNamedQueryBundle(bundleID: String,
                                           queryName: String,
                                           readTimeRFC3339: String) -> Data {
    let meta =
      "{\"metadata\":{\"id\":\"\(bundleID)\",\"createTime\":\"\(readTimeRFC3339)\","
        + "\"version\":1,\"totalDocuments\":0,\"totalBytes\":0}}"
    let namedQuery =
      "{\"namedQuery\":{\"name\":\"\(queryName)\",\"bundledQuery\":{"
        + "\"parent\":\"projects/p/databases/(default)/documents\","
        + "\"structuredQuery\":{\"from\":[{\"collectionId\":\"col\"}]},"
        + "\"limitType\":\"FIRST\"},\"readTime\":\"\(readTimeRFC3339)\"}}"
    return pass2FrameBundle([meta, namedQuery])
  }

  private static func setupThrottledLiveTarget(dbURL: URL) async throws -> (
    FirestoreClient,
    MockFirestoreTransport,
    Query,
    Int32
  ) {
    let transport = MockFirestoreTransport()
    let client = try FirestoreClient(
      databaseID: pass2DefaultDB,
      persistenceMode: .sqlite(fileURL: dbURL),
      transport: transport
    )
    let query = Query(path: ResourcePath(["col"]))
    let token = try await client.listen(to: query)
    guard let stream = await transport.latestStream(forPath: pass2ListenPath) else {
      throw EngineError.failedPrecondition("Expected Watch stream")
    }

    // T100 / R100 with document col/d1 -> persisted to SQLite targetCache.
    await stream.pushAndWaitProcessed(.message(pass2EncodeTargetChange(typeRaw: 1, targetIDs: [2])))
    try await stream.pushAndWaitProcessed(
      .message(
        pass2EncodeDocumentChange(
          key: "col/d1",
          fields: ["v": .integer(1)],
          versionSeconds: 100,
          targetIDs: [2]
        )
      )
    )
    await stream.pushAndWaitProcessed(
      .message(
        pass2EncodeTargetChange(typeRaw: 3, targetIDs: [2], resumeToken: Data("R100".utf8))
      )
    )
    await stream.pushAndWaitProcessed(
      .message(
        pass2EncodeTargetChange(
          typeRaw: 0,
          targetIDs: [],
          readTime: Timestamp(seconds: 100, nanoseconds: 0)
        )
      )
    )

    // T200 / R200 with 0 doc changes and delta = 100s (< 300s throttle): updates in-memory
    // `activeTargetDataByID[2]` while disk `targetCache` remains at T100 / R100.
    await stream.pushAndWaitProcessed(
      .message(
        pass2EncodeTargetChange(
          typeRaw: 0,
          targetIDs: [],
          resumeToken: Data("R200".utf8),
          readTime: Timestamp(seconds: 200, nanoseconds: 0)
        )
      )
    )

    let liveBefore = await client.pass2ActiveTargetData(for: query.toTarget())
    XCTAssertEqual(liveBefore?.snapshotVersion, Timestamp(seconds: 200, nanoseconds: 0))
    XCTAssertEqual(liveBefore?.resumeToken, Data("R200".utf8))
    return (client, transport, query, token)
  }

  func testP1_20_LoadBundleDoesNotOverwriteLiveUnpersistedActiveTargetData() async throws {
    try await withAuditTimeout(
      seconds: 3.0,
      description: "P1-20 loadBundle live target preservation"
    ) {
      // Sub-case A: bundle readTime T50 (< disk T100 < live T200) must not revert live T200/R200
      // back to stale disk T100/R100.
      let dbURL1 = makeAuditTempSQLiteURL(prefix: "p1-20-t50")
      defer { try? FileManager.default.removeItem(at: dbURL1) }
      let (client1, _, query1, token1) = try await Self.setupThrottledLiveTarget(dbURL: dbURL1)
      try await pass2WithClientCleanup(client1) {
        let bundle50 = Self.makeNamedQueryBundle(
          bundleID: "b-t50",
          queryName: "q-t50",
          readTimeRFC3339: "1970-01-01T00:00:50Z"
        )
        _ = try await client1.loadBundle(bundle50)
        let liveAfter50 = await client1.pass2ActiveTargetData(for: query1.toTarget())
        XCTAssertEqual(
          liveAfter50?.snapshotVersion, Timestamp(seconds: 200, nanoseconds: 0),
          "Older T50 bundle must not revert live unpersisted snapshotVersion T200 to disk T100"
        )
        XCTAssertEqual(
          liveAfter50?.resumeToken, Data("R200".utf8),
          "Older T50 bundle must not overwrite live resumeToken R200 with stale disk R100"
        )
        try await client1.unlisten(token: token1)
      }

      // Sub-case B: bundle readTime T150 (disk T100 < T150 < live T200) must not treat the bundle
      // as newer than the active T200 target, erase R200, or wipe persisted target_documents.
      let dbURL2 = makeAuditTempSQLiteURL(prefix: "p1-20-t150")
      defer { try? FileManager.default.removeItem(at: dbURL2) }
      let (client2, _, query2, token2) = try await Self.setupThrottledLiveTarget(dbURL: dbURL2)
      try await pass2WithClientCleanup(client2) {
        let bundle150 = Self.makeNamedQueryBundle(
          bundleID: "b-t150",
          queryName: "q-t150",
          readTimeRFC3339: "1970-01-01T00:02:30Z"
        )
        _ = try await client2.loadBundle(bundle150)
        let liveAfter150 = await client2.pass2ActiveTargetData(for: query2.toTarget())
        XCTAssertEqual(
          liveAfter150?.snapshotVersion, Timestamp(seconds: 200, nanoseconds: 0),
          "T150 bundle (< live T200) must not downgrade live snapshotVersion to T150"
        )
        XCTAssertEqual(
          liveAfter150?.resumeToken, Data("R200".utf8),
          "T150 bundle (< live T200) must not erase live resumeToken R200"
        )
        let matchingKeys = try await client2.pass2TargetCacheMatchingKeys(forTargetID: 2)
        XCTAssertEqual(
          matchingKeys, [DocumentKey(canonical: "col/d1")],
          "T150 bundle (< live T200) must not wipe persisted matching keys for active target 2"
        )
        try await client2.unlisten(token: token2)
      }
    }
  }

  // MARK: - P2-13 (MB-06): BundleReader Wraps External Errors into BundleError.invalidFormat

  private func assertThrowsBundleInvalidFormat(_ label: String,
                                               _ block: () throws -> Void,
                                               file: StaticString = #filePath,
                                               line: UInt = #line) {
    do {
      try block()
      XCTFail("[\(label)] Expected BundleError.invalidFormat but succeeded", file: file, line: line)
    } catch BundleError.invalidFormat {
      // Expected
    } catch {
      XCTFail(
        "[\(label)] Expected BundleError.invalidFormat, got \(type(of: error)): \(error)",
        file: file,
        line: line
      )
    }
  }

  func testP2_13_BundleReaderWrapsMalformedJSONWrongDatabaseAndBadPaths() {
    let reader = BundleReader(databaseID: DatabaseID(projectID: "proj-a", databaseID: "(default)"))
    let metaZero =
      #"{"metadata":{"id":"b1","createTime":"2026-01-01T00:00:00Z","#
        + #""version":1,"totalDocuments":0,"totalBytes":0}}"#
    let metaOne =
      #"{"metadata":{"id":"b1","createTime":"2026-01-01T00:00:00Z","#
        + #""version":1,"totalDocuments":1,"totalBytes":0}}"#

    // 1. Malformed JSON (currently leaks NSCocoaErrorDomain 3840)
    assertThrowsBundleInvalidFormat("malformed JSON") {
      _ = try reader.parse(pass2FrameBundle(["{not valid json"]))
    }

    // 2a. Wrong-database document name in documentMetadata (currently leaks SerializerError)
    let wrongDBMeta =
      #"{"documentMetadata":{"name":"projects/proj-b/databases/(default)/documents/col/d1","#
        + #""readTime":"2026-01-01T00:00:00Z","exists":false}}"#
    assertThrowsBundleInvalidFormat("wrong-db documentMetadata") {
      _ = try reader.parse(pass2FrameBundle([metaOne, wrongDBMeta]))
    }

    // 2b. Wrong-database document name in document payload (currently leaks SerializerError)
    let okDocMeta =
      #"{"documentMetadata":{"name":"projects/proj-a/databases/(default)/documents/col/d1","#
        + #""readTime":"2026-01-01T00:00:00Z","exists":true}}"#
    let wrongDBDoc =
      #"{"document":{"name":"projects/proj-b/databases/(default)/documents/col/d1","#
        + #""updateTime":"2026-01-01T00:00:00Z","fields":{}}}"#
    assertThrowsBundleInvalidFormat("wrong-db document") {
      _ = try reader.parse(pass2FrameBundle([metaOne, okDocMeta, wrongDBDoc]))
    }

    // 3a. Bad ResourcePath (`//`) in bundledQuery.parent (currently leaks PathError)
    let badParentNQ =
      #"{"namedQuery":{"name":"q1","readTime":"2026-01-01T00:00:00Z","bundledQuery":{"#
        + #""parent":"projects/proj-a/databases/(default)/documents/col//bad","#
        + #""structuredQuery":{"from":[{"collectionId":"sub"}]}}}}"#
    assertThrowsBundleInvalidFormat("bad bundledQuery.parent ResourcePath") {
      _ = try reader.parse(pass2FrameBundle([metaZero, badParentNQ]))
    }

    // 3b. Bad ResourcePath (`//`) in referenceValue (currently leaks PathError)
    let badRefDoc =
      #"{"document":{"name":"projects/proj-a/databases/(default)/documents/col/d1","#
        + #""updateTime":"2026-01-01T00:00:00Z","fields":{"r":{"#
        + #""referenceValue":"projects/proj-a/databases/(default)/documents/col//bad"}}}}"#
    assertThrowsBundleInvalidFormat("bad referenceValue ResourcePath") {
      _ = try reader.parse(pass2FrameBundle([metaOne, okDocMeta, badRefDoc]))
    }

    // 4a. Bad FieldPath (`a..b`) in orderBy (currently leaks PathError)
    let badOrderByNQ =
      #"{"namedQuery":{"name":"q2","readTime":"2026-01-01T00:00:00Z","bundledQuery":{"#
        + #""parent":"projects/proj-a/databases/(default)/documents","#
        + #""structuredQuery":{"from":[{"collectionId":"col"}],"#
        + #""orderBy":[{"field":{"fieldPath":"a..b"},"direction":"ASCENDING"}]}}}}"#
    assertThrowsBundleInvalidFormat("bad orderBy FieldPath") {
      _ = try reader.parse(pass2FrameBundle([metaZero, badOrderByNQ]))
    }

    // 4b. Bad FieldPath (`a..b`) in unaryFilter (currently leaks PathError)
    let badUnaryNQ =
      #"{"namedQuery":{"name":"q3","readTime":"2026-01-01T00:00:00Z","bundledQuery":{"#
        + #""parent":"projects/proj-a/databases/(default)/documents","#
        + #""structuredQuery":{"from":[{"collectionId":"col"}],"where":{"unaryFilter":{"#
        + #""op":"IS_NULL","field":{"fieldPath":"a..b"}}}}}}}"#
    assertThrowsBundleInvalidFormat("bad unaryFilter FieldPath") {
      _ = try reader.parse(pass2FrameBundle([metaZero, badUnaryNQ]))
    }

    // 4c. Bad FieldPath (`a..b`) in fieldFilter (currently leaks PathError)
    let badFieldFilterNQ =
      #"{"namedQuery":{"name":"q4","readTime":"2026-01-01T00:00:00Z","bundledQuery":{"#
        + #""parent":"projects/proj-a/databases/(default)/documents","#
        + #""structuredQuery":{"from":[{"collectionId":"col"}],"where":{"fieldFilter":{"#
        + #""op":"EQUAL","field":{"fieldPath":"a..b"},"value":{"integerValue":"1"}}}}}}}"#
    assertThrowsBundleInvalidFormat("bad fieldFilter FieldPath") {
      _ = try reader.parse(pass2FrameBundle([metaZero, badFieldFilterNQ]))
    }
  }

  // MARK: - P2-14 (MB-07): BundleReader Rejects Invalid GeoPoints

  private func makeSingleFieldBundle(fieldJSON: String) -> Data {
    let meta =
      #"{"metadata":{"id":"b1","createTime":"2026-01-01T00:00:00Z","#
        + #""version":1,"totalDocuments":1,"totalBytes":0}}"#
    let docMeta =
      #"{"documentMetadata":{"name":"projects/p/databases/(default)/documents/col/d1","#
        + #""readTime":"2026-01-01T00:00:00Z","exists":true}}"#
    let doc =
      #"{"document":{"name":"projects/p/databases/(default)/documents/col/d1","#
        + #""updateTime":"2026-01-01T00:00:00Z","fields":{"val":"#
        + fieldJSON + "}}}"
    return pass2FrameBundle([meta, docMeta, doc])
  }

  func testP2_14_BundleReaderRejectsNonFiniteAndOutOfBoundsGeoPoints() throws {
    let reader = BundleReader(databaseID: pass2DefaultDB)
    let invalidGeoPoints: [(String, String)] = [
      ("NaN latitude", #"{"geoPointValue":{"latitude":"NaN","longitude":0}}"#),
      ("Infinity latitude", #"{"geoPointValue":{"latitude":"Infinity","longitude":0}}"#),
      ("-Infinity longitude", #"{"geoPointValue":{"latitude":0,"longitude":"-Infinity"}}"#),
      ("latitude 999", #"{"geoPointValue":{"latitude":999,"longitude":0}}"#),
      ("latitude -90.1", #"{"geoPointValue":{"latitude":-90.1,"longitude":0}}"#),
      ("longitude -181", #"{"geoPointValue":{"latitude":0,"longitude":-181}}"#),
      ("longitude 180.5", #"{"geoPointValue":{"latitude":0,"longitude":180.5}}"#),
    ]

    for (label, json) in invalidGeoPoints {
      assertThrowsBundleInvalidFormat(label) {
        _ = try reader.parse(makeSingleFieldBundle(fieldJSON: json))
      }
    }

    // Valid boundary coordinates must still decode cleanly.
    let valid = try reader.parse(
      makeSingleFieldBundle(fieldJSON: #"{"geoPointValue":{"latitude":-90,"longitude":180}}"#)
    )
    XCTAssertEqual(
      valid.documents.first?.data.value(for: FieldPath(["val"])),
      .geoPoint(GeoPoint(latitude: -90, longitude: 180))
    )
  }

  // MARK: - P2-15 (MB-08): BundleReader Rejects Int64 Underflow & Lossy Floats

  func testP2_15_BundleReaderRejectsInt64MinUnderflowAndLossyFloatIntegers() throws {
    let reader = BundleReader(databaseID: pass2DefaultDB)
    let invalidInts: [(String, String)] = [
      ("Int64.min - 1", #"{"integerValue":-9223372036854775809}"#),
      ("Int64.min - 192", #"{"integerValue":-9223372036854776000}"#),
      ("lossy float > 2^53", #"{"integerValue":9007199254740993.0}"#),
      ("Int64.max + 1", #"{"integerValue":9223372036854775808}"#),
    ]

    for (label, json) in invalidInts {
      assertThrowsBundleInvalidFormat(label) {
        _ = try reader.parse(makeSingleFieldBundle(fieldJSON: json))
      }
    }

    // Valid exact Int64 boundaries must still succeed.
    let validMin = try reader.parse(
      makeSingleFieldBundle(fieldJSON: #"{"integerValue":"-9223372036854775808"}"#)
    )
    XCTAssertEqual(
      validMin.documents.first?.data.value(for: FieldPath(["val"])),
      .integer(Int64.min)
    )
    let validMax = try reader.parse(
      makeSingleFieldBundle(fieldJSON: #"{"integerValue":"9223372036854775807"}"#)
    )
    XCTAssertEqual(
      validMax.documents.first?.data.value(for: FieldPath(["val"])),
      .integer(Int64.max)
    )
  }

  // MARK: - P2-16 (MB-09): BundleReader Vector Map Fallback Parity

  func testP2_16_BundleReaderDecodesMalformedOrExtraFieldVectorMapsAsPlainMaps() throws {
    let reader = BundleReader(databaseID: pass2DefaultDB)

    // 1. Extra sibling key alongside __type__/__vector__ -> keep as `.map`, preserving `extra`.
    let extraFieldJSON =
      #"{"mapValue":{"fields":{"__type__":{"stringValue":"__vector__"},"#
        + #""value":{"arrayValue":{"values":[{"doubleValue":1.0}]}},"#
        + #""extra":{"stringValue":"x"}}}}"#
    let parsedExtra = try reader.parse(makeSingleFieldBundle(fieldJSON: extraFieldJSON))
    XCTAssertEqual(
      parsedExtra.documents.first?.data.value(for: FieldPath(["val"])),
      .map([
        RawUTF8Key("__type__"): .string("__vector__"),
        RawUTF8Key("value"): .array([.double(1.0)]),
        RawUTF8Key("extra"): .string("x"),
      ])
    )

    // 2. Non-array `value` -> must fall back to `.map` instead of throwing.
    let nonArrayJSON =
      #"{"mapValue":{"fields":{"__type__":{"stringValue":"__vector__"},"#
        + #""value":{"stringValue":"not-array"}}}}"#
    let parsedNonArray = try reader.parse(makeSingleFieldBundle(fieldJSON: nonArrayJSON))
    XCTAssertEqual(
      parsedNonArray.documents.first?.data.value(for: FieldPath(["val"])),
      .map([
        RawUTF8Key("__type__"): .string("__vector__"),
        RawUTF8Key("value"): .string("not-array"),
      ])
    )

    // 3. Non-numeric element inside `value` array -> must fall back to `.map`.
    let nonNumericElemJSON =
      #"{"mapValue":{"fields":{"__type__":{"stringValue":"__vector__"},"#
        + #""value":{"arrayValue":{"values":[{"stringValue":"bad"}]}}}}}"#
    let parsedNonNumeric = try reader.parse(makeSingleFieldBundle(fieldJSON: nonNumericElemJSON))
    XCTAssertEqual(
      parsedNonNumeric.documents.first?.data.value(for: FieldPath(["val"])),
      .map([
        RawUTF8Key("__type__"): .string("__vector__"),
        RawUTF8Key("value"): .array([.string("bad")]),
      ])
    )

    // 4. Well-formed 2-key vector map still decodes as `.vector`.
    let validVecJSON =
      #"{"mapValue":{"fields":{"__type__":{"stringValue":"__vector__"},"#
        + #""value":{"arrayValue":{"values":[{"doubleValue":1.5},{"integerValue":"2"}]}}}}}"#
    let parsedVec = try reader.parse(makeSingleFieldBundle(fieldJSON: validVecJSON))
    XCTAssertEqual(
      parsedVec.documents.first?.data.value(for: FieldPath(["val"])),
      .vector(VectorValue([1.5, 2.0]))
    )
  }

  // MARK: - P2-17 (MB-10): BundleReader metadata.version & Omitted compositeFilter.filters

  func testP2_17_BundleReaderValidatesMetadataVersionAndAllowsOmittedCompositeFilters() throws {
    let reader = BundleReader(databaseID: pass2DefaultDB)

    // 1. Missing metadata.version must be rejected.
    let missingVersion =
      #"{"metadata":{"id":"b-missing-ver","createTime":"2026-01-01T00:00:00Z","#
        + #""totalDocuments":0,"totalBytes":0}}"#
    assertThrowsBundleInvalidFormat("missing metadata.version") {
      _ = try reader.parse(pass2FrameBundle([missingVersion]))
    }

    // 2. Negative metadata.version must be rejected.
    let negativeVersion =
      #"{"metadata":{"id":"b-neg-ver","version":-1,"createTime":"2026-01-01T00:00:00Z","#
        + #""totalDocuments":0,"totalBytes":0}}"#
    assertThrowsBundleInvalidFormat("negative metadata.version") {
      _ = try reader.parse(pass2FrameBundle([negativeVersion]))
    }

    // 3. Proto3 JSON compositeFilter omitting empty "filters" array must succeed.
    let validMeta =
      #"{"metadata":{"id":"b-proto3","version":1,"createTime":"2026-01-01T00:00:00Z","#
        + #""totalDocuments":0,"totalBytes":0}}"#
    let emptyAndNQ =
      #"{"namedQuery":{"name":"empty-and","readTime":"2026-01-01T00:00:00Z","bundledQuery":{"#
        + #""parent":"projects/p/databases/(default)/documents","structuredQuery":{"#
        + #""from":[{"collectionId":"col"}],"where":{"compositeFilter":{"op":"AND"}}}}}}"#
    let emptyOrNQ =
      #"{"namedQuery":{"name":"empty-or","readTime":"2026-01-01T00:00:00Z","bundledQuery":{"#
        + #""parent":"projects/p/databases/(default)/documents","structuredQuery":{"#
        + #""from":[{"collectionId":"col"}],"where":{"compositeFilter":{"op":"OR"}}}}}}"#
    let parsed = try reader.parse(pass2FrameBundle([validMeta, emptyAndNQ, emptyOrNQ]))
    XCTAssertEqual(parsed.namedQueries.count, 2)
    XCTAssertEqual(parsed.namedQueries[0].bundledQuery.target.filters, [])
    XCTAssertEqual(parsed.namedQueries[1].bundledQuery.target.filters, [.or([])])

    // 4. Non-array "filters" when present must still fail.
    let badFiltersNQ =
      #"{"namedQuery":{"name":"bad-filters","readTime":"2026-01-01T00:00:00Z","bundledQuery":{"#
        + #""parent":"projects/p/databases/(default)/documents","structuredQuery":{"#
        + #""from":[{"collectionId":"col"}],"where":{"compositeFilter":{"#
        + #""op":"AND","filters":"not-an-array"}}}}}}"#
    assertThrowsBundleInvalidFormat("non-array compositeFilter.filters") {
      _ = try reader.parse(pass2FrameBundle([validMeta, badFiltersNQ]))
    }
  }

  // MARK: - P2-18 (CE-06): notifySnapshotsInSync Fires Synchronously Before Watch Sends

  func testP2_18_NotifySnapshotsInSyncFiresSynchronouslyBeforeSuspendedWatchSends() async throws {
    try await withAuditTimeout(
      seconds: 3.0,
      description: "P2-18 snapshotsInSync before suspended Watch ws.send"
    ) {
      let transport = AuditControllableTransport(supportsAutoReconnect: false)
      let client = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      try await pass2WithClientCleanup(client) {
        try await client.applyRemoteDocuments(
          [pass2MakeFoundDoc("col/limbo", fields: ["v": .integer(1)], versionSeconds: 5)],
          snapshotVersion: Timestamp(seconds: 5, nanoseconds: 0)
        )

        let colQuery = Query(path: ResourcePath(["col"]))
        let listenToken = try await client.listen(to: colQuery, includeMetadataChanges: true)
        guard let stream = await transport.latestBidiStream(forPath: pass2ListenPath) else {
          XCTFail("Expected Watch stream")
          return
        }

        let inSyncCount = Pass2LockBox<Int>(0)
        let inSyncToken = try await client.addSnapshotsInSyncListener {
          inSyncCount.withLock { $0 += 1 }
        }
        // Reset after initial registration invocation.
        inSyncCount.withLock { $0 = 0 }

        // Path 1 (`commitWatchSnapshot`): suspend `ws.send(addTarget(1))` for limbo doc.
        let limboAddEntered = Pass2AsyncGate()
        let releaseLimboAdd = Pass2AsyncGate()
        await transport.setSendHook { _, path, data in
          guard path == pass2ListenPath,
                pass2DecodeListenWireOp(data) == .addTarget(1)
          else { return }
          await limboAddEntered.signal()
          try? await releaseLimboAdd.wait()
        }

        stream.push(.message(pass2EncodeTargetChange(typeRaw: 1, targetIDs: [2])))
        try stream.push(
          .message(
            pass2EncodeDocumentChange(
              key: "col/serverDoc",
              fields: ["v": .integer(2)],
              versionSeconds: 10,
              targetIDs: [2]
            )
          )
        )
        stream.push(.message(pass2EncodeTargetChange(typeRaw: 3, targetIDs: [2])))
        stream.push(
          .message(
            pass2EncodeTargetChange(
              typeRaw: 0,
              targetIDs: [],
              readTime: Timestamp(seconds: 10, nanoseconds: 0)
            )
          )
        )

        try await limboAddEntered.wait()
        XCTAssertEqual(
          inSyncCount.withLock { $0 }, 1,
          "commitWatchSnapshot must fire snapshotsInSync before awaiting Watch ws.send"
        )
        await releaseLimboAdd.signal()

        // Wait for limbo send to finish before testing Path 2 (`emitLocalDocChanges`).
        try await Task.sleep(nanoseconds: 20_000_000)
        inSyncCount.withLock { $0 = 0 }

        // Path 2 (`emitLocalDocChanges`): suspend `ws.send(removeTarget(1))` on local delete.
        let limboRemoveEntered = Pass2AsyncGate()
        let releaseLimboRemove = Pass2AsyncGate()
        await transport.setSendHook { _, path, data in
          guard path == pass2ListenPath,
                pass2DecodeListenWireOp(data) == .removeTarget(1)
          else { return }
          await limboRemoveEntered.signal()
          try? await releaseLimboRemove.wait()
        }

        let deleteTask = Task {
          _ = try await client.write([
            .delete(key: DocumentKey(canonical: "col/limbo"), precondition: .none),
          ])
        }
        try await limboRemoveEntered.wait()
        XCTAssertEqual(
          inSyncCount.withLock { $0 }, 1,
          "emitLocalDocChanges must fire snapshotsInSync before awaiting Watch ws.send"
        )
        await releaseLimboRemove.signal()
        _ = try await deleteTask.value

        await transport.setSendHook(nil)
        try await client.removeSnapshotsInSyncListener(token: inSyncToken)
        try await client.unlisten(token: listenToken)
      }
    }
  }

  // MARK: - P2-19 (CE-07): Upgrading Cache-Only View on Already-Current Shared Target

  func testP2_19_UpgradingCacheOnlyViewToAlreadyCurrentSharedTargetNotifiesCacheListener()
    async throws {
    try await withAuditTimeout(
      seconds: 3.0,
      description: "P2-19 cache-only view upgrade delivery"
    ) {
      let transport = MockFirestoreTransport()
      let client = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      try await pass2WithClientCleanup(client) {
        // Mirror queries sharing the same `Target` (orderBy score DESC, __name__ DESC, limit 2).
        let mirrorServerQuery = Query(
          path: ResourcePath(["items"]),
          orderBy: [OrderBy(field: FieldPath(["score"]), direction: .descending)],
          limit: 2,
          limitType: .first
        )
        let upgradedQuery = Query(
          path: ResourcePath(["items"]),
          orderBy: [OrderBy(field: FieldPath(["score"]), direction: .ascending)],
          limit: 2,
          limitType: .last
        )
        XCTAssertEqual(mirrorServerQuery.toTarget(), upgradedQuery.toTarget())
        XCTAssertNotEqual(mirrorServerQuery, upgradedQuery)

        let tokA = try await client.listen(to: mirrorServerQuery, source: .default)
        guard let stream = await transport.latestStream(forPath: pass2ListenPath) else {
          XCTFail("Expected Watch stream")
          return
        }
        await stream.pushAndWaitProcessed(
          .message(pass2EncodeTargetChange(typeRaw: 1, targetIDs: [2]))
        )
        try await stream.pushAndWaitProcessed(
          .message(
            pass2EncodeDocumentChange(
              key: "items/a",
              fields: ["score": .integer(10)],
              versionSeconds: 10,
              targetIDs: [2]
            )
          )
        )
        await stream.pushAndWaitProcessed(
          .message(
            pass2EncodeTargetChange(typeRaw: 3, targetIDs: [2], resumeToken: Data("r1".utf8))
          )
        )
        await stream.pushAndWaitProcessed(
          .message(
            pass2EncodeTargetChange(
              typeRaw: 0,
              targetIDs: [],
              readTime: Timestamp(seconds: 10, nanoseconds: 0)
            )
          )
        )

        // Attach a `.cache` listener with `includeMetadataChanges: true` to the mirror query.
        let cacheSnaps = Pass2LockBox<[ViewSnapshot]>([])
        let cacheTok = try await client.listen(
          to: upgradedQuery,
          includeMetadataChanges: true,
          source: .cache
        ) { res in
          if case let .success(snap) = res {
            cacheSnaps.withLock { $0.append(snap) }
          }
        }
        XCTAssertEqual(cacheSnaps.withLock { $0.count }, 1)
        XCTAssertEqual(cacheSnaps.withLock { $0.first?.isFromCache }, true)

        // Upgrade the cache-only view by attaching a `.default` listener sharing current target 2.
        let defaultTok = try await client.listen(
          to: upgradedQuery,
          includeMetadataChanges: true,
          source: .default
        )

        let delivered = cacheSnaps.withLock { $0 }
        XCTAssertEqual(
          delivered.count, 2,
          "Cache listener with includeMetadataChanges must get isFromCache: true -> false update"
        )
        XCTAssertEqual(delivered.last?.isFromCache, false)

        try await client.unlisten(token: defaultTok)
        try await client.unlisten(token: cacheTok)
        try await client.unlisten(token: tokA)
      }
    }
  }

  // MARK: - P2-20 (CE-09): Background Timers in Incompatible Modes & deinit Cancellation

  func testP2_20_BackgroundMaintenanceTimersRespectPersistenceModeAndCancelOnDeinit() async throws {
    try await withAuditTimeout(
      seconds: 3.0,
      description: "P2-20 background maintenance timers and deinit cancellation"
    ) {
      // 1. `.memory(eagerGC: true)` must schedule neither `lruGCTask` nor `indexBackfillTask`.
      let eagerClock = AuditManualClock()
      let eagerClient = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .memory(eagerGC: true),
        transport: AuditControllableTransport(supportsAutoReconnect: true),
        clock: eagerClock
      )
      try await pass2WithClientCleanup(eagerClient) {
        try await eagerClient.start()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(
          eagerClock.recordedSleepsNanos.isEmpty,
          ".memory(eagerGC: true) must not schedule timers; got \(eagerClock.recordedSleepsNanos)"
        )
      }

      // 2. `.memory(eagerGC: false)` schedules `lruGCTask` (60s) when enabled, but never
      //    `indexBackfillTask` (15s).
      let memLruClock = AuditManualClock()
      let memLruClient = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: AuditControllableTransport(supportsAutoReconnect: true),
        clock: memLruClock
      )
      try await pass2WithClientCleanup(memLruClient) {
        try await memLruClient.start()
        let lruScheduled = await memLruClock.waitForPendingSleeps(atLeast: 1, timeoutSeconds: 1.0)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(
          lruScheduled,
          ".memory(eagerGC: false) with finite cacheSizeBytes should schedule LRU GC"
        )
        XCTAssertFalse(
          memLruClock.recordedSleepsNanos.contains(15_000_000_000),
          ".memory mode must not schedule indexBackfillTask"
        )
      }

      // 3. Negative cacheSizeBytes other than -1 (e.g. -2) has `lruParams.isEnabled == false`
      //    and must not schedule `lruGCTask`.
      let negClock = AuditManualClock()
      let negClient = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: AuditControllableTransport(supportsAutoReconnect: true),
        clock: negClock,
        cacheSizeBytes: -2
      )
      try await pass2WithClientCleanup(negClient) {
        try await negClient.start()
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(
          negClock.recordedSleepsNanos.isEmpty,
          "Negative cacheSizeBytes (-2) disables LRU GC and must not schedule background timers"
        )
      }

      // 4. `FirestoreClient.deinit` must cancel both `lruGCTask` and `indexBackfillTask`
      //    immediately without requiring an explicit `terminate()` call.
      let sqliteURL = makeAuditTempSQLiteURL(prefix: "p2-20-deinit")
      defer { try? FileManager.default.removeItem(at: sqliteURL) }
      let deinitClock = AuditManualClock()
      defer { deinitClock.advance(bySeconds: 1000) }

      weak var weakClient: FirestoreClient?
      var scopedClient: FirestoreClient? = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .sqlite(fileURL: sqliteURL),
        transport: AuditControllableTransport(supportsAutoReconnect: true),
        clock: deinitClock
      )
      weakClient = scopedClient
      try await scopedClient?.start()
      let bothParked = await deinitClock.waitForPendingSleeps(atLeast: 2, timeoutSeconds: 1.0)
      XCTAssertTrue(bothParked, "SQLite mode should park both lruGCTask and indexBackfillTask")
      scopedClient = nil
      XCTAssertNil(weakClient, "FirestoreClient must deallocate when strong references drop")

      let cancelledOnDeinit = await pass2PollUntil(timeoutSeconds: 1.0) {
        deinitClock.pendingSleepCount == 0
      }
      let remaining = deinitClock.pendingSleepCount
      XCTAssertTrue(
        cancelledOnDeinit,
        "FirestoreClient.deinit must cancel background timer tasks (pending=\(remaining))"
      )
    }
  }

  // MARK: - P2-21 (CE-10): Watch Persistence Error & Refill Error Handling

  func testP2_21_CommitWatchSnapshotPersistenceFailureClosesStreamAndRefillErrorDoesNotTruncate()
    async throws {
    try await withAuditTimeout(
      seconds: 3.0,
      description: "P2-21 commitWatchSnapshot and refill error handling"
    ) {
      // Part A: Persistence transaction failure inside `commitWatchSnapshot` must close/reset
      // the Watch stream rather than silently continuing on diverged state.
      let dbURL1 = makeAuditTempSQLiteURL(prefix: "p2-21-tx")
      defer { try? FileManager.default.removeItem(at: dbURL1) }
      let transport1 = MockFirestoreTransport()
      let client1 = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .sqlite(fileURL: dbURL1),
        transport: transport1
      )
      try await pass2WithClientCleanup(client1) {
        let tok1 = try await client1.listen(to: Query(path: ResourcePath(["col"])))
        guard let stream1 = await transport1.latestStream(forPath: pass2ListenPath) else {
          XCTFail("Expected Watch stream")
          return
        }
        await stream1.pushAndWaitProcessed(
          .message(pass2EncodeTargetChange(typeRaw: 1, targetIDs: [2]))
        )
        await stream1.pushAndWaitProcessed(
          .message(
            pass2EncodeTargetChange(typeRaw: 3, targetIDs: [2], resumeToken: Data("r1".utf8))
          )
        )
        await stream1.pushAndWaitProcessed(
          .message(
            pass2EncodeTargetChange(
              typeRaw: 0,
              targetIDs: [],
              readTime: Timestamp(seconds: 10, nanoseconds: 0)
            )
          )
        )

        let genBefore = await client1.pass2WatchStreamGeneration()
        let watchOpenBefore = await client1.pass2IsWatchStreamOpen()
        XCTAssertTrue(watchOpenBefore)

        // Inject a deterministic SQLite failure on the next remote_documents write.
        let failTriggerSQL =
          "CREATE TRIGGER fail_remote_doc_write "
            + "BEFORE INSERT ON remote_documents "
            + "BEGIN "
            + "SELECT RAISE(ABORT, 'injected_disk_io_failure'); "
            + "END;"
        try await client1.pass2ExecuteSQL(failTriggerSQL)

        try await stream1.pushAndWaitProcessed(
          .message(
            pass2EncodeDocumentChange(
              key: "col/d1",
              fields: ["v": .integer(1)],
              versionSeconds: 20,
              targetIDs: [2]
            )
          )
        )
        await stream1.pushAndWaitProcessed(
          .message(
            pass2EncodeTargetChange(
              typeRaw: 0,
              targetIDs: [],
              readTime: Timestamp(seconds: 20, nanoseconds: 0)
            )
          )
        )

        let isStillOpen = await client1.pass2IsWatchStreamOpen()
        let genAfter = await client1.pass2WatchStreamGeneration()
        XCTAssertTrue(
          !isStillOpen || genAfter > genBefore,
          "commitWatchSnapshot persistence failure must close/reset Watch stream on error"
        )
        try await client1.unlisten(token: tok1)
      }

      // Part B: Refill query failure on a `limit(2)` view must NOT commit an un-refilled
      // truncated 1-document snapshot.
      let dbURL2 = makeAuditTempSQLiteURL(prefix: "p2-21-refill")
      defer { try? FileManager.default.removeItem(at: dbURL2) }
      let transport2 = MockFirestoreTransport()
      let client2 = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .sqlite(fileURL: dbURL2),
        transport: transport2
      )
      try await pass2WithClientCleanup(client2) {
        try await client2.applyRemoteDocuments(
          [
            pass2MakeFoundDoc("items/a", fields: ["val": .integer(1)], versionSeconds: 10),
            pass2MakeFoundDoc("items/b", fields: ["val": .integer(2)], versionSeconds: 10),
            pass2MakeFoundDoc("items/c", fields: ["val": .integer(3)], versionSeconds: 10),
          ],
          snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
        )

        let limitQuery = Query(
          path: ResourcePath(["items"]),
          orderBy: [OrderBy(field: FieldPath(["val"]), direction: .ascending)],
          limit: 2,
          limitType: .first
        )
        let snapshots = Pass2LockBox<[ViewSnapshot]>([])
        let tok2 = try await client2.listen(to: limitQuery) { res in
          if case let .success(snap) = res {
            snapshots.withLock { $0.append(snap) }
          }
        }
        guard let stream2 = await transport2.latestStream(forPath: pass2ListenPath) else {
          XCTFail("Expected Watch stream #2")
          return
        }
        await stream2.pushAndWaitProcessed(
          .message(pass2EncodeTargetChange(typeRaw: 1, targetIDs: [2]))
        )
        try await stream2.pushAndWaitProcessed(
          .message(
            pass2EncodeDocumentChange(
              key: "items/a",
              fields: ["val": .integer(1)],
              versionSeconds: 10,
              targetIDs: [2]
            )
          )
        )
        try await stream2.pushAndWaitProcessed(
          .message(
            pass2EncodeDocumentChange(
              key: "items/b",
              fields: ["val": .integer(2)],
              versionSeconds: 10,
              targetIDs: [2]
            )
          )
        )
        await stream2.pushAndWaitProcessed(
          .message(
            pass2EncodeTargetChange(typeRaw: 3, targetIDs: [2], resumeToken: Data("r2".utf8))
          )
        )
        await stream2.pushAndWaitProcessed(
          .message(
            pass2EncodeTargetChange(
              typeRaw: 0,
              targetIDs: [],
              readTime: Timestamp(seconds: 10, nanoseconds: 0)
            )
          )
        )
        XCTAssertEqual(
          snapshots.withLock { $0.last?.documents.map(\.key.canonicalString) },
          ["items/a", "items/b"]
        )

        // Corrupt `items/c`'s serialized protobuf payload so the refill full-collection scan throws
        // while deleting `items/a` succeeds.
        let encCHex = Data(EncodedPath.encode(DocumentKey(canonical: "items/c").path).utf8)
          .map { String(format: "%02X", $0) }
          .joined()
        try await client2.pass2ExecuteSQL(
          "UPDATE remote_documents SET contents = X'FFFFFFFFFFFFFFFFFFFFFF' "
            + "WHERE path = CAST(X'\(encCHex)' AS TEXT);"
        )
        do {
          _ = try await client2.executeQuery(Query(path: ResourcePath(["items"])))
          XCTFail("Expected corrupted items/c BLOB to make full-collection executeQuery throw")
        } catch {
          // Expected: confirms refill full-collection scan will throw
        }

        await stream2.pushAndWaitProcessed(
          .message(
            pass2EncodeDocumentDelete(key: "items/a", versionSeconds: 20, removedTargetIDs: [2])
          )
        )
        await stream2.pushAndWaitProcessed(
          .message(
            pass2EncodeTargetChange(
              typeRaw: 0,
              targetIDs: [],
              readTime: Timestamp(seconds: 20, nanoseconds: 0)
            )
          )
        )

        let emittedCounts = snapshots.withLock { $0.map(\.documents.count) }
        XCTAssertFalse(
          emittedCounts.contains(1),
          "Refill failure must not emit truncated 1-doc view; counts=\(emittedCounts)"
        )

        try await client2.unlisten(token: tok2)
      }
    }
  }

  // MARK: - P2-22 (CE-11): Filter.isFlatConjunction Rejects Nested .and

  func testP2_22_FilterIsFlatConjunctionRejectsNestedAndComposites() {
    let fA = Filter.field(FieldPath(["a"]), .equal, .integer(1))
    let fB = Filter.field(FieldPath(["b"]), .equal, .integer(2))
    let fC = Filter.field(FieldPath(["c"]), .equal, .integer(3))

    let flatAnd = Filter.and([fA, fB])
    XCTAssertTrue(flatAnd.isFlatConjunction)
    XCTAssertEqual(flatAnd.canonicalID, "a==1b==2")

    let nestedAnd = Filter.and([fA, .and([fB, fC])])
    XCTAssertFalse(
      nestedAnd.isFlatConjunction,
      "Nested .and inside .and must not be treated as a flat conjunction"
    )
    XCTAssertEqual(
      nestedAnd.canonicalID, "and(a==1,b==2c==3)",
      "Nested .and canonical ID must match C++/Android/Web format `and(...)`"
    )

    let orFilter = Filter.or([fA, fB])
    XCTAssertFalse(orFilter.isFlatConjunction)
    XCTAssertEqual(orFilter.canonicalID, "or(a==1,b==2)")
  }

  // MARK: - P2-23 (CE-12): Idempotent terminate(), Immediate Backoff Cancel & Post-Await Guards

  func testP2_23a_ConcurrentTerminateCallsAreIdempotent() async throws {
    try await withAuditTimeout(
      seconds: 3.0,
      description: "P2-23a concurrent terminate idempotency"
    ) {
      let cancelEntered = Pass2AsyncGate()
      let releaseCancel = Pass2AsyncGate()
      let transport = Pass2SlowCancelTransport(
        cancelEntered: cancelEntered,
        releaseCancel: releaseCancel
      )
      let client = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )

      _ = try await client.listen(to: Query(path: ResourcePath(["col"])))

      let t1 = Task { await client.terminate() }
      try await cancelEntered.wait()

      // Launch a concurrent `terminate()` while `t1` is suspended inside `closeStreams`.
      let t2 = Task { await client.terminate() }
      try await Task.sleep(nanoseconds: 30_000_000)

      await releaseCancel.signal()
      await t1.value
      await t2.value

      // A subsequent sequential `terminate()` must also be a no-op.
      await client.terminate()

      let shutdowns = await transport.shutdownCount
      XCTAssertEqual(
        shutdowns, 1,
        "Concurrent and repeated FirestoreClient.terminate() calls must invoke shutdown() once"
      )
    }
  }

  func testP2_23b_TerminateCancelsInFlightTransactionRetryBackoffSleepImmediately() async throws {
    try await withAuditTimeout(
      seconds: 3.0,
      description: "P2-23b terminate cancels 60s transaction backoff"
    ) {
      let clock = AuditManualClock()
      defer { clock.advance(bySeconds: 1000) }
      let transport = AuditControllableTransport(supportsAutoReconnect: false)
      await transport.setUnaryHook { _, _, _ in
        throw GRPCStatus(code: .resourceExhausted, message: "overloaded")
      }
      let client = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: transport,
        clock: clock,
        random: AuditFixedRandomSource(values: [1.0])
      )

      let txTask = Task<Void, any Error> {
        try await client.runTransaction(maxAttempts: 5) { tx in
          try await tx.set(
            DocumentKey(canonical: "col/doc"),
            data: ObjectValue(stringKeyed: ["x": .integer(1)])
          )
        }
      }

      // Wait until attempt 1 hits `.resourceExhausted` and parks inside the 60s backoff sleep.
      let parked = await clock.waitForPendingSleeps(atLeast: 1, timeoutSeconds: 1.0)
      XCTAssertTrue(
        parked,
        "Transaction retry should park inside clock.sleep after RESOURCE_EXHAUSTED"
      )

      // Terminate WITHOUT advancing the manual clock: transaction must unblock immediately.
      await client.terminate()

      let outcome = try await withAuditTimeout(
        seconds: 1.0,
        description: "runTransaction should unblock immediately on terminate()"
      ) {
        await txTask.result
      }

      switch outcome {
      case .success:
        XCTFail("Transaction must not succeed after terminate()")
      case let .failure(error):
        let isExpected = (error is CancellationError)
          || {
            if case EngineError.failedPrecondition = error { return true }
            return false
          }()
        XCTAssertTrue(
          isExpected,
          "Expected EngineError.failedPrecondition or CancellationError on terminate, got \(error)"
        )
      }
    }
  }

  // EPHEMERAL: Preempting a serial actor between continuation resume and the immediately following
  // private helper call (`resolveOneShotDocument`, `resolveCachedMissingDocument`, and post-await
  // eager GC in `unlisten`) is not deterministically controllable without an internal seam.
  func testP2_23c_PostAwaitReadAndUnlistenPathsCheckIsTerminated() async throws {
    let transport = MockFirestoreTransport()
    let client = try FirestoreClient(
      databaseID: pass2DefaultDB,
      persistenceMode: .memory(eagerGC: false),
      transport: transport
    )
    await client.terminate()

    do {
      _ = try await client.getDocument(key: DocumentKey(canonical: "col/d1"), source: .default)
      XCTFail("Expected EngineError.failedPrecondition after terminate()")
    } catch EngineError.failedPrecondition {
      // Expected
    }

    let oneShotURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreCore/Core/SyncEngine+OneShotReads.swift")
    let oneShotSrc = try String(contentsOf: oneShotURL, encoding: .utf8)

    let resolveDocSlice = try extractFunctionSlice(
      in: oneShotSrc,
      startingAt: "private func resolveOneShotDocument(",
      endingBefore: "private func resolveCachedMissingDocument("
    )
    XCTAssertTrue(
      resolveDocSlice.contains("isTerminated"),
      "resolveOneShotDocument must check !isTerminated after awaiting getOneShotSnapshot"
    )

    let resolveMissingSlice = try extractFunctionSlice(
      in: oneShotSrc,
      startingAt: "private func resolveCachedMissingDocument(",
      endingBefore: "public func getDocuments("
    )
    XCTAssertTrue(
      resolveMissingSlice.contains("isTerminated"),
      "resolveCachedMissingDocument must check !isTerminated before querying localStore"
    )

    let syncEngineURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreCore/Core/SyncEngine.swift")
    let syncEngineSrc = try String(contentsOf: syncEngineURL, encoding: .utf8)
    let unlistenSlice = try extractFunctionSlice(
      in: syncEngineSrc,
      startingAt: "func unlisten(token: Int32)",
      endingBefore: "private func releaseTargetIfUnused("
    )
    XCTAssertTrue(
      unlistenSlice.contains("isTerminated"),
      "unlisten(token:) must check !isTerminated after awaiting releaseTargetIfUnused"
    )
  }

  // MARK: - P2-24 (CE-13, Directive 3): Offline Default Get on Cached NoDocument

  func testP2_24_OfflineDefaultGetDocumentOnCachedNoDocumentFailsUnavailableWhileCacheSucceeds()
    async throws {
    try await withAuditTimeout(
      seconds: 3.0,
      description: "P2-24 offline default getDocument on cached noDocument"
    ) {
      let key = DocumentKey(canonical: "col/deletedDoc")
      let noDoc = MutableDocument(
        key: key,
        state: .noDocument,
        version: Timestamp(seconds: 10, nanoseconds: 0),
        readTime: Timestamp(seconds: 10, nanoseconds: 0)
      )

      // 1. `!networkEnabled` path (`readLocalOneShotDocument`): `.cache` returns `.noDocument`,
      //    while `.default` (`getDocument` & `startGetDocument`) fails with `UNAVAILABLE`.
      let client1 = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: MockFirestoreTransport()
      )
      try await pass2WithClientCleanup(client1) {
        try await client1.applyRemoteDocuments(
          [noDoc],
          snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
        )
        try await client1.disableNetwork()

        let cacheRead = try await client1.getDocument(key: key, source: .cache)
        XCTAssertEqual(cacheRead.document.state, .noDocument)
        XCTAssertTrue(cacheRead.isFromCache)

        do {
          _ = try await client1.getDocument(key: key, source: .default)
          XCTFail(
            "Offline (!networkEnabled) default getDocument on .noDocument must throw UNAVAILABLE"
          )
        } catch let status as GRPCStatus {
          XCTAssertEqual(status.code, .unavailable)
        }

        let startGetResult1 = Pass2LockBox<Result<MutableDocument, any Error>?>(nil)
        let startGetGate1 = Pass2AsyncGate()
        await client1.startGetDocument(key: key, source: .default) { res in
          startGetResult1.withLock { $0 = res.map(\.document) }
          Task { await startGetGate1.signal() }
        }
        try await startGetGate1.wait()
        if case let .failure(err) = startGetResult1.withLock({ $0 }),
           let st = err as? GRPCStatus {
          XCTAssertEqual(st.code, .unavailable)
        } else {
          XCTFail(
            "Offline (!networkEnabled) startGetDocument(.default) on .noDocument must fail"
          )
        }

        // Locally deleted document while offline must also fail UNAVAILABLE on `.default` and
        // succeed with `.noDocument` on `.cache`.
        let localDelKey = DocumentKey(canonical: "col/localDel")
        _ = try await client1.write([.delete(key: localDelKey, precondition: .none)])
        let localDelCache = try await client1.getDocument(key: localDelKey, source: .cache)
        XCTAssertEqual(localDelCache.document.state, .noDocument)
        do {
          _ = try await client1.getDocument(key: localDelKey, source: .default)
          XCTFail(
            "Offline default getDocument on locally deleted doc must throw UNAVAILABLE"
          )
        } catch let status as GRPCStatus {
          XCTAssertEqual(status.code, .unavailable)
        }
      }

      // 2. `onlineState == .offline` path (`resolveOneShotDocument` & missing-doc helper):
      //    network enabled, Watch times out into `.offline`.
      let transport2 = MockFirestoreTransport()
      let client2 = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: transport2
      )
      try await pass2WithClientCleanup(client2) {
        try await client2.applyRemoteDocuments(
          [noDoc],
          snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
        )

        // Keep an unrelated watch listener active so `onlineState` stays `.offline` after the
        // first one-shot read synchronously detaches its temporary listener (P1-18).
        let pinToken = try await client2.listen(to: Query(path: ResourcePath(["pin"])))
        let getTask = Task {
          try await client2.getDocument(key: key, source: .default)
        }
        let sentFirst = await pass2PollUntil {
          let reqs = await transport2.sentRequestsByPath[pass2ListenPath] ?? []
          return reqs.count >= 2
        }
        XCTAssertTrue(sentFirst, "Expected online getDocument to send Watch addTarget")

        try await client2.runTimer("online_state_timeout")

        do {
          _ = try await getTask.value
          XCTFail(
            "onlineState == .offline default getDocument on .noDocument must throw UNAVAILABLE"
          )
        } catch let status as GRPCStatus {
          XCTAssertEqual(status.code, .unavailable)
        }

        // Also verify `startGetDocument(source: .default)` while `onlineState == .offline`.
        let startGetResult2 = Pass2LockBox<Result<MutableDocument, any Error>?>(nil)
        let startGetGate2 = Pass2AsyncGate()
        await client2.startGetDocument(key: key, source: .default) { res in
          startGetResult2.withLock { $0 = res.map(\.document) }
          Task { await startGetGate2.signal() }
        }
        try await startGetGate2.wait()
        try await client2.unlisten(token: pinToken)
        if case let .failure(err) = startGetResult2.withLock({ $0 }),
           let st = err as? GRPCStatus {
          XCTAssertEqual(st.code, .unavailable)
        } else {
          XCTFail(
            "onlineState == .offline default startGetDocument on .noDocument must fail UNAVAILABLE"
          )
        }

        // `source: .cache` must still succeed when `onlineState == .offline`.
        let cacheRead2 = try await client2.getDocument(key: key, source: .cache)
        XCTAssertEqual(cacheRead2.document.state, .noDocument)
      }
    }
  }

  // EPHEMERAL: Directive 3 requires an inline `// TODO:` comment at the offline `.noDocument`
  // `UNAVAILABLE` legacy-alignment site in `SyncEngine+OneShotReads.swift`.
  func testP2_24_Directive3LegacyOfflineNoDocumentTodoCommentPresent() throws {
    let url = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreCore/Core/SyncEngine+OneShotReads.swift")
    let src = try String(contentsOf: url, encoding: .utf8)
    XCTAssertTrue(
      src.contains("TODO:"),
      "SyncEngine+OneShotReads.swift must document the Directive 3 legacy .noDocument TODO comment"
    )
  }

  // MARK: - P3-09 (MB-11): WorkerQueue.swift Houses FirestoreWorkerExecutor

  // EPHEMERAL: Source-layout audit verifying `FirestoreWorkerExecutor` is relocated out of
  // `SQLitePersistence.swift` into `Util/WorkerQueue.swift` with no unbacked plain `WorkerQueue`.
  func testP3_09_WorkerQueueHousesFirestoreWorkerExecutor() throws {
    let workerQueueURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreCore/Util/WorkerQueue.swift")
    let sqliteURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreCore/Local/SQLitePersistence.swift")

    let workerQueueSrc = try String(contentsOf: workerQueueURL, encoding: .utf8)
    let sqliteSrc = try String(contentsOf: sqliteURL, encoding: .utf8)

    XCTAssertTrue(
      workerQueueSrc.contains("final class FirestoreWorkerExecutor"),
      "FirestoreWorkerExecutor must live in Sources/FirestoreCore/Util/WorkerQueue.swift"
    )
    XCTAssertFalse(
      sqliteSrc.contains("final class FirestoreWorkerExecutor"),
      "FirestoreWorkerExecutor must be removed from SQLitePersistence.swift once relocated"
    )
    if workerQueueSrc.contains("actor WorkerQueue") {
      XCTAssertTrue(
        workerQueueSrc.contains("unownedExecutor"),
        "If public actor WorkerQueue is retained, it must be backed by FirestoreWorkerExecutor"
      )
    }
  }

  // MARK: - P3-10 (MB-12): MutationApply Guards Key Match & Rejects .verify

  // EPHEMERAL: Invoking `precondition` / `preconditionFailure` in-process crashes `xctest`;
  // verify both `applyToLocalView` and `applyToRemoteDocument` guard keys and reject `.verify`.
  func testP3_10_MutationApplyGuardsKeyMatchAndRejectsVerify() throws {
    let url = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreCore/Model/MutationApply.swift")
    let src = try String(contentsOf: url, encoding: .utf8)

    let localViewSlice = try extractFunctionSlice(
      in: src,
      startingAt: "func applyToLocalView(",
      endingBefore: "func applyToRemoteDocument("
    )
    let remoteDocSlice = try extractFunctionSlice(
      in: src,
      startingAt: "func applyToRemoteDocument(",
      endingBefore: "static func calculateOverlay("
    )

    for (name, slice) in [
      ("applyToLocalView", localViewSlice),
      ("applyToRemoteDocument", remoteDocSlice),
    ] {
      let hasKeyGuard = slice.contains("precondition(doc.key == ")
        || slice.contains("assert(doc.key == ")
      XCTAssertTrue(
        hasKeyGuard,
        "Mutation.\(name) must validate doc.key == self.key before applying mutation"
      )
      guard let verifyRange = slice.range(of: "case .verify:") else {
        XCTFail("Mutation.\(name) missing `case .verify:`")
        continue
      }
      let afterVerify = String(slice[verifyRange.upperBound...])
      let failsLoudly = afterVerify.contains("preconditionFailure(")
        || afterVerify.contains("assertionFailure(")
        || afterVerify.contains("fatalError(")
      XCTAssertTrue(
        failsLoudly,
        "Mutation.\(name) must fail loudly on `.verify` instead of silently no-oping"
      )
    }
  }

  // MARK: - P3-11 (MB-13): Duplicate Bundle Progress, MIME Base64 & compareBytes

  func testP3_11_DuplicateBundleDocProgressAndMIMEWrappedBase64AndCompareBytes() throws {
    let reader = BundleReader(databaseID: pass2DefaultDB)

    // 1. Duplicate document key in bundle must not over-emit progress beyond unique doc count.
    let meta =
      #"{"metadata":{"id":"b-dup","createTime":"2026-01-01T00:00:00Z","#
        + #""version":1,"totalDocuments":1,"totalBytes":0}}"#
    let dm1 =
      #"{"documentMetadata":{"name":"projects/p/databases/(default)/documents/col/dup","#
        + #""readTime":"2026-01-01T00:00:10Z","exists":false}}"#
    let dm2 =
      #"{"documentMetadata":{"name":"projects/p/databases/(default)/documents/col/dup","#
        + #""readTime":"2026-01-01T00:00:20Z","exists":true}}"#
    let doc2 =
      #"{"document":{"name":"projects/p/databases/(default)/documents/col/dup","#
        + #""updateTime":"2026-01-01T00:00:20Z","fields":{"v":{"integerValue":"2"}}}}"#
    var progressEvents: [LoadBundleTaskProgress] = []
    let parsedDup = try reader.parseIncremental(
      pass2FrameBundle([meta, dm1, dm2, doc2]),
      onProgress: { progressEvents.append($0) }
    )
    XCTAssertEqual(parsedDup.parsed?.documents.count, 1)
    let docProgressEvents = progressEvents.filter { $0.documentsLoaded > 0 }
    XCTAssertEqual(
      docProgressEvents.count, 1,
      "Overwriting an already-counted bundle document key must not emit duplicate progress events"
    )

    // 2. MIME-wrapped base64 containing `\n` and `\r\n` must decode cleanly.
    let mimeB64Bundle = makeSingleFieldBundle(
      fieldJSON: #"{"bytesValue":"SGVs\nbG8g\r\nV29y\nbGQ="}"#
    )
    let parsedMime = try reader.parse(mimeB64Bundle)
    XCTAssertEqual(
      parsedMime.documents.first?.data.value(for: FieldPath(["val"])),
      .bytes(Data("Hello World".utf8))
    )

    // 3. Sliced non-zero-startIndex Data comparisons remain accurate.
    let fullA = Data([0xFF, 0x01, 0x02, 0x03])
    let fullB = Data([0x00, 0x01, 0x02, 0x04])
    XCTAssertEqual(
      FirestoreValue.compare(.bytes(fullA[1...]), .bytes(fullB[1...])),
      .ascending
    )
    XCTAssertEqual(
      FirestoreValue.compare(.bytes(fullA[1 ..< 3]), .bytes(fullB[1 ..< 3])),
      .same
    )
  }

  // MARK: - P3-12 (CE-14): Bound.sortsAfterDocument on Missing Ordered Field

  func testP3_12_BoundSortsAfterDocumentReturnsFalseOnMissingOrderedField() {
    let orderAsc = [OrderBy(field: FieldPath(["score"]), direction: .ascending)]
    let orderDesc = [OrderBy(field: FieldPath(["score"]), direction: .descending)]
    let docMissingField = pass2MakeFoundDoc("col/missing", fields: ["other": .integer(42)])
    let docWithField = pass2MakeFoundDoc("col/present", fields: ["score": .integer(5)])

    let boundInclusive = Bound(position: [.integer(10)], inclusive: true)
    let boundExclusive = Bound(position: [.integer(10)], inclusive: false)

    XCTAssertFalse(
      boundInclusive.sortsAfterDocument(orderAsc, docMissingField),
      "Bound.sortsAfterDocument(inclusive: true) must return false when ordered field is missing"
    )
    XCTAssertFalse(
      boundExclusive.sortsAfterDocument(orderAsc, docMissingField),
      "Bound.sortsAfterDocument(inclusive: false) must return false when ordered field is missing"
    )
    XCTAssertFalse(
      boundInclusive.sortsAfterDocument(orderDesc, docMissingField),
      "Bound.sortsAfterDocument(descending) must return false when ordered field is missing"
    )
    XCTAssertFalse(
      boundInclusive.sortsBeforeDocument(orderAsc, docMissingField),
      "Bound.sortsBeforeDocument must return false when ordered field is missing"
    )

    // Documents possessing the ordered field continue to sort accurately.
    XCTAssertTrue(boundInclusive.sortsAfterDocument(orderAsc, docWithField))
    XCTAssertFalse(boundInclusive.sortsBeforeDocument(orderAsc, docWithField))
  }

  // MARK: - P3-13 (CE-15): Deterministic Sorted VerifyMutation Key Order

  func testP3_13_TransactionBuildCommitMutationsEmitsSortedVerifyMutations() async throws {
    try await withAuditTimeout(
      seconds: 3.0,
      description: "P3-13 deterministic sorted VerifyMutation order"
    ) {
      let keys = (0 ..< 16).map { i in
        DocumentKey(canonical: String(format: "col/doc%02d", i))
      }
      let expectedSortedKeys = keys.sorted()

      let transport = AuditControllableTransport(supportsAutoReconnect: false)
      await transport.setServerStreamHook { path, _, _ in
        guard path == pass2BatchGetPath else {
          throw TransportError.unimplemented("Unexpected server stream path: \(path)")
        }
        var events: [TransportEvent] = []
        for (idx, key) in keys.enumerated() {
          let bytes = try pass2EncodeBatchGetFoundResponse(
            key: key,
            fields: ["idx": .integer(Int64(idx))],
            versionSeconds: 100 + Int64(idx)
          )
          events.append(.message(bytes))
        }
        events.append(.closed(GRPCStatus(code: .ok)))
        return AuditControllableTransport.ControllableServerStream(events: events, autoFinish: true)
      }

      let capturedCommitRequest = Pass2LockBox<Data?>(nil)
      await transport.setUnaryHook { path, request, _ in
        guard path == pass2CommitPath else {
          throw TransportError.unimplemented("Unexpected unary path: \(path)")
        }
        capturedCommitRequest.withLock { $0 = request }
        return (Data(), GRPCMetadata(), GRPCMetadata())
      }

      let client = try FirestoreClient(
        databaseID: pass2DefaultDB,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      try await pass2WithClientCleanup(client) {
        try await client.runTransaction(maxAttempts: 1) { tx in
          _ = try await tx.lookup(keys)
        }

        guard let commitBytes = capturedCommitRequest.withLock({ $0 }) else {
          XCTFail("Expected CommitRequest to be sent")
          return
        }

        var r = ProtobufReader(commitBytes)
        var verifyKeys: [DocumentKey] = []
        while let (fn, wt) = try r.nextTag() {
          if fn == 2 {
            try r.expectWireType(wt, .lengthDelimited)
            var sub = try r.readSubmessage()
            let mutation = try pass2DefaultSerializer.readMutation(from: &sub)
            if case let .verify(key, _) = mutation {
              verifyKeys.append(key)
            }
          } else {
            try r.skip(wireType: wt, fieldNumber: fn)
          }
        }

        XCTAssertEqual(
          verifyKeys, expectedSortedKeys,
          "buildCommitMutations must emit VerifyMutations in deterministic sorted DocumentKey order"
        )
      }
    }
  }

  // MARK: - Helper

  private func extractFunctionSlice(in source: String,
                                    startingAt startNeedle: String,
                                    endingBefore endNeedle: String,
                                    file: StaticString = #filePath,
                                    line: UInt = #line) throws -> String {
    guard let startRange = source.range(of: startNeedle) else {
      XCTFail("Missing `\(startNeedle)` in source", file: file, line: line)
      throw EngineError.failedPrecondition("Missing \(startNeedle)")
    }
    let tail = source[startRange.lowerBound...]
    guard let endRange = tail.range(of: endNeedle) else {
      XCTFail("Missing `\(endNeedle)` after `\(startNeedle)`", file: file, line: line)
      throw EngineError.failedPrecondition("Missing \(endNeedle)")
    }
    return String(tail[..<endRange.lowerBound])
  }
}
