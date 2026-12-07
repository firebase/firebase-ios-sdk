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
@testable import FirestoreTransport
import Foundation
import XCTest

// MARK: - Actor-Isolated Inspection Helpers (Swift 6 Safe)

private extension FirestoreClient {
  func p2OnlineState() -> OnlineState {
    onlineStateTracker.state
  }

  func p2HasOnlineStateTimer() -> Bool {
    onlineStateTracker.hasOnlineStateTimer
  }

  func p2HasWatchStream() -> Bool {
    watchStream != nil
  }

  func p2HasWriteStream() -> Bool {
    writeStream != nil
  }

  func p2HasWatchReconnectTask() -> Bool {
    watchReconnectTask != nil
  }

  func p2HasWriteReconnectTask() -> Bool {
    writeReconnectTask != nil
  }

  func p2WatchBackoffBase() -> TimeInterval {
    watchBackoff.currentBase
  }

  func p2WriteBackoffBase() -> TimeInterval {
    writeBackoff.currentBase
  }

  func p2InFlightBatchIDs() -> [Int32] {
    inFlightBatchIDs
  }

  func p2ActiveTargetIDs() -> Set<Int32> {
    Set(activeTargetDataByID.keys)
  }

  func p2HasUserWriteWaiters() -> Bool {
    !remoteState.userWriteWaiters.isEmpty
  }

  func p2LastStreamToken() throws -> Data {
    try localStore.mutationQueue.lastStreamToken()
  }

  func p2PendingBatchCount() throws -> Int {
    try localStore.mutationQueue.allMutationBatches().count
  }

  func p2LookupBatch(_ batchID: Int32) throws -> MutationBatch? {
    try localStore.mutationQueue.lookupMutationBatch(batchID)
  }
}

// MARK: - Deterministic Synchronization & Clock Test Doubles

private final class Pass2LockedBox<Value>: @unchecked Sendable {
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

/// Synchronous-release, task-cancellation-safe async barrier for deterministic reentrancy tests.
private final class Pass2Gate: @unchecked Sendable {
  private let lock = NSLock()
  private var arrived = false
  private var released = false
  private var nextID: UInt64 = 1
  private var arrivalWaiters: [UInt64: CheckedContinuation<Void, Never>] = [:]
  private var releaseWaiters: [UInt64: CheckedContinuation<Void, Never>] = [:]

  func arriveAndWait() async {
    let arrivals: [CheckedContinuation<Void, Never>] = lock.withLock {
      arrived = true
      let list = Array(arrivalWaiters.values)
      arrivalWaiters.removeAll()
      return list
    }
    for waiter in arrivals {
      waiter.resume()
    }
    let alreadyReleased: Bool = lock.withLock { released }
    if alreadyReleased || Task.isCancelled { return }
    let id: UInt64 = lock.withLock {
      let current = nextID
      nextID &+= 1
      return current
    }
    await withTaskCancellationHandler {
      await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        let resumeImmediately: Bool = lock.withLock {
          if released || Task.isCancelled {
            return true
          }
          releaseWaiters[id] = cont
          return false
        }
        if resumeImmediately {
          cont.resume()
        }
      }
    } onCancel: {
      self.cancelReleaseWaiter(id: id)
    }
  }

  func waitForArrival() async {
    let alreadyArrived: Bool = lock.withLock { arrived }
    if alreadyArrived || Task.isCancelled { return }
    let id: UInt64 = lock.withLock {
      let current = nextID
      nextID &+= 1
      return current
    }
    await withTaskCancellationHandler {
      await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        let resumeImmediately: Bool = lock.withLock {
          if arrived || Task.isCancelled {
            return true
          }
          arrivalWaiters[id] = cont
          return false
        }
        if resumeImmediately {
          cont.resume()
        }
      }
    } onCancel: {
      self.cancelArrivalWaiter(id: id)
    }
  }

  func release() {
    let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
      released = true
      let list = Array(releaseWaiters.values)
      releaseWaiters.removeAll()
      return list
    }
    for waiter in waiters {
      waiter.resume()
    }
  }

  private func cancelReleaseWaiter(id: UInt64) {
    let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
      releaseWaiters.removeValue(forKey: id)
    }
    waiter?.resume()
  }

  private func cancelArrivalWaiter(id: UInt64) {
    let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
      arrivalWaiters.removeValue(forKey: id)
    }
    waiter?.resume()
  }
}

/// One-shot synchronous signal that async callers can await with cancellation support.
private final class Pass2Signal: @unchecked Sendable {
  private let lock = NSLock()
  private var signaled = false
  private var nextID: UInt64 = 1
  private var waiters: [UInt64: CheckedContinuation<Void, Never>] = [:]

  func signal() {
    let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
      signaled = true
      let list = Array(waiters.values)
      waiters.removeAll()
      return list
    }
    for waiter in toResume {
      waiter.resume()
    }
  }

  func wait() async {
    let done: Bool = lock.withLock { signaled }
    if done || Task.isCancelled { return }
    let id: UInt64 = lock.withLock {
      let current = nextID
      nextID &+= 1
      return current
    }
    await withTaskCancellationHandler {
      await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        let resumeImmediately: Bool = lock.withLock {
          if signaled || Task.isCancelled {
            return true
          }
          waiters[id] = cont
          return false
        }
        if resumeImmediately {
          cont.resume()
        }
      }
    } onCancel: {
      self.cancelWaiter(id: id)
    }
  }

  private func cancelWaiter(id: UInt64) {
    let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
      waiters.removeValue(forKey: id)
    }
    waiter?.resume()
  }
}

/// Clock double whose wall-clock `now()` can jump forward without waking `sleep` timers or
/// advancing real monotonic time, modeling NTP / user wall-clock jumps (`P2-12`).
private final class Pass2WallClockJumpClock: FirestoreClock, @unchecked Sendable {
  private struct SleepWaiter {
    let id: UInt64
    let continuation: CheckedContinuation<Void, any Error>
  }

  private let lock = NSLock()
  private var currentDate: Date
  private var nextID: UInt64 = 1
  private var waiters: [SleepWaiter] = []

  init(initialEpochSeconds: TimeInterval = 1_700_000_000) {
    currentDate = Date(timeIntervalSince1970: initialEpochSeconds)
  }

  func now() -> Date {
    lock.withLock { currentDate }
  }

  func jumpWallClockForward(bySeconds seconds: TimeInterval) {
    lock.withLock {
      currentDate = currentDate.addingTimeInterval(seconds)
    }
  }

  func sleep(nanoseconds: UInt64) async throws {
    try Task.checkCancellation()
    if nanoseconds == 0 { return }
    let id: UInt64 = lock.withLock {
      let current = nextID
      nextID &+= 1
      return current
    }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
        let cancelled: Bool = lock.withLock {
          if Task.isCancelled {
            return true
          }
          waiters.append(SleepWaiter(id: id, continuation: cont))
          return false
        }
        if cancelled {
          cont.resume(throwing: CancellationError())
        }
      }
    } onCancel: {
      self.cancelWaiter(id: id)
    }
  }

  private func cancelWaiter(id: UInt64) {
    let waiter: SleepWaiter? = lock.withLock {
      guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return nil }
      return waiters.remove(at: idx)
    }
    waiter?.continuation.resume(throwing: CancellationError())
  }
}

