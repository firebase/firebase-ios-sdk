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

// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/write_stream.{h,cc}, stream.{h,cc}
//   Android: firebase-firestore/.../remote/WriteStream.java, AbstractStream.java
//   Web:     packages/firestore/src/remote/persistent_stream.ts (`PersistentWriteStream`)
// Swift divergence: actor-isolated extension on `FirestoreClient` enforcing the 10-batch
// in-flight pipeline cap and strict handshake `stream_token` sequencing across `await` points.

import FirestoreTransport
import Foundation

extension FirestoreClient {
  private static let writeHealthyTimeoutNanoseconds: UInt64 = 10_000_000_000
  private static let writeIdleTimeoutNanoseconds: UInt64 = 60_000_000_000

  struct DetachedWriteStream {
    let stream: (any TransportBidiStream)?
    let closedGeneration: UInt64
    let graceful: Bool
    let wasHandshakeComplete: Bool
    let streamToken: Data
  }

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
      let waiterID = syncEngine.nextListenerToken
      syncEngine.nextListenerToken += 1
      syncEngine.pendingWritesWaiters[lastBatchID, default: []].append(
        SyncEngine.PendingWritesWaiter(id: waiterID) { _ in completion() }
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
      let waiterID = syncEngine.nextListenerToken
      syncEngine.nextListenerToken += 1
      syncEngine.pendingWritesWaiters[lastBatchID, default: []].append(
        SyncEngine.PendingWritesWaiter(id: waiterID) { result in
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
    let waiterID = syncEngine.nextListenerToken
    syncEngine.nextListenerToken += 1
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
        syncEngine.pendingWritesWaiters[lastBatchID, default: []].append(
          SyncEngine.PendingWritesWaiter(id: waiterID) { result in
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
    guard var list = syncEngine.pendingWritesWaiters[batchID],
          let idx = list.firstIndex(where: { $0.id == waiterID })
    else {
      return
    }
    let waiter = list.remove(at: idx)
    if list.isEmpty {
      syncEngine.pendingWritesWaiters.removeValue(forKey: batchID)
    } else {
      syncEngine.pendingWritesWaiters[batchID] = list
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
    syncEngine.sessionWriteBatchIDs[currentUser, default: []].insert(batchID)
    syncEngine.pendingWriteAndWaitKeys.insert(key)

    if !syncEngine.queryViewsByQuery.isEmpty {
      await emitLocalDocChanges(updatedDocs)
    }

    if remoteStore.networkEnabled {
      if transport.supportsAutoReconnect {
        Task { [weak self] in
          await self?.fillWritePipelineInBackground()
        }
      } else {
        do {
          try await fillWritePipeline()
        } catch {
          syncEngine.pendingWriteAndWaitKeys.remove(key)
          syncEngine.userEarlyWriteResults.removeValue(forKey: key)
          throw error
        }
      }
    }

    // The server ack or rejection may have arrived while awaiting `emitLocalDocChanges` or
    // `fillWritePipeline`, so check `userEarlyWriteResults` before storing the continuation.
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
        if let early = syncEngine.userEarlyWriteResults.removeValue(forKey: key) {
          syncEngine.pendingWriteAndWaitKeys.remove(key)
          if let err = early, err.code != .ok {
            cont.resume(throwing: err)
          } else {
            cont.resume()
          }
          return
        }
        if isTerminated {
          syncEngine.pendingWriteAndWaitKeys.remove(key)
          cont.resume(throwing: EngineError.failedPrecondition("Engine terminated"))
          return
        }
        if Task.isCancelled {
          syncEngine.pendingWriteAndWaitKeys.remove(key)
          cont.resume(throwing: CancellationError())
          return
        }
        syncEngine.userWriteWaiters[key] = cont
      }
    } onCancel: {
      Task {
        await self.cancelWriteAndWaitWaiter(for: key)
      }
    }
  }

  private func cancelWriteAndWaitWaiter(for key: UserBatchKey) {
    syncEngine.pendingWriteAndWaitKeys.remove(key)
    syncEngine.userEarlyWriteResults.removeValue(forKey: key)
    if let cont = syncEngine.userWriteWaiters.removeValue(forKey: key) {
      cont.resume(throwing: CancellationError())
    }
  }

  private func completeWrite(for key: UserBatchKey, status: GRPCStatus?) {
    syncEngine.userWriteCompletions.removeValue(forKey: key)?(status)
    if let cont = syncEngine.userWriteWaiters.removeValue(forKey: key) {
      syncEngine.pendingWriteAndWaitKeys.remove(key)
      if let status, status.code != .ok {
        cont.resume(throwing: status)
      } else {
        cont.resume()
      }
    } else if syncEngine.pendingWriteAndWaitKeys.contains(key) {
      syncEngine.userEarlyWriteResults[key] = status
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
    syncEngine.sessionWriteBatchIDs[currentUser, default: []].insert(batchID)
    if let completion {
      syncEngine.userWriteCompletions[key] = completion
    }

    if !syncEngine.queryViewsByQuery.isEmpty {
      await emitLocalDocChanges(updatedDocs)
    }

    if remoteStore.networkEnabled {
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
    let gen = userGeneration
    guard !isTerminated, remoteStore.networkEnabled else { return }
    do {
      try await fillWritePipeline()
    } catch {
      await handleWriteOpenFailure(error, expectedUserGen: gen)
    }
  }

  private func handleWriteOpenFailure(_ error: any Error, expectedUserGen: Int) async {
    guard !isTerminated, expectedUserGen == userGeneration, remoteStore.networkEnabled,
          remoteStore.writeStream.stream == nil
    else { return }
    if let status = error as? GRPCStatus {
      if status.code == .unauthenticated {
        guard await invalidateTokensGuarded(
          expectedUserGen: expectedUserGen,
          requireWriteStreamNil: true
        ), remoteStore.networkEnabled else { return }
      } else if status.code == .resourceExhausted {
        remoteStore.writeStream.backoff.resetToMax()
      }
    }
    let hasPending = (try? localStore.mutationQueue.hasPendingMutations()) == true
    if transport.supportsAutoReconnect, hasPending, remoteStore.writeStream.reconnectTask == nil {
      scheduleWriteReconnect()
    }
  }

  func fillWritePipeline() async throws {
    guard !isTerminated, remoteStore.networkEnabled else { return }
    let gen = userGeneration
    let availableSlots = max(
      0,
      Self.maxPendingWrites - remoteStore.writeStream.inFlightBatchIDs.count
    )
    guard availableSlots > 0 else { return }
    let lastQueuedBatchID = remoteStore.writeStream.inFlightBatchIDs.last ?? -1
    let initialBatches = try localStore.mutationQueue.nextMutationBatches(
      after: lastQueuedBatchID,
      limit: 1
    )
    guard !initialBatches.isEmpty else {
      scheduleWriteIdleTimerIfNeeded()
      return
    }

    cancelWriteIdleTimer()

    if remoteStore.writeStream.stream == nil {
      if transport.supportsAutoReconnect, remoteStore.writeStream.reconnectTask != nil {
        return
      }
      try await ensureWriteStreamOpen(expectedUserGeneration: gen)
    }

    // Production `firestore.googleapis.com` requires waiting for the handshake `WriteResponse`
    // and echoing its `stream_token` before sending mutation batches.
    guard !isTerminated, gen == userGeneration, remoteStore.networkEnabled else { return }
    guard remoteStore.writeStream.handshakeComplete,
          remoteStore.writeStream.stream != nil else { return }
    let streamGen = remoteStore.writeStream.generation

    if remoteStore.writeStream.activeSendStreamGen == streamGen {
      return
    }
    remoteStore.writeStream.activeSendStreamGen = streamGen
    defer {
      if remoteStore.writeStream.activeSendStreamGen == streamGen {
        remoteStore.writeStream.activeSendStreamGen = nil
      }
    }

    while !isTerminated,
          remoteStore.networkEnabled,
          gen == userGeneration,
          remoteStore.writeStream.handshakeComplete,
          remoteStore.writeStream.generation == streamGen,
          let currentWS = remoteStore.writeStream.stream,
          remoteStore.writeStream.inFlightBatchIDs.count < Self.maxPendingWrites {
      let afterBatchID = remoteStore.writeStream.inFlightBatchIDs.last ?? -1
      let nextBatches = try localStore.mutationQueue.nextMutationBatches(
        after: afterBatchID,
        limit: 1
      )
      guard let batch = nextBatches.first else {
        break
      }
      if remoteStore.writeStream.inFlightBatchIDs.contains(batch.batchID) {
        break
      }
      let streamToken = (try? localStore.mutationQueue.lastStreamToken()) ?? Data()
      let reqBytes = try serializer.encodeWriteMutationsBytes(
        mutations: batch.mutations,
        streamToken: streamToken
      )
      remoteStore.writeStream.inFlightBatchIDs.append(batch.batchID)
      remoteStore.writeStream.requestCount += 1
      do {
        try await currentWS.send(reqBytes)
      } catch {
        if remoteStore.writeStream.generation == streamGen {
          await closeWriteStream(countStop: false)
        }
        throw error
      }
    }
  }

  private func ensureWriteStreamOpen(expectedUserGeneration gen: Int) async throws {
    if let existingOpen = remoteStore.writeStream.openTask,
       remoteStore.writeStream.openTaskUserGen == gen {
      try await existingOpen.value
      return
    }
    let openTask = Task<Void, any Error> {
      try await self.openWriteStreamAndSendHandshake(expectedUserGeneration: gen)
    }
    remoteStore.writeStream.openTask = openTask
    remoteStore.writeStream.openTaskUserGen = gen
    do {
      try await openTask.value
    } catch {
      if remoteStore.writeStream.openTask == openTask {
        remoteStore.writeStream.openTask = nil
      }
      throw error
    }
    if remoteStore.writeStream.openTask == openTask {
      remoteStore.writeStream.openTask = nil
    }
  }

  private func openWriteStreamAndSendHandshake(expectedUserGeneration gen: Int) async throws {
    guard !isTerminated, gen == userGeneration, remoteStore.networkEnabled,
          remoteStore.writeStream.stream == nil else { return }
    guard let md = try await fetchCurrentMetadata(expectedGeneration: gen) else { return }
    let stream = try await transport.openBidiStream(path: Self.writeRPCPath, metadata: md)
    // Re-check lifecycle state after suspending across token fetch and stream open, cancelling the
    // stream if terminated, user changed, network disabled, or another open completed first.
    guard !isTerminated, gen == userGeneration, remoteStore.networkEnabled else {
      await stream.cancel()
      return
    }
    if remoteStore.writeStream.stream != nil {
      await stream.cancel()
      return
    }
    remoteStore.writeStream.generation &+= 1
    let streamGen = remoteStore.writeStream.generation
    remoteStore.writeStream.stream = stream
    remoteStore.writeStream.handshakeComplete = !transport.requiresWriteStreamHandshakeAck
    scheduleWriteHealthTimer(streamGeneration: streamGen)
    remoteStore.writeStream.backoff.markAttempt(now: clock.now())
    remoteStore.writeStream.readerTask = Task { [weak self] in
      for await ev in stream.incoming {
        await self?.handleWriteEvent(ev, streamGeneration: streamGen, userGeneration: gen)
      }
    }
    remoteStore.writeStream.requestCount += 1
    do {
      try await stream.send(serializer.encodeWriteHandshakeBytes())
    } catch {
      if remoteStore.writeStream.generation == streamGen {
        await closeWriteStream(countStop: false)
      }
      throw error
    }
  }

  private func scheduleWriteHealthTimer(streamGeneration: UInt64) {
    remoteStore.writeStream.scheduleHealthTimer(
      generation: streamGeneration,
      clock: clock
    ) { [weak self] gen in
      await self?.markWriteStreamHealthy(streamGeneration: gen)
    }
  }

  private func cancelWriteHealthTimer() {
    remoteStore.writeStream.cancelHealthTimer()
  }

  private func markWriteStreamHealthy(streamGeneration: UInt64) {
    guard !isTerminated else { return }
    _ = remoteStore.writeStream.markHealthyIfMatching(generation: streamGeneration)
  }

  func handleWriteEvent(
    _ event: TransportEvent,
    streamGeneration: UInt64,
    userGeneration expectedUserGen: Int
  ) async {
    guard !isTerminated,
          streamGeneration == remoteStore.writeStream.generation,
          expectedUserGen == userGeneration
    else {
      return
    }
    switch event {
    case .initialHeaders:
      break
    case let .message(bytes):
      await handleWriteMessage(bytes, expectedUserGen: expectedUserGen)
    case let .closed(status):
      await handleWriteStreamClosed(
        status,
        cancelReader: false,
        expectedUserGen: expectedUserGen
      )
    }
  }

  private func handleWriteMessage(_ bytes: Data, expectedUserGen: Int) async {
    let resp: DecodedWriteResponse
    do {
      resp = try serializer.decodeWriteResponseBytes(bytes)
    } catch {
      await handleWriteStreamClosed(
        GRPCStatus(code: .internal, message: "Failed to decode WriteResponse: \(error)"),
        cancelReader: true,
        expectedUserGen: expectedUserGen
      )
      return
    }
    if !remoteStore.writeStream.handshakeComplete {
      // The first response on a new Write stream is always the handshake ack
      // (`write_stream.cc:143-152`), even if a server populates `commit_time`. Persist the stream
      // token, enable pipeline refill, and return without resetting backoff or popping a batch.
      if !resp.streamToken.isEmpty {
        try? localStore.mutationQueue.setLastStreamToken(resp.streamToken)
      }
      remoteStore.writeStream.handshakeComplete = true
      // Trigger pipeline refill asynchronously so `writeReaderTask` stays free to read
      // subsequent `WriteResponse` frames while outbound `ws.send` awaits flow control.
      if transport.requiresWriteStreamHandshakeAck || transport.supportsAutoReconnect {
        Task { [weak self] in
          await self?.refillWritePipelineAfterMessage()
        }
      } else {
        try? await fillWritePipeline()
      }
      return
    }
    if resp.writeResults.isEmpty && resp.commitTime == nil {
      if !resp.streamToken.isEmpty {
        try? localStore.mutationQueue.setLastStreamToken(resp.streamToken)
      }
      return
    }

    remoteStore.writeStream.backoff.reset(now: clock.now())
    guard !remoteStore.writeStream.inFlightBatchIDs.isEmpty else {
      if !resp.streamToken.isEmpty {
        try? localStore.mutationQueue.setLastStreamToken(resp.streamToken)
      }
      return
    }
    let batchID = remoteStore.writeStream.inFlightBatchIDs.removeFirst()
    let commitVer = resp.commitTime ?? .zero
    let results = resp.writeResults
    let currentUser = localStore.currentUser
    var updatedDocs: [DocumentKey: MutableDocument] = [:]
    if let batch = try? localStore.mutationQueue.lookupMutationBatch(batchID) {
      if syncEngine.sessionWriteBatchIDs[currentUser]?.remove(batchID) != nil {
        writeObserver?.didAcknowledge(keys: batch.keys.sorted())
      }
      let viewKeys: Set<DocumentKey> = localStore.needsPinnedViewKeys
        ? Set(syncEngine.queryViewsByQuery.values.flatMap { $0.view.documents.map(\.key) })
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
    if let waiters = syncEngine.pendingWritesWaiters.removeValue(forKey: batchID) {
      for w in waiters {
        w.onComplete(.success(()))
      }
    }
    if !syncEngine.queryViewsByQuery.isEmpty {
      await emitLocalDocChanges(updatedDocs)
    }
    guard !isTerminated, expectedUserGen == userGeneration else { return }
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

  private func handleWriteStreamClosed(_ status: GRPCStatus,
                                       cancelReader: Bool,
                                       expectedUserGen: Int) async {
    let wasHandshakeComplete = remoteStore.writeStream.handshakeComplete
    let firstInFlight = remoteStore.writeStream.inFlightBatchIDs.first
    let wasHealthy = remoteStore.writeStream.isHealthy
    let closedStreamGen = await closeWriteStream(countStop: false, cancelReader: cancelReader)
    guard !isTerminated, expectedUserGen == userGeneration,
          remoteStore.writeStream.generation == closedStreamGen,
          remoteStore.writeStream.stream == nil
    else { return }

    if status.isOK {
      remoteStore.writeStream.backoff.reset(now: clock.now())
      let hasPending = (try? localStore.mutationQueue.hasPendingMutations()) == true
      if remoteStore.networkEnabled, !isTerminated, hasPending {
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
      remoteStore.writeStream.backoff.reset(now: clock.now())
      let currentUser = localStore.currentUser
      var updatedDocs: [DocumentKey: MutableDocument] = [:]
      if let batch = try? localStore.mutationQueue.lookupMutationBatch(batchID) {
        if syncEngine.sessionWriteBatchIDs[currentUser]?.remove(batchID) != nil {
          writeObserver?.didReject(keys: batch.keys.sorted())
        }
        let viewKeys: Set<DocumentKey> = localStore.needsPinnedViewKeys
          ? Set(syncEngine.queryViewsByQuery.values.flatMap { $0.view.documents.map(\.key) })
          : []
        updatedDocs = (try? localStore.rejectBatchReturningChanges(
          batchID: batchID,
          pinnedViewKeys: viewKeys
        )) ?? [:]
      }
      // Invoke user rejection and pending-writes callbacks before snapshot events
      // (`sync_engine.cc:431-435`).
      completeWrite(for: UserBatchKey(user: currentUser, batchID: batchID), status: status)
      if let waiters = syncEngine.pendingWritesWaiters.removeValue(forKey: batchID) {
        for w in waiters {
          w.onComplete(.success(()))
        }
      }
      if !syncEngine.queryViewsByQuery.isEmpty {
        await emitLocalDocChanges(updatedDocs)
      }
      guard !isTerminated, expectedUserGen == userGeneration,
            remoteStore.writeStream.generation == closedStreamGen,
            remoteStore.writeStream.stream == nil
      else { return }
      if remoteStore.networkEnabled {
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
      guard await invalidateTokensGuarded(
        expectedUserGen: expectedUserGen,
        expectedWriteStreamGen: closedStreamGen,
        requireWriteStreamNil: true
      ) else { return }
    } else if status.code == .resourceExhausted {
      remoteStore.writeStream.backoff.resetToMax()
    }

    let hasPending = (try? localStore.mutationQueue.hasPendingMutations()) == true
    if remoteStore.networkEnabled, !isTerminated, hasPending {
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
          remoteStore.networkEnabled,
          remoteStore.writeStream.stream != nil,
          remoteStore.writeStream.inFlightBatchIDs.isEmpty,
          (try? localStore.mutationQueue.hasPendingMutations()) != true
    else {
      return
    }
    remoteStore.writeStream.scheduleIdleTimerIfNeeded(clock: clock) { [weak self] idleGen in
      await self?.fireWriteIdleTimeout(generation: idleGen)
    }
  }

  func cancelWriteIdleTimer() {
    remoteStore.writeStream.cancelIdleTimer()
  }

  private func fireWriteIdleTimeout(generation: UInt64) async {
    guard !isTerminated, remoteStore.writeStream.consumeIdleTimer(generation: generation) else {
      return
    }
    guard remoteStore.writeStream.isOpen,
          remoteStore.writeStream.inFlightBatchIDs.isEmpty,
          (try? localStore.mutationQueue.hasPendingMutations()) != true
    else {
      return
    }
    await closeWriteStream(countStop: true, graceful: true)
  }

  func scheduleWriteReconnect() {
    remoteStore.writeStream.reconnectTask?.cancel()
    let delaySeconds = remoteStore.writeStream.backoff.nextDelay(random: random, now: clock.now())
    let delayNanos = UInt64(max(0, delaySeconds) * 1_000_000_000)
    let clock = self.clock
    remoteStore.writeStream.reconnectTask = Task { [weak self] in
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
    remoteStore.writeStream.reconnectTask = nil
    let gen = userGeneration
    guard remoteStore.networkEnabled, !isTerminated,
          remoteStore.writeStream.stream == nil else { return }
    remoteStore.writeStream.backoff.markAttempt(now: clock.now())
    do {
      try await fillWritePipeline()
    } catch {
      await handleWriteOpenFailure(error, expectedUserGen: gen)
    }
  }

  func detachWriteStream(countStop: Bool,
                         cancelReader: Bool = true,
                         graceful: Bool = false) -> DetachedWriteStream {
    let wasHandshakeComplete = remoteStore.writeStream.handshakeComplete
    let token = (try? localStore.mutationQueue.lastStreamToken()) ?? Data()
    remoteStore.writeStream.generation &+= 1
    let closedGen = remoteStore.writeStream.generation
    cancelWriteHealthTimer()
    remoteStore.writeStream.activeSendStreamGen = nil
    remoteStore.writeStream.openTask?.cancel()
    remoteStore.writeStream.openTask = nil
    cancelWriteIdleTimer()
    remoteStore.writeStream.reconnectTask?.cancel()
    remoteStore.writeStream.reconnectTask = nil
    if cancelReader { remoteStore.writeStream.readerTask?.cancel() }
    remoteStore.writeStream.readerTask = nil
    remoteStore.writeStream.handshakeComplete = false
    remoteStore.writeStream.inFlightBatchIDs.removeAll()
    let ws = remoteStore.writeStream.stream
    if ws != nil {
      if countStop { remoteStore.writeStream.requestCount += 1 }
      remoteStore.writeStream.stream = nil
    }
    return DetachedWriteStream(
      stream: ws, closedGeneration: closedGen, graceful: graceful,
      wasHandshakeComplete: wasHandshakeComplete, streamToken: token
    )
  }

  func finishClosingWriteStream(_ detached: DetachedWriteStream) async {
    guard let ws = detached.stream else { return }
    if detached.graceful, detached.wasHandshakeComplete {
      if let emptyReq = try? serializer.encodeWriteMutationsBytes(
        mutations: [], streamToken: detached.streamToken
      ) {
        try? await ws.send(emptyReq)
      }
      await ws.halfClose()
    } else {
      await ws.cancel()
    }
  }

  @discardableResult
  func closeWriteStream(countStop: Bool, cancelReader: Bool = true,
                        graceful: Bool = false) async -> UInt64 {
    let detached = detachWriteStream(
      countStop: countStop, cancelReader: cancelReader, graceful: graceful
    )
    await finishClosingWriteStream(detached)
    return detached.closedGeneration
  }
}
