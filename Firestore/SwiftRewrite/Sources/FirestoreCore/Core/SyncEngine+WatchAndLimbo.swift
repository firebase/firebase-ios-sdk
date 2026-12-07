// Cross-SDK provenance:
//   C++:     Firestore/core/src/core/sync_engine.{h,cc}
//   Android: firebase-firestore/.../core/SyncEngine.java
//   Web:     packages/firestore/src/core/sync_engine_impl.ts
// Swift divergence: Watch snapshot application, limbo reference tracking, and local view
// change propagation split out of `SyncEngine.swift` to stay within file line ceilings.

import FirestoreTransport
import Foundation

extension FirestoreClient {
  // MARK: - Watch Snapshot Application & Limbo Tracking

  func commitWatchSnapshot(version: SnapshotVersion) async {
    let remoteEvent = watchAggregator.createRemoteEvent(
      snapshotVersion: version,
      targetDataProvider: { self.targetDataForAggregator($0) },
      isLimboTarget: { self.limboResolutionsByTarget[$0] != nil },
      hasRemoteKey: { self.hasRemoteKeyForAggregator($0, key: $1) }
    )

    let resolvedDocs: [DocumentKey: MutableDocument]
    let updatedTargets: [Int32: TargetData]
    do {
      (resolvedDocs, updatedTargets) = try localStore.backend
        .runTransaction("commitWatchSnapshot") {
          let docs = try applyRemoteEventDocuments(remoteEvent, version: version)
          let targets = try updateTargetCacheForRemoteEvent(remoteEvent, version: version)
          return (docs, targets)
        }
    } catch {
      return
    }

    updateLimboResolutionReceipts(for: remoteEvent)
    for (tid, td) in updatedTargets {
      activeTargetDataByID[tid] = td
    }

    let (emittedAny, removedLimboTIDs) = recomputeViewsForRemoteEvent(
      remoteEvent,
      resolvedDocs: resolvedDocs
    )
    await flushRemovedLimboTargets(removedLimboTIDs)
    await resendMismatchedTargets(
      remoteEvent.targetMismatches,
      purposes: remoteEvent.targetMismatchPurposes
    )
    await pumpEnqueuedLimboDocs()
    if emittedAny {
      notifySnapshotsInSync()
    }
  }

  private func updateLimboResolutionReceipts(for remoteEvent: RemoteEvent) {
    // Limbo targets are removed only when `View.updateLimboDocuments()` emits removal.
    for (tid, tc) in remoteEvent.targetChanges {
      guard var limbo = limboResolutionsByTarget[tid] else { continue }
      if !tc.addedDocuments.isEmpty {
        limbo.documentReceived = true
        limboResolutionsByTarget[tid] = limbo
      } else if !tc.removedDocuments.isEmpty {
        limbo.documentReceived = false
        limboResolutionsByTarget[tid] = limbo
      }
    }
  }

  private func applyRemoteEventDocuments(_ remoteEvent: RemoteEvent,
                                         version: SnapshotVersion) throws
    -> [DocumentKey: MutableDocument] {
    if !remoteEvent.documentUpdates.isEmpty {
      return try localStore.applyRemoteDocuments(
        Array(remoteEvent.documentUpdates.values),
        snapshotVersion: version
      )
    }
    if version != .zero {
      let lastVer = try localStore.backend.targetCache.lastRemoteSnapshotVersion()
      if version > lastVer {
        try localStore.backend.targetCache.setLastRemoteSnapshotVersion(version)
      }
    }
    return [:]
  }

  private func updateTargetCacheForRemoteEvent(_ remoteEvent: RemoteEvent,
                                               version: SnapshotVersion) throws
    -> [Int32: TargetData] {
    var updated: [Int32: TargetData] = [:]
    for (tid, tc) in remoteEvent.targetChanges {
      guard let oldTD = activeTargetDataByID[tid] else { continue }
      var td = oldTD
      try localStore.backend.targetCache.removeMatchingKeys(tc.removedDocuments, forTargetID: tid)
      try localStore.backend.targetCache.addMatchingKeys(tc.addedDocuments, forTargetID: tid)
      let isMismatch = remoteEvent.targetMismatches.contains(tid)
      if isMismatch {
        td.resumeToken = Data()
        td.snapshotVersion = .zero
        td.lastLimboFreeSnapshotVersion = .zero
      } else if !tc.resumeToken.isEmpty {
        td.resumeToken = tc.resumeToken
        if version > td.snapshotVersion { td.snapshotVersion = version }
      }
      updated[tid] = td
      // Mirrors `local_store.cc:403-439` (`ShouldPersistTargetData`): omit persisting
      // global resume-token-only updates for 5 minutes (300s) when no doc changes occurred.
      let timeDelta = td.snapshotVersion.seconds - oldTD.snapshotVersion.seconds
      let docChangeCount =
        tc.addedDocuments.count + tc.modifiedDocuments.count + tc.removedDocuments.count
      let shouldPersist =
        isMismatch || oldTD.resumeToken.isEmpty || timeDelta >= 300 || docChangeCount > 0
      if shouldPersist {
        try localStore.backend.targetCache.updateTargetData(td)
      }
    }
    return updated
  }