private enum Pass2Wait {
  @discardableResult
  static func until(timeoutSeconds: Double = 1.0,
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

private func withTerminatedClient(_ client: FirestoreClient,
                                  releaseGates: [Pass2Gate] = [],
                                  body: () async throws -> Void) async throws {
  do {
    try await body()
  } catch {
    for gate in releaseGates {
      gate.release()
    }
    await client.terminate()
    throw error
  }
  for gate in releaseGates {
    gate.release()
  }
  await client.terminate()
}

// MARK: - Controllable FirestoreTransport Double (With Suspending Cancel/HalfClose/Send/Open)

private actor Pass2ControllableTransport: FirestoreTransport {
  private actor EventChannel {
    private var queue: [(TransportEvent, CheckedContinuation<Void, Never>?)] = []
    private var nextWaiter: CheckedContinuation<TransportEvent?, Never>?
    private var inFlightDoneWaiters: [CheckedContinuation<Void, Never>] = []
    private var finished = false
    private var closeInFlight = false

    func push(_ event: TransportEvent) {
      guard !finished else { return }
      let isClose: Bool = {
        if case .closed = event { return true }
        return false
      }()
      if let waiter = nextWaiter {
        nextWaiter = nil
        if isClose {
          finished = true
          closeInFlight = true
        }
        waiter.resume(returning: event)
      } else {
        queue.append((event, nil))
        if isClose { finished = true }
      }
    }

    func pushAndWaitProcessed(_ event: TransportEvent) async {
      guard !finished else { return }
      let isClose: Bool = {
        if case .closed = event { return true }
        return false
      }()
      await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        if let waiter = nextWaiter {
          nextWaiter = nil
          inFlightDoneWaiters.append(done)
          if isClose {
            finished = true
            closeInFlight = true
          }
          waiter.resume(returning: event)
        } else {
          queue.append((event, done))
          if isClose { finished = true }
        }
      }
    }

    func next() async -> TransportEvent? {
      closeInFlight = false
      if !inFlightDoneWaiters.isEmpty {
        let waiters = inFlightDoneWaiters
        inFlightDoneWaiters.removeAll()
        for waiter in waiters {
          waiter.resume()
        }
      }
      if !queue.isEmpty {
        let (ev, done) = queue.removeFirst()
        if let done {
          inFlightDoneWaiters.append(done)
        }
        if case .closed = ev {
          closeInFlight = true
        }
        return ev
      }
      if finished {
        return nil
      }
      return await withCheckedContinuation { (cont: CheckedContinuation<TransportEvent?, Never>) in
        if !queue.isEmpty {
          let (ev, done) = queue.removeFirst()
          if let done {
            inFlightDoneWaiters.append(done)
          }
          if case .closed = ev {
            closeInFlight = true
          }
          cont.resume(returning: ev)
        } else if finished {
          cont.resume(returning: nil)
        } else {
          nextWaiter = cont
        }
      }
    }

    func finish(forceResumeInFlight: Bool = false) {
      finished = true
      if let waiter = nextWaiter {
        nextWaiter = nil
        waiter.resume(returning: nil)
      }
      for (_, done) in queue {
        done?.resume()
      }
      queue.removeAll()
      if (!closeInFlight || forceResumeInFlight) && !inFlightDoneWaiters.isEmpty {
        let waiters = inFlightDoneWaiters
        inFlightDoneWaiters.removeAll()
        for waiter in waiters {
          waiter.resume()
        }
      }
    }
  }

  final class BidiStream: TransportBidiStream, Sendable {
    let id: Int
    let path: String
    let metadata: GRPCMetadata
    let incoming: AsyncStream<TransportEvent>

    private let channel: EventChannel
    private let onSend: @Sendable (Int, String, Data) async throws -> Void
    private let onHalfClose: @Sendable (Int, String) async -> Void
    private let onCancel: @Sendable (Int, String) async -> Void

    init(id: Int,
         path: String,
         metadata: GRPCMetadata,
         onSend: @escaping @Sendable (Int, String, Data) async throws -> Void,
         onHalfClose: @escaping @Sendable (Int, String) async -> Void,
         onCancel: @escaping @Sendable (Int, String) async -> Void) {
      self.id = id
      self.path = path
      self.metadata = metadata
      self.onSend = onSend
      self.onHalfClose = onHalfClose
      self.onCancel = onCancel
      let ch = EventChannel()
      channel = ch
      incoming = AsyncStream<TransportEvent>(
        unfolding: {
          await ch.next()
        },
        onCancel: {
          Task { await ch.finish(forceResumeInFlight: true) }
        }
      )
    }

    func send(_ payload: Data) async throws {
      try await onSend(id, path, payload)
    }

    func halfClose() async {
      await onHalfClose(id, path)
    }

    func cancel() async {
      await onCancel(id, path)
      await channel.finish()
    }

    func push(_ event: TransportEvent) {
      Task { await channel.push(event) }
    }

    func pushAndWaitProcessed(_ event: TransportEvent) async {
      await channel.pushAndWaitProcessed(event)
    }

    func finishForTeardown() async {
      await channel.finish(forceResumeInFlight: true)
    }
  }

  final class ServerStream: TransportServerStream, Sendable {
    let incoming: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let onCancel: @Sendable () async -> Void

    init(events: [TransportEvent] = [],
         autoFinish: Bool = true,
         onCancel: @escaping @Sendable () async -> Void = {}) {
      self.onCancel = onCancel
      var captured: AsyncStream<TransportEvent>.Continuation!
      incoming = AsyncStream<TransportEvent> { cont in
        captured = cont
      }
      continuation = captured
      for event in events {
        captured.yield(event)
      }
      if autoFinish {
        captured.finish()
      }
    }

    func cancel() async {
      await onCancel()
      continuation.finish()
    }
  }

  typealias OpenBidiHook = @Sendable (Int, String, GRPCMetadata) async throws -> Void
  typealias SendHook = @Sendable (Int, String, Data) async throws -> Void
  typealias HalfCloseHook = @Sendable (Int, String) async -> Void
  typealias CancelHook = @Sendable (Int, String) async -> Void
  typealias ServerStreamHook = @Sendable (String, Data, GRPCMetadata) async throws -> ServerStream
  typealias UnaryHook = @Sendable (String, Data, GRPCMetadata) async throws -> (
    response: Data, headers: GRPCMetadata, trailers: GRPCMetadata
  )

  nonisolated let requiresWriteStreamHandshakeAck: Bool
  nonisolated let supportsAutoReconnect: Bool

  private var nextStreamID = 1
  private(set) var openedStreams: [BidiStream] = []
  private(set) var openCountByPath: [String: Int] = [:]
  private(set) var sentByStreamID: [Int: [Data]] = [:]
  private(set) var sentByPath: [String: [Data]] = [:]
  private(set) var halfClosedStreamIDs: [Int] = []
  private(set) var cancelledStreamIDs: [Int] = []
  private(set) var serverStreamCalls: [(path: String, request: Data, metadata: GRPCMetadata)] = []
  private(set) var unaryCalls: [(path: String, request: Data, metadata: GRPCMetadata)] = []

  private var openBidiHook: OpenBidiHook?
  private var sendHook: SendHook?
  private var halfCloseHook: HalfCloseHook?
  private var cancelHook: CancelHook?
  private var serverStreamHook: ServerStreamHook?
  private var unaryHook: UnaryHook?

  init(requiresWriteStreamHandshakeAck: Bool = false,
       supportsAutoReconnect: Bool = false) {
    self.requiresWriteStreamHandshakeAck = requiresWriteStreamHandshakeAck
    self.supportsAutoReconnect = supportsAutoReconnect
  }

  func setOpenBidiHook(_ hook: OpenBidiHook?) { openBidiHook = hook }
  func setSendHook(_ hook: SendHook?) { sendHook = hook }
  func setHalfCloseHook(_ hook: HalfCloseHook?) { halfCloseHook = hook }
  func setCancelHook(_ hook: CancelHook?) { cancelHook = hook }
  func setServerStreamHook(_ hook: ServerStreamHook?) { serverStreamHook = hook }
  func setUnaryHook(_ hook: UnaryHook?) { unaryHook = hook }

  func openBidiStream(path: String,
                      metadata: GRPCMetadata) async throws -> any TransportBidiStream {
    let id = nextStreamID
    nextStreamID += 1
    openCountByPath[path, default: 0] += 1
    if let hook = openBidiHook {
      try await hook(id, path, metadata)
    }
    let stream = BidiStream(
      id: id,
      path: path,
      metadata: metadata,
      onSend: { [weak self] sid, p, data in
        guard let self else { return }
        try await self.handleSend(streamID: sid, path: p, data: data)
      },
      onHalfClose: { [weak self] sid, p in
        await self?.handleHalfClose(streamID: sid, path: p)
      },
      onCancel: { [weak self] sid, p in
        await self?.handleCancel(streamID: sid, path: p)
      }
    )
    openedStreams.append(stream)
    return stream
  }

  func openServerStream(path: String,
                        request: Data,
                        metadata: GRPCMetadata) async throws -> any TransportServerStream {
    serverStreamCalls.append((path, request, metadata))
    if let hook = serverStreamHook {
      return try await hook(path, request, metadata)
    }
    throw TransportError.unimplemented("Pass2ControllableTransport.openServerStream not configured")
  }

  func unaryCall(path: String,
                 request: Data,
                 metadata: GRPCMetadata) async throws -> (
    response: Data,
    headers: GRPCMetadata,
    trailers: GRPCMetadata
  ) {
    unaryCalls.append((path, request, metadata))
    if let hook = unaryHook {
      return try await hook(path, request, metadata)
    }
    throw TransportError.unimplemented("Pass2ControllableTransport.unaryCall not configured")
  }

  func shutdown() async {
    for stream in openedStreams {
      await stream.finishForTeardown()
    }
  }

  func streams(forPath path: String) -> [BidiStream] {
    openedStreams.filter { $0.path == path }
  }

  func openCount(forPath path: String) -> Int {
    openCountByPath[path, default: 0]
  }

  func payloads(forStreamID id: Int) -> [Data] {
    sentByStreamID[id, default: []]
  }

  private func handleSend(streamID: Int, path: String, data: Data) async throws {
    if let hook = sendHook {
      try await hook(streamID, path, data)
    }
    sentByStreamID[streamID, default: []].append(data)
    sentByPath[path, default: []].append(data)
  }

  private func handleHalfClose(streamID: Int, path: String) async {
    if let hook = halfCloseHook {
      await hook(streamID, path)
    }
    halfClosedStreamIDs.append(streamID)
  }

  private func handleCancel(streamID: Int, path: String) async {
    if let hook = cancelHook {
      await hook(streamID, path)
    }
    cancelledStreamIDs.append(streamID)
  }
}

// MARK: - Protobuf Wire Builders & Decoders

private enum Pass2Wire {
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
                                         updateTime: SnapshotVersion?,
                                         updatedTargets: [Int32],
                                         removedTargets: [Int32] = []) throws -> Data {
    var w = ProtobufWriter()
    try w.writeMessage(fieldNumber: 3) { dc in
      try dc.writeMessage(fieldNumber: 1) { doc in
        try serializer.writeDocument(key: key, data: data, to: &doc)
        if let updateTime {
          doc.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(updateTime, to: &$0) }
        }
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
                                          updateTime: SnapshotVersion?,
                                          readTime: SnapshotVersion?) throws -> Data {
    var w = ProtobufWriter()
    try w.writeMessage(fieldNumber: 1) { doc in
      try serializer.writeDocument(key: key, data: data, to: &doc)
      if let updateTime {
        doc.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(updateTime, to: &$0) }
      }
    }
    if let readTime {
      w.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(readTime, to: &$0) }
    }
    return w.data
  }

  static func encodeBatchGetMissingResponse(serializer: FirestoreSerializer,
                                            key: DocumentKey,
                                            readTime: SnapshotVersion?) -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 2, value: serializer.encodeKey(key))
    if let readTime {
      w.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(readTime, to: &$0) }
    }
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
        var key = ""
        var value = ""
        while let (efn, ewt) = try entry.nextTag() {
          if efn == 1 {
            try entry.expectWireType(ewt, .lengthDelimited)
            key = try entry.readString()
          } else if efn == 2 {
            try entry.expectWireType(ewt, .lengthDelimited)
            value = try entry.readString()
          } else {
            try entry.skip(wireType: ewt)
          }
        }
        labels[key] = value
      default:
        try r.skip(wireType: wt)
      }
    }
    return (addTargetID, removeTargetID, labels)
  }

  static func decodeWriteRequest(from data: Data) throws -> (
    database: String,
    writeCount: Int,
    streamToken: Data
  ) {
    var r = ProtobufReader(data)
    var database = ""
    var writeCount = 0
    var streamToken = Data()
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        database = try r.readString()
      case 3:
        try r.expectWireType(wt, .lengthDelimited)
        writeCount += 1
        _ = try r.readLengthDelimitedRange()
      case 4:
        try r.expectWireType(wt, .lengthDelimited)
        streamToken = try r.readBytes()
      default:
        try r.skip(wireType: wt)
      }
    }
    return (database, writeCount, streamToken)
  }
}

// MARK: - Pass 2 Remote Audit Regression Tests

final class Pass2RemoteAuditTests: XCTestCase {
  // MARK: - P0-03 (RC-01): WatchStream.closeWatchStream Post-Await Reset Corruption

