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
//   C++:     Firestore/core/src/remote/watch_stream.{h,cc}, stream.{h,cc}
//   Android: firebase-firestore/.../remote/WatchStream.java, AbstractStream.java
//   Web:     packages/firestore/src/remote/persistent_stream.ts (`PersistentListenStream`)
// Swift divergence: actor-isolated extension on `FirestoreClient` driving `TransportBidiStream`
// with Swift `Task` stream readers and reentrancy generation guards across every `await`.

import FirestoreTransport
import Foundation

extension FirestoreClient {
  private static let watchHealthyTimeoutNanoseconds: UInt64 = 10_000_000_000
  private static let watchIdleTimeoutNanoseconds: UInt64 = 60_000_000_000

  struct DetachedWatchStream {
    let stream: (any TransportBidiStream)?
    let closedGeneration: UInt64
  }

  func startWatchTargetInBackground(targetID: Int32) async {
    let gen = userGeneration
    let startStreamGen = remoteStore.watchStream.generation
    guard !isTerminated, remoteStore.networkEnabled,
          let td = syncEngine.activeTargetDataByID[targetID] else { return }
    do {
      try await ensureWatchStreamAndSendTarget(td)
    } catch {
      await handleWatchOpenFailure(
        error,
        expectedUserGen: gen,
        openStartStreamGen: startStreamGen
      )
    }
  }

  func reopenActiveWatchTargetsInBackground() async {
    let gen = userGeneration
    let startStreamGen = remoteStore.watchStream.generation
    guard !isTerminated, remoteStore.networkEnabled else { return }
    let hasActiveTargets = !syncEngine.activeTargetDataByID.isEmpty || !syncEngine
      .limboResolutionsByTarget.isEmpty
    guard hasActiveTargets else { return }
    do {
      try await reopenActiveWatchTargets()
    } catch {
      await handleWatchOpenFailure(
        error,
        expectedUserGen: gen,
        openStartStreamGen: startStreamGen
      )
    }
  }

  private func handleWatchOpenFailure(_ error: any Error,
                                      expectedUserGen: Int,
                                      openStartStreamGen: UInt64? = nil) async {
    guard !isTerminated,
          expectedUserGen == userGeneration,
          remoteStore.networkEnabled,
          remoteStore.watchStream.stream == nil
    else {
      return
    }
    // If an explicit `detachWatchStream()` (e.g., from `handleNetworkReachabilityChange`)
    // cancelled this open attempt and bumped `watchStreamGeneration`, ignore the superseded
    // cancellation so we do not falsely mark a Watch failure or stall the replacement reconnect.
    if error is CancellationError {
      if let openStartStreamGen, remoteStore.watchStream.generation != openStartStreamGen {
        return
      }
      if remoteStore.watchStream.openTask != nil {
        return
      }
    }
    let hasActiveTargets = !syncEngine.activeTargetDataByID.isEmpty || !syncEngine
      .limboResolutionsByTarget.isEmpty
    guard hasActiveTargets else { return }
    if let nextState = remoteStore.onlineStateTracker.handleWatchStreamFailure() {
      broadcastOnlineState(nextState)
    }
    if !remoteStore.onlineStateTracker.hasOnlineStateTimer {
      cancelOnlineStateTimer()
    }
    if let status = error as? GRPCStatus {
      if status.code == .unauthenticated {
        guard await invalidateTokensGuarded(
          expectedUserGen: expectedUserGen,
          requireWatchStreamNil: true
        ), remoteStore.networkEnabled else {
          return
        }
      } else if status.code == .resourceExhausted {
        remoteStore.watchStream.backoff.resetToMax()
      }
    }
    let stillHasTargets = !syncEngine.activeTargetDataByID.isEmpty || !syncEngine
      .limboResolutionsByTarget.isEmpty
    if transport.supportsAutoReconnect, stillHasTargets,
       remoteStore.watchStream.reconnectTask == nil {
      scheduleWatchReconnect()
    }
  }

