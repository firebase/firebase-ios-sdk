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

  /// Invalidates cached Auth and AppCheck tokens sequentially, returning `false` if termination,
  /// user switches, or stream generation changes occur across either suspension point.
  func invalidateTokensGuarded(expectedUserGen: Int,
                               expectedWatchStreamGen: UInt64? = nil,
                               expectedWriteStreamGen: UInt64? = nil,
                               requireWatchStreamNil: Bool = false,
                               requireWriteStreamNil: Bool = false) async -> Bool {
    func isStillValid() -> Bool {
      guard !isTerminated, expectedUserGen == userGeneration else { return false }
      if let watchGen = expectedWatchStreamGen, remoteState.watchStreamGeneration != watchGen {
        return false
      }
      if let writeGen = expectedWriteStreamGen, remoteState.writeStreamGeneration != writeGen {
        return false
      }
      if requireWatchStreamNil, watchStream != nil { return false }
      if requireWriteStreamNil, writeStream != nil { return false }
      return true
    }
    await authProvider?.invalidateToken()
    guard isStillValid() else { return false }
    await appCheckProvider?.invalidateToken()
    return isStillValid()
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
    if watchStream == nil {
      remoteState.watchStreamGeneration &+= 1
    }
    if writeStream == nil {
      remoteState.writeStreamGeneration &+= 1
    }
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
    guard !networkEnabled, !isTerminated else { return }
    if let nextState = onlineStateTracker.updateState(.offline) {
      broadcastOnlineState(nextState)
    }
  }

  /// Handles OS network reachability changes (for example, `NWPathMonitor` Wi-Fi <-> Cellular
  /// transitions), mirroring `ConnectivityMonitor` callback handling in `RemoteStore`.
  public func handleNetworkReachabilityChange(isReachable: Bool) async {
    guard !isTerminated else { return }
    remoteState.reachabilityGeneration &+= 1
    let reachGen = remoteState.reachabilityGeneration
    let gen = userGeneration
    if isReachable {
      // Mirror `RemoteStore::RestartNetwork` (`remote_store.cc:590-597`): close existing streams
      // before reopening so delayed `.closed(.unavailable)` events from a recycled network
      // interface cannot race against the replacement streams.
      await closeStreams(countWriteStop: false)
      guard !isTerminated,
            gen == userGeneration,
            reachGen == remoteState.reachabilityGeneration
      else {
        return
      }
      let now = clock.now()
      watchBackoff.reset(now: now)
      writeBackoff.reset(now: now)
      guard networkEnabled else { return }
      if let nextState = onlineStateTracker.updateState(.unknown) {
        broadcastOnlineState(nextState)
      }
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
          guard !isTerminated,
                gen == userGeneration,
                reachGen == remoteState.reachabilityGeneration,
                networkEnabled
          else {
            return
          }
        }
        if writeStream == nil {
          try? await fillWritePipeline()
        }
      }
    } else {
      await closeStreams(countWriteStop: false)
      guard !isTerminated,
            gen == userGeneration,
            reachGen == remoteState.reachabilityGeneration
      else {
        return
      }
      // OS reachability explicitly reported no network path; move directly to `.offline` so active
      // views transition to cached state and reads do not strand in `.unknown`.
      cancelOnlineStateTimer()
      if let nextState = onlineStateTracker.updateState(.offline) {
        broadcastOnlineState(nextState)
      }
    }
  }

  func broadcastOnlineState(_ next: OnlineState) {
    var emitted = false
    for (query, var qv) in queryViewsByQuery {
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
      queryViewsByQuery[query] = qv
    }
    if emitted { notifySnapshotsInSync() }
  }

  public func handleUserChange(_ user: User) async throws {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    // Increment generation counters before any `await` so in-flight stream opens, reader events,
    // and credential fetches from the prior user reject stale state immediately.
    userGeneration += 1
    let myUserGen = userGeneration
    remoteState.watchStreamGeneration &+= 1
    remoteState.writeStreamGeneration &+= 1
    cancelOnlineStateTimer()
    cancelWatchIdleTimer()
    cancelWriteIdleTimer()
    let now = clock.now()
    watchBackoff.reset(now: now)
    writeBackoff.reset(now: now)

    // Close Watch and Write streams before switching users and emitting local doc changes so
    // limbo targets for the new user can never be transmitted on the previous user's Watch stream.
    await closeStreams(countWriteStop: false)
    guard !isTerminated, myUserGen == userGeneration else { return }
    while watchStream != nil || writeStream != nil {
      await closeStreams(countWriteStop: false)
      guard !isTerminated, myUserGen == userGeneration else { return }
    }

    if networkEnabled, let nextState = onlineStateTracker.updateState(.unknown) {
      broadcastOnlineState(nextState)
    }

    let userChanged = (user != localStore.currentUser)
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
    guard !isTerminated, myUserGen == userGeneration else { return }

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
        guard !isTerminated, myUserGen == userGeneration else { return }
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
        watchReconnectTask?.cancel()
        watchReconnectTask = nil
        try await reopenActiveWatchTargets()
      }
      if networkEnabled, writeStream == nil {
        writeReconnectTask?.cancel()
        writeReconnectTask = nil
        try await fillWritePipeline()
      }
    case "online_state_timeout":
      cancelOnlineStateTimer()
      if let nextState = onlineStateTracker.handleOnlineStateTimeout() {
        broadcastOnlineState(nextState)
      }
    case "listen_stream_connection_backoff":
      if networkEnabled, watchStream == nil {
        watchReconnectTask?.cancel()
        watchReconnectTask = nil
        try await reopenActiveWatchTargets()
      }
    case "write_stream_connection_backoff":
      if networkEnabled, writeStream == nil {
        writeReconnectTask?.cancel()
        writeReconnectTask = nil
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
      let retrySleeps = remoteState.transactionRetrySleepTasks
      remoteState.transactionRetrySleepTasks.removeAll(keepingCapacity: false)
      for (_, task) in retrySleeps {
        task.cancel()
      }
    }
    let detachedWatch = detachWatchStream(cancelReader: true)
    let detachedWrite = detachWriteStream(
      countStop: countWriteStop,
      cancelReader: true,
      graceful: graceful
    )
    if let ws = detachedWatch.stream {
      await ws.cancel()
    }
    await finishClosingWriteStream(detachedWrite)
  }
}