  /// Synchronously recomputes all active query views, updates in-memory limbo bookkeeping, and
  /// delivers snapshots with zero `await` suspension points so concurrent `listen`/`unlisten`
  /// operations cannot be overwritten by stale `ActiveQueryView` copies (`sync_engine.cc:515-568`).
  private func recomputeViewsForRemoteEvent(_ remoteEvent: RemoteEvent,
                                            resolvedDocs: [DocumentKey: MutableDocument])
    -> (emittedAny: Bool, removedLimboTargetIDs: [
      Int32
    ]) {
    var emittedAny = false
    var removedLimboTargetIDs: [Int32] = []
    for qcid in queryViewsByCanonical.keys.sorted() {
      guard var qv = queryViewsByCanonical[qcid] else { continue }
      let tid = qv.targetID
      let tc = tid.flatMap { remoteEvent.targetChanges[$0] }
      let isPendingReset = tid.map { remoteEvent.targetMismatches.contains($0) } ?? false

      var docChanges = qv.view.computeDocumentChanges(resolvedDocs)
      if docChanges.needsRefill,
         let refilled = try? localStore.executeQuery(qv.view.query, usePreviousResults: false) {
        let refillMap = Dictionary(uniqueKeysWithValues: refilled.map { ($0.key, $0) })
        docChanges = qv.view.computeDocumentChanges(refillMap, previousChanges: docChanges)
      }
      let res = qv.view.applyChanges(
        docChanges,
        targetChange: tc,
        targetIsPendingReset: isPendingReset
      )

      if let tid {
        for (key, isAdded) in res.limboChanges {
          if isAdded {
            recordAddLimboRef(key: key, targetID: tid)
          } else if let limboTID = recordRemoveLimboRef(key: key, targetID: tid) {
            removedLimboTargetIDs.append(limboTID)
          }
        }
        advanceLimboFreeVersionIfSynced(
          targetID: tid,
          view: qv.view,
          snapshot: res.snapshot,
          isPendingReset: isPendingReset
        )
      }

      if let snap = res.snapshot {
        for (tok, var reg) in qv.registrations {
          if reg.onViewSnapshot(snap, onlineState: onlineStateTracker.state) {
            emittedAny = true
          }
          qv.registrations[tok] = reg
        }
      }
      queryViewsByCanonical[qcid] = qv
    }
    return (emittedAny, removedLimboTargetIDs)
  }

  private func advanceLimboFreeVersionIfSynced(targetID tid: Int32,
                                               view: View,
                                               snapshot: ViewSnapshot?,
                                               isPendingReset: Bool) {
    // Mirrors `local_store.cc:463-482` (`NotifyLocalViewChanges`): advance
    // `lastLimboFreeSnapshotVersion` when the view emits a synced, limbo-free snapshot, and
    // only persist to `targetCache` when `ShouldPersistTargetData` allows it.
    guard !isPendingReset,
          let snap = snapshot,
          !snap.isFromCache,
          view.syncState == .synced,
          view.limboDocuments.isEmpty,
          let oldTD = activeTargetDataByID[tid],
          oldTD.snapshotVersion != .zero,
          oldTD.snapshotVersion > oldTD.lastLimboFreeSnapshotVersion
    else {
      return
    }
    var td = oldTD
    td.lastLimboFreeSnapshotVersion = oldTD.snapshotVersion
    activeTargetDataByID[tid] = td
    let limboFreeDelta =
      td.lastLimboFreeSnapshotVersion.seconds - oldTD.lastLimboFreeSnapshotVersion.seconds
    if oldTD.lastLimboFreeSnapshotVersion == .zero || limboFreeDelta >= 300 {
      try? localStore.backend.targetCache.updateTargetData(td)
    }
  }

  private func resendMismatchedTargets(
    _ mismatches: Set<Int32>,
    purposes: [Int32: QueryPurpose]
  ) async {
    for tid in mismatches.sorted() {
      guard !isTerminated,
            networkEnabled,
            var td = activeTargetDataByID[tid],
            let ws = watchStream
      else {
        continue
      }
      let startStreamGen = remoteState.watchStreamGeneration
      let purpose = purposes[tid] ?? .existenceFilterMismatch
      td.resumeToken = Data()
      td.expectedCount = nil
      activeTargetDataByID[tid] = td
      sentWatchTargets[tid] = Data()
      sentWatchTargetReadTimes.removeValue(forKey: tid)
      watchAggregator.recordPendingTargetRequest(tid)
      try? await ws.send(serializer.encodeListenRemoveTargetBytes(targetID: tid))

      // Re-verify stream and target liveness after `await` so targets unlistened during
      // `ws.send(removeTarget)` never emit a zombie `addTarget`.
      guard !isTerminated,
            networkEnabled,
            remoteState.watchStreamGeneration == startStreamGen,
            let liveWS = watchStream,
            let liveTD = activeTargetDataByID[tid]
      else {
        continue
      }
      watchAggregator.recordPendingTargetRequest(tid)
      watchStreamRequestCount += 1
      if let add = try? serializer
        .encodeListenAddTargetBytes(targetData: liveTD, purpose: purpose) {
        try? await liveWS.send(add)
      }
    }
  }

