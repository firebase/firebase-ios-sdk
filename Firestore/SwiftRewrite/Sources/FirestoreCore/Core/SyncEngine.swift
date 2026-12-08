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
// Swift divergence: implemented as an actor-isolated extension on `FirestoreClient` so view,
// target, limbo, and one-shot listener maps share one serial executor with zero locks.

import FirestoreTransport
import Foundation

/// Composite key isolating pending mutation completions and waiters per authenticated user.
struct UserBatchKey: Hashable, Sendable {
  let user: User
  let batchID: Int32
}

/// Coordinates active `QueryView`s, target allocations, limbo document resolutions, one-shot
/// read waiters, and pending user write waiters, mirroring C++ `SyncEngine` and Android
/// `SyncEngine.java`.
///
/// Owned strictly inside `FirestoreClient`'s serial actor isolation domain.
final class SyncEngine {
  struct OneShotRead {
    let source: GetSource
    let isDocumentQuery: Bool
    let token: Int32
    let onComplete: @Sendable (Result<ViewSnapshot, any Error>) -> Void
  }

  struct OneShotPendingMeta {
    let source: GetSource
    let isDocumentQuery: Bool
  }

  struct PendingWritesWaiter {
    let id: Int32
    let onComplete: @Sendable (Result<Void, any Error>) -> Void
  }

  var nextListenerToken: Int32 = 1
  var limboTargetIDGenerator = TargetIdGenerator.syncEngineGenerator()

  // Separate Target tracking (targetID -> TargetData) from Query View tracking (Query ->
  // QueryView) so mirror queries (e.g. limitToFirst & limitToLast with same Target) share
  // one TargetID without string canonicalID collisions.
  var activeTargetDataByID: [Int32: TargetData] = [:]
  var targetIDByTarget: [Target: Int32] = [:]
  var queryViewsByQuery: [Query: QueryView] = [:]
  var queriesByTargetID: [Int32: Set<Query>] = [:]

  // Limbo reference tracking (mirrors SyncEngine::limbo_document_refs_)
  var limboRefCountByKey: [DocumentKey: Set<Int32>] = [:]
  var limboTargetsByKey: [DocumentKey: Int32] = [:]
  var limboResolutionsByTarget: [Int32: LimboResolution] = [:]
  var enqueuedLimboDocs: [DocumentKey] = []

  // User write tracking & waiters
  var pendingWritesWaiters: [Int32: [PendingWritesWaiter]] = [:]
  var sessionWriteBatchIDs: [User: Set<Int32>] = [:]
  var userWriteCompletions: [UserBatchKey: @Sendable (GRPCStatus?) -> Void] = [:]
  var userWriteWaiters: [UserBatchKey: CheckedContinuation<Void, any Error>] = [:]
  var userEarlyWriteResults: [UserBatchKey: GRPCStatus?] = [:]
  var pendingWriteAndWaitKeys: Set<UserBatchKey> = []

  // One-shot read waiters
  var oneShotReads: [Int32: OneShotRead] = [:]
  var oneShotPendingMeta: [Int32: OneShotPendingMeta] = [:]
  var oneShotPendingCallbacks: [Int32: @Sendable (Result<ViewSnapshot, any Error>) -> Void] = [:]
  var earlyOneShotResults: [Int32: Result<ViewSnapshot, any Error>] = [:]

  func nextToken() -> Int32 {
    let tok = nextListenerToken
    nextListenerToken += 1
    return tok
  }

  func activeTargetData(for target: Target) -> TargetData? {
    targetIDByTarget[target].flatMap { activeTargetDataByID[$0] }
  }

  /// Collects all document keys pinned in memory by active views (including cache-only views)
  /// and active or enqueued limbo document resolutions so LRU GC never evicts them.
  func activePinnedDocumentKeys() -> Set<DocumentKey> {
    var pinned = Set<DocumentKey>()
    for qv in queryViewsByQuery.values {
      for doc in qv.view.documents {
        pinned.insert(doc.key)
      }
      pinned.formUnion(qv.view.limboDocuments)
    }
    pinned.formUnion(limboRefCountByKey.keys)
    pinned.formUnion(limboTargetsByKey.keys)
    pinned.formUnion(enqueuedLimboDocs)
    return pinned
  }