  func reopenActiveWatchTargets() async throws {
    guard !isTerminated, remoteStore.networkEnabled else { return }
    if remoteStore.watchStream.stream == nil, transport.supportsAutoReconnect,
       remoteStore.watchStream.reconnectTask != nil {
      return
    }
    let gen = userGeneration
    let targetIDs = syncEngine.activeTargetDataByID.keys.sorted()
    for tid in targetIDs {
      guard !isTerminated, remoteStore.networkEnabled, gen == userGeneration else { return }
      guard var td = syncEngine.activeTargetDataByID[tid] else { continue }
      if !td.resumeToken.isEmpty || td.snapshotVersion != .zero {
        let keys = (try? localStore.getRemoteDocumentKeys(forTarget: tid)) ?? []
        td.expectedCount = Int32(keys.count)
        syncEngine.activeTargetDataByID[tid] = td
      }
      try await ensureWatchStreamAndSendTarget(td)
    }
    let limboIDs = syncEngine.limboResolutionsByTarget.keys.sorted()
    for tid in limboIDs {
      guard !isTerminated, remoteStore.networkEnabled, gen == userGeneration else { return }
      guard let res = syncEngine.limboResolutionsByTarget[tid] else { continue }
      try await ensureWatchStreamAndSendTarget(
        TargetData(target: Target(path: res.key.path), targetID: tid)
      )
    }
  }

  func ensureWatchStreamAndSendTarget(_ td: TargetData) async throws {
    installOnlineStateTrackerHookIfNeeded()
    cancelWatchIdleTimer()
    let gen = userGeneration

    if remoteStore.watchStream.stream == nil {
      if transport.supportsAutoReconnect, remoteStore.watchStream.reconnectTask != nil {
        return
      }
      try await ensureWatchStreamOpen(expectedUserGeneration: gen)
    }

    guard !isTerminated, gen == userGeneration, remoteStore.networkEnabled else { return }

    // Re-read latest target state after suspension in case the listener detached while connecting.
    var currentTD: TargetData
    let purpose: QueryPurpose
    if let active = syncEngine.activeTargetDataByID[td.targetID] {
      currentTD = active
      purpose = .listen
      if currentTD.expectedCount == nil,
         !currentTD.resumeToken.isEmpty || currentTD.snapshotVersion != .zero {
        let keys = (try? localStore.getRemoteDocumentKeys(forTarget: currentTD.targetID)) ?? []
        currentTD.expectedCount = Int32(keys.count)
        syncEngine.activeTargetDataByID[currentTD.targetID] = currentTD
      }
    } else if syncEngine.limboResolutionsByTarget[td.targetID] != nil {
      currentTD = td
      purpose = .limboResolution
    } else {
      return
    }
    if remoteStore.watchStream.sentTargets[currentTD.targetID] != nil {
      return
    }
    guard let ws = remoteStore.watchStream.stream else {
      // A concurrent stream teardown closed `watchStream` while awaiting `openTask.value`;
      // ensure auto-reconnect stays armed if targets are still active and no open/reconnect
      // is already in flight.
      if transport.supportsAutoReconnect,
         remoteStore.watchStream.openTask == nil,
         remoteStore.watchStream.reconnectTask == nil {
        scheduleWatchReconnect()
      }
      return
    }
    let reqBytes = try serializer.encodeListenAddTargetBytes(
      targetData: currentTD,
      purpose: purpose
    )
    let streamGen = remoteStore.watchStream.generation
    remoteStore.watchStream.sentTargets[currentTD.targetID] = currentTD.resumeToken
    if currentTD.resumeToken.isEmpty, currentTD.snapshotVersion != .zero {
      remoteStore.watchStream.sentTargetReadTimes[currentTD.targetID] = currentTD.snapshotVersion
    } else {
      remoteStore.watchStream.sentTargetReadTimes.removeValue(forKey: currentTD.targetID)
    }
    remoteStore.watchStream.requestCount += 1
    remoteStore.watchStream.aggregator.recordPendingTargetRequest(currentTD.targetID)
    do {
      try await ws.send(reqBytes)
    } catch {
      if remoteStore.watchStream.generation == streamGen {
        await closeWatchStream()
      }
      throw error
    }
  }

  private func ensureWatchStreamOpen(expectedUserGeneration gen: Int) async throws {
    if let existingOpen = remoteStore.watchStream.openTask,
       remoteStore.watchStream.openTaskUserGen == gen {
      try await existingOpen.value
      return
    }
    if let nextState = remoteStore.onlineStateTracker.handleWatchStreamStart() {
      broadcastOnlineState(nextState)
    }
    scheduleOnlineStateTimerIfNeeded()

    let openStartGen = remoteStore.watchStream.generation
    let openTask = Task<Void, any Error> {
      try await self.openWatchStream(expectedUserGeneration: gen, openStartGen: openStartGen)
    }
    remoteStore.watchStream.openTask = openTask
    remoteStore.watchStream.openTaskUserGen = gen
    do {
      try await openTask.value
    } catch {
      if remoteStore.watchStream.openTask == openTask {
        remoteStore.watchStream.openTask = nil
      }
      throw error
    }
    if remoteStore.watchStream.openTask == openTask {
      remoteStore.watchStream.openTask = nil
    }
  }

