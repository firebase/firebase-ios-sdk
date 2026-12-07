// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/remote_store.{h,cc}
//   Android: firebase-firestore/.../remote/RemoteStore.java
//   Web:     packages/firestore/src/remote/remote_store.ts
// Swift divergence: actor-isolated extension on `FirestoreClient` coordinating online state,
// credential/user generation guards across async `await` boundaries, and stream lifecycles.

import FirestoreTransport
import Foundation

extension FirestoreClient {
  var remoteState: RemoteStreamState {
    onlineStateTracker.streamState
  }

  // MARK: - Auth/AppCheck Metadata Builder (Race-Safe & Concurrent Across Suspension)

  func fetchCurrentMetadata(expectedGeneration: Int) async throws -> GRPCMetadata? {
    let authProv = authProvider
    let appCheckProv = appCheckProvider
    // Fetch Auth and AppCheck tokens concurrently, matching `stream.cc:159-165` and
    // `datastore.cc:424-430`.
    async let authTokTask: String? = authProv?.token(forceRefresh: false)
    async let appCheckTokTask: String? = appCheckProv?.token(forceRefresh: false)
    let (authTok, appCheckTok) = try await (authTokTask, appCheckTokTask)
    // Actor reentrancy may run `handleUserChange` or `terminate` while awaiting token providers,
    // so abort immediately if lifecycle state changed.
    guard !isTerminated, expectedGeneration == userGeneration else { return nil }
    return serializer.requiredGRPCMetadata(
      authToken: authTok,
      appCheckToken: appCheckTok,
      extraHeaders: metadataProvider?.metadataHeaders() ?? []
    )
  }

  // MARK: - Online State 10-Second Timeout Timer

