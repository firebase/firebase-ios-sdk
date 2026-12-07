// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/write_stream.{h,cc}, stream.{h,cc}
//   Android: firebase-firestore/.../remote/WriteStream.java, AbstractStream.java
//   Web:     packages/firestore/src/remote/persistent_stream.ts (`PersistentWriteStream`)
// Swift divergence: actor-isolated extension on `FirestoreClient` enforcing the 10-batch
// in-flight pipeline cap and strict handshake `stream_token` sequencing across `await` points.

import FirestoreTransport
import Foundation

extension FirestoreClient {
  private static let writeHealthyThresholdSeconds: TimeInterval = 10.0
  private static let writeIdleTimeoutNanoseconds: UInt64 = 60_000_000_000

  /// Normalizes a `Date` into a valid `Timestamp` whose nanoseconds stay in `0..<1_000_000_000`,
  /// including pre-1970 clocks and sub-nanosecond rounding boundaries (matching `FIRTimestamp.m`).
  private static func timestampFromDate(_ date: Date) -> Timestamp {
    let interval = date.timeIntervalSince1970
    var seconds = Int64(floor(interval))
    var nanos = Int32(((interval - Double(seconds)) * 1_000_000_000.0).rounded())
    if nanos >= 1_000_000_000 {
      seconds += 1
      nanos = 0
    } else if nanos < 0 {
      seconds -= 1
      nanos += 1_000_000_000
    }
    return Timestamp(seconds: seconds, nanoseconds: nanos)
  }

  // MARK: - Pending Writes Waiters & Public Write APIs

  public func waitForPendingWrites(_ completion: @escaping @Sendable () -> Void) async throws {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    if let lastBatchID = try localStore.mutationQueue.highestPendingBatchID() {
      let waiterID = nextListenerToken
      nextListenerToken += 1
      pendingWritesWaiters[lastBatchID, default: []].append(
        PendingWritesWaiter(id: waiterID) { _ in completion() }
      )
    } else {
      completion()
    }
  }

  public func registerPendingWritesWaiter(_ completion: @escaping @Sendable (GRPCStatus?)
    -> Void) async throws {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    if let lastBatchID = try localStore.mutationQueue.highestPendingBatchID() {
      let waiterID = nextListenerToken
      nextListenerToken += 1
      pendingWritesWaiters[lastBatchID, default: []].append(
        PendingWritesWaiter(id: waiterID) { result in
          switch result {
          case .success:
            completion(nil)
          case let .failure(error):
            if let status = error as? GRPCStatus {
              completion(status)
            } else {
              completion(GRPCStatus(code: .failedPrecondition, message: "\(error)"))
            }
          }
        }
      )
    } else {
      completion(nil)
    }
  }