  private func openWatchStream(expectedUserGeneration gen: Int,
                               openStartGen: UInt64) async throws {
    guard !isTerminated,
          gen == userGeneration,
          remoteStore.networkEnabled,
          remoteStore.watchStream.stream == nil,
          remoteStore.watchStream.generation == openStartGen
    else {
      return
    }
    guard let md = try await fetchCurrentMetadata(expectedGeneration: gen) else { return }
    try Task.checkCancellation()
    guard !isTerminated,
          gen == userGeneration,
          remoteStore.networkEnabled,
          remoteStore.watchStream.generation == openStartGen
    else {
      return
    }
    let stream = try await transport.openBidiStream(path: Self.listenRPCPath, metadata: md)
    // After suspending across credential fetch and stream open, verify lifecycle state,
    // cancellation, and stream generation before installing `watchStream`.
    guard !Task.isCancelled,
          !isTerminated,
          gen == userGeneration,
          remoteStore.networkEnabled,
          remoteStore.watchStream.generation == openStartGen
    else {
      await stream.cancel()
      if Task.isCancelled {
        throw CancellationError()
      }
      return
    }
    if remoteStore.watchStream.stream != nil {
      await stream.cancel()
      return
    }
    remoteStore.watchStream.generation &+= 1
    let streamGen = remoteStore.watchStream.generation
    remoteStore.watchStream.stream = stream
    scheduleWatchHealthTimer(streamGeneration: streamGen)
    remoteStore.watchStream.backoff.markAttempt(now: clock.now())
    remoteStore.watchStream.readerTask = Task { [weak self] in
      for await ev in stream.incoming {
        await self?.handleWatchEvent(ev, streamGeneration: streamGen, userGeneration: gen)
      }
    }
  }

  private func scheduleWatchHealthTimer(streamGeneration: UInt64) {
    remoteStore.watchStream.scheduleHealthTimer(
      generation: streamGeneration,
      clock: clock
    ) { [weak self] gen in
      await self?.markWatchStreamHealthy(streamGeneration: gen)
    }
  }

  private func cancelWatchHealthTimer() {
    remoteStore.watchStream.cancelHealthTimer()
  }

  private func markWatchStreamHealthy(streamGeneration: UInt64) {
    guard !isTerminated else { return }
    _ = remoteStore.watchStream.markHealthyIfMatching(generation: streamGeneration)
  }

  func targetDataForAggregator(_ targetID: Int32) -> TargetData? {
    if let td = syncEngine.activeTargetDataByID[targetID] {
      return td
    }
    if let limbo = syncEngine.limboResolutionsByTarget[targetID] {
      return TargetData(target: Target(path: limbo.key.path), targetID: targetID)
    }
    return nil
  }

  func hasRemoteKeyForAggregator(_ targetID: Int32, key: DocumentKey) -> Bool {
    if let limbo = syncEngine.limboResolutionsByTarget[targetID] {
      return limbo.documentReceived && limbo.key == key
    }
    guard let queries = syncEngine.queriesByTargetID[targetID] else { return false }
    for query in queries {
      if let qv = syncEngine.queryViewsByQuery[query], qv.view.syncedDocuments.contains(key) {
        return true
      }
    }
    return false
  }

  func remoteKeyCountForAggregator(_ targetID: Int32) -> Int {
    if let limbo = syncEngine.limboResolutionsByTarget[targetID] {
      return limbo.documentReceived ? 1 : 0
    }
    guard let queries = syncEngine.queriesByTargetID[targetID] else { return 0 }
    if queries.count == 1, let only = queries.first {
      return syncEngine.queryViewsByQuery[only]?.view.syncedDocuments.count ?? 0
    }
    return remoteKeysForAggregator(targetID).count
  }

