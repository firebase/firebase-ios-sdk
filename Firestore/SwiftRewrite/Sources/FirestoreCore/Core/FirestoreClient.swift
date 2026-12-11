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

import Dispatch
import FirestoreTransport
import Foundation

public enum EngineError: Error, Sendable, Equatable {
  case unimplemented(String)
  case invalidArgument(String)
  case failedPrecondition(String)
  case aborted(String)
}

public enum PersistenceMode: Sendable, Equatable {
  case memory(eagerGC: Bool)
  case sqlite(fileURL: URL)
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

/// Single serial-executor actor owning all mutable `LocalStore`, `RemoteStore`, `SyncEngine`,
/// and `EventManager` state.
public actor FirestoreClient {
  static let listenRPCPath = Datastore.listenRPCPath
  static let writeRPCPath = Datastore.writeRPCPath
  static let commitRPCPath = Datastore.commitRPCPath
  static let batchGetRPCPath = Datastore.batchGetRPCPath
  static let runAggregationQueryRPCPath = Datastore.runAggregationQueryRPCPath
  static let executePipelineRPCPath = Datastore.executePipelineRPCPath
  static let maxPendingWrites = 10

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
  let serializer: RemoteSerializer
  var localStore: LocalStore
  let datastore: Datastore
  let transactionRunner: TransactionRunner
  let eventManager = EventManager()
  let remoteStore = RemoteStore()
  let syncEngine = SyncEngine()
  let transport: any FirestoreTransport
  let clock: any FirestoreClock
  let random: any FirestoreRandomSource
  let authProvider: (any AuthTokenProvider)?
  let appCheckProvider: (any AppCheckTokenProvider)?
  let metadataProvider: (any FirebaseMetadataProvider)?
  let writeObserver: (any WriteAcknowledgementObserver)?
  public let maxConcurrentLimboResolutions: Int

  public var isNetworkEnabled: Bool { remoteStore.networkEnabled }
  var isTerminated: Bool = false
  var userGeneration: Int = 0

  var queryCanonicalByListenerToken: [Int32: String] {
    eventManager.queryByListenerToken.mapValues(\.canonicalID)
  }

  // Background maintenance tasks & termination state
  private var lruGCTask: Task<Void, Never>?
  private var indexBackfillTask: Task<Void, Never>?
  private var terminationTask: Task<Void, Never>?
  private var hasTerminated = false
  var skipTransactionRetryDelays = false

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
    let ser = RemoteSerializer(databaseID: databaseID)
    serializer = ser
    self.transport = transport
    self.clock = clock
    self.random = random
    self.authProvider = authProvider
    self.appCheckProvider = appCheckProvider
    self.metadataProvider = metadataProvider
    self.writeObserver = writeObserver
    self.maxConcurrentLimboResolutions = maxConcurrentLimboResolutions
    let ds = Datastore(
      databaseID: databaseID,
      serializer: ser,
      transport: transport,
      authProvider: authProvider,
      appCheckProvider: appCheckProvider,
      metadataProvider: metadataProvider
    )
    datastore = ds
    transactionRunner = TransactionRunner(datastore: ds, clock: clock, random: random)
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
  }

  private var isLruGCEnabled: Bool {
    localStore.hasLruGarbageCollector && cacheSizeBytes >= 0 && localStore.lruParams.isEnabled
  }

  private func activePinnedDocumentKeys() -> Set<DocumentKey> {
    syncEngine.activePinnedDocumentKeys()
  }

