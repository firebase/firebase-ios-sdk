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

import CoreFoundation
@testable import FirebaseFirestore
@testable import FirestoreCore
import FirestoreTestSupport
@testable import FirestoreTransport
import Foundation
import XCTest

// MARK: - Adversarial Test Helpers

private actor CountingAuthProvider: AuthTokenProvider {
  private(set) var tokenFetchCount = 0
  private(set) var invalidateCount = 0
  private let tokenValue: String?

  init(token: String? = "test-auth-token") {
    tokenValue = token
  }

  func token(forceRefresh: Bool) async throws -> String? {
    _ = forceRefresh
    tokenFetchCount += 1
    return tokenValue
  }

  func invalidateToken() async {
    invalidateCount += 1
  }
}

private actor CountingAppCheckProvider: AppCheckTokenProvider {
  private(set) var tokenFetchCount = 0
  private(set) var invalidateCount = 0
  private let tokenValue: String?

  init(token: String? = "test-appcheck-token") {
    tokenValue = token
  }

  func token(forceRefresh: Bool) async throws -> String? {
    _ = forceRefresh
    tokenFetchCount += 1
    return tokenValue
  }

  func invalidateToken() async {
    invalidateCount += 1
  }
}

private final class ControllableServerStream: TransportServerStream, Sendable {
  let incoming: AsyncStream<TransportEvent>
  private let continuation: AsyncStream<TransportEvent>.Continuation
  private let cancelState = CancelState()

  final class CancelState: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelCount = 0
    private var _onFirstCancel: (@Sendable () -> Void)?

    var cancelCount: Int {
      lock.withLock { _cancelCount }
    }

    func setOnFirstCancel(_ block: @escaping @Sendable () -> Void) {
      let alreadyCancelled: Bool = lock.withLock {
        _onFirstCancel = block
        return _cancelCount > 0
      }
      if alreadyCancelled {
        block()
      }
    }

    func recordCancel() {
      let cb: (@Sendable () -> Void)? = lock.withLock {
        _cancelCount += 1
        guard _cancelCount == 1 else { return nil }
        return _onFirstCancel
      }
      cb?()
    }
  }

  var cancelCount: Int { cancelState.cancelCount }

  init(onFirstCancel: (@Sendable () -> Void)? = nil) {
    var captured: AsyncStream<TransportEvent>.Continuation!
    incoming = AsyncStream<TransportEvent> { cont in
      captured = cont
    }
    continuation = captured
    if let onFirstCancel {
      cancelState.setOnFirstCancel(onFirstCancel)
    }
  }

  func yield(_ event: TransportEvent) {
    continuation.yield(event)
  }

  func finish() {
    continuation.finish()
  }

  func cancel() async {
    cancelState.recordCancel()
    continuation.finish()
  }
}

private actor ControllableStreamingTransport: FirestoreTransport {
  nonisolated let requiresWriteStreamHandshakeAck: Bool = false
  nonisolated let supportsAutoReconnect: Bool = false

  typealias StreamFactory = @Sendable (String, Data, GRPCMetadata) async throws
    -> any TransportServerStream

  private var streamFactory: StreamFactory?
  private var onShutdown: (@Sendable () async -> Void)?
  private(set) var openedServerStreamRequests: [(
    path: String,
    request: Data,
    metadata: GRPCMetadata
  )] = []
  private(set) var shutdownCount = 0

  init(streamFactory: StreamFactory? = nil,
       onShutdown: (@Sendable () async -> Void)? = nil) {
    self.streamFactory = streamFactory
    self.onShutdown = onShutdown
  }

  func setStreamFactory(_ factory: StreamFactory?) {
    streamFactory = factory
  }

  func openBidiStream(path: String,
                      metadata: GRPCMetadata) async throws -> any TransportBidiStream {
    _ = (path, metadata)
    throw TransportError.unimplemented("openBidiStream not used in pipeline probe")
  }

  func openServerStream(path: String,
                        request: Data,
                        metadata: GRPCMetadata) async throws -> any TransportServerStream {
    openedServerStreamRequests.append((path, request, metadata))
    guard let factory = streamFactory else {
      throw TransportError.unimplemented("streamFactory not configured")
    }
    return try await factory(path, request, metadata)
  }

  func unaryCall(path: String,
                 request: Data,
                 metadata: GRPCMetadata) async throws -> (
    response: Data,
    headers: GRPCMetadata,
    trailers: GRPCMetadata
  ) {
    _ = (path, request, metadata)
    throw TransportError.unimplemented("unaryCall not used in pipeline probe")
  }

  func shutdown() async {
    shutdownCount += 1
    if let onShutdown {
      await onShutdown()
    }
  }
}

private typealias EncodedRowTuple = (
  name: String?,
  fields: [String: FirestoreValue],
  createTime: FirestoreCore.Timestamp?,
  updateTime: FirestoreCore.Timestamp?
)

private func encodePipelineResponseFrame(results: [EncodedRowTuple] = [],
                                         executionTime: FirestoreCore.Timestamp? =
                                           FirestoreCore.Timestamp(
                                             seconds: 1_700_000_000,
                                             nanoseconds: 123_000
                                           ),
                                         transaction: Data? = nil,
                                         explainStatsBytes: Data? = nil,
                                         databaseID: DatabaseID = DatabaseID(
                                           projectID: "probe-proj",
                                           databaseID: "(default)"
                                         )) throws -> Data {
  let serializer = RemoteSerializer(databaseID: databaseID)
  var w = ProtobufWriter()
  if let transaction {
    w.writeBytes(fieldNumber: 1, value: transaction)
  }
  for row in results {
    try w.writeMessage(fieldNumber: 2) { dw in
      if let name = row.name {
        dw.writeString(fieldNumber: 1, value: name)
      }
      for key in row.fields.keys.sorted() {
        guard let val = row.fields[key] else { continue }
        let encodedVal = try serializer.encodePipelineValueBytes(.value(val))
        dw.writeMessage(fieldNumber: 2) { ew in
          ew.writeString(fieldNumber: 1, value: key)
          ew.writeBytes(fieldNumber: 2, value: encodedVal, emitDefault: true)
        }
      }
      if let ct = row.createTime {
        dw.writeMessage(fieldNumber: 3) { tw in
          tw.writeInt64(fieldNumber: 1, value: ct.seconds)
          tw.writeInt32(fieldNumber: 2, value: ct.nanoseconds)
        }
      }
      if let ut = row.updateTime {
        dw.writeMessage(fieldNumber: 4) { tw in
          tw.writeInt64(fieldNumber: 1, value: ut.seconds)
          tw.writeInt32(fieldNumber: 2, value: ut.nanoseconds)
        }
      }
    }
  }
  if let et = executionTime {
    w.writeMessage(fieldNumber: 3) { tw in
      tw.writeInt64(fieldNumber: 1, value: et.seconds)
      tw.writeInt32(fieldNumber: 2, value: et.nanoseconds)
    }
  }
  if let explainStatsBytes {
    w.writeBytes(fieldNumber: 4, value: explainStatsBytes)
  }
  return w.data
}

private func parseExecutePipelineRequestTopLevel(_ data: Data) throws -> (
  database: String,
  structuredPipelineBytes: Data?,
  transactionBytes: Data?,
  newTransactionBytes: Data?,
  readTimeBytes: Data?,
  autoCommit: Bool?
) {
  var r = ProtobufReader(data)
  var db = ""
  var sp: Data?
  var tx: Data?
  var newTx: Data?
  var readTime: Data?
  var autoCommit: Bool?
  while let (fn, wt) = try r.nextTag() {
    switch fn {
    case 1:
      try r.expectWireType(wt, .lengthDelimited)
      db = try r.readString()
    case 2:
      try r.expectWireType(wt, .lengthDelimited)
      sp = try r.readBytes()
    case 5:
      try r.expectWireType(wt, .lengthDelimited)
      tx = try r.readBytes()
    case 6:
      try r.expectWireType(wt, .lengthDelimited)
      newTx = try r.readBytes()
    case 7:
      try r.expectWireType(wt, .lengthDelimited)
      readTime = try r.readBytes()
    case 9:
      try r.expectWireType(wt, .varint)
      autoCommit = try r.readBool()
    default:
      try r.skip(wireType: wt, fieldNumber: fn)
    }
  }
  return (db, sp, tx, newTx, readTime, autoCommit)
}

private func parseStructuredPipelineOptionKeys(_ spBytes: Data) throws -> [String] {
  var r = ProtobufReader(spBytes)
  var keys: [String] = []
  while let (fn, wt) = try r.nextTag() {
    switch fn {
    case 2:
      try r.expectWireType(wt, .lengthDelimited)
      var entry = try r.readSubmessage()
      while let (efn, ewt) = try entry.nextTag() {
        if efn == 1 {
          try entry.expectWireType(ewt, .lengthDelimited)
          try keys.append(entry.readString())
        } else {
          try entry.skip(wireType: ewt, fieldNumber: efn)
        }
      }
    default:
      try r.skip(wireType: wt, fieldNumber: fn)
    }
  }
  return keys
}

