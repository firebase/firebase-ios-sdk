// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/watch_stream.{h,cc}, stream.{h,cc}
//   Android: firebase-firestore/.../remote/WatchStream.java, AbstractStream.java
//   Web:     packages/firestore/src/remote/persistent_stream.ts (`PersistentListenStream`)
// Swift divergence: actor-isolated extension on `FirestoreClient` driving `TransportBidiStream`
// with Swift `Task` stream readers and reentrancy generation guards across every `await`.

import FirestoreTransport
import Foundation

extension FirestoreClient {
  private static let watchHealthyThresholdSeconds: TimeInterval = 10.0
  private static let watchIdleTimeoutNanoseconds: UInt64 = 60_000_000_000

  func startWatchTargetInBackground(targetID: Int32) async {
    guard !isTerminated, networkEnabled, let td = activeTargetDataByID[targetID] else { return }
    do {
      try await ensureWatchStreamAndSendTarget(td)
    } catch {
      handleWatchOpenFailure()
    }
  }

  func reopenActiveWatchTargetsInBackground() async {
    guard !isTerminated, networkEnabled else { return }
    let hasActiveTargets = !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty
    guard hasActiveTargets else { return }
    do {
      try await reopenActiveWatchTargets()
    } catch {
      handleWatchOpenFailure()
    }
  }

  private func handleWatchOpenFailure() {
    guard !isTerminated, networkEnabled, watchStream == nil else { return }
    let hasActiveTargets = !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty
    guard hasActiveTargets else { return }
    if let nextState = onlineStateTracker.handleWatchStreamFailure() {
      broadcastOnlineState(nextState)
    }
    if !onlineStateTracker.hasOnlineStateTimer {
      cancelOnlineStateTimer()
    }
    if transport.supportsAutoReconnect, watchReconnectTask == nil {
      scheduleWatchReconnect()
    }
  }

