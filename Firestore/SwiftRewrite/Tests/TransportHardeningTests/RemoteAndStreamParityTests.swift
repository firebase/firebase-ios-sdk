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
@testable import FirestoreTransport
import Foundation
import XCTest

private final class ParityManualClock: FirestoreClock, @unchecked Sendable {
  private let lock = NSLock()
  private var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
  private var waiters: [(
    id: UInt64,
    deadline: TimeInterval,
    cont: CheckedContinuation<Void, any Error>
  )] = []
  private var nextID: UInt64 = 1

  func now() -> Date {
    lock.lock()
    defer { lock.unlock() }
    return currentTime
  }

  func sleep(nanoseconds: UInt64) async throws {
    if nanoseconds == 0 { return }
    let targetOffset = Double(nanoseconds) / 1_000_000_000.0
    var registeredID: UInt64 = 0
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
        lock.lock()
        if Task.isCancelled {
          lock.unlock()
          cont.resume(throwing: CancellationError())
          return
        }
        let id = nextID
        nextID &+= 1
        registeredID = id
        let deadline = currentTime.timeIntervalSince1970 + targetOffset
        waiters.append((id: id, deadline: deadline, cont: cont))
        lock.unlock()
      }
    } onCancel: {
      lock.lock()
      if let idx = waiters.firstIndex(where: { $0.id == registeredID }) {
        let entry = waiters.remove(at: idx)
        lock.unlock()
        entry.cont.resume(throwing: CancellationError())
      } else {
        lock.unlock()
      }
    }
  }

  func advance(bySeconds seconds: TimeInterval) {
    lock.lock()
    currentTime = currentTime.addingTimeInterval(seconds)
    let nowTS = currentTime.timeIntervalSince1970
    let ready = waiters.filter { $0.deadline <= nowTS }
    waiters.removeAll { $0.deadline <= nowTS }
    lock.unlock()
    for entry in ready {
      entry.cont.resume()
    }
  }
}

private struct ParityFixedRandom: FirestoreRandomSource {
  let value: Double
  func nextDouble() -> Double { value }
}

private actor ParityBidiStream: TransportBidiStream {
  let id: Int
  let path: String
  nonisolated let incoming: AsyncStream<TransportEvent>
  private let continuation: AsyncStream<TransportEvent>.Continuation
  private(set) var sentPayloads: [Data] = []
  private(set) var cancelled = false
  private var failNextSendError: (any Error)?

  init(id: Int, path: String) {
    self.id = id
    self.path = path
    var captured: AsyncStream<TransportEvent>.Continuation!
    incoming = AsyncStream<TransportEvent> { cont in
      captured = cont
    }
    continuation = captured
  }

  func setFailNextSend(_ error: (any Error)?) {
    failNextSendError = error
  }

  func send(_ payload: Data) async throws {
    if let err = failNextSendError {
      failNextSendError = nil
      throw err
    }
    sentPayloads.append(payload)
  }

  func halfClose() async {
    continuation.finish()
  }

  func cancel() async {
    cancelled = true
    continuation.finish()
  }

  func push(_ event: TransportEvent) {
    continuation.yield(event)
  }
}

private actor ParityMockTransport: FirestoreTransport {
  nonisolated let requiresWriteStreamHandshakeAck: Bool
  nonisolated let supportsAutoReconnect: Bool
  private var nextID = 1
  private var openedStreams: [ParityBidiStream] = []

  init(requiresWriteStreamHandshakeAck: Bool = true, supportsAutoReconnect: Bool = true) {
    self.requiresWriteStreamHandshakeAck = requiresWriteStreamHandshakeAck
    self.supportsAutoReconnect = supportsAutoReconnect
  }

  func streams(forPath path: String) -> [ParityBidiStream] {
    openedStreams.filter { $0.path == path }
  }

  func openBidiStream(path: String,
                      metadata: GRPCMetadata) async throws -> any TransportBidiStream {
    let stream = ParityBidiStream(id: nextID, path: path)
    nextID += 1
    openedStreams.append(stream)
    return stream
  }

  func openServerStream(path: String,
                        request: Data,
                        metadata: GRPCMetadata) async throws -> any TransportServerStream {
    throw TransportError.unimplemented("openServerStream not used")
  }

  func unaryCall(path: String,
                 request: Data,
                 metadata: GRPCMetadata) async throws -> (
    response: Data,
    headers: GRPCMetadata,
    trailers: GRPCMetadata
  ) {
    throw TransportError.unimplemented("unaryCall not used")
  }

  func shutdown() async {}
}

