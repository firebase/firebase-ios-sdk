// Cross-SDK provenance:
//   C++:     Firestore/core/src/core/sync_engine.{h,cc}
//   Android: firebase-firestore/.../core/SyncEngine.java
//   Web:     packages/firestore/src/core/sync_engine_impl.ts
// Swift divergence: implemented as an actor-isolated extension on `FirestoreClient` so view,
// target, limbo, and one-shot listener maps share one serial executor with zero locks.

import FirestoreTransport
import Foundation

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

  internal func listenInternal(to query: Query,
                               includeMetadataChanges: Bool,
                               source: ListenSource,
                               waitForSyncWhenOnline: Bool,
                               onSnapshot: @escaping @Sendable (Result<ViewSnapshot, GRPCStatus>)
                                 -> Void) async throws -> Int32 {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    let queryCID = query.canonicalID
    let target = query.toTarget()
    let targetCID = target.canonicalID
    let token = nextListenerToken
    nextListenerToken += 1
    let listensToServer = (source != .cache)

    if var existingView = queryViewsByCanonical[queryCID] {
      return try await attachToExistingView(
        &existingView,
        query: query,
        queryCID: queryCID,
        target: target,
        targetCID: targetCID,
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
      queryCID: queryCID,
      target: target,
      targetCID: targetCID,
      token: token,
      includeMetadataChanges: includeMetadataChanges,
      source: source,
      waitForSyncWhenOnline: waitForSyncWhenOnline,
      listensToServer: listensToServer,
      onSnapshot: onSnapshot
    )
  }

  private func attachToExistingView(_ existingView: inout ActiveQueryView,
                                    query: Query,
                                    queryCID: String,
                                    target: Target,
                                    targetCID: String,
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

    if listensToServer && existingView.targetID == nil {
      let (tid, created) = try allocateOrReuseTarget(target: target, targetCID: targetCID)
      existingView.targetID = tid
      queryCanonicalsByTargetID[tid, default: []].insert(queryCID)
      isNewWatchTarget = created
      upgradedRemoteKeys = try localStore.backend.targetCache.matchingKeys(forTargetID: tid)
      existingView.view.hydrateSyncedDocuments(upgradedRemoteKeys)

      let sharedTargetIsCurrent: Bool = {
        guard !created, let qCids = queryCanonicalsByTargetID[tid] else { return false }
        return qCids.contains { $0 != queryCID && queryViewsByCanonical[$0]?.view.current == true }
      }()
      if sharedTargetIsCurrent {
        let resumeToken = activeTargetDataByID[tid]?.resumeToken ?? Data()
        let empty = existingView.view.computeDocumentChanges([:])
        let applyRes = existingView.view.applyChanges(
          empty,
          targetChange: TargetChange(resumeToken: resumeToken, current: true)
        )
        addedLimboKeys = applyRes.limboChanges.filter(\.isAdded).map(\.key)
      }
    }

    var reg = QueryRegistration(
      token: token,
      query: query,
      targetID: existingView.targetID,
      includeMetadataChanges: includeMetadataChanges,
      source: source,
      waitForSyncWhenOnline: waitForSyncWhenOnline,
      onSnapshot: onSnapshot
    )
    let hasCachedResults =
      existingView.targetID.flatMap { !(activeTargetDataByID[$0]?.resumeToken.isEmpty ?? true) }
        ?? false
    let currentSnap = existingView.view.currentSnapshot(hasCachedResults: hasCachedResults)
    let raised = reg.onViewSnapshot(currentSnap, onlineState: onlineStateTracker.state)
    existingView.registrations[token] = reg
    queryViewsByCanonical[queryCID] = existingView
    queryCanonicalByListenerToken[token] = queryCID

    if let tid = existingView.targetID, !addedLimboKeys.isEmpty {
      for key in addedLimboKeys {
        recordAddLimboRef(key: key, targetID: tid)
      }
    }

    if raised {
      notifySnapshotsInSync()
    }

    if isNewWatchTarget && networkEnabled, let tid = existingView.targetID,
       var td = activeTargetDataByID[tid] {
      if !td.resumeToken.isEmpty || td.snapshotVersion != .zero {
        td.expectedCount = Int32(upgradedRemoteKeys.count)
        activeTargetDataByID[tid] = td
      }
      try await startWatchTargetOrRollback(targetData: td, token: token)
    }
    if !addedLimboKeys.isEmpty {
      await pumpEnqueuedLimboDocs()
    }
    return token
  }

  private func createNewQueryView(query: Query,
                                  queryCID: String,
                                  target: Target,
                                  targetCID: String,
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
      let (tid, created) = try allocateOrReuseTarget(target: target, targetCID: targetCID)
      targetID = tid
      isNewWatchTarget = created
      resumedResumeToken = activeTargetDataByID[tid]?.resumeToken ?? Data()
      remoteKeys = try localStore.backend.targetCache.matchingKeys(forTargetID: tid)
    }

    let view = View(query: query, remoteDocuments: remoteKeys)
    let activeTD = targetID.flatMap { activeTargetDataByID[$0] }
    let initialDocs = try localStore.executeQuery(
      query,
      usePreviousResults: true,
      activeTargetData: activeTD
    )
    let initialDocMap = Dictionary(uniqueKeysWithValues: initialDocs.map { ($0.key, $0) })
    let docChanges = view.computeDocumentChanges(initialDocMap)
    let sharedTargetIsCurrent: Bool = {
      guard !isNewWatchTarget, let tid = targetID, let qCids = queryCanonicalsByTargetID[tid] else {
        return false
      }
      return qCids.contains { queryViewsByCanonical[$0]?.view.current == true }
    }()
    let initialTargetChange: TargetChange? =
      (sharedTargetIsCurrent || !resumedResumeToken.isEmpty)
        ? TargetChange(resumeToken: resumedResumeToken, current: sharedTargetIsCurrent)
        : nil
    let applyRes = view.applyChanges(docChanges, targetChange: initialTargetChange)

    var reg = QueryRegistration(
      token: token,
      query: query,
      targetID: targetID,
      includeMetadataChanges: includeMetadataChanges,
      source: source,
      waitForSyncWhenOnline: waitForSyncWhenOnline,
      onSnapshot: onSnapshot
    )
    let snapToDeliver =
      applyRes.snapshot ?? view.currentSnapshot(hasCachedResults: !resumedResumeToken.isEmpty)
    let raised = reg.onViewSnapshot(snapToDeliver, onlineState: onlineStateTracker.state)

    queryViewsByCanonical[queryCID] = ActiveQueryView(
      queryCanonicalID: queryCID,
      targetID: targetID,
      view: view,
      registrations: [token: reg]
    )
    if let tid = targetID {
      queryCanonicalsByTargetID[tid, default: []].insert(queryCID)
    }
    queryCanonicalByListenerToken[token] = queryCID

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

    if isNewWatchTarget && networkEnabled, let tid = targetID, var td = activeTargetDataByID[tid] {
      if !td.resumeToken.isEmpty || td.snapshotVersion != .zero {
        td.expectedCount = Int32(remoteKeys.count)
        activeTargetDataByID[tid] = td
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

  private func allocateOrReuseTarget(target: Target, targetCID: String) throws -> (Int32, Bool) {
    if let existingTID = targetIDByTargetCanonical[targetCID],
       let existingTD = activeTargetDataByID[existingTID],
       existingTD.target == target {
      return (existingTID, false)
    }
    if let activeMatch = activeTargetDataByID.values.first(where: { $0.target == target }) {
      return (activeMatch.targetID, false)
    }
    let td: TargetData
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
      td = refreshed
    } else {
      let newTID = try localStore.backend.targetCache.allocateTargetID()
      let created = TargetData(target: target, targetID: newTID, sequenceNumber: seq)
      try localStore.backend.targetCache.addTargetData(created)
      td = created
    }
    activeTargetDataByID[td.targetID] = td
    targetIDByTargetCanonical[targetCID] = td.targetID
    return (td.targetID, true)
  }

  func unlisten(token: Int32) async throws {
    guard let queryCID = queryCanonicalByListenerToken.removeValue(forKey: token),
          var qv = queryViewsByCanonical[queryCID]
    else {
      return
    }
    qv.registrations.removeValue(forKey: token)
    if !qv.registrations.isEmpty {
      let stillNeedsServer = qv.registrations.values.contains { $0.listensToRemoteStore }
      if !stillNeedsServer, let tid = qv.targetID {
        let oldLimboDocs = qv.view.limboDocuments
        qv.view.detachFromRemoteStore()
        qv.targetID = nil
        queryViewsByCanonical[queryCID] = qv
        try await releaseTargetIfUnused(
          targetID: tid,
          queryCID: queryCID,
          viewLimboDocs: oldLimboDocs
        )
      } else {
        queryViewsByCanonical[queryCID] = qv
      }
      return
    }

    queryViewsByCanonical.removeValue(forKey: queryCID)
    let removedViewKeys = Set(qv.view.documents.map(\.key))
    if let targetID = qv.targetID {
      try await releaseTargetIfUnused(
        targetID: targetID,
        queryCID: queryCID,
        viewLimboDocs: qv.view.limboDocuments
      )
    }
    if case let .memory(eagerGC) = localStore.persistenceMode, eagerGC, !removedViewKeys.isEmpty {
      let remainingViewKeys = Set(queryViewsByCanonical.values
        .flatMap { $0.view.documents.map(\.key) })
      try localStore.collectEagerOrphans(candidates: removedViewKeys.subtracting(remainingViewKeys))
    }
  }

  private func releaseTargetIfUnused(targetID: Int32,
                                     queryCID: String,
                                     viewLimboDocs: Set<DocumentKey>) async throws {
    // Detach this query from the shared target before inspecting limbo refs so surviving mirror
    // queries sharing `targetID` keep their limbo resolutions alive (`sync_engine.cc:210`).
    queryCanonicalsByTargetID[targetID]?.remove(queryCID)
    let remainingQueryCIDs = queryCanonicalsByTargetID[targetID] ?? []

    var removedLimboTargetIDs: [Int32] = []
    for key in viewLimboDocs {
      let stillHeldBySibling = remainingQueryCIDs.contains {
        queryViewsByCanonical[$0]?.view.limboDocuments.contains(key) == true
      }
      if !stillHeldBySibling, let limboTID = recordRemoveLimboRef(key: key, targetID: targetID) {
        removedLimboTargetIDs.append(limboTID)
      }
    }

    var targetRemovePayload: Data?
    if remainingQueryCIDs.isEmpty {
      queryCanonicalsByTargetID.removeValue(forKey: targetID)
      if let td = activeTargetDataByID.removeValue(forKey: targetID) {
        if targetIDByTargetCanonical[td.target.canonicalID] == targetID {
          targetIDByTargetCanonical.removeValue(forKey: td.target.canonicalID)
        }
        sentWatchTargets.removeValue(forKey: targetID)
        sentWatchTargetReadTimes.removeValue(forKey: targetID)

        // Perform all local target-cache and eager-GC updates synchronously BEFORE awaiting
        // `ws.send`, so a re-listen interleaved during `await` never loses its fresh `TargetData`.
        if case let .memory(eagerGC) = localStore.persistenceMode, eagerGC {
          let orphaned = (try? localStore.backend.targetCache
            .matchingKeys(forTargetID: targetID)) ??
            []
          try localStore.backend.targetCache.removeTargetData(td)
          let viewKeys = Set(
            queryViewsByCanonical.values.flatMap { $0.view.documents.map(\.key) }
          )
          try localStore.collectEagerOrphans(candidates: orphaned.subtracting(viewKeys))
        } else {
          let nextSeq = (try? localStore.backend.targetCache.nextSequenceNumber()) ?? td
            .sequenceNumber
          let updatedTD = TargetData(
            target: td.target,
            targetID: td.targetID,
            sequenceNumber: nextSeq,
            snapshotVersion: td.snapshotVersion,
            lastLimboFreeSnapshotVersion: td.lastLimboFreeSnapshotVersion,
            resumeToken: td.resumeToken,
            expectedCount: td.expectedCount
          )
          try? localStore.backend.targetCache.updateTargetData(updatedTD)
        }

        if watchStream != nil {
          watchAggregator.recordPendingTargetRequest(targetID)
          targetRemovePayload = serializer.encodeListenRemoveTargetBytes(targetID: targetID)
        }
      }
      if networkEnabled, activeTargetDataByID.isEmpty, limboResolutionsByTarget.isEmpty {
        if let nextState = onlineStateTracker.updateState(.unknown) {
          broadcastOnlineState(nextState)
        }
        scheduleWatchIdleTimerIfNeeded()
      }
    }

    if let ws = watchStream {
      for limboTID in removedLimboTargetIDs {
        watchAggregator.recordPendingTargetRequest(limboTID)
        try? await ws.send(serializer.encodeListenRemoveTargetBytes(targetID: limboTID))
      }
      if let payload = targetRemovePayload {
        try? await ws.send(payload)
      }
    }
    if !removedLimboTargetIDs.isEmpty {
      await pumpEnqueuedLimboDocs()
    }
  }

  // MARK: - SnapshotsInSync

  func addSnapshotsInSyncListener(_ handler: @escaping @Sendable () -> Void) throws -> Int32 {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    let token = nextListenerToken
    nextListenerToken += 1
    snapshotsInSyncListeners[token] = handler
    handler()
    return token
  }

  func removeSnapshotsInSyncListener(token: Int32) throws {
    snapshotsInSyncListeners.removeValue(forKey: token)
  }

  internal func notifySnapshotsInSync() {
    for cb in snapshotsInSyncListeners.values {
      cb()
    }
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

    let (updatedDocs, savedTargets): ([DocumentKey: MutableDocument], [TargetData]) =
      try localStore.backend.runTransaction("loadBundle") {
        let docs = try localStore.applyBundledDocuments(
          parsed.documents,
          bundleID: parsed.metadata.bundleID
        )
        var targets: [TargetData] = []
        targets.reserveCapacity(parsed.namedQueries.count)
        for nq in parsed.namedQueries {
          let keys = parsed.matchingKeysByQueryName[nq.name] ?? []
          let savedTD = try localStore.saveNamedQueryReturningTargetData(nq, matchingKeys: keys)
          targets.append(savedTD)
        }
        try localStore.saveBundle(parsed.metadata)
        return (docs, targets)
      }
    for td in savedTargets where activeTargetDataByID[td.targetID] != nil {
      activeTargetDataByID[td.targetID] = td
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
