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
import FirestoreTestSupport
@testable import FirestoreTransport
import Foundation
import XCTest

// MARK: - Actor-Isolated Inspection Helpers (Swift 6 Safe)

private extension FirestoreClient {
  func auditOnlineState() -> OnlineState {
    remoteStore.onlineStateTracker.state
  }

  func auditHasWatchStream() -> Bool {
    remoteStore.watchStream.isOpen
  }

  func auditHasWriteStream() -> Bool {
    remoteStore.writeStream.isOpen
  }

  func auditInFlightBatchIDs() -> [Int32] {
    remoteStore.writeStream.inFlightBatchIDs
  }

  func auditLastStreamToken() throws -> Data {
    try localStore.mutationQueue.lastStreamToken()
  }

  func auditSetLastStreamToken(_ token: Data) throws {
    try localStore.mutationQueue.setLastStreamToken(token)
  }

  func auditPendingBatchCount() throws -> Int {
    try localStore.mutationQueue.allMutationBatches().count
  }

  func auditLookupBatch(_ batchID: Int32) throws -> MutationBatch? {
    try localStore.mutationQueue.lookupMutationBatch(batchID)
  }

  func auditSentWatchTargetReadTimes() -> [Int32: SnapshotVersion] {
    remoteStore.watchStream.sentTargetReadTimes
  }

  func auditSeedTargetData(_ td: TargetData) throws {
    try localStore.backend.targetCache.addTargetData(td)
  }

  func auditTargetCacheContains(target: Target) throws -> Bool {
    try localStore.backend.targetCache.targetData(for: target) != nil
  }

  func auditTriggerFillWritePipeline() async throws {
    try await fillWritePipeline()
  }

  func auditFetchCurrentMetadata() async throws -> GRPCMetadata? {
    try await fetchCurrentMetadata(expectedGeneration: userGeneration)
  }
}

// MARK: - Deterministic Concurrency & Sync Test Primitives

private final class AuditLockedBox<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: Value

  init(_ value: Value) {
    storage = value
  }

  var value: Value {
    lock.lock()
    defer { lock.unlock() }
    return storage
  }

  func set(_ newValue: Value) {
    lock.lock()
    storage = newValue
    lock.unlock()
  }

  @discardableResult
  func withLock<R>(_ body: (inout Value) -> R) -> R {
    lock.lock()
    defer { lock.unlock() }
    return body(&storage)
  }
}

private actor AuditAsyncGate {
  private var arrived = false
  private var released = false
  private var nextID: UInt64 = 1
  private var arrivalWaiters: [UInt64: CheckedContinuation<Void, Never>] = [:]
  private var releaseWaiters: [UInt64: CheckedContinuation<Void, Never>] = [:]

  func arriveAndWait() async {
    arrived = true
    let arrivals = arrivalWaiters
    arrivalWaiters.removeAll()
    for waiter in arrivals.values {
      waiter.resume()
    }
    if released || Task.isCancelled { return }
    let id = nextID
    nextID &+= 1
    await withTaskCancellationHandler {
      await withCheckedContinuation { cont in
        if released || Task.isCancelled {
          cont.resume()
        } else {
          releaseWaiters[id] = cont
        }
      }
    } onCancel: {
      Task { await self.cancelReleaseWaiter(id: id) }
    }
  }

  func waitForArrival() async {
    if arrived || Task.isCancelled { return }
    let id = nextID
    nextID &+= 1
    await withTaskCancellationHandler {
      await withCheckedContinuation { cont in
        if arrived || Task.isCancelled {
          cont.resume()
        } else {
          arrivalWaiters[id] = cont
        }
      }
    } onCancel: {
      Task { await self.cancelArrivalWaiter(id: id) }
    }
  }

  func release() {
    released = true
    let waiters = releaseWaiters
    releaseWaiters.removeAll()
    for waiter in waiters.values {
      waiter.resume()
    }
  }

  private func cancelReleaseWaiter(id: UInt64) {
    releaseWaiters.removeValue(forKey: id)?.resume()
  }

  private func cancelArrivalWaiter(id: UInt64) {
    arrivalWaiters.removeValue(forKey: id)?.resume()
  }
}

private final class AuditFixedDateClock: FirestoreClock, @unchecked Sendable {
  private let fixedDate: Date

  init(date: Date) {
    fixedDate = date
  }

  func now() -> Date {
    fixedDate
  }

  func sleep(nanoseconds: UInt64) async throws {
    try await Task.sleep(nanoseconds: nanoseconds)
  }
}

// MARK: - Stale-Event Transport for P0-05 Generation Isolation Tests

/// Bidirectional stream backed by `AsyncStream(unfolding:)` whose `cancel()` does not finish the
/// underlying channel until test teardown, allowing tests to deliver a stale event from stream #1
/// after stream #2 is already active (or mid-`handleUserChange` before cancellation completes).
private actor StaleEventTransport: FirestoreTransport {
  private actor Channel {
    private var queue: [TransportEvent] = []
    private var waiter: CheckedContinuation<TransportEvent?, Never>?
    private var finished = false
    private var deliveredCount = 0
    private var onDeliverSync: (@Sendable () -> Void)?

    func setOnDeliverSync(_ hook: (@Sendable () -> Void)?) {
      onDeliverSync = hook
    }

    func currentDeliveredCount() -> Int {
      deliveredCount
    }

    func next() async -> TransportEvent? {
      if !queue.isEmpty {
        let ev = queue.removeFirst()
        deliveredCount += 1
        onDeliverSync?()
        return ev
      }
      if finished {
        return nil
      }
      return await withCheckedContinuation { cont in
        if !queue.isEmpty {
          let ev = queue.removeFirst()
          deliveredCount += 1
          onDeliverSync?()
          cont.resume(returning: ev)
        } else if finished {
          cont.resume(returning: nil)
        } else {
          waiter = cont
        }
      }
    }

    func push(_ event: TransportEvent) {
      guard !finished else { return }
      if let w = waiter {
        waiter = nil
        deliveredCount += 1
        onDeliverSync?()
        w.resume(returning: event)
      } else {
        queue.append(event)
      }
    }

    func finish() {
      finished = true
      if let w = waiter {
        waiter = nil
        w.resume(returning: nil)
      }
    }
  }

  final class Stream: TransportBidiStream, @unchecked Sendable {
    let id: Int
    let path: String
    let incoming: AsyncStream<TransportEvent>
    private let channel: Channel
    private let onSend: @Sendable (Int, String, Data) async -> Void
    private let onCancel: @Sendable (Int) async -> Void

    init(id: Int,
         path: String,
         onSend: @escaping @Sendable (Int, String, Data) async -> Void,
         onCancel: @escaping @Sendable (Int) async -> Void) {
      self.id = id
      self.path = path
      self.onSend = onSend
      self.onCancel = onCancel
      let ch = Channel()
      channel = ch
      incoming = AsyncStream<TransportEvent>(unfolding: {
        await ch.next()
      })
    }

    func send(_ payload: Data) async throws {
      await onSend(id, path, payload)
    }

    func halfClose() async {}

    func cancel() async {
      await onCancel(id)
    }

    func setOnDeliverSync(_ hook: (@Sendable () -> Void)?) async {
      await channel.setOnDeliverSync(hook)
    }

    func pushStale(_ event: TransportEvent) async {
      await channel.push(event)
    }

    func pushStaleFireAndForget(_ event: TransportEvent) {
      let ch = channel
      Task.detached {
        await ch.push(event)
      }
    }

    func deliveredCount() async -> Int {
      await channel.currentDeliveredCount()
    }

    func finishForTeardown() async {
      await channel.finish()
    }
  }

  nonisolated let requiresWriteStreamHandshakeAck: Bool
  nonisolated let supportsAutoReconnect: Bool

  private var nextID = 1
  private(set) var streams: [Stream] = []
  private(set) var cancelledIDs: [Int] = []
  private(set) var sentByStreamID: [Int: [Data]] = [:]

  init(requiresWriteStreamHandshakeAck: Bool = false, supportsAutoReconnect: Bool = false) {
    self.requiresWriteStreamHandshakeAck = requiresWriteStreamHandshakeAck
    self.supportsAutoReconnect = supportsAutoReconnect
  }

  func openBidiStream(path: String,
                      metadata: GRPCMetadata) async throws -> any TransportBidiStream {
    let id = nextID
    nextID += 1
    let stream = Stream(
      id: id,
      path: path,
      onSend: { [weak self] sid, _, payload in
        await self?.recordSend(streamID: sid, payload: payload)
      },
      onCancel: { [weak self] sid in
        await self?.recordCancel(streamID: sid)
      }
    )
    streams.append(stream)
    return stream
  }

  func openServerStream(path: String,
                        request: Data,
                        metadata: GRPCMetadata) async throws -> any TransportServerStream {
    throw TransportError.unimplemented("Not used by StaleEventTransport")
  }

  func unaryCall(path: String,
                 request: Data,
                 metadata: GRPCMetadata) async throws -> (
    response: Data,
    headers: GRPCMetadata,
    trailers: GRPCMetadata
  ) {
    throw TransportError.unimplemented("Not used by StaleEventTransport")
  }

  func shutdown() async {
    await finishAllChannels()
  }

  func finishAllChannels() async {
    for stream in streams {
      await stream.finishForTeardown()
    }
  }

  func streams(forPath path: String) -> [Stream] {
    streams.filter { $0.path == path }
  }

  private func recordSend(streamID: Int, payload: Data) {
    sentByStreamID[streamID, default: []].append(payload)
  }

  private func recordCancel(streamID: Int) {
    cancelledIDs.append(streamID)
  }
}

// MARK: - Polling & Protobuf Wire Helpers

private enum AuditWait {
  @discardableResult
  static func until(timeoutSeconds: Double = 0.5,
                    pollIntervalNanos: UInt64 = 5_000_000,
                    _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
      if await condition() {
        return true
      }
      try? await Task.sleep(nanoseconds: pollIntervalNanos)
    }
    return await condition()
  }
}

private enum AuditWire {
  static let corruptProtobufBytes = Data([
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
  ])

  static func encodeListenTargetChange(serializer: FirestoreSerializer,
                                       type: WatchTargetChangeType,
                                       targetIDs: [Int32] = [],
                                       resumeToken: Data = Data(),
                                       cause: GRPCStatus? = nil,
                                       readTime: SnapshotVersion? = nil) -> Data {
    var w = ProtobufWriter()
    w.writeMessage(fieldNumber: 2) { tc in
      if type != .noChange {
        tc.writeEnum(fieldNumber: 1, rawValue: type.rawValue, emitDefault: true)
      }
      for tid in targetIDs {
        tc.writeInt32(fieldNumber: 2, value: tid, emitDefault: true)
      }
      if let cause {
        tc.writeMessage(fieldNumber: 3) { st in
          st.writeInt32(fieldNumber: 1, value: cause.code.rawValue, emitDefault: true)
          st.writeString(fieldNumber: 2, value: cause.message)
        }
      }
      if !resumeToken.isEmpty {
        tc.writeBytes(fieldNumber: 4, value: resumeToken)
      }
      if let readTime {
        tc.writeMessage(fieldNumber: 6) { serializer.writeTimestamp(readTime, to: &$0) }
      }
    }
    return w.data
  }

  static func encodeListenDocumentChange(serializer: FirestoreSerializer,
                                         key: DocumentKey,
                                         data: ObjectValue,
                                         updateTime: SnapshotVersion,
                                         updatedTargets: [Int32],
                                         removedTargets: [Int32] = []) throws -> Data {
    var w = ProtobufWriter()
    try w.writeMessage(fieldNumber: 3) { dc in
      try dc.writeMessage(fieldNumber: 1) { doc in
        try serializer.writeDocument(key: key, data: data, to: &doc)
        doc.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(updateTime, to: &$0) }
      }
      for tid in updatedTargets {
        dc.writeInt32(fieldNumber: 5, value: tid, emitDefault: true)
      }
      for tid in removedTargets {
        dc.writeInt32(fieldNumber: 6, value: tid, emitDefault: true)
      }
    }
    return w.data
  }

  static func encodeListenExistenceFilter(targetID: Int32,
                                          count: Int32,
                                          bloom: BloomFilter? = nil) -> Data {
    var w = ProtobufWriter()
    w.writeMessage(fieldNumber: 5) { ef in
      ef.writeInt32(fieldNumber: 1, value: targetID, emitDefault: true)
      ef.writeInt32(fieldNumber: 2, value: count, emitDefault: true)
      if let bloom {
        ef.writeMessage(fieldNumber: 3) { bf in
          bf.writeMessage(fieldNumber: 1) { bs in
            bs.writeBytes(fieldNumber: 1, value: bloom.bitmap)
            bs.writeInt32(fieldNumber: 2, value: bloom.padding)
          }
          bf.writeInt32(fieldNumber: 2, value: bloom.hashCount)
        }
      }
    }
    return w.data
  }

  static func encodeWriteResponse(serializer: FirestoreSerializer,
                                  streamID: String = "write-stream-1",
                                  streamToken: Data = Data(),
                                  commitTime: SnapshotVersion? = nil,
                                  writeResultUpdateTimes: [SnapshotVersion] = []) -> Data {
    var w = ProtobufWriter()
    if !streamID.isEmpty {
      w.writeString(fieldNumber: 1, value: streamID)
    }
    if !streamToken.isEmpty {
      w.writeBytes(fieldNumber: 2, value: streamToken)
    }
    for upd in writeResultUpdateTimes {
      w.writeMessage(fieldNumber: 3) { wr in
        wr.writeMessage(fieldNumber: 1) { serializer.writeTimestamp(upd, to: &$0) }
      }
    }
    if let commitTime {
      w.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(commitTime, to: &$0) }
    }
    return w.data
  }

  static func encodeBatchGetFoundResponse(serializer: FirestoreSerializer,
                                          key: DocumentKey,
                                          data: ObjectValue,
                                          updateTime: SnapshotVersion,
                                          readTime: SnapshotVersion) throws -> Data {
    var w = ProtobufWriter()
    try w.writeMessage(fieldNumber: 1) { doc in
      try serializer.writeDocument(key: key, data: data, to: &doc)
      doc.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(updateTime, to: &$0) }
    }
    w.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(readTime, to: &$0) }
    return w.data
  }

  static func encodeBatchGetMissingResponse(serializer: FirestoreSerializer,
                                            key: DocumentKey,
                                            readTime: SnapshotVersion) -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 2, value: serializer.encodeKey(key))
    w.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(readTime, to: &$0) }
    return w.data
  }

  static func encodeAggregationResponse(serializer: FirestoreSerializer,
                                        fields: [String: FirestoreValue]) throws -> Data {
    var w = ProtobufWriter()
    try w.writeMessage(fieldNumber: 1) { ar in
      for (k, v) in fields {
        try ar.writeMessage(fieldNumber: 2) { entry in
          entry.writeString(fieldNumber: 1, value: k)
          try entry.writeMessage(fieldNumber: 2) { try serializer.writeValue(v, to: &$0) }
        }
      }
    }
    return w.data
  }

  static func decodeWriteRequest(from data: Data) throws
    -> (database: String, writeCount: Int, streamToken: Data, documentNames: [
      String
    ]) {
    var r = ProtobufReader(data)
    var database = ""
    var writeCount = 0
    var streamToken = Data()
    var documentNames: [String] = []
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        database = try r.readString()
      case 3:
        try r.expectWireType(wt, .lengthDelimited)
        writeCount += 1
        var writeSub = try r.readSubmessage()
        while let (wfn, wwt) = try writeSub.nextTag() {
          if wfn == 1 {
            try writeSub.expectWireType(wwt, .lengthDelimited)
            var docSub = try writeSub.readSubmessage()
            while let (dfn, dwt) = try docSub.nextTag() {
              if dfn == 1 {
                try docSub.expectWireType(dwt, .lengthDelimited)
                try documentNames.append(docSub.readString())
              } else {
                try docSub.skip(wireType: dwt)
              }
            }
          } else {
            try writeSub.skip(wireType: wwt)
          }
        }
      case 4:
        try r.expectWireType(wt, .lengthDelimited)
        streamToken = try r.readBytes()
      default:
        try r.skip(wireType: wt)
      }
    }
    return (database, writeCount, streamToken, documentNames)
  }

  static func decodeListenRequest(from data: Data) throws
    -> (addTargetID: Int32?, removeTargetID: Int32?, labels: [
      String: String
    ]) {
    var r = ProtobufReader(data)
    var addTargetID: Int32?
    var removeTargetID: Int32?
    var labels: [String: String] = [:]
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        var targetSub = try r.readSubmessage()
        while let (tfn, twt) = try targetSub.nextTag() {
          if tfn == 5 {
            try targetSub.expectWireType(twt, .varint)
            addTargetID = try targetSub.readInt32()
          } else {
            try targetSub.skip(wireType: twt)
          }
        }
      case 3:
        try r.expectWireType(wt, .varint)
        removeTargetID = try r.readInt32()
      case 4:
        try r.expectWireType(wt, .lengthDelimited)
        var entry = try r.readSubmessage()
        var k = ""
        var v = ""
        while let (efn, ewt) = try entry.nextTag() {
          if efn == 1 {
            try entry.expectWireType(ewt, .lengthDelimited)
            k = try entry.readString()
          } else if efn == 2 {
            try entry.expectWireType(ewt, .lengthDelimited)
            v = try entry.readString()
          } else {
            try entry.skip(wireType: ewt)
          }
        }
        labels[k] = v
      default:
        try r.skip(wireType: wt)
      }
    }
    return (addTargetID, removeTargetID, labels)
  }

  static func removeSQLiteArtifacts(at url: URL) {
    let fm = FileManager.default
    try? fm.removeItem(at: url)
    try? fm.removeItem(atPath: url.path + "-wal")
    try? fm.removeItem(atPath: url.path + "-shm")
  }
}

// MARK: - Remote & Wire Codec Audit Regression Tests

final class RemoteAndCodecAuditTests: XCTestCase {
  // MARK: - P0-05: Stream-Generation Stale Event Isolation