  func testP0_03_closeWatchStreamPreservesReentrantStreamTargetsAndAggregator() async throws {
    try await withAuditTimeout(
      seconds: 3.0,
      description: "P0-03 closeWatchStream reentrant stream preservation"
    ) {
      let dbID = DatabaseID(projectID: "p2-p0-03")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // Subtest 1: New target opened during `await ws.cancel()` keeps its `sentWatchTargets` and
      // `watchAggregator` state, so `TargetChange.add` does not underflow `outstandingResponses`
      // to `-1` and silently drop all subsequent updates.
      do {
        let transport = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        let cancelGate = Pass2Gate()

        try await withTerminatedClient(client, releaseGates: [cancelGate]) {
          let queryA = Query(path: ResourcePath(["items", "a"]))
          let queryB = Query(path: ResourcePath(["items", "b"]))
          let keyB = DocumentKey(canonical: "items/b")

          _ = try await client.listen(to: queryA)
          let streams1 = await transport.streams(forPath: FirestoreClient.listenRPCPath)
          XCTAssertEqual(streams1.count, 1)
          let stream1 = streams1[0]

          await transport.setCancelHook { sid, path in
            if sid == stream1.id, path == FirestoreClient.listenRPCPath {
              await cancelGate.arriveAndWait()
            }
          }

          let closeTask = Task {
            await stream1.pushAndWaitProcessed(.closed(GRPCStatus(code: .ok)))
          }
          await cancelGate.waitForArrival()

          // While `closeWatchStream` is suspended at `await stream1.cancel()`, open a new listen
          // that starts replacement Watch stream #2 (target 4).
          let snapshotsB = Pass2LockedBox<[ViewSnapshot]>([])
          _ = try await client.listen(to: queryB) { result in
            if case let .success(snap) = result {
              snapshotsB.withLock { $0.append(snap) }
            }
          }

          let streams2 = await transport.streams(forPath: FirestoreClient.listenRPCPath)
          XCTAssertEqual(streams2.count, 2, "Expected replacement Watch stream #2 to open")
          let stream2 = streams2[1]

          // Allow stream #1's `closeWatchStream` to resume and finish.
          cancelGate.release()
          await closeTask.value

          let activeTargetsAfterClose = await client.diagnostics().activeTargets
          XCTAssertNotNil(
            activeTargetsAfterClose[4],
            "closeWatchStream resuming after ws.cancel() must not wipe stream #2 sentWatchTargets"
          )

          // Deliver ADD, DocumentChange, CURRENT, and global snapshot on stream #2. If
          // `watchAggregator` was wiped after `ws.cancel()`, ADD underflows `outstandingResponses`
          // to `-1` and silently drops all updates for target 4 forever.
          let docBytes = try Pass2Wire.encodeListenDocumentChange(
            serializer: serializer,
            key: keyB,
            data: ObjectValue(stringKeyed: ["status": .string("alive")]),
            updateTime: Timestamp(seconds: 100, nanoseconds: 0),
            updatedTargets: [4]
          )
          await stream2.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
            serializer: serializer,
            type: .add,
            targetIDs: [4]
          )))
          await stream2.pushAndWaitProcessed(.message(docBytes))
          await stream2.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
            serializer: serializer,
            type: .current,
            targetIDs: [4]
          )))
          await stream2.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
            serializer: serializer,
            type: .noChange,
            targetIDs: [],
            resumeToken: Data([0x01]),
            readTime: Timestamp(seconds: 100, nanoseconds: 0)
          )))

          let delivered = snapshotsB.value.contains { snap in
            !snap.isFromCache && snap.documents.contains { $0.key == keyB }
          }
          XCTAssertTrue(
            delivered,
            "Target 4 on stream #2 must deliver synced updates without outstandingResponses < 0"
          )
        }
      }

      // Subtest 2: Existing target 2 reopened via `enableNetwork()` during `await ws.cancel()`
      // must actually be sent on stream #2 (not skipped due to uncleared `sentWatchTargets[2]`).
      do {
        let transport = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        let cancelGate = Pass2Gate()

        try await withTerminatedClient(client, releaseGates: [cancelGate]) {
          let queryA = Query(path: ResourcePath(["items", "a"]))
          _ = try await client.listen(to: queryA)
          let stream1 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]

          await transport.setCancelHook { sid, path in
            if sid == stream1.id, path == FirestoreClient.listenRPCPath {
              await cancelGate.arriveAndWait()
            }
          }

          let closeTask = Task {
            await stream1.pushAndWaitProcessed(.closed(GRPCStatus(code: .ok)))
          }
          await cancelGate.waitForArrival()

          try await client.enableNetwork()
          let streams2 = await transport.streams(forPath: FirestoreClient.listenRPCPath)
          XCTAssertEqual(streams2.count, 2)
          let stream2 = streams2[1]

          cancelGate.release()
          await closeTask.value

          let stream2Payloads = await transport.payloads(forStreamID: stream2.id)
          let decoded = try stream2Payloads.map {
            try Pass2Wire.decodeListenRequest(from: $0)
          }
          XCTAssertTrue(
            decoded.contains { $0.addTargetID == 2 },
            "Existing target 2 must be sent on stream #2 during stream #1 cancel; sent=\(decoded)"
          )
          let activeTargets = await client.diagnostics().activeTargets
          XCTAssertNotNil(
            activeTargets[2],
            "sentWatchTargets[2] on stream #2 must survive stream #1's closeWatchStream resumption"
          )
        }
      }
    }
  }

  // MARK: - P0-04 (RC-02): WriteStream.handleWriteStreamClosed Post-Await Generation Guards

  func testP0_04_handleWriteStreamClosedGuardsCrossUserAndStreamGeneration() async throws {
    try await withAuditTimeout(
      seconds: 3.5,
      description: "P0-04 WriteStream.handleWriteStreamClosed post-await generation guards"
    ) {
      let dbID = DatabaseID(projectID: "p2-p0-04")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // Subtest 1: Delayed permanent pre-handshake error from User A must not wipe User B's
      // `lastStreamToken` after `handleUserChange(User B)` ran during `await closeWriteStream`.
      do {
        let transport = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: true,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          initialUser: User(uid: "user-a"),
          transport: transport
        )
        let cancelGate = Pass2Gate()

        try await withTerminatedClient(client, releaseGates: [cancelGate]) {
          let mutA = Mutation.set(
            key: DocumentKey(canonical: "items/a"),
            data: ObjectValue(stringKeyed: ["v": .integer(1)]),
            precondition: .none,
            transforms: []
          )
          _ = try await client.write([mutA])
          let streamA = await transport.streams(forPath: FirestoreClient.writeRPCPath)[0]

          await transport.setCancelHook { sid, path in
            if sid == streamA.id, path == FirestoreClient.writeRPCPath {
              await cancelGate.arriveAndWait()
            }
          }

          let closeTask = Task {
            await streamA.pushAndWaitProcessed(.closed(
              GRPCStatus(code: .invalidArgument, message: "user-a bad handshake")
            ))
          }
          await cancelGate.waitForArrival()

          // Switch to User B and establish User B's Write stream with a valid stream token.
          try await client.handleUserChange(User(uid: "user-b"))
          let mutB = Mutation.set(
            key: DocumentKey(canonical: "items/b"),
            data: ObjectValue(stringKeyed: ["v": .integer(2)]),
            precondition: .none,
            transforms: []
          )
          _ = try await client.write([mutB])
          let writeStreams = await transport.streams(forPath: FirestoreClient.writeRPCPath)
          XCTAssertEqual(writeStreams.count, 2)
          let streamB = writeStreams[1]

          let userBToken = Data([0xBB, 0x01, 0x02])
          await streamB.pushAndWaitProcessed(.message(Pass2Wire.encodeWriteResponse(
            serializer: serializer,
            streamID: "user-b-stream",
            streamToken: userBToken
          )))
          let tokenBeforeResume = try await client.p2LastStreamToken()
          XCTAssertEqual(tokenBeforeResume, userBToken)

          cancelGate.release()
          await closeTask.value

          let tokenAfterResume = try await client.p2LastStreamToken()
          XCTAssertEqual(
            tokenAfterResume,
            userBToken,
            "User A's delayed pre-handshake close must not wipe User B's lastStreamToken"
          )
        }
      }

      // Subtest 2: Delayed UNAUTHENTICATED close from User A must not invalidate User B's tokens.
      do {
        let authProvider = AuditAuthTokenProvider(token: "tok")
        let appCheckProvider = AuditAppCheckTokenProvider(token: "ac")
        let transport = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: true,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          initialUser: User(uid: "user-a"),
          transport: transport,
          authProvider: authProvider,
          appCheckProvider: appCheckProvider
        )
        let cancelGate = Pass2Gate()

        try await withTerminatedClient(client, releaseGates: [cancelGate]) {
          let mutA = Mutation.set(
            key: DocumentKey(canonical: "items/auth-a"),
            data: ObjectValue(stringKeyed: ["v": .integer(1)]),
            precondition: .none,
            transforms: []
          )
          _ = try await client.write([mutA])
          let streamA = await transport.streams(forPath: FirestoreClient.writeRPCPath)[0]

          await transport.setCancelHook { sid, path in
            if sid == streamA.id, path == FirestoreClient.writeRPCPath {
              await cancelGate.arriveAndWait()
            }
          }

          let closeTask = Task {
            await streamA.pushAndWaitProcessed(.closed(
              GRPCStatus(code: .unauthenticated, message: "user-a expired")
            ))
          }
          await cancelGate.waitForArrival()

          try await client.handleUserChange(User(uid: "user-b"))

          cancelGate.release()
          await closeTask.value

          let authInv = await authProvider.invalidateCount
          let appCheckInv = await appCheckProvider.invalidateCount
          XCTAssertEqual(authInv, 0, "Stale User A close must not invalidate User B's auth token")
          XCTAssertEqual(
            appCheckInv,
            0,
            "Stale User A close must not invalidate User B's AppCheck token"
          )
        }
      }

      // Subtest 3: Delayed PERMISSION_DENIED on stream #1 must not delete/reject batch 1 after
      // user/stream generation moved on (e.g., User A -> User B -> User A re-authentication
      // opening replacement Write stream #2 for batch 1).
      do {
        let transport = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          initialUser: User(uid: "user-a"),
          transport: transport
        )
        let cancelGate = Pass2Gate()

        try await withTerminatedClient(client, releaseGates: [cancelGate]) {
          let completionStatuses = Pass2LockedBox<[GRPCStatus?]>([])
          let mutA = Mutation.set(
            key: DocumentKey(canonical: "items/batch1"),
            data: ObjectValue(stringKeyed: ["v": .integer(1)]),
            precondition: .none,
            transforms: []
          )
          let batchID = try await client.write([mutA]) { status in
            completionStatuses.withLock { $0.append(status) }
          }
          XCTAssertEqual(batchID, 1)
          let stream1 = await transport.streams(forPath: FirestoreClient.writeRPCPath)[0]

          await transport.setCancelHook { sid, path in
            if sid == stream1.id, path == FirestoreClient.writeRPCPath {
              await cancelGate.arriveAndWait()
            }
          }

          let closeTask = Task {
            await stream1.pushAndWaitProcessed(.closed(
              GRPCStatus(code: .permissionDenied, message: "stale user-a session denied")
            ))
          }
          await cancelGate.waitForArrival()

          // User switches away and back with a fresh session/stream generation.
          try await client.handleUserChange(User(uid: "user-b"))
          try await client.handleUserChange(User(uid: "user-a"))

          let writeStreams = await transport.streams(forPath: FirestoreClient.writeRPCPath)
          XCTAssertEqual(writeStreams.count, 2, "Expected replacement Write stream #2 for User A")
          let stream2 = writeStreams[1]

          // Release stale stream #1's close; it must NOT delete or reject batch 1.
          cancelGate.release()
          await closeTask.value

          let survivingBatch = try await client.p2LookupBatch(batchID)
          XCTAssertNotNil(
            survivingBatch,
            "Stale PERMISSION_DENIED after user/stream generation change must not delete batch 1"
          )
          XCTAssertTrue(
            completionStatuses.value.isEmpty,
            "Stale PERMISSION_DENIED must not fail write completion: \(completionStatuses.value)"
          )

          // Confirm stream #2 can still acknowledge batch 1 cleanly.
          await stream2.pushAndWaitProcessed(.message(Pass2Wire.encodeWriteResponse(
            serializer: serializer,
            streamID: "stream-2",
            streamToken: Data([0xCC]),
            commitTime: Timestamp(seconds: 50, nanoseconds: 0),
            writeResultUpdateTimes: [Timestamp(seconds: 50, nanoseconds: 0)]
          )))
          XCTAssertEqual(completionStatuses.value.count, 1)
          if let firstStatus = completionStatuses.value.first {
            XCTAssertNil(
              firstStatus,
              "Expected successful ack on stream #2, got \(String(describing: firstStatus))"
            )
          }
        }
      }
    }
  }

  // MARK: - P0-05 (RC-03): RemoteStore.handleUserChange Ordering, In-Flight Wipe, & OnlineState

  func testP0_05_handleUserChangeClosesStreamsBeforeEmitPreservesInFlightAndResetsOnlineState()
    async throws {
    try await withAuditTimeout(
      seconds: 3.5,
      description: "P0-05 RemoteStore.handleUserChange stream close, inFlight, and onlineState"
    ) {
      let dbID = DatabaseID(projectID: "p2-p0-05")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // Subtest 1 (a): `handleUserChange` must NOT transmit User B's limbo target over User A's
      // still-open Watch stream during `emitLocalDocChanges`.
      do {
        let activeToken = Pass2LockedBox("token-user-a")
        let authProvider = AuditAuthTokenProvider { _ in activeToken.value }
        let transport = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: true,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          initialUser: User(uid: "user-a"),
          transport: transport,
          authProvider: authProvider
        )

        try await withTerminatedClient(client) {
          let docKey = DocumentKey(canonical: "items/doc1")
          let query = Query(path: ResourcePath(["items"]))

          // Seed remote cache with `items/doc1` so User B sees it as a non-mutated cached doc.
          try await client.applyRemoteDocuments(
            [
              MutableDocument(
                key: docKey,
                state: .found,
                version: Timestamp(seconds: 10, nanoseconds: 0),
                data: ObjectValue(stringKeyed: ["x": .integer(1)])
              ),
            ],
            snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
          )

          // User A writes a local mutation on `items/doc1` (stays unacked so `hasLocalMutations`
          // suppresses limbo resolution while User A is active).
          _ = try await client.write([
            .set(
              key: docKey,
              data: ObjectValue(stringKeyed: ["x": .integer(2)]),
              precondition: .none,
              transforms: []
            ),
          ])

          // User A listens to `items` (target 2) and marks it CURRENT without `items/doc1` in
          // `syncedDocuments`.
          _ = try await client.listen(to: query)
          let streamA = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]
          XCTAssertEqual(streamA.metadata.firstValue(for: "authorization"), "Bearer token-user-a")

          await streamA.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
            serializer: serializer,
            type: .add,
            targetIDs: [2]
          )))
          await streamA.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
            serializer: serializer,
            type: .current,
            targetIDs: [2]
          )))
          await streamA.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
            serializer: serializer,
            type: .noChange,
            targetIDs: [],
            resumeToken: Data([0x01]),
            readTime: Timestamp(seconds: 20, nanoseconds: 0)
          )))

          // Switch to User B: `items/doc1` drops User A's local mutation, enters limbo for User B,
          // and MUST NOT be transmitted over User A's stream `streamA`.
          activeToken.set("token-user-b")
          try await client.handleUserChange(User(uid: "user-b"))

          let streamAPayloads = await transport.payloads(forStreamID: streamA.id)
          let streamARequests = try streamAPayloads.map {
            try Pass2Wire.decodeListenRequest(from: $0)
          }
          let leakedLimboOnStreamA = streamARequests.contains { req in
            req.addTargetID == 1 || req.labels["goog-listen-tags"] == "limbo-document"
          }
          XCTAssertFalse(
            leakedLimboOnStreamA,
            "User B limbo target leaked onto User A Watch stream; streamA=\(streamARequests)"
          )
        }
      }

      // Subtest 2 (b): Resuming `handleUserChange(B)` after `await closeStreams` must not wipe a
      // newer user's (`User C`) `inFlightBatchIDs` or re-send its mutation batch.
      do {
        let transport = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          initialUser: User(uid: "user-a"),
          transport: transport
        )
        let cancelGate = Pass2Gate()

        try await withTerminatedClient(client, releaseGates: [cancelGate]) {
          let mutA = Mutation.set(
            key: DocumentKey(canonical: "items/a"),
            data: ObjectValue(stringKeyed: ["n": .integer(1)]),
            precondition: .none,
            transforms: []
          )
          _ = try await client.write([mutA])
          let streamA = await transport.streams(forPath: FirestoreClient.writeRPCPath)[0]

          await transport.setCancelHook { sid, path in
            if sid == streamA.id, path == FirestoreClient.writeRPCPath {
              await cancelGate.arriveAndWait()
            }
          }

          let userBChangeTask = Task {
            try await client.handleUserChange(User(uid: "user-b"))
          }
          await cancelGate.waitForArrival()

          // While `handleUserChange(B)` is suspended in `await closeStreams`, switch to User C and
          // send User C's batch on a new Write stream.
          try await client.handleUserChange(User(uid: "user-c"))
          let userCCompletion = Pass2LockedBox<Bool>(false)
          let mutC = Mutation.set(
            key: DocumentKey(canonical: "items/c"),
            data: ObjectValue(stringKeyed: ["n": .integer(10)]),
            precondition: .none,
            transforms: []
          )
          let batchIDC = try await client.write([mutC]) { _ in
            userCCompletion.set(true)
          }

          let writeStreams = await transport.streams(forPath: FirestoreClient.writeRPCPath)
          XCTAssertEqual(writeStreams.count, 2)
          let streamC = writeStreams[1]

          // Resume `handleUserChange(B)` and verify User C's `inFlightBatchIDs` and wire traffic.
          cancelGate.release()
          try await userBChangeTask.value

          let inFlight = await client.p2InFlightBatchIDs()
          XCTAssertEqual(
            inFlight,
            [batchIDC],
            "Stale handleUserChange(B) after closeStreams must not wipe User C inFlightBatchIDs"
          )
          let streamCPayloads = await transport.payloads(forStreamID: streamC.id)
          let streamCMutationRequests = try streamCPayloads
            .map { try Pass2Wire.decodeWriteRequest(from: $0) }
            .filter { $0.writeCount > 0 }
          XCTAssertEqual(
            streamCMutationRequests.count,
            1,
            "User C's mutation batch must not be re-sent after handleUserChange(B) resumes"
          )

          await streamC.pushAndWaitProcessed(.message(Pass2Wire.encodeWriteResponse(
            serializer: serializer,
            streamID: "stream-c",
            streamToken: Data([0xCC]),
            commitTime: Timestamp(seconds: 60, nanoseconds: 0),
            writeResultUpdateTimes: [Timestamp(seconds: 60, nanoseconds: 0)]
          )))
          XCTAssertTrue(
            userCCompletion.value,
            "User C's write acknowledgement must not be dropped"
          )
        }
      }

      // Subtest 3 (c): `handleUserChange` must reset `onlineState` to `.unknown` (not leave it
      // stuck in the prior user's `.offline` state with `watchStreamFailures == 1`).
      do {
        let transport = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          initialUser: User(uid: "user-a"),
          transport: transport
        )

        try await withTerminatedClient(client) {
          let query = Query(path: ResourcePath(["items"]))
          _ = try await client.listen(to: query)
          let streamA = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]

          // Fail User A's Watch stream so `onlineState == .offline` (`watchStreamFailures == 1`).
          await streamA.pushAndWaitProcessed(.closed(
            GRPCStatus(code: .unavailable, message: "offline")
          ))
          let offlineState = await client.p2OnlineState()
          XCTAssertEqual(offlineState, .offline)

          // Switch to User B (do not deliver any message on User B's Watch stream yet).
          try await client.handleUserChange(User(uid: "user-b"))

          let stateAfterSwitch = await client.p2OnlineState()
          let hasTimer = await client.p2HasOnlineStateTimer()
          XCTAssertEqual(
            stateAfterSwitch,
            .unknown,
            "handleUserChange must reset OnlineState from .offline to .unknown for the new user"
          )
          XCTAssertTrue(
            hasTimer,
            "handleUserChange must clear watchStreamFailures so the new user arms onlineStateTimer"
          )
        }
      }
    }
  }

  // MARK: - P0-06 (RC-04): handleNetworkReachabilityChange OnlineState & Reconnect Race

  func testP0_06_networkReachabilityChangeOnlineStateAndReconnectRace() async throws {
    try await withAuditTimeout(
      seconds: 3.5,
      description: "P0-06 handleNetworkReachabilityChange offline hang and reconnect race"
    ) {
      let dbID = DatabaseID(projectID: "p2-p0-06")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // Subtest 1: `isReachable: false` from `.online` must not strand `OnlineState` in `.unknown`,
      // keep views at `isFromCache == false`, serve stale cache for `.server`, or hang `.default`.
      do {
        let clock = AuditManualClock()
        let random = AuditFixedRandomSource(values: [0.5])
        let transport = Pass2ControllableTransport(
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

        try await withTerminatedClient(client) {
          let syncedKey = DocumentKey(canonical: "items/synced")
          let uncachedKey = DocumentKey(canonical: "items/uncached")
          let syncedSnapshots = Pass2LockedBox<[ViewSnapshot]>([])

          _ = try await client.listen(
            to: Query(path: syncedKey.path),
            includeMetadataChanges: true
          ) { result in
            if case let .success(snap) = result {
              syncedSnapshots.withLock { $0.append(snap) }
            }
          }
          let opened = await Pass2Wait.until {
            await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 1
          }
          XCTAssertTrue(opened)
          let stream1 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]

          // Also register an uncached view for `items/uncached` (never receives CURRENT).
          _ = try await client.listen(to: Query(path: uncachedKey.path))
          let sentUncached = await Pass2Wait.until {
            await client.diagnostics().activeTargets[4] != nil
          }
          XCTAssertTrue(sentUncached)

          let docBytes = try Pass2Wire.encodeListenDocumentChange(
            serializer: serializer,
            key: syncedKey,
            data: ObjectValue(stringKeyed: ["v": .integer(1)]),
            updateTime: Timestamp(seconds: 10, nanoseconds: 0),
            updatedTargets: [2]
          )
          await stream1.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
            serializer: serializer,
            type: .add,
            targetIDs: [2]
          )))
          await stream1.pushAndWaitProcessed(.message(docBytes))
          await stream1.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
            serializer: serializer,
            type: .current,
            targetIDs: [2]
          )))
          await stream1.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
            serializer: serializer,
            type: .noChange,
            targetIDs: [],
            resumeToken: Data([0x01]),
            readTime: Timestamp(seconds: 10, nanoseconds: 0)
          )))

          let initialOnline = await client.p2OnlineState()
          XCTAssertEqual(initialOnline, .online)
          XCTAssertEqual(syncedSnapshots.value.last?.isFromCache, false)

          // Simulate OS reporting no network path: any subsequent dial attempt fails while offline.
          await transport.setOpenBidiHook { _, _, _ in
            throw TransportError.connectionClosed("network unreachable")
          }

          await client.handleNetworkReachabilityChange(isReachable: false)
          // Advance the manual clock past the 10-second `online_state_timeout` so both direct
          // `.offline` transitions and 10s-timer transitions settle cleanly.
          clock.advance(bySeconds: 15.0)
          let reachedOffline = await Pass2Wait.until(timeoutSeconds: 0.4) {
            await client.p2OnlineState() == .offline
          }
          XCTAssertTrue(
            reachedOffline,
            "isReachable: false from .online must reach .offline rather than strand in .unknown"
          )
          XCTAssertEqual(
            syncedSnapshots.value.last?.isFromCache,
            true,
            "Active synced view must transition to isFromCache == true when offline"
          )

          // `getDocument(source: .server)` must fail UNAVAILABLE instead of returning stale cache.
          do {
            let res = try await client.getDocument(key: syncedKey, source: .server)
            XCTFail("Expected .server read while offline to fail, got \(res)")
          } catch let status as GRPCStatus {
            XCTAssertEqual(status.code, .unavailable)
          }

          // `getDocument(source: .default)` on an existing uncached view must fail promptly
          // (not hang indefinitely waiting while OnlineState is stuck in `.unknown`).
          try await withAuditTimeout(
            seconds: 0.6,
            description: "getDocument(.default) on uncached view while offline"
          ) {
            do {
              let res = try await client.getDocument(key: uncachedKey, source: .default)
              XCTFail("Expected uncached .default read while offline to fail, got \(res)")
            } catch let status as GRPCStatus {
              XCTAssertEqual(status.code, .unavailable)
            }
          }
        }
      }

      // Subtest 2: `isReachable: true` on an interface switch (Wi-Fi <-> Cellular) while the old
      // Watch stream has not drained `.closed(.unavailable)` yet must close stream #1, open
      // replacement stream #2 immediately, and ignore stream #1's stale `.closed(.unavailable)`.
      do {
        let clock = AuditManualClock()
        let random = AuditFixedRandomSource(values: [0.5])
        let transport = Pass2ControllableTransport(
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

        try await withTerminatedClient(client) {
          _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
          let opened1 = await Pass2Wait.until {
            await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 1
          }
          XCTAssertTrue(opened1)
          let stream1 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]

          await stream1.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
            serializer: serializer,
            type: .add,
            targetIDs: [2]
          )))
          let online = await client.p2OnlineState()
          XCTAssertEqual(online, .online)

          // Interface switch fires `isReachable: true` BEFORE stream #1's close event drains.
          await client.handleNetworkReachabilityChange(isReachable: true)

          let opened2 = await Pass2Wait.until(timeoutSeconds: 0.4) {
            await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 2
          }
          XCTAssertTrue(
            opened2,
            "isReachable: true must recycle the existing stream and open Watch stream #2"
          )
          let cancelled = await transport.cancelledStreamIDs
          XCTAssertTrue(
            cancelled.contains(stream1.id),
            "isReachable: true must cancel the prior Watch stream before reopening"
          )

          // Deliver delayed `.closed(.unavailable)` on old stream #1; stream #2 must stay live.
          stream1.push(.closed(GRPCStatus(code: .unavailable, message: "old interface closed")))
          try? await Task.sleep(nanoseconds: 40_000_000)

          let stillHasStream = await client.p2HasWatchStream()
          XCTAssertTrue(
            stillHasStream,
            "Stale .closed(.unavailable) from stream #1 must not tear down stream #2 into backoff"
          )
        }
      }

      // Subtest 3: `isReachable: true` when previously `.offline` must reset `OnlineState` to
      // `.unknown` (and arm the online-state timer) rather than staying stuck in `.offline`.
      do {
        let transport = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )

        try await withTerminatedClient(client) {
          _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
          let stream1 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]

          await stream1.pushAndWaitProcessed(.closed(
            GRPCStatus(code: .unavailable, message: "lost network")
          ))
          let offlineState = await client.p2OnlineState()
          XCTAssertEqual(offlineState, .offline)

          await client.handleNetworkReachabilityChange(isReachable: true)

          let stateAfterReconnect = await client.p2OnlineState()
          XCTAssertEqual(
            stateAfterReconnect,
            .unknown,
            "isReachable: true from .offline must reset OnlineState to .unknown"
          )
        }
      }
    }
  }

  // MARK: - P1-06 (RC-05): Backoff Enforcement Across New Listen / One-Shot Read / Local Write

  func testP1_06_newOperationsRespectActiveResourceExhaustedBackoff() async throws {
    try await withAuditTimeout(
      seconds: 3.5,
      description: "P1-06 RESOURCE_EXHAUSTED 60s backoff enforcement"
    ) {
      let dbID = DatabaseID(projectID: "p2-p1-06")

      // Subtest 1: Watch stream in 60s RESOURCE_EXHAUSTED backoff must buffer new `listen()` and
      // one-shot `getDocument()` until the backoff timer fires.
      do {
        let clock = AuditManualClock()
        let random = AuditFixedRandomSource(values: [0.5])
        let transport = Pass2ControllableTransport(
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

        try await withTerminatedClient(client) {
          _ = try await client.listen(to: Query(path: ResourcePath(["items", "q1"])))
          let opened1 = await Pass2Wait.until {
            await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 1
          }
          XCTAssertTrue(opened1)
          let stream1 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]

          await stream1.pushAndWaitProcessed(.closed(
            GRPCStatus(code: .resourceExhausted, message: "quota exceeded")
          ))
          let backoffScheduled = await Pass2Wait.until {
            await client.p2HasWatchReconnectTask()
              && clock.recordedSleepsNanos.contains(where: { $0 >= 30_000_000_000 })
          }
          XCTAssertTrue(
            backoffScheduled,
            "Expected 60s Watch backoff sleep after RESOURCE_EXHAUSTED"
          )

          // New listen and one-shot read while backoff is active must not dial a new Watch stream.
          _ = try await client.listen(to: Query(path: ResourcePath(["items", "q2"])))
          let oneShotTask = Task {
            try? await client.getDocument(
              key: DocumentKey(canonical: "items/q3"),
              source: .default
            )
          }
          try? await Task.sleep(nanoseconds: 50_000_000)

          let opensDuringBackoff = await transport.openCount(forPath: FirestoreClient.listenRPCPath)
          XCTAssertEqual(
            opensDuringBackoff,
            1,
            "New listen() and one-shot read must not bypass active RESOURCE_EXHAUSTED Watch backoff"
          )

          // Advancing the clock past 60s must flush the scheduled reconnect and open stream #2.
          clock.advance(bySeconds: 61.0)
          let opened2 = await Pass2Wait.until(timeoutSeconds: 0.5) {
            await transport.openCount(forPath: FirestoreClient.listenRPCPath) == 2
          }
          XCTAssertTrue(opened2, "Expected Watch stream #2 to open once 60s backoff elapses")
          oneShotTask.cancel()
        }
      }

      // Subtest 2: Write stream in 60s RESOURCE_EXHAUSTED backoff must buffer new local `write()`
      // until the backoff timer fires.
      do {
        let clock = AuditManualClock()
        let random = AuditFixedRandomSource(values: [0.5])
        let transport = Pass2ControllableTransport(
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

        try await withTerminatedClient(client) {
          let mut1 = Mutation.set(
            key: DocumentKey(canonical: "items/w1"),
            data: ObjectValue(stringKeyed: ["v": .integer(1)]),
            precondition: .none,
            transforms: []
          )
          _ = try await client.write([mut1])
          let opened1 = await Pass2Wait.until {
            await transport.streams(forPath: FirestoreClient.writeRPCPath).count == 1
          }
          XCTAssertTrue(opened1)
          let stream1 = await transport.streams(forPath: FirestoreClient.writeRPCPath)[0]

          await stream1.pushAndWaitProcessed(.closed(
            GRPCStatus(code: .resourceExhausted, message: "write quota exceeded")
          ))
          let backoffScheduled = await Pass2Wait.until {
            await client.p2HasWriteReconnectTask()
              && clock.recordedSleepsNanos.contains(where: { $0 >= 30_000_000_000 })
          }
          XCTAssertTrue(
            backoffScheduled,
            "Expected 60s Write backoff sleep after RESOURCE_EXHAUSTED"
          )

          let mut2 = Mutation.set(
            key: DocumentKey(canonical: "items/w2"),
            data: ObjectValue(stringKeyed: ["v": .integer(2)]),
            precondition: .none,
            transforms: []
          )
          _ = try await client.write([mut2])
          try? await Task.sleep(nanoseconds: 50_000_000)

          let opensDuringBackoff = await transport.openCount(forPath: FirestoreClient.writeRPCPath)
          XCTAssertEqual(
            opensDuringBackoff,
            1,
            "New local write() must not bypass active RESOURCE_EXHAUSTED Write backoff"
          )

          clock.advance(bySeconds: 61.0)
          let opened2 = await Pass2Wait.until(timeoutSeconds: 0.5) {
            await transport.openCount(forPath: FirestoreClient.writeRPCPath) == 2
          }
          XCTAssertTrue(opened2, "Expected Write stream #2 to open once 60s backoff elapses")
        }
      }
    }
  }

  // MARK: - P1-07 (RC-06): WatchStream.reopenActiveWatchTargets Target Resurrection

  func testP1_07_reopenActiveWatchTargetsDoesNotResurrectUnlistenedTarget() async throws {
    try await withAuditTimeout(
      seconds: 3.0,
      description: "P1-07 reopenActiveWatchTargets unlistened target resurrection"
    ) {
      let dbID = DatabaseID(projectID: "p2-p1-07")
      let serializer = FirestoreSerializer(databaseID: dbID)
      let transport = Pass2ControllableTransport(
        requiresWriteStreamHandshakeAck: false,
        supportsAutoReconnect: false
      )
      let client = try FirestoreClient(
        databaseID: dbID,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      let sendGate = Pass2Gate()

      try await withTerminatedClient(client, releaseGates: [sendGate]) {
        let query1 = Query(path: ResourcePath(["items", "first"]))
        let query2 = Query(path: ResourcePath(["items", "second"]))
        _ = try await client.listen(to: query1)
        let token2 = try await client.listen(to: query2)

        let stream1 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]

        // Populate non-empty resumeToken and snapshotVersion on targets 2 and 4 so
        // `reopenActiveWatchTargets` enters the `expectedCount` update branch for target 4.
        await stream1.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
          serializer: serializer,
          type: .add,
          targetIDs: [2, 4]
        )))
        await stream1.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
          serializer: serializer,
          type: .current,
          targetIDs: [2, 4]
        )))
        await stream1.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
          serializer: serializer,
          type: .noChange,
          targetIDs: [],
          resumeToken: Data([0xAA, 0xBB]),
          readTime: Timestamp(seconds: 50, nanoseconds: 0)
        )))

        try await client.disableNetwork()

        // Suspend iteration 1 (target 2) during `enableNetwork() -> reopenActiveWatchTargets()`.
        await transport.setSendHook { sid, path, payload in
          guard sid != stream1.id, path == FirestoreClient.listenRPCPath else { return }
          if let req = try? Pass2Wire.decodeListenRequest(from: payload), req.addTargetID == 2 {
            await sendGate.arriveAndWait()
          }
        }

        let enableTask = Task {
          try await client.enableNetwork()
        }
        await sendGate.waitForArrival()

        // Unlisten target 4 while iteration 1 is suspended on target 2's `ws.send`.
        try await client.unlisten(token: token2)

        sendGate.release()
        try await enableTask.value

        let activeIDs = await client.p2ActiveTargetIDs()
        XCTAssertFalse(
          activeIDs.contains(4),
          "reopenActiveWatchTargets must not resurrect unlistened target 4 in activeTargetDataByID"
        )
        let sentTargets = await client.diagnostics().activeTargets
        XCTAssertNil(
          sentTargets[4],
          "reopenActiveWatchTargets must not record unlistened target 4 in sentWatchTargets"
        )

        let streams = await transport.streams(forPath: FirestoreClient.listenRPCPath)
        XCTAssertEqual(streams.count, 2)
        let stream2Payloads = await transport.payloads(forStreamID: streams[1].id)
        let stream2Requests = try stream2Payloads.map {
          try Pass2Wire.decodeListenRequest(from: $0)
        }
        XCTAssertFalse(
          stream2Requests.contains { $0.addTargetID == 4 },
          "reopenActiveWatchTargets sent zombie add_target(4) on stream #2; sent=\(stream2Requests)"
        )
      }
    }
  }

  // MARK: - P1-08 (RC-07): handleWatchStreamClosed & disableNetwork Post-Await Guards

  func testP1_08_handleWatchStreamClosedAndDisableNetworkPostAwaitGuards() async throws {
    try await withAuditTimeout(
      seconds: 3.5,
      description: "P1-08 handleWatchStreamClosed and disableNetwork post-await guards"
    ) {
      let dbID = DatabaseID(projectID: "p2-p1-08")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // Subtest 1 (a1): `handleWatchStreamClosed(.unauthenticated)` resuming after
      // `handleUserChange(User B)` must not knock User B out of `.online`, invalidate User B's
      // tokens, or schedule a reconnect over User B's live stream.
      do {
        let clock = AuditManualClock()
        let random = AuditFixedRandomSource(values: [0.5])
        let authProvider = AuditAuthTokenProvider(token: "tok")
        let appCheckProvider = AuditAppCheckTokenProvider(token: "ac")
        let transport = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          initialUser: User(uid: "user-a"),
          transport: transport,
          clock: clock,
          random: random,
          authProvider: authProvider,
          appCheckProvider: appCheckProvider
        )
        let cancelGate = Pass2Gate()

        try await withTerminatedClient(client, releaseGates: [cancelGate]) {
          _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
          let opened1 = await Pass2Wait.until {
            await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 1
          }
          XCTAssertTrue(opened1)
          let stream1 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]

          await transport.setCancelHook { sid, path in
            if sid == stream1.id, path == FirestoreClient.listenRPCPath {
              await cancelGate.arriveAndWait()
            }
          }

          let closeTask = Task {
            await stream1.pushAndWaitProcessed(.closed(
              GRPCStatus(code: .unauthenticated, message: "user-a expired")
            ))
          }
          await cancelGate.waitForArrival()

          try await client.handleUserChange(User(uid: "user-b"))
          let opened2 = await Pass2Wait.until {
            await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 2
          }
          XCTAssertTrue(opened2)
          let stream2 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[1]

          await stream2.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
            serializer: serializer,
            type: .add,
            targetIDs: [2]
          )))
          let userBOnline = await client.p2OnlineState()
          XCTAssertEqual(userBOnline, .online)

          cancelGate.release()
          await closeTask.value

          let stateAfter = await client.p2OnlineState()
          let authInv = await authProvider.invalidateCount
          let appCheckInv = await appCheckProvider.invalidateCount
          let hasReconnect = await client.p2HasWatchReconnectTask()
          XCTAssertEqual(
            stateAfter,
            .online,
            "Stale stream #1 close must not demote User B's onlineState"
          )
          XCTAssertEqual(
            authInv,
            0,
            "Stale stream #1 close must not invalidate User B's auth token"
          )
          XCTAssertEqual(
            appCheckInv,
            0,
            "Stale stream #1 close must not invalidate User B's AppCheck token"
          )
          XCTAssertFalse(
            hasReconnect,
            "Stale stream #1 close must not schedule reconnect over stream #2"
          )
        }
      }

      // Subtest 2 (a2): Same-user replacement stream opened via `enableNetwork()` during
      // `handleWatchStreamClosed(.resourceExhausted)` must not have its backoff reset to max or
      // its online state demoted.
      do {
        let clock = AuditManualClock()
        let random = AuditFixedRandomSource(values: [0.5])
        let transport = Pass2ControllableTransport(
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
        let cancelGate = Pass2Gate()

        try await withTerminatedClient(client, releaseGates: [cancelGate]) {
          _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
          let opened1 = await Pass2Wait.until {
            await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 1
          }
          XCTAssertTrue(opened1)
          let stream1 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]

          await transport.setCancelHook { sid, path in
            if sid == stream1.id, path == FirestoreClient.listenRPCPath {
              await cancelGate.arriveAndWait()
            }
          }

          let closeTask = Task {
            await stream1.pushAndWaitProcessed(.closed(
              GRPCStatus(code: .resourceExhausted, message: "old stream quota")
            ))
          }
          await cancelGate.waitForArrival()

          try await client.enableNetwork()
          let opened2 = await Pass2Wait.until {
            await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 2
          }
          XCTAssertTrue(opened2)
          let stream2 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[1]

          await stream2.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
            serializer: serializer,
            type: .add,
            targetIDs: [2]
          )))
          let onlineBefore = await client.p2OnlineState()
          XCTAssertEqual(onlineBefore, .online)

          cancelGate.release()
          await closeTask.value

          let stateAfter = await client.p2OnlineState()
          let backoffBase = await client.p2WatchBackoffBase()
          let hasReconnect = await client.p2HasWatchReconnectTask()
          XCTAssertEqual(
            stateAfter,
            .online,
            "Stale stream #1 close must not demote replacement stream #2"
          )
          XCTAssertEqual(
            backoffBase,
            0.0,
            "Stale RESOURCE_EXHAUSTED must not call watchBackoff.resetToMax()"
          )
          XCTAssertFalse(
            hasReconnect,
            "Stale close must not schedule reconnect while stream #2 is live"
          )
        }
      }

      // Subtest 3 (b): `disableNetwork()` resuming after `await closeStreams(graceful: true)` must
      // not overwrite a concurrent `enableNetwork()` back to `.offline`.
      do {
        let transport = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )
        let halfCloseGate = Pass2Gate()

        try await withTerminatedClient(client, releaseGates: [halfCloseGate]) {
          _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
          let watch1 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]
          await watch1.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
            serializer: serializer,
            type: .add,
            targetIDs: [2]
          )))

          let mut = Mutation.set(
            key: DocumentKey(canonical: "items/a"),
            data: ObjectValue(stringKeyed: ["v": .integer(1)]),
            precondition: .none,
            transforms: []
          )
          _ = try await client.write([mut])
          let write1 = await transport.streams(forPath: FirestoreClient.writeRPCPath)[0]

          await transport.setHalfCloseHook { sid, path in
            if sid == write1.id, path == FirestoreClient.writeRPCPath {
              await halfCloseGate.arriveAndWait()
            }
          }

          let disableTask = Task {
            try await client.disableNetwork()
          }
          await halfCloseGate.waitForArrival()

          // Concurrent `enableNetwork()` re-enables networking and brings Watch stream #2 online.
          try await client.enableNetwork()
          let watchStreams = await transport.streams(forPath: FirestoreClient.listenRPCPath)
          XCTAssertEqual(watchStreams.count, 2)
          await watchStreams[1].pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
            serializer: serializer,
            type: .add,
            targetIDs: [2]
          )))
          let onlineDuringSuspend = await client.p2OnlineState()
          XCTAssertEqual(onlineDuringSuspend, .online)

          halfCloseGate.release()
          try await disableTask.value

          let enabledAfter = await client.isNetworkEnabled
          let stateAfter = await client.p2OnlineState()
          XCTAssertTrue(enabledAfter)
          XCTAssertEqual(
            stateAfter,
            .online,
            "disableNetwork() resuming after enableNetwork() must not set OnlineState to .offline"
          )
        }
      }
    }
  }

  // MARK: - P1-09 (RC-08): Watch Encode/Send Failure Recovery & Reconnect Open Failure

  func testP1_09_watchSendAndEncodeFailuresAndReconnectOpenFailure() async throws {
    try await withAuditTimeout(
      seconds: 3.5,
      description: "P1-09 Watch encode/send failure and performScheduledWatchReconnect failure"
    ) {
      let dbID = DatabaseID(projectID: "p2-p1-09")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // Subtest 1 (a1): Fallible encode (`limit: Int.max` exceeding Int32 range) must not poison
      // `sentWatchTargets`, `watchStreamRequestCount`, or `watchAggregator`.
      do {
        let clock = AuditManualClock()
        let transport = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: true
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock
        )

        try await withTerminatedClient(client) {
          _ = try await client.listen(to: Query(path: ResourcePath(["items", "good"])))
          let sentFirst = await Pass2Wait.until {
            await client.diagnostics().watchStreamRequestCount == 1
          }
          XCTAssertTrue(sentFirst)

          let badLimitQuery = Query(path: ResourcePath(["items"]), limit: Int.max)
          _ = try await client.listen(to: badLimitQuery)
          try? await Task.sleep(nanoseconds: 50_000_000)

          let diag = await client.diagnostics()
          XCTAssertNil(
            diag.activeTargets[4],
            "Fallible encodeListenAddTargetBytes must not poison target 4 in sentWatchTargets"
          )
          XCTAssertEqual(
            diag.watchStreamRequestCount,
            1,
            "Fallible encodeListenAddTargetBytes must not increment watchStreamRequestCount"
          )
        }
      }

      // Subtest 2 (a2): `ws.send` throwing `TransportError.connectionClosed` must close
      // `watchStream`, transition OnlineState to `.offline`, and schedule reconnect on stream #2.
      do {
        let clock = AuditManualClock()
        let random = AuditFixedRandomSource(values: [0.5])
        let transport = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: true
        )
        let failedFirstSend = Pass2Signal()
        await transport.setSendHook { sid, path, _ in
          if sid == 1, path == FirestoreClient.listenRPCPath {
            failedFirstSend.signal()
            throw TransportError.connectionClosed("broken pipe on Watch send")
          }
        }
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: clock,
          random: random
        )

        try await withTerminatedClient(client) {
          _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
          await failedFirstSend.wait()

          let closedAfterSendErr = await Pass2Wait.until(timeoutSeconds: 0.4) {
            await transport.cancelledStreamIDs.contains(1)
          }
          XCTAssertTrue(
            closedAfterSendErr,
            "ws.send failure in ensureWatchStreamAndSendTarget must close and cancel watchStream #1"
          )
          let stateAfterSendErr = await client.p2OnlineState()
          XCTAssertEqual(
            stateAfterSendErr,
            .offline,
            "ws.send failure must propagate through handleWatchOpenFailure() to OnlineState.offline"
          )

          clock.advance(bySeconds: 5.0)
          let reconnected = await Pass2Wait.until(timeoutSeconds: 0.5) {
            let streams = await transport.streams(forPath: FirestoreClient.listenRPCPath)
            guard streams.count >= 2 else { return false }
            let payloads = await transport.payloads(forStreamID: streams[1].id)
            return !payloads.isEmpty
          }
          XCTAssertTrue(
            reconnected,
            "Watch stream must reconnect on stream #2 and send target 2 after ws.send failure"
          )
        }
      }

      // Subtest 3 (b): `performScheduledWatchReconnect` failing to open stream #2 while in
      // `.unknown` must immediately call `handleWatchOpenFailure()` and transition to `.offline`
      // without stalling for the 10-second `online_state_timeout`.
      do {
        let clock = AuditManualClock()
        let random = AuditFixedRandomSource(values: [0.5])
        let transport = Pass2ControllableTransport(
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

        try await withTerminatedClient(client) {
          _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
          let opened1 = await Pass2Wait.until {
            await transport.streams(forPath: FirestoreClient.listenRPCPath).count == 1
          }
          XCTAssertTrue(opened1)
          let stream1 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]

          await stream1.pushAndWaitProcessed(.message(Pass2Wire.encodeListenTargetChange(
            serializer: serializer,
            type: .add,
            targetIDs: [2]
          )))
          let onlineState = await client.p2OnlineState()
          XCTAssertEqual(onlineState, .online)

          // Fail all subsequent Watch stream opens (simulating immediate DNS/TCP failure).
          await transport.setOpenBidiHook { sid, path, _ in
            if sid >= 2, path == FirestoreClient.listenRPCPath {
              throw TransportError.connectionClosed("DNS lookup failed")
            }
          }

          // Closing stream #1 from `.online` transitions `.online -> .unknown` and schedules an
          // immediate (0s backoff) `performScheduledWatchReconnect()` attempt #2 which fails.
          await stream1.pushAndWaitProcessed(.closed(
            GRPCStatus(code: .unavailable, message: "connection dropped")
          ))

          let attempt2FailedAndScheduledBackoff = await Pass2Wait.until(timeoutSeconds: 0.5) {
            let opens = await transport.openCount(forPath: FirestoreClient.listenRPCPath)
            let hasBackoffSleep = clock.recordedSleepsNanos.contains {
              $0 >= 500_000_000 && $0 <= 2_000_000_000
            }
            return opens >= 2 && hasBackoffSleep
          }
          XCTAssertTrue(
            attempt2FailedAndScheduledBackoff,
            "Expected reconnect attempt #2 to fail and schedule backoff without 10s clock advance"
          )

          let stateAfterFailedReconnect = await client.p2OnlineState()
          XCTAssertEqual(
            stateAfterFailedReconnect,
            .offline,
            "performScheduledWatchReconnect failure must transition .unknown -> .offline at once"
          )
        }
      }
    }
  }

  // MARK: - P1-10 (RC-09): Serializer Value Semantics & Removal of DispatchSemaphore Storage

  func testP1_10_serializerValueSemanticsAndTestingHooks() async throws {
    try await withAuditTimeout(
      seconds: 2.0,
      description: "P1-10 FirestoreSerializer value semantics and ExistenceFilterTestingHooks"
    ) {
      let dbID = DatabaseID(projectID: "p2-p1-10")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // `struct FirestoreSerializer` must be a pure value type with no shared mutable reference
      // storage (`pendingListenPurposes`) embedded inside it.
      let mirror = Mirror(reflecting: serializer)
      let labels = mirror.children.compactMap(\.label)
      XCTAssertFalse(
        labels.contains("pendingListenPurposes"),
        "FirestoreSerializer must not embed PendingListenPurposeStorage; children=\(labels)"
      )
      for child in mirror.children {
        let childLabel = child.label ?? "<unnamed>"
        XCTAssertNotEqual(
          Mirror(reflecting: child.value).displayStyle,
          .class,
          "FirestoreSerializer must not hold reference-type stored property '\(childLabel)'"
        )
      }

      // Independent copies encode explicit `purpose:` identically without shared mutable state.
      let copy = serializer
      let td = TargetData(target: Target(path: ResourcePath(["items"])), targetID: 2)
      let mismatchBytes = try serializer.encodeListenAddTargetBytes(
        targetData: td,
        purpose: .existenceFilterMismatch
      )
      let listenBytes = try copy.encodeListenAddTargetBytes(targetData: td, purpose: .listen)
      let decodedMismatch = try Pass2Wire.decodeListenRequest(from: mismatchBytes)
      let decodedListen = try Pass2Wire.decodeListenRequest(from: listenBytes)
      XCTAssertEqual(decodedMismatch.labels["goog-listen-tags"], "existence-filter-mismatch")
      XCTAssertNil(decodedListen.labels["goog-listen-tags"])

      // `ExistenceFilterTestingHooks` must handle concurrent observer registration and dispatch
      // cleanly across Swift Concurrency tasks without deadlocking.
      let received = Pass2LockedBox<Int>(0)
      let token = ExistenceFilterTestingHooks.shared.addObserver { _ in
        received.withLock { $0 += 1 }
      }
      defer { ExistenceFilterTestingHooks.shared.removeObserver(token) }

      await withTaskGroup(of: Void.self) { group in
        for _ in 0 ..< 8 {
          group.addTask {
            ExistenceFilterTestingHooks.shared.notify(
              ExistenceFilterMismatchInfo(
                localCacheCount: 2,
                existenceFilterCount: 1,
                projectID: dbID.projectID,
                databaseID: dbID.databaseID,
                bloomFilter: nil,
                bloomFilterApplied: false
              )
            )
          }
        }
      }
      XCTAssertEqual(received.value, 8)
    }
  }

  // EPHEMERAL: Guardrail verifying Legacy* `DispatchSemaphore` + `Task.detached` fallbacks and
  // redundant `PendingListenPurposeStorage` are removed from `FirestoreSerializer.swift` and
  // `WatchChangeAggregator.swift` (runtime fallback only triggers on iOS 15 / macOS 11-12).
  func testP1_10_ephemeral_noDispatchSemaphoreOrPendingListenPurposeStorage() throws {
    let remoteDir = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreCore/Remote")
    let serializerSrc = try String(
      contentsOf: remoteDir.appendingPathComponent("FirestoreSerializer.swift"),
      encoding: .utf8
    )
    let aggregatorSrc = try String(
      contentsOf: remoteDir.appendingPathComponent("WatchChangeAggregator.swift"),
      encoding: .utf8
    )

    XCTAssertFalse(
      serializerSrc.contains("DispatchSemaphore"),
      "FirestoreSerializer.swift must not block cooperative threads with DispatchSemaphore"
    )
    XCTAssertFalse(
      serializerSrc.contains("Task.detached"),
      "FirestoreSerializer.swift must not bridge synchronous storage via Task.detached"
    )
    XCTAssertFalse(
      serializerSrc.contains("PendingListenPurposeStorage"),
      "Redundant PendingListenPurposeStorage must be removed from FirestoreSerializer.swift"
    )
    XCTAssertFalse(
      aggregatorSrc.contains("DispatchSemaphore"),
      "WatchChangeAggregator.swift must not block cooperative threads with DispatchSemaphore"
    )
    XCTAssertFalse(
      aggregatorSrc.contains("Task.detached"),
      "WatchChangeAggregator.swift must not bridge synchronous storage via Task.detached"
    )
  }

  // MARK: - P1-12 (RC-11): Datastore Transaction Retries, Offline Gate, & Task Cancellation

  func testP1_12_datastoreTransactionRetryAndAggregationCancellationAndOffline() async throws {
    try await withAuditTimeout(
      seconds: 3.5,
      description: "P1-12 Datastore transaction retries and RunAggregationQuery guards"
    ) {
      let dbID = DatabaseID(projectID: "p2-p1-12")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // Subtest 1 (a1): `runTransaction` retries transient `TransportError.connectionClosed` on
      // `Commit`.
      do {
        let transport = Pass2ControllableTransport()
        let attemptCount = Pass2LockedBox<Int>(0)
        await transport.setUnaryHook { path, _, _ in
          XCTAssertEqual(path, FirestoreClient.commitRPCPath)
          let attempt = attemptCount.withLock { count -> Int in
            count += 1
            return count
          }
          if attempt == 1 {
            throw TransportError.connectionClosed(
              "Network interface changed; recycling HTTP/2 connection"
            )
          }
          return (Data(), GRPCMetadata(), GRPCMetadata())
        }
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )

        try await withTerminatedClient(client) {
          await client.setSkipTransactionRetryDelays(true)
          let result: String = try await client.runTransaction(maxAttempts: 3) { tx in
            try await tx.set(
              DocumentKey(canonical: "items/tx1"),
              data: ObjectValue(stringKeyed: ["v": .integer(1)])
            )
            return "committed"
          }
          XCTAssertEqual(result, "committed")
          XCTAssertEqual(
            attemptCount.value,
            2,
            "runTransaction must retry transient TransportError.connectionClosed on Commit"
          )
        }
      }

      // Subtest 2 (a2): `runTransaction` retries transient `fetchMetadataForRPC` failure.
      do {
        let authAttempt = Pass2LockedBox<Int>(0)
        let authProvider = AuditAuthTokenProvider { _ in
          let n = authAttempt.withLock { count -> Int in
            count += 1
            return count
          }
          if n == 1 {
            throw GRPCStatus(code: .unavailable, message: "transient auth service outage")
          }
          return "fresh-token"
        }
        let transport = Pass2ControllableTransport()
        await transport.setUnaryHook { _, _, _ in
          (Data(), GRPCMetadata(), GRPCMetadata())
        }
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          authProvider: authProvider
        )

        try await withTerminatedClient(client) {
          await client.setSkipTransactionRetryDelays(true)
          let result: String = try await client.runTransaction(maxAttempts: 3) { tx in
            try await tx.set(
              DocumentKey(canonical: "items/tx2"),
              data: ObjectValue(stringKeyed: ["v": .integer(2)])
            )
            return "ok"
          }
          XCTAssertEqual(result, "ok")
          let calls = await authProvider.calls
          XCTAssertEqual(
            calls.count,
            2,
            "runTransaction must retry transient fetchMetadataForRPC failures inside its retry loop"
          )
        }
      }

      // Subtest 3 (b): `runAggregationQuery` must not open a server stream if `disableNetwork()`
      // ran while suspended in `fetchMetadataForRPC`.
      do {
        let authGate = Pass2Gate()
        let authProvider = AuditAuthTokenProvider { _ in
          await authGate.arriveAndWait()
          return "tok"
        }
        let transport = Pass2ControllableTransport()
        let aggPayload = try Pass2Wire.encodeAggregationResponse(
          serializer: serializer,
          fields: ["c": .integer(5)]
        )
        await transport.setServerStreamHook { _, _, _ in
          Pass2ControllableTransport.ServerStream(events: [
            .message(aggPayload),
            .closed(GRPCStatus(code: .ok)),
          ])
        }
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          authProvider: authProvider
        )

        try await withTerminatedClient(client, releaseGates: [authGate]) {
          let aggTask = Task {
            try await client.runAggregationQuery(
              Query(path: ResourcePath(["items"])),
              aggregates: [.count(alias: "c")]
            )
          }
          await authGate.waitForArrival()

          try await client.disableNetwork()
          authGate.release()

          do {
            let snap = try await aggTask.value
            XCTFail("Expected runAggregationQuery to fail offline, got \(snap)")
          } catch let status as GRPCStatus {
            XCTAssertEqual(status.code, .unavailable)
          }
          let serverCalls = await transport.serverStreamCalls
          XCTAssertTrue(
            serverCalls.isEmpty,
            "runAggregationQuery must not open a stream after disableNetwork() during token fetch"
          )
        }
      }

      // Subtest 4 (c): `runAggregationQuery` must throw `CancellationError` (not
      // `GRPCStatus(.unavailable)`) and cancel the underlying stream when its Task is cancelled.
      do {
        let streamOpened = Pass2Signal()
        let cancelCount = Pass2LockedBox<Int>(0)
        let transport = Pass2ControllableTransport()
        await transport.setServerStreamHook { _, _, _ in
          streamOpened.signal()
          return Pass2ControllableTransport.ServerStream(
            events: [],
            autoFinish: false,
            onCancel: { cancelCount.withLock { $0 += 1 } }
          )
        }
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )

        try await withTerminatedClient(client) {
          let aggTask = Task {
            try await client.runAggregationQuery(
              Query(path: ResourcePath(["items"])),
              aggregates: [.count(alias: "c")]
            )
          }
          await streamOpened.wait()
          try? await Task.sleep(nanoseconds: 20_000_000)

          aggTask.cancel()
          do {
            let snap = try await aggTask.value
            XCTFail("Expected CancellationError from runAggregationQuery, got \(snap)")
          } catch is CancellationError {
            // Expected.
          } catch {
            XCTFail("Expected CancellationError on Task cancellation, got \(error)")
          }
          XCTAssertGreaterThanOrEqual(
            cancelCount.value,
            1,
            "Cancelled runAggregationQuery must cancel the underlying server stream"
          )
        }
      }
    }
  }

  // MARK: - P2-09 (RC-12): WriteStream Handshake With `commit_time`

  func testP2_09_writeStreamHandshakeWithCommitTimePreservesTokenBackoffAndBatch() async throws {
    try await withAuditTimeout(
      seconds: 3.0,
      description: "P2-09 WriteStream handshake WriteResponse including commit_time"
    ) {
      let dbID = DatabaseID(projectID: "p2-p2-09")
      let serializer = FirestoreSerializer(databaseID: dbID)
      let clock = AuditManualClock()
      let random = AuditFixedRandomSource(values: [0.5])
      let transport = Pass2ControllableTransport(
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

      try await withTerminatedClient(client) {
        let completionCalled = Pass2LockedBox<Bool>(false)
        let mut = Mutation.set(
          key: DocumentKey(canonical: "items/w1"),
          data: ObjectValue(stringKeyed: ["v": .integer(1)]),
          precondition: .none,
          transforms: []
        )
        _ = try await client.write([mut]) { _ in
          completionCalled.set(true)
        }

        let opened1 = await Pass2Wait.until {
          await transport.streams(forPath: FirestoreClient.writeRPCPath).count == 1
        }
        XCTAssertTrue(opened1)
        let stream1 = await transport.streams(forPath: FirestoreClient.writeRPCPath)[0]

        // Force 60s max backoff before stream #2 opens so we can verify the handshake response
        // containing `commit_time` does NOT prematurely reset `writeBackoff`.
        await stream1.pushAndWaitProcessed(.closed(
          GRPCStatus(code: .resourceExhausted, message: "quota")
        ))
        let waitedBackoff = await clock.waitForPendingSleeps(atLeast: 1)
        XCTAssertTrue(waitedBackoff)

        clock.advance(bySeconds: 61.0)
        let opened2 = await Pass2Wait.until(timeoutSeconds: 0.5) {
          await transport.streams(forPath: FirestoreClient.writeRPCPath).count == 2
        }
        XCTAssertTrue(opened2)
        let stream2 = await transport.streams(forPath: FirestoreClient.writeRPCPath)[1]

        // Deliver a handshake `WriteResponse` that includes `commit_time` (field 4) alongside
        // `stream_token` and empty `write_results`.
        let handshakeToken = Data([0xAA, 0xBB, 0xCC])
        await stream2.pushAndWaitProcessed(.message(Pass2Wire.encodeWriteResponse(
          serializer: serializer,
          streamID: "s2",
          streamToken: handshakeToken,
          commitTime: Timestamp(seconds: 0, nanoseconds: 0),
          writeResultUpdateTimes: []
        )))

        // Wait for pipeline refill to transmit batch 1 on stream #2.
        let sentMutation = await Pass2Wait.until(timeoutSeconds: 0.5) {
          let payloads = await transport.payloads(forStreamID: stream2.id)
          return payloads.contains { data in
            (try? Pass2Wire.decodeWriteRequest(from: data).writeCount) == 1
          }
        }
        XCTAssertTrue(sentMutation, "Expected handshake completion to trigger pipeline refill")

        let storedToken = try await client.p2LastStreamToken()
        XCTAssertEqual(storedToken, handshakeToken, "Handshake streamToken must be persisted")

        let stream2Payloads = await transport.payloads(forStreamID: stream2.id)
        let mutReqs = try stream2Payloads
          .map { try Pass2Wire.decodeWriteRequest(from: $0) }
          .filter { $0.writeCount > 0 }
        XCTAssertEqual(mutReqs.first?.streamToken, handshakeToken)

        let pendingCount = try await client.p2PendingBatchCount()
        XCTAssertEqual(pendingCount, 1, "Handshake WriteResponse must not pop/ack batch 1")
        XCTAssertFalse(completionCalled.value, "Handshake WriteResponse must not complete batch 1")

        let backoffBase = await client.p2WriteBackoffBase()
        XCTAssertGreaterThan(
          backoffBase,
          0.0,
          "Handshake WriteResponse with commit_time must not reset writeBackoff before ack"
        )
      }
    }
  }

  // MARK: - P2-11 (RC-14): Remote Document Decoders Reject Missing `update_time` & `read_time`

  func testP2_11_remoteDecodersRejectMissingUpdateTimeAndReadTime() throws {
    let dbID = DatabaseID(projectID: "p2-p2-11")
    let serializer = FirestoreSerializer(databaseID: dbID)
    let key = DocumentKey(canonical: "items/doc1")
    let data = ObjectValue(stringKeyed: ["a": .integer(1)])
    let validTime = Timestamp(seconds: 123, nanoseconds: 456)

    // 1. Watch `DocumentChange` with missing `update_time` (field 4 absent) must throw.
    let watchMissingUpdateTime = try Pass2Wire.encodeListenDocumentChange(
      serializer: serializer,
      key: key,
      data: data,
      updateTime: nil,
      updatedTargets: [2]
    )
    XCTAssertThrowsError(
      try serializer.decodeListenResponseBytes(watchMissingUpdateTime),
      "Watch DocumentChange missing Document.update_time must throw SerializerError.invalidProto"
    ) { error in
      guard case SerializerError.invalidProto = error else {
        XCTFail("Expected SerializerError.invalidProto, got \(error)")
        return
      }
    }

    // 2. `BatchGetDocuments` `found` with missing `update_time` must throw (even with `read_time`).
    let batchGetFoundMissingUpdate = try Pass2Wire.encodeBatchGetFoundResponse(
      serializer: serializer,
      key: key,
      data: data,
      updateTime: nil,
      readTime: validTime
    )
    XCTAssertThrowsError(
      try serializer.decodeBatchGetDocumentResult(batchGetFoundMissingUpdate),
      "BatchGetDocuments found response missing update_time must throw SerializerError.invalidProto"
    ) { error in
      guard case SerializerError.invalidProto = error else {
        XCTFail("Expected SerializerError.invalidProto, got \(error)")
        return
      }
    }
    XCTAssertThrowsError(
      try serializer.decodeBatchGetDocumentsResponseBytes(batchGetFoundMissingUpdate),
      "decodeBatchGetDocumentsResponseBytes must reject found document missing update_time"
    )

    // 3. `BatchGetDocuments` `missing` with missing `read_time` must throw.
    let batchGetMissingNoReadTime = Pass2Wire.encodeBatchGetMissingResponse(
      serializer: serializer,
      key: key,
      readTime: nil
    )
    XCTAssertThrowsError(
      try serializer.decodeBatchGetDocumentResult(batchGetMissingNoReadTime),
      "BatchGetDocuments missing response without read_time must throw SerializerError.invalidProto"
    ) { error in
      guard case SerializerError.invalidProto = error else {
        XCTFail("Expected SerializerError.invalidProto, got \(error)")
        return
      }
    }

    // Positive controls: valid remote timestamps and local `Write.update` (which omits
    // output-only `update_time`) must continue decoding cleanly.
    let validWatch = try Pass2Wire.encodeListenDocumentChange(
      serializer: serializer,
      key: key,
      data: data,
      updateTime: validTime,
      updatedTargets: [2]
    )
    XCTAssertNotNil(try serializer.decodeListenResponseBytes(validWatch))

    let validFound = try Pass2Wire.encodeBatchGetFoundResponse(
      serializer: serializer,
      key: key,
      data: data,
      updateTime: validTime,
      readTime: validTime
    )
    let decodedFound = try serializer.decodeBatchGetDocumentResult(validFound)
    XCTAssertEqual(decodedFound?.version, validTime)

    let validMissing = Pass2Wire.encodeBatchGetMissingResponse(
      serializer: serializer,
      key: key,
      readTime: validTime
    )
    let decodedMissing = try serializer.decodeBatchGetDocumentResult(validMissing)
    XCTAssertEqual(decodedMissing?.state, .noDocument)
    XCTAssertEqual(decodedMissing?.version, validTime)

    let mutBytes = try serializer.encodeMutationBytes(
      .set(key: key, data: data, precondition: .none, transforms: [])
    )
    XCTAssertEqual(
      try serializer.decodeMutationBytes(mutBytes),
      .set(key: key, data: data, precondition: .none, transforms: [])
    )
  }

  // MARK: - P2-12 (RC-15): Stream Lifecycle Parity Gaps

  func testP2_12_streamLifecycleParityGaps() async throws {
    try await withAuditTimeout(
      seconds: 4.0,
      description: "P2-12 idle write error, writeAndWait cancel, wall-clock jump, open error codes"
    ) {
      let dbID = DatabaseID(projectID: "p2-p2-12")
      let serializer = FirestoreSerializer(databaseID: dbID)

      // Subtest 1 (a): Idle write-stream error (0 pending mutations) must not schedule reconnect
      // or advance `writeBackoff`.
      do {
        let clock = AuditManualClock()
        let random = AuditFixedRandomSource(values: [0.5])
        let transport = Pass2ControllableTransport(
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

        try await withTerminatedClient(client) {
          let mut = Mutation.set(
            key: DocumentKey(canonical: "items/idle"),
            data: ObjectValue(stringKeyed: ["v": .integer(1)]),
            precondition: .none,
            transforms: []
          )
          _ = try await client.write([mut])
          let opened = await Pass2Wait.until {
            await transport.streams(forPath: FirestoreClient.writeRPCPath).count == 1
          }
          XCTAssertTrue(opened)
          let stream1 = await transport.streams(forPath: FirestoreClient.writeRPCPath)[0]

          await stream1.pushAndWaitProcessed(.message(Pass2Wire.encodeWriteResponse(
            serializer: serializer,
            streamID: "s1",
            streamToken: Data([0x01]),
            commitTime: Timestamp(seconds: 10, nanoseconds: 0),
            writeResultUpdateTimes: [Timestamp(seconds: 10, nanoseconds: 0)]
          )))
          let pendingAfterAck = try await client.p2PendingBatchCount()
          XCTAssertEqual(pendingAfterAck, 0)

          // Close the idle write stream with an error while 0 pending mutations exist.
          await stream1.pushAndWaitProcessed(.closed(
            GRPCStatus(code: .unavailable, message: "idle stream reset")
          ))

          let hasReconnect = await client.p2HasWriteReconnectTask()
          let backoffBase = await client.p2WriteBackoffBase()
          XCTAssertFalse(
            hasReconnect,
            "Idle write-stream error with 0 pending mutations must not schedule writeReconnectTask"
          )
          XCTAssertEqual(
            backoffBase,
            0.0,
            "Idle write-stream error with 0 pending mutations must not advance writeBackoff"
          )
        }
      }

      // Subtest 2 (b): `writeAndWait` cancels cleanly with `CancellationError` when its Task is
      // cancelled offline, while keeping the mutation persisted locally.
      do {
        let transport = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport
        )

        try await withTerminatedClient(client) {
          try await client.disableNetwork()
          let mut = Mutation.set(
            key: DocumentKey(canonical: "items/offline-write"),
            data: ObjectValue(stringKeyed: ["v": .integer(42)]),
            precondition: .none,
            transforms: []
          )
          let writeTask = Task {
            try await client.writeAndWait([mut])
          }

          let suspendedOnWaiter = await Pass2Wait.until {
            let pending = (try? await client.p2PendingBatchCount()) ?? 0
            let hasWaiter = await client.p2HasUserWriteWaiters()
            return pending == 1 && hasWaiter
          }
          XCTAssertTrue(suspendedOnWaiter)

          writeTask.cancel()
          try await withAuditTimeout(
            seconds: 0.6,
            description: "writeAndWait must cancel promptly offline"
          ) {
            do {
              try await writeTask.value
              XCTFail("Expected CancellationError from cancelled offline writeAndWait")
            } catch is CancellationError {
              // Expected.
            }
          }

          let stillHasWaiter = await client.p2HasUserWriteWaiters()
          let stillPersisted = try await client.p2PendingBatchCount()
          XCTAssertFalse(stillHasWaiter, "Cancelled writeAndWait must clean up userWriteWaiters")
          XCTAssertEqual(
            stillPersisted,
            1,
            "Cancelled writeAndWait must preserve the local mutation batch in mutationQueue"
          )
        }
      }

      // Subtest 3 (c): Forward wall-clock jump >= 10s right after stream open must NOT mark the
      // stream healthy and skip token invalidation on immediate UNAUTHENTICATED (Watch & Write).
      do {
        let wallClock = Pass2WallClockJumpClock()
        let authProvider = AuditAuthTokenProvider(token: "expired-tok")
        let appCheckProvider = AuditAppCheckTokenProvider(token: "expired-ac")
        let transport = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: true,
          supportsAutoReconnect: false
        )
        let client = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport,
          clock: wallClock,
          authProvider: authProvider,
          appCheckProvider: appCheckProvider
        )

        try await withTerminatedClient(client) {
          // Watch stream immediate UNAUTHENTICATED after +60s wall-clock jump.
          _ = try await client.listen(to: Query(path: ResourcePath(["items"])))
          let watch1 = await transport.streams(forPath: FirestoreClient.listenRPCPath)[0]
          wallClock.jumpWallClockForward(bySeconds: 60.0)
          await watch1.pushAndWaitProcessed(.closed(
            GRPCStatus(code: .unauthenticated, message: "clock jump auth fail")
          ))

          let watchAuthInv = await authProvider.invalidateCount
          let watchAppCheckInv = await appCheckProvider.invalidateCount
          XCTAssertEqual(
            watchAuthInv,
            1,
            "Wall-clock jump must not skip Auth invalidation on immediate Watch UNAUTHENTICATED"
          )
          XCTAssertEqual(
            watchAppCheckInv,
            1,
            "Wall-clock jump must not skip AppCheck invalidation on immediate Watch UNAUTHENTICATED"
          )

          // Write stream immediate UNAUTHENTICATED after +60s wall-clock jump.
          let mut = Mutation.set(
            key: DocumentKey(canonical: "items/clock"),
            data: ObjectValue(stringKeyed: ["v": .integer(1)]),
            precondition: .none,
            transforms: []
          )
          _ = try await client.write([mut])
          let write1 = await transport.streams(forPath: FirestoreClient.writeRPCPath)[0]
          wallClock.jumpWallClockForward(bySeconds: 60.0)
          await write1.pushAndWaitProcessed(.closed(
            GRPCStatus(code: .unauthenticated, message: "clock jump write auth fail")
          ))

          let writeAuthInv = await authProvider.invalidateCount
          let writeAppCheckInv = await appCheckProvider.invalidateCount
          XCTAssertEqual(
            writeAuthInv,
            2,
            "Wall-clock jump must not skip Auth invalidation on immediate Write UNAUTHENTICATED"
          )
          XCTAssertEqual(
            writeAppCheckInv,
            2,
            "Wall-clock jump must not skip AppCheck invalidation on immediate Write UNAUTHENTICATED"
          )
        }
      }

      // Subtest 4 (d): Stream-open `GRPCStatus(.unauthenticated)` invalidates tokens and
      // `GRPCStatus(.resourceExhausted)` calls `resetToMax()` for both Watch and Write streams.
      do {
        // Watch stream-open UNAUTHENTICATED
        let clock1 = AuditManualClock()
        let auth1 = AuditAuthTokenProvider(token: "tok")
        let appCheck1 = AuditAppCheckTokenProvider(token: "ac")
        let transport1 = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: true
        )
        await transport1.setOpenBidiHook { _, path, _ in
          if path == FirestoreClient.listenRPCPath {
            throw GRPCStatus(code: .unauthenticated, message: "open auth denied")
          }
        }
        let client1 = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport1,
          clock: clock1,
          random: AuditFixedRandomSource(values: [0.5]),
          authProvider: auth1,
          appCheckProvider: appCheck1
        )
        try await withTerminatedClient(client1) {
          _ = try await client1.listen(to: Query(path: ResourcePath(["items"])))
          let settled = await Pass2Wait.until(timeoutSeconds: 0.5) {
            await client1.p2HasWatchReconnectTask()
              && clock1.recordedSleepsNanos.contains(where: { $0 != 10_000_000_000 })
          }
          XCTAssertTrue(settled)
          let authInv = await auth1.invalidateCount
          let appCheckInv = await appCheck1.invalidateCount
          XCTAssertGreaterThanOrEqual(
            authInv,
            1,
            "Watch open GRPCStatus(.unauthenticated) must invalidate Auth token"
          )
          XCTAssertGreaterThanOrEqual(
            appCheckInv,
            1,
            "Watch open GRPCStatus(.unauthenticated) must invalidate AppCheck token"
          )
        }

        // Watch stream-open RESOURCE_EXHAUSTED
        let clock2 = AuditManualClock()
        let transport2 = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: false,
          supportsAutoReconnect: true
        )
        await transport2.setOpenBidiHook { _, path, _ in
          if path == FirestoreClient.listenRPCPath {
            throw GRPCStatus(code: .resourceExhausted, message: "open quota exceeded")
          }
        }
        let client2 = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport2,
          clock: clock2,
          random: AuditFixedRandomSource(values: [0.5])
        )
        try await withTerminatedClient(client2) {
          _ = try await client2.listen(to: Query(path: ResourcePath(["items"])))
          let settled = await Pass2Wait.until(timeoutSeconds: 0.5) {
            await client2.p2HasWatchReconnectTask()
              && clock2.recordedSleepsNanos.contains(where: { $0 != 10_000_000_000 })
          }
          XCTAssertTrue(settled)
          let sleeps = clock2.recordedSleepsNanos
          let hasMaxBackoffSleep = sleeps.contains { $0 >= 30_000_000_000 }
          XCTAssertTrue(
            hasMaxBackoffSleep,
            "Watch open RESOURCE_EXHAUSTED must trigger 60s resetToMax() backoff; sleeps=\(sleeps)"
          )
        }

        // Write stream-open UNAUTHENTICATED
        let clock3 = AuditManualClock()
        let auth3 = AuditAuthTokenProvider(token: "tok")
        let appCheck3 = AuditAppCheckTokenProvider(token: "ac")
        let transport3 = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: true,
          supportsAutoReconnect: true
        )
        await transport3.setOpenBidiHook { _, path, _ in
          if path == FirestoreClient.writeRPCPath {
            throw GRPCStatus(code: .unauthenticated, message: "write open auth denied")
          }
        }
        let client3 = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport3,
          clock: clock3,
          random: AuditFixedRandomSource(values: [0.5]),
          authProvider: auth3,
          appCheckProvider: appCheck3
        )
        try await withTerminatedClient(client3) {
          let mut = Mutation.set(
            key: DocumentKey(canonical: "items/wu"),
            data: ObjectValue(stringKeyed: ["v": .integer(1)]),
            precondition: .none,
            transforms: []
          )
          _ = try await client3.write([mut])
          let settled = await Pass2Wait.until(timeoutSeconds: 0.5) {
            await client3.p2HasWriteReconnectTask() && clock3.pendingSleepCount >= 1
          }
          XCTAssertTrue(settled)
          let authInv = await auth3.invalidateCount
          let appCheckInv = await appCheck3.invalidateCount
          XCTAssertGreaterThanOrEqual(
            authInv,
            1,
            "Write open GRPCStatus(.unauthenticated) must invalidate Auth token"
          )
          XCTAssertGreaterThanOrEqual(
            appCheckInv,
            1,
            "Write open GRPCStatus(.unauthenticated) must invalidate AppCheck token"
          )
        }

        // Write stream-open RESOURCE_EXHAUSTED
        let clock4 = AuditManualClock()
        let transport4 = Pass2ControllableTransport(
          requiresWriteStreamHandshakeAck: true,
          supportsAutoReconnect: true
        )
        await transport4.setOpenBidiHook { _, path, _ in
          if path == FirestoreClient.writeRPCPath {
            throw GRPCStatus(code: .resourceExhausted, message: "write open quota exceeded")
          }
        }
        let client4 = try FirestoreClient(
          databaseID: dbID,
          persistenceMode: .memory(eagerGC: false),
          transport: transport4,
          clock: clock4,
          random: AuditFixedRandomSource(values: [0.5])
        )
        try await withTerminatedClient(client4) {
          let mut = Mutation.set(
            key: DocumentKey(canonical: "items/wre"),
            data: ObjectValue(stringKeyed: ["v": .integer(1)]),
            precondition: .none,
            transforms: []
          )
          _ = try await client4.write([mut])
          let settled = await Pass2Wait.until(timeoutSeconds: 0.5) {
            await client4.p2HasWriteReconnectTask() && clock4.pendingSleepCount >= 1
          }
          XCTAssertTrue(settled)
          let sleeps = clock4.recordedSleepsNanos
          let hasMaxBackoffSleep = sleeps.contains { $0 >= 30_000_000_000 }
          XCTAssertTrue(
            hasMaxBackoffSleep,
            "Write open RESOURCE_EXHAUSTED must trigger 60s resetToMax() backoff; sleeps=\(sleeps)"
          )
        }
      }
    }
  }

  // MARK: - P3-07 (RC-16, Non-Pipeline): Transaction Lookup Key Check & Dead Code / Provenance

  func testP3_07_lookupForTransactionRejectsUnexpectedKeyOmittingRequestedKey() async throws {
    try await withAuditTimeout(
      seconds: 2.5,
      description: "P3-07 lookupForTransaction rejects unexpected key omitting requested key"
    ) {
      let dbID = DatabaseID(projectID: "p2-p3-07")
      let serializer = FirestoreSerializer(databaseID: dbID)
      let requestedKey = DocumentKey(canonical: "items/requested")
      let unexpectedKey = DocumentKey(canonical: "items/unexpected")
      let unexpectedPayload = try Pass2Wire.encodeBatchGetFoundResponse(
        serializer: serializer,
        key: unexpectedKey,
        data: ObjectValue(stringKeyed: ["x": .integer(99)]),
        updateTime: Timestamp(seconds: 25, nanoseconds: 0),
        readTime: Timestamp(seconds: 25, nanoseconds: 0)
      )

      let transport = Pass2ControllableTransport()
      await transport.setServerStreamHook { path, _, _ in
        XCTAssertEqual(path, FirestoreClient.batchGetRPCPath)
        return Pass2ControllableTransport.ServerStream(events: [
          .message(unexpectedPayload),
          .closed(GRPCStatus(code: .ok)),
        ])
      }
      let client = try FirestoreClient(
        databaseID: dbID,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )

      try await withTerminatedClient(client) {
        await client.setSkipTransactionRetryDelays(true)
        do {
          let docs: [MutableDocument] = try await client.runTransaction(maxAttempts: 1) { tx in
            try await tx.lookup([requestedKey])
          }
          XCTFail(
            "lookupForTransaction must reject unexpected key omitting requested key, got \(docs)"
          )
        } catch let status as GRPCStatus {
          XCTAssertNotEqual(status.code, .ok)
        }
      }
    }
  }

  // EPHEMERAL: Static hygiene check for P3-07 (non-Pipeline): dead `needsWritePipelineRefill`,
  // `WatchChangeAggregator` C++ provenance (`remote_event`), and stale `(fixes P0-08)` tag.
  func testP3_07_ephemeral_deadCodeAndProvenanceHygiene() throws {
    let remoteDir = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreCore/Remote")
    let onlineTrackerSrc = try String(
      contentsOf: remoteDir.appendingPathComponent("OnlineStateTracker.swift"),
      encoding: .utf8
    )
    let writeStreamSrc = try String(
      contentsOf: remoteDir.appendingPathComponent("WriteStream.swift"),
      encoding: .utf8
    )
    let aggregatorSrc = try String(
      contentsOf: remoteDir.appendingPathComponent("WatchChangeAggregator.swift"),
      encoding: .utf8
    )

    XCTAssertFalse(
      onlineTrackerSrc.contains("needsWritePipelineRefill"),
      "Dead `needsWritePipelineRefill` must be removed from OnlineStateTracker.swift"
    )
    XCTAssertFalse(
      writeStreamSrc.contains("needsWritePipelineRefill"),
      "Dead write-only property `needsWritePipelineRefill` must be removed from WriteStream.swift"
    )
    XCTAssertFalse(
      onlineTrackerSrc.contains("(fixes P0-08)"),
      "Stale audit ticket tag `(fixes P0-08)` must be removed from OnlineStateTracker.swift"
    )
    XCTAssertTrue(
      aggregatorSrc.contains("remote_event"),
      "WatchChangeAggregator.swift C++ provenance must reference `remote_event.{h,cc}`"
    )
    XCTAssertFalse(
      aggregatorSrc.contains("watch_change_aggregator"),
      "WatchChangeAggregator.swift must not cite non-existent C++ file `watch_change_aggregator`"
    )
    XCTAssertFalse(
      aggregatorSrc.contains("target_state"),
      "WatchChangeAggregator.swift must not cite non-existent C++ file `target_state`"
    )
  }

  // MARK: - P3-08 (RC-17): BloomFilter & ProtobufWireCodec Unsafe Pointer Hygiene

  // EPHEMERAL: Static pointer-safety hygiene check verifying `BloomFilter.swift` drops redundant
  // `bindMemory` and all `withUnsafe*` closures in `BloomFilter.swift` & `ProtobufWireCodec.swift`
  // carry nearby `// SAFETY:` comments.
  func testP3_08_ephemeral_bloomFilterAndProtobufWireCodecSafetyHygiene() throws {
    let remoteDir = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreCore/Remote")
    let bloomSrc = try String(
      contentsOf: remoteDir.appendingPathComponent("BloomFilter.swift"),
      encoding: .utf8
    )
    let wireCodecSrc = try String(
      contentsOf: remoteDir.appendingPathComponent("ProtobufWireCodec.swift"),
      encoding: .utf8
    )

    XCTAssertFalse(
      bloomSrc.contains("bindMemory"),
      "BloomFilter.swift should index UnsafeRawBufferPointer directly without bindMemory"
    )

    let unsafeMarkers = [
      "withUnsafeBytes",
      "withUnsafeMutableBytes",
      "withUnsafeBufferPointer",
      "withUnsafeMutableBufferPointer",
    ]

    for (fileName, source) in [
      ("BloomFilter.swift", bloomSrc),
      ("ProtobufWireCodec.swift", wireCodecSrc),
    ] {
      let lines = source.components(separatedBy: .newlines)
      for (idx, line) in lines.enumerated() {
        let hasUnsafeCall = unsafeMarkers.contains { line.contains($0) }
        guard hasUnsafeCall else { continue }
        let start = max(0, idx - 3)
        let end = min(lines.count - 1, idx + 3)
        let windowHasSafety = (start ... end).contains { lines[$0].contains("// SAFETY:") }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        XCTAssertTrue(
          windowHasSafety,
          "\(fileName):\(idx + 1) missing nearby // SAFETY: comment for unsafe closure: \(trimmed)"
        )
      }
    }

    // Behavioral sanity check ensuring `BloomFilter` matching still works without `bindMemory`.
    let allOnes = try BloomFilter(bitmap: Data([0xFF, 0xFF]), padding: 0, hashCount: 3)
    XCTAssertTrue(allOnes.mightContain("projects/p/databases/(default)/documents/items/doc1"))
    let allZeros = try BloomFilter(bitmap: Data([0x00, 0x00]), padding: 0, hashCount: 3)
    XCTAssertFalse(allZeros.mightContain("projects/p/databases/(default)/documents/items/doc1"))
  }
}
