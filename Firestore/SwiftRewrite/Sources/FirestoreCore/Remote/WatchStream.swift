// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/watch_stream.{h,cc}, stream.{h,cc}
//   Android: firebase-firestore/.../remote/WatchStream.java, AbstractStream.java
//   Web:     packages/firestore/src/remote/persistent_stream.ts (`PersistentListenStream`)
// Swift divergence: actor-isolated extension on `FirestoreClient` driving `TransportBidiStream`
// with Swift `Task` stream readers and reentrancy generation guards across every `await`.

import FirestoreTransport
import Foundation

extension FirestoreClient {
  func startWatchTargetInBackground(targetID: Int32) async {
    guard !isTerminated, networkEnabled, let td = activeTargetDataByID[targetID] else { return }
    do {
      try await ensureWatchStreamAndSendTarget(td)
    } catch {
      guard !isTerminated, networkEnabled else { return }
      let hasActiveTargets = !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty
      if hasActiveTargets {
        if let nextState = onlineStateTracker.handleWatchStreamFailure() {
          broadcastOnlineState(nextState)
        }
        scheduleWatchReconnect()
      }
    }
  }

  func reopenActiveWatchTargets() async throws {
    guard networkEnabled else { return }
    let sortedTargets = activeTargetDataByID.values.sorted { $0.targetID < $1.targetID }
    for var td in sortedTargets {
      if !td.resumeToken.isEmpty {
        let keys = (try? localStore.backend.targetCache.matchingKeys(forTargetID: td.targetID)) ?? []
        td.expectedCount = Int32(keys.count)
        activeTargetDataByID[td.targetID] = td
      }
      try await ensureWatchStreamAndSendTarget(td)
    }
    for (tid, res) in limboResolutionsByTarget.sorted(by: { $0.key < $1.key }) {
      try await ensureWatchStreamAndSendTarget(TargetData(target: Target(path: res.key.path), targetID: tid))
    }
  }