  func remoteKeysForAggregator(_ targetID: Int32) -> Set<DocumentKey> {
    if let limbo = syncEngine.limboResolutionsByTarget[targetID] {
      return limbo.documentReceived ? [limbo.key] : []
    }
    guard let queries = syncEngine.queriesByTargetID[targetID] else { return [] }
    if queries.count == 1, let only = queries.first {
      return syncEngine.queryViewsByQuery[only]?.view.syncedDocuments ?? []
    }
    var keys: Set<DocumentKey> = []
    for query in queries {
      if let qv = syncEngine.queryViewsByQuery[query] {
        keys.formUnion(qv.view.syncedDocuments)
      }
    }
    return keys
  }

  func handleWatchEvent(
    _ event: TransportEvent,
    streamGeneration: UInt64,
    userGeneration expectedUserGen: Int
  ) async {
    guard !isTerminated,
          streamGeneration == remoteStore.watchStream.generation,
          expectedUserGen == userGeneration
    else {
      return
    }
    switch event {
    case .initialHeaders:
      break
    case let .message(bytes):
      let change: WatchChange
      do {
        guard let decoded = try serializer.decodeListenResponseBytes(bytes) else {
          await handleWatchStreamClosed(
            GRPCStatus(code: .internal, message: "Received empty or unrecognized ListenResponse."),
            cancelReader: true,
            expectedUserGen: expectedUserGen
          )
          return
        }
        change = decoded
      } catch {
        await handleWatchStreamClosed(
          GRPCStatus(code: .internal, message: "Failed to decode ListenResponse: \(error)"),
          cancelReader: true,
          expectedUserGen: expectedUserGen
        )
        return
      }
      remoteStore.watchStream.backoff.reset(now: clock.now())
      cancelOnlineStateTimer()
      if let nextState = remoteStore.onlineStateTracker.updateState(.online) {
        broadcastOnlineState(nextState)
      }
      await processWatchChange(change)
    case let .closed(status):
      await handleWatchStreamClosed(status, cancelReader: false, expectedUserGen: expectedUserGen)
    }
  }

  private func handleWatchStreamClosed(_ status: GRPCStatus,
                                       cancelReader: Bool,
                                       expectedUserGen: Int) async {
    let wasHealthy = remoteStore.watchStream.isHealthy
    let closedStreamGen = await closeWatchStream(cancelReader: cancelReader)
    guard !isTerminated,
          expectedUserGen == userGeneration,
          remoteStore.watchStream.generation == closedStreamGen,
          remoteStore.watchStream.stream == nil
    else {
      return
    }
    let hasActiveTargets = !syncEngine.activeTargetDataByID.isEmpty || !syncEngine
      .limboResolutionsByTarget.isEmpty
    if status.isOK {
      remoteStore.watchStream.backoff.reset(now: clock.now())
      if !hasActiveTargets, remoteStore.networkEnabled {
        cancelOnlineStateTimer()
        if let nextState = remoteStore.onlineStateTracker.updateState(.unknown) {
          broadcastOnlineState(nextState)
        }
      }
    } else {
      if hasActiveTargets {
        if let nextState = remoteStore.onlineStateTracker.handleWatchStreamFailure() {
          broadcastOnlineState(nextState)
        }
        if !remoteStore.onlineStateTracker.hasOnlineStateTimer {
          cancelOnlineStateTimer()
        }
      } else if remoteStore.networkEnabled {
        cancelOnlineStateTimer()
        if let nextState = remoteStore.onlineStateTracker.updateState(.unknown) {
          broadcastOnlineState(nextState)
        }
      }
      if status.code == .unauthenticated, !wasHealthy {
        guard await invalidateTokensGuarded(
          expectedUserGen: expectedUserGen,
          expectedWatchStreamGen: closedStreamGen,
          requireWatchStreamNil: true
        ) else {
          return
        }
      } else if status.code == .resourceExhausted {
        remoteStore.watchStream.backoff.resetToMax()
      }
    }
    let stillHasTargets = !syncEngine.activeTargetDataByID.isEmpty || !syncEngine
      .limboResolutionsByTarget.isEmpty
    if transport.supportsAutoReconnect, remoteStore.networkEnabled, !isTerminated, stillHasTargets {
      scheduleWatchReconnect()
    }
  }