  func failWaitersOnTermination() {
    let reads = oneShotReads
    let pendingCallbacks = oneShotPendingCallbacks
    oneShotReads.removeAll()
    oneShotPendingMeta.removeAll()
    oneShotPendingCallbacks.removeAll()
    earlyOneShotResults.removeAll()
    for (_, entry) in reads {
      entry.onComplete(.failure(EngineError.failedPrecondition("Engine terminated")))
    }
    for (_, callback) in pendingCallbacks {
      callback(.failure(EngineError.failedPrecondition("Engine terminated")))
    }
    let terminatedErr = EngineError.failedPrecondition("The client has already been terminated.")
    let pendingWaiters = pendingWritesWaiters
    pendingWritesWaiters.removeAll(keepingCapacity: false)
    for waiters in pendingWaiters.values {
      for w in waiters {
        w.onComplete(.failure(terminatedErr))
      }
    }
  }

  func failUserWriteWaitersOnTermination() {
    let waiters = userWriteWaiters
    userWriteWaiters.removeAll(keepingCapacity: false)
    userWriteCompletions.removeAll(keepingCapacity: false)
    userEarlyWriteResults.removeAll(keepingCapacity: false)
    pendingWriteAndWaitKeys.removeAll(keepingCapacity: false)
    for (_, cont) in waiters {
      cont.resume(throwing: EngineError.failedPrecondition("Engine terminated"))
    }
  }

  func clearOnTermination() {
    let terminatedErr = EngineError.failedPrecondition("The client has already been terminated.")
    activeTargetDataByID.removeAll(keepingCapacity: false)
    targetIDByTarget.removeAll(keepingCapacity: false)
    queryViewsByQuery.removeAll(keepingCapacity: false)
    queriesByTargetID.removeAll(keepingCapacity: false)
    limboRefCountByKey.removeAll(keepingCapacity: false)
    limboTargetsByKey.removeAll(keepingCapacity: false)
    limboResolutionsByTarget.removeAll(keepingCapacity: false)
    enqueuedLimboDocs.removeAll(keepingCapacity: false)
    let lateWaiters = pendingWritesWaiters
    pendingWritesWaiters.removeAll(keepingCapacity: false)
    for waiters in lateWaiters.values {
      for w in waiters {
        w.onComplete(.failure(terminatedErr))
      }
    }
    sessionWriteBatchIDs.removeAll(keepingCapacity: false)
  }
}

public extension FirestoreClient {
  // MARK: - Listen / Unlisten

  func listen(to query: Query,
              includeMetadataChanges: Bool = false,
              source: ListenSource = .default,
              onSnapshot: @escaping @Sendable (Result<ViewSnapshot, GRPCStatus>) -> Void = { _ in
              }) async throws -> Int32 {
    try await listenInternal(
      to: query,
      includeMetadataChanges: includeMetadataChanges,
      source: source,
      waitForSyncWhenOnline: false,
      onSnapshot: onSnapshot
    )
  }

  internal struct DetachedWatchWork: Sendable {
    let startStreamGen: UInt64
    let targetRemoveID: Int32?
    let removedLimboTargetIDs: [Int32]
    let shouldPumpLimbo: Bool

    static let empty = DetachedWatchWork(
      startStreamGen: 0,
      targetRemoveID: nil,
      removedLimboTargetIDs: [],
      shouldPumpLimbo: false
    )
  }

  internal func listenInternal(to query: Query,
                               includeMetadataChanges: Bool,
                               source: ListenSource,
                               waitForSyncWhenOnline: Bool,
                               onSnapshot: @escaping @Sendable (Result<ViewSnapshot, GRPCStatus>)
                                 -> Void) async throws -> Int32 {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    let target = query.toTarget()
    let token = syncEngine.nextListenerToken
    syncEngine.nextListenerToken += 1
    let listensToServer = (source != .cache)

    if var existingView = syncEngine.queryViewsByQuery[query] {
      return try await attachToExistingView(
        &existingView,
        query: query,
        target: target,
        token: token,
        includeMetadataChanges: includeMetadataChanges,
        source: source,
        waitForSyncWhenOnline: waitForSyncWhenOnline,
        listensToServer: listensToServer,
        onSnapshot: onSnapshot
      )
    }

    return try await createNewQueryView(
      query: query,
      target: target,
      token: token,
      includeMetadataChanges: includeMetadataChanges,
      source: source,
      waitForSyncWhenOnline: waitForSyncWhenOnline,
      listensToServer: listensToServer,
      onSnapshot: onSnapshot
    )
  }