private func parseConcurrencyMode(fromNewTransactionBytes bytes: Data) throws -> Int32? {
  var r = ProtobufReader(bytes)
  while let (fn, wt) = try r.nextTag() {
    if fn == 3 {
      try r.expectWireType(wt, .lengthDelimited)
      var rw = try r.readSubmessage()
      while let (rfn, rwt) = try rw.nextTag() {
        if rfn == 2 {
          try rw.expectWireType(rwt, .varint)
          return try rw.readInt32()
        } else {
          try rw.skip(wireType: rwt, fieldNumber: rfn)
        }
      }
    } else {
      try r.skip(wireType: wt, fieldNumber: fn)
    }
  }
  return nil
}

// MARK: - Adversarial Probe Test Suite

final class PipelineAdversarialProbeTests: XCTestCase {
  private func makeFirestore(projectID: String = "probe-proj",
                             databaseID: String = "(default)",
                             transport: (any FirestoreTransport)? = nil,
                             authProvider: (any AuthTokenProvider)? = nil,
                             appCheckProvider: (any AppCheckTokenProvider)? = nil) -> Firestore {
    let settings = FirestoreSettings()
    settings.cacheSettings = MemoryCacheSettings()
    return Firestore(
      projectID: projectID,
      databaseID: databaseID,
      settings: settings,
      transport: transport,
      authProvider: authProvider,
      appCheckProvider: appCheckProvider
    )
  }

  private func assertExecuteFails(_ pipeline: Pipeline,
                                  options: Pipeline.ExecuteOptions = .init(),
                                  code expectedCode: FirestoreErrorCode.Code,
                                  messageContains: String? = nil,
                                  transport: ControllableStreamingTransport? = nil,
                                  file: StaticString = #filePath,
                                  line: UInt = #line) async {
    let beforeCount: Int =
      if let transport {
        await transport.openedServerStreamRequests.count
      } else {
        0
      }
    do {
      _ = try await pipeline.execute(options: options)
      XCTFail("Expected execute() to fail with \(expectedCode)", file: file, line: line)
    } catch {
      let nsErr = error as NSError
      XCTAssertEqual(
        nsErr.domain,
        FirestoreErrorDomain,
        "Wrong domain: \(nsErr)",
        file: file,
        line: line
      )
      XCTAssertEqual(
        nsErr.code,
        expectedCode.rawValue,
        "Expected code \(expectedCode.rawValue), got \(nsErr.code): \(nsErr.localizedDescription)",
        file: file,
        line: line
      )
      if let sub = messageContains {
        XCTAssertTrue(
          nsErr.localizedDescription.contains(sub),
          "Expected '\(sub)' in '\(nsErr.localizedDescription)'",
          file: file,
          line: line
        )
      }
    }
    if let transport {
      let afterCount = await transport.openedServerStreamRequests.count
      XCTAssertEqual(
        afterCount,
        beforeCount,
        "Expected 0 network RPCs for rejected pipeline",
        file: file,
        line: line
      )
    }
  }

  // MARK: - Area 1: Concurrency, Cancellation, Immutability & Lifecycle

  func testConcurrentBranchingAndParallelExecuteOnSharedPipeline() async throws {
    let transport = ControllableStreamingTransport { _, requestBytes, _ in
      let utf8 = String(decoding: requestBytes, as: UTF8.self)
      let marker: String
      if let range = utf8.range(of: "branch_") {
        let suffix = utf8[range.lowerBound...].prefix(10)
        marker = String(suffix.prefix { $0.isLetter || $0.isNumber || $0 == "_" })
      } else {
        marker = "unknown"
      }
      let frame = try encodePipelineResponseFrame(
        results: [
          (
            name: "projects/probe-proj/databases/(default)/documents/items/\(marker)",
            fields: ["marker": .string(marker)],
            createTime: nil,
            updateTime: nil
          ),
        ]
      )
      let stream = ControllableServerStream()
      stream.yield(.initialHeaders(GRPCMetadata()))
      stream.yield(.message(frame))
      stream.yield(.closed(GRPCStatus(code: .ok)))
      stream.finish()
      return stream
    }

    let db = makeFirestore(transport: transport)
    let sharedParent = db.pipeline()
      .collection("items")
      .where(Field("active").equal(true))

    let initialStageCount = sharedParent.stages.count
    XCTAssertEqual(initialStageCount, 2)

    let taskCount = 24
    let outcomes = try await withThrowingTaskGroup(of: (Int, String, Int).self) { group in
      for i in 0 ..< taskCount {
        group.addTask {
          let label = String(format: "branch_%02d", i)
          let branched = sharedParent
            .addFields([Constant(label).as("tag_\(i)")])
            .sort([Field("k_\(i)").ascending()])
            .offset(Int32(i))
            .limit(Int32(i + 1))

          let stageCount = try branched.buildCoreStages(databaseID: db.databaseID).count
          let snap = try await branched.execute()
          let gotMarker = snap.results.first?.get("marker") as? String ?? "<missing>"
          return (i, gotMarker, stageCount)
        }
      }
      var collected: [(Int, String, Int)] = []
      for try await item in group {
        collected.append(item)
      }
      return collected
    }

    XCTAssertEqual(outcomes.count, taskCount)
    XCTAssertEqual(sharedParent.stages.count, initialStageCount, "Shared parent mutated!")
    let sentRequests = await transport.openedServerStreamRequests
    XCTAssertEqual(sentRequests.count, taskCount)
    XCTAssertEqual(
      Set(sentRequests.map { $0.request }).count,
      taskCount,
      "Wire requests must all be distinct"
    )

    for (i, marker, stageCount) in outcomes {
      XCTAssertEqual(stageCount, 6)
      XCTAssertEqual(marker, String(format: "branch_%02d", i))
    }
  }

  func testCancellationBeforeOpenWhileAwaitingOpenHeadersAndMidStream() async throws {
    // 1. Pre-cancelled task BEFORE execute()
    let preCancelTransport = ControllableStreamingTransport { _, _, _ in
      let stream = ControllableServerStream()
      stream.yield(.closed(GRPCStatus(code: .ok)))
      stream.finish()
      return stream
    }
    let dbPre = makeFirestore(transport: preCancelTransport)
    let immediateCancelled = Task<Error?, Never> {
      withUnsafeCurrentTask { $0?.cancel() }
      do {
        _ = try await dbPre.pipeline().collection("c").execute()
        return nil
      } catch {
        return error
      }
    }
    let immediateErr = await immediateCancelled.value
    XCTAssertNotNil(immediateErr)
    XCTAssertTrue(
      immediateErr is CancellationError,
      "Expected CancellationError on pre-cancelled execute(), got \(String(describing: immediateErr))"
    )
    let preReqCount = await preCancelTransport.openedServerStreamRequests.count
    XCTAssertEqual(preReqCount, 0, "Pre-cancelled task must not open RPC stream")

    // 2. Cancel WHILE suspended inside openServerStream (before stream handle is returned)
    let openEnteredExp = expectation(description: "entered openServerStream")
    let openingTransport = ControllableStreamingTransport { _, _, _ in
      openEnteredExp.fulfill()
      try await Task.sleep(nanoseconds: 10_000_000_000)
      return ControllableServerStream()
    }
    let dbOpening = makeFirestore(transport: openingTransport)
    let openingTask = Task<Pipeline.Snapshot, Error> {
      try await dbOpening.pipeline().collection("c").execute()
    }
    await fulfillment(of: [openEnteredExp], timeout: 5.0)
    openingTask.cancel()
    do {
      _ = try await openingTask.value
      XCTFail("Expected CancellationError while suspended in openServerStream")
    } catch is CancellationError {
      // Expected
    } catch {
      XCTFail("Expected CancellationError, got \(type(of: error)): \(error)")
    }

    // 3. Cancel WHILE suspended awaiting headers (after openServerStream returns)
    let streamOpenedExp = expectation(description: "stream opened awaiting headers")
    let streamCancelledExp = expectation(description: "stream cancelled awaiting headers")
    let awaitingHeadersStream = ControllableServerStream {
      streamCancelledExp.fulfill()
    }
    let headersTransport = ControllableStreamingTransport { _, _, _ in
      streamOpenedExp.fulfill()
      return awaitingHeadersStream
    }
    let dbHeaders = makeFirestore(transport: headersTransport)
    let headersTask = Task<Pipeline.Snapshot, Error> {
      try await dbHeaders.pipeline().collection("c").execute()
    }
    await fulfillment(of: [streamOpenedExp], timeout: 5.0)
    try await Task.sleep(nanoseconds: 10_000_000)
    headersTask.cancel()
    await fulfillment(of: [streamCancelledExp], timeout: 5.0)
    do {
      _ = try await headersTask.value
      XCTFail("Expected CancellationError while awaiting headers")
    } catch is CancellationError {
      // Expected
    } catch {
      XCTFail("Expected CancellationError while awaiting headers, got \(type(of: error)): \(error)")
    }
    XCTAssertGreaterThanOrEqual(awaitingHeadersStream.cancelCount, 1)

    // 4. Cancel MID-STREAM between Frame 1 and Frame 2
    let midOpenedExp = expectation(description: "mid-stream opened")
    let midCancelledExp = expectation(description: "mid-stream cancelled")
    let frame1 = try encodePipelineResponseFrame(
      results: [
        (
          name: "projects/probe-proj/databases/(default)/documents/c/d1",
          fields: ["n": .integer(1)],
          createTime: nil,
          updateTime: nil
        ),
      ],
      executionTime: nil
    )
    let midStream = ControllableServerStream {
      midCancelledExp.fulfill()
    }
    let midTransport = ControllableStreamingTransport { _, _, _ in
      midStream.yield(.initialHeaders(GRPCMetadata()))
      midStream.yield(.message(frame1))
      midOpenedExp.fulfill()
      return midStream
    }
    let dbMid = makeFirestore(transport: midTransport)
    let midTask = Task<Pipeline.Snapshot, Error> {
      try await dbMid.pipeline().collection("c").execute()
    }
    await fulfillment(of: [midOpenedExp], timeout: 5.0)
    try await Task.sleep(nanoseconds: 20_000_000)
    midTask.cancel()
    await fulfillment(of: [midCancelledExp], timeout: 5.0)
    do {
      _ = try await midTask.value
      XCTFail("Expected CancellationError mid-stream")
    } catch is CancellationError {
      // Expected
    } catch {
      XCTFail("Expected CancellationError mid-stream, got \(type(of: error)): \(error)")
    }
    XCTAssertGreaterThanOrEqual(midStream.cancelCount, 1)

    // 5. Rapid cancellation race stress (25 iterations)
    for iter in 0 ..< 25 {
      let f1 = try encodePipelineResponseFrame(
        results: [
          (name: nil, fields: ["iter": .integer(Int64(iter))], createTime: nil, updateTime: nil),
        ]
      )
      let raceTransport = ControllableStreamingTransport { _, _, _ in
        let s = ControllableServerStream()
        Task {
          s.yield(.initialHeaders(GRPCMetadata()))
          if iter % 2 == 0 {
            await Task.yield()
          }
          s.yield(.message(f1))
          if iter % 3 == 0 {
            try? await Task.sleep(nanoseconds: 1_000_000)
          }
          s.yield(.closed(GRPCStatus(code: .ok)))
          s.finish()
        }
        return s
      }
      let raceDB = makeFirestore(transport: raceTransport)
      let t = Task<Pipeline.Snapshot, Error> {
        try await raceDB.pipeline().collection("race").execute()
      }
      if iter % 2 == 1 {
        await Task.yield()
      }
      t.cancel()
      do {
        let snap = try await t.value
        XCTAssertEqual(snap.results.count, 1)
      } catch is CancellationError {
        // Expected
      } catch {
        XCTFail(
          "Unexpected non-CancellationError in race iter \(iter): \(type(of: error)) \(error)"
        )
      }
    }
  }

