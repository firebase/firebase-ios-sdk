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
//   C++:     Firestore/core/src/core/firestore_client.{h,cc}
//   Android: firebase-firestore/.../core/FirestoreClient.java
//   Web:     packages/firestore/src/core/firestore_client.ts
// Swift divergence: single Swift 6 `actor FirestoreClient` backed by `FirestoreWorkerExecutor`
// (a dedicated non-cooperative serial `DispatchQueue`) with extensions split across
// `SyncEngine.swift`, `RemoteStore.swift`, `WatchStream.swift`, `WriteStream.swift`, and
// `Datastore.swift`, enforcing compile-time serial isolation with zero `@unchecked Sendable`.

import Dispatch
import FirestoreTransport
import Foundation

public enum EngineError: Error, Sendable, Equatable {
  case unimplemented(String)
  case invalidArgument(String)
  case failedPrecondition(String)
  case aborted(String)
}

public struct User: Sendable, Equatable, Hashable {
  public let uid: String?
  public static let unauthenticated = User(uid: nil)

  public init(uid: String?) {
    self.uid = uid
  }
}

public enum PersistenceMode: Sendable, Equatable {
  case memory(eagerGC: Bool)
  case sqlite(fileURL: URL)
}

public protocol AuthTokenProvider: Sendable {
  func token(forceRefresh: Bool) async throws -> String?
  func invalidateToken() async
}

public protocol AppCheckTokenProvider: Sendable {
  func token(forceRefresh: Bool) async throws -> String?
  func invalidateToken() async
}

/// Supplies Firebase platform metadata headers (`x-firebase-client`, `x-firebase-client-log-type`,
/// `x-firebase-gmpid`), mirroring `firebase_metadata_provider.h`.
public protocol FirebaseMetadataProvider: Sendable {
  func metadataHeaders() -> [(String, String)]
}

/// Optional observer for write acknowledgements and rejections (defaults to `nil` in production
/// so normal apps incur zero diagnostic memory overhead).
public protocol WriteAcknowledgementObserver: Sendable {
  func didAcknowledge(keys: [DocumentKey])
  func didReject(keys: [DocumentKey])
}

/// Snapshot of internal sync state exposed for spec-test assertions (`expectedState`).
public struct SyncEngineDiagnostics: Sendable, Equatable {
  public var activeTargets: [Int32: Data]
  public var activeTargetReadTimes: [Int32: SnapshotVersion]
  public var activeLimboDocs: Set<DocumentKey>
  public var enqueuedLimboDocs: Set<DocumentKey>
  public var numOutstandingWrites: Int
  public var watchStreamRequestCount: Int
  public var writeStreamRequestCount: Int

  public init(activeTargets: [Int32: Data] = [:],
              activeTargetReadTimes: [Int32: SnapshotVersion] = [:],
              activeLimboDocs: Set<DocumentKey> = [],
              enqueuedLimboDocs: Set<DocumentKey> = [],
              numOutstandingWrites: Int = 0,
              watchStreamRequestCount: Int = 0,
              writeStreamRequestCount: Int = 0) {
    self.activeTargets = activeTargets
    self.activeTargetReadTimes = activeTargetReadTimes
    self.activeLimboDocs = activeLimboDocs
    self.enqueuedLimboDocs = enqueuedLimboDocs
    self.numOutstandingWrites = numOutstandingWrites
    self.watchStreamRequestCount = watchStreamRequestCount
    self.writeStreamRequestCount = writeStreamRequestCount
  }
}

public enum GetSource: Sendable, Equatable {
  case `default`
  case server
  case cache
}

/// Backwards-compatible alias while callers migrate to `FirestoreClient`.
public typealias FirestoreEngine = FirestoreClient