  /// Starts network write-pipeline draining for persisted mutations and schedules periodic
  /// LRU garbage collection and index backfilling.
  public func start() async throws {
    guard !isTerminated else { return }
    scheduleBackgroundMaintenanceIfNeeded()
    if remoteStore.networkEnabled {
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
    if localStore.hasSQLitePersistence, indexBackfillTask == nil {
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

  func runScheduledLruGCCycle() -> Bool {
    guard !isTerminated else { return false }
    if isLruGCEnabled {
      let active = Set(syncEngine.activeTargetDataByID.keys)
      let pinned = activePinnedDocumentKeys()
      _ = try? localStore.triggerScheduledLruGC(
        activeTargets: active,
        pinnedDocumentKeys: pinned
      )
    }
    return true
  }

  func runScheduledIndexBackfillCycle() -> Bool {
    guard !isTerminated else { return false }
    _ = try? backfillIndexes()
    return true
  }

  public func installSQLTrace(_ callback: (@Sendable (String) -> Void)?) {
    localStore.installSQLTrace(callback)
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
    syncEngine.activeTargetData(for: target)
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
    let active = Set(syncEngine.activeTargetDataByID.keys)
    let pinned = activePinnedDocumentKeys()
    return try localStore.triggerLruGC(
      targetByteSize: targetByteSize,
      activeTargets: active,
      pinnedDocumentKeys: pinned
    )
  }

  public func diagnostics() -> SyncEngineDiagnostics {
    SyncEngineDiagnostics(
      activeTargets: remoteStore.watchStream.sentTargets,
      activeTargetReadTimes: remoteStore.watchStream.sentTargetReadTimes,
      activeLimboDocs: Set(syncEngine.limboTargetsByKey.keys),
      enqueuedLimboDocs: Set(syncEngine.enqueuedLimboDocs),
      numOutstandingWrites: remoteStore.writeStream.inFlightBatchIDs.count,
      watchStreamRequestCount: remoteStore.watchStream.requestCount,
      writeStreamRequestCount: remoteStore.writeStream.requestCount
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
    syncEngine.failWaitersOnTermination()
    await closeStreams(countWriteStop: false)
    syncEngine.clearOnTermination()
    eventManager.clearAll()
    remoteStore.clearOnTermination()
    localStore.close()
    await transport.shutdown()
    hasTerminated = true
    terminationTask = nil
  }

  // MARK: - RPC & Transaction Facade (delegated to Datastore & TransactionRunner)

  public typealias TransactionUpdateBlock<T: Sendable> =
    @Sendable (TransactionContext) async throws -> T

  func fetchMetadataForRPC() async throws -> GRPCMetadata {
    for _ in 0 ..< 3 {
      guard !isTerminated else {
        throw EngineError.failedPrecondition("The client has already been terminated.")
      }
      let gen = userGeneration
      if let md = try await fetchCurrentMetadata(expectedGeneration: gen) {
        guard !isTerminated else {
          throw EngineError.failedPrecondition("The client has already been terminated.")
        }
        return md
      }
      guard !isTerminated else {
        throw EngineError.failedPrecondition("The client has already been terminated.")
      }
    }
    throw GRPCStatus(code: .cancelled, message: "Credentials changed before RPC started.")
  }

  public func runAggregationQuery(_ query: Query,
                                  aggregates: [AggregateField]) async throws
    -> AggregateQuerySnapshot {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    guard remoteStore.networkEnabled else {
      throw GRPCStatus(
        code: .unavailable,
        message: "Failed to get aggregate result because the client is offline."
      )
    }
    let md = try await fetchMetadataForRPC()
    try Task.checkCancellation()
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    guard remoteStore.networkEnabled else {
      throw GRPCStatus(
        code: .unavailable,
        message: "Failed to get aggregate result because the client is offline."
      )
    }
    return try await datastore.runAggregationQuery(query, aggregates: aggregates, metadata: md)
  }

  /// Executes an Enterprise Firestore Pipeline via server-streaming
  /// `/google.firestore.v1.Firestore/ExecutePipeline`.
  public func executePipeline(_ pipeline: StructuredPipeline,
                              options: ExecutePipelineOptions = .init()) async throws
    -> PipelineExecutionResult {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    guard remoteStore.networkEnabled else {
      throw GRPCStatus(code: .unavailable, message: "Failed to get result from server.")
    }
    let md = try await fetchMetadataForRPC()
    try Task.checkCancellation()
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    guard remoteStore.networkEnabled else {
      throw GRPCStatus(code: .unavailable, message: "Failed to get result from server.")
    }
    return try await datastore.executePipeline(pipeline, options: options, metadata: md)
  }

  func runRawServerStreamPipeline(path: String,
                                  requestBytes: Data) async throws -> PipelineExecutionResult {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    guard remoteStore.networkEnabled else {
      throw GRPCStatus(code: .unavailable, message: "Failed to get result from server.")
    }
    let md = try await fetchMetadataForRPC()
    try Task.checkCancellation()
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    guard remoteStore.networkEnabled else {
      throw GRPCStatus(code: .unavailable, message: "Failed to get result from server.")
    }
    return try await datastore.executeRawPipeline(
      path: path,
      requestBytes: requestBytes,
      metadata: md
    )
  }

  private func sleepForTransactionRetry(nanoseconds: UInt64) async throws {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    let (sleepID, sleepTask) = remoteStore.registerTransactionRetrySleep(
      nanoseconds: nanoseconds,
      clock: clock
    )
    defer {
      remoteStore.finishTransactionRetrySleep(id: sleepID)
    }
    do {
      try await withTaskCancellationHandler {
        try await sleepTask.value
      } onCancel: {
        sleepTask.cancel()
      }
    } catch is CancellationError {
      if isTerminated {
        throw EngineError.failedPrecondition("The client has already been terminated.")
      }
      throw CancellationError()
    }
  }

  public func runTransaction<T: Sendable>(maxAttempts: Int = 5,
                                          _ update: @escaping TransactionUpdateBlock<T>)
    async throws -> T {
    try await transactionRunner.run(
      maxAttempts: maxAttempts,
      skipRetryDelays: skipTransactionRetryDelays,
      isTerminated: { [weak self] in
        guard let self else { return true }
        return await self.isTerminated
      },
      fetchMetadata: { [weak self] in
        guard let self else {
          throw EngineError.failedPrecondition("The client has already been terminated.")
        }
        return try await self.fetchMetadataForRPC()
      },
      sleepForRetry: { [weak self] nanos in
        guard let self else {
          throw EngineError.failedPrecondition("The client has already been terminated.")
        }
        try await self.sleepForTransactionRetry(nanoseconds: nanos)
      },
      update
    )
  }
}