  func testDisableEnableNetworkAndTerminateLifecycleIncludingMidStreamTerminate() async throws {
    let okFrame = try encodePipelineResponseFrame(
      results: [(name: nil, fields: ["ok": .boolean(true)], createTime: nil, updateTime: nil)]
    )
    let transport = ControllableStreamingTransport { _, _, _ in
      let s = ControllableServerStream()
      s.yield(.initialHeaders(GRPCMetadata()))
      s.yield(.message(okFrame))
      s.yield(.closed(GRPCStatus(code: .ok)))
      s.finish()
      return s
    }
    let db = makeFirestore(transport: transport)
    let pipe = db.pipeline().collection("items")

    // Disable network BEFORE execute -> .unavailable, 0 RPCs
    try await db.disableNetwork()
    await assertExecuteFails(pipe, code: .unavailable, transport: transport)

    // Enable network -> execute succeeds
    try await db.enableNetwork()
    let snap1 = try await pipe.execute()
    XCTAssertEqual(snap1.results.count, 1)
    XCTAssertEqual(snap1.results[0].get("ok") as? Bool, true)
    let countAfter1 = await transport.openedServerStreamRequests.count
    XCTAssertEqual(countAfter1, 1)

    // Callback disableNetwork immediately followed by async execute() must observe offline
    let disableDone = expectation(description: "disableNetwork callback")
    db.disableNetwork { err in
      XCTAssertNil(err)
      disableDone.fulfill()
    }
    await assertExecuteFails(pipe, code: .unavailable, transport: transport)
    await fulfillment(of: [disableDone], timeout: 5.0)

    // Re-enable -> succeeds
    try await db.enableNetwork()
    let snap2 = try await pipe.execute()
    XCTAssertEqual(snap2.results.count, 1)

    // Terminate -> execute on BOTH pre-existing and newly built pipelines fails .failedPrecondition
    try await db.terminate()
    let shutdowns = await transport.shutdownCount
    XCTAssertEqual(shutdowns, 1)
    await assertExecuteFails(pipe, code: .failedPrecondition, transport: transport)
    let newPipe = db.pipeline().collection("items")
    await assertExecuteFails(newPipe, code: .failedPrecondition, transport: transport)

    // Terminate while a stream is actively open -> shutdown closes the stream cleanly without hang
    let openExp = expectation(description: "in-flight stream opened before terminate")
    let inFlightStream = ControllableServerStream()
    let termTransport = ControllableStreamingTransport(
      streamFactory: { _, _, _ in
        inFlightStream.yield(.initialHeaders(GRPCMetadata()))
        openExp.fulfill()
        return inFlightStream
      },
      onShutdown: {
        inFlightStream.yield(
          .closed(GRPCStatus(code: .unavailable, message: "Transport shut down"))
        )
        inFlightStream.finish()
      }
    )
    let dbTerm = makeFirestore(transport: termTransport)
    let inFlightTask = Task<Pipeline.Snapshot, Error> {
      try await dbTerm.pipeline().collection("items").execute()
    }
    await fulfillment(of: [openExp], timeout: 5.0)
    try await dbTerm.terminate()
    do {
      _ = try await inFlightTask.value
      XCTFail("Expected in-flight pipeline to fail after terminate()")
    } catch {
      let nsErr = error as NSError
      XCTAssertEqual(nsErr.domain, FirestoreErrorDomain)
      XCTAssertEqual(nsErr.code, FirestoreErrorCode.unavailable.rawValue)
    }
  }

  func testUnauthenticatedInvalidatesAuthAndAppCheckTokensOnce() async throws {
    // Case A: openServerStream throws UNAUTHENTICATED
    let authA = CountingAuthProvider()
    let appCheckA = CountingAppCheckProvider()
    let transportA = ControllableStreamingTransport { _, _, _ in
      throw GRPCStatus(code: .unauthenticated, message: "Invalid token at open")
    }
    let dbA = makeFirestore(
      transport: transportA,
      authProvider: authA,
      appCheckProvider: appCheckA
    )
    await assertExecuteFails(
      dbA.pipeline().collection("books"),
      code: .unauthenticated,
      messageContains: "Invalid token at open"
    )
    let authInvA = await authA.invalidateCount
    let appCheckInvA = await appCheckA.invalidateCount
    XCTAssertEqual(authInvA, 1)
    XCTAssertEqual(appCheckInvA, 1)

    // Case B: Mid-stream UNAUTHENTICATED after frame 1
    let authB = CountingAuthProvider()
    let appCheckB = CountingAppCheckProvider()
    let frame1 = try encodePipelineResponseFrame(
      results: [(name: nil, fields: ["a": .integer(1)], createTime: nil, updateTime: nil)]
    )
    let transportB = ControllableStreamingTransport { _, _, _ in
      let s = ControllableServerStream()
      s.yield(.initialHeaders(GRPCMetadata()))
      s.yield(.message(frame1))
      s.yield(.closed(GRPCStatus(code: .unauthenticated, message: "Expired mid-stream")))
      s.finish()
      return s
    }
    let dbB = makeFirestore(
      transport: transportB,
      authProvider: authB,
      appCheckProvider: appCheckB
    )
    await assertExecuteFails(
      dbB.pipeline().collection("books"),
      code: .unauthenticated,
      messageContains: "Expired mid-stream"
    )
    let authInvB = await authB.invalidateCount
    let appCheckInvB = await appCheckB.invalidateCount
    XCTAssertEqual(authInvB, 1)
    XCTAssertEqual(appCheckInvB, 1)

    // Case C: Non-unauthenticated error (.permissionDenied) must NOT invalidate tokens
    let authC = CountingAuthProvider()
    let appCheckC = CountingAppCheckProvider()
    let transportC = ControllableStreamingTransport { _, _, _ in
      let s = ControllableServerStream()
      s.yield(.closed(GRPCStatus(code: .permissionDenied, message: "Denied")))
      s.finish()
      return s
    }
    let dbC = makeFirestore(
      transport: transportC,
      authProvider: authC,
      appCheckProvider: appCheckC
    )
    await assertExecuteFails(dbC.pipeline().collection("books"), code: .permissionDenied)
    let authInvC = await authC.invalidateCount
    let appCheckInvC = await appCheckC.invalidateCount
    XCTAssertEqual(authInvC, 0)
    XCTAssertEqual(appCheckInvC, 0)

    // Case D: Empty .ok stream must throw .internal
    let transportEmpty = ControllableStreamingTransport { _, _, _ in
      let s = ControllableServerStream()
      s.yield(.initialHeaders(GRPCMetadata()))
      s.yield(.closed(GRPCStatus(code: .ok)))
      s.finish()
      return s
    }
    let dbEmpty = makeFirestore(transport: transportEmpty)
    await assertExecuteFails(
      dbEmpty.pipeline().collection("books"),
      code: .internal,
      messageContains: "empty"
    )
  }

  // MARK: - Area 2: PipelineResult Bridging, Escaped Keys, BSON & Bug Reproducers

