// Cross-SDK provenance:
//   C++:     Firestore/core/src/core/sync_engine.{h,cc}
//   Android: firebase-firestore/.../core/SyncEngine.java
//   Web:     packages/firestore/src/core/sync_engine_impl.ts
// Swift divergence: implemented as an actor-isolated extension on `FirestoreClient` so view,
// target, limbo, and one-shot listener maps share one serial executor with zero locks.

import FirestoreTransport
import Foundation

extension FirestoreClient {
  // MARK: - Listen / Unlisten

  public func listen(
    to query: Query,
    includeMetadataChanges: Bool = false,
    source: ListenSource = .default,
    onSnapshot: @escaping @Sendable (Result<ViewSnapshot, GRPCStatus>) -> Void = { _ in }
  ) async throws -> Int32 {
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
      listensToServer: listensToServer,
      onSnapshot: onSnapshot
    )
  }

  private func attachToExistingView(
    _ existingView: inout ActiveQueryView,
    query: Query,
    queryCID: String,
    target: Target,
    targetCID: String,
    token: Int32,
    includeMetadataChanges: Bool,
    source: ListenSource,
    listensToServer: Bool,
    onSnapshot: @escaping @Sendable (Result<ViewSnapshot, GRPCStatus>) -> Void
  ) async throws -> Int32 {
    var isNewWatchTarget = false
    if listensToServer && existingView.targetID == nil {
      let (tid, created) = try allocateOrReuseTarget(target: target, targetCID: targetCID)
      existingView.targetID = tid
      queryCanonicalsByTargetID[tid, default: []].insert(queryCID)
      isNewWatchTarget = created
    }
    var reg = QueryRegistration(
      token: token,
      query: query,
      targetID: existingView.targetID,
      includeMetadataChanges: includeMetadataChanges,
      source: source,
      onSnapshot: onSnapshot
    )
    let currentSnap = existingView.view.currentSnapshot(
      hasCachedResults: existingView.targetID.flatMap { !(activeTargetDataByID[$0]?.resumeToken.isEmpty ?? true) } ?? false
    )
    let raised = reg.onViewSnapshot(currentSnap, onlineState: onlineStateTracker.state)
    existingView.registrations[token] = reg
    queryViewsByCanonical[queryCID] = existingView
    queryCanonicalByListenerToken[token] = queryCID
    if raised {
      notifySnapshotsInSync()
    }
    if isNewWatchTarget && networkEnabled, let tid = existingView.targetID, let td = activeTargetDataByID[tid] {
      try await ensureWatchStreamAndSendTarget(td)
    }
    return token
  }

  private func createNewQueryView(
    query: Query,
    queryCID: String,
    target: Target,
    targetCID: String,
    token: Int32,
    includeMetadataChanges: Bool,
    source: ListenSource,
    listensToServer: Bool,
    onSnapshot: @escaping @Sendable (Result<ViewSnapshot, GRPCStatus>) -> Void
  ) async throws -> Int32 {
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
    let initialDocs = try localStore.executeQuery(query)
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
      onSnapshot: onSnapshot
    )
    let snapToDeliver = applyRes.snapshot ?? view.currentSnapshot(hasCachedResults: !resumedResumeToken.isEmpty)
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

    if raised {
      notifySnapshotsInSync()
    }

    if isNewWatchTarget && networkEnabled, let tid = targetID, var td = activeTargetDataByID[tid] {
      if !td.resumeToken.isEmpty {
        td.expectedCount = Int32(remoteKeys.count)
        activeTargetDataByID[tid] = td
      }
      if transport.supportsAutoReconnect {
        Task { [weak self] in
          await self?.startWatchTargetInBackground(targetID: tid)
        }
      } else {
        try await ensureWatchStreamAndSendTarget(td)
      }
    }
    return token
  }

  private func allocateOrReuseTarget(target: Target, targetCID: String) throws -> (Int32, Bool) {
    if let existingTID = targetIDByTargetCanonical[targetCID], activeTargetDataByID[existingTID] != nil {
      return (existingTID, false)
    }
    let td: TargetData
    if let persisted = try localStore.backend.targetCache.targetData(for: target) {
      td = persisted
    } else {
      let newTID = try localStore.backend.targetCache.allocateTargetID()
      let seq = try localStore.backend.targetCache.nextSequenceNumber()
      let created = TargetData(target: target, targetID: newTID, sequenceNumber: seq)
      try localStore.backend.targetCache.addTargetData(created)
      td = created
    }
    activeTargetDataByID[td.targetID] = td
    targetIDByTargetCanonical[targetCID] = td.targetID
    return (td.targetID, true)
  }

  public func unlisten(token: Int32) async throws {
    guard let queryCID = queryCanonicalByListenerToken.removeValue(forKey: token),
      var qv = queryViewsByCanonical[queryCID]
    else {
      return
    }
    qv.registrations.removeValue(forKey: token)
    if !qv.registrations.isEmpty {
      let stillNeedsServer = qv.registrations.values.contains { $0.listensToRemoteStore }
      if !stillNeedsServer, let tid = qv.targetID {
        qv.targetID = nil
        queryViewsByCanonical[queryCID] = qv
        try await releaseTargetIfUnused(targetID: tid, queryCID: queryCID, viewLimboDocs: qv.view.limboDocuments)
      } else {
        queryViewsByCanonical[queryCID] = qv
      }
      return
    }

    queryViewsByCanonical.removeValue(forKey: queryCID)
    let removedViewKeys = Set(qv.view.documents.map(\.key))
    if let targetID = qv.targetID {
      try await releaseTargetIfUnused(targetID: targetID, queryCID: queryCID, viewLimboDocs: qv.view.limboDocuments)
    }
    if case .memory(let eagerGC) = localStore.persistenceMode, eagerGC, !removedViewKeys.isEmpty {
      let remainingViewKeys = Set(queryViewsByCanonical.values.flatMap { $0.view.documents.map(\.key) })
      try localStore.collectEagerOrphans(candidates: removedViewKeys.subtracting(remainingViewKeys))
    }
  }

  private func releaseTargetIfUnused(
    targetID: Int32,
    queryCID: String,
    viewLimboDocs: Set<DocumentKey>
  ) async throws {
    for key in viewLimboDocs {
      await removeLimboRef(key: key, targetID: targetID)
    }
    queryCanonicalsByTargetID[targetID]?.remove(queryCID)
    if queryCanonicalsByTargetID[targetID]?.isEmpty ?? true {
      queryCanonicalsByTargetID.removeValue(forKey: targetID)
      if let td = activeTargetDataByID.removeValue(forKey: targetID) {
        try? localStore.backend.targetCache.updateTargetData(td)
        targetIDByTargetCanonical.removeValue(forKey: td.target.canonicalID)
        sentWatchTargets.removeValue(forKey: targetID)
        sentWatchTargetReadTimes.removeValue(forKey: targetID)
        if let ws = watchStream {
          watchAggregator.recordPendingTargetRequest(targetID)
          let data = serializer.encodeListenRemoveTargetBytes(targetID: targetID)
          try? await ws.send(data)
        }
        if case .memory(let eagerGC) = localStore.persistenceMode, eagerGC {
          let orphaned = (try? localStore.backend.targetCache.matchingKeys(forTargetID: targetID)) ?? []
          try localStore.backend.targetCache.removeTargetData(td)
          let viewKeys = Set(
            queryViewsByCanonical.values.flatMap { $0.view.documents.map(\.key) }
          )
          try localStore.collectEagerOrphans(candidates: orphaned.subtracting(viewKeys))
        }
      }
      if networkEnabled && activeTargetDataByID.isEmpty && limboResolutionsByTarget.isEmpty {
        if let nextState = onlineStateTracker.updateState(.unknown) {
          broadcastOnlineState(nextState)
        }
      }
    }
  }

  // MARK: - SnapshotsInSync

  public func addSnapshotsInSyncListener(_ handler: @escaping @Sendable () -> Void) throws -> Int32 {
    let token = nextListenerToken
    nextListenerToken += 1
    snapshotsInSyncListeners[token] = handler
    handler()
    return token
  }

  public func removeSnapshotsInSyncListener(token: Int32) throws {
    snapshotsInSyncListeners.removeValue(forKey: token)
  }

  func notifySnapshotsInSync() {
    for cb in snapshotsInSyncListeners.values { cb() }
  }

  // MARK: - One-Shot Document & Query Reads (Default / Server / Cache)

  public func getDocument(
    key: DocumentKey,
    source: GetSource = .default
  ) async throws -> (document: MutableDocument, isFromCache: Bool, hasPendingWrites: Bool) {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    if source == .cache || (source == .default && !networkEnabled) {
      let doc = try localStore.localDocuments.getDocument(key)
      if doc.state == .invalid {
        throw GRPCStatus(
          code: .unavailable,
          message: source == .cache
            ? "Failed to get document from cache. (However, this document may exist on the server. Run again without setting 'source' to 'cache' to attempt to retrieve the document from the server.)"
            : "Failed to get document because the client is offline."
        )
      }
      return (doc, true, doc.isFoundDocument && doc.hasLocalMutations)
    }
    if source == .server && !networkEnabled {
      throw GRPCStatus(code: .unavailable, message: "Failed to get document from server because the client is offline.")
    }
    let snap = try await getOneShotSnapshot(query: Query(path: key.path), source: source)
    if let found = snap.documents.first(where: { $0.key == key }) {
      return (found, snap.isFromCache, snap.mutatedKeys.contains(key))
    }
    if snap.isFromCache {
      let local = try localStore.localDocuments.getDocument(key)
      if local.state == .noDocument {
        return (local, true, false)
      }
      throw GRPCStatus(code: .unavailable, message: "Failed to get document because the client is offline.")
    }
    return (MutableDocument(key: key, state: .noDocument, version: .zero), false, false)
  }

  public func getDocuments(
    query: Query,
    source: GetSource = .default
  ) async throws -> ViewSnapshot {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    if source == .cache || (source == .default && !networkEnabled) {
      let docs = try localStore.executeQuery(query)
      let changes = docs.enumerated().map { idx, doc in
        DocumentChange(type: .added, document: doc, oldIndex: nil, newIndex: idx)
      }
      let mutated = Set(docs.filter(\.hasLocalMutations).map(\.key))
      return ViewSnapshot(
        query: query,
        documents: docs,
        documentChanges: changes,
        isFromCache: true,
        hasPendingWrites: !mutated.isEmpty,
        syncStateChanged: true,
        hasCachedResults: !docs.isEmpty,
        mutatedKeys: mutated
      )
    }
    if source == .server && !networkEnabled {
      throw GRPCStatus(code: .unavailable, message: "Failed to get documents from server because the client is offline.")
    }
    let snap = try await getOneShotSnapshot(query: query, source: source)
    let initialChanges = snap.documents.enumerated().map { idx, doc in
      DocumentChange(type: .added, document: doc, oldIndex: nil, newIndex: idx)
    }
    return ViewSnapshot(
      query: snap.query,
      documents: snap.documents,
      documentChanges: initialChanges,
      isFromCache: snap.isFromCache,
      hasPendingWrites: snap.hasPendingWrites,
      syncStateChanged: true,
      hasCachedResults: snap.hasCachedResults,
      mutatedKeys: snap.mutatedKeys
    )
  }

  private func getOneShotSnapshot(query: Query, source: GetSource) async throws -> ViewSnapshot {
    let readID = nextListenerToken
    nextListenerToken += 1
    oneShotPendingMeta[readID] = (source: source, token: nil)
    // INVARIANT: `listen(...)` may suspend across Watch stream setup and fire `handleOneShotSnapshot`
    // before returning; `earlyOneShotResults` captures any resolution that arrives before the
    // continuation is registered.
    let token = try await listen(to: query, includeMetadataChanges: true, source: .default) { [weak self] result in
      Task {
        await self?.handleOneShotSnapshot(readID: readID, result: result)
      }
    }
    if var meta = oneShotPendingMeta[readID] {
      meta.token = token
      oneShotPendingMeta[readID] = meta
    }
    if let early = earlyOneShotResults.removeValue(forKey: readID) {
      oneShotPendingMeta.removeValue(forKey: readID)
      try? await unlisten(token: token)
      return try early.get()
    }
    return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ViewSnapshot, any Error>) in
      if let early = earlyOneShotResults.removeValue(forKey: readID) {
        oneShotPendingMeta.removeValue(forKey: readID)
        Task { try? await self.unlisten(token: token) }
        cont.resume(with: early)
        return
      }
      if isTerminated {
        oneShotPendingMeta.removeValue(forKey: readID)
        Task { try? await self.unlisten(token: token) }
        cont.resume(throwing: EngineError.failedPrecondition("Engine terminated"))
        return
      }
      oneShotReads[readID] = OneShotRead(source: source, token: token, continuation: cont)
    }
  }

  private func handleOneShotSnapshot(readID: Int32, result: Result<ViewSnapshot, GRPCStatus>) {
    let source = oneShotReads[readID]?.source ?? oneShotPendingMeta[readID]?.source
    guard let source else { return }

    let resolved: Result<ViewSnapshot, any Error>?
    switch result {
    case .failure(let status):
      resolved = .failure(status)
    case .success(let snap):
      if !snap.isFromCache {
        resolved = .success(snap)
      } else if onlineStateTracker.state == .offline {
        if source == .server {
          resolved = .failure(
            GRPCStatus(code: .unavailable, message: "Failed to get document from server because the client is offline.")
          )
        } else {
          resolved = .success(snap)
        }
      } else {
        resolved = nil
      }
    }

    guard let resolved else { return }

    if let entry = oneShotReads.removeValue(forKey: readID) {
      oneShotPendingMeta.removeValue(forKey: readID)
      Task { try? await self.unlisten(token: entry.token) }
      entry.continuation.resume(with: resolved)
    } else {
      earlyOneShotResults[readID] = resolved
    }
  }

  // MARK: - Bundles

  @discardableResult
  public func loadBundle(_ data: Data) async throws -> LoadBundleTaskProgress {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    let reader = BundleReader(databaseID: databaseID)
    let parsed = try reader.parse(data)

    if try localStore.hasNewerBundle(parsed.metadata) {
      return LoadBundleTaskProgress(
        documentsLoaded: parsed.metadata.totalDocuments,
        totalDocuments: parsed.metadata.totalDocuments,
        bytesLoaded: parsed.metadata.totalBytes,
        totalBytes: parsed.metadata.totalBytes,
        state: .success
      )
    }

    let updatedDocs = try localStore.applyBundledDocuments(
      parsed.documents,
      bundleID: parsed.metadata.bundleID
    )
    for nq in parsed.namedQueries {
      let keys = parsed.matchingKeysByQueryName[nq.name] ?? []
      try localStore.saveNamedQuery(nq, matchingKeys: keys)
    }
    try localStore.saveBundle(parsed.metadata)
    await emitLocalDocChanges(updatedDocs)

    return LoadBundleTaskProgress(
      documentsLoaded: parsed.metadata.totalDocuments,
      totalDocuments: parsed.metadata.totalDocuments,
      bytesLoaded: parsed.metadata.totalBytes,
      totalBytes: parsed.metadata.totalBytes,
      state: .success
    )
  }

  public func namedQuery(named name: String) throws -> Query? {
    try localStore.namedQuery(named: name)?.bundledQuery.toQuery()
  }

  // MARK: - Watch Snapshot Application & Limbo Tracking

  func commitWatchSnapshot(version: SnapshotVersion) async {
    let remoteEvent = watchAggregator.createRemoteEvent(
      snapshotVersion: version,
      targetDataProvider: { self.targetDataForAggregator($0) },
      isLimboTarget: { self.limboResolutionsByTarget[$0] != nil },
      remoteKeysProvider: { self.remoteKeysForAggregator($0) }
    )

    updateLimboResolutionReceipts(for: remoteEvent)
    let resolvedDocs = applyRemoteEventDocuments(remoteEvent, version: version)
    updateTargetCacheForRemoteEvent(remoteEvent, version: version)
    let emittedAny = await recomputeViewsForRemoteEvent(remoteEvent, resolvedDocs: resolvedDocs, version: version)
    await resendMismatchedTargets(remoteEvent.targetMismatches)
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

  private func applyRemoteEventDocuments(
    _ remoteEvent: RemoteEvent,
    version: SnapshotVersion
  ) -> [DocumentKey: MutableDocument] {
    if !remoteEvent.documentUpdates.isEmpty {
      return (try? localStore.applyRemoteDocuments(
        Array(remoteEvent.documentUpdates.values),
        snapshotVersion: version
      )) ?? [:]
    }
    if version != .zero {
      let lastVer = (try? localStore.backend.targetCache.lastRemoteSnapshotVersion()) ?? .zero
      if version > lastVer {
        try? localStore.backend.targetCache.setLastRemoteSnapshotVersion(version)
      }
    }
    return [:]
  }

  private func updateTargetCacheForRemoteEvent(_ remoteEvent: RemoteEvent, version: SnapshotVersion) {
    for (tid, tc) in remoteEvent.targetChanges {
      guard let oldTD = activeTargetDataByID[tid] else { continue }
      var td = oldTD
      try? localStore.backend.targetCache.removeMatchingKeys(tc.removedDocuments, forTargetID: tid)
      try? localStore.backend.targetCache.addMatchingKeys(tc.addedDocuments, forTargetID: tid)
      let isMismatch = remoteEvent.targetMismatches.contains(tid)
      if isMismatch {
        td.resumeToken = Data()
        td.snapshotVersion = .zero
        td.lastLimboFreeSnapshotVersion = .zero
      } else if !tc.resumeToken.isEmpty {
        td.resumeToken = tc.resumeToken
        if version > td.snapshotVersion { td.snapshotVersion = version }
      }
      activeTargetDataByID[tid] = td
      // Mirrors `local_store.cc:403-439` (`ShouldPersistTargetData`): omit persisting
      // global resume-token-only updates for 5 minutes (300s) when no doc changes occurred.
      let timeDelta = td.snapshotVersion.seconds - oldTD.snapshotVersion.seconds
      let docChangeCount = tc.addedDocuments.count + tc.modifiedDocuments.count + tc.removedDocuments.count
      let shouldPersist = isMismatch || oldTD.resumeToken.isEmpty || timeDelta >= 300 || docChangeCount > 0
      if shouldPersist {
        try? localStore.backend.targetCache.updateTargetData(td)
      }
    }
  }

  private func recomputeViewsForRemoteEvent(
    _ remoteEvent: RemoteEvent,
    resolvedDocs: [DocumentKey: MutableDocument],
    version: SnapshotVersion
  ) async -> Bool {
    var emittedAny = false
    for qcid in queryViewsByCanonical.keys.sorted() {
      guard var qv = queryViewsByCanonical[qcid] else { continue }
      let tid = qv.targetID
      let tc = tid.flatMap { remoteEvent.targetChanges[$0] }
      let isPendingReset = tid.map { remoteEvent.targetMismatches.contains($0) } ?? false

      var docChanges = qv.view.computeDocumentChanges(resolvedDocs)
      if docChanges.needsRefill,
        let refilled = try? localStore.executeQuery(qv.view.query, usePreviousResults: false)
      {
        let refillMap = Dictionary(uniqueKeysWithValues: refilled.map { ($0.key, $0) })
        docChanges = qv.view.computeDocumentChanges(refillMap, previousChanges: docChanges)
      }
      let res = qv.view.applyChanges(docChanges, targetChange: tc, targetIsPendingReset: isPendingReset)

      if let tid {
        for (key, isAdded) in res.limboChanges {
          if isAdded {
            await addLimboRef(key: key, targetID: tid)
          } else {
            await removeLimboRef(key: key, targetID: tid)
          }
        }
        // Mirrors `local_store.cc:463-482` (`NotifyLocalViewChanges`): advance
        // `lastLimboFreeSnapshotVersion` when the view emits a synced, limbo-free snapshot, and
        // only persist to `targetCache` when `ShouldPersistTargetData` allows it (initial
        // transition from `.zero` or `>= 300s` elapsed) so global resume-token heartbeats are
        // not prematurely flushed to disk.
        if !isPendingReset,
          let snap = res.snapshot,
          !snap.isFromCache,
          qv.view.syncState == .synced,
          qv.view.limboDocuments.isEmpty,
          let oldTD = activeTargetDataByID[tid],
          oldTD.snapshotVersion != .zero,
          oldTD.snapshotVersion > oldTD.lastLimboFreeSnapshotVersion
        {
          var td = oldTD
          td.lastLimboFreeSnapshotVersion = oldTD.snapshotVersion
          activeTargetDataByID[tid] = td
          let limboFreeDelta = td.lastLimboFreeSnapshotVersion.seconds - oldTD.lastLimboFreeSnapshotVersion.seconds
          if oldTD.lastLimboFreeSnapshotVersion == .zero || limboFreeDelta >= 300 {
            try? localStore.backend.targetCache.updateTargetData(td)
          }
        }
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
    return emittedAny
  }

  private func resendMismatchedTargets(_ mismatches: Set<Int32>) async {
    for tid in mismatches.sorted() {
      if var td = activeTargetDataByID[tid], let ws = watchStream {
        td.resumeToken = Data()
        td.expectedCount = nil
        activeTargetDataByID[tid] = td
        sentWatchTargets[tid] = Data()
        watchAggregator.recordPendingTargetRequest(tid)
        try? await ws.send(serializer.encodeListenRemoveTargetBytes(targetID: tid))
        watchAggregator.recordPendingTargetRequest(tid)
        watchStreamRequestCount += 1
        if let add = try? serializer.encodeListenAddTargetBytes(targetData: td) {
          try? await ws.send(add)
        }
      }
    }
  }

  func addLimboRef(key: DocumentKey, targetID: Int32) async {
    limboRefCountByKey[key, default: []].insert(targetID)
    guard limboTargetsByKey[key] == nil, !enqueuedLimboDocs.contains(key) else { return }
    enqueuedLimboDocs.append(key)
    await pumpEnqueuedLimboDocs()
  }

  func removeLimboRef(key: DocumentKey, targetID: Int32) async {
    limboRefCountByKey[key]?.remove(targetID)
    guard limboRefCountByKey[key]?.isEmpty ?? true else { return }
    limboRefCountByKey.removeValue(forKey: key)
    enqueuedLimboDocs.removeAll(where: { $0 == key })
    if let tid = limboTargetsByKey.removeValue(forKey: key) {
      limboResolutionsByTarget.removeValue(forKey: tid)
      sentWatchTargets.removeValue(forKey: tid)
      if let ws = watchStream {
        watchAggregator.recordPendingTargetRequest(tid)
        try? await ws.send(serializer.encodeListenRemoveTargetBytes(targetID: tid))
      }
      await pumpEnqueuedLimboDocs()
    }
  }

  func pumpEnqueuedLimboDocs() async {
    while limboTargetsByKey.count < maxConcurrentLimboResolutions, !enqueuedLimboDocs.isEmpty {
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
    guard !docs.isEmpty else { return }
    var emitted = false
    for cid in queryViewsByCanonical.keys.sorted() {
      guard var qv = queryViewsByCanonical[cid] else { continue }
      var docChanges = qv.view.computeDocumentChanges(docs)
      if docChanges.needsRefill, let refilled = try? localStore.executeQuery(qv.view.query) {
        let refillMap = Dictionary(uniqueKeysWithValues: refilled.map { ($0.key, $0) })
        docChanges = qv.view.computeDocumentChanges(refillMap, previousChanges: docChanges)
      }
      let res = qv.view.applyChanges(docChanges)
      if let tid = qv.targetID {
        for (key, isAdded) in res.limboChanges {
          if isAdded {
            await addLimboRef(key: key, targetID: tid)
          } else {
            await removeLimboRef(key: key, targetID: tid)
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
    if emitted { notifySnapshotsInSync() }
  }
}
