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

/// Owns remote stream lifecycles (`WatchStream`, `WriteStream`), `OnlineStateTracker`,
/// reachability generation tracking, and online-state / transaction-retry timers, mirroring
/// C++ `RemoteStore` and Android `RemoteStore.java`.
///
/// Owned strictly inside `FirestoreClient`'s serial actor isolation domain.
final class RemoteStore {
  var networkEnabled: Bool = true
  let onlineStateTracker = OnlineStateTracker()
  let watchStream = WatchStream()
  let writeStream = WriteStream()
  var reachabilityGeneration: UInt64 = 0

  var onlineStateTimerTask: Task<Void, Never>?
  var onlineStateTimerGeneration: UInt64 = 0

  private var nextTransactionRetrySleepID: UInt64 = 0
  private var transactionRetrySleepTasks: [UInt64: Task<Void, any Error>] = [:]

  deinit {
    onlineStateTimerTask?.cancel()
    for task in transactionRetrySleepTasks.values {
      task.cancel()
    }
  }

  func cancelOnlineStateTimer() {
    onlineStateTimerGeneration &+= 1
    onlineStateTimerTask?.cancel()
    onlineStateTimerTask = nil
  }

  func registerTransactionRetrySleep(nanoseconds: UInt64,
                                     clock: any FirestoreClock)
    -> (id: UInt64, task: Task<Void, any Error>) {
    nextTransactionRetrySleepID &+= 1
    let sleepID = nextTransactionRetrySleepID
    let task = Task<Void, any Error> {
      try await clock.sleep(nanoseconds: nanoseconds)
    }
    transactionRetrySleepTasks[sleepID] = task
    return (sleepID, task)
  }

  func finishTransactionRetrySleep(id: UInt64) {
    if let task = transactionRetrySleepTasks.removeValue(forKey: id) {
      task.cancel()
    }
  }

  func cancelAllTransactionRetrySleeps() {
    let sleeps = transactionRetrySleepTasks
    transactionRetrySleepTasks.removeAll(keepingCapacity: false)
    for (_, task) in sleeps {
      task.cancel()
    }
  }

  func clearOnTermination() {
    cancelOnlineStateTimer()
    cancelAllTransactionRetrySleeps()
    watchStream.sentTargets.removeAll(keepingCapacity: false)
    watchStream.sentTargetReadTimes.removeAll(keepingCapacity: false)
    watchStream.aggregator.reset()
    writeStream.inFlightBatchIDs.removeAll(keepingCapacity: false)
  }
}