  func testPipelineResultNullEscapedKeysBSONLeafInvariantsAndAliasedMetadata() throws {
    let db = makeFirestore()
    let serializer = RemoteSerializer(databaseID: db.databaseID)

    let frame = try encodePipelineResponseFrame(
      results: [
        (
          name: nil,
          fields: [
            "topNull": .null,
            "__name__": .string("not-a-document-ref"),
            "__create_time__": .integer(999),
            "__update_time__": .boolean(true),
            "nested": .map([
              RawUTF8Key("innerNull"): .null,
              RawUTF8Key("val"): .integer(7),
            ]),
            "a.b": .map([
              RawUTF8Key("c.d"): .string("dotted-leaf"),
            ]),
            "key`tick": .map([
              RawUTF8Key("slash/path"): .map([
                RawUTF8Key("space key"): .map([
                  RawUTF8Key("back\\slash"): .string("escaped-leaf"),
                ]),
              ]),
            ]),
            "rx": .regex(pattern: "^abc$", options: "i"),
            "dec": .decimal128("42.5"),
            "bts": .bsonTimestamp(seconds: 100, increment: 5),
            "blob128": .bsonBinary(subtype: 128, payload: Data([0xAA])),
          ],
          createTime: nil,
          updateTime: nil
        ),
      ]
    )
    let decoded = try serializer.decodeExecutePipelineResponseBytes(frame)
    let snap = Pipeline.Snapshot(coreResult: decoded, firestore: db)
    XCTAssertEqual(snap.results.count, 1)
    let res = snap.results[0]

    // Nameless row metadata MUST be nil even when aliased fields exist in data
    XCTAssertNil(res.ref)
    XCTAssertNil(res.id)
    XCTAssertNil(res.createTime)
    XCTAssertNil(res.updateTime)

    // Aliased metadata fields accessible via data & get()
    XCTAssertEqual(res.data["__name__"] as? String, "not-a-document-ref")
    XCTAssertEqual(res.get("__name__") as? String, "not-a-document-ref")
    XCTAssertEqual(
      res.get(FirebaseFirestore.FieldPath.documentID()) as? String,
      "not-a-document-ref"
    )
    XCTAssertEqual(res.get(Field("__name__")) as? String, "not-a-document-ref")
    XCTAssertEqual(res.get("__create_time__") as? Int, 999)
    XCTAssertEqual(res.get("__update_time__") as? Bool, true)

    // Explicit top-level nil vs missing field
    XCTAssertTrue(res.data.keys.contains("topNull"))
    XCTAssertNil(res.data["topNull"] ?? "unexpected")
    XCTAssertFalse(res.data.keys.contains("doesNotExist"))
    XCTAssertNil(res.get("topNull"))
    XCTAssertNil(res.get("doesNotExist"))
    XCTAssertNil(res.get("nested.innerNull"))
    XCTAssertNil(res.get("nested.missing"))
    XCTAssertEqual(res.get("nested.val") as? Int, 7)

    // Escaped keys via FieldPath and Field(FieldPath(...))
    let dotPath = FirebaseFirestore.FieldPath(["a.b", "c.d"])
    XCTAssertEqual(res.get(dotPath) as? String, "dotted-leaf")
    XCTAssertEqual(res.get(Field(dotPath)) as? String, "dotted-leaf")

    let specialPath = FirebaseFirestore.FieldPath([
      "key`tick", "slash/path", "space key", "back\\slash",
    ])
    XCTAssertEqual(res.get(specialPath) as? String, "escaped-leaf")
    XCTAssertEqual(res.get(Field(specialPath)) as? String, "escaped-leaf")

    // BSON atomic leaf invariant: cannot traverse into internal BSON sentinel keys
    XCTAssertNil(res.get("rx.__regex__"))
    XCTAssertNil(res.get("rx.__regex__.pattern"))
    XCTAssertNil(res.get("dec.__decimal128__"))
    XCTAssertNil(res.get("bts.__request_timestamp__.seconds"))
    XCTAssertNil(res.get("blob128.__binary__"))
  }

  func testAll9BSONTypesInResultConstantsLiteralsExpressionsAndRawStage() throws {
    let db = makeFirestore()
    let serializer = RemoteSerializer(databaseID: db.databaseID)

    let minKey = MinKey()
    let maxKey = MaxKey()
    let i32 = Int32Value(-123_456)
    let dec = Decimal128Value("99999999999999999999.123456789")
    let oid = BSONObjectId("507f1f77bcf86cd799439011")
    let bts = BSONTimestamp(seconds: 1_700_000_000, increment: 42)
    let rx = RegexValue(pattern: "^abc[0-9]+$", options: "im")
    let blob0 = Blob(bytes: Data([0x01, 0x02, 0x03]))
    let blob128 = Blob(bsonBinary: Data([0xDE, 0xAD, 0xBE, 0xEF]), subtype: 128)
    let vec = FirebaseFirestore.VectorValue([1.25, -2.5, 3.75])

    let frame = try encodePipelineResponseFrame(
      results: [
        (
          name: "projects/probe-proj/databases/(default)/documents/bson/doc1",
          fields: [
            "minKey": .minKey(),
            "maxKey": .maxKey(),
            "i32": .int32(-123_456),
            "dec": .decimal128("99999999999999999999.123456789"),
            "oid": .bsonObjectId("507f1f77bcf86cd799439011"),
            "bts": .bsonTimestamp(seconds: 1_700_000_000, increment: 42),
            "rx": .regex(pattern: "^abc[0-9]+$", options: "im"),
            "blob0": .bytes(Data([0x01, 0x02, 0x03])),
            "blob128": .bsonBinary(subtype: 128, payload: Data([0xDE, 0xAD, 0xBE, 0xEF])),
            "vec": .vector(FirestoreCore.VectorValue([1.25, -2.5, 3.75])),
          ],
          createTime: FirestoreCore.Timestamp(seconds: 100, nanoseconds: 0),
          updateTime: FirestoreCore.Timestamp(seconds: 200, nanoseconds: 0)
        ),
      ]
    )
    let decoded1 = try serializer.decodeExecutePipelineResponseBytes(frame)
    let decoded2 = try serializer.decodeExecutePipelineResponseBytes(frame)
    XCTAssertEqual(decoded1, decoded2)

    let res = Pipeline.Snapshot(coreResult: decoded1, firestore: db).results[0]
    XCTAssertEqual(res.id, "doc1")
    XCTAssertEqual(res.ref?.path, "bson/doc1")
    XCTAssertEqual(res.get("minKey") as? MinKey, minKey)
    XCTAssertEqual(res.get("maxKey") as? MaxKey, maxKey)
    XCTAssertEqual(res.get("i32") as? Int32Value, i32)
    XCTAssertEqual(res.get("dec") as? Decimal128Value, dec)
    XCTAssertEqual(res.get("oid") as? BSONObjectId, oid)
    XCTAssertEqual(res.get("bts") as? BSONTimestamp, bts)
    XCTAssertEqual(res.get("rx") as? RegexValue, rx)
    XCTAssertEqual(res.get("blob0") as? Data, Data([0x01, 0x02, 0x03]))
    XCTAssertEqual(res.get("blob128") as? Blob, blob128)
    XCTAssertEqual((res.get("blob128") as? Blob)?.subtype, 128)
    XCTAssertEqual(res.get("vec") as? FirebaseFirestore.VectorValue, vec)

    let bsonObjs: [AnyHashable] = [
      res.data["minKey"] as! MinKey,
      res.data["maxKey"] as! MaxKey,
      res.data["i32"] as! Int32Value,
      res.data["dec"] as! Decimal128Value,
      res.data["oid"] as! BSONObjectId,
      res.data["bts"] as! BSONTimestamp,
      res.data["rx"] as! RegexValue,
      res.data["blob128"] as! Blob,
      res.data["vec"] as! FirebaseFirestore.VectorValue,
    ]
    XCTAssertEqual(Set(bsonObjs).count, 9)

    let allBsonSendables: [String: Sendable] = [
      "minKey": minKey,
      "maxKey": maxKey,
      "i32": i32,
      "dec": dec,
      "oid": oid,
      "bts": bts,
      "rx": rx,
      "blob0": blob0,
      "blob128": blob128,
      "vec": vec,
    ]
    let pipe = db.pipeline()
      .literals([allBsonSendables])
      .where(
        Field("minKey").equal(minKey)
          && Field("maxKey").equal(maxKey)
          && Field("i32").equal(i32)
          && Field("dec").equal(dec)
          && Field("oid").equal(oid)
          && Field("bts").equal(bts)
          && Field("rx").equal(rx)
          && Field("blob0").equal(blob0)
          && Field("blob128").equal(blob128)
          && Field("vec").equal(vec)
      )
      .addFields([
        ArrayExpression([minKey, maxKey, i32, dec, oid, bts, rx, blob0, blob128, vec]).as("arr"),
        MapExpression(allBsonSendables).as("mp"),
      ])
      .rawStage(
        name: "custom_bson",
        params: [minKey, maxKey, i32, dec, oid, bts, rx, blob0, blob128, vec, allBsonSendables],
        options: allBsonSendables
      )

    let sp = try pipe.buildStructuredPipeline(databaseID: db.databaseID)
    let wireBytes = try serializer.encodeExecutePipelineRequestBytes(sp)
    XCTAssertFalse(wireBytes.isEmpty)

    if case let .map(litFields) = sp.stages[0].args[0] {
      XCTAssertEqual(litFields[RawUTF8Key("blob0")], .value(.bytes(Data([0x01, 0x02, 0x03]))))
      XCTAssertEqual(
        litFields[RawUTF8Key("blob128")],
        .value(.bsonBinary(subtype: 128, payload: Data([0xDE, 0xAD, 0xBE, 0xEF])))
      )
    } else {
      XCTFail("Expected map arg in literals stage")
    }
  }

