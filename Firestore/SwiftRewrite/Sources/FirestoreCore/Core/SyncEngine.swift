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
      upgradedRemoteKeys = try localStore.getRemoteDocumentKeys(forTarget: tid)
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
      remoteKeys = try localStore.getRemoteDocumentKeys(forTarget: tid)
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
      let initialKeys = Set(view.documents.map(\.key))
      if !initialKeys.isEmpty {
        _ = try? localStore.notifyLocalViewChanges([
          LocalViewChanges(
            targetID: tid,
            fromCache: snapToDeliver.isFromCache,
            addedKeys: initialKeys,
            removedKeys: []
          ),
        ])
      }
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
    let td = try localStore.allocateTarget(target)
    syncEngine.activeTargetDataByID[td.targetID] = td
    syncEngine.targetIDByTarget[target] = td.targetID
    return (td.targetID, true)
  }

  func unlisten(token: Int32) async throws {
    guard !isTerminated else { return }
    let work = try detachListenerLocally(token: token)
    await flushDetachedWatchWork(work)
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

        // Release target metadata and references atomically via `LocalStore` BEFORE awaiting
        // `ws.send`, so a re-listen interleaved during `await` never loses state.
        try localStore.releaseTarget(targetID, fallbackTargetData: td)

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

  internal func detachListenerLocally(token: Int32) throws -> DetachedWatchWork {
    guard let removed = eventManager.removeQueryListener(token: token),
          var qv = syncEngine.queryViewsByQuery[removed.query]
    else {
      return .empty
    }
    let query = removed.query
    if removed.hasRemainingListeners {
      if !removed.stillNeedsRemoteStore, let tid = qv.targetID {
        let oldLimboDocs = qv.view.limboDocuments
        qv.view.detachFromRemoteStore()
        qv.targetID = nil
        syncEngine.queryViewsByQuery[query] = qv
        return try releaseTargetIfUnused(
          targetID: tid,
          query: query,
          viewLimboDocs: oldLimboDocs
        )
      }
      syncEngine.queryViewsByQuery[query] = qv
      return .empty
    }

    syncEngine.queryViewsByQuery.removeValue(forKey: query)
    let removedViewKeys = Set(qv.view.documents.map(\.key))
    if let targetID = qv.targetID {
      return try releaseTargetIfUnused(
        targetID: targetID,
        query: query,
        viewLimboDocs: qv.view.limboDocuments
      )
    } else if !removedViewKeys.isEmpty {
      _ = try? localStore.notifyLocalViewChanges([
        LocalViewChanges(
          targetID: -1,
          fromCache: true,
          addedKeys: [],
          removedKeys: removedViewKeys
        ),
      ])
    }
    return .empty
  }

  internal func detachOneShotListenerLocally(token: Int32) -> DetachedWatchWork {
    guard !isTerminated else { return .empty }
    return (try? detachListenerLocally(token: token)) ?? .empty
  }

  internal func flushDetachedWatchWork(_ work: DetachedWatchWork) async {
    if let tid = work.targetRemoveID {
      if !isTerminated,
         remoteStore.watchStream.generation == work.startStreamGen,
         syncEngine.activeTargetDataByID[tid] == nil,
         remoteStore.watchStream.sentTargets[tid] == nil,
         remoteStore.watchStream.stream != nil {
        remoteStore.watchStream.aggregator.recordPendingTargetRequest(tid)
        _ = await sendOnWatchStream(
          serializer.encodeListenRemoveTargetBytes(targetID: tid),
          expectedStreamGen: work.startStreamGen
        )
      }
    }
    for limboTID in work.removedLimboTargetIDs {
      guard !isTerminated,
            remoteStore.watchStream.generation == work.startStreamGen,
            syncEngine.limboResolutionsByTarget[limboTID] == nil,
            remoteStore.watchStream.stream != nil
      else {
        break
      }
      remoteStore.watchStream.aggregator.recordPendingTargetRequest(limboTID)
      let sent = await sendOnWatchStream(
        serializer.encodeListenRemoveTargetBytes(targetID: limboTID),
        expectedStreamGen: work.startStreamGen
      )
      if !sent { break }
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
            try localStore.saveNamedQueryMetadata(nq)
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
      localStore.setActiveTargetData(td)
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

extension FirestoreClient {
  // MARK: - One-Shot Document & Query Reads (Default / Server / Cache)

  public func getDocument(key: DocumentKey,
                          source: GetSource = .default) async throws -> (
    document: MutableDocument,
    isFromCache: Bool,
    hasPendingWrites: Bool
  ) {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    if source == .cache || (source == .default && !remoteStore.networkEnabled) {
      return try readLocalOneShotDocument(key: key, source: source)
    }
    if source == .server, !remoteStore.networkEnabled {
      throw GRPCStatus(
        code: .unavailable,
        message: "Failed to get document from server because the client is offline."
      )
    }
    let snap = try await getOneShotSnapshot(
      query: Query(path: key.path),
      source: source,
      isDocumentQuery: true
    )
    return try resolveOneShotDocument(key: key, snap: snap)
  }

  public func startGetDocument(
    key: DocumentKey,
    source: GetSource = .default,
    completion: @escaping @Sendable (Result<
      (document: MutableDocument, isFromCache: Bool, hasPendingWrites: Bool),
      any Error
    >) -> Void
  ) async {
    guard !isTerminated else {
      completion(.failure(EngineError.failedPrecondition("Engine terminated")))
      return
    }
    if source == .cache || (source == .default && !remoteStore.networkEnabled) {
      do {
        try completion(.success(readLocalOneShotDocument(key: key, source: source)))
      } catch {
        completion(.failure(error))
      }
      return
    }
    if source == .server, !remoteStore.networkEnabled {
      completion(.failure(GRPCStatus(
        code: .unavailable,
        message: "Failed to get document from server because the client is offline."
      )))
      return
    }
    await startOneShotSnapshot(
      query: Query(path: key.path),
      source: source,
      isDocumentQuery: true
    ) { [weak self] result in
      switch result {
      case let .failure(error):
        completion(.failure(error))
      case let .success(snap):
        if let found = snap.documents.first(where: { $0.key == key }) {
          completion(.success((found, snap.isFromCache, snap.mutatedKeys.contains(key))))
        } else if snap.isFromCache {
          Task { [weak self] in
            guard let self else {
              completion(.failure(EngineError.failedPrecondition("Engine terminated")))
              return
            }
            let resolved = await self.resolveCachedMissingDocument(key: key)
            completion(resolved)
          }
        } else {
          completion(.success((
            MutableDocument(key: key, state: .noDocument, version: .zero),
            false,
            false
          )))
        }
      }
    }
  }

  private func readLocalOneShotDocument(key: DocumentKey,
                                        source: GetSource) throws -> (
    document: MutableDocument,
    isFromCache: Bool,
    hasPendingWrites: Bool
  ) {
    let doc = try localStore.readDocument(key)
    if source == .cache {
      if doc.state == .invalid || doc.state == .unknownDocument {
        throw GRPCStatus(
          code: .unavailable,
          message:
          "Failed to get document from cache. (However, this document may exist on the server. Run again without setting 'source' to 'cache' to attempt to retrieve the document from the server.)"
        )
      }
      return (doc, true, doc.isFoundDocument && doc.hasLocalMutations)
    }
    // TODO: (b/112267729) Align strictly with legacy C++ `DocumentReference::GetDocument` and
    // Android/Web SDKs, which fail offline `source: .default` reads with `UNAVAILABLE` whenever
    // the cached document does not exist (including cached `.noDocument` tombstones and locally
    // deleted documents). Revisit this legacy constraint once cross-SDK semantics change.
    if doc.state != .found {
      throw GRPCStatus(
        code: .unavailable,
        message: "Failed to get document because the client is offline."
      )
    }
    return (doc, true, doc.hasLocalMutations)
  }

  private func resolveOneShotDocument(key: DocumentKey,
                                      snap: ViewSnapshot) throws -> (
    document: MutableDocument,
    isFromCache: Bool,
    hasPendingWrites: Bool
  ) {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("Engine terminated")
    }
    if let found = snap.documents.first(where: { $0.key == key }) {
      return (found, snap.isFromCache, snap.mutatedKeys.contains(key))
    }
    if snap.isFromCache {
      // TODO: (b/112267729) Match legacy C++ `DocumentReference::GetDocument` by failing offline
      // `source: .default` reads with `UNAVAILABLE` whenever a cached snapshot has no document,
      // even when a `.noDocument` tombstone exists locally.
      throw GRPCStatus(
        code: .unavailable,
        message: "Failed to get document because the client is offline."
      )
    }
    return (MutableDocument(key: key, state: .noDocument, version: .zero), false, false)
  }

  private func resolveCachedMissingDocument(key: DocumentKey) -> Result<(
    document: MutableDocument,
    isFromCache: Bool,
    hasPendingWrites: Bool
  ), any Error> {
    guard !isTerminated else {
      return .failure(EngineError.failedPrecondition("Engine terminated"))
    }
    // TODO: (b/112267729) Match legacy C++ `DocumentReference::GetDocument` by failing offline
    // `source: .default` reads with `UNAVAILABLE` when a cached document is missing or deleted.
    return .failure(GRPCStatus(
      code: .unavailable,
      message: "Failed to get document because the client is offline."
    ))
  }

  public func getDocuments(query: Query,
                           source: GetSource = .default) async throws -> ViewSnapshot {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    if source == .cache || (source == .default && !remoteStore.networkEnabled) {
      return try readLocalOneShotDocuments(query: query)
    }
    if source == .server && !remoteStore.networkEnabled {
      throw GRPCStatus(
        code: .unavailable,
        message: "Failed to get documents from server because the client is offline."
      )
    }
    let snap = try await getOneShotSnapshot(
      query: query,
      source: source,
      isDocumentQuery: false
    )
    return Self.wrapOneShotQuerySnapshot(snap)
  }

  public func startGetDocuments(
    query: Query,
    source: GetSource = .default,
    completion: @escaping @Sendable (Result<ViewSnapshot, any Error>) -> Void
  ) async {
    guard !isTerminated else {
      completion(.failure(EngineError.failedPrecondition("Engine terminated")))
      return
    }
    if source == .cache || (source == .default && !remoteStore.networkEnabled) {
      do {
        try completion(.success(readLocalOneShotDocuments(query: query)))
      } catch {
        completion(.failure(error))
      }
      return
    }
    if source == .server, !remoteStore.networkEnabled {
      completion(.failure(GRPCStatus(
        code: .unavailable,
        message: "Failed to get documents from server because the client is offline."
      )))
      return
    }
    await startOneShotSnapshot(query: query, source: source, isDocumentQuery: false) { result in
      completion(result.map(Self.wrapOneShotQuerySnapshot))
    }
  }

  private func readLocalOneShotDocuments(query: Query) throws -> ViewSnapshot {
    let activeTD = activeTargetData(for: query.toTarget())
    let docs = try localStore.executeQuery(
      query,
      usePreviousResults: true,
      activeTargetData: activeTD
    )
    var mutated: Set<DocumentKey> = []
    for doc in docs where doc.hasLocalMutations {
      mutated.insert(doc.key)
    }
    return ViewSnapshot(
      query: query,
      documents: docs,
      documentChanges: [],
      isFromCache: true,
      hasPendingWrites: !mutated.isEmpty,
      syncStateChanged: true,
      hasCachedResults: !docs.isEmpty,
      mutatedKeys: mutated,
      synthesizeInitialAddedChanges: true
    )
  }

  private static func wrapOneShotQuerySnapshot(_ snap: ViewSnapshot) -> ViewSnapshot {
    ViewSnapshot(
      query: snap.query,
      documents: snap.documents,
      documentChanges: [],
      isFromCache: snap.isFromCache,
      hasPendingWrites: snap.hasPendingWrites,
      syncStateChanged: true,
      hasCachedResults: snap.hasCachedResults,
      mutatedKeys: snap.mutatedKeys,
      synthesizeInitialAddedChanges: true
    )
  }

  private func getOneShotSnapshot(query: Query,
                                  source: GetSource,
                                  isDocumentQuery: Bool) async throws -> ViewSnapshot {
    try Task.checkCancellation()
    let readID = syncEngine.nextListenerToken
    syncEngine.nextListenerToken += 1
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        if isTerminated {
          cont.resume(throwing: EngineError.failedPrecondition("Engine terminated"))
          return
        }
        if Task.isCancelled {
          cont.resume(throwing: CancellationError())
          return
        }
        syncEngine.oneShotPendingMeta[readID] = SyncEngine.OneShotPendingMeta(
          source: source,
          isDocumentQuery: isDocumentQuery
        )
        syncEngine.oneShotPendingCallbacks[readID] = { result in
          cont.resume(with: result)
        }
        Task {
          await self.runPendingOneShotSnapshot(
            readID: readID,
            query: query,
            source: source,
            isDocumentQuery: isDocumentQuery
          )
        }
      }
    } onCancel: {
      Task {
        await self.cancelOneShotSnapshot(readID: readID)
      }
    }
  }

  private func startOneShotSnapshot(
    query: Query,
    source: GetSource,
    isDocumentQuery: Bool,
    onComplete: @escaping @Sendable (Result<ViewSnapshot, any Error>) -> Void
  ) async {
    let readID = syncEngine.nextListenerToken
    syncEngine.nextListenerToken += 1
    syncEngine.oneShotPendingMeta[readID] = SyncEngine.OneShotPendingMeta(
      source: source,
      isDocumentQuery: isDocumentQuery
    )
    syncEngine.oneShotPendingCallbacks[readID] = onComplete
    await runPendingOneShotSnapshot(
      readID: readID,
      query: query,
      source: source,
      isDocumentQuery: isDocumentQuery
    )
  }

  private func runPendingOneShotSnapshot(
    readID: Int32,
    query: Query,
    source: GetSource,
    isDocumentQuery: Bool
  ) async {
    guard syncEngine.oneShotPendingMeta[readID] != nil else { return }
    // INVARIANT: `listenInternal(...)` may suspend across Watch stream setup and fire
    // `handleOneShotSnapshot` before returning; `earlyOneShotResults` captures any resolution
    // that arrives before `oneShotReads` is registered.
    let token: Int32
    do {
      token = try await listenInternal(
        to: query,
        includeMetadataChanges: true,
        source: .default,
        waitForSyncWhenOnline: true
      ) { [weak self] result in
        Task {
          await self?.handleOneShotSnapshot(readID: readID, result: result)
        }
      }
    } catch {
      syncEngine.oneShotPendingMeta.removeValue(forKey: readID)
      syncEngine.earlyOneShotResults.removeValue(forKey: readID)
      if let callback = syncEngine.oneShotPendingCallbacks.removeValue(forKey: readID) {
        callback(.failure(error))
      }
      return
    }

    guard let callback = syncEngine.oneShotPendingCallbacks.removeValue(forKey: readID) else {
      // Cancelled or terminated while `listenInternal` was suspended.
      syncEngine.oneShotPendingMeta.removeValue(forKey: readID)
      syncEngine.earlyOneShotResults.removeValue(forKey: readID)
      let work = detachOneShotListenerLocally(token: token)
      Task { await self.flushDetachedWatchWork(work) }
      return
    }
    if let early = syncEngine.earlyOneShotResults.removeValue(forKey: readID) {
      syncEngine.oneShotPendingMeta.removeValue(forKey: readID)
      let work = detachOneShotListenerLocally(token: token)
      Task { await self.flushDetachedWatchWork(work) }
      callback(early)
      return
    }
    if isTerminated {
      syncEngine.oneShotPendingMeta.removeValue(forKey: readID)
      let work = detachOneShotListenerLocally(token: token)
      Task { await self.flushDetachedWatchWork(work) }
      callback(.failure(EngineError.failedPrecondition("Engine terminated")))
      return
    }
    syncEngine.oneShotReads[readID] = SyncEngine.OneShotRead(
      source: source,
      isDocumentQuery: isDocumentQuery,
      token: token,
      onComplete: callback
    )
  }

  private func cancelOneShotSnapshot(readID: Int32) async {
    if let entry = syncEngine.oneShotReads.removeValue(forKey: readID) {
      syncEngine.oneShotPendingMeta.removeValue(forKey: readID)
      syncEngine.earlyOneShotResults.removeValue(forKey: readID)
      let work = detachOneShotListenerLocally(token: entry.token)
      entry.onComplete(.failure(CancellationError()))
      await flushDetachedWatchWork(work)
      return
    }
    if let callback = syncEngine.oneShotPendingCallbacks.removeValue(forKey: readID) {
      syncEngine.oneShotPendingMeta.removeValue(forKey: readID)
      syncEngine.earlyOneShotResults.removeValue(forKey: readID)
      callback(.failure(CancellationError()))
    }
  }

  private func handleOneShotSnapshot(readID: Int32, result: Result<ViewSnapshot, GRPCStatus>) {
    let source: GetSource
    let isDocumentQuery: Bool
    if let active = syncEngine.oneShotReads[readID] {
      source = active.source
      isDocumentQuery = active.isDocumentQuery
    } else if let pending = syncEngine.oneShotPendingMeta[readID] {
      source = pending.source
      isDocumentQuery = pending.isDocumentQuery
    } else {
      return
    }

    // Because one-shot listeners register with `waitForSyncWhenOnline = true`, any cached
    // snapshot delivered here was raised specifically due to `OnlineState.offline`.
    let resolved: Result<ViewSnapshot, any Error>
    switch result {
    case let .failure(status):
      resolved = .failure(status)
    case let .success(snap):
      if !snap.isFromCache {
        resolved = .success(snap)
      } else if source == .server {
        let msg = isDocumentQuery
          ? "Failed to get document from server because the client is offline."
          : "Failed to get documents from server because the client is offline."
        resolved = .failure(GRPCStatus(code: .unavailable, message: msg))
      } else {
        resolved = .success(snap)
      }
    }

    if let entry = syncEngine.oneShotReads.removeValue(forKey: readID) {
      syncEngine.oneShotPendingMeta.removeValue(forKey: readID)
      let work = detachOneShotListenerLocally(token: entry.token)
      Task { await self.flushDetachedWatchWork(work) }
      entry.onComplete(resolved)
    } else if syncEngine.earlyOneShotResults[readID] == nil {
      syncEngine.earlyOneShotResults[readID] = resolved
    }
  }
}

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
      (resolvedDocs, updatedTargets) = try localStore.applyRemoteEvent(remoteEvent)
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

  /// Synchronously recomputes all active query views, notifies `LocalStore` of local view
  /// changes, updates in-memory limbo bookkeeping, and delivers snapshots with zero `await`
  /// suspension points (`sync_engine.cc:515-568`).
  private func recomputeViewsForRemoteEvent(_ remoteEvent: RemoteEvent,
                                            resolvedDocs: [DocumentKey: MutableDocument])
    -> (emittedAny: Bool, removedLimboTargetIDs: [Int32], freedLimboSlot: Bool) {
    var emittedAny = false
    var removedLimboTargetIDs: [Int32] = []
    var freedLimboSlot = false
    var localViewChanges: [LocalViewChanges] = []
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
      }

      if let snap = res.snapshot {
        if let tid {
          var addedKeys: Set<DocumentKey> = []
          var removedKeys: Set<DocumentKey> = []
          for change in snap.documentChanges {
            switch change.type {
            case .added: addedKeys.insert(change.document.key)
            case .removed: removedKeys.insert(change.document.key)
            case .modified, .metadata: break
            }
          }
          let isSyncedLimboFree =
            !isPendingReset && !snap.isFromCache && qv.view.syncState == .synced
              && qv.view.limboDocuments.isEmpty
          if !addedKeys.isEmpty || !removedKeys.isEmpty || isSyncedLimboFree {
            localViewChanges.append(LocalViewChanges(
              targetID: tid,
              fromCache: !isSyncedLimboFree,
              addedKeys: addedKeys,
              removedKeys: removedKeys
            ))
          }
        }
        if eventManager.onViewSnapshot(snap, onlineState: remoteStore.onlineStateTracker.state) {
          emittedAny = true
        }
      }
      syncEngine.queryViewsByQuery[query] = qv
    }

    if !localViewChanges.isEmpty,
       let updatedLimboFreeTargets = try? localStore.notifyLocalViewChanges(localViewChanges) {
      for (tid, td) in updatedLimboFreeTargets where syncEngine.activeTargetDataByID[tid] != nil {
        syncEngine.activeTargetDataByID[tid] = td
      }
    }
    return (emittedAny, removedLimboTargetIDs, freedLimboSlot)
  }

  private func resendMismatchedTargets(
    _ mismatches: Set<Int32>,
    purposes: [Int32: QueryPurpose]
  ) async {
    for tid in mismatches.sorted() {
      guard !isTerminated,
            remoteStore.networkEnabled,
            var td = syncEngine.activeTargetDataByID[tid],
            remoteStore.watchStream.stream != nil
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
      localStore.setActiveTargetData(td)
      remoteStore.watchStream.sentTargets[tid] = Data()
      remoteStore.watchStream.sentTargetReadTimes.removeValue(forKey: tid)
      remoteStore.watchStream.aggregator.recordPendingTargetRequest(tid)
      let removed = await sendOnWatchStream(
        serializer.encodeListenRemoveTargetBytes(targetID: tid),
        expectedStreamGen: startStreamGen
      )
      guard removed else { break }

      // Re-verify stream and target liveness after `await` so targets unlistened during
      // `ws.send(removeTarget)` never emit a zombie `addTarget`.
      guard !isTerminated,
            remoteStore.networkEnabled,
            remoteStore.watchStream.generation == startStreamGen,
            remoteStore.watchStream.stream != nil,
            let liveTD = syncEngine.activeTargetDataByID[tid]
      else {
        continue
      }
      remoteStore.watchStream.aggregator.recordPendingTargetRequest(tid)
      remoteStore.watchStream.requestCount += 1
      if let add = try? serializer
        .encodeListenAddTargetBytes(targetData: liveTD, purpose: purpose) {
        let added = await sendOnWatchStream(add, expectedStreamGen: startStreamGen)
        if !added { break }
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
            remoteStore.watchStream.stream != nil
      else {
        return
      }
      remoteStore.watchStream.aggregator.recordPendingTargetRequest(tid)
      let sent = await sendOnWatchStream(
        serializer.encodeListenRemoveTargetBytes(targetID: tid),
        expectedStreamGen: startStreamGen
      )
      if !sent { return }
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

    var localViewChanges: [LocalViewChanges] = []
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
        if let tid = qv.targetID {
          var addedKeys: Set<DocumentKey> = []
          var removedKeys: Set<DocumentKey> = []
          for change in snap.documentChanges {
            switch change.type {
            case .added: addedKeys.insert(change.document.key)
            case .removed: removedKeys.insert(change.document.key)
            case .modified, .metadata: break
            }
          }
          if !addedKeys.isEmpty || !removedKeys.isEmpty {
            localViewChanges.append(LocalViewChanges(
              targetID: tid,
              fromCache: true,
              addedKeys: addedKeys,
              removedKeys: removedKeys
            ))
          }
        }
        if eventManager.onViewSnapshot(snap, onlineState: remoteStore.onlineStateTracker.state) {
          emitted = true
        }
      }
      syncEngine.queryViewsByQuery[query] = qv
    }

    if !localViewChanges.isEmpty {
      _ = try? localStore.notifyLocalViewChanges(localViewChanges)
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