  func reopenActiveWatchTargets() async throws {
    guard networkEnabled else { return }
    let sortedTargets = activeTargetDataByID.values.sorted { $0.targetID < $1.targetID }
    for var td in sortedTargets {
      if !td.resumeToken.isEmpty || td.snapshotVersion != .zero {
        let keys = (try? localStore.backend.targetCache.matchingKeys(forTargetID: td.targetID)) ??
          []
        td.expectedCount = Int32(keys.count)
        activeTargetDataByID[td.targetID] = td
      }
      try await ensureWatchStreamAndSendTarget(td)
    }
    for (tid, res) in limboResolutionsByTarget.sorted(by: { $0.key < $1.key }) {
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
    if let ws = watchStream {
      sentWatchTargets[currentTD.targetID] = currentTD.resumeToken
      if currentTD.resumeToken.isEmpty, currentTD.snapshotVersion != .zero {
        sentWatchTargetReadTimes[currentTD.targetID] = currentTD.snapshotVersion
      } else {
        sentWatchTargetReadTimes.removeValue(forKey: currentTD.targetID)
      }
      watchStreamRequestCount += 1
      watchAggregator.recordPendingTargetRequest(currentTD.targetID)
      let reqBytes = try serializer.encodeListenAddTargetBytes(
        targetData: currentTD,
        purpose: purpose
      )
      try await ws.send(reqBytes)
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

    let openTask = Task<Void, any Error> {
      try await self.openWatchStream(expectedUserGeneration: gen)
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

  private func openWatchStream(expectedUserGeneration gen: Int) async throws {
    guard !isTerminated, gen == userGeneration, networkEnabled, watchStream == nil else { return }
    guard let md = try await fetchCurrentMetadata(expectedGeneration: gen) else { return }
    let stream = try await transport.openBidiStream(path: Self.listenRPCPath, metadata: md)
    // After suspending across credential fetch and stream open, verify lifecycle state before
    // installing `watchStream`, cancelling any redundant or stale stream cleanly.
    guard !isTerminated, gen == userGeneration, networkEnabled else {
      await stream.cancel()
      return
    }
    if watchStream != nil {
      await stream.cancel()
      return
    }
    remoteState.watchStreamGeneration &+= 1
    let streamGen = remoteState.watchStreamGeneration
    watchStream = stream
    let now = clock.now()
    remoteState.watchStreamOpenedAt = now
    watchBackoff.markAttempt(now: now)
    watchReaderTask = Task { [weak self] in
      for await ev in stream.incoming {
        await self?.handleWatchEvent(ev, streamGeneration: streamGen, userGeneration: gen)
      }
    }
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
    guard let qCids = queryCanonicalsByTargetID[targetID] else { return false }
    for qcid in qCids {
      if let qv = queryViewsByCanonical[qcid], qv.view.syncedDocuments.contains(key) {
        return true
      }
    }
    return false
  }

  func remoteKeyCountForAggregator(_ targetID: Int32) -> Int {
    if let limbo = limboResolutionsByTarget[targetID] {
      return limbo.documentReceived ? 1 : 0
    }
    guard let qCids = queryCanonicalsByTargetID[targetID] else { return 0 }
    if qCids.count == 1, let only = qCids.first {
      return queryViewsByCanonical[only]?.view.syncedDocuments.count ?? 0
    }
    return remoteKeysForAggregator(targetID).count
  }

  func remoteKeysForAggregator(_ targetID: Int32) -> Set<DocumentKey> {
    if let limbo = limboResolutionsByTarget[targetID] {
      return limbo.documentReceived ? [limbo.key] : []
    }
    guard let qCids = queryCanonicalsByTargetID[targetID] else { return [] }
    if qCids.count == 1, let only = qCids.first {
      return queryViewsByCanonical[only]?.view.syncedDocuments ?? []
    }
    var keys: Set<DocumentKey> = []
    for qcid in qCids {
      if let qv = queryViewsByCanonical[qcid] {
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
            cancelReader: true
          )
          return
        }
        change = decoded
      } catch {
        await handleWatchStreamClosed(
          GRPCStatus(code: .internal, message: "Failed to decode ListenResponse: \(error)"),
          cancelReader: true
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
      await handleWatchStreamClosed(status, cancelReader: false)
    }
  }

  private func handleWatchStreamClosed(_ status: GRPCStatus, cancelReader: Bool) async {
    let wasHealthy = remoteState.watchStreamOpenedAt.map {
      clock.now().timeIntervalSince($0) >= Self.watchHealthyThresholdSeconds
    } ?? false
    await closeWatchStream(cancelReader: cancelReader)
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
        await authProvider?.invalidateToken()
        await appCheckProvider?.invalidateToken()
      } else if status.code == .resourceExhausted {
        watchBackoff.resetToMax()
      }
    }
    if transport.supportsAutoReconnect, networkEnabled, !isTerminated, hasActiveTargets {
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
        serializer.registerPendingListenPurposes(watchAggregator.pendingTargetResetsSnapshot())
        defer { serializer.clearPendingListenPurposes() }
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
        targetIDByTargetCanonical.removeValue(forKey: td.target.canonicalID)
        if let qCids = queryCanonicalsByTargetID.removeValue(forKey: tid) {
          for qcid in qCids {
            if let qv = queryViewsByCanonical.removeValue(forKey: qcid) {
              for key in qv.view.limboDocuments {
                await removeLimboRef(key: key, targetID: tid)
              }
              for reg in qv.registrations.values {
                queryCanonicalByListenerToken.removeValue(forKey: reg.token)
                reg.onSnapshot(.failure(cause))
              }
            }
          }
        }
        if case let .memory(eagerGC) = localStore.persistenceMode, eagerGC {
          let orphaned = (try? localStore.backend.targetCache.matchingKeys(forTargetID: tid)) ?? []
          try? localStore.backend.targetCache.removeTargetData(td)
          let viewKeys = Set(
            queryViewsByCanonical.values.flatMap { $0.view.documents.map(\.key) }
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
    guard networkEnabled, !isTerminated, watchStream == nil else { return }
    guard !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty else { return }
    watchBackoff.markAttempt(now: clock.now())
    do {
      try await reopenActiveWatchTargets()
    } catch {
      if transport.supportsAutoReconnect, networkEnabled, !isTerminated, watchStream == nil {
        scheduleWatchReconnect()
      }
    }
  }

  func closeWatchStream(cancelReader: Bool = true) async {
    remoteState.watchStreamGeneration &+= 1
    remoteState.watchStreamOpenedAt = nil
    remoteState.watchOpenTask?.cancel()
    remoteState.watchOpenTask = nil
    cancelWatchIdleTimer()
    watchReconnectTask?.cancel()
    watchReconnectTask = nil
    if cancelReader {
      watchReaderTask?.cancel()
    }
    watchReaderTask = nil
    if let ws = watchStream {
      watchStream = nil
      await ws.cancel()
    }
    sentWatchTargets.removeAll()
    sentWatchTargetReadTimes.removeAll()
    serializer.clearPendingListenPurposes()
    watchAggregator.reset()
  }
}