  func recordAddLimboRef(key: DocumentKey, targetID: Int32) {
    limboRefCountByKey[key, default: []].insert(targetID)
    if limboTargetsByKey[key] == nil, !enqueuedLimboDocs.contains(key) {
      enqueuedLimboDocs.append(key)
    }
  }

  func recordRemoveLimboRef(key: DocumentKey, targetID: Int32) -> Int32? {
    limboRefCountByKey[key]?.remove(targetID)
    guard limboRefCountByKey[key]?.isEmpty ?? true else { return nil }
    limboRefCountByKey.removeValue(forKey: key)
    enqueuedLimboDocs.removeAll(where: { $0 == key })
    guard let tid = limboTargetsByKey.removeValue(forKey: key) else { return nil }
    limboResolutionsByTarget.removeValue(forKey: tid)
    sentWatchTargets.removeValue(forKey: tid)
    return tid
  }

  private func flushRemovedLimboTargets(_ limboTargetIDs: [Int32]) async {
    guard !limboTargetIDs.isEmpty else { return }
    for tid in limboTargetIDs {
      guard !isTerminated, let ws = watchStream else { return }
      watchAggregator.recordPendingTargetRequest(tid)
      try? await ws.send(serializer.encodeListenRemoveTargetBytes(targetID: tid))
    }
  }

  func addLimboRef(key: DocumentKey, targetID: Int32) async {
    recordAddLimboRef(key: key, targetID: targetID)
    await pumpEnqueuedLimboDocs()
  }

  func removeLimboRef(key: DocumentKey, targetID: Int32) async {
    if let tid = recordRemoveLimboRef(key: key, targetID: targetID) {
      await flushRemovedLimboTargets([tid])
      await pumpEnqueuedLimboDocs()
    }
  }

  func pumpEnqueuedLimboDocs() async {
    while !isTerminated, limboTargetsByKey.count < maxConcurrentLimboResolutions,
          !enqueuedLimboDocs.isEmpty {
      let key = enqueuedLimboDocs.removeFirst()
      guard !(limboRefCountByKey[key]?.isEmpty ?? true) else { continue }
      let tid = nextLimboTargetID
      nextLimboTargetID += 2
      limboTargetsByKey[key] = tid
      limboResolutionsByTarget[tid] = LimboResolution(key: key, documentReceived: false)
      let td = TargetData(target: Target(path: key.path), targetID: tid)
      if networkEnabled {
        try? await ensureWatchStreamAndSendTarget(td)
      }
    }
  }

  func emitLocalDocChanges(_ docs: [DocumentKey: MutableDocument]) async {
    guard !docs.isEmpty, !isTerminated else { return }
    var emitted = false
    var removedLimboTargetIDs: [Int32] = []
    var addedLimbo = false

    for cid in queryViewsByCanonical.keys.sorted() {
      guard var qv = queryViewsByCanonical[cid] else { continue }
      var docChanges = qv.view.computeDocumentChanges(docs)
      if docChanges.needsRefill,
         let refilled = try? localStore.executeQuery(qv.view.query, usePreviousResults: false) {
        let refillMap = Dictionary(uniqueKeysWithValues: refilled.map { ($0.key, $0) })
        docChanges = qv.view.computeDocumentChanges(refillMap, previousChanges: docChanges)
      }
      let res = qv.view.applyChanges(docChanges)
      if let tid = qv.targetID {
        for (key, isAdded) in res.limboChanges {
          if isAdded {
            recordAddLimboRef(key: key, targetID: tid)
            addedLimbo = true
          } else if let limboTID = recordRemoveLimboRef(key: key, targetID: tid) {
            removedLimboTargetIDs.append(limboTID)
          }
        }
      }
      if let snap = res.snapshot {
        for (tok, var reg) in qv.registrations {
          if reg.onViewSnapshot(snap, onlineState: onlineStateTracker.state) {
            emitted = true
          }
          qv.registrations[tok] = reg
        }
      }
      queryViewsByCanonical[cid] = qv
    }

    await flushRemovedLimboTargets(removedLimboTargetIDs)
    if addedLimbo || !removedLimboTargetIDs.isEmpty {
      await pumpEnqueuedLimboDocs()
    }
    if emitted { notifySnapshotsInSync() }
  }
}