private extension FirestoreClient {
  func parityOnlineState() -> OnlineState {
    remoteStore.onlineStateTracker.state
  }

  func parityLastStreamToken() -> Data? {
    try? localStore.getLastStreamToken()
  }

  func parityWriteBackoffBase() -> TimeInterval {
    remoteStore.writeStream.backoff.currentBase
  }
}

final class RemoteAndStreamParityTests: XCTestCase {
  private let databaseID = DatabaseID(projectID: "phase5-parity", databaseID: "(default)")

  private func waitUntil(timeoutSeconds: TimeInterval = 1.5,
                         condition: @escaping () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
      if await condition() { return true }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return await condition()
  }

  private func encodeTargetAdd(targetID: Int32) -> Data {
    var tc = ProtobufWriter()
    tc.writeInt32(fieldNumber: 1, value: 1) // ADD
    tc.writeInt32(fieldNumber: 2, value: targetID)
    var resp = ProtobufWriter()
    resp.writeBytes(fieldNumber: 2, value: tc.data)
    return resp.data
  }

  private func encodeWriteResponse(streamToken: Data,
                                   commitSeconds: Int64? = nil,
                                   writeResultCount: Int = 0) -> Data {
    var w = ProtobufWriter()
    if !streamToken.isEmpty {
      w.writeBytes(fieldNumber: 2, value: streamToken)
    }
    for _ in 0 ..< writeResultCount {
      w.writeMessage(fieldNumber: 3) { _ in }
    }
    if let commitSeconds {
      w.writeMessage(fieldNumber: 4) { ts in
        ts.writeInt64(fieldNumber: 1, value: commitSeconds)
      }
    }
    return w.data
  }

  func testUnreachableReachabilitySchedulesBackoffReconnectAndRecovers() async throws {
    let clock = ParityManualClock()
    let transport = ParityMockTransport(
      requiresWriteStreamHandshakeAck: false,
      supportsAutoReconnect: true
    )
    let client = try FirestoreClient(
      databaseID: databaseID,
      persistenceMode: .memory(eagerGC: false),
      transport: transport,
      clock: clock,
      random: ParityFixedRandom(value: 0.5)
    )
    defer { Task { await client.terminate() } }

    _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
    let opened1 = await waitUntil {
      await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 1
    }
    XCTAssertTrue(opened1)
    let stream1 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]
    await stream1.push(.message(encodeTargetAdd(targetID: 2)))
    let online1 = await waitUntil { await client.parityOnlineState() == .online }
    XCTAssertTrue(online1)

    // OS reports unreachable; client drops immediately to `.offline`, AND schedules a backoff retry
    // so it recovers automatically even if OS never fires `isReachable: true`.
    await client.handleNetworkReachabilityChange(isReachable: false)
    let offlineNow = await client.parityOnlineState()
    XCTAssertEqual(offlineNow, .offline)