  func testP0_05_watchStreamStaleEventsIgnoredAcrossStreamGeneration() async throws {
    try await withAuditTimeout(seconds: 2.5, description: "P0-05 Watch stream generation guard") {
      let dbID = DatabaseID(projectID: "audit-p0-05-watch")
      let serializer = FirestoreSerializer(databaseID: dbID)
      let query = Query(path: ResourcePath(["items"]))

      // Subtest 1: Stale .message(DocumentChange + snapshot) on stream #1 after User B opens stream
      // #2
      // must not contaminate User B's cache or listener snapshots.
      do {
        let transport = StaleEventTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          initialUser: User(uid: "user-a"),
          transport: transport
        )
        defer {
          Task {
            await transport.finishAllChannels()
            await client.terminate()
          }
        }

        let snapshots = AuditLockedBox<[ViewSnapshot]>([])
        _ = try await client.listen(to: query) { result in
          if case let .success(snap) = result {
            snapshots.withLock { $0.append(snap) }
          }
        }

        let opened1 = await AuditWait.until {
          await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 1
        }
        XCTAssertTrue(opened1, "Expected initial Watch stream #1 to open")
        let stream1 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]

        await stream1.pushStale(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .add,
          targetIDs: [2]
        )))
        _ = await AuditWait.until(timeoutSeconds: 0.3) {
          await stream1.deliveredCount() >= 1
        }

        // Switch to User B, which closes stream #1 and opens stream #2.
        try await client.handleUserChange(User(uid: "user-b"))

        let opened2 = await AuditWait.until {
          await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 2
        }
        XCTAssertTrue(opened2, "Expected Watch stream #2 to open after user switch")
        let stream2 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[1]

        await stream2.pushStale(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .add,
          targetIDs: [2]
        )))
        let becameOnline = await AuditWait.until(timeoutSeconds: 0.3) {
          await client.auditOnlineState() == .online
        }
        XCTAssertTrue(becameOnline, "Expected stream #2 to transition client online")

        let userADocKey = DocumentKey(canonical: "items/secret-user-a")
        let docChangeBytes = try AuditWire.encodeListenDocumentChange(
          serializer: serializer,
          key: userADocKey,
          data: ObjectValue(stringKeyed: ["owner": .string("user-a")]),
          updateTime: Timestamp(seconds: 50, nanoseconds: 0),
          updatedTargets: [2]
        )
        let snapBytes = AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .noChange,
          targetIDs: [],
          resumeToken: Data([0xAA]),
          readTime: Timestamp(seconds: 50, nanoseconds: 0)
        )
        await stream1.pushStale(.message(docChangeBytes))
        await stream1.pushStale(.message(snapBytes))
        _ = await AuditWait.until(timeoutSeconds: 0.15) {
          await stream1.deliveredCount() >= 3
        }
        try? await Task.sleep(nanoseconds: 40_000_000)

        let cachedAfterStaleMsg = try await client.executeQuery(query)
        XCTAssertTrue(
          cachedAfterStaleMsg.isEmpty,
          "Stale Watch message on stream #1 must not contaminate User B's cache, got \(cachedAfterStaleMsg)"
        )
        XCTAssertFalse(
          snapshots.value
            .contains(where: { snap in snap.documents.contains { $0.key == userADocKey } }),
          "Stale Watch message on stream #1 must not emit User A documents to User B's listener"
        )
      }

      // Subtest 2: Stale .closed(.unavailable) on stream #1 after stream #2 opens must not tear
      // down live Watch stream #2.
      do {
        let transport = StaleEventTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          initialUser: User(uid: "user-a"),
          transport: transport
        )
        defer {
          Task {
            await transport.finishAllChannels()
            await client.terminate()
          }
        }

        _ = try await client.listen(to: query)
        let opened1 = await AuditWait.until {
          await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 1
        }
        XCTAssertTrue(opened1)
        let stream1 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]

        try await client.handleUserChange(User(uid: "user-b"))
        let opened2 = await AuditWait.until {
          await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 2
        }
        XCTAssertTrue(opened2)
        let stream2 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[1]

        await stream1.pushStale(.closed(GRPCStatus(
          code: .unavailable,
          message: "stale stream 1 close"
        )))
        _ = await AuditWait.until(timeoutSeconds: 0.15) {
          await stream1.deliveredCount() >= 1
        }
        try? await Task.sleep(nanoseconds: 40_000_000)

        let stream2StillOpen = await client.auditHasWatchStream()
        let cancelledIDs = await transport.cancelledIDs
        XCTAssertTrue(
          stream2StillOpen,
          "Stale .closed on Watch stream #1 must not clear live Watch stream #2"
        )
        XCTAssertFalse(
          cancelledIDs.contains(stream2.id),
          "Stale .closed on Watch stream #1 must not cancel live Watch stream #2"
        )
      }
    }
  }

  func testP0_05_writeStreamStaleEventsIgnoredAcrossStreamGeneration() async throws {
    try await withAuditTimeout(seconds: 2.5, description: "P0-05 Write stream generation guard") {
      let dbID = DatabaseID(projectID: "audit-p0-05-write")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // Subtest 1: Stale .message(WriteResponse) on stream #1 after User B opens stream #2.
      do {
        let transport = StaleEventTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          initialUser: User(uid: "user-a"),
          transport: transport
        )
        defer {
          Task {
            await transport.finishAllChannels()
            await client.terminate()
          }
        }

        let mutA = Mutation.set(
          key: DocumentKey(canonical: "items/a"),
          data: ObjectValue(stringKeyed: ["who": .string("a")]),
          precondition: .none,
          transforms: []
        )
        _ = try await client.write([mutA])
        let opened1 = await AuditWait.until {
          await transport.streams(forPath: FirestoreClient.writeRPCPath).count == 1
        }
        XCTAssertTrue(opened1)
        let stream1 = await transport.streams(forPath: FirestoreClient.writeRPCPath)[0]

        try await client.handleUserChange(User(uid: "user-b"))

        let userBCompletion = AuditLockedBox<Bool>(false)
        let mutB = Mutation.set(
          key: DocumentKey(canonical: "items/b"),
          data: ObjectValue(stringKeyed: ["who": .string("b")]),
          precondition: .none,
          transforms: []
        )
        _ = try await client.write([mutB]) { _ in
          userBCompletion.set(true)
        }
        let opened2 = await AuditWait.until {
          await transport.streams(forPath: FirestoreClient.writeRPCPath).count == 2
        }
        XCTAssertTrue(opened2)

        let staleAck = AuditWire.encodeWriteResponse(
          serializer: serializer,
          streamToken: Data("user-a-token".utf8),
          commitTime: Timestamp(seconds: 77, nanoseconds: 0),
          writeResultUpdateTimes: [Timestamp(seconds: 77, nanoseconds: 0)]
        )
        await stream1.pushStale(.message(staleAck))
        _ = await AuditWait.until(timeoutSeconds: 0.15) {
          await stream1.deliveredCount() >= 1
        }
        try? await Task.sleep(nanoseconds: 40_000_000)

        XCTAssertFalse(
          userBCompletion.value,
          "Stale WriteResponse on stream #1 must not acknowledge User B's pending write"
        )
        let pendingB = try await client.auditPendingBatchCount()
        XCTAssertEqual(pendingB, 1, "User B's mutation batch must remain pending")
        let tokenB = try await client.auditLastStreamToken()
        XCTAssertNotEqual(
          tokenB,
          Data("user-a-token".utf8),
          "Stale WriteResponse on stream #1 must not overwrite User B's lastStreamToken"
        )
      }

      // Subtest 2: Stale .closed(.permissionDenied) on stream #1 after User B opens stream #2.
      do {
        let transport = StaleEventTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          initialUser: User(uid: "user-a"),
          transport: transport
        )
        defer {
          Task {
            await transport.finishAllChannels()
            await client.terminate()
          }
        }

        let mutA = Mutation.set(
          key: DocumentKey(canonical: "items/a2"),
          data: ObjectValue(stringKeyed: ["who": .string("a")]),
          precondition: .none,
          transforms: []
        )
        _ = try await client.write([mutA])
        let opened1 = await AuditWait.until {
          await transport.streams(forPath: FirestoreClient.writeRPCPath).count == 1
        }
        XCTAssertTrue(opened1)
        let stream1 = await transport.streams(forPath: FirestoreClient.writeRPCPath)[0]

        try await client.handleUserChange(User(uid: "user-b"))

        let userBCompletion = AuditLockedBox<Bool>(false)
        let mutB = Mutation.set(
          key: DocumentKey(canonical: "items/b2"),
          data: ObjectValue(stringKeyed: ["who": .string("b")]),
          precondition: .none,
          transforms: []
        )
        _ = try await client.write([mutB]) { _ in
          userBCompletion.set(true)
        }
        let opened2 = await AuditWait.until {
          await transport.streams(forPath: FirestoreClient.writeRPCPath).count == 2
        }
        XCTAssertTrue(opened2)
        let stream2 = await transport.streams(forPath: FirestoreClient.writeRPCPath)[1]

        await stream1.pushStale(.closed(GRPCStatus(
          code: .permissionDenied,
          message: "stale reject"
        )))
        _ = await AuditWait.until(timeoutSeconds: 0.15) {
          await stream1.deliveredCount() >= 1
        }
        try? await Task.sleep(nanoseconds: 40_000_000)

        XCTAssertFalse(
          userBCompletion.value,
          "Stale .closed(.permissionDenied) on stream #1 must not reject User B's pending write"
        )
        let pendingBAfterClose = try await client.auditPendingBatchCount()
        XCTAssertEqual(
          pendingBAfterClose,
          1,
          "User B's write must not be rejected by stream #1 close"
        )
        let stream2StillOpen = await client.auditHasWriteStream()
        let cancelledIDs = await transport.cancelledIDs
        XCTAssertTrue(
          stream2StillOpen,
          "Stale .closed on Write stream #1 must not close live stream #2"
        )
        XCTAssertFalse(
          cancelledIDs.contains(stream2.id),
          "Stale .closed on Write stream #1 must not cancel live stream #2"
        )
      }

      // Subtest 3: Pre-cancel in-flight dequeue race during handleUserChange (before closeStreams
      // cancels writeReaderTask), verifying real generation guards rather than only
      // Task.isCancelled.
      do {
        let transport = StaleEventTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          initialUser: User(uid: "user-a"),
          transport: transport
        )
        defer {
          Task {
            await transport.finishAllChannels()
            await client.terminate()
          }
        }

        let armed = AuditLockedBox<Bool>(false)
        let targetStreamBox = AuditLockedBox<StaleEventTransport.Stream?>(nil)
        let deliveredSem = DispatchSemaphore(value: 0)
        let staleTokenBytes = AuditWire.encodeWriteResponse(
          serializer: serializer,
          streamToken: Data("user-a-precancel-token".utf8),
          commitTime: Timestamp(seconds: 88, nanoseconds: 0),
          writeResultUpdateTimes: [Timestamp(seconds: 88, nanoseconds: 0)]
        )

        _ = try await client.listen(to: Query(path: ResourcePath(["items"]))) { _ in
          let shouldFire = armed.withLock { flag -> Bool in
            if flag {
              flag = false
              return true
            }
            return false
          }
          if shouldFire, let s1 = targetStreamBox.value {
            // Runs synchronously inside FirestoreClient's serial actor during handleUserChange's
            // emitLocalDocChanges step, after userGeneration += 1 and localStore.handleUserChange
            // but before closeStreams cancels writeReaderTask.
            s1.pushStaleFireAndForget(.message(staleTokenBytes))
            _ = deliveredSem.wait(timeout: .now() + 0.1)
            Thread.sleep(forTimeInterval: 0.01)
          }
        }

        let mutA = Mutation.set(
          key: DocumentKey(canonical: "items/a"),
          data: ObjectValue(stringKeyed: ["v": .integer(1)]),
          precondition: .none,
          transforms: []
        )
        _ = try await client.write([mutA])
        let opened1 = await AuditWait.until {
          await transport.streams(forPath: FirestoreClient.writeRPCPath).count == 1
        }
        XCTAssertTrue(opened1)
        let stream1 = await transport.streams(forPath: FirestoreClient.writeRPCPath)[0]
        await stream1.setOnDeliverSync {
          deliveredSem.signal()
        }
        targetStreamBox.set(stream1)
        armed.set(true)

        try await client.handleUserChange(User(uid: "user-b"))
        try? await Task.sleep(nanoseconds: 50_000_000)

        let tokenB = try await client.auditLastStreamToken()
        XCTAssertNotEqual(
          tokenB,
          Data("user-a-precancel-token".utf8),
          "Event dequeued from stream #1 before Task cancellation must be rejected by generation check"
        )
      }
    }
  }

  // MARK: - P0-06: WriteStream Handshake Send Failure Recovery

  func testP0_06_writeStreamHandshakeSendFailureDoesNotWedgeFutureWrites() async throws {
    try await withAuditTimeout(seconds: 2.0, description: "P0-06 handshake send failure recovery") {
      let dbID = DatabaseID(projectID: "audit-p0-06")
      let serializer = FirestoreSerializer(databaseID: dbID)
      let transport = AuditControllableTransport(
        requiresWriteStreamHandshakeAck: true,
        supportsAutoReconnect: false
      )
      await transport.setSendHook { _, path, _ in
        if path == FirestoreClient.writeRPCPath {
          throw TransportError.connectionClosed("injected handshake send failure")
        }
      }

      let client = try FirestoreClient(
        databaseID: dbID,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      defer { Task { await client.terminate() } }

      let mut1 = Mutation.set(
        key: DocumentKey(canonical: "items/d1"),
        data: ObjectValue(stringKeyed: ["v": .integer(1)]),
        precondition: .none,
        transforms: []
      )
      // Attempt 1 throws because handshake send fails.
      _ = try? await client.write([mut1])

      let wedgedStream = await client.auditHasWriteStream()
      XCTAssertFalse(
        wedgedStream,
        "Handshake send failure must clean up writeStream to nil instead of leaking a stream without a reader"
      )

      // Clear the injected error and enqueue a second write / trigger fillWritePipeline().
      await transport.setSendHook(nil)
      let mut2 = Mutation.set(
        key: DocumentKey(canonical: "items/d2"),
        data: ObjectValue(stringKeyed: ["v": .integer(2)]),
        precondition: .none,
        transforms: []
      )
      _ = try await client.write([mut2])
      try await client.auditTriggerFillWritePipeline()

      let openedStreams = await transport.openedBidiStreams.filter {
        $0.path == FirestoreClient.writeRPCPath
      }
      XCTAssertEqual(
        openedStreams.count,
        2,
        "Clearing the send error and writing again must open a fresh Write stream #2"
      )
      let sentPayloads = await transport.sentPayloadsByPath[FirestoreClient.writeRPCPath] ?? []
      XCTAssertGreaterThanOrEqual(
        sentPayloads.count,
        2,
        "Fresh Write stream #2 must transmit the Write handshake request"
      )

      if let stream2 = openedStreams.last {
        stream2.push(.message(AuditWire.encodeWriteResponse(
          serializer: serializer,
          streamToken: Data("tok-hs".utf8)
        )))
        let batchesSent = await AuditWait.until(timeoutSeconds: 0.4) {
          let payloads = await transport.sentPayloadsByPath[FirestoreClient.writeRPCPath] ?? []
          return payloads.count >= 4
        }
        XCTAssertTrue(
          batchesSent,
          "After handshake ack on stream #2, pending mutation batches must flow through the pipeline"
        )
      }
    }
  }

  // MARK: - P0-07: WriteStream.fillWritePipeline Reentrancy, Token & Stream Refresh

  func testP0_07_fillWritePipelineSerializesConcurrentCallsAndRefreshesStreamAndToken() async throws {
    try await withAuditTimeout(seconds: 3.0, description: "P0-07 fillWritePipeline reentrancy") {
      let dbID = DatabaseID(projectID: "audit-p0-07")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // Subtest 1: Concurrent fillWritePipeline() calls must serialize sends (never concurrent
      // overlapping ws.send or duplicate batch 1 transmission).
      do {
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let batch1Gate = AuditAsyncGate()
        let activeSends = AuditLockedBox<Int>(0)
        let maxConcurrentSends = AuditLockedBox<Int>(0)
        let sentDocNames = AuditLockedBox<[String]>([])

        await transport.setSendHook { _, path, data in
          guard path == FirestoreClient.writeRPCPath else { return }
          let decoded = try AuditWire.decodeWriteRequest(from: data)
          guard decoded.writeCount > 0 else { return }
          let current = activeSends.withLock { count -> Int in
            count += 1
            return count
          }
          maxConcurrentSends.withLock { maxCount in
            if current > maxCount { maxCount = current }
          }
          sentDocNames.withLock { $0.append(contentsOf: decoded.documentNames) }
          if decoded.documentNames.contains(where: { $0.hasSuffix("/items/b1") }) {
            await batch1Gate.arriveAndWait()
          }
          activeSends.withLock { $0 -= 1 }
        }

        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        let mut1 = Mutation.set(
          key: DocumentKey(canonical: "items/b1"),
          data: ObjectValue(stringKeyed: ["n": .integer(1)]),
          precondition: .none,
          transforms: []
        )
        let mut2 = Mutation.set(
          key: DocumentKey(canonical: "items/b2"),
          data: ObjectValue(stringKeyed: ["n": .integer(2)]),
          precondition: .none,
          transforms: []
        )

        let write1Task = Task { try await client.write([mut1]) }
        await batch1Gate.waitForArrival()

        // While batch 1 is suspended inside ws.send, concurrently enqueue batch 2 and trigger
        // a second fillWritePipeline().
        let write2Task = Task { try await client.write([mut2]) }
        try? await Task.sleep(nanoseconds: 50_000_000)

        await batch1Gate.release()
        _ = try await write1Task.value
        _ = try await write2Task.value

        let bothSent = await AuditWait.until(timeoutSeconds: 0.4) {
          sentDocNames.value.count >= 2
        }
        XCTAssertTrue(bothSent, "Both batch 1 and batch 2 should eventually be sent")
        XCTAssertEqual(
          maxConcurrentSends.value,
          1,
          "fillWritePipeline() must serialize outbound sends so batch 2 does not enter ws.send concurrently with batch 1"
        )
        let b1SendCount = sentDocNames.value.filter { $0.hasSuffix("/items/b1") }.count
        XCTAssertEqual(b1SendCount, 1, "Batch 1 must never be transmitted more than once")
      }

      // Subtest 2: If a WriteResponse updates lastStreamToken while fillWritePipeline is suspended
      // inside await ws.send(batch 1), batch 2 must use the refreshed streamToken, not the stale
      // one.
      do {
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: true,
          supportsAutoReconnect: false
        )
        let batch1Gate = AuditAsyncGate()
        let recordedTokensByDoc = AuditLockedBox<[(doc: String, token: Data)]>([])

        await transport.setSendHook { _, path, data in
          guard path == FirestoreClient.writeRPCPath else { return }
          let decoded = try AuditWire.decodeWriteRequest(from: data)
          guard decoded.writeCount > 0 else { return }
          for name in decoded.documentNames {
            recordedTokensByDoc.withLock { $0.append((name, decoded.streamToken)) }
          }
          if decoded.documentNames.contains(where: { $0.hasSuffix("/items/t1") }) {
            await batch1Gate.arriveAndWait()
          }
        }

        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        try await client.disableNetwork()
        _ = try await client.write([Mutation.set(
          key: DocumentKey(canonical: "items/t1"),
          data: ObjectValue(stringKeyed: ["v": .integer(1)]),
          precondition: .none,
          transforms: []
        )])
        _ = try await client.write([Mutation.set(
          key: DocumentKey(canonical: "items/t2"),
          data: ObjectValue(stringKeyed: ["v": .integer(2)]),
          precondition: .none,
          transforms: []
        )])

        // Re-enable network so Write stream opens and sends handshake.
        try await client.enableNetwork()
        let ws1 = await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath)
        XCTAssertNotNil(ws1)

        // Complete handshake with tok-0; this starts fillWritePipeline() sending t1 and t2.
        ws1?.push(.message(AuditWire.encodeWriteResponse(
          serializer: serializer,
          streamToken: Data("tok-0".utf8)
        )))
        await batch1Gate.waitForArrival()

        // While suspended on t1's ws.send, acknowledge t1 with updated streamToken tok-1.
        ws1?.push(.message(AuditWire.encodeWriteResponse(
          serializer: serializer,
          streamToken: Data("tok-1".utf8),
          commitTime: Timestamp(seconds: 10, nanoseconds: 0),
          writeResultUpdateTimes: [Timestamp(seconds: 10, nanoseconds: 0)]
        )))
        let tokenUpdated = await AuditWait.until(timeoutSeconds: 0.4) {
          (try? await client.auditLastStreamToken()) == Data("tok-1".utf8)
        }
        XCTAssertTrue(tokenUpdated, "Expected lastStreamToken to advance to tok-1")

        await batch1Gate.release()
        let t2Sent = await AuditWait.until(timeoutSeconds: 0.4) {
          recordedTokensByDoc.value.contains(where: { $0.doc.hasSuffix("/items/t2") })
        }
        XCTAssertTrue(t2Sent, "Expected batch t2 to be transmitted")
        let t2Entry = recordedTokensByDoc.value.first(where: { $0.doc.hasSuffix("/items/t2") })
        XCTAssertEqual(
          t2Entry?.token,
          Data("tok-1".utf8),
          "Batch t2 must encode the refreshed stream token tok-1 rather than stale pre-loop tok-0"
        )
      }

      // Subtest 3: If the write stream closes and restarts into stream #2 while Call A is suspended
      // in await ws.send(batch 1), Call A must not send batch 2 on the dead captured stream #1.
      do {
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let batch1Gate = AuditAsyncGate()
        let sendsOnStream1AfterRestart = AuditLockedBox<Int>(0)
        let stream1ClosedFlag = AuditLockedBox<Bool>(false)

        await transport.setSendHook { streamID, path, data in
          guard path == FirestoreClient.writeRPCPath else { return }
          let decoded = try AuditWire.decodeWriteRequest(from: data)
          guard decoded.writeCount > 0 else { return }
          if streamID == 1 && stream1ClosedFlag.value {
            sendsOnStream1AfterRestart.withLock { $0 += 1 }
          }
          if streamID == 1 && decoded.documentNames.contains(where: { $0.hasSuffix("/items/r1") }) {
            await batch1Gate.arriveAndWait()
          }
        }

        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        try await client.disableNetwork()
        _ = try await client.write([Mutation.set(
          key: DocumentKey(canonical: "items/r1"),
          data: ObjectValue(stringKeyed: ["v": .integer(1)]),
          precondition: .none,
          transforms: []
        )])
        _ = try await client.write([Mutation.set(
          key: DocumentKey(canonical: "items/r2"),
          data: ObjectValue(stringKeyed: ["v": .integer(2)]),
          precondition: .none,
          transforms: []
        )])

        let enableTask = Task { try await client.enableNetwork() }
        await batch1Gate.waitForArrival()

        let ws1 = await transport.openedBidiStreams
          .first(where: { $0.path == FirestoreClient.writeRPCPath })
        XCTAssertNotNil(ws1)

        // Close stream #1 with a transient error so stream #2 opens immediately.
        stream1ClosedFlag.set(true)
        ws1?.push(.closed(GRPCStatus(code: .unavailable, message: "restart stream")))
        let stream2Opened = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.openedBidiStreams.filter { $0.path == FirestoreClient.writeRPCPath }
            .count >= 2
        }
        XCTAssertTrue(stream2Opened, "Expected Write stream #2 to open after stream #1 closed")

        await batch1Gate.release()
        _ = try? await enableTask.value
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(
          sendsOnStream1AfterRestart.value,
          0,
          "Suspended fillWritePipeline() must not transmit batch r2 on closed stream #1 after stream #2 opened"
        )
      }
    }
  }

  // MARK: - P0-08: Cross-User (User, batchID) Collision (Memory and SQLite)

  func testP0_08_crossUserBatchIDCollisionIsolatedInMemory() async throws {
    try await runCrossUserBatchCollisionCheck(persistenceMode: .memory(eagerGC: false))
  }

  func testP0_08_crossUserBatchIDCollisionIsolatedInSQLite() async throws {
    let dbURL = makeAuditTempSQLiteURL(prefix: "p0-08-cross-user")
    defer { AuditWire.removeSQLiteArtifacts(at: dbURL) }
    try await runCrossUserBatchCollisionCheck(persistenceMode: .sqlite(fileURL: dbURL))
  }

  private func runCrossUserBatchCollisionCheck(persistenceMode: PersistenceMode) async throws {
    try await withAuditTimeout(seconds: 2.5, description: "P0-08 cross-user batchID isolation") {
      let dbID = DatabaseID(projectID: "audit-p0-08")
      let serializer = FirestoreSerializer(databaseID: dbID)
      let transport = AuditControllableTransport(
        requiresWriteStreamHandshakeAck: false,
        supportsAutoReconnect: false
      )
      let client = try FirestoreClient(
        databaseID: dbID,
        persistenceMode: persistenceMode,
        initialUser: User(uid: "user-a"),
        transport: transport
      )
      defer { Task { await client.terminate() } }

      // Keep User A's write offline so its ack is held while switching to User B.
      try await client.disableNetwork()

      let userACallbackFired = AuditLockedBox<Bool>(false)
      let userAWaitResolved = AuditLockedBox<Bool>(false)
      let mutA1 = Mutation.set(
        key: DocumentKey(canonical: "items/userA-1"),
        data: ObjectValue(stringKeyed: ["owner": .string("A")]),
        precondition: .none,
        transforms: []
      )
      let mutA2 = Mutation.set(
        key: DocumentKey(canonical: "items/userA-2"),
        data: ObjectValue(stringKeyed: ["owner": .string("A2")]),
        precondition: .none,
        transforms: []
      )
      let batchA1 = try await client.write([mutA1]) { _ in
        userACallbackFired.set(true)
      }
      let userAWaitTask = Task {
        try await client.writeAndWait([mutA2])
        userAWaitResolved.set(true)
      }
      let a2Queued = await AuditWait.until(timeoutSeconds: 0.4) {
        (try? await client.auditPendingBatchCount()) == 2
      }
      XCTAssertTrue(a2Queued, "Expected both User A batches to be persisted locally")

      // Switch to User B and enable network.
      try await client.handleUserChange(User(uid: "user-b"))
      try await client.enableNetwork()

      // Enqueue two writes for User B without callbacks so batchIDs 1 and 2 collide if not scoped.
      let mutB1 = Mutation.set(
        key: DocumentKey(canonical: "items/userB-1"),
        data: ObjectValue(stringKeyed: ["owner": .string("B1")]),
        precondition: .none,
        transforms: []
      )
      let mutB2 = Mutation.set(
        key: DocumentKey(canonical: "items/userB-2"),
        data: ObjectValue(stringKeyed: ["owner": .string("B2")]),
        precondition: .none,
        transforms: []
      )
      _ = try await client.write([mutB1], completion: nil)
      _ = try await client.write([mutB2], completion: nil)

      let userBStreamOpened = await AuditWait.until(timeoutSeconds: 0.4) {
        await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath) != nil
      }
      XCTAssertTrue(userBStreamOpened, "Expected User B write stream to open")
      guard let streamB = await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath)
      else {
        XCTFail("Missing User B write stream")
        return
      }

      // Acknowledge both of User B's writes on the server.
      streamB.push(.message(AuditWire.encodeWriteResponse(
        serializer: serializer,
        streamToken: Data("tok-b1".utf8),
        commitTime: Timestamp(seconds: 20, nanoseconds: 0),
        writeResultUpdateTimes: [Timestamp(seconds: 20, nanoseconds: 0)]
      )))
      streamB.push(.message(AuditWire.encodeWriteResponse(
        serializer: serializer,
        streamToken: Data("tok-b2".utf8),
        commitTime: Timestamp(seconds: 21, nanoseconds: 0),
        writeResultUpdateTimes: [Timestamp(seconds: 21, nanoseconds: 0)]
      )))

      let userBDrained = await AuditWait.until(timeoutSeconds: 0.4) {
        (try? await client.auditPendingBatchCount()) == 0
      }
      XCTAssertTrue(userBDrained, "Expected User B's mutation queue to drain after acks")
      try? await Task.sleep(nanoseconds: 50_000_000)

      XCTAssertFalse(
        userACallbackFired.value,
        "Acknowledging User B's batch must not invoke User A's write completion for batchID \(batchA1)"
      )
      XCTAssertFalse(
        userAWaitResolved.value,
        "Acknowledging User B's batch must not resolve User A's suspended writeAndWait"
      )

      // Switch back to User A and acknowledge User A's pending writes; now User A's completion
      // and writeAndWait must resolve cleanly.
      try await client.handleUserChange(User(uid: "user-a"))
      let streamAOpened = await AuditWait.until(timeoutSeconds: 0.4) {
        await transport.openedBidiStreams.filter { $0.path == FirestoreClient.writeRPCPath }
          .count >= 2
      }
      XCTAssertTrue(streamAOpened, "Expected Write stream to reopen for User A")
      if let streamA = await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath) {
        streamA.push(.message(AuditWire.encodeWriteResponse(
          serializer: serializer,
          streamToken: Data("tok-a1".utf8),
          commitTime: Timestamp(seconds: 30, nanoseconds: 0),
          writeResultUpdateTimes: [Timestamp(seconds: 30, nanoseconds: 0)]
        )))
        streamA.push(.message(AuditWire.encodeWriteResponse(
          serializer: serializer,
          streamToken: Data("tok-a2".utf8),
          commitTime: Timestamp(seconds: 31, nanoseconds: 0),
          writeResultUpdateTimes: [Timestamp(seconds: 31, nanoseconds: 0)]
        )))
      }
      let userAResolved = await AuditWait.until(timeoutSeconds: 0.5) {
        userACallbackFired.value && userAWaitResolved.value
      }
      XCTAssertTrue(
        userAResolved,
        "After switching back to User A and acking User A's batches, both callback and writeAndWait must resolve"
      )
      await client.terminate()
      if userAResolved {
        try await userAWaitTask.value
      } else {
        _ = try? await userAWaitTask.value
      }
    }
  }

  // MARK: - P0-09: Datastore Unauthenticated Fallback on User Switch / Termination

  func testP0_09_datastoreAbortsOrRetriesWithFreshAuthOnUserSwitchAndTermination() async throws {
    try await withAuditTimeout(seconds: 3.0, description: "P0-09 Datastore auth fallback guard") {
      let dbID = DatabaseID(projectID: "audit-p0-09")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // Helper to verify user switch mid-auth never sends an unauthenticated request.
      enum RPCTarget: Sendable {
        case aggregation
        case pipeline
        case transaction
      }

      for rpc in [RPCTarget.aggregation, .pipeline, .transaction] {
        let gate = AuditAsyncGate()
        let callIndex = AuditLockedBox<Int>(0)
        let authProvider = AuditAuthTokenProvider { _ in
          let idx = callIndex.withLock { c -> Int in
            c += 1
            return c
          }
          if idx == 1 {
            await gate.arriveAndWait()
            return "token-user-a"
          }
          return "token-user-b"
        }
        let transport = AuditControllableTransport()
        await transport.setServerStreamHook { path, _, _ in
          if path == FirestoreClient.runAggregationQueryRPCPath {
            let resp = try AuditWire.encodeAggregationResponse(
              serializer: serializer,
              fields: ["c": .integer(1)]
            )
            return AuditControllableTransport.ControllableServerStream(
              events: [.message(resp), .closed(GRPCStatus(code: .ok))]
            )
          }
          return AuditControllableTransport.ControllableServerStream(
            events: [.closed(GRPCStatus(code: .ok))]
          )
        }
        await transport.setUnaryHook { _, _, _ in
          (Data(), GRPCMetadata(), GRPCMetadata())
        }

        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          initialUser: User(uid: "user-a"),
          transport: transport,
          authProvider: authProvider
        )
        defer { Task { await client.terminate() } }

        let rpcTask = Task {
          switch rpc {
          case .aggregation:
            _ = try await client.runAggregationQuery(
              Query(path: ResourcePath(["items"])),
              aggregates: [.count(alias: "c")]
            )
          case .pipeline:
            _ = try await client.executePipeline(
              StructuredPipeline(stages: [PipelineStage(name: "collection")])
            )
          case .transaction:
            _ = try await client.runTransaction(maxAttempts: 1) { tx in
              try await tx.set(
                DocumentKey(canonical: "items/d1"),
                data: ObjectValue(stringKeyed: ["x": .integer(1)])
              )
              return true
            }
          }
        }

        await gate.waitForArrival()
        try await client.handleUserChange(User(uid: "user-b"))
        await gate.release()
        _ = try? await rpcTask.value

        let serverCalls = await transport.serverStreamCalls
        let unaryCalls = await transport.unaryCalls
        for call in serverCalls {
          XCTAssertEqual(
            call.metadata.firstValue(for: "authorization"),
            "Bearer token-user-b",
            "User switch during \(rpc) must never invoke openServerStream with missing or stale authorization"
          )
        }
        for call in unaryCalls {
          XCTAssertEqual(
            call.metadata.firstValue(for: "authorization"),
            "Bearer token-user-b",
            "User switch during \(rpc) must never invoke unaryCall with missing or stale authorization"
          )
        }
      }

      // Also verify terminate() while awaiting credentials aborts without hitting transport.
      for rpc in [RPCTarget.aggregation, .pipeline, .transaction] {
        let gate = AuditAsyncGate()
        let authProvider = AuditAuthTokenProvider { _ in
          await gate.arriveAndWait()
          return "token-before-term"
        }
        let transport = AuditControllableTransport()
        await transport.setServerStreamHook { _, _, _ in
          AuditControllableTransport.ControllableServerStream(
            events: [.closed(GRPCStatus(code: .ok))]
          )
        }
        await transport.setUnaryHook { _, _, _ in
          (Data(), GRPCMetadata(), GRPCMetadata())
        }

        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          authProvider: authProvider
        )

        let rpcTask = Task { () -> Bool in
          do {
            switch rpc {
            case .aggregation:
              _ = try await client.runAggregationQuery(
                Query(path: ResourcePath(["items"])),
                aggregates: [.count(alias: "c")]
              )
            case .pipeline:
              _ = try await client.executePipeline(
                StructuredPipeline(stages: [PipelineStage(name: "collection")])
              )
            case .transaction:
              _ = try await client.runTransaction(maxAttempts: 1) { tx in
                try await tx.set(
                  DocumentKey(canonical: "items/d1"),
                  data: ObjectValue(stringKeyed: ["x": .integer(1)])
                )
                return true
              }
            }
            return false
          } catch {
            return true
          }
        }

        await gate.waitForArrival()
        await client.terminate()
        await gate.release()
        let didThrow = await rpcTask.value
        let serverCalls = await transport.serverStreamCalls
        let unaryCalls = await transport.unaryCalls

        XCTAssertTrue(didThrow, "\(rpc) must throw when client terminates mid-credential fetch")
        XCTAssertTrue(
          serverCalls.isEmpty && unaryCalls.isEmpty,
          "\(rpc) must not hit transport after terminate() ran during credential fetch"
        )
      }
    }
  }

  // MARK: - P0-10: OnlineStateTracker 10-Second Timeout

  func testP0_10_onlineStateTimeoutTransitionsToOfflineAndCancelsOnWatchResponse() async throws {
    try await withAuditTimeout(seconds: 2.5, description: "P0-10 10s online_state_timeout") {
      let dbID = DatabaseID(projectID: "audit-p0-10")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // Part 1: Server opens Watch stream but sends no initial response; advancing clock 10.1s
      // must transition OnlineState to .offline and emit an isFromCache snapshot.
      do {
        let clock = AuditManualClock()
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: true,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock
        )
        defer { Task { await client.terminate() } }

        let receivedSnapshots = AuditLockedBox<[ViewSnapshot]>([])
        _ = try await client.listen(to: Query(path: ResourcePath(["items"]))) { res in
          if case let .success(snap) = res {
            receivedSnapshots.withLock { $0.append(snap) }
          }
        }

        let watchOpened = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.latestBidiStream(forPath: FirestoreClient.listenRPCPath) != nil
        }
        XCTAssertTrue(watchOpened, "Expected Watch stream to open")

        _ = await clock.waitForPendingSleeps(atLeast: 1, timeoutSeconds: 0.25)
        clock.advance(bySeconds: 10.1)

        let wentOffline = await AuditWait.until(timeoutSeconds: 0.3) {
          await client.auditOnlineState() == .offline
        }
        XCTAssertTrue(
          wentOffline,
          "OnlineState must transition to .offline after 10s without a Watch response"
        )
        let emittedCached = await AuditWait.until(timeoutSeconds: 0.3) {
          receivedSnapshots.value.contains(where: { $0.isFromCache })
        }
        XCTAssertTrue(
          emittedCached,
          "Transitioning to .offline after 10s must emit an isFromCache = true snapshot"
        )
      }

      // Part 2: Receiving a Watch response before 10s cancels the timer so advancing past 10s
      // keeps OnlineState at .online.
      do {
        let clock = AuditManualClock()
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: true,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock
        )
        defer { Task { await client.terminate() } }

        _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
        let watchOpened = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.latestBidiStream(forPath: FirestoreClient.listenRPCPath) != nil
        }
        XCTAssertTrue(watchOpened)
        guard let ws = await transport.latestBidiStream(forPath: FirestoreClient.listenRPCPath)
        else {
          XCTFail("Missing Watch stream")
          return
        }

        _ = await clock.waitForPendingSleeps(atLeast: 1, timeoutSeconds: 0.2)
        clock.advance(bySeconds: 5.0)
        ws.push(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .add,
          targetIDs: [2]
        )))
        let becameOnline = await AuditWait.until(timeoutSeconds: 0.3) {
          await client.auditOnlineState() == .online
        }
        XCTAssertTrue(
          becameOnline,
          "Receiving a Watch response must transition OnlineState to .online"
        )

        clock.advance(bySeconds: 10.0)
        try? await Task.sleep(nanoseconds: 50_000_000)
        let stateAfter15s = await client.auditOnlineState()
        XCTAssertEqual(
          stateAfter15s,
          .online,
          "Receiving a Watch response before 10s must cancel the timeout timer and preserve .online"
        )
      }
    }
  }

  // MARK: - P1-12: WriteStream Backoff Reset on Handshake

  func testP1_12_writeStreamBackoffNotResetOnHandshakeResponse() async throws {
    try await withAuditTimeout(
      seconds: 3.0,
      description: "P1-12 WriteStream handshake backoff reset"
    ) {
      let dbID = DatabaseID(projectID: "audit-p1-12")
      let serializer = FirestoreSerializer(databaseID: dbID)
      let clock = AuditManualClock()
      let random = AuditFixedRandomSource(values: [0.5])
      let transport = AuditControllableTransport(
        requiresWriteStreamHandshakeAck: true,
        supportsAutoReconnect: true
      )
      let client = try FirestoreClient(
        databaseID: dbID,
        persistenceMode: .memory(eagerGC: false),
        transport: transport,
        clock: clock,
        random: random
      )
      defer { Task { await client.terminate() } }

      _ = try await client.write([Mutation.set(
        key: DocumentKey(canonical: "items/d1"),
        data: ObjectValue(stringKeyed: ["v": .integer(1)]),
        precondition: .none,
        transforms: []
      )])

      // Drive 4 cycles: on each cycle the server accepts the handshake, receives batch 1, and
      // immediately closes with .unavailable. On cycle 1 backoff starts at 0s (immediate retry),
      // then cycles 2, 3, 4 must schedule exponentially growing delays (1.0s, 1.5s, 2.25s).
      for cycle in 1 ... 4 {
        let streamOpened = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.openedBidiStreams.filter {
            $0.path == FirestoreClient.writeRPCPath
          }.count >= cycle
        }
        guard streamOpened else {
          XCTFail("Expected Write stream #\(cycle) to open")
          break
        }
        let writeStreams = await transport.openedBidiStreams.filter {
          $0.path == FirestoreClient.writeRPCPath
        }
        let stream = writeStreams[cycle - 1]
        let payloadCountBeforeHandshake = await transport
          .sentPayloadsByPath[FirestoreClient.writeRPCPath]?.count ?? 0

        stream.push(.message(AuditWire.encodeWriteResponse(
          serializer: serializer,
          streamToken: Data("hs-\(cycle)".utf8)
        )))

        // Wait for mutation batch 1 to be transmitted after handshake completes.
        let sentBatch = await AuditWait.until(timeoutSeconds: 0.4) {
          let count = await transport.sentPayloadsByPath[FirestoreClient.writeRPCPath]?.count ?? 0
          return count > payloadCountBeforeHandshake
        }
        XCTAssertTrue(sentBatch, "Expected mutation batch 1 to be sent on stream #\(cycle)")

        let sleepsBeforeClose = clock.recordedSleepsNanos.count
        stream.push(.closed(GRPCStatus(code: .unavailable, message: "retryable failure \(cycle)")))

        if cycle >= 2 {
          _ = await AuditWait.until(timeoutSeconds: 0.25) {
            clock.recordedSleepsNanos.dropFirst(sleepsBeforeClose).contains(where: {
              $0 > 0 && $0 < 9_000_000_000
            })
          }
          if cycle < 4 {
            clock.advance(bySeconds: 3.0)
          }
        }
      }

      // Exclude 0ns immediate retries, 10s healthy timers, and 60s idle timers.
      let reconnectSleeps = clock.recordedSleepsNanos.filter {
        $0 > 0 && $0 < 9_000_000_000
      }
      XCTAssertGreaterThanOrEqual(
        reconnectSleeps.count,
        3,
        "Expected 3 positive exponentially increasing reconnect sleeps after handshake failures, got \(reconnectSleeps)"
      )
      if reconnectSleeps.count >= 3 {
        XCTAssertGreaterThan(
          reconnectSleeps[1],
          reconnectSleeps[0],
          "Second reconnect delay (\(reconnectSleeps[1])ns) must exceed first (\(reconnectSleeps[0])ns)"
        )
        XCTAssertGreaterThan(
          reconnectSleeps[2],
          reconnectSleeps[1],
          "Third reconnect delay (\(reconnectSleeps[2])ns) must exceed second (\(reconnectSleeps[1])ns)"
        )
      }
    }
  }

  // MARK: - P1-13: WriteStream.writeAndWait Offline / Transient Error Handling

  func testP1_13_writeAndWaitRetriesTransientOpenFailureWithoutThrowing() async throws {
    try await withAuditTimeout(seconds: 2.5, description: "P1-13 writeAndWait transient retry") {
      let dbID = DatabaseID(projectID: "audit-p1-13")
      let serializer = FirestoreSerializer(databaseID: dbID)
      let clock = AuditManualClock()
      let transport = AuditControllableTransport(
        requiresWriteStreamHandshakeAck: false,
        supportsAutoReconnect: true
      )
      let openAttempts = AuditLockedBox<Int>(0)
      await transport.setOpenBidiHook { path, _ in
        guard path == FirestoreClient.writeRPCPath else { return }
        let attempt = openAttempts.withLock { c -> Int in
          c += 1
          return c
        }
        if attempt == 1 {
          throw TransportError.connectionClosed("transient offline failure")
        }
      }

      let client = try FirestoreClient(
        databaseID: dbID,
        persistenceMode: .memory(eagerGC: false),
        transport: transport,
        clock: clock
      )
      defer { Task { await client.terminate() } }

      let key = DocumentKey(canonical: "items/offline-write")
      let mut = Mutation.set(
        key: key,
        data: ObjectValue(stringKeyed: ["saved": .boolean(true)]),
        precondition: .none,
        transforms: []
      )

      let writeTask = Task {
        try await client.writeAndWait([mut])
      }

      // Advance the clock in small steps if a retry sleep is scheduled so attempt #2 opens.
      let retriedAndOpened = await AuditWait.until(timeoutSeconds: 0.6) {
        if clock.pendingSleepCount > 0 {
          clock.advance(bySeconds: 2.0)
        }
        return await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath) != nil
      }

      // Check local persistence regardless of network state.
      let localDocs = try await client.executeQuery(Query(path: ResourcePath(["items"])))
      XCTAssertEqual(localDocs.count, 1, "writeAndWait must persist the mutation locally")

      if !retriedAndOpened {
        // Propagate any thrown error directly so the failure message shows the TransportError.
        do {
          try await writeTask.value
        } catch {
          XCTFail(
            "writeAndWait must not throw transient TransportError to the caller; threw: \(error)"
          )
          return
        }
        XCTFail("writeAndWait did not schedule a background retry to open Write stream #2")
        return
      }

      guard let ws = await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath) else {
        XCTFail("Missing retried Write stream")
        return
      }
      ws.push(.message(AuditWire.encodeWriteResponse(
        serializer: serializer,
        streamToken: Data("tok-retry".utf8),
        commitTime: Timestamp(seconds: 40, nanoseconds: 0),
        writeResultUpdateTimes: [Timestamp(seconds: 40, nanoseconds: 0)]
      )))

      try await writeTask.value
    }
  }

  // MARK: - P1-14: encodeRunAggregationQueryRequestBytes with limit(toLast:)

  func testP1_14_encodeRunAggregationQueryFlipsLimitToLastOrderAndBounds() throws {
    let dbID = DatabaseID(projectID: "audit-p1-14")
    let serializer = FirestoreSerializer(databaseID: dbID)
    let query = Query(
      path: ResourcePath(["scores"]),
      orderBy: [OrderBy(field: FieldPath(["score"]), direction: .ascending)],
      limit: 5,
      limitType: .last,
      startAt: Bound(position: [.integer(10)], inclusive: true),
      endAt: Bound(position: [.integer(90)], inclusive: false)
    )

    let bytes = try serializer.encodeRunAggregationQueryRequestBytes(
      query: query,
      aggregates: [.sum(field: FieldPath(["score"]), alias: "total")]
    )

    // Decode RunAggregationQueryRequest -> field 2 StructuredAggregationQuery -> field 1
    // StructuredQuery.
    var reqReader = ProtobufReader(bytes)
    var orderBys: [(field: String, direction: Int32)] = []
    var decodedLimit: Int32? = nil
    var startAtValues: [FirestoreValue] = []
    var startAtBefore: Bool? = nil
    var endAtValues: [FirestoreValue] = []
    var endAtBefore: Bool? = nil

    while let (fn, wt) = try reqReader.nextTag() {
      if fn == 2 {
        try reqReader.expectWireType(wt, .lengthDelimited)
        var saq = try reqReader.readSubmessage()
        while let (sfn, swt) = try saq.nextTag() {
          if sfn == 1 {
            try saq.expectWireType(swt, .lengthDelimited)
            var sq = try saq.readSubmessage()
            while let (qfn, qwt) = try sq.nextTag() {
              switch qfn {
              case 4:
                try sq.expectWireType(qwt, .lengthDelimited)
                var ow = try sq.readSubmessage()
                var fieldName = ""
                var dir: Int32 = 0
                while let (ofn, owt) = try ow.nextTag() {
                  if ofn == 1 {
                    var fr = try ow.readSubmessage()
                    while let (ffn, fwt) = try fr.nextTag() {
                      if ffn == 2 { fieldName = try fr.readString() }
                      else { try fr.skip(wireType: fwt) }
                    }
                  } else if ofn == 2 {
                    dir = try ow.readInt32()
                  } else {
                    try ow.skip(wireType: owt)
                  }
                }
                orderBys.append((fieldName, dir))
              case 5:
                var lw = try sq.readSubmessage()
                while let (lfn, lwt) = try lw.nextTag() {
                  if lfn == 1 { decodedLimit = try lw.readInt32() }
                  else { try lw.skip(wireType: lwt) }
                }
              case 7:
                var cw = try sq.readSubmessage()
                while let (cfn, cwt) = try cw.nextTag() {
                  if cfn == 1 {
                    var vw = try cw.readSubmessage()
                    try startAtValues.append(serializer.readValue(from: &vw))
                  } else if cfn == 2 {
                    startAtBefore = try cw.readBool()
                  } else {
                    try cw.skip(wireType: cwt)
                  }
                }
              case 8:
                var cw = try sq.readSubmessage()
                while let (cfn, cwt) = try cw.nextTag() {
                  if cfn == 1 {
                    var vw = try cw.readSubmessage()
                    try endAtValues.append(serializer.readValue(from: &vw))
                  } else if cfn == 2 {
                    endAtBefore = try cw.readBool()
                  } else {
                    try cw.skip(wireType: cwt)
                  }
                }
              default:
                try sq.skip(wireType: qwt)
              }
            }
          } else {
            try saq.skip(wireType: swt)
          }
        }
      } else {
        try reqReader.skip(wireType: wt)
      }
    }

    XCTAssertEqual(decodedLimit, 5)
    XCTAssertEqual(
      orderBys.count,
      1,
      "Aggregate target must preserve explicit orderBy without adding __name__"
    )
    XCTAssertEqual(orderBys.first?.field, "score")
    XCTAssertEqual(
      orderBys.first?.direction,
      2,
      "limit(toLast:) aggregation must flip ascending orderBy to DESCENDING (2) matching Query.toTarget()"
    )
    XCTAssertEqual(
      startAtValues,
      [.integer(90)],
      "limit(toLast:) aggregation must swap endAt into start_at"
    )
    XCTAssertEqual(
      endAtValues,
      [.integer(10)],
      "limit(toLast:) aggregation must swap startAt into end_at"
    )
    XCTAssertEqual(
      startAtBefore ?? false,
      false,
      "Swapped start_at must preserve original endAt.inclusive (false)"
    )
    XCTAssertEqual(
      endAtBefore ?? false,
      false,
      "Swapped end_at must encode !original startAt.inclusive (false)"
    )
  }

  // MARK: - P1-15: RemoteStore Swallowed Open Failures

  func testP1_15_remoteStoreSchedulesReconnectOnTransientOpenFailures() async throws {
    try await withAuditTimeout(seconds: 3.5,
                               description: "P1-15 RemoteStore reconnect scheduling") {
      let dbID = DatabaseID(projectID: "audit-p1-15")
      let mut = Mutation.set(
        key: DocumentKey(canonical: "items/m1"),
        data: ObjectValue(stringKeyed: ["v": .integer(1)]),
        precondition: .none,
        transforms: []
      )

      // (a) handleNetworkReachabilityChange(isReachable: true)
      do {
        let clock = AuditManualClock()
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock
        )
        defer { Task { await client.terminate() } }

        _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
        _ = try await client.write([mut])
        _ = await AuditWait.until(timeoutSeconds: 0.4) {
          let streams = await transport.openedBidiStreams
          return streams.contains(where: { $0.path == FirestoreClient.listenRPCPath })
            && streams.contains(where: { $0.path == FirestoreClient.writeRPCPath })
        }

        await client.handleNetworkReachabilityChange(isReachable: false)

        let listenBaseline = await transport.openedBidiStreams.filter {
          $0.path == FirestoreClient.listenRPCPath
        }.count
        let writeBaseline = await transport.openedBidiStreams.filter {
          $0.path == FirestoreClient.writeRPCPath
        }.count

        let failedOnce = AuditLockedBox<Set<String>>([])
        await transport.setOpenBidiHook { path, _ in
          let shouldFail = failedOnce.withLock { seen -> Bool in
            if !seen.contains(path) {
              seen.insert(path)
              return true
            }
            return false
          }
          if shouldFail {
            throw TransportError.connectionClosed("transient handoff error on \(path)")
          }
        }

        await client.handleNetworkReachabilityChange(isReachable: true)
        let reopened = await AuditWait.until(timeoutSeconds: 0.6) {
          if clock.pendingSleepCount > 0 {
            clock.advance(bySeconds: 2.0)
          }
          let lCount = await transport.openedBidiStreams.filter {
            $0.path == FirestoreClient.listenRPCPath
          }.count
          let wCount = await transport.openedBidiStreams.filter {
            $0.path == FirestoreClient.writeRPCPath
          }.count
          return lCount > listenBaseline && wCount > writeBaseline
        }
        XCTAssertTrue(
          reopened,
          "handleNetworkReachabilityChange(isReachable: true) must schedule auto-reconnect for both Watch and Write when initial open fails"
        )
      }

      // (b) handleUserChange
      do {
        let clock = AuditManualClock()
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          initialUser: User(uid: "user-b"),
          transport: transport,
          clock: clock
        )
        defer { Task { await client.terminate() } }

        // Seed a pending write for User B while offline, then switch to User A and add a listener.
        try await client.disableNetwork()
        _ = try await client.write([mut])
        try await client.handleUserChange(User(uid: "user-a"))
        _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
        try await client.enableNetwork()
        _ = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.latestBidiStream(forPath: FirestoreClient.listenRPCPath) != nil
        }

        let listenBaseline = await transport.openedBidiStreams.filter {
          $0.path == FirestoreClient.listenRPCPath
        }.count
        let writeBaseline = await transport.openedBidiStreams.filter {
          $0.path == FirestoreClient.writeRPCPath
        }.count

        let failedOnce = AuditLockedBox<Set<String>>([])
        await transport.setOpenBidiHook { path, _ in
          let shouldFail = failedOnce.withLock { seen -> Bool in
            if !seen.contains(path) {
              seen.insert(path)
              return true
            }
            return false
          }
          if shouldFail {
            throw TransportError.connectionClosed("transient user-change open error on \(path)")
          }
        }

        try await client.handleUserChange(User(uid: "user-b"))
        let reopened = await AuditWait.until(timeoutSeconds: 0.6) {
          if clock.pendingSleepCount > 0 {
            clock.advance(bySeconds: 2.0)
          }
          let lCount = await transport.openedBidiStreams.filter {
            $0.path == FirestoreClient.listenRPCPath
          }.count
          let wCount = await transport.openedBidiStreams.filter {
            $0.path == FirestoreClient.writeRPCPath
          }.count
          return lCount > listenBaseline && wCount > writeBaseline
        }
        XCTAssertTrue(
          reopened,
          "handleUserChange must schedule auto-reconnect for both Watch and Write when initial open fails"
        )
      }

      // (c) enableNetwork()
      do {
        let clock = AuditManualClock()
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock
        )
        defer { Task { await client.terminate() } }

        try await client.disableNetwork()
        _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
        _ = try await client.write([mut])

        // Fail Watch open once transiently while letting Write open succeed immediately.
        let watchFailedOnce = AuditLockedBox<Bool>(false)
        await transport.setOpenBidiHook { path, _ in
          if path == FirestoreClient.listenRPCPath {
            let shouldFail = watchFailedOnce.withLock { failed -> Bool in
              if !failed {
                failed = true
                return true
              }
              return false
            }
            if shouldFail {
              throw TransportError.connectionClosed("transient Watch open failure on enableNetwork")
            }
          }
        }

        do {
          try await client.enableNetwork()
        } catch {
          XCTFail(
            "enableNetwork() with supportsAutoReconnect must not throw on transient Watch open error: \(error)"
          )
        }

        let writeStarted = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath) != nil
        }
        XCTAssertTrue(
          writeStarted,
          "enableNetwork() must still open the Write stream even if Watch open throws transiently"
        )

        let watchReopened = await AuditWait.until(timeoutSeconds: 0.6) {
          if clock.pendingSleepCount > 0 {
            clock.advance(bySeconds: 2.0)
          }
          return await transport.latestBidiStream(forPath: FirestoreClient.listenRPCPath) != nil
        }
        XCTAssertTrue(
          watchReopened,
          "enableNetwork() must schedule automatic Watch reconnect after a transient Watch open failure"
        )
      }
    }
  }

  // MARK: - P1-16: Corrupt Protobuf Stream Recovery & Serializer Value Decode Errors

  func testP1_16_corruptStreamProtobufTearsDownAndSerializerThrowsOnCorruptValue() async throws {
    try await withAuditTimeout(seconds: 2.5, description: "P1-16 corrupt protobuf handling") {
      let dbID = DatabaseID(projectID: "audit-p1-16")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // (a) Corrupt ListenResponse bytes on Watch stream must tear down and enter
      // .closed(.internal) recovery.
      do {
        let clock = AuditManualClock()
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock
        )
        defer { Task { await client.terminate() } }

        _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
        let opened = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.latestBidiStream(forPath: FirestoreClient.listenRPCPath) != nil
        }
        XCTAssertTrue(opened)
        guard let ws1 = await transport.latestBidiStream(forPath: FirestoreClient.listenRPCPath)
        else {
          XCTFail("Missing Watch stream #1")
          return
        }

        ws1.push(.message(AuditWire.corruptProtobufBytes))

        let toreDownAndRecovered = await AuditWait.until(timeoutSeconds: 0.4) {
          if clock.pendingSleepCount > 0 {
            clock.advance(bySeconds: 2.0)
          }
          let cancelled = await transport.cancelledStreamIDs.contains(ws1.id)
          let count = await transport.openedBidiStreams.filter {
            $0.path == FirestoreClient.listenRPCPath
          }.count
          return cancelled && count >= 2
        }
        XCTAssertTrue(
          toreDownAndRecovered,
          "Corrupt ListenResponse bytes must tear down Watch stream #1 and enter .closed(.internal) recovery"
        )
      }

      // (b) Corrupt WriteResponse bytes on Write stream must tear down and enter .closed(.internal)
      // recovery.
      do {
        let clock = AuditManualClock()
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock
        )
        defer { Task { await client.terminate() } }

        _ = try await client.write([Mutation.set(
          key: DocumentKey(canonical: "items/d1"),
          data: ObjectValue(stringKeyed: ["x": .integer(1)]),
          precondition: .none,
          transforms: []
        )])
        let opened = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath) != nil
        }
        XCTAssertTrue(opened)
        guard let ws1 = await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath)
        else {
          XCTFail("Missing Write stream #1")
          return
        }

        ws1.push(.message(AuditWire.corruptProtobufBytes))

        let toreDownAndRecovered = await AuditWait.until(timeoutSeconds: 0.4) {
          if clock.pendingSleepCount > 0 {
            clock.advance(bySeconds: 2.0)
          }
          let cancelled = await transport.cancelledStreamIDs.contains(ws1.id)
          let count = await transport.openedBidiStreams.filter {
            $0.path == FirestoreClient.writeRPCPath
          }.count
          return cancelled && count >= 2
        }
        XCTAssertTrue(
          toreDownAndRecovered,
          "Corrupt WriteResponse bytes must tear down Write stream #1 and enter .closed(.internal) recovery"
        )
      }

      // (c) Serializer must throw on corrupt Value inside
      // WriteResponse.write_results.transform_results
      // (FirestoreSerializer.swift:993 try? readValue) and inside RunAggregationQueryResponse.
      var badWriteResp = ProtobufWriter()
      badWriteResp.writeMessage(fieldNumber: 3) { wr in
        wr.writeBytes(fieldNumber: 2, value: AuditWire.corruptProtobufBytes)
      }
      XCTAssertThrowsError(
        try serializer.decodeWriteResponseBytes(badWriteResp.data),
        "decodeWriteResponseBytes must throw on corrupt WriteResult.transform_results Value instead of substituting nil"
      )

      var badAggResp = ProtobufWriter()
      badAggResp.writeMessage(fieldNumber: 1) { ar in
        ar.writeMessage(fieldNumber: 2) { entry in
          entry.writeString(fieldNumber: 1, value: "count")
          entry.writeBytes(fieldNumber: 2, value: AuditWire.corruptProtobufBytes)
        }
      }
      XCTAssertThrowsError(
        try serializer.decodeRunAggregationQueryResponseBytes(badAggResp.data),
        "decodeRunAggregationQueryResponseBytes must throw on a corrupt aggregate Value field"
      )
    }
  }

  // MARK: - P1-17: Datastore Auth Invalidation, Transaction Retries, Offline Pipeline & TransactionContext Guards

  func testP1_17_datastoreUnauthenticatedInvalidatesTokensAcrossAllRPCs() async throws {
    try await withAuditTimeout(
      seconds: 2.5,
      description: "P1-17 UNAUTHENTICATED token invalidation"
    ) {
      let dbID = DatabaseID(projectID: "audit-p1-17a")
      let unauthStatus = GRPCStatus(code: .unauthenticated, message: "expired token")

      enum RPCCase: String, Sendable {
        case aggregation
        case pipeline
        case transactionCommit
        case transactionLookup
      }

      for rpc in [RPCCase.aggregation, .pipeline, .transactionCommit, .transactionLookup] {
        let authProvider = AuditAuthTokenProvider(token: "tok")
        let appCheckProvider = AuditAppCheckTokenProvider(token: "app-tok")
        let transport = AuditControllableTransport()
        await transport.setServerStreamHook { _, _, _ in
          AuditControllableTransport.ControllableServerStream(events: [.closed(unauthStatus)])
        }
        await transport.setUnaryHook { _, _, _ in
          throw unauthStatus
        }

        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          authProvider: authProvider,
          appCheckProvider: appCheckProvider
        )
        defer { Task { await client.terminate() } }

        do {
          switch rpc {
          case .aggregation:
            _ = try await client.runAggregationQuery(
              Query(path: ResourcePath(["items"])),
              aggregates: [.count(alias: "c")]
            )
          case .pipeline:
            _ = try await client.executePipeline(
              StructuredPipeline(stages: [PipelineStage(name: "collection")])
            )
          case .transactionCommit:
            _ = try await client.runTransaction(maxAttempts: 1) { tx in
              try await tx.set(
                DocumentKey(canonical: "items/d1"),
                data: ObjectValue(stringKeyed: ["v": .integer(1)])
              )
              return true
            }
          case .transactionLookup:
            _ = try await client.runTransaction(maxAttempts: 1) { tx in
              _ = try await tx.lookup([DocumentKey(canonical: "items/d1")])
              return true
            }
          }
          XCTFail("Expected \(rpc.rawValue) to throw UNAUTHENTICATED")
        } catch let status as GRPCStatus {
          XCTAssertEqual(status.code, .unauthenticated)
        } catch {
          XCTFail("Unexpected error for \(rpc.rawValue): \(error)")
        }

        let authInv = await authProvider.invalidateCount
        let appCheckInv = await appCheckProvider.invalidateCount
        XCTAssertGreaterThanOrEqual(
          authInv,
          1,
          "\(rpc.rawValue) must call authProvider.invalidateToken() on UNAUTHENTICATED"
        )
        XCTAssertGreaterThanOrEqual(
          appCheckInv,
          1,
          "\(rpc.rawValue) must call appCheckProvider.invalidateToken() on UNAUTHENTICATED"
        )
      }
    }
  }

  func testP1_17_runTransactionRetriesRefreshAuthBackoffAndHonorCancellation() async throws {
    try await withAuditTimeout(seconds: 3.0, description: "P1-17 transaction retries") {
      let dbID = DatabaseID(projectID: "audit-p1-17b")

      // Subtest 1: Retrying after .aborted refreshes auth metadata and applies backoff via
      // clock.sleep.
      do {
        let clock = AuditManualClock()
        let random = AuditFixedRandomSource(values: [0.5])
        let tokenSeq = AuditLockedBox<Int>(0)
        let authProvider = AuditAuthTokenProvider { _ in
          let n = tokenSeq.withLock { c -> Int in
            c += 1
            return c
          }
          return "tx-token-\(n)"
        }
        let transport = AuditControllableTransport()
        let commitAttempts = AuditLockedBox<Int>(0)
        await transport.setUnaryHook { _, _, _ in
          let attempt = commitAttempts.withLock { c -> Int in
            c += 1
            return c
          }
          if attempt < 3 {
            throw GRPCStatus(code: .aborted, message: "contention on attempt \(attempt)")
          }
          return (Data(), GRPCMetadata(), GRPCMetadata())
        }

        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock,
          random: random,
          authProvider: authProvider
        )
        defer { Task { await client.terminate() } }

        let txTask = Task {
          try await client.runTransaction(maxAttempts: 4) { tx in
            try await tx.set(
              DocumentKey(canonical: "items/tx1"),
              data: ObjectValue(stringKeyed: ["v": .integer(1)])
            )
            return "ok"
          }
        }

        // Advance manual clock whenever runTransaction sleeps for retry backoff.
        let driver = Task {
          while !Task.isCancelled {
            if clock.pendingSleepCount > 0 {
              clock.advance(bySeconds: 3.0)
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
          }
        }
        defer { driver.cancel() }

        let result = try await txTask.value
        XCTAssertEqual(result, "ok")

        let calls = await transport.unaryCalls
        XCTAssertEqual(calls.count, 3, "Expected 3 commit attempts before succeeding")
        XCTAssertEqual(calls[0].metadata.firstValue(for: "authorization"), "Bearer tx-token-1")
        XCTAssertEqual(
          calls[1].metadata.firstValue(for: "authorization"),
          "Bearer tx-token-2",
          "Retry attempt 2 must fetch fresh auth metadata rather than reusing attempt 1's stale token"
        )
        XCTAssertEqual(
          calls[2].metadata.firstValue(for: "authorization"),
          "Bearer tx-token-3",
          "Retry attempt 3 must fetch fresh auth metadata"
        )
        XCTAssertTrue(
          clock.recordedSleepsNanos.contains(where: { $0 > 0 }),
          "runTransaction retries after .aborted must apply backoff via clock.sleep instead of looping at 0ms"
        )
      }

      // Subtest 2: Cancelling the Swift Task stops further transaction retries immediately.
      do {
        let gate = AuditAsyncGate()
        let attemptCount = AuditLockedBox<Int>(0)
        let transport = AuditControllableTransport()
        await transport.setUnaryHook { _, _, _ in
          attemptCount.withLock { $0 += 1 }
          await gate.arriveAndWait()
          throw GRPCStatus(code: .aborted, message: "conflict after cancel")
        }

        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        let txTask = Task {
          try await client.runTransaction(maxAttempts: 5) { tx in
            try await tx.set(
              DocumentKey(canonical: "items/tx-cancel"),
              data: ObjectValue(stringKeyed: ["v": .integer(1)])
            )
            return true
          }
        }

        await gate.waitForArrival()
        txTask.cancel()
        await gate.release()

        do {
          _ = try await txTask.value
          XCTFail("Cancelled transaction must throw")
        } catch {
          // Expected CancellationError or aborted error without retrying.
        }
        XCTAssertEqual(
          attemptCount.value,
          1,
          "Cancelled Task must stop retrying immediately after attempt 1 instead of running all maxAttempts"
        )
      }
    }
  }

  func testP1_17_pipelineOfflineCheckAndTransactionContextGuards() async throws {
    try await withAuditTimeout(
      seconds: 2.5,
      description: "P1-17 pipeline offline and TransactionContext guards"
    ) {
      let dbID = DatabaseID(projectID: "audit-p1-17c")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // (c) runRawServerStreamPipeline when networkEnabled == false must fail immediately with
      // .unavailable.
      do {
        let transport = AuditControllableTransport()
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        try await client.disableNetwork()
        do {
          _ = try await client.executePipeline(
            StructuredPipeline(stages: [PipelineStage(name: "collection")])
          )
          XCTFail("executePipeline must fail with .unavailable when network is disabled")
        } catch let status as GRPCStatus {
          XCTAssertEqual(status.code, .unavailable)
        } catch {
          XCTFail("Expected GRPCStatus(.unavailable) when offline, got \(error)")
        }
        let serverCalls = await transport.serverStreamCalls
        XCTAssertTrue(serverCalls.isEmpty, "Offline executePipeline must not hit transport")
      }

      // (d1) TransactionContext post-await read-after-write check during async interleaving.
      do {
        let lookupGate = AuditAsyncGate()
        let transport = AuditControllableTransport()
        let key1 = DocumentKey(canonical: "items/r1")
        let key2 = DocumentKey(canonical: "items/w2")
        await transport.setServerStreamHook { _, _, _ in
          await lookupGate.arriveAndWait()
          let foundBytes = try AuditWire.encodeBatchGetFoundResponse(
            serializer: serializer,
            key: key1,
            data: ObjectValue(stringKeyed: ["a": .integer(1)]),
            updateTime: Timestamp(seconds: 10, nanoseconds: 0),
            readTime: Timestamp(seconds: 10, nanoseconds: 0)
          )
          return AuditControllableTransport.ControllableServerStream(
            events: [.message(foundBytes), .closed(GRPCStatus(code: .ok))]
          )
        }
        await transport.setUnaryHook { _, _, _ in
          (Data(), GRPCMetadata(), GRPCMetadata())
        }

        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        let readThrewAfterInterleavedWrite = AuditLockedBox<Bool>(false)
        _ = try? await client.runTransaction(maxAttempts: 1) { tx in
          let readTask = Task {
            try await tx.lookup([key1])
          }
          await lookupGate.waitForArrival()
          // Perform a write on the TransactionContext while lookup is suspended across await.
          try await tx.set(key2, data: ObjectValue(stringKeyed: ["b": .integer(2)]))
          await lookupGate.release()
          do {
            _ = try await readTask.value
          } catch {
            readThrewAfterInterleavedWrite.set(true)
          }
          return true
        }
        XCTAssertTrue(
          readThrewAfterInterleavedWrite.value,
          "TransactionContext.lookup must re-check mutations after await and reject interleaved read-after-write"
        )
      }

      // (d2) Reusing TransactionContext after commit must throw failedPrecondition /
      // invalidArgument.
      do {
        let transport = AuditControllableTransport()
        await transport.setUnaryHook { _, _, _ in
          (Data(), GRPCMetadata(), GRPCMetadata())
        }
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        let committedTx = try await client
          .runTransaction(maxAttempts: 1) { tx -> TransactionContext in
            try await tx.set(
              DocumentKey(canonical: "items/committed"),
              data: ObjectValue(stringKeyed: ["ok": .boolean(true)])
            )
            return tx
          }

        do {
          try await committedTx.set(
            DocumentKey(canonical: "items/after-commit"),
            data: ObjectValue(stringKeyed: ["bad": .boolean(true)])
          )
          XCTFail("Calling set() on a TransactionContext after commit must throw")
        } catch {
          // Expected failedPrecondition / invalidArgument.
        }

        do {
          try await committedTx.delete(DocumentKey(canonical: "items/after-commit"))
          XCTFail("Calling delete() on a TransactionContext after commit must throw")
        } catch {
          // Expected failedPrecondition / invalidArgument.
        }

        do {
          _ = try await committedTx.lookup([DocumentKey(canonical: "items/after-commit")])
          XCTFail("Calling lookup() on a TransactionContext after commit must throw")
        } catch {
          // Expected failedPrecondition / invalidArgument.
        }
      }
    }
  }

  // MARK: - P1-18: Datastore Server-Streaming Missing Closed Status & Cancel on Decode Error

  func testP1_18_serverStreamingRPCsRequireClosedStatusAndCancelOnDecodeError() async throws {
    try await withAuditTimeout(
      seconds: 2.5,
      description: "P1-18 server-streaming RPC error handling"
    ) {
      let dbID = DatabaseID(projectID: "audit-p1-18")

      enum StreamRPC: String, Sendable {
        case aggregation
        case pipeline
        case transactionLookup
      }

      // (a) Finishing incoming without .closed(status) must throw instead of returning fabricated
      // results.
      for rpc in [StreamRPC.aggregation, .pipeline, .transactionLookup] {
        let transport = AuditControllableTransport()
        await transport.setServerStreamHook { _, _, _ in
          AuditControllableTransport.ControllableServerStream(events: [], autoFinish: true)
        }
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        do {
          switch rpc {
          case .aggregation:
            _ = try await client.runAggregationQuery(
              Query(path: ResourcePath(["items"])),
              aggregates: [.count(alias: "c")]
            )
          case .pipeline:
            _ = try await client.executePipeline(
              StructuredPipeline(stages: [PipelineStage(name: "collection")])
            )
          case .transactionLookup:
            _ = try await client.runTransaction(maxAttempts: 1) { tx in
              try await tx.lookup([DocumentKey(canonical: "items/missing-status")])
            }
          }
          XCTFail(
            "\(rpc.rawValue) must throw when server stream finishes without a .closed(status) event"
          )
        } catch {
          // Expected failure instead of fabricated empty / .noDocument response.
        }
      }

      // (b) Throwing on corrupt message decode must call stream.cancel() on the transport stream.
      for rpc in [StreamRPC.aggregation, .pipeline, .transactionLookup] {
        let cancelled = AuditLockedBox<Bool>(false)
        let transport = AuditControllableTransport()
        await transport.setServerStreamHook { _, _, _ in
          AuditControllableTransport.ControllableServerStream(
            events: [.message(AuditWire.corruptProtobufBytes)],
            autoFinish: false,
            onCancel: { cancelled.set(true) }
          )
        }
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        do {
          switch rpc {
          case .aggregation:
            _ = try await client.runAggregationQuery(
              Query(path: ResourcePath(["items"])),
              aggregates: [.count(alias: "c")]
            )
          case .pipeline:
            _ = try await client.executePipeline(
              StructuredPipeline(stages: [PipelineStage(name: "collection")])
            )
          case .transactionLookup:
            _ = try await client.runTransaction(maxAttempts: 1) { tx in
              try await tx.lookup([DocumentKey(canonical: "items/corrupt")])
            }
          }
          XCTFail("\(rpc.rawValue) must throw on corrupt protobuf payload")
        } catch {
          // Expected decode error.
        }
        XCTAssertTrue(
          cancelled.value,
          "\(rpc.rawValue) must call stream.cancel() when message decoding throws"
        )
      }
    }
  }

  // MARK: - P1-19: 60-Second Idle Teardown Timers & Graceful WriteStream Empty-Write HalfClose

  func testP1_19_watchAndWriteStreamsTeardownAfter60sIdleWithGracefulHalfClose() async throws {
    try await withAuditTimeout(seconds: 3.0, description: "P1-19 60s idle teardown and halfClose") {
      let dbID = DatabaseID(projectID: "audit-p1-19")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // (a) Watch stream closes automatically 60s after all targets are unlistened.
      do {
        let clock = AuditManualClock()
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: true,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock
        )
        defer { Task { await client.terminate() } }

        let token = try await client.listen(to: Query(path: ResourcePath(["items"])))
        let opened = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.latestBidiStream(forPath: FirestoreClient.listenRPCPath) != nil
        }
        XCTAssertTrue(opened)
        guard let ws = await transport.latestBidiStream(forPath: FirestoreClient.listenRPCPath)
        else {
          XCTFail("Missing Watch stream")
          return
        }
        ws.push(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .add,
          targetIDs: [2]
        )))
        _ = await AuditWait.until(timeoutSeconds: 0.3) {
          await client.auditOnlineState() == .online
        }

        try await client.unlisten(token: token)
        _ = await AuditWait.until(timeoutSeconds: 0.25) {
          clock.recordedSleepsNanos.contains(where: { $0 >= 55_000_000_000 })
        }

        clock.advance(bySeconds: 61.0)
        let watchClosed = await AuditWait.until(timeoutSeconds: 0.4) {
          let hasWatch = await client.auditHasWatchStream()
          let cancelled = await transport.cancelledStreamIDs.contains(ws.id)
          let halfClosed = await transport.halfClosedStreamIDs.contains(ws.id)
          return !hasWatch && (cancelled || halfClosed)
        }
        XCTAssertTrue(
          watchClosed,
          "Watch stream must close automatically after 60 seconds with no active targets"
        )
      }

      // (b) Write stream sends an empty WriteRequest(streamToken) and calls halfClose() after 60s
      // idle.
      do {
        let clock = AuditManualClock()
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: true,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock
        )
        defer { Task { await client.terminate() } }

        _ = try await client.write([Mutation.set(
          key: DocumentKey(canonical: "items/w1"),
          data: ObjectValue(stringKeyed: ["v": .integer(1)]),
          precondition: .none,
          transforms: []
        )])
        let opened = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath) != nil
        }
        XCTAssertTrue(opened)
        guard let ws = await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath)
        else {
          XCTFail("Missing Write stream")
          return
        }

        // Complete handshake, wait for batch 1 send, then ack batch 1 with token "tok-idle".
        ws.push(.message(AuditWire.encodeWriteResponse(
          serializer: serializer,
          streamToken: Data("tok-hs".utf8)
        )))
        let batchSent = await AuditWait.until(timeoutSeconds: 0.4) {
          (await transport.sentPayloadsByPath[FirestoreClient.writeRPCPath]?.count ?? 0) >= 2
        }
        XCTAssertTrue(batchSent)

        ws.push(.message(AuditWire.encodeWriteResponse(
          serializer: serializer,
          streamToken: Data("tok-idle".utf8),
          commitTime: Timestamp(seconds: 50, nanoseconds: 0),
          writeResultUpdateTimes: [Timestamp(seconds: 50, nanoseconds: 0)]
        )))
        let queueDrained = await AuditWait.until(timeoutSeconds: 0.4) {
          (try? await client.auditPendingBatchCount()) == 0
        }
        XCTAssertTrue(queueDrained)

        _ = await AuditWait.until(timeoutSeconds: 0.25) {
          clock.recordedSleepsNanos.contains(where: { $0 >= 55_000_000_000 })
        }
        clock.advance(bySeconds: 61.0)

        let writeClosedGracefully = await AuditWait.until(timeoutSeconds: 0.4) {
          let hasWrite = await client.auditHasWriteStream()
          let didHalfClose = await transport.halfClosedStreamIDs.contains(ws.id)
          return !hasWrite && didHalfClose
        }
        XCTAssertTrue(
          writeClosedGracefully,
          "Write stream must call halfClose() and close cleanly after 60 seconds idle"
        )

        let payloads = await transport.sentPayloadsByPath[FirestoreClient.writeRPCPath] ?? []
        XCTAssertGreaterThanOrEqual(
          payloads.count,
          3,
          "Graceful WriteStream teardown must send a final empty WriteRequest before halfClose()"
        )
        if let finalPayload = payloads.last {
          let decoded = try AuditWire.decodeWriteRequest(from: finalPayload)
          XCTAssertEqual(
            decoded.writeCount,
            0,
            "Final teardown WriteRequest must carry zero mutations"
          )
          XCTAssertEqual(
            decoded.streamToken,
            Data("tok-idle".utf8),
            "Final teardown empty WriteRequest must echo lastStreamToken"
          )
        }
      }
    }
  }

  // MARK: - P1-20: WatchStream Omitted .zero read_time & Non-NO_CHANGE Global Snapshots

  func testP1_20_watchStreamIgnoresZeroReadTimeAndCommitsNonNoChangeGlobalSnapshots() async throws {
    try await withAuditTimeout(seconds: 2.5,
                               description: "P1-20 Watch global snapshot boundaries") {
      let dbID = DatabaseID(projectID: "audit-p1-20")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // (a) DocumentChange followed by NO_CHANGE with omitted read_time (.zero) must NOT commit.
      do {
        let transport = MockFirestoreTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        let snapshots = AuditLockedBox<[ViewSnapshot]>([])
        let query = Query(path: ResourcePath(["items"]))
        _ = try await client.listen(to: query) { res in
          if case let .success(snap) = res {
            snapshots.withLock { $0.append(snap) }
          }
        }
        guard let ws = await transport.latestStream(forPath: FirestoreClient.listenRPCPath) else {
          XCTFail("Missing Watch stream")
          return
        }

        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .add,
          targetIDs: [2]
        )))
        let docBytes = try AuditWire.encodeListenDocumentChange(
          serializer: serializer,
          key: DocumentKey(canonical: "items/d1"),
          data: ObjectValue(stringKeyed: ["v": .integer(1)]),
          updateTime: Timestamp(seconds: 10, nanoseconds: 0),
          updatedTargets: [2]
        )
        await ws.pushAndWaitProcessed(.message(docBytes))
        // NO_CHANGE with omitted read_time (decodes as .zero).
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .noChange,
          targetIDs: [],
          resumeToken: Data([0x01]),
          readTime: nil
        )))

        XCTAssertTrue(
          snapshots.value.isEmpty,
          "NO_CHANGE with omitted (.zero) read_time must not prematurely commit a partial Watch snapshot"
        )
        let cachedBeforeRealSnap = try await client.executeQuery(query)
        XCTAssertTrue(
          cachedBeforeRealSnap.isEmpty,
          "Local cache must not contain uncommitted documents when read_time is omitted"
        )

        // Once a non-zero read_time arrives, the accumulated changes must commit cleanly.
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .noChange,
          targetIDs: [],
          resumeToken: Data([0x02]),
          readTime: Timestamp(seconds: 100, nanoseconds: 0)
        )))
        XCTAssertEqual(snapshots.value.last?.documents.count, 1)
      }

      // (b) Non-NO_CHANGE (CURRENT) global target change with targetIDs == [] and non-zero
      // read_time >= lastRemote must commit the global Watch snapshot.
      do {
        let transport = MockFirestoreTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        let snapshots = AuditLockedBox<[ViewSnapshot]>([])
        let query = Query(path: ResourcePath(["items"]))
        _ = try await client.listen(to: query) { res in
          if case let .success(snap) = res {
            snapshots.withLock { $0.append(snap) }
          }
        }
        guard let ws = await transport.latestStream(forPath: FirestoreClient.listenRPCPath) else {
          XCTFail("Missing Watch stream")
          return
        }

        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .add,
          targetIDs: [2]
        )))
        let docBytes = try AuditWire.encodeListenDocumentChange(
          serializer: serializer,
          key: DocumentKey(canonical: "items/d2"),
          data: ObjectValue(stringKeyed: ["v": .integer(2)]),
          updateTime: Timestamp(seconds: 20, nanoseconds: 0),
          updatedTargets: [2]
        )
        await ws.pushAndWaitProcessed(.message(docBytes))
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .current,
          targetIDs: [],
          resumeToken: Data([0x03]),
          readTime: Timestamp(seconds: 200, nanoseconds: 0)
        )))

        XCTAssertEqual(
          snapshots.value.count,
          1,
          "Global CURRENT TargetChange with empty targetIDs and non-zero read_time must commit the snapshot"
        )
        XCTAssertEqual(
          snapshots.value.first?.documents.first?.key,
          DocumentKey(canonical: "items/d2")
        )
        XCTAssertEqual(snapshots.value.first?.isFromCache, false)
      }
    }
  }

  // MARK: - P1-21: PipelineSupport Nameless Result Document & create_time

  func testP1_21_decodeExecutePipelineResponseHandlesNamelessDocumentAndCreateTime() throws {
    let dbID = DatabaseID(projectID: "audit-p1-21")
    let serializer = FirestoreSerializer(databaseID: dbID)
    let expectedCreateTime = Timestamp(seconds: 1_700_000_123, nanoseconds: 456_000_000)
    let expectedUpdateTime = Timestamp(seconds: 1_700_000_200, nanoseconds: 0)
    let expectedExecTime = Timestamp(seconds: 1_700_000_300, nanoseconds: 0)

    // Encode ExecutePipelineResponse with a nameless result Document (no field 1 name) plus
    // fields (field 2), create_time (field 3), and update_time (field 4).
    var w = ProtobufWriter()
    try w.writeMessage(fieldNumber: 2) { doc in
      try doc.writeMessage(fieldNumber: 2) { entry in
        entry.writeString(fieldNumber: 1, value: "total")
        try entry.writeMessage(fieldNumber: 2) { try serializer.writeValue(.integer(42), to: &$0) }
      }
      doc.writeMessage(fieldNumber: 3) { serializer.writeTimestamp(expectedCreateTime, to: &$0) }
      doc.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(expectedUpdateTime, to: &$0) }
    }
    w.writeMessage(fieldNumber: 3) { serializer.writeTimestamp(expectedExecTime, to: &$0) }

    let decoded = try serializer.decodeExecutePipelineResponseBytes(w.data)
    XCTAssertEqual(decoded.executionTime, expectedExecTime)
    XCTAssertEqual(decoded.results.count, 1)

    let first = decoded.results[0]
    XCTAssertEqual(first.data.value(for: FieldPath(["total"])), .integer(42))

    // Use Mirror so this assertion stays source-compatible across HEAD (MutableDocument) and
    // the fixed representation (PipelineResult or MutableDocument with createTime).
    let mirror = Mirror(reflecting: first)
    let createTimeChild = mirror.children.first { $0.label == "createTime" }
    XCTAssertNotNil(
      createTimeChild,
      "Decoded pipeline result must preserve field 3 (create_time) as a createTime property"
    )
    if let preserved = createTimeChild?.value as? SnapshotVersion {
      XCTAssertEqual(preserved, expectedCreateTime)
    } else {
      XCTFail(
        "Expected preserved createTime \(expectedCreateTime), got \(String(describing: createTimeChild?.value))"
      )
    }
  }

  // MARK: - P2-08: Timestamp Range Validation & Pre-1970 Local Write Time

  func testP2_08_timestampValidationAndPre1970LocalWriteTimeNormalization() async throws {
    let dbID = DatabaseID(projectID: "audit-p2-08")
    let serializer = FirestoreSerializer(databaseID: dbID)

    // (a) Out-of-range seconds and nanoseconds must throw in both ProtobufReader and
    // UnsafeProtobufReader.
    let invalidSamples: [(seconds: Int64, nanos: Int32, label: String)] = [
      (-62_135_596_801, 0, "seconds below 0001-01-01"),
      (253_402_300_800, 0, "seconds above 9999-12-31"),
      (0, -1, "negative nanoseconds"),
      (0, 1_000_000_000, "nanoseconds >= 1_000_000_000"),
    ]
    for sample in invalidSamples {
      var w = ProtobufWriter()
      w.writeInt64(fieldNumber: 1, value: sample.seconds, emitDefault: true)
      w.writeInt32(fieldNumber: 2, value: sample.nanos, emitDefault: true)
      let bytes = w.bytes

      var r = ProtobufReader(bytes)
      XCTAssertThrowsError(
        try serializer.readTimestamp(from: &r),
        "ProtobufReader readTimestamp must reject \(sample.label)"
      )

      bytes.withUnsafeBufferPointer { buf in
        var ur = UnsafeProtobufReader(buf)
        do {
          _ = try serializer.readTimestamp(from: &ur)
          XCTFail("UnsafeProtobufReader readTimestamp must reject \(sample.label)")
        } catch {
          // Expected error.
        }
      }
    }

    // Valid boundary timestamps must still decode cleanly.
    for valid in [
      (-62_135_596_800 as Int64, 0 as Int32),
      (253_402_300_799 as Int64, 999_999_999 as Int32),
    ] {
      var w = ProtobufWriter()
      w.writeInt64(fieldNumber: 1, value: valid.0, emitDefault: true)
      w.writeInt32(fieldNumber: 2, value: valid.1, emitDefault: true)
      var r = ProtobufReader(w.bytes)
      let ts = try serializer.readTimestamp(from: &r)
      XCTAssertEqual(ts, Timestamp(seconds: valid.0, nanoseconds: valid.1))
    }

    // (b) Pre-1970 local write time Date(timeIntervalSince1970: -0.5) must normalize to
    // Timestamp(seconds: -1, nanoseconds: 500_000_000), never negative nanoseconds.
    try await withAuditTimeout(seconds: 2.0, description: "P2-08 pre-1970 localWriteTime") {
      let pre1970Clock = AuditFixedDateClock(date: Date(timeIntervalSince1970: -0.5))
      let transport = MockFirestoreTransport(
        requiresWriteStreamHandshakeAck: false,
        supportsAutoReconnect: false
      )
      let client = try FirestoreClient(
        databaseID: dbID,
        persistenceMode: .memory(eagerGC: false),
        transport: transport,
        clock: pre1970Clock
      )
      defer { Task { await client.terminate() } }

      try await client.disableNetwork()
      let key1 = DocumentKey(canonical: "items/pre1970-write")
      let batchID = try await client.write([Mutation.set(
        key: key1,
        data: ObjectValue(stringKeyed: ["x": .integer(1)]),
        precondition: .none,
        transforms: [FieldTransform(fieldPath: FieldPath(["ts"]), operation: .serverTimestamp)]
      )])
      let batch = try await client.auditLookupBatch(batchID)
      XCTAssertEqual(
        batch?.localWriteTime,
        Timestamp(seconds: -1, nanoseconds: 500_000_000),
        "write() must floor pre-1970 timestamps so nanoseconds stay non-negative"
      )

      // Also verify writeAndWait uses the same normalized Timestamp conversion.
      let key2 = DocumentKey(canonical: "items/pre1970-writeAndWait")
      let waitTask = Task {
        try await client.writeAndWait([Mutation.set(
          key: key2,
          data: ObjectValue(stringKeyed: ["y": .integer(2)]),
          precondition: .none,
          transforms: [FieldTransform(fieldPath: FieldPath(["ts"]), operation: .serverTimestamp)]
        )])
      }
      let batch2Stored = await AuditWait.until(timeoutSeconds: 0.4) {
        (try? await client.auditLookupBatch(batchID + 1)) != nil
      }
      XCTAssertTrue(batch2Stored)
      let batch2 = try await client.auditLookupBatch(batchID + 1)
      XCTAssertEqual(
        batch2?.localWriteTime,
        Timestamp(seconds: -1, nanoseconds: 500_000_000),
        "writeAndWait() must floor pre-1970 timestamps so nanoseconds stay non-negative"
      )
      await client.terminate()
      _ = try? await waitTask.value
    }
  }

  // MARK: - P2-09: decodeKey & reference_value UTF-8 Boundaries & Segment Validation

  func testP2_09_decodeKeyAndReferenceValueUTF8BoundariesAndSegmentValidation() throws {
    let dbID = DatabaseID(projectID: "p")
    let serializer = FirestoreSerializer(databaseID: dbID)

    // (a) Segments starting with Unicode combining marks must round-trip without Swift grapheme
    // cluster merging with the preceding '/' delimiter.
    let combiningKey = DocumentKey(path: ResourcePath(["\u{0301}col", "\u{0301}doc"]))
    let encodedName = serializer.encodeKey(combiningKey)
    let decodedKey = try serializer.decodeKey(encodedName)
    XCTAssertEqual(
      decodedKey,
      combiningKey,
      "decodeKey must match database prefix and split on raw UTF-8 bytes rather than grapheme clusters"
    )

    let refVal = FirestoreValue.reference(
      DocumentReferenceValue(databaseID: dbID, key: combiningKey)
    )
    let refBytes = try serializer.encodeValueBytes(refVal)
    XCTAssertEqual(
      try serializer.decodeValueBytes(refBytes),
      refVal,
      "ProtobufReader reference_value decoding must preserve combining-mark leading segments"
    )
    let decodedUnsafeRef = try Array(refBytes).withUnsafeBufferPointer { buf in
      var ur = UnsafeProtobufReader(buf)
      return try serializer.readValue(from: &ur)
    }
    XCTAssertEqual(
      decodedUnsafeRef,
      refVal,
      "UnsafeProtobufReader reference_value decoding must preserve combining-mark leading segments"
    )

    // (b) Odd-segment and empty-segment document paths must throw SerializerError.
    let invalidPaths = [
      "projects/p/databases/(default)/documents/c",
      "projects/p/databases/(default)/documents/c/d/sub",
      "projects/p/databases/(default)/documents/c//d",
      "projects/p/databases/(default)/documents/",
      "projects/p/databases/(default)/documents/c/d/",
    ]
    for badPath in invalidPaths {
      XCTAssertThrowsError(
        try serializer.decodeKey(badPath),
        "decodeKey must reject invalid document path: \(badPath)"
      ) { error in
        XCTAssertTrue(
          error is SerializerError,
          "Expected SerializerError for \(badPath), got \(error)"
        )
      }

      var w = ProtobufWriter()
      w.writeString(fieldNumber: 5, value: badPath, emitDefault: true)
      XCTAssertThrowsError(
        try serializer.decodeValueBytes(w.data),
        "ProtobufReader reference_value must reject invalid path: \(badPath)"
      ) { error in
        XCTAssertTrue(
          error is SerializerError,
          "Expected SerializerError for \(badPath), got \(error)"
        )
      }

      w.bytes.withUnsafeBufferPointer { buf in
        var ur = UnsafeProtobufReader(buf)
        do {
          _ = try serializer.readValue(from: &ur)
          XCTFail("UnsafeProtobufReader reference_value must reject invalid path: \(badPath)")
        } catch {
          XCTAssertTrue(
            error is SerializerError,
            "Expected SerializerError for \(badPath), got \(error)"
          )
        }
      }
    }
  }

  // MARK: - P2-10: HandleHandshakeError Token Reset, .ok Close Backoff Reset & Empty-Target Online State

  func testP2_10_writeHandshakeErrorTokenResetOkCloseAndEmptyTargetOnlineState() async throws {
    try await withAuditTimeout(seconds: 3.0, description: "P2-10 stream close parity") {
      let dbID = DatabaseID(projectID: "audit-p2-10")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // (a) Permanent error on WriteStream BEFORE handshake completes must clear lastStreamToken.
      do {
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: true,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        try await client.auditSetLastStreamToken(Data("stale-token".utf8))
        _ = try await client.write([Mutation.set(
          key: DocumentKey(canonical: "items/hs-err"),
          data: ObjectValue(stringKeyed: ["v": .integer(1)]),
          precondition: .none,
          transforms: []
        )])
        guard let ws1 = await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath)
        else {
          XCTFail("Missing Write stream #1")
          return
        }

        ws1.push(.closed(GRPCStatus(code: .invalidArgument, message: "bad handshake stream token")))
        let reopened = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.openedBidiStreams.filter {
            $0.path == FirestoreClient.writeRPCPath
          }.count >= 2
        }
        XCTAssertTrue(reopened)

        let tokenAfterError = try await client.auditLastStreamToken()
        XCTAssertTrue(
          tokenAfterError.isEmpty,
          "Permanent pre-handshake error must clear lastStreamToken (HandleHandshakeError)"
        )
      }

      // (b1) Watch stream closing with .ok must reset backoff (not sleep 60s after
      // resourceExhausted)
      // and must not trigger OnlineStateTracker failure accounting.
      do {
        let clock = AuditManualClock()
        let random = AuditFixedRandomSource(values: [0.5])
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: true,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock,
          random: random
        )
        defer { Task { await client.terminate() } }

        _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
        let opened1 = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.latestBidiStream(forPath: FirestoreClient.listenRPCPath) != nil
        }
        XCTAssertTrue(opened1)
        guard let ws1 = await transport.latestBidiStream(forPath: FirestoreClient.listenRPCPath)
        else {
          XCTFail("Missing Watch stream #1")
          return
        }

        // First verify closing a fresh .unknown Watch stream with .ok does not flip to .offline.
        ws1.push(.closed(GRPCStatus(code: .ok)))
        let opened2 = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.openedBidiStreams.filter {
            $0.path == FirestoreClient.listenRPCPath
          }.count >= 2
        }
        XCTAssertTrue(opened2, "Expected Watch stream #2 after .ok close")
        let stateAfterOk = await client.auditOnlineState()
        XCTAssertNotEqual(
          stateAfterOk,
          .offline,
          "Closing Watch stream with .ok must not count as a Watch stream failure"
        )

        // Now force max backoff via .resourceExhausted, advance clock to open stream #3, then close
        // stream #3 with .ok; backoff must reset so stream #4 reconnects immediately without a 60s
        // sleep.
        let watchStreams2 = await transport.openedBidiStreams.filter {
          $0.path == FirestoreClient.listenRPCPath
        }
        if watchStreams2.count >= 2 {
          watchStreams2[1].push(.closed(GRPCStatus(code: .resourceExhausted, message: "quota")))
          let opened3 = await AuditWait.until(timeoutSeconds: 0.5) {
            if clock.pendingSleepCount > 0 {
              clock.advance(bySeconds: 65.0)
            }
            return await transport.openedBidiStreams.filter {
              $0.path == FirestoreClient.listenRPCPath
            }.count >= 3
          }
          XCTAssertTrue(opened3, "Expected Watch stream #3 after resourceExhausted backoff")

          let watchStreams3 = await transport.openedBidiStreams.filter {
            $0.path == FirestoreClient.listenRPCPath
          }
          if watchStreams3.count >= 3 {
            watchStreams3[2].push(.closed(GRPCStatus(code: .ok)))

            // Do NOT advance clock: an .ok close must reset backoff so stream #4 opens immediately
            // (0s delay).
            let opened4WithoutBackoff = await AuditWait.until(timeoutSeconds: 0.35) {
              await transport.openedBidiStreams.filter {
                $0.path == FirestoreClient.listenRPCPath
              }.count >= 4
            }
            XCTAssertTrue(
              opened4WithoutBackoff,
              "Watch stream closing with .ok must reset backoff instead of waiting another 60s maxDelay"
            )
          }
        }
      }

      // (b2) Write stream closing with .ok must reset backoff instead of waiting maxDelay.
      do {
        let clock = AuditManualClock()
        let random = AuditFixedRandomSource(values: [0.5])
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: true,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock,
          random: random
        )
        defer { Task { await client.terminate() } }

        _ = try await client.write([Mutation.set(
          key: DocumentKey(canonical: "items/ok-close"),
          data: ObjectValue(stringKeyed: ["v": .integer(1)]),
          precondition: .none,
          transforms: []
        )])
        let opened1 = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath) != nil
        }
        XCTAssertTrue(opened1)
        guard let ws1 = await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath)
        else {
          XCTFail("Missing Write stream #1")
          return
        }

        ws1.push(.closed(GRPCStatus(code: .resourceExhausted, message: "quota")))
        let opened2 = await AuditWait.until(timeoutSeconds: 0.5) {
          if clock.pendingSleepCount > 0 {
            clock.advance(bySeconds: 65.0)
          }
          return await transport.openedBidiStreams.filter {
            $0.path == FirestoreClient.writeRPCPath
          }.count >= 2
        }
        XCTAssertTrue(opened2, "Expected Write stream #2 after resourceExhausted backoff")

        let writeStreams2 = await transport.openedBidiStreams.filter {
          $0.path == FirestoreClient.writeRPCPath
        }
        if writeStreams2.count >= 2 {
          writeStreams2[1].push(.closed(GRPCStatus(code: .ok)))

          // Do NOT advance clock: .ok close must reset writeBackoff to 0 so stream #3 opens
          // immediately.
          let opened3WithoutBackoff = await AuditWait.until(timeoutSeconds: 0.35) {
            await transport.openedBidiStreams.filter {
              $0.path == FirestoreClient.writeRPCPath
            }.count >= 3
          }
          XCTAssertTrue(
            opened3WithoutBackoff,
            "Write stream closing with .ok must reset writeBackoff instead of sleeping maxDelay"
          )
        }
      }

      // (c) Watch closing with no active targets resets onlineStateTracker to .unknown (not stuck
      // .online).
      do {
        let transport = MockFirestoreTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
        guard let ws = await transport.latestStream(forPath: FirestoreClient.listenRPCPath) else {
          XCTFail("Missing Watch stream")
          return
        }

        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .add,
          targetIDs: [2]
        )))
        let stateOnline = await client.auditOnlineState()
        XCTAssertEqual(stateOnline, .online)

        // Remove the sole active target via server rejection, then close the Watch stream.
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .remove,
          targetIDs: [2],
          cause: GRPCStatus(code: .permissionDenied, message: "denied")
        )))
        await ws.pushAndWaitProcessed(.closed(GRPCStatus(code: .ok)))

        let finalState = await client.auditOnlineState()
        XCTAssertEqual(
          finalState,
          .unknown,
          "Watch stream closing with no active targets must reset OnlineStateTracker to .unknown"
        )
      }
    }
  }

  // MARK: - P2-11: ProtobufReader Bounds Probe, Group Mismatch & ProtobufWriter Rollback

  func testP2_11_protobufReaderBoundsProbeGroupMismatchAndWriteMessageRollback() throws {
    // (a) Bad bounds passed to ProtobufReader must not trap with SIGTRAP.
    assertCrashProbeExitsCleanly("protobuf-reader-bad-bounds")

    // (b) skip(wireType: .startGroup) must verify matching .endGroup field number.
    let serializer = FirestoreSerializer(databaseID: DatabaseID(projectID: "p"))
    var mismatchedGroup = ProtobufWriter()
    mismatchedGroup.writeTag(fieldNumber: 99, wireType: .startGroup)
    mismatchedGroup.writeTag(fieldNumber: 100, wireType: .endGroup) // Mismatched field number!
    mismatchedGroup.writeInt64(fieldNumber: 2, value: 42, emitDefault: true)

    XCTAssertThrowsError(
      try serializer.decodeValueBytes(mismatchedGroup.data),
      "ProtobufReader.skip(.startGroup) must reject a mismatched .endGroup field number"
    )
    mismatchedGroup.bytes.withUnsafeBufferPointer { buf in
      var ur = UnsafeProtobufReader(buf)
      do {
        _ = try serializer.readValue(from: &ur)
        XCTFail(
          "UnsafeProtobufReader.skip(.startGroup) must reject a mismatched .endGroup field number"
        )
      } catch {
        // Expected error.
      }
    }

    // Matching group tags must still skip cleanly.
    var matchedGroup = ProtobufWriter()
    matchedGroup.writeTag(fieldNumber: 99, wireType: .startGroup)
    matchedGroup.writeInt32(fieldNumber: 1, value: 7)
    matchedGroup.writeTag(fieldNumber: 99, wireType: .endGroup)
    matchedGroup.writeInt64(fieldNumber: 2, value: 42, emitDefault: true)
    XCTAssertEqual(try serializer.decodeValueBytes(matchedGroup.data), .integer(42))

    // (c) ProtobufWriter.writeMessage throwing midway must roll back partial bytes.
    struct InjectedWriterError: Error {}
    var writer = ProtobufWriter()
    writer.writeInt32(fieldNumber: 1, value: 123)
    let snapshotBefore = writer.bytes
    XCTAssertThrowsError(try writer.writeMessage(fieldNumber: 2) { sub in
      sub.writeString(fieldNumber: 1, value: "partial-corrupt-data")
      throw InjectedWriterError()
    })
    XCTAssertEqual(
      writer.bytes,
      snapshotBefore,
      "ProtobufWriter.writeMessage must roll back tag, length placeholder, and partial child bytes on throw"
    )
  }

  // MARK: - P2-12: QueryPurpose Preservation, ListenRequest.labels & read_time expected_count

  func testP2_12_watchPurposeLabelsAndReadTimeExpectedCount() async throws {
    let dbID = DatabaseID(projectID: "audit-p2-12")
    let serializer = FirestoreSerializer(databaseID: dbID)

    // (c) writeTarget must emit expected_count (field 12) when readTime != .zero even with empty
    // resumeToken.
    let readTime = Timestamp(seconds: 500, nanoseconds: 0)
    let targetBytes = try serializer.encodeTargetBytes(
      query: Query(path: ResourcePath(["items"])),
      targetID: 2,
      resumeToken: Data(),
      readTime: readTime,
      expectedCount: 7
    )
    var targetReader = ProtobufReader(targetBytes)
    var decodedReadTime: SnapshotVersion? = nil
    var decodedExpectedCount: Int32? = nil
    while let (fn, wt) = try targetReader.nextTag() {
      switch fn {
      case 11:
        var ts = try targetReader.readSubmessage()
        decodedReadTime = try serializer.readTimestamp(from: &ts)
      case 12:
        var ec = try targetReader.readSubmessage()
        while let (efn, ewt) = try ec.nextTag() {
          if efn == 1 { decodedExpectedCount = try ec.readInt32() }
          else { try ec.skip(wireType: ewt) }
        }
      default:
        try targetReader.skip(wireType: wt)
      }
    }
    XCTAssertEqual(decodedReadTime, readTime)
    XCTAssertEqual(
      decodedExpectedCount,
      7,
      "writeTarget must emit expected_count (field 12) when resuming from read_time with an empty resumeToken"
    )

    // (a) & (b): WatchChangeAggregator preserves QueryPurpose in RemoteEvent and
    // encodeListenAddTargetBytes
    // emits ListenRequest.labels (field 4) for existence-filter-mismatch,
    // existence-filter-mismatch-bloom,
    // and limbo-document.
    try await withAuditTimeout(seconds: 2.5, description: "P2-12 Watch QueryPurpose labels") {
      // Part 1: existence-filter-mismatch (without Bloom) and existence-filter-mismatch-bloom (with
      // Bloom).
      do {
        let transport = MockFirestoreTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
        guard let ws = await transport.latestStream(forPath: FirestoreClient.listenRPCPath) else {
          XCTFail("Missing Watch stream")
          return
        }

        // Sync target 2 with 1 document.
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .add,
          targetIDs: [2]
        )))
        let docBytes = try AuditWire.encodeListenDocumentChange(
          serializer: serializer,
          key: DocumentKey(canonical: "items/d1"),
          data: ObjectValue(stringKeyed: ["v": .integer(1)]),
          updateTime: Timestamp(seconds: 10, nanoseconds: 0),
          updatedTargets: [2]
        )
        await ws.pushAndWaitProcessed(.message(docBytes))
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .current,
          targetIDs: [2],
          resumeToken: Data([0x01])
        )))
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .noChange,
          targetIDs: [],
          resumeToken: Data([0x01]),
          readTime: Timestamp(seconds: 10, nanoseconds: 0)
        )))

        // Trigger mismatch WITHOUT Bloom filter -> goog-listen-tags = existence-filter-mismatch.
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenExistenceFilter(
          targetID: 2,
          count: 0,
          bloom: nil
        )))
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .noChange,
          targetIDs: [],
          readTime: Timestamp(seconds: 20, nanoseconds: 0)
        )))

        let sentAfterNoBloom = await transport
          .sentRequestsByPath[FirestoreClient.listenRPCPath] ?? []
        let lastReqNoBloom = try sentAfterNoBloom.last
          .map { try AuditWire.decodeListenRequest(from: $0) }
        XCTAssertEqual(
          lastReqNoBloom?.labels["goog-listen-tags"],
          "existence-filter-mismatch",
          "Re-listening after non-Bloom existence filter mismatch must emit goog-listen-tags=existence-filter-mismatch"
        )

        // Acknowledge remove + re-add and re-deliver doc so target 2 has 1 synced doc again.
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .remove,
          targetIDs: [2]
        )))
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .add,
          targetIDs: [2]
        )))
        await ws.pushAndWaitProcessed(.message(docBytes))
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .current,
          targetIDs: [2],
          resumeToken: Data([0x02])
        )))
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .noChange,
          targetIDs: [],
          resumeToken: Data([0x02]),
          readTime: Timestamp(seconds: 30, nanoseconds: 0)
        )))

        // Trigger mismatch WITH a false-positive Bloom filter -> goog-listen-tags =
        // existence-filter-mismatch-bloom.
        let allOnesBloom = try BloomFilter(bitmap: Data([0xFF]), padding: 0, hashCount: 1)
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenExistenceFilter(
          targetID: 2,
          count: 0,
          bloom: allOnesBloom
        )))
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .noChange,
          targetIDs: [],
          readTime: Timestamp(seconds: 40, nanoseconds: 0)
        )))

        let sentAfterBloom = await transport.sentRequestsByPath[FirestoreClient.listenRPCPath] ?? []
        let lastReqBloom = try sentAfterBloom.last
          .map { try AuditWire.decodeListenRequest(from: $0) }
        XCTAssertEqual(
          lastReqBloom?.labels["goog-listen-tags"],
          "existence-filter-mismatch-bloom",
          "Re-listening after failed Bloom existence filter mismatch must emit goog-listen-tags=existence-filter-mismatch-bloom"
        )
      }

      // Part 2: Limbo resolution target must emit goog-listen-tags = limbo-document.
      do {
        let transport = MockFirestoreTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        // Seed a cached document without target membership so making the query current puts it in
        // limbo.
        let limboDoc = MutableDocument(
          key: DocumentKey(canonical: "items/limbo1"),
          state: .found,
          version: Timestamp(seconds: 5, nanoseconds: 0),
          readTime: Timestamp(seconds: 5, nanoseconds: 0),
          data: ObjectValue(stringKeyed: ["v": .integer(1)])
        )
        try await client.applyRemoteDocuments(
          [limboDoc],
          snapshotVersion: Timestamp(seconds: 5, nanoseconds: 0)
        )

        _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
        guard let ws = await transport.latestStream(forPath: FirestoreClient.listenRPCPath) else {
          XCTFail("Missing Watch stream")
          return
        }

        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .add,
          targetIDs: [2]
        )))
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .current,
          targetIDs: [2]
        )))
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .noChange,
          targetIDs: [],
          readTime: Timestamp(seconds: 15, nanoseconds: 0)
        )))

        let sentRequests = await transport.sentRequestsByPath[FirestoreClient.listenRPCPath] ?? []
        let limboReq = try sentRequests.compactMap { try AuditWire.decodeListenRequest(from: $0) }
          .first { $0.addTargetID == 1 }
        XCTAssertNotNil(limboReq, "Expected limbo target (targetID = 1) ListenRequest to be sent")
        XCTAssertEqual(
          limboReq?.labels["goog-listen-tags"],
          "limbo-document",
          "Limbo target ListenRequest must emit field 4 labels[goog-listen-tags] = limbo-document"
        )
      }
    }
  }

  // MARK: - P2-13: 10s Healthy Guard, Concurrent Watch Open Coalescing & Target Removal Cleanup

  func testP2_13_healthyGuardConcurrentWatchOpenCoalescingAndTargetRemovalCleanup() async throws {
    try await withAuditTimeout(seconds: 3.0, description: "P2-13 stream lifecycle hygiene") {
      let dbID = DatabaseID(projectID: "audit-p2-13")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // (a1) UNAUTHENTICATED on a Watch stream healthy for >10s must not invalidate auth/AppCheck
      // tokens.
      do {
        let clock = AuditManualClock()
        let authProvider = AuditAuthTokenProvider(token: "healthy-auth")
        let appCheckProvider = AuditAppCheckTokenProvider(token: "healthy-appcheck")
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: true,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock,
          authProvider: authProvider,
          appCheckProvider: appCheckProvider
        )
        defer { Task { await client.terminate() } }

        _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
        let opened = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.latestBidiStream(forPath: FirestoreClient.listenRPCPath) != nil
        }
        XCTAssertTrue(opened)
        guard let ws = await transport.latestBidiStream(forPath: FirestoreClient.listenRPCPath)
        else {
          XCTFail("Missing Watch stream")
          return
        }

        ws.push(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .add,
          targetIDs: [2]
        )))
        _ = await AuditWait.until(timeoutSeconds: 0.3) {
          await client.auditOnlineState() == .online
        }

        // Advance past the 10-second healthy threshold and allow any healthy timer to fire.
        try? await Task.sleep(nanoseconds: 20_000_000)
        clock.advance(bySeconds: 11.0)
        try? await Task.sleep(nanoseconds: 30_000_000)

        ws.push(.closed(GRPCStatus(code: .unauthenticated, message: "natural 1h token expiry")))
        _ = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.openedBidiStreams.filter {
            $0.path == FirestoreClient.listenRPCPath
          }.count >= 2
        }

        let authInv = await authProvider.invalidateCount
        let appCheckInv = await appCheckProvider.invalidateCount
        XCTAssertEqual(
          authInv,
          0,
          "UNAUTHENTICATED on a Watch stream healthy for >10s must not eagerly invalidate the auth token"
        )
        XCTAssertEqual(
          appCheckInv,
          0,
          "UNAUTHENTICATED on a Watch stream healthy for >10s must not eagerly invalidate the AppCheck token"
        )
      }

      // (a2) UNAUTHENTICATED on a Write stream healthy for >10s must not invalidate auth/AppCheck
      // tokens.
      do {
        let clock = AuditManualClock()
        let authProvider = AuditAuthTokenProvider(token: "healthy-auth")
        let appCheckProvider = AuditAppCheckTokenProvider(token: "healthy-appcheck")
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: true,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock,
          authProvider: authProvider,
          appCheckProvider: appCheckProvider
        )
        defer { Task { await client.terminate() } }

        _ = try await client.write([Mutation.set(
          key: DocumentKey(canonical: "items/w1"),
          data: ObjectValue(stringKeyed: ["v": .integer(1)]),
          precondition: .none,
          transforms: []
        )])
        let opened = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath) != nil
        }
        XCTAssertTrue(opened)
        guard let ws = await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath)
        else {
          XCTFail("Missing Write stream")
          return
        }

        ws.push(.message(AuditWire.encodeWriteResponse(
          serializer: serializer,
          streamToken: Data("tok-healthy".utf8)
        )))
        _ = await AuditWait.until(timeoutSeconds: 0.4) {
          (await transport.sentPayloadsByPath[FirestoreClient.writeRPCPath]?.count ?? 0) >= 2
        }

        try? await Task.sleep(nanoseconds: 20_000_000)
        clock.advance(bySeconds: 11.0)
        try? await Task.sleep(nanoseconds: 30_000_000)

        ws.push(.closed(GRPCStatus(code: .unauthenticated, message: "natural 1h token expiry")))
        _ = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.openedBidiStreams.filter {
            $0.path == FirestoreClient.writeRPCPath
          }.count >= 2
        }

        let authInv = await authProvider.invalidateCount
        let appCheckInv = await appCheckProvider.invalidateCount
        XCTAssertEqual(
          authInv,
          0,
          "UNAUTHENTICATED on a Write stream healthy for >10s must not eagerly invalidate the auth token"
        )
        XCTAssertEqual(
          appCheckInv,
          0,
          "UNAUTHENTICATED on a Write stream healthy for >10s must not eagerly invalidate the AppCheck token"
        )
      }

      // (b) Concurrent Watch open calls must coalesce into 1 openBidiStream call.
      do {
        let openGate = AuditAsyncGate()
        let openCount = AuditLockedBox<Int>(0)
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        await transport.setOpenBidiHook { path, _ in
          guard path == FirestoreClient.listenRPCPath else { return }
          let count = openCount.withLock { c -> Int in
            c += 1
            return c
          }
          if count == 1 {
            await openGate.arriveAndWait()
          }
        }
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        let t1 = Task { try await client.listen(to: Query(path: ResourcePath(["c1"]))) }
        await openGate.waitForArrival()
        let t2 = Task { try await client.listen(to: Query(path: ResourcePath(["c2"]))) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        await openGate.release()

        _ = try await t1.value
        _ = try await t2.value

        let openedStreams = await transport.openedBidiStreams.filter {
          $0.path == FirestoreClient.listenRPCPath
        }
        XCTAssertEqual(
          openCount.value,
          1,
          "Concurrent Watch opens must coalesce into a single openBidiStream call"
        )
        XCTAssertEqual(openedStreams.count, 1)
        let sentCount = await transport.sentPayloadsByPath[FirestoreClient.listenRPCPath]?
          .count ?? 0
        XCTAssertEqual(
          sentCount,
          2,
          "Both targets must be sent on the single coalesced Watch stream"
        )
      }

      // (c) handleWatchTargetRemovalError must clean sentWatchTargetReadTimes, eager-GC target
      // data,
      // and reset onlineStateTracker when the last target is rejected.
      do {
        let transport = MockFirestoreTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: true),
          transport: transport
        )
        defer { Task { await client.terminate() } }

        let query = Query(path: ResourcePath(["secret"]))
        let seededTD = TargetData(
          target: query.toTarget(),
          targetID: 2,
          sequenceNumber: 1,
          snapshotVersion: Timestamp(seconds: 50, nanoseconds: 0),
          resumeToken: Data()
        )
        try await client.auditSeedTargetData(seededTD)

        let errorReceived = AuditLockedBox<GRPCStatus?>(nil)
        _ = try await client.listen(to: query) { res in
          if case let .failure(err) = res {
            errorReceived.set(err)
          }
        }
        let readTimesBefore = await client.auditSentWatchTargetReadTimes()
        XCTAssertEqual(readTimesBefore[2], Timestamp(seconds: 50, nanoseconds: 0))

        guard let ws = await transport.latestStream(forPath: FirestoreClient.listenRPCPath) else {
          XCTFail("Missing Watch stream")
          return
        }
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .add,
          targetIDs: [2]
        )))
        await ws.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
          serializer: serializer,
          type: .remove,
          targetIDs: [2],
          cause: GRPCStatus(code: .permissionDenied, message: "missing permissions")
        )))

        XCTAssertEqual(errorReceived.value?.code, .permissionDenied)
        let readTimesAfter = await client.auditSentWatchTargetReadTimes()
        XCTAssertNil(
          readTimesAfter[2],
          "handleWatchTargetRemovalError must remove the rejected target from sentWatchTargetReadTimes"
        )
        let stillInTargetCache = try await client.auditTargetCacheContains(target: query.toTarget())
        XCTAssertFalse(
          stillInTargetCache,
          "handleWatchTargetRemovalError must release target data from eager-GC targetCache"
        )
        let onlineStateAfterReject = await client.auditOnlineState()
        XCTAssertEqual(
          onlineStateAfterReject,
          .unknown,
          "handleWatchTargetRemovalError must reset OnlineStateTracker to .unknown when the last active target is rejected"
        )
      }
    }
  }

  // MARK: - P2-14: Serializer Parity Edge Cases

  func testP2_14_serializerLimitProbeBatchGetReadTimeSingleFilterMapAndVector() async throws {
    let dbID = DatabaseID(projectID: "audit-p2-14")
    let serializer = FirestoreSerializer(databaseID: dbID)

    // (a) Query with limit > Int32.max must throw SerializerError instead of trapping.
    assertCrashProbeExitsCleanly("query-limit-int32-overflow")

    // (b) decodeBatchGetDocumentsResponseBytes must preserve field 4 (read_time) for both found and
    // missing docs.
    try await withAuditTimeout(seconds: 2.0, description: "P2-14 BatchGetDocuments read_time") {
      let foundKey = DocumentKey(canonical: "items/found1")
      let missingKey = DocumentKey(canonical: "items/missing1")
      let updateTime = Timestamp(seconds: 10, nanoseconds: 0)
      let responseReadTime = Timestamp(seconds: 99, nanoseconds: 500_000)

      let foundPayload = try AuditWire.encodeBatchGetFoundResponse(
        serializer: serializer,
        key: foundKey,
        data: ObjectValue(stringKeyed: ["x": .integer(1)]),
        updateTime: updateTime,
        readTime: responseReadTime
      )
      let missingPayload = AuditWire.encodeBatchGetMissingResponse(
        serializer: serializer,
        key: missingKey,
        readTime: responseReadTime
      )

      let transport = AuditControllableTransport()
      await transport.setUnaryHook { _, _, _ in
        (Data(), GRPCMetadata(), GRPCMetadata())
      }
      await transport.setServerStreamHook { _, _, _ in
        AuditControllableTransport.ControllableServerStream(
          events: [
            .message(foundPayload),
            .message(missingPayload),
            .closed(GRPCStatus(code: .ok)),
          ]
        )
      }
      let client = try FirestoreClient(
        databaseID: dbID,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      defer { Task { await client.terminate() } }

      let docs = try await client.runTransaction(maxAttempts: 1) { tx in
        try await tx.lookup([foundKey, missingKey])
      }
      XCTAssertEqual(docs.count, 2)
      XCTAssertEqual(docs[0].version, updateTime)
      XCTAssertEqual(
        docs[0].readTime,
        responseReadTime,
        "Found BatchGetDocuments response must preserve field 4 read_time instead of using update_time"
      )
      XCTAssertEqual(docs[1].state, .noDocument)
      XCTAssertEqual(
        docs[1].version,
        responseReadTime,
        "Missing BatchGetDocuments response must preserve field 4 read_time instead of .zero"
      )
    }

    // (c) Single-child .and([f]) and .or([f]) must unwrap to a single fieldFilter (tag 2), not
    // compositeFilter (tag 1).
    let leaf = Filter.field(FieldPath(["status"]), .equal, .string("open"))
    for composite in [Filter.and([leaf]), Filter.or([leaf])] {
      let targetBytes = try serializer.encodeTargetBytes(
        query: Query(path: ResourcePath(["items"]), filters: [composite]),
        targetID: 2
      )
      var tr = ProtobufReader(targetBytes)
      var whereTagFieldNumber: Int? = nil
      while let (fn, wt) = try tr.nextTag() {
        if fn == 2 {
          var qt = try tr.readSubmessage()
          while let (qfn, qwt) = try qt.nextTag() {
            if qfn == 2 {
              var sq = try qt.readSubmessage()
              while let (sfn, swt) = try sq.nextTag() {
                if sfn == 3 {
                  var fw = try sq.readSubmessage()
                  if let (ffn, _) = try fw.nextTag() {
                    whereTagFieldNumber = ffn
                  }
                } else {
                  try sq.skip(wireType: swt)
                }
              }
            } else {
              try qt.skip(wireType: qwt)
            }
          }
        } else {
          try tr.skip(wireType: wt)
        }
      }
      XCTAssertEqual(
        whereTagFieldNumber,
        2,
        "Single-child composite filter \(composite) must unwrap to fieldFilter (2) rather than compositeFilter (1)"
      )
    }

    // (d) readMapEntry with omitted value field must throw SerializerError instead of substituting
    // .null.
    var omittedMapVal = ProtobufWriter()
    omittedMapVal.writeMessage(fieldNumber: 6) { mapW in
      mapW.writeMessage(fieldNumber: 1) { entry in
        entry.writeString(fieldNumber: 1, value: "missing_val_key")
        // Field 2 (value) intentionally omitted.
      }
    }
    XCTAssertThrowsError(
      try serializer.decodeValueBytes(omittedMapVal.data),
      "ProtobufReader readMapEntry must throw SerializerError when value is omitted"
    )
    omittedMapVal.bytes.withUnsafeBufferPointer { buf in
      var ur = UnsafeProtobufReader(buf)
      do {
        _ = try serializer.readValue(from: &ur)
        XCTFail(
          "UnsafeProtobufReader readMapEntry must throw SerializerError when value is omitted"
        )
      } catch {
        // Expected error.
      }
    }

    // (e) __vector__ map containing a non-numeric element must throw or remain a plain .map rather
    // than silently dropping the non-numeric element into a shorter .vector.
    let malformedVectorMap = FirestoreValue.map([
      RawUTF8Key("__type__"): .string("__vector__"),
      RawUTF8Key("value"): .array([.double(1.0), .string("not-a-number"), .double(2.0)]),
    ])
    let malformedVectorBytes = try serializer.encodeValueBytes(malformedVectorMap)

    do {
      let decoded = try serializer.decodeValueBytes(malformedVectorBytes)
      if case .vector = decoded {
        XCTFail(
          "ProtobufReader must not silently drop non-numeric elements and return .vector: got \(decoded)"
        )
      }
      XCTAssertEqual(
        decoded,
        malformedVectorMap,
        "If not throwing, malformed __vector__ map must stay intact as a plain .map"
      )
    } catch {
      // Throwing a decode error is also valid.
    }

    Array(malformedVectorBytes).withUnsafeBufferPointer { buf in
      var ur = UnsafeProtobufReader(buf)
      do {
        let decoded = try serializer.readValue(from: &ur)
        if case .vector = decoded {
          XCTFail(
            "UnsafeProtobufReader must not silently drop non-numeric elements and return .vector: got \(decoded)"
          )
        }
        XCTAssertEqual(
          decoded,
          malformedVectorMap,
          "If not throwing, malformed __vector__ map must stay intact as a plain .map"
        )
      } catch {
        // Throwing a decode error is also valid.
      }
    }
  }

  // MARK: - P3-08: Reconnect Clock Injection & ExponentialBackoff Parity

  func testP3_08_reconnectUsesInjectedClockAndExponentialBackoffParity() async throws {
    // (b1) ExponentialBackoff allows positive jitter above currentBase even at maxDelay
    // (random = 1.0 -> 1.5 * base = 90.0s, not prematurely clamped to 60.0s).
    var backoff = ExponentialBackoff(
      initialDelay: 1.0,
      backoffFactor: 1.5,
      maxDelay: 60.0,
      jitterFactor: 0.5
    )
    backoff.resetToMax()
    let maxJitterDelay = backoff.nextDelay(random: AuditFixedRandomSource(values: [1.0]))
    XCTAssertEqual(
      maxJitterDelay,
      90.0,
      accuracy: 0.001,
      "At maxDelay (60s) with random=1.0, positive jitter must produce 1.5 * base = 90s rather than clamping back to 60s"
    )

    // (b2) ExponentialBackoff.init validates/normalizes out-of-range bounds.
    let invalidInit = ExponentialBackoff(
      initialDelay: 10.0,
      backoffFactor: 0.5,
      maxDelay: 2.0,
      jitterFactor: -0.5
    )
    XCTAssertGreaterThanOrEqual(
      invalidInit.backoffFactor,
      1.0,
      "ExponentialBackoff must enforce backoffFactor >= 1.0"
    )
    XCTAssertLessThanOrEqual(
      invalidInit.initialDelay,
      invalidInit.maxDelay,
      "ExponentialBackoff must enforce initialDelay <= maxDelay"
    )
    XCTAssertGreaterThanOrEqual(
      invalidInit.jitterFactor,
      0.0,
      "ExponentialBackoff must enforce jitterFactor >= 0.0"
    )

    try await withAuditTimeout(
      seconds: 3.0,
      description: "P3-08 injected clock reconnect & elapsed time"
    ) {
      let dbID = DatabaseID(projectID: "audit-p3-08")

      // (a1) WatchStream reconnect backoff uses injected clock.sleep(nanoseconds:).
      do {
        let clock = AuditManualClock()
        let random = AuditFixedRandomSource(values: [0.5])
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock,
          random: random
        )
        defer { Task { await client.terminate() } }

        _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
        let opened = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.latestBidiStream(forPath: FirestoreClient.listenRPCPath) != nil
        }
        XCTAssertTrue(opened)
        guard let ws1 = await transport.latestBidiStream(forPath: FirestoreClient.listenRPCPath)
        else {
          XCTFail("Missing Watch stream #1")
          return
        }

        // .resourceExhausted sets watchBackoff to 60s; WatchStream must sleep via clock.sleep.
        ws1.push(.closed(GRPCStatus(code: .resourceExhausted, message: "throttle")))
        let recordedMaxSleep = await AuditWait.until(timeoutSeconds: 0.35) {
          clock.recordedSleepsNanos.contains(where: { $0 >= 30_000_000_000 })
        }
        XCTAssertTrue(
          recordedMaxSleep,
          "WatchStream reconnect backoff must use injected clock.sleep instead of hardcoded Task.sleep"
        )

        clock.advance(bySeconds: 61.0)
        let reopened = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.openedBidiStreams.filter {
            $0.path == FirestoreClient.listenRPCPath
          }.count >= 2
        }
        XCTAssertTrue(reopened, "Advancing manual clock past 60s must wake WatchStream reconnect")
      }

      // (a2) WriteStream reconnect backoff uses injected clock.sleep(nanoseconds:).
      do {
        let clock = AuditManualClock()
        let random = AuditFixedRandomSource(values: [0.5])
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock,
          random: random
        )
        defer { Task { await client.terminate() } }

        _ = try await client.write([Mutation.set(
          key: DocumentKey(canonical: "items/w1"),
          data: ObjectValue(stringKeyed: ["v": .integer(1)]),
          precondition: .none,
          transforms: []
        )])
        let opened = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath) != nil
        }
        XCTAssertTrue(opened)
        guard let ws1 = await transport.latestBidiStream(forPath: FirestoreClient.writeRPCPath)
        else {
          XCTFail("Missing Write stream #1")
          return
        }

        ws1.push(.closed(GRPCStatus(code: .resourceExhausted, message: "throttle")))
        let recordedMaxSleep = await AuditWait.until(timeoutSeconds: 0.35) {
          clock.recordedSleepsNanos.contains(where: { $0 >= 30_000_000_000 })
        }
        XCTAssertTrue(
          recordedMaxSleep,
          "WriteStream reconnect backoff must use injected clock.sleep instead of hardcoded Task.sleep"
        )

        clock.advance(bySeconds: 61.0)
        let reopened = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.openedBidiStreams.filter {
            $0.path == FirestoreClient.writeRPCPath
          }.count >= 2
        }
        XCTAssertTrue(reopened, "Advancing manual clock past 60s must wake WriteStream reconnect")
      }

      // (b3) Elapsed time since lastAttemptTime is subtracted from the subsequent backoff sleep.
      do {
        let clock = AuditManualClock()
        let random = AuditFixedRandomSource(values: [0.5])
        let transport = AuditControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock,
          random: random
        )
        defer { Task { await client.terminate() } }

        _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
        _ = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.openedBidiStreams.filter { $0.path == FirestoreClient.listenRPCPath }
            .count == 1
        }
        let streams1 = await transport.openedBidiStreams
          .filter { $0.path == FirestoreClient.listenRPCPath }
        guard let ws1 = streams1.first else {
          XCTFail("Expected Watch stream #1")
          return
        }
        // Failure 1 at t=0: nextDelay = 0s, currentBase becomes 1.0s, opens stream #2 immediately.
        ws1.push(.closed(GRPCStatus(code: .unavailable)))
        let opened2 = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.openedBidiStreams.filter { $0.path == FirestoreClient.listenRPCPath }
            .count == 2
        }
        XCTAssertTrue(opened2)

        // Failure 2 at t=0: nextDelay = 1.0s, currentBase becomes 1.5s.
        let sleepsBefore2 = clock.recordedSleepsNanos.count
        let streams2 = await transport.openedBidiStreams
          .filter { $0.path == FirestoreClient.listenRPCPath }
        guard streams2.count >= 2 else { return }
        let ws2 = streams2[1]
        ws2.push(.closed(GRPCStatus(code: .unavailable)))
        _ = await AuditWait.until(timeoutSeconds: 0.3) {
          clock.recordedSleepsNanos.dropFirst(sleepsBefore2).contains(where: {
            $0 >= 900_000_000 && $0 <= 1_100_000_000
          })
        }
        clock.advance(bySeconds: 1.0)
        let opened3 = await AuditWait.until(timeoutSeconds: 0.4) {
          await transport.openedBidiStreams.filter { $0.path == FirestoreClient.listenRPCPath }
            .count == 3
        }
        XCTAssertTrue(opened3, "Expected Watch stream #3 to open at t=1.0s")

        // Let stream #3 remain open without messages for 1.0s before failing at t=2.0s.
        // Desired delay is 1.5s, elapsed time since lastAttemptTime is 1.0s, so remaining delay
        // must be ~0.5s.
        clock.advance(bySeconds: 1.0)
        let sleepsBefore3 = clock.recordedSleepsNanos.count
        let streams3 = await transport.openedBidiStreams
          .filter { $0.path == FirestoreClient.listenRPCPath }
        guard streams3.count >= 3 else { return }
        let ws3 = streams3[2]
        ws3.push(.closed(GRPCStatus(code: .unavailable)))
        let gotThirdSleep = await AuditWait.until(timeoutSeconds: 0.35) {
          clock.recordedSleepsNanos.dropFirst(sleepsBefore3).contains(where: {
            $0 > 0 && $0 < 5_000_000_000
          })
        }
        XCTAssertTrue(gotThirdSleep, "Expected third reconnect sleep to be recorded via clock")
        let newSleeps = Array(clock.recordedSleepsNanos.dropFirst(sleepsBefore3)).filter {
          $0 > 0 && $0 < 5_000_000_000
        }
        XCTAssertFalse(newSleeps.isEmpty)
        if let thirdDelayNanos = newSleeps.first {
          XCTAssertLessThanOrEqual(
            thirdDelayNanos,
            650_000_000,
            "Backoff must subtract elapsed 1.0s since lastAttemptTime from 1.5s base (~500ms), got \(thirdDelayNanos)ns"
          )
        }
      }
    }
  }

  // MARK: - P3-11: Server Value Validation, Concurrent Metadata Fetch & Write Callback Ordering

  func testP3_11_serverValueValidationConcurrentMetadataFetchAndWriteCallbackOrder() async throws {
    let dbID = DatabaseID(projectID: "audit-p3-11")
    let serializer = FirestoreSerializer(databaseID: dbID)

    // (a) FirestoreSerializer.readFieldTransform must reject set_to_server_value != 1 (e.g., 0 or
    // 99).
    for invalidServerValue in [Int32(0), Int32(99)] {
      var w = ProtobufWriter()
      try w.writeMessage(fieldNumber: 1) { doc in
        try serializer.writeDocument(
          key: DocumentKey(canonical: "items/d1"),
          data: ObjectValue(),
          to: &doc
        )
      }
      w.writeMessage(fieldNumber: 7) { ft in
        ft.writeString(fieldNumber: 1, value: "ts")
        ft.writeEnum(fieldNumber: 2, rawValue: invalidServerValue, emitDefault: true)
      }
      XCTAssertThrowsError(
        try serializer.decodeMutationBytes(w.data),
        "readFieldTransform must reject invalid set_to_server_value rawValue \(invalidServerValue)"
      ) { error in
        XCTAssertTrue(error is SerializerError, "Expected SerializerError, got \(error)")
      }
    }

    // Valid REQUEST_TIME == 1 must still decode cleanly.
    var validWrite = ProtobufWriter()
    try validWrite.writeMessage(fieldNumber: 1) { doc in
      try serializer.writeDocument(
        key: DocumentKey(canonical: "items/d1"),
        data: ObjectValue(),
        to: &doc
      )
    }
    validWrite.writeMessage(fieldNumber: 7) { ft in
      ft.writeString(fieldNumber: 1, value: "ts")
      ft.writeEnum(fieldNumber: 2, rawValue: 1, emitDefault: true)
    }
    let decodedValid = try serializer.decodeMutationBytes(validWrite.data)
    if case let .set(_, _, _, transforms) = decodedValid {
      XCTAssertEqual(
        transforms,
        [FieldTransform(fieldPath: FieldPath(["ts"]), operation: .serverTimestamp)]
      )
    } else {
      XCTFail("Expected .set mutation with serverTimestamp transform")
    }

    // (b) RemoteStore.fetchCurrentMetadata fetches Auth and AppCheck concurrently (< 250ms for two
    // 150ms providers).
    try await withAuditTimeout(seconds: 2.0, description: "P3-11 concurrent metadata fetch") {
      let authProvider = AuditAuthTokenProvider { _ in
        try await Task.sleep(nanoseconds: 150_000_000)
        return "concurrent-auth"
      }
      let appCheckProvider = AuditAppCheckTokenProvider { _ in
        try await Task.sleep(nanoseconds: 150_000_000)
        return "concurrent-appcheck"
      }
      let transport = AuditControllableTransport()
      let client = try FirestoreClient(
        databaseID: dbID,
        persistenceMode: .memory(eagerGC: false),
        transport: transport,
        authProvider: authProvider,
        appCheckProvider: appCheckProvider
      )
      defer { Task { await client.terminate() } }

      let start = CFAbsoluteTimeGetCurrent()
      let md = try await client.auditFetchCurrentMetadata()
      let elapsed = CFAbsoluteTimeGetCurrent() - start

      XCTAssertEqual(md?.firstValue(for: "authorization"), "Bearer concurrent-auth")
      XCTAssertEqual(md?.firstValue(for: "x-firebase-appcheck"), "concurrent-appcheck")
      XCTAssertLessThan(
        elapsed,
        0.25,
        "fetchCurrentMetadata must fetch Auth and AppCheck tokens concurrently (< 250ms), took \(Int(elapsed * 1000))ms"
      )
    }

    // (c) User write completion callbacks must fire before emitLocalDocChanges snapshot callbacks
    // on both write acknowledgement and write rejection (matching sync_engine.cc:407-436).
    try await withAuditTimeout(seconds: 2.0, description: "P3-11 write callback ordering") {
      let transport = MockFirestoreTransport(
        requiresWriteStreamHandshakeAck: false,
        supportsAutoReconnect: false
      )
      let client = try FirestoreClient(
        databaseID: dbID,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      defer { Task { await client.terminate() } }

      let eventLog = AuditLockedBox<[String]>([])
      let recordSnapshots = AuditLockedBox<Bool>(false)
      _ = try await client.listen(
        to: Query(path: ResourcePath(["items"])),
        includeMetadataChanges: true
      ) { res in
        if recordSnapshots.value, case let .success(snap) = res {
          eventLog
            .withLock {
              $0.append("snapshot(pending=\(snap.hasPendingWrites),count=\(snap.documents.count))")
            }
        }
      }

      guard let watchStream = await transport.latestStream(forPath: FirestoreClient.listenRPCPath)
      else {
        XCTFail("Missing Watch stream")
        return
      }
      await watchStream.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
        serializer: serializer,
        type: .add,
        targetIDs: [2]
      )))
      await watchStream.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
        serializer: serializer,
        type: .current,
        targetIDs: [2]
      )))
      await watchStream.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
        serializer: serializer,
        type: .noChange,
        targetIDs: [],
        readTime: Timestamp(seconds: 10, nanoseconds: 0)
      )))

      // Subcase 1: Write acknowledgement ordering.
      let key1 = DocumentKey(canonical: "items/order-ack")
      let docData1 = ObjectValue(stringKeyed: ["v": .integer(1)])
      _ = try await client.write([Mutation.set(
        key: key1,
        data: docData1,
        precondition: .none,
        transforms: []
      )]) { _ in
        eventLog.withLock { $0.append("writeCompletion") }
      }
      try await client.registerPendingWritesWaiter { _ in
        eventLog.withLock { $0.append("pendingWritesWaiter") }
      }

      // Deliver Watch update at commit version 20s first so acknowledging batch 1 clears
      // hasPendingWrites and immediately emits a metadata snapshot via emitLocalDocChanges.
      let watchDoc1 = try AuditWire.encodeListenDocumentChange(
        serializer: serializer,
        key: key1,
        data: docData1,
        updateTime: Timestamp(seconds: 20, nanoseconds: 0),
        updatedTargets: [2]
      )
      await watchStream.pushAndWaitProcessed(.message(watchDoc1))
      await watchStream.pushAndWaitProcessed(.message(AuditWire.encodeListenTargetChange(
        serializer: serializer,
        type: .noChange,
        targetIDs: [],
        readTime: Timestamp(seconds: 20, nanoseconds: 0)
      )))

      eventLog.set([])
      recordSnapshots.set(true)

      guard let writeStream = await transport.latestStream(forPath: FirestoreClient.writeRPCPath)
      else {
        XCTFail("Missing Write stream")
        return
      }
      await writeStream.pushAndWaitProcessed(.message(AuditWire.encodeWriteResponse(
        serializer: serializer,
        streamToken: Data("tok-order".utf8),
        commitTime: Timestamp(seconds: 20, nanoseconds: 0),
        writeResultUpdateTimes: [Timestamp(seconds: 20, nanoseconds: 0)]
      )))

      let ackEvents = eventLog.value
      let completionIdx = ackEvents.firstIndex(of: "writeCompletion")
      let snapshotIdx = ackEvents.firstIndex(where: { $0.hasPrefix("snapshot(") })
      XCTAssertNotNil(completionIdx, "Expected writeCompletion callback on ack, log=\(ackEvents)")
      XCTAssertNotNil(snapshotIdx, "Expected snapshot callback on ack, log=\(ackEvents)")
      if let cIdx = completionIdx, let sIdx = snapshotIdx {
        XCTAssertLessThan(
          cIdx,
          sIdx,
          "Write completion callback must fire before emitLocalDocChanges snapshot callback, log=\(ackEvents)"
        )
      }

      // Subcase 2: Write rejection ordering.
      recordSnapshots.set(false)
      let key2 = DocumentKey(canonical: "items/order-reject")
      _ = try await client.write([Mutation.set(
        key: key2,
        data: ObjectValue(stringKeyed: ["v": .integer(2)]),
        precondition: .none,
        transforms: []
      )]) { _ in
        eventLog.withLock { $0.append("rejectCompletion") }
      }

      eventLog.set([])
      recordSnapshots.set(true)
      await writeStream.pushAndWaitProcessed(.closed(GRPCStatus(
        code: .permissionDenied,
        message: "denied"
      )))

      let rejectEvents = eventLog.value
      let rejectCompIdx = rejectEvents.firstIndex(of: "rejectCompletion")
      let rejectSnapIdx = rejectEvents.firstIndex(where: { $0.hasPrefix("snapshot(") })
      XCTAssertNotNil(
        rejectCompIdx,
        "Expected rejectCompletion callback on rejection, log=\(rejectEvents)"
      )
      XCTAssertNotNil(rejectSnapIdx, "Expected snapshot callback on rejection, log=\(rejectEvents)")
      if let cIdx = rejectCompIdx, let sIdx = rejectSnapIdx {
        XCTAssertLessThan(
          cIdx,
          sIdx,
          "Write rejection callback must fire before emitLocalDocChanges snapshot callback, log=\(rejectEvents)"
        )
      }
    }
  }
}