  /// BUG REPRODUCER #1: `PipelineHelper.convertArrayToSendable` and `convertMapToSendable` check
  /// `$0 is NSNumber` BEFORE `$0 is Bool`. On Apple platforms `Swift.Bool` bridges to `NSNumber`
  /// (`__NSCFBoolean`), so `[Bool]`, `[String: Bool]`, and mixed `[Int, Bool]` / `[String: Int]`+
  /// `Bool` collections are hijacked into `[NSNumber]` / `[String: NSNumber]`, making the `Bool`
  /// branches unreachable dead code and coercing `Bool` elements to `__NSCFBoolean` (which casts
  /// to `Int` and breaks `[Bool]` / `[String: Bool]` type identity).
  func testBugRepro_PipelineResultBoolCollectionsHijackedByNSNumberCheck() throws {
    let db = makeFirestore()
    let serializer = RemoteSerializer(databaseID: db.databaseID)

    let frame = try encodePipelineResponseFrame(
      results: [
        (
          name: nil,
          fields: [
            "topBoolTrue": .boolean(true),
            "boolArray": .array([.boolean(true), .boolean(false)]),
            "boolMap": .map([RawUTF8Key("t"): .boolean(true), RawUTF8Key("f"): .boolean(false)]),
            "mixedArray": .array([.integer(1), .boolean(true), .integer(0), .boolean(false)]),
            "mixedMap": .map([
              RawUTF8Key("one"): .integer(1),
              RawUTF8Key("yes"): .boolean(true),
              RawUTF8Key("zero"): .integer(0),
              RawUTF8Key("no"): .boolean(false),
            ]),
            "nestedHetero": .array([
              .array([.integer(1), .string("two"), .boolean(true), .null, .decimal128("1.5")]),
            ]),
          ],
          createTime: nil,
          updateTime: nil
        ),
      ]
    )
    let decoded = try serializer.decodeExecutePipelineResponseBytes(frame)
    let res = Pipeline.Snapshot(coreResult: decoded, firestore: db).results[0]

    // Baseline: top-level Bool preserves native Swift Bool (as? Int == nil), and nested
    // heterogeneous arrays preserve boolean identity alongside Int, String, NSNull, Decimal128.
    XCTAssertNil(res.get("topBoolTrue") as? Int)
    let heteroInner = try XCTUnwrap((res.get("nestedHetero") as? [Any])?.first as? [Any])
    XCTAssertTrue(
      type(of: heteroInner[2]) == Bool.self
        || ((heteroInner[2] as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false),
      "Nested heterogeneous Bool must preserve boolean identity"
    )
    XCTAssertEqual(heteroInner[2] as? Bool, true)
    XCTAssertTrue(heteroInner[3] is NSNull)
    XCTAssertEqual(heteroInner[4] as? Decimal128Value, Decimal128Value("1.5"))

    // 1. Homogeneous [Bool] MUST stay [Bool] (not Array<NSNumber>), must NOT cast to [Int],
    //    and MUST equal AnyHashable([true, false]).
    let boolArr = try XCTUnwrap(res.get("boolArray"))
    XCTAssertTrue(
      type(of: boolArr) == [Bool].self,
      "Expected [Bool], got \(type(of: boolArr))"
    )
    XCTAssertNil(
      boolArr as? [Int],
      "Bool array [true, false] must NOT cast to [Int] (actual type: \(type(of: boolArr)))"
    )
    if let hashable = boolArr as? AnyHashable {
      XCTAssertEqual(
        hashable,
        AnyHashable([true, false]),
        "AnyHashable(boolArray) must equal AnyHashable([true, false])"
      )
    } else {
      XCTFail("Expected Hashable boolArray")
    }

    // 2. Homogeneous [String: Bool] MUST stay [String: Bool] (not Dictionary<String, NSNumber>),
    //    must NOT cast to [String: Int], and MUST equal AnyHashable(["t": true, "f": false]).
    let boolMap = try XCTUnwrap(res.get("boolMap"))
    XCTAssertTrue(
      type(of: boolMap) == [String: Bool].self,
      "Expected [String: Bool], got \(type(of: boolMap))"
    )
    XCTAssertNil(
      boolMap as? [String: Int],
      "Bool map must NOT cast to [String: Int] (actual type: \(type(of: boolMap)))"
    )
    if let hashable = boolMap as? AnyHashable {
      XCTAssertEqual(
        hashable,
        AnyHashable(["t": true, "f": false]),
        "AnyHashable(boolMap) must equal AnyHashable([\"t\": true, \"f\": false])"
      )
    } else {
      XCTFail("Expected Hashable boolMap")
    }

    // 3. Mixed [Int, Bool] and [String: Int/Bool] MUST NOT be typed as homogeneous
    //    [NSNumber] / [String: NSNumber], and must preserve the Bool vs integer distinction.
    let rawMixedArr = try XCTUnwrap(res.get("mixedArray"))
    XCTAssertFalse(
      type(of: rawMixedArr) == [NSNumber].self,
      "Mixed [Int, Bool] array must not be classified as homogeneous [NSNumber]"
    )
    let mixedArr = try XCTUnwrap(rawMixedArr as? [Any])
    XCTAssertEqual(mixedArr.count, 4)
    if let num0 = mixedArr[0] as? NSNumber {
      XCTAssertNotEqual(CFGetTypeID(num0), CFBooleanGetTypeID(), "Int 1 must not be CFBoolean")
    } else {
      XCTFail("Expected numeric element at mixedArr[0]")
    }
    XCTAssertTrue(
      type(of: mixedArr[1]) == Bool.self
        || ((mixedArr[1] as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false),
      "Bool true at mixedArr[1] must preserve boolean identity"
    )

    let rawMixedMap = try XCTUnwrap(res.get("mixedMap"))
    XCTAssertFalse(
      type(of: rawMixedMap) == [String: NSNumber].self,
      "Mixed [String: Int/Bool] map must not be classified as homogeneous [String: NSNumber]"
    )
    let mixedMap = try XCTUnwrap(rawMixedMap as? [String: Any])
    if let numOne = mixedMap["one"] as? NSNumber {
      XCTAssertNotEqual(CFGetTypeID(numOne), CFBooleanGetTypeID(), "Int 1 must not be CFBoolean")
    } else {
      XCTFail("Expected numeric value at mixedMap[one]")
    }
    let yesVal = try XCTUnwrap(mixedMap["yes"])
    XCTAssertTrue(
      type(of: yesVal) == Bool.self
        || ((yesVal as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false),
      "Bool true at mixedMap[yes] must preserve boolean identity"
    )
  }

  /// BUG REPRODUCER #2: `PipelineHelper.convertArrayToSendable` and `convertMapToSendable`
  /// return non-`Hashable` `[Sendable]` / `[String: Sendable]` for nested maps, nested arrays,
  /// heterogeneous collections, and BSON/Timestamp/NSNull collections. In shipping iOS
  /// (`FSTUserDataWriter`), all arrays/maps bridge as `Hashable` (`NSArray`/`NSDictionary`),
  /// so `result.data as! [String: AnyHashable?]` (used directly by `QueryToPipelineTests.swift:38`)
  /// always succeeds. In SwiftRewrite, that cast returns `nil` (crashing `as!`).
  func testBugRepro_PipelineResultDataAnyHashableCastFailsOnNestedHeterogeneousAndBSONCollections()
    throws {
    let db = makeFirestore()
    let serializer = RemoteSerializer(databaseID: db.databaseID)

    let cases: [(String, [String: FirestoreValue])] = [
      (
        "nested_map",
        ["awards": .map([RawUTF8Key("others"): .map([RawUTF8Key("year"): .integer(1980)])])]
      ),
      (
        "nested_array",
        [
          "matrix": .array([
            .array([.integer(1), .integer(2)]),
            .array([.integer(3), .integer(4)]),
          ]),
        ]
      ),
      (
        "heterogeneous_array",
        ["mixed": .array([.integer(1), .string("two"), .boolean(true), .null])]
      ),
      (
        "heterogeneous_map",
        ["meta": .map([RawUTF8Key("count"): .integer(1), RawUTF8Key("label"): .string("hi")])]
      ),
      (
        "map_with_nested_null",
        ["obj": .map([RawUTF8Key("k"): .null])]
      ),
      (
        "bson_array",
        ["decs": .array([.decimal128("1.5"), .decimal128("2.5")])]
      ),
      (
        "timestamp_array",
        ["ts": .array([.timestamp(FirestoreCore.Timestamp(seconds: 10, nanoseconds: 0))])]
      ),
      (
        "mixed_int_bool_array",
        ["mixed": .array([.integer(1), .boolean(true)])]
      ),
      (
        "mixed_int_bool_map",
        ["mixed": .map([RawUTF8Key("one"): .integer(1), RawUTF8Key("yes"): .boolean(true)])]
      ),
    ]

    for (label, fields) in cases {
      let frame = try encodePipelineResponseFrame(
        results: [(name: nil, fields: fields, createTime: nil, updateTime: nil)]
      )
      let decoded = try serializer.decodeExecutePipelineResponseBytes(frame)
      let res = Pipeline.Snapshot(coreResult: decoded, firestore: db).results[0]
      XCTAssertNotNil(
        res.data as? [String: AnyHashable?],
        "PipelineResult.data for '\(label)' MUST cast to [String: AnyHashable?] (shipping iOS parity with QueryToPipelineTests.swift:38)"
      )
    }

    // Also verify empty array/map AnyHashable equality against typed empty collections
    let emptyFrame = try encodePipelineResponseFrame(
      results: [(
        name: nil,
        fields: ["emptyArr": .array([]), "emptyMap": .map([:])],
        createTime: nil,
        updateTime: nil
      )]
    )
    let emptyDecoded = try serializer.decodeExecutePipelineResponseBytes(emptyFrame)
    let emptyRes = Pipeline.Snapshot(coreResult: emptyDecoded, firestore: db).results[0]
    let emptyHashable = try XCTUnwrap(emptyRes.data as? [String: AnyHashable?])
    XCTAssertEqual(
      emptyHashable,
      ["emptyArr": [String](), "emptyMap": [String: String]()],
      "Empty array/map in PipelineResult.data must compare equal to typed empty Swift collections in AnyHashable"
    )
  }

  func testPipelineResultPreservesDepth100NestedMapWithoutTruncatingToNSNull() throws {
    let db = makeFirestore()
    var current: FirestoreValue = .string("deep-leaf")
    for level in stride(from: 100, through: 2, by: -1) {
      current = .map([RawUTF8Key("l\(level)"): current])
    }
    let coreResult = PipelineDocumentResult(
      key: nil,
      data: ObjectValue([RawUTF8Key("l1"): current]),
      createTime: nil,
      updateTime: nil
    )
    let res = PipelineResult(coreResult: coreResult, firestore: db)

    var cursor: Any? = res.data["l1"] ?? nil
    for level in 2 ... 100 {
      guard let dict = cursor as? [String: Any] else {
        XCTFail("Expected dictionary at level \(level), got \(String(describing: cursor))")
        return
      }
      cursor = dict["l\(level)"]
    }
    XCTAssertEqual(cursor as? String, "deep-leaf")

    let deepPath = FirebaseFirestore.FieldPath((1 ... 100).map { "l\($0)" })
    XCTAssertEqual(res.get(deepPath) as? String, "deep-leaf")
  }

  // MARK: - Area 3: Subqueries, Windows, DML, rawStage, QueryToPipeline & Deferred Errors

  func testFiveLevelNestedSubqueriesAndIsolatedSubcollectionExecution() async throws {
    let transport = ControllableStreamingTransport { _, _, _ in
      let frame = try encodePipelineResponseFrame(
        results: [(name: nil, fields: ["ok": .boolean(true)], createTime: nil, updateTime: nil)]
      )
      let s = ControllableServerStream()
      s.yield(.initialHeaders(GRPCMetadata()))
      s.yield(.message(frame))
      s.yield(.closed(GRPCStatus(code: .ok)))
      s.finish()
      return s
    }
    let db = makeFirestore(transport: transport)

    let sub = Subcollection("items")
      .where(Field("active").equal(true))
      .select([Field("name"), CurrentDocument().as("doc")])
    await assertExecuteFails(
      sub,
      code: .invalidArgument,
      messageContains: "without a database",
      transport: transport
    )

    let lvl5 = Subcollection("l5")
      .where(Field("owner").equal(Variable("v4")))
      .aggregate([CountAll().as("cnt")])
      .toScalarExpression()
    let lvl4 = Subcollection("l4")
      .define([Field("id").as("v4")])
      .addFields([lvl5.as("l5Count"), CurrentDocument().as("selfDoc")])
      .toArrayExpression()
    let lvl3 = Subcollection("l3")
      .where(Field("parent").equal(Variable("v2")))
      .addFields([lvl4.as("l4Items")])
      .toArrayExpression()
    let lvl2 = Subcollection("l2")
      .define([Field("id").as("v2")])
      .addFields([lvl3.as("l3Items")])
      .toArrayExpression()
    let outer = db.pipeline()
      .collection("roots")
      .define([Field("id").as("rootId")])
      .addFields([
        lvl2.as("l2Items"),
        sub.toArrayExpression().as("reusedSub"),
      ])

    let stages = try outer.buildCoreStages(databaseID: db.databaseID)
    XCTAssertEqual(stages.map { $0.name }, ["collection", "let", "add_fields"])
    let serializer = RemoteSerializer(databaseID: db.databaseID)
    let reqBytes = try serializer.encodeExecutePipelineRequestBytes(
      StructuredPipeline(stages: stages)
    )
    XCTAssertFalse(reqBytes.isEmpty)

    let snap = try await outer.execute()
    XCTAssertEqual(snap.results.count, 1)
    let rpcCount = await transport.openedServerStreamRequests.count
    XCTAssertEqual(rpcCount, 1)
  }

  func testExhaustiveDeferredErrorPropagationAcrossAllStagesAndExpressions() async {
    let transport = ControllableStreamingTransport()
    let db = makeFirestore(transport: transport)

    let dupAliasSub = Subcollection("s").select([Field("a").as("dup"), Field("b").as("dup")])
    let emptyLitSub = db.pipeline().literals([])
    let fvLitSub = db.pipeline().literals([["a": ["b": [["c": FieldValue.serverTimestamp()]]]]])
    let emptyInsertSub = db.pipeline().collection("c").insert(collectionPath: "")
    let emptyUpsertSub = db.pipeline().collection("c").upsert(collectionPath: "")

    let invalidExprs: [(String, FirebaseFirestore.Expression, FirestoreErrorCode.Code, String)] = [
      ("dupAlias", dupAliasSub.toScalarExpression(), .invalidArgument, "Duplicate alias 'dup'"),
      ("emptyLiterals", emptyLitSub.toArrayExpression(), .invalidArgument, "at least one document"),
      (
        "fvInLiterals",
        fvLitSub.toArrayExpression(),
        .invalidArgument,
        "FieldValue.serverTimestamp()"
      ),
      (
        "emptyInsert",
        emptyInsertSub.toArrayExpression(),
        .invalidArgument,
        "collectionPath must not be empty"
      ),
      (
        "emptyUpsert",
        emptyUpsertSub.toArrayExpression(),
        .invalidArgument,
        "collectionPath must not be empty"
      ),
      ("errorExpr", ErrorExpression("boom"), .unimplemented, "TODO"),
      ("score", Score(), .unimplemented, "TODO"),
      ("docMatches", DocumentMatches("hello"), .unimplemented, "TODO"),
      (
        "geoDistance",
        Field("loc").geoDistance(GeoPoint(latitude: 1, longitude: 2)),
        .unimplemented,
        "TODO"
      ),
      (
        "searchSub",
        Subcollection("s").search(query: "hi").toArrayExpression(),
        .unimplemented,
        "TODO"
      ),
      (
        "forceIndexSub",
        db.pipeline().collection("c", forceIndex: "idx").toArrayExpression(),
        .unimplemented,
        "TODO"
      ),
    ]

    for (_, badExpr, expectedCode, expectedSub) in invalidExprs {
      let badBool = badExpr.equal(1)

      let pipelines: [Pipeline] = [
        db.pipeline().collection("c").where(badBool),
        db.pipeline().collection("c").select([badExpr.as("out")]),
        db.pipeline().collection("c").addFields([badExpr.as("out")]),
        db.pipeline().collection("c").define([badExpr.as("v")]),
        db.pipeline().collection("c").distinct([badExpr.as("g")]),
        db.pipeline().collection("c").aggregate([badExpr.sum().as("s")]),
        db.pipeline().collection("c").aggregate([CountAll().as("c")], groups: [badExpr.as("g")]),
        db.pipeline().collection("c").addWindowFields(
          window: WindowSpec.partition([badExpr]),
          fields: [CountAll().as("c")]
        ),
        db.pipeline().collection("c").addWindowFields(
          window: WindowSpec.sort(badExpr.ascending()),
          fields: [CountAll().as("c")]
        ),
        db.pipeline().collection("c").addWindowFields(
          window: WindowSpec.documents(preceding: badExpr, following: .current),
          fields: [CountAll().as("c")]
        ),
        db.pipeline().collection("c").addWindowFields(
          window: WindowSpec.documents(preceding: .current, following: badExpr),
          fields: [CountAll().as("c")]
        ),
        db.pipeline().collection("c").addWindowFields(
          window: WindowSpec.range(preceding: 1, following: 1, unit: badExpr),
          fields: [CountAll().as("c")]
        ),
        db.pipeline().collection("c").addWindowFields(
          fields: [badExpr.sum().over(WindowSpec.documents(preceding: 1, following: 1)).as("w")]
        ),
        db.pipeline().collection("c").addWindowFields(
          fields: [Field("x").sum().over(WindowSpec.partition([badExpr])).as("w")]
        ),
        db.pipeline().collection("c").addWindowFields(
          fields: [CountAll().as("c")],
          options: ["opt": badExpr]
        ),
        db.pipeline().collection("c").unnest(badExpr.as("u")),
        db.pipeline().collection("c").sort([badExpr.ascending()]),
        db.pipeline().collection("c").replace(with: badExpr),
        db.pipeline().collection("c").update(badExpr.as("f")),
        db.pipeline().collection("c").insert(collectionPath: "dst", documentIdExpression: badExpr),
        db.pipeline().collection("c").upsert(collectionPath: "dst", documentIdExpression: badExpr),
        db.pipeline().collection("c").upsert(badExpr.as("f")),
        db.pipeline().collection("c").rawStage(name: "x", params: [badExpr]),
        db.pipeline().collection("c").rawStage(name: "x", params: [["k": badExpr]]),
        db.pipeline().collection("c").rawStage(name: "x", params: [[badExpr]]),
        db.pipeline().collection("c").rawStage(name: "x", params: [], options: ["k": badExpr]),
        db.pipeline().collection("c").addFields([ArrayExpression([1, badExpr]).as("a")]),
        db.pipeline().collection("c").addFields([MapExpression(["k": badExpr]).as("m")]),
        db.pipeline().collection("c").addFields([
          ConditionalExpression(badBool, then: Constant(1), else: Constant(0)).as("c"),
        ]),
        db.pipeline().collection("c").addFields([
          ConditionalExpression(Field("a").equal(1), then: badExpr, else: Constant(0)).as("c"),
        ]),
        db.pipeline().collection("c").addFields([
          ConditionalExpression(Field("a").equal(1), then: Constant(1), else: badExpr).as("c"),
        ]),
        db.pipeline().collection("c").addFields([
          switchOn(Field("a").equal(1), Constant(1), badExpr).as("s"),
        ]),
        db.pipeline().collection("c").where(Field("a").equal(1) && badBool),
        db.pipeline().collection("c").where(Field("a").equal(1) || badBool),
        db.pipeline().collection("c").where(Field("a").equal(1) ^ badBool),
        db.pipeline().collection("c").where(!badBool),
        db.pipeline().collection("c").where(nor(Field("a").equal(1), badBool)),
        db.pipeline().collection("c").addFields([
          Subcollection("a").addFields([
            Subcollection("b").addFields([
              Subcollection("c").addFields([
                Subcollection("d").select([badExpr.as("z")]).toScalarExpression().as("d"),
              ]).toArrayExpression().as("c"),
            ]).toArrayExpression().as("b"),
          ]).toArrayExpression().as("a"),
        ]),
      ]

      for p in pipelines {
        await assertExecuteFails(
          p,
          code: expectedCode,
          messageContains: expectedSub,
          transport: transport
        )
      }
    }

    for (badPipe, expectedCode) in [
      (db.pipeline().literals([]), FirestoreErrorCode.Code.invalidArgument),
      (
        db.pipeline().collection("c").insert(collectionPath: ""),
        FirestoreErrorCode.Code.invalidArgument
      ),
      (db.pipeline().collection("c").search(query: "q"), FirestoreErrorCode.Code.unimplemented),
      (
        db.pipeline().collection("c", forceIndex: "idx"),
        FirestoreErrorCode.Code.unimplemented
      ),
    ] {
      await assertExecuteFails(
        db.pipeline().collection("base").union(with: badPipe),
        code: expectedCode,
        transport: transport
      )
    }

    // Cross-DB DocumentReference buried inside Constant, literals, ArrayExpression, MapExpression.
    let otherDB = makeFirestore(projectID: "other-proj", databaseID: "(default)")
    let foreignRef = otherDB.document("books/b1")
    for foreignPipe in [
      db.pipeline().collection("books").where(Field("ref").equal(foreignRef)),
      db.pipeline().literals([["ref": foreignRef]]),
      db.pipeline().collection("books").addFields([ArrayExpression([foreignRef]).as("a")]),
      db.pipeline().collection("books").addFields([MapExpression(["r": foreignRef]).as("m")]),
      db.pipeline().collection("books").rawStage(name: "x", params: [foreignRef]),
    ] {
      await assertExecuteFails(
        foreignPipe,
        code: .invalidArgument,
        messageContains: "Document Reference is for database",
        transport: transport
      )
    }
  }

  func testLiteralsDeepFieldValueValidationAllSentinels() async {
    let transport = ControllableStreamingTransport()
    let db = makeFirestore(transport: transport)

    let sentinels: [(FieldValue, String)] = [
      (FieldValue.delete(), "FieldValue.delete()"),
      (FieldValue.serverTimestamp(), "FieldValue.serverTimestamp()"),
      (FieldValue.increment(Int64(1)), "FieldValue.increment()"),
      (FieldValue.increment(1.5), "FieldValue.increment()"),
      (FieldValue.arrayUnion([1]), "FieldValue.arrayUnion()"),
      (FieldValue.arrayRemove([1]), "FieldValue.arrayRemove()"),
      (FieldValue.minimum(Int64(1)), "FieldValue.minimum()"),
      (FieldValue.minimum(1.5), "FieldValue.minimum()"),
      (FieldValue.maximum(Int64(1)), "FieldValue.maximum()"),
      (FieldValue.maximum(1.5), "FieldValue.maximum()"),
    ]

    for (fv, expectedMethod) in sentinels {
      let nested: [[String: Sendable]] = [
        ["ok": 1],
        ["l1": ["l2": [["l3": fv]]]],
      ]
      await assertExecuteFails(
        db.pipeline().literals(nested),
        code: .invalidArgument,
        messageContains: "\(expectedMethod) can only be used with update() and set() (found in field l1.l2.l3)",
        transport: transport
      )
    }
  }

  func testWindowSpecAll10DurationUnitsAndAllAggregatesWithOver() throws {
    let db = makeFirestore()

    let durationUnits: [(TimeGranularity, String)] = [
      (.microsecond, "microsecond"),
      (.millisecond, "millisecond"),
      (.second, "second"),
      (.minute, "minute"),
      (.hour, "hour"),
      (.day, "day"),
      (.week, "week"),
      (.month, "month"),
      (.quarter, "quarter"),
      (.year, "year"),
    ]
    for (unit, raw) in durationUnits {
      let spec = WindowSpec.sort(Field("ts").ascending())
        .range(preceding: 5, following: .current, unit: unit)
      let val = try spec.toPipelineValue(databaseID: db.databaseID)
      guard case let .map(top) = val,
            case let .map(rangeMap) = top[RawUTF8Key("range")] else {
        XCTFail("Expected range map for unit \(raw)")
        return
      }
      XCTAssertEqual(rangeMap[RawUTF8Key("unit")], .value(.string(raw)))
    }

    let frame = WindowSpec.documents(preceding: -1, following: 2)
    let fields: [WindowField] = [
      Rank().as("r"),
      CountAll().over(frame).as("w_count_all"),
      Field("active").equal(true).countIf().over(frame).as("w_count_if"),
      Field("x").countDistinct().over(frame).as("w_count_distinct"),
      Field("x").count().over(frame).as("w_count"),
      Field("x").sum().over(frame).as("w_sum"),
      Field("x").average().over(frame).as("w_avg"),
      Field("x").minimum().over(frame).as("w_min"),
      Field("x").maximum().over(frame).as("w_max"),
      Field("x").first().over(frame).as("w_first"),
      Field("x").last().over(frame).as("w_last"),
      Field("x").arrayAgg().over(frame).as("w_arr"),
      Field("x").arrayAggDistinct().over(frame).as("w_arr_distinct"),
    ]
    let stages = try db.pipeline().collection("sales")
      .addWindowFields(
        window: WindowSpec.partition(["dept"]).sort(Field("ts").ascending()),
        fields: fields
      )
      .buildCoreStages(databaseID: db.databaseID)
    XCTAssertEqual(stages.count, 2)
    guard case let .map(fieldMap) = stages[1].args[1] else {
      XCTFail("Expected fields map")
      return
    }
    XCTAssertEqual(fieldMap.count, 13)
    XCTAssertEqual(fieldMap[RawUTF8Key("r")], .function(name: "rank", args: []))
    for key in [
      "w_count_all", "w_count_if", "w_count_distinct", "w_count", "w_sum",
      "w_avg", "w_min", "w_max", "w_first", "w_last", "w_arr", "w_arr_distinct",
    ] {
      if case let .function(fnName, fnArgs, _) = fieldMap[RawUTF8Key(key)] {
        XCTAssertEqual(fnName, "over", "Expected 'over' wrapper for \(key)")
        XCTAssertEqual(fnArgs.count, 2)
      } else {
        XCTFail("Expected over() function for \(key)")
      }
    }
  }

  func testRawStageShippingCompatibleParamsAndOptions() throws {
    let db = makeFirestore()

    let pipe = db.pipeline().collection("c").rawStage(
      name: "custom_stage",
      params: [
        Field("a").add(1),
        ArrayExpression([Field("a"), Constant(42)]),
        MapExpression(["k": Field("b")]),
        Field("x").sum(),
        Field("x").average().over(WindowSpec.documents(preceding: 1, following: 1)),
        [
          "expr": Field("a"),
          "agg": CountAll(),
          "win": Rank(),
          "nestedArr": [Field("b"), 2] as [Sendable],
          "nullVal": NSNull(),
        ] as [String: Sendable],
        NSNull(),
        Decimal128Value("12.34"),
      ],
      options: [
        "flag": true,
        "exprOpt": Field("z"),
        "arrOpt": [Field("a"), 1] as [Sendable],
        "mapOpt": ["k": Field("b")],
        "bsonOpt": Int32Value(9),
      ]
    )
    let stages = try pipe.buildCoreStages(databaseID: db.databaseID)
    XCTAssertEqual(stages.count, 2)
    XCTAssertEqual(stages[1].name, "custom_stage")
    XCTAssertEqual(stages[1].args.count, 8)
    XCTAssertEqual(stages[1].args[6], .value(.null))
    XCTAssertEqual(stages[1].args[7], .value(.decimal128("12.34")))
    XCTAssertEqual(stages[1].options["flag"], .value(.boolean(true)))
    XCTAssertEqual(stages[1].options["exprOpt"], .fieldReference("z"))
    XCTAssertEqual(stages[1].options["bsonOpt"], .value(.int32(9)))
  }

  func testExecuteOptionsIsAtomicWireBytesAndNoAtomicLeakInStructuredPipelineOptions()
    async throws {
    let okFrame = try encodePipelineResponseFrame(
      results: [(name: nil, fields: ["ok": .boolean(true)], createTime: nil, updateTime: nil)]
    )
    let transport = ControllableStreamingTransport { _, _, _ in
      let s = ControllableServerStream()
      s.yield(.initialHeaders(GRPCMetadata()))
      s.yield(.message(okFrame))
      s.yield(.closed(GRPCStatus(code: .ok)))
      s.finish()
      return s
    }
    let db = makeFirestore(transport: transport)
    let dml = db.pipeline().collection("items").where(Field("old").equal(true)).delete()

    _ = try await dml.execute(options: .init(isAtomic: false))
    _ = try await dml.execute(options: .init(isAtomic: true))

    let reqs = await transport.openedServerStreamRequests
    XCTAssertEqual(reqs.count, 2)

    let nonAtomic = try parseExecutePipelineRequestTopLevel(reqs[0].request)
    XCTAssertNil(nonAtomic.newTransactionBytes)
    XCTAssertNil(nonAtomic.autoCommit)
    let nonAtomicOptKeys = try parseStructuredPipelineOptionKeys(
      XCTUnwrap(nonAtomic.structuredPipelineBytes)
    )
    XCTAssertFalse(nonAtomicOptKeys.contains("atomic"))

    let atomic = try parseExecutePipelineRequestTopLevel(reqs[1].request)
    let newTxBytes: Data = try XCTUnwrap(atomic.newTransactionBytes)
    XCTAssertEqual(try parseConcurrencyMode(fromNewTransactionBytes: newTxBytes), 1)
    XCTAssertEqual(atomic.autoCommit, true)
    let atomicOptKeys = try parseStructuredPipelineOptionKeys(
      XCTUnwrap(atomic.structuredPipelineBytes)
    )
    XCTAssertFalse(atomicOptKeys.contains("atomic"))
  }

  func testQueryToPipelineEdgeCases() async throws {
    let transport = ControllableStreamingTransport()
    let db = makeFirestore(transport: transport)

    // 1. limit(toLast:) without orderBy -> deferred invalidArgument at execute(), 0 RPCs
    let badLimitToLast = db.collection("books").limit(toLast: 2)
    await assertExecuteFails(
      db.pipeline().create(from: badLimitToLast),
      code: .invalidArgument,
      messageContains: "OrderBy",
      transport: transport
    )

    // 2. Mixed ASC + DESC multi-field cursor + limit(toLast:) + escaped FieldPath
    let escapedField = FirebaseFirestore.FieldPath(["a.b", "c.d"])
    let mixedQuery = db.collection("books")
      .whereField("genre", isNotEqualTo: "Horror")
      .order(by: "genre", descending: false)
      .order(by: escapedField, descending: true)
      .start(at: ["SciFi", 4.5])
      .end(before: ["Thriller", 3.0])
      .limit(toLast: 3)

    let stages = try db.pipeline().create(from: mixedQuery).buildCoreStages(
      databaseID: db.databaseID
    )
    XCTAssertEqual(
      stages.map { $0.name },
      ["collection", "where", "where", "where", "where", "sort", "limit", "sort"]
    )
    XCTAssertEqual(
      stages[1].args[0],
      .function(name: "not_equal", args: [.fieldReference("genre"), .value(.string("Horror"))])
    )
    XCTAssertEqual(
      stages[2].args[0],
      .function(
        name: "and",
        args: [
          .function(name: "exists", args: [.fieldReference("genre")]),
          .function(name: "exists", args: [.fieldReference("`a.b`.`c.d`")]),
        ]
      )
    )
    XCTAssertEqual(
      stages[3].args[0],
      .function(
        name: "or",
        args: [
          .function(
            name: "greater_than",
            args: [.fieldReference("genre"), .value(.string("SciFi"))]
          ),
          .function(
            name: "and",
            args: [
              .function(name: "equal", args: [.fieldReference("genre"), .value(.string("SciFi"))]),
              .function(
                name: "less_than_or_equal",
                args: [.fieldReference("`a.b`.`c.d`"), .value(.double(4.5))]
              ),
            ]
          ),
        ]
      )
    )
    XCTAssertEqual(
      stages[4].args[0],
      .function(
        name: "or",
        args: [
          .function(
            name: "less_than",
            args: [.fieldReference("genre"), .value(.string("Thriller"))]
          ),
          .function(
            name: "and",
            args: [
              .function(
                name: "equal",
                args: [.fieldReference("genre"), .value(.string("Thriller"))]
              ),
              .function(
                name: "greater_than",
                args: [.fieldReference("`a.b`.`c.d`"), .value(.double(3.0))]
              ),
            ]
          ),
        ]
      )
    )

    // 3. CollectionGroup with FieldPath.documentID() cursor
    let cgQuery = db.collectionGroup("reviews")
      .order(by: FirebaseFirestore.FieldPath.documentID(), descending: true)
      .start(after: ["books/b1/reviews/r9"])
    let cgStages = try db.pipeline().create(from: cgQuery).buildCoreStages(
      databaseID: db.databaseID
    )
    XCTAssertEqual(
      cgStages[0],
      PipelineStage(
        name: "collection_group",
        args: [.referencePath(""), .value(.string("reviews"))]
      )
    )
    let expectedRef = FirestoreValue.reference(
      DocumentReferenceValue(
        databaseID: db.databaseID,
        key: DocumentKey(canonical: "books/b1/reviews/r9")
      )
    )
    XCTAssertEqual(
      cgStages[2].args[0],
      .function(name: "less_than", args: [.fieldReference("__name__"), .value(expectedRef)])
    )
  }

  // MARK: - Area 4: Deferred Stub Invariants (Zero Wire, No Crash, .unimplemented, 0 RPCs)

  func testAllR2StubsConstructCleanlyThrowUnimplementedAndSendZeroRPCs() async throws {
    let okFrame = try encodePipelineResponseFrame(
      results: [(name: nil, fields: ["ok": .boolean(true)], createTime: nil, updateTime: nil)]
    )
    let transport = ControllableStreamingTransport { _, _, _ in
      let s = ControllableServerStream()
      s.yield(.initialHeaders(GRPCMetadata()))
      s.yield(.message(okFrame))
      s.yield(.closed(GRPCStatus(code: .ok)))
      s.finish()
      return s
    }
    let db = makeFirestore(transport: transport)
    let collRef = db.collection("books")

    let stubPipelines: [Pipeline] = [
      db.pipeline().collection("books").search(
        query: DocumentMatches("swift"),
        languageCode: "en",
        retrievalDepth: 50,
        sort: [Score().descending()],
        offset: 0,
        limit: 10,
        addFields: [Score().as("relevance")]
      ),
      db.pipeline().collection("books").search(
        query: "swift",
        languageCode: "en",
        retrievalDepth: 50,
        sort: [Score().descending()],
        offset: 0,
        limit: 10,
        addFields: [Score().as("relevance")]
      ),
      db.pipeline().collection("books").where(DocumentMatches("hello")),
      db.pipeline().collection("books").addFields([Score().as("score")]),
      db.pipeline().collection("books").addFields([
        Field("loc").geoDistance(GeoPoint(latitude: 37.77, longitude: -122.41)).as("dist"),
      ]),
      db.pipeline().collection("books").addFields([ErrorExpression("fail").as("err")]),
      db.pipeline().collection("books", forceIndex: "idx_1"),
      db.pipeline().collection(collRef, forceIndex: "idx_2"),
      db.pipeline().collectionGroup("books", forceIndex: "idx_3"),
    ]

    for p in stubPipelines {
      await assertExecuteFails(
        p,
        code: .unimplemented,
        messageContains: "TODO",
        transport: transport
      )
    }

    // forceIndex: nil works normally and sends RPCs
    let normal1 = try await db.pipeline().collection("books", forceIndex: nil).execute()
    let normal2 = try await db.pipeline().collection(collRef, forceIndex: nil).execute()
    let normal3 = try await db.pipeline().collectionGroup("books", forceIndex: nil).execute()
    XCTAssertEqual(normal1.results.count, 1)
    XCTAssertEqual(normal2.results.count, 1)
    XCTAssertEqual(normal3.results.count, 1)
    let totalRPCs = await transport.openedServerStreamRequests.count
    XCTAssertEqual(totalRPCs, 3)
  }
}