    clock.advance(bySeconds: 5.0)
    let opened2 = await waitUntil {
      await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 2
    }
    XCTAssertTrue(
      opened2,
      "Watch stream must retry with backoff after isReachable: false instead of stranding offline"
    )
    let stream2 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[1]
    await stream2.push(.message(encodeTargetAdd(targetID: 2)))
    let online2 = await waitUntil { await client.parityOnlineState() == .online }
    XCTAssertTrue(online2)
  }

  func testWriteStreamPersistsEmptyStreamTokenAndDoesNotAdvanceBackoffOnOKClose() async throws {
    let clock = ParityManualClock()
    let transport = ParityMockTransport(
      requiresWriteStreamHandshakeAck: true,
      supportsAutoReconnect: true
    )
    let client = try FirestoreClient(
      databaseID: databaseID,
      persistenceMode: .memory(eagerGC: false),
      transport: transport,
      clock: clock,
      random: ParityFixedRandom(value: 0.5)
    )
    defer { Task { await client.terminate() } }

    let key1 = DocumentKey(canonical: "items/d1")
    let key2 = DocumentKey(canonical: "items/d2")
    _ = try await client.write([
      .set(
        key: key1,
        data: ObjectValue(stringKeyed: ["v": .integer(1)]),
        precondition: .none,
        transforms: []
      ),
    ])
    _ = try await client.write([
      .set(
        key: key2,
        data: ObjectValue(stringKeyed: ["v": .integer(2)]),
        precondition: .none,
        transforms: []
      ),
    ])

    let opened1 = await waitUntil {
      await transport.streams(forPath: FirestoreClient.writeRPCPath).count == 1
    }
    XCTAssertTrue(opened1)
    let ws1 = await transport.streams(forPath: FirestoreClient.writeRPCPath)[0]
    let sentHandshake = await waitUntil { await ws1.sentPayloads.count >= 1 }
    XCTAssertTrue(sentHandshake)

    // Handshake sets a non-empty token.
    await ws1.push(.message(encodeWriteResponse(streamToken: Data("tok-1".utf8))))
    let sentBothBatches = await waitUntil { await ws1.sentPayloads.count >= 3 }
    XCTAssertTrue(sentBothBatches)

    // Batch 1 ack returns an EMPTY stream_token; WriteStream must persist it (clearing "tok-1").
    await ws1.push(.message(encodeWriteResponse(
      streamToken: Data(),
      commitSeconds: 100,
      writeResultCount: 1
    )))
    let tokenCleared = await waitUntil {
      await client.parityLastStreamToken() == Data()
    }
    XCTAssertTrue(tokenCleared, "Empty stream_token in WriteResponse must overwrite previous token")

    // Closing the Write stream cleanly with `.ok` while batch 2 is still pending must reopen
    // immediately without advancing `writeStream.backoff.currentBase`.
    await ws1.push(.closed(GRPCStatus(code: .ok)))
    let opened2 = await waitUntil {
      await transport.streams(forPath: FirestoreClient.writeRPCPath).count == 2
    }
    XCTAssertTrue(opened2, "Write stream must reopen immediately after .ok close")
    let backoffBase = await client.parityWriteBackoffBase()
    XCTAssertEqual(
      backoffBase,
      0,
      "Closing Write stream with .ok must not advance exponential backoff"
    )
  }

  func testWatchStreamSendFailureClosesStreamAndSchedulesReconnect() async throws {
    let clock = ParityManualClock()
    let transport = ParityMockTransport(
      requiresWriteStreamHandshakeAck: false,
      supportsAutoReconnect: true
    )
    let client = try FirestoreClient(
      databaseID: databaseID,
      persistenceMode: .memory(eagerGC: false),
      transport: transport,
      clock: clock,
      random: ParityFixedRandom(value: 0.5)
    )
    defer { Task { await client.terminate() } }

    let token1 = try await client.listen(to: Query(path: ResourcePath(["items"])))
    _ = try await client.listen(to: Query(path: ResourcePath(["other"])))
    let opened1 = await waitUntil {
      await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 1
    }
    XCTAssertTrue(opened1)
    let ws1 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]
    let sentBoth = await waitUntil { await ws1.sentPayloads.count == 2 }
    XCTAssertTrue(sentBoth)

    // Inject a transport error on the next send (`removeTarget` for token1).
    await ws1.setFailNextSend(TransportError.connectionClosed("broken pipe"))
    try await client.unlisten(token: token1)

    let wasCancelled = await ws1.cancelled
    XCTAssertTrue(wasCancelled, "Failed removeTarget send must tear down the broken Watch stream")
    clock.advance(bySeconds: 2.0)
    let opened2 = await waitUntil {
      await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 2
    }
    XCTAssertTrue(opened2, "Remaining active Watch target must reconnect after send failure")
  }

  func testExistenceFilterPreservesBloomFilterParametersOnParseFailure() throws {
    let serializer = FirestoreSerializer(databaseID: databaseID)
    // Construct a ListenResponse with an ExistenceFilter whose BloomFilter has invalid padding (9).
    var bits = ProtobufWriter()
    bits.writeBytes(fieldNumber: 1, value: Data([0xFF]))
    bits.writeInt32(fieldNumber: 2, value: 9) // invalid padding >= 8
    var bf = ProtobufWriter()
    bf.writeBytes(fieldNumber: 1, value: bits.data)
    bf.writeInt32(fieldNumber: 2, value: 3)
    var ef = ProtobufWriter()
    ef.writeInt32(fieldNumber: 1, value: 2) // target_id
    ef.writeInt32(fieldNumber: 2, value: 1) // count (mismatch vs 2 cached docs)
    ef.writeBytes(fieldNumber: 3, value: bf.data)
    var resp = ProtobufWriter()
    resp.writeBytes(fieldNumber: 5, value: ef.data)

    let decoded = try serializer.decodeListenResponseBytes(resp.data)
    guard case let .existenceFilter(targetID, count, params) = decoded else {
      XCTFail("Expected .existenceFilter, got \(String(describing: decoded))")
      return
    }
    XCTAssertEqual(targetID, 2)
    XCTAssertEqual(count, 1)
    XCTAssertEqual(params, BloomFilterParameters(bitmap: Data([0xFF]), padding: 9, hashCount: 3))

    final class InfoBox: @unchecked Sendable {
      let lock = NSLock()
      var value: ExistenceFilterMismatchInfo?
    }
    let capturedBox = InfoBox()
    let hookToken = ExistenceFilterTestingHooks.shared.addObserver { info in
      capturedBox.lock.lock()
      capturedBox.value = info
      capturedBox.lock.unlock()
    }
    defer { ExistenceFilterTestingHooks.shared.removeObserver(hookToken) }

    let agg = WatchChangeAggregator()
    let td = TargetData(target: Target(path: ResourcePath(["items"])), targetID: 2)
    let cachedKeys: Set<DocumentKey> = [
      DocumentKey(canonical: "items/a"),
      DocumentKey(canonical: "items/b"),
    ]
    agg.handleExistenceFilter(
      targetID: 2,
      expectedCount: 1,
      bloomFilterParameters: params,
      serializer: serializer,
      targetDataProvider: { $0 == 2 ? td : nil },
      hasRemoteKey: { _, key in cachedKeys.contains(key) },
      remoteKeyCount: { _ in cachedKeys.count },
      remoteKeysProvider: { _ in cachedKeys }
    )

    capturedBox.lock.lock()
    let info = capturedBox.value
    capturedBox.lock.unlock()
    XCTAssertNotNil(info)
    XCTAssertNil(info?.bloomFilter)
    XCTAssertEqual(info?.bloomFilterApplied, false)
    XCTAssertEqual(info?.bloomFilterParameters, params)
    XCTAssertEqual(agg.pendingTargetResetsSnapshot()[2], .existenceFilterMismatch)
  }

  func testExponentialBackoffMonotonicDefaultAndClientLanguageHeaders() {
    var backoff = ExponentialBackoff(
      initialDelay: 2.0,
      backoffFactor: 2.0,
      maxDelay: 10.0,
      jitterFactor: 0.0
    )
    backoff.markAttempt()
    // First nextDelay from currentBase == 0 returns 0 and advances currentBase to 2.0.
    XCTAssertEqual(backoff.nextDelay(random: ParityFixedRandom(value: 0.5)), 0.0)
    // Second call with `now: nil` uses monotonic uptime elapsed since `markAttempt()`, returning <=
    // 2.0.
    let secondDelay = backoff.nextDelay(random: ParityFixedRandom(value: 0.5))
    XCTAssertGreaterThan(secondDelay, 0.0)
    XCTAssertLessThanOrEqual(secondDelay, 2.0)

    let originalLang = FirestoreSerializer.clientLanguage
    let originalVersion = FirestoreSerializer.sdkVersion
    defer {
      Firestore.setClientLanguage(originalLang)
      FirestoreSerializer.setSDKVersion(originalVersion)
    }

    Firestore.setClientLanguage("gl-dart/")
    FirestoreSerializer.setSDKVersion("13.9.0")
    let serializer = FirestoreSerializer(databaseID: databaseID)
    let md = serializer.requiredGRPCMetadata(authToken: nil, appCheckToken: nil)
    XCTAssertEqual(
      md.firstValue(for: "x-goog-api-client"),
      "gl-dart/ fire/13.9.0 grpc/swift"
    )
  }

  func testDecimal128StrictParserParity() {
    XCTAssertEqual(
      Decimal128Number.parseStrict("1e200"),
      Decimal128Number.parseStrict("10e199")
    )
    XCTAssertNil(Decimal128Number.parseStrict(" 1.23 "))
    XCTAssertNil(Decimal128Number.parseStrict("1.23abc"))
    XCTAssertNotNil(Decimal128Number.parse(" 1.23 "))
    XCTAssertEqual(Decimal128Value("1e200"), Decimal128Value("10e199"))
    XCTAssertEqual(Decimal128Value("1e200").hash, Decimal128Value("10e199").hash)
    XCTAssertNotEqual(Decimal128Value("1.23abc"), Decimal128Value("1.23"))
  }
}