  func ensureWatchStreamAndSendTarget(_ td: TargetData) async throws {
    let gen = userGeneration
    if watchStream == nil {
      if let nextState = onlineStateTracker.handleWatchStreamStart() {
        broadcastOnlineState(nextState)
      }
      guard let md = try await fetchCurrentMetadata(expectedGeneration: gen) else { return }
      let stream = try await transport.openBidiStream(path: Self.listenRPCPath, metadata: md)
      // INVARIANT: After suspending across credential fetch and stream open, verify lifecycle
      // state (`isTerminated`, `userGeneration`, `networkEnabled`) and deduplicate against a
      // concurrent `ensureWatchStreamAndSendTarget` that may have already installed `watchStream`.
      guard !isTerminated, gen == userGeneration, networkEnabled else {
        await stream.cancel()
        return
      }
      if watchStream != nil {
        await stream.cancel()
      } else {
        watchStream = stream
        watchReaderTask = Task { [weak self] in
          for await ev in stream.incoming {
            await self?.handleWatchEvent(ev)
          }
        }
      }
    }

    // Re-read latest target state after suspension in case the listener detached while connecting.
    let currentTD: TargetData
    if let active = activeTargetDataByID[td.targetID] {
      currentTD = active
    } else if limboResolutionsByTarget[td.targetID] != nil {
      currentTD = td
    } else {
      return
    }
    if sentWatchTargets[currentTD.targetID] != nil {
      return
    }
    if let ws = watchStream {
      sentWatchTargets[currentTD.targetID] = currentTD.resumeToken
      if currentTD.resumeToken.isEmpty && currentTD.snapshotVersion != .zero {
        sentWatchTargetReadTimes[currentTD.targetID] = currentTD.snapshotVersion
      } else {
        sentWatchTargetReadTimes.removeValue(forKey: currentTD.targetID)
      }
      watchStreamRequestCount += 1
      watchAggregator.recordPendingTargetRequest(currentTD.targetID)
      let reqBytes = try serializer.encodeListenAddTargetBytes(targetData: currentTD)
      try await ws.send(reqBytes)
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

  func handleWatchEvent(_ event: TransportEvent) async {
    guard !isTerminated else { return }
    switch event {
    case .initialHeaders:
      break
    case .message(let bytes):
      guard let change = try? serializer.decodeListenResponseBytes(bytes) else { return }
      watchBackoff.reset()
      if let nextState = onlineStateTracker.updateState(.online) {
        broadcastOnlineState(nextState)
      }
      await processWatchChange(change)
    case .closed(let status):
      await closeWatchStream(cancelReader: false)
      let hasActiveTargets = !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty
      if hasActiveTargets {
        if let nextState = onlineStateTracker.handleWatchStreamFailure() {
          broadcastOnlineState(nextState)
        }
      }
      if status.code == .unauthenticated {
        await authProvider?.invalidateToken()
        await appCheckProvider?.invalidateToken()
      } else if status.code == .resourceExhausted {
        watchBackoff.resetToMax()
      }
      if transport.supportsAutoReconnect && networkEnabled && !isTerminated && hasActiveTargets {
        scheduleWatchReconnect()
      }
    }
  }

  private func processWatchChange(_ change: WatchChange) async {
    switch change {
    case .documentChange(let updatedTargets, let removedTargets, let key, let doc):
      watchAggregator.handleDocumentChange(
        updatedTargets: updatedTargets,
        removedTargets: removedTargets,
        key: key,
        document: doc,
        targetDataProvider: { self.targetDataForAggregator($0) },
        hasRemoteKey: { self.hasRemoteKeyForAggregator($0, key: $1) }
      )
    case .existenceFilter(let targetID, let count, let bloom):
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
    case .watchTargetChange(let type, let targetIDs, let resumeToken, let cause, let readTime):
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
      if type == .noChange && targetIDs.isEmpty {
        let snapVer = readTime
        let lastRemote = (try? localStore.backend.targetCache.lastRemoteSnapshotVersion()) ?? .zero
        if snapVer != .zero && snapVer < lastRemote {
          return
        }
        await commitWatchSnapshot(version: snapVer)
      }
    }
  }

  private func handleWatchTargetRemovalError(targetIDs: [Int32], cause: GRPCStatus) async {
    for tid in targetIDs {
      sentWatchTargets.removeValue(forKey: tid)
      watchAggregator.removeTarget(tid)
      if let limbo = limboResolutionsByTarget.removeValue(forKey: tid) {
        limboTargetsByKey.removeValue(forKey: limbo.key)
        let noDoc = MutableDocument(key: limbo.key, state: .noDocument, version: .zero)
        let updated = (try? localStore.applyRemoteDocuments([noDoc], snapshotVersion: .zero)) ?? [limbo.key: noDoc]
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
      }
    }
  }

  func scheduleWatchReconnect() {
    watchReconnectTask?.cancel()
    let delaySeconds = watchBackoff.nextDelay(random: random)
    let delayNanos = UInt64(max(0, delaySeconds) * 1_000_000_000)
    watchReconnectTask = Task { [weak self] in
      if delayNanos > 0 {
        try? await Task.sleep(nanoseconds: delayNanos)
      }
      guard !Task.isCancelled else { return }
      await self?.performScheduledWatchReconnect()
    }
  }

  private func performScheduledWatchReconnect() async {
    watchReconnectTask = nil
    guard networkEnabled, !isTerminated, watchStream == nil else { return }
    guard !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty else { return }
    do {
      try await reopenActiveWatchTargets()
    } catch {
      if transport.supportsAutoReconnect && networkEnabled && !isTerminated {
        scheduleWatchReconnect()
      }
    }
  }

  func closeWatchStream(cancelReader: Bool = true) async {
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
    watchAggregator.reset()
  }
}
