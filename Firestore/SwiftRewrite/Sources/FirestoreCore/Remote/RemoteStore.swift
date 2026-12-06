// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/remote_store.{h,cc}
//   Android: firebase-firestore/.../remote/RemoteStore.java
//   Web:     packages/firestore/src/remote/remote_store.ts
// Swift divergence: actor-isolated extension on `FirestoreClient` coordinating online state,
// credential/user generation guards across async `await` boundaries, and stream lifecycles.

import FirestoreTransport
import Foundation

extension FirestoreClient {
  // MARK: - Auth/AppCheck Metadata Builder (Race-Safe Across Suspension)

  func fetchCurrentMetadata(expectedGeneration: Int) async throws -> GRPCMetadata? {
    var authTok: String?
    if let authProvider {
      // INVARIANT: Actor reentrancy may run `handleUserChange` or `terminate` while awaiting the
      // auth provider; abort immediately if `isTerminated` or `userGeneration` changed so stale
      // credentials from a prior user can never attach to a new user's stream or RPC.
      authTok = try await authProvider.token(forceRefresh: false)
    }
    guard !isTerminated, expectedGeneration == userGeneration else { return nil }
    var appCheckTok: String?
    if let appCheckProvider {
      appCheckTok = try await appCheckProvider.token(forceRefresh: false)
    }
    guard !isTerminated, expectedGeneration == userGeneration else { return nil }
    return serializer.requiredGRPCMetadata(
      authToken: authTok,
      appCheckToken: appCheckTok,
      extraHeaders: metadataProvider?.metadataHeaders() ?? []
    )
  }

  // MARK: - Network, Reachability, User Change, & Timers

  public func enableNetwork() async throws {
    networkEnabled = true
    if let nextState = onlineStateTracker.updateState(.unknown) {
      broadcastOnlineState(nextState)
    }
    try await reopenActiveWatchTargets()
    try await fillWritePipeline()
  }

  public func disableNetwork() async throws {
    networkEnabled = false
    watchReconnectTask?.cancel()
    watchReconnectTask = nil
    writeReconnectTask?.cancel()
    writeReconnectTask = nil
    await closeStreams(countWriteStop: true)
    if let nextState = onlineStateTracker.updateState(.offline) {
      broadcastOnlineState(nextState)
    }
  }

  /// Handles OS network reachability changes (for example, `NWPathMonitor` Wi-Fi <-> Cellular
  /// transitions), mirroring `ConnectivityMonitor` callback handling in `RemoteStore`.
  public func handleNetworkReachabilityChange(isReachable: Bool) async {
    guard !isTerminated else { return }
    if isReachable {
      watchBackoff.reset()
      writeBackoff.reset()
      watchReconnectTask?.cancel()
      watchReconnectTask = nil
      writeReconnectTask?.cancel()
      writeReconnectTask = nil
      guard networkEnabled else { return }
      if watchStream == nil && (!activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty) {
        try? await reopenActiveWatchTargets()
      }
      if writeStream == nil {
        try? await fillWritePipeline()
      }
    } else {
      await closeStreams(countWriteStop: false)
      if networkEnabled && (!activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty) {
        if let nextState = onlineStateTracker.handleWatchStreamFailure() {
          broadcastOnlineState(nextState)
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
    // INVARIANT: Increment `userGeneration` before any `await` so any in-flight stream open or
    // credential fetch for the previous user detects the generation mismatch and cancels itself.
    userGeneration += 1
    let cancelledStatus = GRPCStatus(
      code: .cancelled,
      message: "'waitForPendingWrites' callback is cancelled due to user change."
    )
    let cancelledWaiters = pendingWritesWaiters
    pendingWritesWaiters.removeAll()
    for waiters in cancelledWaiters.values {
      for w in waiters { w(cancelledStatus) }
    }
    let prevKeys = Set((try localStore.mutationQueue.allMutationBatches()).flatMap(\.keys))
    try localStore.handleUserChange(user)
    let newKeys = Set((try localStore.mutationQueue.allMutationBatches()).flatMap(\.keys))
    let affected = prevKeys.union(newKeys)
    if !affected.isEmpty {
      let updated = try localStore.localDocuments.getDocuments(Array(affected))
      await emitLocalDocChanges(updated)
    }
    await closeStreams(countWriteStop: false)
    inFlightBatchIDs.removeAll()
    if networkEnabled {
      if transport.supportsAutoReconnect {
        Task { [weak self] in
          guard let self else { return }
          try? await self.reopenActiveWatchTargets()
          await self.fillWritePipelineInBackground()
        }
      } else {
        try await reopenActiveWatchTargets()
        try await fillWritePipeline()
      }
    }
  }

  public func runTimer(_ timerID: String) async throws {
    switch timerID {
    case "all":
      if let nextState = onlineStateTracker.handleOnlineStateTimeout() {
        broadcastOnlineState(nextState)
      }
      if networkEnabled && watchStream == nil {
        try await reopenActiveWatchTargets()
      }
      if networkEnabled && writeStream == nil {
        try await fillWritePipeline()
      }
    case "online_state_timeout":
      if let nextState = onlineStateTracker.handleOnlineStateTimeout() {
        broadcastOnlineState(nextState)
      }
    case "listen_stream_connection_backoff":
      if networkEnabled && watchStream == nil {
        try await reopenActiveWatchTargets()
      }
    case "write_stream_connection_backoff":
      if networkEnabled && writeStream == nil {
        try await fillWritePipeline()
      }
    case "listen_stream_idle":
      if activeTargetDataByID.isEmpty && limboResolutionsByTarget.isEmpty {
        await closeWatchStream()
      }
    case "write_stream_idle":
      if inFlightBatchIDs.isEmpty {
        await closeWriteStream(countStop: true)
      }
    default:
      break
    }
  }

  func closeStreams(countWriteStop: Bool) async {
    await closeWatchStream()
    await closeWriteStream(countStop: countWriteStop)
  }
}