  func scheduleOnlineStateTimerIfNeeded() {
    guard transport.supportsAutoReconnect, onlineStateTracker.hasOnlineStateTimer else { return }
    guard remoteState.onlineStateTimerTask == nil else { return }
    remoteState.onlineStateTimerGeneration &+= 1
    let timerGen = remoteState.onlineStateTimerGeneration
    let clock = self.clock
    remoteState.onlineStateTimerTask = Task { [weak self] in
      do {
        try await clock.sleep(nanoseconds: 10_000_000_000)
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      await self?.fireOnlineStateTimeout(generation: timerGen)
    }
  }

  func cancelOnlineStateTimer() {
    remoteState.onlineStateTimerGeneration &+= 1
    remoteState.onlineStateTimerTask?.cancel()
    remoteState.onlineStateTimerTask = nil
  }

  private func fireOnlineStateTimeout(generation: UInt64) {
    guard !isTerminated, generation == remoteState.onlineStateTimerGeneration else { return }
    remoteState.onlineStateTimerTask = nil
    if let nextState = onlineStateTracker.handleOnlineStateTimeout() {
      broadcastOnlineState(nextState)
    }
  }

  func installOnlineStateTrackerHookIfNeeded() {
    guard onlineStateTracker.onUpdateState == nil else { return }
    onlineStateTracker.onUpdateState = { [weak self, weak state = remoteState] newState in
      if let state {
        state.onlineStateTimerGeneration &+= 1
        state.onlineStateTimerTask?.cancel()
        state.onlineStateTimerTask = nil
      }
      if newState == .unknown {
        Task { [weak self] in
          await self?.scheduleWatchIdleTimerIfNeeded()
        }
      }
    }
  }

  // MARK: - Network, Reachability, User Change, & Timers

  public func enableNetwork() async throws {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    installOnlineStateTrackerHookIfNeeded()
    networkEnabled = true
    cancelOnlineStateTimer()
    if let nextState = onlineStateTracker.updateState(.unknown) {
      broadcastOnlineState(nextState)
    }
    if transport.supportsAutoReconnect {
      Task { [weak self] in
        await self?.reopenActiveWatchTargetsInBackground()
      }
      Task { [weak self] in
        await self?.fillWritePipelineInBackground()
      }
    } else {
      try await reopenActiveWatchTargets()
      guard !isTerminated else { return }
      try await fillWritePipeline()
    }
  }

  public func disableNetwork() async throws {
    networkEnabled = false
    watchReconnectTask?.cancel()
    watchReconnectTask = nil
    writeReconnectTask?.cancel()
    writeReconnectTask = nil
    cancelOnlineStateTimer()
    cancelWatchIdleTimer()
    cancelWriteIdleTimer()
    await closeStreams(countWriteStop: true, graceful: true)
    if let nextState = onlineStateTracker.updateState(.offline) {
      broadcastOnlineState(nextState)
    }
  }

  /// Handles OS network reachability changes (for example, `NWPathMonitor` Wi-Fi <-> Cellular
  /// transitions), mirroring `ConnectivityMonitor` callback handling in `RemoteStore`.
  public func handleNetworkReachabilityChange(isReachable: Bool) async {
    guard !isTerminated else { return }
    if isReachable {
      let now = clock.now()
      watchBackoff.reset(now: now)
      writeBackoff.reset(now: now)
      watchReconnectTask?.cancel()
      watchReconnectTask = nil
      writeReconnectTask?.cancel()
      writeReconnectTask = nil
      guard networkEnabled else { return }
      let hasActiveTargets = !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty
      if transport.supportsAutoReconnect {
        if watchStream == nil, hasActiveTargets {
          Task { [weak self] in
            await self?.reopenActiveWatchTargetsInBackground()
          }
        }
        if writeStream == nil {
          Task { [weak self] in
            await self?.fillWritePipelineInBackground()
          }
        }
      } else {
        if watchStream == nil, hasActiveTargets {
          try? await reopenActiveWatchTargets()
        }
        if writeStream == nil {
          try? await fillWritePipeline()
        }
      }
    } else {
      await closeStreams(countWriteStop: false)
      if networkEnabled, !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty {
        if let nextState = onlineStateTracker.handleWatchStreamFailure() {
          broadcastOnlineState(nextState)
        }
        if !onlineStateTracker.hasOnlineStateTimer {
          cancelOnlineStateTimer()
        }
      }
    }
  }

  func broadcastOnlineState(_ next: OnlineState) {
    var emitted = false
    for (cid, var qv) in queryViewsByCanonical {
      let res = qv.view.applyOnlineStateChange(next)
      if let snap = res.snapshot {
        for (tok, var reg) in qv.registrations {
          if reg.onViewSnapshot(snap, onlineState: next) { emitted = true }
          qv.registrations[tok] = reg
        }
      }
      for (tok, var reg) in qv.registrations {
        if reg.onOnlineStateChanged(next) { emitted = true }
        qv.registrations[tok] = reg
      }
      queryViewsByCanonical[cid] = qv
    }
    if emitted { notifySnapshotsInSync() }
  }

  public func handleUserChange(_ user: User) async throws {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    let userChanged = (user != localStore.currentUser)
    // Increment generation counters before any `await` so in-flight stream opens, reader events,
    // and credential fetches from the prior user reject stale state immediately.
    userGeneration += 1
    remoteState.watchStreamGeneration &+= 1
    remoteState.writeStreamGeneration &+= 1
    cancelOnlineStateTimer()
    cancelWatchIdleTimer()
    cancelWriteIdleTimer()
    let now = clock.now()
    watchBackoff.reset(now: now)
    writeBackoff.reset(now: now)

    if userChanged {
      let cancelledStatus = GRPCStatus(
        code: .cancelled,
        message: "'waitForPendingWrites' callback is cancelled due to user change."
      )
      let cancelledWaiters = pendingWritesWaiters
      pendingWritesWaiters.removeAll()
      for waiters in cancelledWaiters.values {
        for w in waiters {
          w.onComplete(.failure(cancelledStatus))
        }
      }
      let prevKeys = try Set((localStore.mutationQueue.allMutationBatches()).flatMap(\.keys))
      try localStore.handleUserChange(user)
      let newKeys = try Set((localStore.mutationQueue.allMutationBatches()).flatMap(\.keys))
      let affected = prevKeys.union(newKeys)
      if !affected.isEmpty {
        let updated = try localStore.localDocuments.getDocuments(Array(affected))
        await emitLocalDocChanges(updated)
      }
    }
    await closeStreams(countWriteStop: false)
    guard !isTerminated else { return }
    inFlightBatchIDs.removeAll()
    if networkEnabled {
      if transport.supportsAutoReconnect {
        Task { [weak self] in
          await self?.reopenActiveWatchTargetsInBackground()
        }
        Task { [weak self] in
          await self?.fillWritePipelineInBackground()
        }
      } else {
        try await reopenActiveWatchTargets()
        guard !isTerminated else { return }
        try await fillWritePipeline()
      }
    }
  }

  public func runTimer(_ timerID: String) async throws {
    guard !isTerminated else { return }
    switch timerID {
    case "all":
      cancelOnlineStateTimer()
      if let nextState = onlineStateTracker.handleOnlineStateTimeout() {
        broadcastOnlineState(nextState)
      }
      if networkEnabled, watchStream == nil {
        try await reopenActiveWatchTargets()
      }
      if networkEnabled, writeStream == nil {
        try await fillWritePipeline()
      }
    case "online_state_timeout":
      cancelOnlineStateTimer()
      if let nextState = onlineStateTracker.handleOnlineStateTimeout() {
        broadcastOnlineState(nextState)
      }
    case "listen_stream_connection_backoff":
      if networkEnabled, watchStream == nil {
        try await reopenActiveWatchTargets()
      }
    case "write_stream_connection_backoff":
      if networkEnabled, writeStream == nil {
        try await fillWritePipeline()
      }
    case "listen_stream_idle":
      if activeTargetDataByID.isEmpty, limboResolutionsByTarget.isEmpty {
        await closeWatchStream()
      }
    case "write_stream_idle":
      if inFlightBatchIDs.isEmpty {
        await closeWriteStream(countStop: true, graceful: true)
      }
    default:
      break
    }
  }

  func closeStreams(countWriteStop: Bool, graceful: Bool = false) async {
    cancelOnlineStateTimer()
    cancelWatchIdleTimer()
    cancelWriteIdleTimer()
    if isTerminated {
      let waiters = remoteState.userWriteWaiters
      remoteState.userWriteWaiters.removeAll(keepingCapacity: false)
      remoteState.userWriteCompletions.removeAll(keepingCapacity: false)
      remoteState.userEarlyWriteResults.removeAll(keepingCapacity: false)
      remoteState.pendingWriteAndWaitKeys.removeAll(keepingCapacity: false)
      for (_, cont) in waiters {
        cont.resume(throwing: EngineError.failedPrecondition("Engine terminated"))
      }
    }
    await closeWatchStream()
    await closeWriteStream(countStop: countWriteStop, graceful: graceful)
  }
}