  private func attachToExistingView(_ existingView: inout QueryView,
                                    query: Query,
                                    target: Target,
                                    token: Int32,
                                    includeMetadataChanges: Bool,
                                    source: ListenSource,
                                    waitForSyncWhenOnline: Bool,
                                    listensToServer: Bool,
                                    onSnapshot: @escaping @Sendable (Result<
                                      ViewSnapshot,
                                      GRPCStatus
                                    >) -> Void) async throws -> Int32 {
    var isNewWatchTarget = false
    var upgradedRemoteKeys: Set<DocumentKey> = []
    var addedLimboKeys: [DocumentKey] = []
    var upgradeSnapshot: ViewSnapshot?

    if listensToServer && existingView.targetID == nil {
      let (tid, created) = try allocateOrReuseTarget(target: target)
      existingView.targetID = tid
      syncEngine.queriesByTargetID[tid, default: []].insert(query)
      isNewWatchTarget = created
      upgradedRemoteKeys = try localStore.backend.targetCache.matchingKeys(forTargetID: tid)
      existingView.view.hydrateSyncedDocuments(upgradedRemoteKeys)

      let sharedTargetIsCurrent: Bool = {
        guard !created, let siblingQueries = syncEngine.queriesByTargetID[tid] else { return false }
        return siblingQueries.contains {
          $0 != query && syncEngine.queryViewsByQuery[$0]?.view.current == true
        }
      }()
      if sharedTargetIsCurrent {
        let resumeToken = syncEngine.activeTargetDataByID[tid]?.resumeToken ?? Data()
        let empty = existingView.view.computeDocumentChanges([:])
        let applyRes = existingView.view.applyChanges(
          empty,
          targetChange: TargetChange(resumeToken: resumeToken, current: true)
        )
        upgradeSnapshot = applyRes.snapshot
        addedLimboKeys = applyRes.limboChanges.filter(\.isAdded).map(\.key)
      }
    }

    var raised = false
    if let upgradeSnap = upgradeSnapshot {
      if eventManager.onViewSnapshot(
        upgradeSnap,
        onlineState: remoteStore.onlineStateTracker.state
      ) {
        raised = true
      }
    }

    let listener = QueryListener(
      token: token,
      query: query,
      options: ListenOptions(
        includeMetadataChanges: includeMetadataChanges,
        waitForSyncWhenOnline: waitForSyncWhenOnline,
        source: source
      ),
      onSnapshot: onSnapshot
    )
    let hasCachedResults =
      existingView.targetID
        .flatMap { !(syncEngine.activeTargetDataByID[$0]?.resumeToken.isEmpty ?? true) }
        ?? false
    let currentSnap = existingView.view.currentSnapshot(hasCachedResults: hasCachedResults)
    if eventManager.addQueryListener(
      listener,
      initialSnapshot: currentSnap,
      onlineState: remoteStore.onlineStateTracker.state
    ) {
      raised = true
    }
    syncEngine.queryViewsByQuery[query] = existingView

    if let tid = existingView.targetID, !addedLimboKeys.isEmpty {
      for key in addedLimboKeys {
        recordAddLimboRef(key: key, targetID: tid)
      }
    }

    if raised {
      notifySnapshotsInSync()
    }

    if isNewWatchTarget && remoteStore.networkEnabled, let tid = existingView.targetID,
       var td = syncEngine.activeTargetDataByID[tid] {
      if !td.resumeToken.isEmpty || td.snapshotVersion != .zero {
        td.expectedCount = Int32(upgradedRemoteKeys.count)
        syncEngine.activeTargetDataByID[tid] = td
      }
      try await startWatchTargetOrRollback(targetData: td, token: token)
    }
    if !addedLimboKeys.isEmpty {
      await pumpEnqueuedLimboDocs()
    }
    return token
  }

