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
    let startStreamGen = remoteState.watchStreamGeneration
    guard !isTerminated, networkEnabled, let td = activeTargetDataByID[targetID] else { return }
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
    let startStreamGen = remoteState.watchStreamGeneration
    guard !isTerminated, networkEnabled else { return }
    let hasActiveTargets = !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty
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
          networkEnabled,
          watchStream == nil
    else {
      return
    }
    // If an explicit `detachWatchStream()` (e.g., from `handleNetworkReachabilityChange`)
    // cancelled this open attempt and bumped `watchStreamGeneration`, ignore the superseded
    // cancellation so we do not falsely mark a Watch failure or stall the replacement reconnect.
    if error is CancellationError {
      if let openStartStreamGen, remoteState.watchStreamGeneration != openStartStreamGen {
        return
      }
      if remoteState.watchOpenTask != nil {
        return
      }
    }
    let hasActiveTargets = !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty
    guard hasActiveTargets else { return }
    if let nextState = onlineStateTracker.handleWatchStreamFailure() {
      broadcastOnlineState(nextState)
    }
    if !onlineStateTracker.hasOnlineStateTimer {
      cancelOnlineStateTimer()
    }
    if let status = error as? GRPCStatus {
      if status.code == .unauthenticated {
        guard await invalidateTokensGuarded(
          expectedUserGen: expectedUserGen,
          requireWatchStreamNil: true
        ), networkEnabled else {
          return
        }
      } else if status.code == .resourceExhausted {
        watchBackoff.resetToMax()
      }
    }
    let stillHasTargets = !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty
    if transport.supportsAutoReconnect, stillHasTargets, watchReconnectTask == nil {
      scheduleWatchReconnect()
    }
  }

  func reopenActiveWatchTargets() async throws {
    guard !isTerminated, networkEnabled else { return }
    if watchStream == nil, transport.supportsAutoReconnect, watchReconnectTask != nil {
      return
    }
    let gen = userGeneration
    let targetIDs = activeTargetDataByID.keys.sorted()
    for tid in targetIDs {
      guard !isTerminated, networkEnabled, gen == userGeneration else { return }
      guard var td = activeTargetDataByID[tid] else { continue }
      if !td.resumeToken.isEmpty || td.snapshotVersion != .zero {
        let keys = (try? localStore.backend.targetCache.matchingKeys(forTargetID: tid)) ?? []
        td.expectedCount = Int32(keys.count)
        activeTargetDataByID[tid] = td
      }
      try await ensureWatchStreamAndSendTarget(td)
    }
    let limboIDs = limboResolutionsByTarget.keys.sorted()
    for tid in limboIDs {
      guard !isTerminated, networkEnabled, gen == userGeneration else { return }
      guard let res = limboResolutionsByTarget[tid] else { continue }
      try await ensureWatchStreamAndSendTarget(
        TargetData(target: Target(path: res.key.path), targetID: tid)
      )
    }
  }

  func ensureWatchStreamAndSendTarget(_ td: TargetData) async throws {
    installOnlineStateTrackerHookIfNeeded()
    cancelWatchIdleTimer()
    let gen = userGeneration

    if watchStream == nil {
      if transport.supportsAutoReconnect, watchReconnectTask != nil {
        return
      }
      try await ensureWatchStreamOpen(expectedUserGeneration: gen)
    }

    guard !isTerminated, gen == userGeneration, networkEnabled else { return }

    // Re-read latest target state after suspension in case the listener detached while connecting.
    var currentTD: TargetData
    let purpose: QueryPurpose
    if let active = activeTargetDataByID[td.targetID] {
      currentTD = active
      purpose = .listen
      if currentTD.expectedCount == nil,
         !currentTD.resumeToken.isEmpty || currentTD.snapshotVersion != .zero {
        let keys = (try? localStore.backend.targetCache
          .matchingKeys(forTargetID: currentTD.targetID)) ?? []
        currentTD.expectedCount = Int32(keys.count)
        activeTargetDataByID[currentTD.targetID] = currentTD
      }
    } else if limboResolutionsByTarget[td.targetID] != nil {
      currentTD = td
      purpose = .limboResolution
    } else {
      return
    }
    if sentWatchTargets[currentTD.targetID] != nil {
      return
    }
    guard let ws = watchStream else {
      // A concurrent stream teardown closed `watchStream` while awaiting `openTask.value`;
      // ensure auto-reconnect stays armed if targets are still active and no open/reconnect
      // is already in flight.
      if transport.supportsAutoReconnect,
         remoteState.watchOpenTask == nil,
         watchReconnectTask == nil {
        scheduleWatchReconnect()
      }
      return
    }
    let reqBytes = try serializer.encodeListenAddTargetBytes(
      targetData: currentTD,
      purpose: purpose
    )
    let streamGen = remoteState.watchStreamGeneration
    sentWatchTargets[currentTD.targetID] = currentTD.resumeToken
    if currentTD.resumeToken.isEmpty, currentTD.snapshotVersion != .zero {
      sentWatchTargetReadTimes[currentTD.targetID] = currentTD.snapshotVersion
    } else {
      sentWatchTargetReadTimes.removeValue(forKey: currentTD.targetID)
    }
    watchStreamRequestCount += 1
    watchAggregator.recordPendingTargetRequest(currentTD.targetID)
    do {
      try await ws.send(reqBytes)
    } catch {
      if remoteState.watchStreamGeneration == streamGen {
        await closeWatchStream()
      }
      throw error
    }
  }

  private func ensureWatchStreamOpen(expectedUserGeneration gen: Int) async throws {
    if let existingOpen = remoteState.watchOpenTask, remoteState.watchOpenTaskUserGen == gen {
      try await existingOpen.value
      return
    }
    if let nextState = onlineStateTracker.handleWatchStreamStart() {
      broadcastOnlineState(nextState)
    }
    scheduleOnlineStateTimerIfNeeded()

    let openStartGen = remoteState.watchStreamGeneration
    let openTask = Task<Void, any Error> {
      try await self.openWatchStream(expectedUserGeneration: gen, openStartGen: openStartGen)
    }
    remoteState.watchOpenTask = openTask
    remoteState.watchOpenTaskUserGen = gen
    do {
      try await openTask.value
    } catch {
      if remoteState.watchOpenTask == openTask {
        remoteState.watchOpenTask = nil
      }
      throw error
    }
    if remoteState.watchOpenTask == openTask {
      remoteState.watchOpenTask = nil
    }
  }

  private func openWatchStream(expectedUserGeneration gen: Int,
                               openStartGen: UInt64) async throws {
    guard !isTerminated,
          gen == userGeneration,
          networkEnabled,
          watchStream == nil,
          remoteState.watchStreamGeneration == openStartGen
    else {
      return
    }
    guard let md = try await fetchCurrentMetadata(expectedGeneration: gen) else { return }
    try Task.checkCancellation()
    guard !isTerminated,
          gen == userGeneration,
          networkEnabled,
          remoteState.watchStreamGeneration == openStartGen
    else {
      return
    }
    let stream = try await transport.openBidiStream(path: Self.listenRPCPath, metadata: md)
    // After suspending across credential fetch and stream open, verify lifecycle state,
    // cancellation, and stream generation before installing `watchStream`.
    guard !Task.isCancelled,
          !isTerminated,
          gen == userGeneration,
          networkEnabled,
          remoteState.watchStreamGeneration == openStartGen
    else {
      await stream.cancel()
      if Task.isCancelled {
        throw CancellationError()
      }
      return
    }
    if watchStream != nil {
      await stream.cancel()
      return
    }
    remoteState.watchStreamGeneration &+= 1
    let streamGen = remoteState.watchStreamGeneration
    watchStream = stream
    scheduleWatchHealthTimer(streamGeneration: streamGen)
    watchBackoff.markAttempt(now: clock.now())
    watchReaderTask = Task { [weak self] in
      for await ev in stream.incoming {
        await self?.handleWatchEvent(ev, streamGeneration: streamGen, userGeneration: gen)
      }
    }
  }

  private func scheduleWatchHealthTimer(streamGeneration: UInt64) {
    cancelWatchHealthTimer()
    let clock = self.clock
    remoteState.watchHealthTimerTask = Task { [weak self] in
      do {
        try await clock.sleep(nanoseconds: Self.watchHealthyTimeoutNanoseconds)
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      await self?.markWatchStreamHealthy(streamGeneration: streamGeneration)
    }
  }

  private func cancelWatchHealthTimer() {
    remoteState.watchHealthTimerTask?.cancel()
    remoteState.watchHealthTimerTask = nil
    remoteState.watchStreamHealthy = false
  }

  private func markWatchStreamHealthy(streamGeneration: UInt64) {
    guard !isTerminated,
          streamGeneration == remoteState.watchStreamGeneration,
          watchStream != nil
    else {
      return
    }
    remoteState.watchHealthTimerTask = nil
    remoteState.watchStreamHealthy = true
  }

  func targetDataForAggregator(_ targetID: Int32) -> TargetData? {
    if let td = activeTargetDataByID[targetID] {
      return td
    }
    if let limbo = limboResolutionsByTarget[targetID] {
      return TargetData(target: Target(path: limbo.key.path), targetID: targetID)
    }
    return nil
  }

  func hasRemoteKeyForAggregator(_ targetID: Int32, key: DocumentKey) -> Bool {
    if let limbo = limboResolutionsByTarget[targetID] {
      return limbo.documentReceived && limbo.key == key
    }
    guard let queries = queriesByTargetID[targetID] else { return false }
    for query in queries {
      if let qv = queryViewsByQuery[query], qv.view.syncedDocuments.contains(key) {
        return true
      }
    }
    return false
  }

  func remoteKeyCountForAggregator(_ targetID: Int32) -> Int {
    if let limbo = limboResolutionsByTarget[targetID] {
      return limbo.documentReceived ? 1 : 0
    }
    guard let queries = queriesByTargetID[targetID] else { return 0 }
    if queries.count == 1, let only = queries.first {
      return queryViewsByQuery[only]?.view.syncedDocuments.count ?? 0
    }
    return remoteKeysForAggregator(targetID).count
  }

  func remoteKeysForAggregator(_ targetID: Int32) -> Set<DocumentKey> {
    if let limbo = limboResolutionsByTarget[targetID] {
      return limbo.documentReceived ? [limbo.key] : []
    }
    guard let queries = queriesByTargetID[targetID] else { return [] }
    if queries.count == 1, let only = queries.first {
      return queryViewsByQuery[only]?.view.syncedDocuments ?? []
    }
    var keys: Set<DocumentKey> = []
    for query in queries {
      if let qv = queryViewsByQuery[query] {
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
          streamGeneration == remoteState.watchStreamGeneration,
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
      watchBackoff.reset(now: clock.now())
      cancelOnlineStateTimer()
      if let nextState = onlineStateTracker.updateState(.online) {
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
    let wasHealthy = remoteState.watchStreamHealthy
    let closedStreamGen = await closeWatchStream(cancelReader: cancelReader)
    guard !isTerminated,
          expectedUserGen == userGeneration,
          remoteState.watchStreamGeneration == closedStreamGen,
          watchStream == nil
    else {
      return
    }
    let hasActiveTargets = !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty
    if status.isOK {
      watchBackoff.reset(now: clock.now())
      if !hasActiveTargets, networkEnabled {
        cancelOnlineStateTimer()
        if let nextState = onlineStateTracker.updateState(.unknown) {
          broadcastOnlineState(nextState)
        }
      }
    } else {
      if hasActiveTargets {
        if let nextState = onlineStateTracker.handleWatchStreamFailure() {
          broadcastOnlineState(nextState)
        }
        if !onlineStateTracker.hasOnlineStateTimer {
          cancelOnlineStateTimer()
        }
      } else if networkEnabled {
        cancelOnlineStateTimer()
        if let nextState = onlineStateTracker.updateState(.unknown) {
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
        watchBackoff.resetToMax()
      }
    }
    let stillHasTargets = !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty
    if transport.supportsAutoReconnect, networkEnabled, !isTerminated, stillHasTargets {
      scheduleWatchReconnect()
    }
  }

  private func processWatchChange(_ change: WatchChange) async {
    switch change {
    case let .documentChange(updatedTargets, removedTargets, key, doc):
      watchAggregator.handleDocumentChange(
        updatedTargets: updatedTargets,
        removedTargets: removedTargets,
        key: key,
        document: doc,
        targetDataProvider: { self.targetDataForAggregator($0) },
        hasRemoteKey: { self.hasRemoteKeyForAggregator($0, key: $1) }
      )
    case let .existenceFilter(targetID, count, bloom):
      watchAggregator.handleExistenceFilter(
        targetID: targetID,
        expectedCount: count,
        bloomFilter: bloom,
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
      watchAggregator.handleTargetChange(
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
        let lastRemote = (try? localStore.backend.targetCache.lastRemoteSnapshotVersion()) ?? .zero
        if readTime < lastRemote {
          return
        }
        await commitWatchSnapshot(version: readTime)
      }
      if activeTargetDataByID.isEmpty, limboResolutionsByTarget.isEmpty {
        scheduleWatchIdleTimerIfNeeded()
      }
    }
  }

  private func handleWatchTargetRemovalError(targetIDs: [Int32], cause: GRPCStatus) async {
    for tid in targetIDs {
      sentWatchTargets.removeValue(forKey: tid)
      sentWatchTargetReadTimes.removeValue(forKey: tid)
      watchAggregator.removeTarget(tid)
      if let limbo = limboResolutionsByTarget.removeValue(forKey: tid) {
        limboTargetsByKey.removeValue(forKey: limbo.key)
        let noDoc = MutableDocument(key: limbo.key, state: .noDocument, version: .zero)
        let updated = (try? localStore.applyRemoteDocuments([noDoc], snapshotVersion: .zero)) ??
          [limbo.key: noDoc]
        await emitLocalDocChanges(updated)
        await pumpEnqueuedLimboDocs()
        continue
      }
      if let td = activeTargetDataByID.removeValue(forKey: tid) {
        targetIDByTarget.removeValue(forKey: td.target)
        if let queries = queriesByTargetID.removeValue(forKey: tid) {
          for query in queries {
            if let qv = queryViewsByQuery.removeValue(forKey: query) {
              for key in qv.view.limboDocuments {
                await removeLimboRef(key: key, targetID: tid)
              }
              for reg in qv.registrations.values {
                queryByListenerToken.removeValue(forKey: reg.token)
                reg.onSnapshot(.failure(cause))
              }
            }
          }
        }
        if case let .memory(eagerGC) = localStore.persistenceMode, eagerGC {
          let orphaned = (try? localStore.backend.targetCache.matchingKeys(forTargetID: tid)) ?? []
          try? localStore.backend.targetCache.removeTargetData(td)
          let viewKeys = Set(
            queryViewsByQuery.values.flatMap { $0.view.documents.map(\.key) }
          )
          try? localStore.collectEagerOrphans(candidates: orphaned.subtracting(viewKeys))
        }
      }
    }
    if networkEnabled, activeTargetDataByID.isEmpty, limboResolutionsByTarget.isEmpty {
      cancelOnlineStateTimer()
      if let nextState = onlineStateTracker.updateState(.unknown) {
        broadcastOnlineState(nextState)
      }
      scheduleWatchIdleTimerIfNeeded()
    }
  }

  // MARK: - Watch Stream Reconnect & 60s Idle Teardown

  func scheduleWatchIdleTimerIfNeeded() {
    guard transport.supportsAutoReconnect,
          !isTerminated,
          networkEnabled,
          watchStream != nil,
          activeTargetDataByID.isEmpty,
          limboResolutionsByTarget.isEmpty
    else {
      return
    }
    guard remoteState.watchIdleTimerTask == nil else { return }
    remoteState.watchIdleTimerGeneration &+= 1
    let idleGen = remoteState.watchIdleTimerGeneration
    let clock = self.clock
    remoteState.watchIdleTimerTask = Task { [weak self] in
      do {
        try await clock.sleep(nanoseconds: Self.watchIdleTimeoutNanoseconds)
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      await self?.fireWatchIdleTimeout(generation: idleGen)
    }
  }

  func cancelWatchIdleTimer() {
    remoteState.watchIdleTimerGeneration &+= 1
    remoteState.watchIdleTimerTask?.cancel()
    remoteState.watchIdleTimerTask = nil
  }

  private func fireWatchIdleTimeout(generation: UInt64) async {
    guard !isTerminated, generation == remoteState.watchIdleTimerGeneration else { return }
    remoteState.watchIdleTimerTask = nil
    guard watchStream != nil, activeTargetDataByID.isEmpty, limboResolutionsByTarget.isEmpty else {
      return
    }
    await closeWatchStream()
  }

  func scheduleWatchReconnect() {
    watchReconnectTask?.cancel()
    let delaySeconds = watchBackoff.nextDelay(random: random, now: clock.now())
    let delayNanos = UInt64(max(0, delaySeconds) * 1_000_000_000)
    let clock = self.clock
    watchReconnectTask = Task { [weak self] in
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
    watchReconnectTask = nil
    let gen = userGeneration
    let startStreamGen = remoteState.watchStreamGeneration
    guard networkEnabled, !isTerminated, watchStream == nil else { return }
    guard !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty else { return }
    watchBackoff.markAttempt(now: clock.now())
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
    remoteState.watchStreamGeneration &+= 1
    let closedGen = remoteState.watchStreamGeneration
    cancelWatchHealthTimer()
    remoteState.watchOpenTask?.cancel()
    remoteState.watchOpenTask = nil
    cancelWatchIdleTimer()
    watchReconnectTask?.cancel()
    watchReconnectTask = nil
    if cancelReader {
      watchReaderTask?.cancel()
    }
    watchReaderTask = nil
    sentWatchTargets.removeAll()
    sentWatchTargetReadTimes.removeAll()
    watchAggregator.reset()
    let ws = watchStream
    watchStream = nil
    return DetachedWatchStream(stream: ws, closedGeneration: closedGen)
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