  public func waitForPendingWrites() async throws {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    try Task.checkCancellation()
    guard let lastBatchID = try localStore.mutationQueue.highestPendingBatchID() else { return }
    let waiterID = nextListenerToken
    nextListenerToken += 1
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
        if isTerminated {
          cont
            .resume(throwing: EngineError
              .failedPrecondition("The client has already been terminated."))
          return
        }
        if Task.isCancelled {
          cont.resume(throwing: CancellationError())
          return
        }
        pendingWritesWaiters[lastBatchID, default: []].append(
          PendingWritesWaiter(id: waiterID) { result in
            cont.resume(with: result)
          }
        )
      }
    } onCancel: {
      Task {
        await self.cancelPendingWritesWaiter(batchID: lastBatchID, waiterID: waiterID)
      }
    }
  }

  private func cancelPendingWritesWaiter(batchID: Int32, waiterID: Int32) {
    guard var list = pendingWritesWaiters[batchID],
          let idx = list.firstIndex(where: { $0.id == waiterID })
    else {
      return
    }
    let waiter = list.remove(at: idx)
    if list.isEmpty {
      pendingWritesWaiters.removeValue(forKey: batchID)
    } else {
      pendingWritesWaiters[batchID] = list
    }
    waiter.onComplete(.failure(CancellationError()))
  }

  /// Writes mutations locally and suspends until the server acknowledges or rejects the batch.
  public func writeAndWait(_ mutations: [Mutation]) async throws {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    let writeTime = Self.timestampFromDate(clock.now())
    let (batchID, updatedDocs) = try localStore.writeLocallyReturningChanges(
      mutations, writeTime: writeTime
    )
    let currentUser = localStore.currentUser
    let key = UserBatchKey(user: currentUser, batchID: batchID)
    sessionWriteBatchIDs[currentUser, default: []].insert(batchID)
    remoteState.pendingWriteAndWaitKeys.insert(key)

    if !queryViewsByCanonical.isEmpty {
      await emitLocalDocChanges(updatedDocs)
    }

    if networkEnabled {
      if transport.supportsAutoReconnect {
        Task { [weak self] in
          await self?.fillWritePipelineInBackground()
        }
      } else {
        do {
          try await fillWritePipeline()
        } catch {
          remoteState.pendingWriteAndWaitKeys.remove(key)
          remoteState.userEarlyWriteResults.removeValue(forKey: key)
          throw error
        }
      }
    }

    // The server ack or rejection may have arrived while awaiting `emitLocalDocChanges` or
    // `fillWritePipeline`, so check `userEarlyWriteResults` before storing the continuation.
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
      if let early = remoteState.userEarlyWriteResults.removeValue(forKey: key) {
        remoteState.pendingWriteAndWaitKeys.remove(key)
        if let err = early, err.code != .ok {
          cont.resume(throwing: err)
        } else {
          cont.resume()
        }
        return
      }
      if isTerminated {
        remoteState.pendingWriteAndWaitKeys.remove(key)
        cont.resume(throwing: EngineError.failedPrecondition("Engine terminated"))
        return
      }
      remoteState.userWriteWaiters[key] = cont
    }
  }

  private func completeWrite(for key: UserBatchKey, status: GRPCStatus?) {
    remoteState.userWriteCompletions.removeValue(forKey: key)?(status)
    if let cont = remoteState.userWriteWaiters.removeValue(forKey: key) {
      remoteState.pendingWriteAndWaitKeys.remove(key)
      if let status, status.code != .ok {
        cont.resume(throwing: status)
      } else {
        cont.resume()
      }
    } else if remoteState.pendingWriteAndWaitKeys.contains(key) {
      remoteState.userEarlyWriteResults[key] = status
    }
  }

  public func write(_ mutations: [Mutation],
                    completion: (@Sendable (GRPCStatus?) -> Void)? = nil) async throws -> Int32 {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    let writeTime = Self.timestampFromDate(clock.now())
    let (batchID, updatedDocs) = try localStore.writeLocallyReturningChanges(
      mutations, writeTime: writeTime
    )
    let currentUser = localStore.currentUser
    let key = UserBatchKey(user: currentUser, batchID: batchID)
    sessionWriteBatchIDs[currentUser, default: []].insert(batchID)
    if let completion {
      remoteState.userWriteCompletions[key] = completion
    }

    if !queryViewsByCanonical.isEmpty {
      await emitLocalDocChanges(updatedDocs)
    }

    if networkEnabled {
      if transport.supportsAutoReconnect {
        Task { [weak self] in
          await self?.fillWritePipelineInBackground()
        }
      } else {
        try await fillWritePipeline()
      }
    }
    return batchID
  }

  // MARK: - WriteStream Pipeline & Event Handling

  func fillWritePipelineInBackground() async {
    guard !isTerminated, networkEnabled else { return }
    do {
      try await fillWritePipeline()
    } catch {
      guard !isTerminated, networkEnabled else { return }
      let hasPending = (try? localStore.mutationQueue.hasPendingMutations()) == true
      if hasPending, writeReconnectTask == nil {
        scheduleWriteReconnect()
      }
    }
  }

  func fillWritePipeline() async throws {
    guard !isTerminated, networkEnabled else { return }
    let gen = userGeneration
    let availableSlots = max(0, Self.maxPendingWrites - inFlightBatchIDs.count)
    guard availableSlots > 0 else { return }
    let lastQueuedBatchID = inFlightBatchIDs.last ?? -1
    let initialBatches = try localStore.mutationQueue.nextMutationBatches(
      after: lastQueuedBatchID,
      limit: 1
    )
    guard !initialBatches.isEmpty else {
      scheduleWriteIdleTimerIfNeeded()
      return
    }

    cancelWriteIdleTimer()

    if writeStream == nil {
      try await ensureWriteStreamOpen(expectedUserGeneration: gen)
    }

    // Production `firestore.googleapis.com` requires waiting for the handshake `WriteResponse`
    // and echoing its `stream_token` before sending mutation batches.
    guard !isTerminated, gen == userGeneration, networkEnabled else { return }
    guard writeStreamHandshakeComplete, writeStream != nil else { return }
    let streamGen = remoteState.writeStreamGeneration

    if remoteState.activeWriteSendStreamGen == streamGen {
      remoteState.needsWritePipelineRefill = true
      return
    }
    remoteState.activeWriteSendStreamGen = streamGen
    defer {
      if remoteState.activeWriteSendStreamGen == streamGen {
        remoteState.activeWriteSendStreamGen = nil
      }
    }

    while !isTerminated,
          networkEnabled,
          gen == userGeneration,
          writeStreamHandshakeComplete,
          remoteState.writeStreamGeneration == streamGen,
          let currentWS = writeStream,
          inFlightBatchIDs.count < Self.maxPendingWrites {
      remoteState.needsWritePipelineRefill = false
      let afterBatchID = inFlightBatchIDs.last ?? -1
      let nextBatches = try localStore.mutationQueue.nextMutationBatches(
        after: afterBatchID,
        limit: 1
      )
      guard let batch = nextBatches.first else {
        break
      }
      if inFlightBatchIDs.contains(batch.batchID) {
        break
      }
      let streamToken = (try? localStore.mutationQueue.lastStreamToken()) ?? Data()
      inFlightBatchIDs.append(batch.batchID)
      writeStreamRequestCount += 1
      let reqBytes = try serializer.encodeWriteMutationsBytes(
        mutations: batch.mutations,
        streamToken: streamToken
      )
      do {
        try await currentWS.send(reqBytes)
      } catch {
        if remoteState.writeStreamGeneration == streamGen {
          await closeWriteStream(countStop: false)
        }
        throw error
      }
    }
  }

  private func ensureWriteStreamOpen(expectedUserGeneration gen: Int) async throws {
    if let existingOpen = remoteState.writeOpenTask, remoteState.writeOpenTaskUserGen == gen {
      try await existingOpen.value
      return
    }
    let openTask = Task<Void, any Error> {
      try await self.openWriteStreamAndSendHandshake(expectedUserGeneration: gen)
    }
    remoteState.writeOpenTask = openTask
    remoteState.writeOpenTaskUserGen = gen
    do {
      try await openTask.value
    } catch {
      if remoteState.writeOpenTask == openTask {
        remoteState.writeOpenTask = nil
      }
      throw error
    }
    if remoteState.writeOpenTask == openTask {
      remoteState.writeOpenTask = nil
    }
  }

  private func openWriteStreamAndSendHandshake(expectedUserGeneration gen: Int) async throws {
    guard !isTerminated, gen == userGeneration, networkEnabled, writeStream == nil else { return }
    guard let md = try await fetchCurrentMetadata(expectedGeneration: gen) else { return }
    let stream = try await transport.openBidiStream(path: Self.writeRPCPath, metadata: md)
    // Re-check lifecycle state after suspending across token fetch and stream open, cancelling the
    // stream if terminated, user changed, network disabled, or another open completed first.
    guard !isTerminated, gen == userGeneration, networkEnabled else {
      await stream.cancel()
      return
    }
    if writeStream != nil {
      await stream.cancel()
      return
    }
    remoteState.writeStreamGeneration &+= 1
    let streamGen = remoteState.writeStreamGeneration
    writeStream = stream
    writeStreamHandshakeComplete = !transport.requiresWriteStreamHandshakeAck
    let now = clock.now()
    remoteState.writeStreamOpenedAt = now
    writeBackoff.markAttempt(now: now)
    writeReaderTask = Task { [weak self] in
      for await ev in stream.incoming {
        await self?.handleWriteEvent(ev, streamGeneration: streamGen, userGeneration: gen)
      }
    }
    writeStreamRequestCount += 1
    do {
      try await stream.send(serializer.encodeWriteHandshakeBytes())
    } catch {
      if remoteState.writeStreamGeneration == streamGen {
        await closeWriteStream(countStop: false)
      }
      throw error
    }
  }

  func handleWriteEvent(
    _ event: TransportEvent,
    streamGeneration: UInt64,
    userGeneration expectedUserGen: Int
  ) async {
    guard !isTerminated,
          streamGeneration == remoteState.writeStreamGeneration,
          expectedUserGen == userGeneration
    else {
      return
    }
    switch event {
    case .initialHeaders:
      break
    case let .message(bytes):
      await handleWriteMessage(bytes)
    case let .closed(status):
      await handleWriteStreamClosed(status, cancelReader: false)
    }
  }

  private func handleWriteMessage(_ bytes: Data) async {
    let resp: DecodedWriteResponse
    do {
      resp = try serializer.decodeWriteResponseBytes(bytes)
    } catch {
      await handleWriteStreamClosed(
        GRPCStatus(code: .internal, message: "Failed to decode WriteResponse: \(error)"),
        cancelReader: true
      )
      return
    }
    let isHandshakeOnly = resp.writeResults.isEmpty && resp.commitTime == nil
    if isHandshakeOnly && !resp.streamToken.isEmpty {
      try? localStore.mutationQueue.setLastStreamToken(resp.streamToken)
    }
    if !writeStreamHandshakeComplete {
      writeStreamHandshakeComplete = true
      // Trigger pipeline refill asynchronously so `writeReaderTask` stays free to read
      // subsequent `WriteResponse` frames while outbound `ws.send` awaits flow control.
      if transport.requiresWriteStreamHandshakeAck || transport.supportsAutoReconnect {
        Task { [weak self] in
          await self?.refillWritePipelineAfterMessage()
        }
      } else {
        try? await fillWritePipeline()
      }
      // Do not reset backoff on the handshake response alone; a failing mutation batch can
      // still fail after handshake and must honor exponential backoff (`write_stream.cc:143-152`).
      if isHandshakeOnly { return }
    }
    if isHandshakeOnly { return }

    writeBackoff.reset(now: clock.now())
    guard !inFlightBatchIDs.isEmpty else {
      if !resp.streamToken.isEmpty {
        try? localStore.mutationQueue.setLastStreamToken(resp.streamToken)
      }
      return
    }
    let batchID = inFlightBatchIDs.removeFirst()
    let commitVer = resp.commitTime ?? .zero
    let results = resp.writeResults
    let currentUser = localStore.currentUser
    var updatedDocs: [DocumentKey: MutableDocument] = [:]
    if let batch = try? localStore.mutationQueue.lookupMutationBatch(batchID) {
      if sessionWriteBatchIDs[currentUser]?.remove(batchID) != nil {
        writeObserver?.didAcknowledge(keys: batch.keys.sorted())
      }
      let viewKeys: Set<DocumentKey> = localStore.needsPinnedViewKeys
        ? Set(queryViewsByCanonical.values.flatMap { $0.view.documents.map(\.key) })
        : []
      updatedDocs = (try? localStore.acknowledgeBatchReturningChanges(
        batchID: batchID,
        commitVersion: commitVer,
        mutationResults: results,
        pinnedViewKeys: viewKeys,
        preloadedBatch: batch,
        streamToken: resp.streamToken.isEmpty ? nil : resp.streamToken
      )) ?? [:]
    } else if !resp.streamToken.isEmpty {
      try? localStore.mutationQueue.setLastStreamToken(resp.streamToken)
    }
    // Invoke user write completion and pending-writes callbacks before raising snapshot listener
    // callbacks so completion ordering matches `sync_engine.cc:407-412`.
    completeWrite(for: UserBatchKey(user: currentUser, batchID: batchID), status: nil)
    if let waiters = pendingWritesWaiters.removeValue(forKey: batchID) {
      for w in waiters {
        w.onComplete(.success(()))
      }
    }
    if !queryViewsByCanonical.isEmpty {
      await emitLocalDocChanges(updatedDocs)
    }
    if transport.requiresWriteStreamHandshakeAck || transport.supportsAutoReconnect {
      Task { [weak self] in
        await self?.refillWritePipelineAfterMessage()
      }
    } else {
      try? await fillWritePipeline()
    }
    scheduleWriteIdleTimerIfNeeded()
  }

  private func refillWritePipelineAfterMessage() async {
    if transport.supportsAutoReconnect {
      await fillWritePipelineInBackground()
    } else {
      try? await fillWritePipeline()
    }
    scheduleWriteIdleTimerIfNeeded()
  }

  private func handleWriteStreamClosed(_ status: GRPCStatus, cancelReader: Bool) async {
    let wasHandshakeComplete = writeStreamHandshakeComplete
    let firstInFlight = inFlightBatchIDs.first
    let wasHealthy = remoteState.writeStreamOpenedAt.map {
      clock.now().timeIntervalSince($0) >= Self.writeHealthyThresholdSeconds
    } ?? false
    await closeWriteStream(countStop: false, cancelReader: cancelReader)

    if status.isOK {
      writeBackoff.reset(now: clock.now())
      let hasPending = (try? localStore.mutationQueue.hasPendingMutations()) == true
      if networkEnabled, !isTerminated, hasPending {
        if transport.supportsAutoReconnect {
          scheduleWriteReconnect()
        } else {
          try? await fillWritePipeline()
        }
      }
      return
    }

    if wasHandshakeComplete,
       DatastoreErrorClassifier.isPermanentWriteError(status.code),
       let batchID = firstInFlight {
      writeBackoff.reset(now: clock.now())
      let currentUser = localStore.currentUser
      var updatedDocs: [DocumentKey: MutableDocument] = [:]
      if let batch = try? localStore.mutationQueue.lookupMutationBatch(batchID) {
        if sessionWriteBatchIDs[currentUser]?.remove(batchID) != nil {
          writeObserver?.didReject(keys: batch.keys.sorted())
        }
        let viewKeys: Set<DocumentKey> = localStore.needsPinnedViewKeys
          ? Set(queryViewsByCanonical.values.flatMap { $0.view.documents.map(\.key) })
          : []
        updatedDocs = (try? localStore.rejectBatchReturningChanges(
          batchID: batchID,
          pinnedViewKeys: viewKeys
        )) ?? [:]
      }
      // Invoke user rejection and pending-writes callbacks before snapshot events
      // (`sync_engine.cc:431-435`).
      completeWrite(for: UserBatchKey(user: currentUser, batchID: batchID), status: status)
      if let waiters = pendingWritesWaiters.removeValue(forKey: batchID) {
        for w in waiters {
          w.onComplete(.success(()))
        }
      }
      if !queryViewsByCanonical.isEmpty {
        await emitLocalDocChanges(updatedDocs)
      }
      if networkEnabled, !isTerminated {
        if transport.supportsAutoReconnect {
          await fillWritePipelineInBackground()
        } else {
          try? await fillWritePipeline()
        }
      }
      return
    }

    if !wasHandshakeComplete, DatastoreErrorClassifier.isPermanentError(status.code) {
      // Mirrors `RemoteStore::HandleHandshakeError` (`remote_store.cc:519-538`): clear the stream
      // token on a permanent pre-handshake error so the next open starts cleanly.
      try? localStore.mutationQueue.setLastStreamToken(Data())
    } else if status.code == .unauthenticated, !wasHealthy {
      await authProvider?.invalidateToken()
      await appCheckProvider?.invalidateToken()
    } else if status.code == .resourceExhausted {
      writeBackoff.resetToMax()
    }

    if networkEnabled, !isTerminated {
      if transport.supportsAutoReconnect {
        scheduleWriteReconnect()
      } else {
        try? await fillWritePipeline()
      }
    }
  }

  // MARK: - Write Stream Reconnect & 60s Idle Teardown

  func scheduleWriteIdleTimerIfNeeded() {
    guard transport.supportsAutoReconnect,
          !isTerminated,
          networkEnabled,
          writeStream != nil,
          inFlightBatchIDs.isEmpty,
          (try? localStore.mutationQueue.hasPendingMutations()) != true
    else {
      return
    }
    guard remoteState.writeIdleTimerTask == nil else { return }
    remoteState.writeIdleTimerGeneration &+= 1
    let idleGen = remoteState.writeIdleTimerGeneration
    let clock = self.clock
    remoteState.writeIdleTimerTask = Task { [weak self] in
      do {
        try await clock.sleep(nanoseconds: Self.writeIdleTimeoutNanoseconds)
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      await self?.fireWriteIdleTimeout(generation: idleGen)
    }
  }

  func cancelWriteIdleTimer() {
    remoteState.writeIdleTimerGeneration &+= 1
    remoteState.writeIdleTimerTask?.cancel()
    remoteState.writeIdleTimerTask = nil
  }

  private func fireWriteIdleTimeout(generation: UInt64) async {
    guard !isTerminated, generation == remoteState.writeIdleTimerGeneration else { return }
    remoteState.writeIdleTimerTask = nil
    guard writeStream != nil,
          inFlightBatchIDs.isEmpty,
          (try? localStore.mutationQueue.hasPendingMutations()) != true
    else {
      return
    }
    await closeWriteStream(countStop: true, graceful: true)
  }

  func scheduleWriteReconnect() {
    writeReconnectTask?.cancel()
    let delaySeconds = writeBackoff.nextDelay(random: random, now: clock.now())
    let delayNanos = UInt64(max(0, delaySeconds) * 1_000_000_000)
    let clock = self.clock
    writeReconnectTask = Task { [weak self] in
      if delayNanos > 0 {
        do {
          try await clock.sleep(nanoseconds: delayNanos)
        } catch {
          return
        }
      }
      guard !Task.isCancelled else { return }
      await self?.performScheduledWriteReconnect()
    }
  }

  private func performScheduledWriteReconnect() async {
    writeReconnectTask = nil
    guard networkEnabled, !isTerminated, writeStream == nil else { return }
    writeBackoff.markAttempt(now: clock.now())
    do {
      try await fillWritePipeline()
    } catch {
      if transport.supportsAutoReconnect, networkEnabled, !isTerminated, writeStream == nil {
        scheduleWriteReconnect()
      }
    }
  }

  func closeWriteStream(countStop: Bool, cancelReader: Bool = true, graceful: Bool = false) async {
    let wasHandshakeComplete = writeStreamHandshakeComplete
    let token = (try? localStore.mutationQueue.lastStreamToken()) ?? Data()
    remoteState.writeStreamGeneration &+= 1
    remoteState.writeStreamOpenedAt = nil
    remoteState.activeWriteSendStreamGen = nil
    remoteState.needsWritePipelineRefill = false
    remoteState.writeOpenTask?.cancel()
    remoteState.writeOpenTask = nil
    cancelWriteIdleTimer()
    writeReconnectTask?.cancel()
    writeReconnectTask = nil
    if cancelReader {
      writeReaderTask?.cancel()
    }
    writeReaderTask = nil
    writeStreamHandshakeComplete = false
    inFlightBatchIDs.removeAll()
    if let ws = writeStream {
      if countStop {
        writeStreamRequestCount += 1
      }
      writeStream = nil
      if graceful, wasHandshakeComplete {
        if let emptyReq = try? serializer.encodeWriteMutationsBytes(
          mutations: [],
          streamToken: token
        ) {
          try? await ws.send(emptyReq)
        }
        await ws.halfClose()
      } else {
        await ws.cancel()
      }
    }
  }
}