  private func createNewQueryView(query: Query,
                                  target: Target,
                                  token: Int32,
                                  includeMetadataChanges: Bool,
                                  source: ListenSource,
                                  waitForSyncWhenOnline: Bool,
                                  listensToServer: Bool,
                                  onSnapshot: @escaping @Sendable (Result<ViewSnapshot,
                                    GRPCStatus>) -> Void) async throws -> Int32 {
    var targetID: Int32? = nil
    var isNewWatchTarget = false
    var resumedResumeToken = Data()
    var remoteKeys: Set<DocumentKey> = []

    if listensToServer {
      let (tid, created) = try allocateOrReuseTarget(target: target)
      targetID = tid
      isNewWatchTarget = created
      resumedResumeToken = syncEngine.activeTargetDataByID[tid]?.resumeToken ?? Data()
      remoteKeys = try localStore.backend.targetCache.matchingKeys(forTargetID: tid)
    }

    let view = View(query: query, remoteDocuments: remoteKeys)
    let activeTD = targetID.flatMap { syncEngine.activeTargetDataByID[$0] }
    let initialDocs = try localStore.executeQuery(
      query,
      usePreviousResults: true,
      activeTargetData: activeTD
    )
    let initialDocMap = Dictionary(uniqueKeysWithValues: initialDocs.map { ($0.key, $0) })
    let docChanges = view.computeDocumentChanges(initialDocMap)
    let sharedTargetIsCurrent: Bool = {
      guard !isNewWatchTarget, let tid = targetID,
            let siblingQueries = syncEngine.queriesByTargetID[tid]
      else {
        return false
      }
      return siblingQueries.contains { syncEngine.queryViewsByQuery[$0]?.view.current == true }
    }()
    let initialTargetChange: TargetChange? =
      (sharedTargetIsCurrent || !resumedResumeToken.isEmpty)
        ? TargetChange(resumeToken: resumedResumeToken, current: sharedTargetIsCurrent)
        : nil
    let applyRes = view.applyChanges(docChanges, targetChange: initialTargetChange)

    let listener = QueryListener(
      token: token,
      query: query,
      options: ListenOptions(
        includeMetadataChanges: includeMetadataChanges,
        waitForSyncWhenOnline: waitForSyncWhenOnline,
        source: source
      ),
      onSnapshot: onSnapshot
    )
    let snapToDeliver =
      applyRes.snapshot ?? view.currentSnapshot(hasCachedResults: !resumedResumeToken.isEmpty)
    let raised = eventManager.addQueryListener(
      listener,
      initialSnapshot: snapToDeliver,
      onlineState: remoteStore.onlineStateTracker.state
    )

    syncEngine.queryViewsByQuery[query] = QueryView(
      query: query,
      targetID: targetID,
      view: view
    )
    if let tid = targetID {
      syncEngine.queriesByTargetID[tid, default: []].insert(query)
    }

    var addedLimbo = false
    if let tid = targetID, !applyRes.limboChanges.isEmpty {
      for (key, isAdded) in applyRes.limboChanges where isAdded {
        recordAddLimboRef(key: key, targetID: tid)
        addedLimbo = true
      }
    }

    if raised {
      notifySnapshotsInSync()
    }

    if isNewWatchTarget && remoteStore.networkEnabled, let tid = targetID,
       var td = syncEngine.activeTargetDataByID[tid] {
      if !td.resumeToken.isEmpty || td.snapshotVersion != .zero {
        td.expectedCount = Int32(remoteKeys.count)
        syncEngine.activeTargetDataByID[tid] = td
      }
      try await startWatchTargetOrRollback(targetData: td, token: token)
    }
    if addedLimbo {
      await pumpEnqueuedLimboDocs()
    }
    return token
  }

  private func startWatchTargetOrRollback(targetData td: TargetData, token: Int32) async throws {
    if transport.supportsAutoReconnect {
      let tid = td.targetID
      Task { [weak self] in
        await self?.startWatchTargetInBackground(targetID: tid)
      }
    } else {
      do {
        try await ensureWatchStreamAndSendTarget(td)
      } catch {
        try? await unlisten(token: token)
        throw error
      }
    }
  }