extension FirestoreClient {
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
      if let watchGen = expectedWatchStreamGen, remoteStore.watchStream.generation != watchGen {
        return false
      }
      if let writeGen = expectedWriteStreamGen, remoteStore.writeStream.generation != writeGen {
        return false
      }
      if requireWatchStreamNil, remoteStore.watchStream.stream != nil { return false }
      if requireWriteStreamNil, remoteStore.writeStream.stream != nil { return false }
      return true
    }
    await authProvider?.invalidateToken()
    guard isStillValid() else { return false }
    await appCheckProvider?.invalidateToken()
    return isStillValid()
  }

  // MARK: - Online State 10-Second Timeout Timer

  func scheduleOnlineStateTimerIfNeeded() {
    guard transport.supportsAutoReconnect,
          remoteStore.onlineStateTracker.hasOnlineStateTimer else { return }
    guard remoteStore.onlineStateTimerTask == nil else { return }
    remoteStore.onlineStateTimerGeneration &+= 1
    let timerGen = remoteStore.onlineStateTimerGeneration
    let clock = self.clock
    remoteStore.onlineStateTimerTask = Task { [weak self] in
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
    remoteStore.cancelOnlineStateTimer()
  }

  private func fireOnlineStateTimeout(generation: UInt64) {
    guard !isTerminated, generation == remoteStore.onlineStateTimerGeneration else { return }
    remoteStore.onlineStateTimerTask = nil
    if let nextState = remoteStore.onlineStateTracker.handleOnlineStateTimeout() {
      broadcastOnlineState(nextState)
    }
  }

  func installOnlineStateTrackerHookIfNeeded() {
    guard remoteStore.onlineStateTracker.onUpdateState == nil else { return }
    remoteStore.onlineStateTracker.onUpdateState = { [
      weak self,
      weak store = remoteStore
    ] newState in
      store?.cancelOnlineStateTimer()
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
    remoteStore.networkEnabled = true
    if remoteStore.watchStream.stream == nil {
      remoteStore.watchStream.generation &+= 1
    }
    if remoteStore.writeStream.stream == nil {
      remoteStore.writeStream.generation &+= 1
    }
    cancelOnlineStateTimer()
    if let nextState = remoteStore.onlineStateTracker.updateState(.unknown) {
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
    remoteStore.networkEnabled = false
    remoteStore.watchStream.reconnectTask?.cancel()
    remoteStore.watchStream.reconnectTask = nil
    remoteStore.writeStream.reconnectTask?.cancel()
    remoteStore.writeStream.reconnectTask = nil
    cancelOnlineStateTimer()
    cancelWatchIdleTimer()
    cancelWriteIdleTimer()
    await closeStreams(countWriteStop: true, graceful: true)
    guard !remoteStore.networkEnabled, !isTerminated else { return }
    if let nextState = remoteStore.onlineStateTracker.updateState(.offline) {
      broadcastOnlineState(nextState)
    }
  }

  /// Handles OS network reachability changes (for example, `NWPathMonitor` Wi-Fi <-> Cellular
  /// transitions), mirroring `ConnectivityMonitor` callback handling in `RemoteStore`.
  public func handleNetworkReachabilityChange(isReachable: Bool) async {
    guard !isTerminated else { return }
    remoteStore.reachabilityGeneration &+= 1
    let reachGen = remoteStore.reachabilityGeneration
    let gen = userGeneration
    if isReachable {
      // Mirror `RemoteStore::RestartNetwork` (`remote_store.cc:590-597`): close existing streams
      // before reopening so delayed `.closed(.unavailable)` events from a recycled network
      // interface cannot race against the replacement streams.
      await closeStreams(countWriteStop: false)
      guard !isTerminated,
            gen == userGeneration,
            reachGen == remoteStore.reachabilityGeneration
      else {
        return
      }
      let now = clock.now()
      remoteStore.watchStream.backoff.reset(now: now)
      remoteStore.writeStream.backoff.reset(now: now)
      guard remoteStore.networkEnabled else { return }
      if let nextState = remoteStore.onlineStateTracker.updateState(.unknown) {
        broadcastOnlineState(nextState)
      }
      let hasActiveTargets = !syncEngine.activeTargetDataByID.isEmpty || !syncEngine
        .limboResolutionsByTarget.isEmpty
      if transport.supportsAutoReconnect {
        if remoteStore.watchStream.stream == nil, hasActiveTargets {
          Task { [weak self] in
            await self?.reopenActiveWatchTargetsInBackground()
          }
        }
        if remoteStore.writeStream.stream == nil {
          Task { [weak self] in
            await self?.fillWritePipelineInBackground()
          }
        }
      } else {
        if remoteStore.watchStream.stream == nil, hasActiveTargets {
          try? await reopenActiveWatchTargets()
          guard !isTerminated,
                gen == userGeneration,
                reachGen == remoteStore.reachabilityGeneration,
                remoteStore.networkEnabled
          else {
            return
          }
        }
        if remoteStore.writeStream.stream == nil {
          try? await fillWritePipeline()
        }
      }
    } else {
      await closeStreams(countWriteStop: false)
      guard !isTerminated,
            gen == userGeneration,
            reachGen == remoteStore.reachabilityGeneration
      else {
        return
      }
      // OS reachability explicitly reported no network path; move directly to `.offline` so active
      // views transition to cached state and reads do not strand in `.unknown`. Keep backoff
      // reconnects armed when `networkEnabled` so connectivity still recovers if a subsequent OS
      // reachability-up callback is delayed or omitted (matching Android/C++/Web `RemoteStore`).
      cancelOnlineStateTimer()
      if let nextState = remoteStore.onlineStateTracker.updateState(.offline) {
        broadcastOnlineState(nextState)
      }
      if remoteStore.networkEnabled, transport.supportsAutoReconnect {
        let now = clock.now()
        let hasActiveTargets = !syncEngine.activeTargetDataByID.isEmpty || !syncEngine
          .limboResolutionsByTarget.isEmpty
        if hasActiveTargets, remoteStore.watchStream.reconnectTask == nil {
          if remoteStore.watchStream.backoff.currentBase == 0 {
            _ = remoteStore.watchStream.backoff.nextDelay(random: random, now: now)
          }
          scheduleWatchReconnect()
        }
        let hasPendingWrites = (try? localStore.hasPendingMutations()) == true
        if hasPendingWrites, remoteStore.writeStream.reconnectTask == nil {
          if remoteStore.writeStream.backoff.currentBase == 0 {
            _ = remoteStore.writeStream.backoff.nextDelay(random: random, now: now)
          }
          scheduleWriteReconnect()
        }
      }
    }
  }

  func broadcastOnlineState(_ next: OnlineState) {
    var emitted = false
    for (query, qv) in syncEngine.queryViewsByQuery {
      let res = qv.view.applyOnlineStateChange(next)
      if let snap = res.snapshot {
        if eventManager.onViewSnapshot(snap, onlineState: next) {
          emitted = true
        }
      }
      syncEngine.queryViewsByQuery[query] = qv
    }
    if eventManager.handleOnlineStateChange(next) {
      emitted = true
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
    remoteStore.watchStream.generation &+= 1
    remoteStore.writeStream.generation &+= 1
    cancelOnlineStateTimer()
    cancelWatchIdleTimer()
    cancelWriteIdleTimer()
    let now = clock.now()
    remoteStore.watchStream.backoff.reset(now: now)
    remoteStore.writeStream.backoff.reset(now: now)

    // Close Watch and Write streams before switching users and emitting local doc changes so
    // limbo targets for the new user can never be transmitted on the previous user's Watch stream.
    await closeStreams(countWriteStop: false)
    guard !isTerminated, myUserGen == userGeneration else { return }
    while remoteStore.watchStream.stream != nil || remoteStore.writeStream.stream != nil {
      await closeStreams(countWriteStop: false)
      guard !isTerminated, myUserGen == userGeneration else { return }
    }

    if remoteStore.networkEnabled,
       let nextState = remoteStore.onlineStateTracker.updateState(.unknown) {
      broadcastOnlineState(nextState)
    }

    let userChanged = (user != localStore.currentUser)
    if userChanged {
      let cancelledStatus = GRPCStatus(
        code: .cancelled,
        message: "'waitForPendingWrites' callback is cancelled due to user change."
      )
      let cancelledWaiters = syncEngine.pendingWritesWaiters
      syncEngine.pendingWritesWaiters.removeAll()
      for waiters in cancelledWaiters.values {
        for w in waiters {
          w.onComplete(.failure(cancelledStatus))
        }
      }
      let updated = try localStore.handleUserChange(user)
      if !updated.isEmpty {
        await emitLocalDocChanges(updated)
      }
    }
    guard !isTerminated, myUserGen == userGeneration else { return }

    if remoteStore.networkEnabled {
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
    guard let timer = TimerId(rawValue: timerID) else { return }
    try await runTimer(timer)
  }

  public func runTimer(_ timer: TimerId) async throws {
    guard !isTerminated else { return }
    switch timer {
    case .all:
      cancelOnlineStateTimer()
      if let nextState = remoteStore.onlineStateTracker.handleOnlineStateTimeout() {
        broadcastOnlineState(nextState)
      }
      if remoteStore.networkEnabled, remoteStore.watchStream.stream == nil {
        remoteStore.watchStream.reconnectTask?.cancel()
        remoteStore.watchStream.reconnectTask = nil
        try await reopenActiveWatchTargets()
      }
      if remoteStore.networkEnabled, remoteStore.writeStream.stream == nil {
        remoteStore.writeStream.reconnectTask?.cancel()
        remoteStore.writeStream.reconnectTask = nil
        try await fillWritePipeline()
      }
    case .onlineStateTimeout:
      cancelOnlineStateTimer()
      if let nextState = remoteStore.onlineStateTracker.handleOnlineStateTimeout() {
        broadcastOnlineState(nextState)
      }
    case .listenStreamConnectionBackoff:
      if remoteStore.networkEnabled, remoteStore.watchStream.stream == nil {
        remoteStore.watchStream.reconnectTask?.cancel()
        remoteStore.watchStream.reconnectTask = nil
        try await reopenActiveWatchTargets()
      }
    case .writeStreamConnectionBackoff:
      if remoteStore.networkEnabled, remoteStore.writeStream.stream == nil {
        remoteStore.writeStream.reconnectTask?.cancel()
        remoteStore.writeStream.reconnectTask = nil
        try await fillWritePipeline()
      }
    case .listenStreamIdle:
      if syncEngine.activeTargetDataByID.isEmpty, syncEngine.limboResolutionsByTarget.isEmpty {
        await closeWatchStream()
      }
    case .writeStreamIdle:
      if remoteStore.writeStream.inFlightBatchIDs.isEmpty {
        await closeWriteStream(countStop: true, graceful: true)
      }
    case .garbageCollection:
      _ = runScheduledLruGCCycle()
    case .indexBackfill:
      _ = runScheduledIndexBackfillCycle()
    case .healthCheckTimeout, .retryTransaction:
      break
    }
  }

  func closeStreams(countWriteStop: Bool, graceful: Bool = false) async {
    cancelOnlineStateTimer()
    cancelWatchIdleTimer()
    cancelWriteIdleTimer()
    if isTerminated {
      syncEngine.failUserWriteWaitersOnTermination()
      remoteStore.cancelAllTransactionRetrySleeps()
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