  private func processWatchChange(_ change: WatchChange) async {
    switch change {
    case let .documentChange(updatedTargets, removedTargets, key, doc):
      remoteStore.watchStream.aggregator.handleDocumentChange(
        updatedTargets: updatedTargets,
        removedTargets: removedTargets,
        key: key,
        document: doc,
        targetDataProvider: { self.targetDataForAggregator($0) },
        hasRemoteKey: { self.hasRemoteKeyForAggregator($0, key: $1) }
      )
    case let .existenceFilter(targetID, count, bloomParams):
      remoteStore.watchStream.aggregator.handleExistenceFilter(
        targetID: targetID,
        expectedCount: count,
        bloomFilterParameters: bloomParams,
        serializer: serializer,
        targetDataProvider: { self.targetDataForAggregator($0) },
        hasRemoteKey: { self.hasRemoteKeyForAggregator($0, key: $1) },
        remoteKeyCount: { self.remoteKeyCountForAggregator($0) },
        remoteKeysProvider: { self.remoteKeysForAggregator($0) }
      )
    case let .watchTargetChange(type, targetIDs, resumeToken, cause, readTime):
      if type == .remove, let cause {
        await handleWatchTargetRemovalError(targetIDs: targetIDs, cause: cause)
        return
      }
      remoteStore.watchStream.aggregator.handleTargetChange(
        type: type,
        targetIDs: targetIDs,
        resumeToken: resumeToken,
        targetDataProvider: { self.targetDataForAggregator($0) },
        remoteKeysProvider: { self.remoteKeysForAggregator($0) }
      )
      // Raise a global snapshot for any `TargetChange` applying to all targets
      // (`targetIDs.isEmpty`)
      // with an explicit non-zero `readTime >= lastRemote` (matching `serializer.cc:1413-1428` and
      // `remote_store.cc:292-297`).
      if targetIDs.isEmpty, readTime != .zero {
        let lastRemote = (try? localStore.getLastRemoteSnapshotVersion()) ?? .zero
        if readTime < lastRemote {
          return
        }
        await commitWatchSnapshot(version: readTime)
      }
      if syncEngine.activeTargetDataByID.isEmpty, syncEngine.limboResolutionsByTarget.isEmpty {
        scheduleWatchIdleTimerIfNeeded()
      }
    }
  }

  private func handleWatchTargetRemovalError(targetIDs: [Int32], cause: GRPCStatus) async {
    for tid in targetIDs {
      remoteStore.watchStream.sentTargets.removeValue(forKey: tid)
      remoteStore.watchStream.sentTargetReadTimes.removeValue(forKey: tid)
      remoteStore.watchStream.aggregator.removeTarget(tid)
      if let limbo = syncEngine.limboResolutionsByTarget.removeValue(forKey: tid) {
        syncEngine.limboTargetsByKey.removeValue(forKey: limbo.key)
        let noDoc = MutableDocument(key: limbo.key, state: .noDocument, version: .zero)
        let updated = (try? localStore.applyRemoteDocuments([noDoc], snapshotVersion: .zero)) ??
          [limbo.key: noDoc]
        await emitLocalDocChanges(updated)
        await pumpEnqueuedLimboDocs()
        continue
      }
      if let td = syncEngine.activeTargetDataByID.removeValue(forKey: tid) {
        syncEngine.targetIDByTarget.removeValue(forKey: td.target)
        if let queries = syncEngine.queriesByTargetID.removeValue(forKey: tid) {
          for query in queries {
            if let qv = syncEngine.queryViewsByQuery.removeValue(forKey: query) {
              for key in qv.view.limboDocuments {
                await removeLimboRef(key: key, targetID: tid)
              }
              eventManager.onError(for: query, status: cause)
            }
          }
        }
        try? localStore.releaseTarget(tid, fallbackTargetData: td)
      }
    }
    if remoteStore.networkEnabled, syncEngine.activeTargetDataByID.isEmpty,
       syncEngine.limboResolutionsByTarget.isEmpty {
      cancelOnlineStateTimer()
      if let nextState = remoteStore.onlineStateTracker.updateState(.unknown) {
        broadcastOnlineState(nextState)
      }
      scheduleWatchIdleTimerIfNeeded()
    }
  }

  // MARK: - Watch Stream Reconnect & 60s Idle Teardown

  func scheduleWatchIdleTimerIfNeeded() {
    guard transport.supportsAutoReconnect,
          !isTerminated,
          remoteStore.networkEnabled,
          remoteStore.watchStream.stream != nil,
          syncEngine.activeTargetDataByID.isEmpty,
          syncEngine.limboResolutionsByTarget.isEmpty
    else {
      return
    }
    remoteStore.watchStream.scheduleIdleTimerIfNeeded(clock: clock) { [weak self] idleGen in
      await self?.fireWatchIdleTimeout(generation: idleGen)
    }
  }