  private func allocateOrReuseTarget(target: Target) throws -> (Int32, Bool) {
    if let existingTID = syncEngine.targetIDByTarget[target],
       syncEngine.activeTargetDataByID[existingTID] != nil {
      return (existingTID, false)
    }
    let td: TargetData = try localStore.runTransaction("allocateTarget") {
      let seq = try localStore.backend.targetCache.nextSequenceNumber()
      if let persisted = try localStore.backend.targetCache.targetData(for: target) {
        let refreshed = TargetData(
          target: persisted.target,
          targetID: persisted.targetID,
          sequenceNumber: seq,
          snapshotVersion: persisted.snapshotVersion,
          lastLimboFreeSnapshotVersion: persisted.lastLimboFreeSnapshotVersion,
          resumeToken: persisted.resumeToken,
          expectedCount: persisted.expectedCount
        )
        try localStore.backend.targetCache.updateTargetData(refreshed)
        return refreshed
      } else {
        let newTID = try localStore.backend.targetCache.allocateTargetID()
        let created = TargetData(target: target, targetID: newTID, sequenceNumber: seq)
        try localStore.backend.targetCache.addTargetData(created)
        return created
      }
    }
    syncEngine.activeTargetDataByID[td.targetID] = td
    syncEngine.targetIDByTarget[target] = td.targetID
    return (td.targetID, true)
  }

  func unlisten(token: Int32) async throws {
    guard !isTerminated else { return }
    let (removedViewKeys, work) = try detachListenerLocally(token: token)
    await flushDetachedWatchWork(work)
    guard !isTerminated else { return }
    if case let .memory(eagerGC) = localStore.persistenceMode, eagerGC, !removedViewKeys.isEmpty {
      let remainingViewKeys = Set(syncEngine.queryViewsByQuery.values
        .flatMap { $0.view.documents.map(\.key) })
      try localStore.collectEagerOrphans(candidates: removedViewKeys.subtracting(remainingViewKeys))
    }
  }

  private func releaseTargetIfUnused(targetID: Int32,
                                     query: Query,
                                     viewLimboDocs: Set<DocumentKey>) throws -> DetachedWatchWork {
    // Detach this query from the shared target before inspecting limbo refs so surviving mirror
    // queries sharing `targetID` keep their limbo resolutions alive (`sync_engine.cc:210`).
    syncEngine.queriesByTargetID[targetID]?.remove(query)
    let remainingQueries = syncEngine.queriesByTargetID[targetID] ?? []

    var removedLimboTargetIDs: [Int32] = []
    var freedLimboSlot = false
    for key in viewLimboDocs {
      let stillHeldBySibling = remainingQueries.contains {
        syncEngine.queryViewsByQuery[$0]?.view.limboDocuments.contains(key) == true
      }
      if !stillHeldBySibling {
        let outcome = recordRemoveLimboRefOutcome(key: key, targetID: targetID)
        if outcome.freedSlot {
          freedLimboSlot = true
        }
        if let limboTID = outcome.wireTargetID {
          removedLimboTargetIDs.append(limboTID)
        }
      }
    }

    let startStreamGen = remoteStore.watchStream.generation
    var targetRemoveID: Int32?
    if remainingQueries.isEmpty {
      syncEngine.queriesByTargetID.removeValue(forKey: targetID)
      if let td = syncEngine.activeTargetDataByID.removeValue(forKey: targetID) {
        if syncEngine.targetIDByTarget[td.target] == targetID {
          syncEngine.targetIDByTarget.removeValue(forKey: td.target)
        }
        let wasSentOnWatch = remoteStore.watchStream.sentTargets
          .removeValue(forKey: targetID) != nil
        remoteStore.watchStream.sentTargetReadTimes.removeValue(forKey: targetID)

        // Perform all local target-cache and eager-GC updates synchronously inside one transaction
        // BEFORE awaiting `ws.send`, so a re-listen interleaved during `await` never loses state.
        if case let .memory(eagerGC) = localStore.persistenceMode, eagerGC {
          try localStore.runTransaction("releaseTarget") {
            let orphaned = (try? localStore.backend.targetCache
              .matchingKeys(forTargetID: targetID)) ?? []
            try localStore.backend.targetCache.removeTargetData(td)
            let viewKeys = Set(
              syncEngine.queryViewsByQuery.values.flatMap { $0.view.documents.map(\.key) }
            )
            try localStore.collectEagerOrphans(candidates: orphaned.subtracting(viewKeys))
          }
        } else {
          try? localStore.runTransaction("releaseTarget") {
            let nextSeq = try localStore.backend.targetCache.nextSequenceNumber()
            let updatedTD = TargetData(
              target: td.target,
              targetID: td.targetID,
              sequenceNumber: nextSeq,
              snapshotVersion: td.snapshotVersion,
              lastLimboFreeSnapshotVersion: td.lastLimboFreeSnapshotVersion,
              resumeToken: td.resumeToken,
              expectedCount: td.expectedCount
            )
            try localStore.backend.targetCache.updateTargetData(updatedTD)
          }
        }

        if wasSentOnWatch, remoteStore.watchStream.stream != nil {
          targetRemoveID = targetID
        }
      }
      if remoteStore.networkEnabled, syncEngine.activeTargetDataByID.isEmpty,
         syncEngine.limboResolutionsByTarget.isEmpty {
        if let nextState = remoteStore.onlineStateTracker.updateState(.unknown) {
          broadcastOnlineState(nextState)
        }
        scheduleWatchIdleTimerIfNeeded()
      }
    }

    return DetachedWatchWork(
      startStreamGen: startStreamGen,
      targetRemoveID: targetRemoveID,
      removedLimboTargetIDs: removedLimboTargetIDs,
      shouldPumpLimbo: freedLimboSlot || !removedLimboTargetIDs.isEmpty
    )
  }

