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
    let remoteEvent = remoteStore.watchStream.aggregator.createRemoteEvent(
      snapshotVersion: version,
      targetDataProvider: { self.targetDataForAggregator($0) },
      isLimboTarget: { self.syncEngine.limboResolutionsByTarget[$0] != nil },
      hasRemoteKey: { self.hasRemoteKeyForAggregator($0, key: $1) }
    )

    let resolvedDocs: [DocumentKey: MutableDocument]
    let updatedTargets: [Int32: TargetData]
    do {
      (resolvedDocs, updatedTargets) = try localStore
        .runTransaction("commitWatchSnapshot") {
          let docs = try applyRemoteEventDocuments(remoteEvent, version: version)
          let targets = try updateTargetCacheForRemoteEvent(remoteEvent, version: version)
          return (docs, targets)
        }
    } catch {
      await closeWatchStream(cancelReader: true)
      if transport.supportsAutoReconnect,
         remoteStore.networkEnabled,
         !isTerminated,
         !syncEngine.activeTargetDataByID.isEmpty || !syncEngine.limboResolutionsByTarget.isEmpty {
        scheduleWatchReconnect()
      }
      return
    }

    updateLimboResolutionReceipts(for: remoteEvent)
    for (tid, td) in updatedTargets {
      syncEngine.activeTargetDataByID[tid] = td
    }

    let (emittedAny, removedLimboTIDs, freedLimboSlot) = recomputeViewsForRemoteEvent(
      remoteEvent,
      resolvedDocs: resolvedDocs
    )
    if emittedAny {
      notifySnapshotsInSync()
    }
    await flushRemovedLimboTargets(removedLimboTIDs)
    await resendMismatchedTargets(
      remoteEvent.targetMismatches,
      purposes: remoteEvent.targetMismatchPurposes
    )
    if freedLimboSlot || !syncEngine.enqueuedLimboDocs.isEmpty {
      await pumpEnqueuedLimboDocs()
    }
  }

  private func updateLimboResolutionReceipts(for remoteEvent: RemoteEvent) {
    // Limbo targets are removed only when `View.updateLimboDocuments()` emits removal.
    for (tid, tc) in remoteEvent.targetChanges {
      guard var limbo = syncEngine.limboResolutionsByTarget[tid] else { continue }
      if !tc.addedDocuments.isEmpty {
        limbo.documentReceived = true
        syncEngine.limboResolutionsByTarget[tid] = limbo
      } else if !tc.removedDocuments.isEmpty {
        limbo.documentReceived = false
        syncEngine.limboResolutionsByTarget[tid] = limbo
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
    let affectedTargetIDs = Set(remoteEvent.targetChanges.keys)
      .union(remoteEvent.targetMismatches)
    for tid in affectedTargetIDs {
      guard let oldTD = syncEngine.activeTargetDataByID[tid] else { continue }
      var td = oldTD
      let tc = remoteEvent.targetChanges[tid]
      if let tc {
        try localStore.backend.targetCache.removeMatchingKeys(
          tc.removedDocuments,
          forTargetID: tid
        )
        try localStore.backend.targetCache.addMatchingKeys(tc.addedDocuments, forTargetID: tid)
      }
      let isMismatch = remoteEvent.targetMismatches.contains(tid)
      if isMismatch {
        td.resumeToken = Data()
        td.snapshotVersion = .zero
        td.lastLimboFreeSnapshotVersion = .zero
        td.expectedCount = nil
      } else if let tc, !tc.resumeToken.isEmpty {
        td.resumeToken = tc.resumeToken
        if version > td.snapshotVersion { td.snapshotVersion = version }
      }
      updated[tid] = td
      // Mirrors `local_store.cc:403-439` (`ShouldPersistTargetData`): omit persisting
      // global resume-token-only updates for 5 minutes (300s) when no doc changes occurred.
      let timeDelta = td.snapshotVersion.seconds - oldTD.snapshotVersion.seconds
      let docChangeCount = tc.map {
        $0.addedDocuments.count + $0.modifiedDocuments.count + $0.removedDocuments.count
      } ?? 0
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
    -> (emittedAny: Bool, removedLimboTargetIDs: [Int32], freedLimboSlot: Bool) {
    var emittedAny = false
    var removedLimboTargetIDs: [Int32] = []
    var freedLimboSlot = false
    let orderedQueries = syncEngine.queryViewsByQuery.keys
      .sorted { $0.canonicalID < $1.canonicalID }
    for query in orderedQueries {
      guard let qv = syncEngine.queryViewsByQuery[query] else { continue }
      let tid = qv.targetID
      let tc = tid.flatMap { remoteEvent.targetChanges[$0] }
      let isPendingReset = tid.map { remoteEvent.targetMismatches.contains($0) } ?? false

      var docChanges = qv.view.computeDocumentChanges(resolvedDocs)
      if docChanges.needsRefill {
        do {
          let refilled = try localStore.executeQuery(qv.view.query, usePreviousResults: false)
          let refillMap = Dictionary(uniqueKeysWithValues: refilled.map { ($0.key, $0) })
          docChanges = qv.view.computeDocumentChanges(refillMap, previousChanges: docChanges)
        } catch {
          let status = GRPCStatus(
            code: .internal,
            message: "Failed to refill limit query from local cache: \(error)"
          )
          eventManager.deliverError(for: query, status: status)
          continue
        }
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
          } else {
            let outcome = recordRemoveLimboRefOutcome(key: key, targetID: tid)
            if outcome.freedSlot {
              freedLimboSlot = true
            }
            if let limboTID = outcome.wireTargetID {
              removedLimboTargetIDs.append(limboTID)
            }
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
        if eventManager.onViewSnapshot(snap, onlineState: remoteStore.onlineStateTracker.state) {
          emittedAny = true
        }
      }
      syncEngine.queryViewsByQuery[query] = qv
    }
    return (emittedAny, removedLimboTargetIDs, freedLimboSlot)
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
          let oldTD = syncEngine.activeTargetDataByID[tid],
          oldTD.snapshotVersion != .zero,
          oldTD.snapshotVersion > oldTD.lastLimboFreeSnapshotVersion
    else {
      return
    }
    var td = oldTD
    td.lastLimboFreeSnapshotVersion = oldTD.snapshotVersion
    syncEngine.activeTargetDataByID[tid] = td
    let limboFreeDelta =
      td.lastLimboFreeSnapshotVersion.seconds - oldTD.lastLimboFreeSnapshotVersion.seconds
    if oldTD.lastLimboFreeSnapshotVersion == .zero || limboFreeDelta >= 300 {
      try? localStore.runTransaction("advanceLimboFreeVersion") {
        try localStore.backend.targetCache.updateTargetData(td)
      }
    }
  }

  private func resendMismatchedTargets(
    _ mismatches: Set<Int32>,
    purposes: [Int32: QueryPurpose]
  ) async {
    for tid in mismatches.sorted() {
      guard !isTerminated,
            remoteStore.networkEnabled,
            var td = syncEngine.activeTargetDataByID[tid],
            let ws = remoteStore.watchStream.stream
      else {
        continue
      }
      let startStreamGen = remoteStore.watchStream.generation
      let purpose = purposes[tid] ?? .existenceFilterMismatch
      td.resumeToken = Data()
      td.snapshotVersion = .zero
      td.lastLimboFreeSnapshotVersion = .zero
      td.expectedCount = nil
      syncEngine.activeTargetDataByID[tid] = td
      remoteStore.watchStream.sentTargets[tid] = Data()
      remoteStore.watchStream.sentTargetReadTimes.removeValue(forKey: tid)
      remoteStore.watchStream.aggregator.recordPendingTargetRequest(tid)
      try? await ws.send(serializer.encodeListenRemoveTargetBytes(targetID: tid))

      // Re-verify stream and target liveness after `await` so targets unlistened during
      // `ws.send(removeTarget)` never emit a zombie `addTarget`.
      guard !isTerminated,
            remoteStore.networkEnabled,
            remoteStore.watchStream.generation == startStreamGen,
            let liveWS = remoteStore.watchStream.stream,
            let liveTD = syncEngine.activeTargetDataByID[tid]
      else {
        continue
      }
      remoteStore.watchStream.aggregator.recordPendingTargetRequest(tid)
      remoteStore.watchStream.requestCount += 1
      if let add = try? serializer
        .encodeListenAddTargetBytes(targetData: liveTD, purpose: purpose) {
        try? await liveWS.send(add)
      }
    }
  }

  func recordAddLimboRef(key: DocumentKey, targetID: Int32) {
    syncEngine.limboRefCountByKey[key, default: []].insert(targetID)
    if syncEngine.limboTargetsByKey[key] == nil, !syncEngine.enqueuedLimboDocs.contains(key) {
      syncEngine.enqueuedLimboDocs.append(key)
    }
  }

  func recordRemoveLimboRefOutcome(key: DocumentKey,
                                   targetID: Int32) -> (freedSlot: Bool, wireTargetID: Int32?) {
    syncEngine.limboRefCountByKey[key]?.remove(targetID)
    guard syncEngine.limboRefCountByKey[key]?.isEmpty ?? true else { return (false, nil) }
    syncEngine.limboRefCountByKey.removeValue(forKey: key)
    syncEngine.enqueuedLimboDocs.removeAll(where: { $0 == key })
    guard let tid = syncEngine.limboTargetsByKey.removeValue(forKey: key)
    else { return (false, nil) }
    syncEngine.limboResolutionsByTarget.removeValue(forKey: tid)
    let wasSent = remoteStore.watchStream.sentTargets.removeValue(forKey: tid) != nil
    remoteStore.watchStream.sentTargetReadTimes.removeValue(forKey: tid)
    return (true, wasSent ? tid : nil)
  }

  func recordRemoveLimboRef(key: DocumentKey, targetID: Int32) -> Int32? {
    recordRemoveLimboRefOutcome(key: key, targetID: targetID).wireTargetID
  }

  private func flushRemovedLimboTargets(_ limboTargetIDs: [Int32]) async {
    guard !limboTargetIDs.isEmpty else { return }
    let startStreamGen = remoteStore.watchStream.generation
    for tid in limboTargetIDs {
      guard !isTerminated,
            remoteStore.watchStream.generation == startStreamGen,
            syncEngine.limboResolutionsByTarget[tid] == nil,
            let ws = remoteStore.watchStream.stream
      else {
        return
      }
      remoteStore.watchStream.aggregator.recordPendingTargetRequest(tid)
      try? await ws.send(serializer.encodeListenRemoveTargetBytes(targetID: tid))
    }
  }

  func addLimboRef(key: DocumentKey, targetID: Int32) async {
    recordAddLimboRef(key: key, targetID: targetID)
    await pumpEnqueuedLimboDocs()
  }

  func removeLimboRef(key: DocumentKey, targetID: Int32) async {
    let outcome = recordRemoveLimboRefOutcome(key: key, targetID: targetID)
    if let tid = outcome.wireTargetID {
      await flushRemovedLimboTargets([tid])
    }
    if outcome.freedSlot {
      await pumpEnqueuedLimboDocs()
    }
  }

  func pumpEnqueuedLimboDocs() async {
    while !isTerminated, syncEngine.limboTargetsByKey.count < maxConcurrentLimboResolutions,
          !syncEngine.enqueuedLimboDocs.isEmpty {
      let key = syncEngine.enqueuedLimboDocs.removeFirst()
      guard !(syncEngine.limboRefCountByKey[key]?.isEmpty ?? true) else { continue }
      let tid = syncEngine.limboTargetIDGenerator.nextTargetID()
      syncEngine.limboTargetsByKey[key] = tid
      syncEngine.limboResolutionsByTarget[tid] = LimboResolution(key: key, documentReceived: false)
      let td = TargetData(target: Target(path: key.path), targetID: tid)
      if remoteStore.networkEnabled {
        try? await ensureWatchStreamAndSendTarget(td)
      }
    }
  }

  func emitLocalDocChanges(_ docs: [DocumentKey: MutableDocument]) async {
    guard !docs.isEmpty, !isTerminated else { return }
    var emitted = false
    var removedLimboTargetIDs: [Int32] = []
    var addedLimbo = false
    var freedLimboSlot = false

    let orderedQueries = syncEngine.queryViewsByQuery.keys
      .sorted { $0.canonicalID < $1.canonicalID }
    for query in orderedQueries {
      guard let qv = syncEngine.queryViewsByQuery[query] else { continue }
      var docChanges = qv.view.computeDocumentChanges(docs)
      if docChanges.needsRefill {
        do {
          let refilled = try localStore.executeQuery(qv.view.query, usePreviousResults: false)
          let refillMap = Dictionary(uniqueKeysWithValues: refilled.map { ($0.key, $0) })
          docChanges = qv.view.computeDocumentChanges(refillMap, previousChanges: docChanges)
        } catch {
          let status = GRPCStatus(
            code: .internal,
            message: "Failed to refill limit query from local cache: \(error)"
          )
          eventManager.deliverError(for: query, status: status)
          continue
        }
      }
      let res = qv.view.applyChanges(docChanges)
      if let tid = qv.targetID {
        for (key, isAdded) in res.limboChanges {
          if isAdded {
            recordAddLimboRef(key: key, targetID: tid)
            addedLimbo = true
          } else {
            let outcome = recordRemoveLimboRefOutcome(key: key, targetID: tid)
            if outcome.freedSlot {
              freedLimboSlot = true
            }
            if let limboTID = outcome.wireTargetID {
              removedLimboTargetIDs.append(limboTID)
            }
          }
        }
      }
      if let snap = res.snapshot {
        if eventManager.onViewSnapshot(snap, onlineState: remoteStore.onlineStateTracker.state) {
          emitted = true
        }
      }
      syncEngine.queryViewsByQuery[query] = qv
    }

    if emitted {
      notifySnapshotsInSync()
    }
    await flushRemovedLimboTargets(removedLimboTargetIDs)
    if addedLimbo || freedLimboSlot || !removedLimboTargetIDs.isEmpty {
      await pumpEnqueuedLimboDocs()
    }
  }
}