  func cancelWatchIdleTimer() {
    remoteStore.watchStream.cancelIdleTimer()
  }

  private func fireWatchIdleTimeout(generation: UInt64) async {
    guard !isTerminated, remoteStore.watchStream.consumeIdleTimer(generation: generation) else {
      return
    }
    guard remoteStore.watchStream.isOpen,
          syncEngine.activeTargetDataByID.isEmpty,
          syncEngine.limboResolutionsByTarget.isEmpty
    else {
      return
    }
    await closeWatchStream()
  }

  func scheduleWatchReconnect() {
    remoteStore.watchStream.reconnectTask?.cancel()
    let delaySeconds = remoteStore.watchStream.backoff.nextDelay(random: random, now: clock.now())
    let delayNanos = UInt64(max(0, delaySeconds) * 1_000_000_000)
    let clock = self.clock
    remoteStore.watchStream.reconnectTask = Task { [weak self] in
      if delayNanos > 0 {
        do {
          try await clock.sleep(nanoseconds: delayNanos)
        } catch {
          return
        }
      }
      guard !Task.isCancelled else { return }
      await self?.performScheduledWatchReconnect()
    }
  }

  private func performScheduledWatchReconnect() async {
    remoteStore.watchStream.reconnectTask = nil
    let gen = userGeneration
    let startStreamGen = remoteStore.watchStream.generation
    guard remoteStore.networkEnabled, !isTerminated,
          remoteStore.watchStream.stream == nil else { return }
    guard !syncEngine.activeTargetDataByID.isEmpty || !syncEngine.limboResolutionsByTarget.isEmpty
    else { return }
    remoteStore.watchStream.backoff.markAttempt(now: clock.now())
    do {
      try await reopenActiveWatchTargets()
    } catch {
      await handleWatchOpenFailure(
        error,
        expectedUserGen: gen,
        openStartStreamGen: startStreamGen
      )
    }
  }

  func detachWatchStream(cancelReader: Bool = true) -> DetachedWatchStream {
    remoteStore.watchStream.generation &+= 1
    let closedGen = remoteStore.watchStream.generation
    cancelWatchHealthTimer()
    remoteStore.watchStream.openTask?.cancel()
    remoteStore.watchStream.openTask = nil
    cancelWatchIdleTimer()
    remoteStore.watchStream.reconnectTask?.cancel()
    remoteStore.watchStream.reconnectTask = nil
    if cancelReader {
      remoteStore.watchStream.readerTask?.cancel()
    }
    remoteStore.watchStream.readerTask = nil
    remoteStore.watchStream.sentTargets.removeAll()
    remoteStore.watchStream.sentTargetReadTimes.removeAll()
    remoteStore.watchStream.aggregator.reset()
    let ws = remoteStore.watchStream.stream
    remoteStore.watchStream.stream = nil
    return DetachedWatchStream(stream: ws, closedGeneration: closedGen)
  }

  /// Sends a `ListenRequest` frame on the active Watch stream if its generation still matches,
  /// tearing down the stream and scheduling a reconnect on transport send failure so server and
  /// client target sets cannot silently diverge.
  @discardableResult
  func sendOnWatchStream(_ bytes: Data, expectedStreamGen: UInt64) async -> Bool {
    guard !isTerminated,
          remoteStore.watchStream.generation == expectedStreamGen,
          let ws = remoteStore.watchStream.stream
    else {
      return false
    }
    do {
      try await ws.send(bytes)
      return true
    } catch {
      if remoteStore.watchStream.generation == expectedStreamGen {
        await closeWatchStream()
        let hasActiveTargets = !syncEngine.activeTargetDataByID.isEmpty ||
          !syncEngine.limboResolutionsByTarget.isEmpty
        if transport.supportsAutoReconnect,
           remoteStore.networkEnabled,
           !isTerminated,
           hasActiveTargets,
           remoteStore.watchStream.reconnectTask == nil {
          scheduleWatchReconnect()
        }
      }
      return false
    }
  }

  @discardableResult
  func closeWatchStream(cancelReader: Bool = true) async -> UInt64 {
    let detached = detachWatchStream(cancelReader: cancelReader)
    if let ws = detached.stream {
      await ws.cancel()
    }
    return detached.closedGeneration
  }
}