  internal func detachListenerLocally(token: Int32) throws -> (
    removedViewKeys: Set<DocumentKey>,
    watchWork: DetachedWatchWork
  ) {
    guard let removed = eventManager.removeQueryListener(token: token),
          var qv = syncEngine.queryViewsByQuery[removed.query]
    else {
      return ([], .empty)
    }
    let query = removed.query
    if removed.hasRemainingListeners {
      if !removed.stillNeedsRemoteStore, let tid = qv.targetID {
        let oldLimboDocs = qv.view.limboDocuments
        qv.view.detachFromRemoteStore()
        qv.targetID = nil
        syncEngine.queryViewsByQuery[query] = qv
        let work = try releaseTargetIfUnused(
          targetID: tid,
          query: query,
          viewLimboDocs: oldLimboDocs
        )
        return ([], work)
      }
      syncEngine.queryViewsByQuery[query] = qv
      return ([], .empty)
    }

    syncEngine.queryViewsByQuery.removeValue(forKey: query)
    let removedViewKeys = Set(qv.view.documents.map(\.key))
    let work: DetachedWatchWork
    if let targetID = qv.targetID {
      work = try releaseTargetIfUnused(
        targetID: targetID,
        query: query,
        viewLimboDocs: qv.view.limboDocuments
      )
    } else {
      work = .empty
    }
    return (removedViewKeys, work)
  }

  internal func detachOneShotListenerLocally(token: Int32) -> DetachedWatchWork {
    guard !isTerminated else { return .empty }
    guard let (removedViewKeys, work) = try? detachListenerLocally(token: token) else {
      return .empty
    }
    if case let .memory(eagerGC) = localStore.persistenceMode, eagerGC, !removedViewKeys.isEmpty {
      let remainingViewKeys = Set(syncEngine.queryViewsByQuery.values
        .flatMap { $0.view.documents.map(\.key) })
      try? localStore.collectEagerOrphans(
        candidates: removedViewKeys.subtracting(remainingViewKeys)
      )
    }
    return work
  }

