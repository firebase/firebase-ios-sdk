// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/write_stream.{h,cc}, stream.{h,cc}
//   Android: firebase-firestore/.../remote/WriteStream.java, AbstractStream.java
//   Web:     packages/firestore/src/remote/persistent_stream.ts (`PersistentWriteStream`)
// Swift divergence: actor-isolated extension on `FirestoreClient` enforcing the 10-batch
// in-flight pipeline cap and strict handshake `stream_token` sequencing across `await` points.

import FirestoreTransport
import Foundation

extension FirestoreClient {
  // MARK: - Pending Writes Waiters & Public Write APIs

  public func waitForPendingWrites(_ completion: @escaping @Sendable () -> Void) async throws {
    if let lastBatchID = try localStore.mutationQueue.highestPendingBatchID() {
      pendingWritesWaiters[lastBatchID, default: []].append { _ in completion() }
    } else {
      completion()
    }
  }

  public func registerPendingWritesWaiter(_ completion: @escaping @Sendable (GRPCStatus?) -> Void) async throws {
    if let lastBatchID = try localStore.mutationQueue.highestPendingBatchID() {
      pendingWritesWaiters[lastBatchID, default: []].append(completion)
    } else {
      completion(nil)
    }
  }

  public func waitForPendingWrites() async throws {
    guard let lastBatchID = try localStore.mutationQueue.highestPendingBatchID() else { return }
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
      pendingWritesWaiters[lastBatchID, default: []].append { status in
        if let status, status.code != .ok {
          cont.resume(throwing: status)
        } else {
          cont.resume()
        }
      }
    }
  }

  /// Writes mutations locally and suspends until the server acknowledges or rejects the batch.
  public func writeAndWait(_ mutations: [Mutation]) async throws {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    let now = clock.now()
    let sec = Int64(now.timeIntervalSince1970)
    let nanos = Int32((now.timeIntervalSince1970 - Double(sec)) * 1_000_000_000)
    let (batchID, updatedDocs) = try localStore.writeLocallyReturningChanges(
      mutations, writeTime: Timestamp(seconds: sec, nanoseconds: nanos))
    sessionWriteBatchIDs[localStore.currentUser, default: []].insert(batchID)
    writeCompletions[batchID] = { [weak self] status in
      Task {
        await self?.completeWriteWaiter(batchID: batchID, status: status)
      }
    }

    if !queryViewsByCanonical.isEmpty {
      await emitLocalDocChanges(updatedDocs)
    }

    if networkEnabled {
      try await fillWritePipeline()
    }
    // INVARIANT: The server ack/rejection may have already fired while awaiting `fillWritePipeline`;
    // `earlyWriteResults` captures completions that arrived before `writeWaiters[batchID]` is stored.
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
      if let early = earlyWriteResults.removeValue(forKey: batchID) {
        if let err = early, err.code != .ok {
          cont.resume(throwing: err)
        } else {
          cont.resume()
        }
        return
      }
      if isTerminated {
        cont.resume(throwing: EngineError.failedPrecondition("Engine terminated"))
        return
      }
      writeWaiters[batchID] = cont
    }
  }

  private func completeWriteWaiter(batchID: Int32, status: GRPCStatus?) {
    if let cont = writeWaiters.removeValue(forKey: batchID) {
      if let status, status.code != .ok {
        cont.resume(throwing: status)
      } else {
        cont.resume()
      }
    } else {
      earlyWriteResults[batchID] = status
    }
  }

  public func write(
    _ mutations: [Mutation],
    completion: (@Sendable (GRPCStatus?) -> Void)? = nil
  ) async throws -> Int32 {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    let now = clock.now()
    let sec = Int64(now.timeIntervalSince1970)
    let nanos = Int32((now.timeIntervalSince1970 - Double(sec)) * 1_000_000_000)
    let (batchID, updatedDocs) = try localStore.writeLocallyReturningChanges(
      mutations, writeTime: Timestamp(seconds: sec, nanoseconds: nanos))
    sessionWriteBatchIDs[localStore.currentUser, default: []].insert(batchID)
    if let completion { writeCompletions[batchID] = completion }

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
      if hasPending {
        scheduleWriteReconnect()
      }
    }
  }

  func fillWritePipeline() async throws {
    guard networkEnabled else { return }
    let gen = userGeneration
    let availableSlots = max(0, Self.maxPendingWrites - inFlightBatchIDs.count)
    guard availableSlots > 0 else { return }
    let lastQueuedBatchID = inFlightBatchIDs.last ?? -1
    var toSend = try localStore.mutationQueue.nextMutationBatches(
      after: lastQueuedBatchID,
      limit: availableSlots
    )
    guard !toSend.isEmpty else { return }

    var didOpenStream = false
    if writeStream == nil {
      didOpenStream = true
      guard let md = try await fetchCurrentMetadata(expectedGeneration: gen) else { return }
      let stream = try await transport.openBidiStream(path: Self.writeRPCPath, metadata: md)
      // INVARIANT: Re-check lifecycle state after suspending across token fetch and stream open;
      // cancel the freshly opened stream if terminated, user changed, or another call beat us.
      guard !isTerminated, gen == userGeneration, networkEnabled else {
        await stream.cancel()
        return
      }
      if writeStream != nil {
        await stream.cancel()
      } else {
        writeStream = stream
        writeStreamHandshakeComplete = !transport.requiresWriteStreamHandshakeAck
        writeStreamRequestCount += 1
        try await stream.send(serializer.encodeWriteHandshakeBytes())
        writeReaderTask = Task { [weak self] in
          for await ev in stream.incoming {
            await self?.handleWriteEvent(ev)
          }
        }
      }
    }

    // INVARIANT: Production `firestore.googleapis.com` requires waiting for the handshake
    // `WriteResponse` and echoing its `stream_token` before sending mutation batches.
    guard writeStreamHandshakeComplete, let ws = writeStream else { return }
    if didOpenStream {
      let refreshedSlots = max(0, Self.maxPendingWrites - inFlightBatchIDs.count)
      guard refreshedSlots > 0 else { return }
      let refreshedAfter = inFlightBatchIDs.last ?? -1
      toSend = try localStore.mutationQueue.nextMutationBatches(
        after: refreshedAfter,
        limit: refreshedSlots
      )
      guard !toSend.isEmpty else { return }
    }
    let streamToken = (try? localStore.mutationQueue.lastStreamToken()) ?? Data()
    for batch in toSend {
      guard writeStream != nil, writeStreamHandshakeComplete, !isTerminated, gen == userGeneration, networkEnabled else {
        break
      }
      if inFlightBatchIDs.contains(batch.batchID) { continue }
      if let acked = try? localStore.mutationQueue.highestAcknowledgedBatchID(), batch.batchID <= acked {
        continue
      }
      inFlightBatchIDs.append(batch.batchID)
      writeStreamRequestCount += 1
      let reqBytes = try serializer.encodeWriteMutationsBytes(mutations: batch.mutations, streamToken: streamToken)
      try await ws.send(reqBytes)
    }
  }

  func handleWriteEvent(_ event: TransportEvent) async {
    guard !isTerminated else { return }
    switch event {
    case .initialHeaders:
      break
    case .message(let bytes):
      await handleWriteMessage(bytes)
    case .closed(let status):
      await handleWriteStreamClosed(status)
    }
  }

  private func handleWriteMessage(_ bytes: Data) async {
    guard let resp = try? serializer.decodeWriteResponseBytes(bytes) else { return }
    writeBackoff.reset()
    if !resp.streamToken.isEmpty {
      try? localStore.mutationQueue.setLastStreamToken(resp.streamToken)
    }
    if !writeStreamHandshakeComplete {
      writeStreamHandshakeComplete = true
      try? await fillWritePipeline()
      if resp.writeResults.isEmpty && resp.commitTime == nil { return }
    }
    if resp.writeResults.isEmpty && resp.commitTime == nil { return }
    guard !inFlightBatchIDs.isEmpty else { return }
    let batchID = inFlightBatchIDs.removeFirst()
    let commitVer = resp.commitTime ?? .zero
    let results = resp.writeResults
    if let batch = try? localStore.mutationQueue.lookupMutationBatch(batchID) {
      if sessionWriteBatchIDs[localStore.currentUser]?.remove(batchID) != nil {
        writeObserver?.didAcknowledge(keys: batch.keys.sorted())
      }
      let viewKeys: Set<DocumentKey> = localStore.needsPinnedViewKeys
        ? Set(queryViewsByCanonical.values.flatMap { $0.view.documents.map(\.key) })
        : []
      let updated = (try? localStore.acknowledgeBatchReturningChanges(
        batchID: batchID,
        commitVersion: commitVer,
        mutationResults: results,
        pinnedViewKeys: viewKeys,
        preloadedBatch: batch
      )) ?? [:]
      if !queryViewsByCanonical.isEmpty {
        await emitLocalDocChanges(updated)
      }
    }
    writeCompletions.removeValue(forKey: batchID)?(nil)
    if let waiters = pendingWritesWaiters.removeValue(forKey: batchID) {
      for w in waiters { w(nil) }
    }
    try? await fillWritePipeline()
  }

  private func handleWriteStreamClosed(_ status: GRPCStatus) async {
    let firstInFlight = inFlightBatchIDs.first
    await closeWriteStream(countStop: false, cancelReader: false)
    if DatastoreErrorClassifier.isPermanentWriteError(status.code), let batchID = firstInFlight {
      if let batch = try? localStore.mutationQueue.lookupMutationBatch(batchID) {
        if sessionWriteBatchIDs[localStore.currentUser]?.remove(batchID) != nil {
          writeObserver?.didReject(keys: batch.keys.sorted())
        }
        let viewKeys: Set<DocumentKey> = localStore.needsPinnedViewKeys
          ? Set(queryViewsByCanonical.values.flatMap { $0.view.documents.map(\.key) })
          : []
        let updated = (try? localStore.rejectBatchReturningChanges(batchID: batchID, pinnedViewKeys: viewKeys)) ?? [:]
        if !queryViewsByCanonical.isEmpty {
          await emitLocalDocChanges(updated)
        }
      }
      writeCompletions.removeValue(forKey: batchID)?(status)
      if let waiters = pendingWritesWaiters.removeValue(forKey: batchID) {
        for w in waiters { w(nil) }
      }
      if networkEnabled {
        try? await fillWritePipeline()
      }
    } else {
      if status.code == .unauthenticated {
        await authProvider?.invalidateToken()
        await appCheckProvider?.invalidateToken()
      } else if status.code == .resourceExhausted {
        writeBackoff.resetToMax()
      }
      if networkEnabled {
        if transport.supportsAutoReconnect {
          scheduleWriteReconnect()
        } else {
          try? await fillWritePipeline()
        }
      }
    }
  }

  func scheduleWriteReconnect() {
    writeReconnectTask?.cancel()
    let delaySeconds = writeBackoff.nextDelay(random: random)
    let delayNanos = UInt64(max(0, delaySeconds) * 1_000_000_000)
    writeReconnectTask = Task { [weak self] in
      if delayNanos > 0 {
        try? await Task.sleep(nanoseconds: delayNanos)
      }
      guard !Task.isCancelled else { return }
      await self?.performScheduledWriteReconnect()
    }
  }

  private func performScheduledWriteReconnect() async {
    writeReconnectTask = nil
    guard networkEnabled, !isTerminated, writeStream == nil else { return }
    do {
      try await fillWritePipeline()
    } catch {
      if transport.supportsAutoReconnect && networkEnabled && !isTerminated {
        scheduleWriteReconnect()
      }
    }
  }

  func closeWriteStream(countStop: Bool, cancelReader: Bool = true) async {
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
      await ws.cancel()
    }
  }
}