/// Single serial-executor actor owning all mutable `LocalStore`, `RemoteStore`, `SyncEngine`,
/// and `EventManager` state. Enforces Swift 6 compile-time isolation with zero `@unchecked
/// Sendable`.
public actor FirestoreClient {
  static let listenRPCPath = "/google.firestore.v1.Firestore/Listen"
  static let writeRPCPath = "/google.firestore.v1.Firestore/Write"
  static let commitRPCPath = "/google.firestore.v1.Firestore/Commit"
  static let batchGetRPCPath = "/google.firestore.v1.Firestore/BatchGetDocuments"
  static let runAggregationQueryRPCPath = "/google.firestore.v1.Firestore/RunAggregationQuery"
  static let maxPendingWrites = 10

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

  public static let defaultCacheSizeBytes: Int64 = LruParams.defaultCacheSizeBytes
  public static let cacheSizeUnlimited: Int64 = LruParams.cacheSizeUnlimited
  private static let lruGCInitialDelayNanos: UInt64 = 60_000_000_000
  private static let lruGCRegularDelayNanos: UInt64 = 300_000_000_000
  private static let indexBackfillInitialDelayNanos: UInt64 = 15_000_000_000
  private static let indexBackfillRegularDelayNanos: UInt64 = 60_000_000_000

  private let workerExecutor: FirestoreWorkerExecutor

  public nonisolated var unownedExecutor: UnownedSerialExecutor {
    workerExecutor.asUnownedSerialExecutor()
  }

  public let databaseID: DatabaseID
  public let cacheSizeBytes: Int64
  let serializer: FirestoreSerializer
  var localStore: LocalStore
  let transport: any FirestoreTransport
  let clock: any FirestoreClock
  let random: any FirestoreRandomSource
  let authProvider: (any AuthTokenProvider)?
  let appCheckProvider: (any AppCheckTokenProvider)?
  let metadataProvider: (any FirebaseMetadataProvider)?
  let writeObserver: (any WriteAcknowledgementObserver)?
  public let maxConcurrentLimboResolutions: Int

  // SyncEngine & RemoteStore state
  var networkEnabled: Bool = true
  public var isNetworkEnabled: Bool { networkEnabled }
  let onlineStateTracker = OnlineStateTracker()
  var isTerminated: Bool = false
  var userGeneration: Int = 0

  var nextListenerToken: Int32 = 1
  var nextLimboTargetID: Int32 = 1 // Odd target IDs (1, 3, 5, ...) mirroring TargetIdGenerator

  // Separate Target tracking (targetID -> TargetData) from Query View tracking (Query ->
  // ActiveQueryView) so mirror queries (e.g. limitToFirst & limitToLast with same Target) share
  // one TargetID without string canonicalID collisions.
  var activeTargetDataByID: [Int32: TargetData] = [:]
  var sentWatchTargets: [Int32: Data] = [:]
  var sentWatchTargetReadTimes: [Int32: SnapshotVersion] = [:]
  var targetIDByTarget: [Target: Int32] = [:]
  var queryViewsByQuery: [Query: ActiveQueryView] = [:]
  var queriesByTargetID: [Int32: Set<Query>] = [:]
  var queryByListenerToken: [Int32: Query] = [:]

  // Compatibility view for audit helpers reading active listener counts by token.
  var queryCanonicalByListenerToken: [Int32: String] {
    queryByListenerToken.mapValues(\.canonicalID)
  }

  // Limbo reference tracking (mirrors SyncEngine::limbo_document_refs_)
  var limboRefCountByKey: [DocumentKey: Set<Int32>] = [:]
  var limboTargetsByKey: [DocumentKey: Int32] = [:]
  var limboResolutionsByTarget: [Int32: LimboResolution] = [:]
  var enqueuedLimboDocs: [DocumentKey] = []

  var snapshotsInSyncListeners: [Int32: @Sendable () -> Void] = [:]
  var pendingWritesWaiters: [Int32: [PendingWritesWaiter]] = [:]
  var sessionWriteBatchIDs: [User: Set<Int32>] = [:]
  var inFlightBatchIDs: [Int32] = []

  // One-shot read waiters (100% actor-isolated, zero `@unchecked Sendable`)
  var oneShotReads: [Int32: OneShotRead] = [:]
  var oneShotPendingMeta: [Int32: OneShotPendingMeta] = [:]
  var oneShotPendingCallbacks: [Int32: @Sendable (Result<ViewSnapshot, any Error>) -> Void] = [:]
  var earlyOneShotResults: [Int32: Result<ViewSnapshot, any Error>] = [:]

  // Background maintenance tasks & termination state
  private var lruGCTask: Task<Void, Never>?
  private var indexBackfillTask: Task<Void, Never>?
  private var terminationTask: Task<Void, Never>?
  private var hasTerminated = false
  var skipTransactionRetryDelays = false

  // Streams
  var watchStream: (any TransportBidiStream)?
  var watchReaderTask: Task<Void, Never>?
  var watchReconnectTask: Task<Void, Never>?
  var watchBackoff = ExponentialBackoff()
  var watchAggregator = WatchChangeAggregator()
  var watchStreamRequestCount: Int = 0

  var writeStream: (any TransportBidiStream)?
  var writeReaderTask: Task<Void, Never>?
  var writeReconnectTask: Task<Void, Never>?
  var writeBackoff = ExponentialBackoff()
  var writeStreamHandshakeComplete: Bool = false
  var writeStreamRequestCount: Int = 0

  public init(databaseID: DatabaseID,
              persistenceMode: PersistenceMode,
              initialUser: User = .unauthenticated,
              transport: any FirestoreTransport,
              clock: any FirestoreClock = SystemFirestoreClock(),
              random: any FirestoreRandomSource = SystemFirestoreRandomSource(),
              authProvider: (any AuthTokenProvider)? = nil,
              appCheckProvider: (any AppCheckTokenProvider)? = nil,
              metadataProvider: (any FirebaseMetadataProvider)? = nil,
              writeObserver: (any WriteAcknowledgementObserver)? = nil,
              maxConcurrentLimboResolutions: Int = 100,
              queueLabel: String = "com.google.firebase.firestore.engine",
              cacheSizeBytes: Int64 = FirestoreClient.defaultCacheSizeBytes) throws {
    workerExecutor = FirestoreWorkerExecutor(label: queueLabel)
    self.databaseID = databaseID
    self.cacheSizeBytes = cacheSizeBytes
    serializer = FirestoreSerializer(databaseID: databaseID)
    self.transport = transport
    self.clock = clock
    self.random = random
    self.authProvider = authProvider
    self.appCheckProvider = appCheckProvider
    self.metadataProvider = metadataProvider
    self.writeObserver = writeObserver
    self.maxConcurrentLimboResolutions = maxConcurrentLimboResolutions
    switch persistenceMode {
    case let .sqlite(url):
      let sqlite = try SQLitePersistence(fileURL: url)
      localStore = LocalStore(
        persistence: sqlite,
        initialUser: initialUser,
        databaseID: databaseID,
        cacheSizeBytes: cacheSizeBytes
      )
    case let .memory(eagerGC):
      localStore = LocalStore(
        memoryEagerGC: eagerGC,
        initialUser: initialUser,
        cacheSizeBytes: cacheSizeBytes
      )
    }
  }

  deinit {
    lruGCTask?.cancel()
    indexBackfillTask?.cancel()
    watchReaderTask?.cancel()
    watchReconnectTask?.cancel()
    writeReaderTask?.cancel()
    writeReconnectTask?.cancel()
  }

  private var isLruGCEnabled: Bool {
    if case .memory(eagerGC: true) = localStore.persistenceMode {
      return false
    }
    return cacheSizeBytes >= 0 && localStore.lruParams.isEnabled
  }

  /// Collects all document keys pinned in memory by active views (including cache-only views)
  /// and active or enqueued limbo document resolutions so LRU GC never evicts them.
  private func activePinnedDocumentKeys() -> Set<DocumentKey> {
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

  /// Starts network write-pipeline draining for persisted mutations and schedules periodic
  /// LRU garbage collection and index backfilling (mirrors `FirestoreClient::Initialize`).
  public func start() async throws {
    guard !isTerminated else { return }
    scheduleBackgroundMaintenanceIfNeeded()
    if networkEnabled {
      if transport.supportsAutoReconnect {
        await fillWritePipelineInBackground()
      } else {
        try await fillWritePipeline()
      }
    }
  }

  private func scheduleBackgroundMaintenanceIfNeeded() {
    guard transport.supportsAutoReconnect, !isTerminated else { return }
    if isLruGCEnabled, lruGCTask == nil {
      let clock = self.clock
      lruGCTask = Task { [weak self] in
        var delay = Self.lruGCInitialDelayNanos
        while !Task.isCancelled {
          do {
            try await clock.sleep(nanoseconds: delay)
          } catch {
            return
          }
          guard !Task.isCancelled, let self else { return }
          let keepGoing = await self.runScheduledLruGCCycle()
          if !keepGoing { return }
          delay = Self.lruGCRegularDelayNanos
        }
      }
    }
    if localStore.persistence != nil, indexBackfillTask == nil {
      let clock = self.clock
      indexBackfillTask = Task { [weak self] in
        var delay = Self.indexBackfillInitialDelayNanos
        while !Task.isCancelled {
          do {
            try await clock.sleep(nanoseconds: delay)
          } catch {
            return
          }
          guard !Task.isCancelled, let self else { return }
          let keepGoing = await self.runScheduledIndexBackfillCycle()
          if !keepGoing { return }
          delay = Self.indexBackfillRegularDelayNanos
        }
      }
    }
  }

  private func runScheduledLruGCCycle() -> Bool {
    guard !isTerminated else { return false }
    if isLruGCEnabled {
      let active = Set(activeTargetDataByID.keys)
      let pinned = activePinnedDocumentKeys()
      _ = try? localStore.triggerScheduledLruGC(
        activeTargets: active,
        pinnedDocumentKeys: pinned
      )
    }
    return true
  }

  private func runScheduledIndexBackfillCycle() -> Bool {
    guard !isTerminated else { return false }
    _ = try? backfillIndexes()
    return true
  }

  public func installSQLTrace(_ callback: (@Sendable (String) -> Void)?) {
    localStore.persistence?.installSQLTrace(callback)
  }

  public func applyRemoteDocuments(_ documents: [MutableDocument],
                                   snapshotVersion: SnapshotVersion) throws {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    _ = try localStore.applyRemoteDocuments(documents, snapshotVersion: snapshotVersion)
  }

  @discardableResult
  public func writeLocally(_ mutations: [Mutation], writeTime: Timestamp) throws -> Int32 {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    return try localStore.writeLocally(mutations, writeTime: writeTime)
  }

  public func acknowledgeBatch(batchID: Int32,
                               commitVersion: SnapshotVersion,
                               mutationResults: [MutationResult] = []) throws {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    try localStore.acknowledgeBatch(
      batchID: batchID, commitVersion: commitVersion, mutationResults: mutationResults
    )
  }

  public func rejectBatch(batchID: Int32) throws {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    try localStore.rejectBatch(batchID: batchID)
  }

  func activeTargetData(for target: Target) -> TargetData? {
    targetIDByTarget[target].flatMap { activeTargetDataByID[$0] }
  }

  public func executeQuery(_ query: Query) throws -> [MutableDocument] {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    let activeTD = activeTargetData(for: query.toTarget())
    return try localStore.executeQuery(query, usePreviousResults: true, activeTargetData: activeTD)
  }

  public func queryCanonicalID(_ query: Query) throws -> String {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    return try localStore.queryCanonicalID(query)
  }

  public func addCompositeIndex(_ index: FieldIndex) throws {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    try localStore.addCompositeIndex(index)
  }

  public func configureCompositeIndexes(_ indexes: [FieldIndex]) throws {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    try localStore.configureCompositeIndexes(indexes)
  }

  public func deleteAllCompositeIndexes() throws {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    try localStore.deleteAllCompositeIndexes()
  }

  public func setIndexAutoCreationEnabled(_ enabled: Bool) throws {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    localStore.setIndexAutoCreationEnabled(enabled)
  }

  public func setSkipTransactionRetryDelays(_ skip: Bool) {
    skipTransactionRetryDelays = skip
  }

  public func backfillIndexes() throws -> Int {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    return try localStore.backfillIndexes()
  }

  public func triggerLruGC(targetByteSize: Int64) throws -> Int {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    let active = Set(activeTargetDataByID.keys)
    let pinned = activePinnedDocumentKeys()
    return try localStore.triggerLruGC(
      targetByteSize: targetByteSize,
      activeTargets: active,
      pinnedDocumentKeys: pinned
    )
  }

  public func diagnostics() -> SyncEngineDiagnostics {
    SyncEngineDiagnostics(
      activeTargets: sentWatchTargets,
      activeTargetReadTimes: sentWatchTargetReadTimes,
      activeLimboDocs: Set(limboTargetsByKey.keys),
      enqueuedLimboDocs: Set(enqueuedLimboDocs),
      numOutstandingWrites: inFlightBatchIDs.count,
      watchStreamRequestCount: watchStreamRequestCount,
      writeStreamRequestCount: writeStreamRequestCount
    )
  }

  public func terminate() async {
    if hasTerminated { return }
    if let existing = terminationTask {
      await existing.value
      return
    }
    isTerminated = true
    let task = Task {
      await self.performTermination()
    }
    terminationTask = task
    await task.value
  }

  private func performTermination() async {
    userGeneration += 1
    lruGCTask?.cancel()
    lruGCTask = nil
    indexBackfillTask?.cancel()
    indexBackfillTask = nil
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
    await closeStreams(countWriteStop: false)
    activeTargetDataByID.removeAll(keepingCapacity: false)
    sentWatchTargets.removeAll(keepingCapacity: false)
    sentWatchTargetReadTimes.removeAll(keepingCapacity: false)
    targetIDByTarget.removeAll(keepingCapacity: false)
    queryViewsByQuery.removeAll(keepingCapacity: false)
    queriesByTargetID.removeAll(keepingCapacity: false)
    queryByListenerToken.removeAll(keepingCapacity: false)
    limboRefCountByKey.removeAll(keepingCapacity: false)
    limboTargetsByKey.removeAll(keepingCapacity: false)
    limboResolutionsByTarget.removeAll(keepingCapacity: false)
    enqueuedLimboDocs.removeAll(keepingCapacity: false)
    snapshotsInSyncListeners.removeAll(keepingCapacity: false)
    let lateWaiters = pendingWritesWaiters
    pendingWritesWaiters.removeAll(keepingCapacity: false)
    for waiters in lateWaiters.values {
      for w in waiters {
        w.onComplete(.failure(terminatedErr))
      }
    }
    sessionWriteBatchIDs.removeAll(keepingCapacity: false)
    inFlightBatchIDs.removeAll(keepingCapacity: false)
    watchAggregator.reset()
    localStore.close()
    await transport.shutdown()
    hasTerminated = true
    terminationTask = nil
  }
}