  internal func flushDetachedWatchWork(_ work: DetachedWatchWork) async {
    if let tid = work.targetRemoveID {
      if !isTerminated,
         remoteStore.watchStream.generation == work.startStreamGen,
         syncEngine.activeTargetDataByID[tid] == nil,
         remoteStore.watchStream.sentTargets[tid] == nil,
         let ws = remoteStore.watchStream.stream {
        remoteStore.watchStream.aggregator.recordPendingTargetRequest(tid)
        try? await ws.send(serializer.encodeListenRemoveTargetBytes(targetID: tid))
      }
    }
    for limboTID in work.removedLimboTargetIDs {
      guard !isTerminated,
            remoteStore.watchStream.generation == work.startStreamGen,
            syncEngine.limboResolutionsByTarget[limboTID] == nil,
            let ws = remoteStore.watchStream.stream
      else {
        break
      }
      remoteStore.watchStream.aggregator.recordPendingTargetRequest(limboTID)
      try? await ws.send(serializer.encodeListenRemoveTargetBytes(targetID: limboTID))
    }
    if work.shouldPumpLimbo, !isTerminated {
      await pumpEnqueuedLimboDocs()
    }
  }

  // MARK: - SnapshotsInSync

  func addSnapshotsInSyncListener(_ handler: @escaping @Sendable () -> Void) throws -> Int32 {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    let token = syncEngine.nextListenerToken
    syncEngine.nextListenerToken += 1
    eventManager.addSnapshotsInSyncListener(token: token, handler: handler)
    return token
  }

  func removeSnapshotsInSyncListener(token: Int32) throws {
    eventManager.removeSnapshotsInSyncListener(token: token)
  }

  internal func notifySnapshotsInSync() {
    eventManager.notifySnapshotsInSync()
  }

  // MARK: - Bundles

  @discardableResult
  func loadBundle(_ data: Data,
                  onProgress: (@Sendable (LoadBundleTaskProgress) -> Void)? = nil) async throws
    -> LoadBundleTaskProgress {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    let reader = BundleReader(databaseID: databaseID)
    let result = try reader.parseIncremental(
      data,
      shouldSkipMetadata: { meta in
        try self.localStore.hasNewerBundle(meta)
      },
      onProgress: onProgress
    )

    if let skippedMeta = result.skippedMetadata {
      return LoadBundleTaskProgress(
        documentsLoaded: skippedMeta.totalDocuments,
        totalDocuments: skippedMeta.totalDocuments,
        bytesLoaded: skippedMeta.totalBytes,
        totalBytes: skippedMeta.totalBytes,
        state: .success
      )
    }
    guard let parsed = result.parsed else {
      throw BundleError.invalidFormat("Bundle missing required metadata element")
    }

    let (updatedDocs, updatedActiveTargets): ([DocumentKey: MutableDocument], [TargetData]) =
      try localStore.runTransaction("loadBundle") {
        let docs = try localStore.applyBundledDocuments(
          parsed.documents,
          bundleID: parsed.metadata.bundleID
        )
        var targets: [TargetData] = []
        targets.reserveCapacity(parsed.namedQueries.count)
        for nq in parsed.namedQueries {
          let keys = parsed.matchingKeysByQueryName[nq.name] ?? []
          if let liveTD = activeTargetData(for: nq.bundledQuery.target),
             nq.readTime <= liveTD.snapshotVersion {
            try localStore.backend.bundleCache.saveNamedQuery(nq)
            continue
          }
          let savedTD = try localStore.saveNamedQueryReturningTargetData(nq, matchingKeys: keys)
          if let liveTD = activeTargetData(for: nq.bundledQuery.target),
             liveTD.targetID == savedTD.targetID,
             nq.readTime > liveTD.snapshotVersion {
            targets.append(savedTD)
          }
        }
        try localStore.saveBundle(parsed.metadata)
        return (docs, targets)
      }
    for td in updatedActiveTargets where syncEngine.activeTargetDataByID[td.targetID] != nil {
      syncEngine.activeTargetDataByID[td.targetID] = td
    }
    await emitLocalDocChanges(updatedDocs)

    return LoadBundleTaskProgress(
      documentsLoaded: parsed.metadata.totalDocuments,
      totalDocuments: parsed.metadata.totalDocuments,
      bytesLoaded: parsed.metadata.totalBytes,
      totalBytes: parsed.metadata.totalBytes,
      state: .success
    )
  }

  func namedQuery(named name: String) throws -> Query? {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    return try localStore.namedQuery(named: name)?.bundledQuery.toQuery()
  }
}
