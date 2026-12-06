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

  public init(
    activeTargets: [Int32: Data] = [:],
    activeTargetReadTimes: [Int32: SnapshotVersion] = [:],
    activeLimboDocs: Set<DocumentKey> = [],
    enqueuedLimboDocs: Set<DocumentKey> = [],
    numOutstandingWrites: Int = 0,
    watchStreamRequestCount: Int = 0,
    writeStreamRequestCount: Int = 0
  ) {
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
/// and `EventManager` state. Enforces Swift 6 compile-time isolation with zero `@unchecked Sendable`.
public actor FirestoreClient {
  static let listenRPCPath = "/google.firestore.v1.Firestore/Listen"
  static let writeRPCPath = "/google.firestore.v1.Firestore/Write"
  static let commitRPCPath = "/google.firestore.v1.Firestore/Commit"
  static let batchGetRPCPath = "/google.firestore.v1.Firestore/BatchGetDocuments"
  static let runAggregationQueryRPCPath = "/google.firestore.v1.Firestore/RunAggregationQuery"
  static let maxPendingWrites = 10

  struct OneShotRead {
    let source: GetSource
    let token: Int32
    let onComplete: @Sendable (Result<ViewSnapshot, any Error>) -> Void
  }

  private let queueLabel: String
  private let workerExecutor: FirestoreWorkerExecutor

  public nonisolated var unownedExecutor: UnownedSerialExecutor {
    workerExecutor.asUnownedSerialExecutor()
  }

  public let databaseID: DatabaseID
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
  var nextLimboTargetID: Int32 = 1  // Odd target IDs (1, 3, 5, ...) mirroring TargetIdGenerator

  // Separate Target tracking (targetID -> TargetData) from Query View tracking (queryCanonicalID -> ActiveQueryView)
  // so mirror queries (e.g. limitToFirst & limitToLast with same Target) share one TargetID.
  var activeTargetDataByID: [Int32: TargetData] = [:]
  var sentWatchTargets: [Int32: Data] = [:]
  var sentWatchTargetReadTimes: [Int32: SnapshotVersion] = [:]
  var targetIDByTargetCanonical: [String: Int32] = [:]
  var queryViewsByCanonical: [String: ActiveQueryView] = [:]
  var queryCanonicalsByTargetID: [Int32: Set<String>] = [:]
  var queryCanonicalByListenerToken: [Int32: String] = [:]

  // Limbo reference tracking (mirrors SyncEngine::limbo_document_refs_)
  var limboRefCountByKey: [DocumentKey: Set<Int32>] = [:]
  var limboTargetsByKey: [DocumentKey: Int32] = [:]
  var limboResolutionsByTarget: [Int32: LimboResolution] = [:]
  var enqueuedLimboDocs: [DocumentKey] = []

  var snapshotsInSyncListeners: [Int32: @Sendable () -> Void] = [:]
  var pendingWritesWaiters: [Int32: [@Sendable (GRPCStatus?) -> Void]] = [:]
  var writeCompletions: [Int32: @Sendable (GRPCStatus?) -> Void] = [:]
  var sessionWriteBatchIDs: [User: Set<Int32>] = [:]
  var inFlightBatchIDs: [Int32] = []

  // One-shot read & write waiters (100% actor-isolated, zero `@unchecked Sendable`)
  var oneShotReads: [Int32: OneShotRead] = [:]
  var oneShotPendingMeta: [Int32: (source: GetSource, token: Int32?)] = [:]
  var earlyOneShotResults: [Int32: Result<ViewSnapshot, any Error>] = [:]
  var writeWaiters: [Int32: CheckedContinuation<Void, any Error>] = [:]
  var earlyWriteResults: [Int32: GRPCStatus?] = [:]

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

  public init(
    databaseID: DatabaseID,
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
    queueLabel: String = "com.google.firebase.firestore.engine"
  ) throws {
    self.queueLabel = queueLabel
    self.workerExecutor = FirestoreWorkerExecutor(label: queueLabel)
    self.databaseID = databaseID
    self.serializer = FirestoreSerializer(databaseID: databaseID)
    self.transport = transport
    self.clock = clock
    self.random = random
    self.authProvider = authProvider
    self.appCheckProvider = appCheckProvider
    self.metadataProvider = metadataProvider
    self.writeObserver = writeObserver
    self.maxConcurrentLimboResolutions = maxConcurrentLimboResolutions
    switch persistenceMode {
    case .sqlite(let url):
      let sqlite = try SQLitePersistence(fileURL: url)
      self.localStore = LocalStore(persistence: sqlite, initialUser: initialUser, databaseID: databaseID)
    case .memory(let eagerGC):
      self.localStore = LocalStore(memoryEagerGC: eagerGC, initialUser: initialUser)
    }
  }

  /// Starts network write-pipeline draining for persisted mutations (mirrors `RemoteStore::Start`).
  public func start() async throws {
    guard !isTerminated else { return }
    if networkEnabled {
      try await fillWritePipeline()
    }
  }

  public func installSQLTrace(_ callback: (@Sendable (String) -> Void)?) {
    localStore.persistence?.installSQLTrace(callback)
  }

  public func applyRemoteDocuments(
    _ documents: [MutableDocument],
    snapshotVersion: SnapshotVersion
  ) throws {
    _ = try localStore.applyRemoteDocuments(documents, snapshotVersion: snapshotVersion)
  }

  @discardableResult
  public func writeLocally(_ mutations: [Mutation], writeTime: Timestamp) throws -> Int32 {
    try localStore.writeLocally(mutations, writeTime: writeTime)
  }

  public func acknowledgeBatch(
    batchID: Int32,
    commitVersion: SnapshotVersion,
    mutationResults: [MutationResult] = []
  ) throws {
    try localStore.acknowledgeBatch(
      batchID: batchID, commitVersion: commitVersion, mutationResults: mutationResults
    )
  }

  public func rejectBatch(batchID: Int32) throws {
    try localStore.rejectBatch(batchID: batchID)
  }

  public func executeQuery(_ query: Query) throws -> [MutableDocument] {
    try localStore.executeQuery(query)
  }

  public func queryCanonicalID(_ query: Query) throws -> String {
    try localStore.queryCanonicalID(query)
  }

  public func addCompositeIndex(_ index: FieldIndex) throws {
    try localStore.addCompositeIndex(index)
  }

  public func backfillIndexes() throws -> Int {
    try localStore.backfillIndexes()
  }

  public func triggerLruGC(targetByteSize: Int64) throws -> Int {
    let active = Set(activeTargetDataByID.keys)
    return try localStore.triggerLruGC(targetByteSize: targetByteSize, activeTargets: active)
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
    isTerminated = true
    userGeneration += 1
    let reads = oneShotReads
    oneShotReads.removeAll()
    oneShotPendingMeta.removeAll()
    earlyOneShotResults.removeAll()
    for (_, entry) in reads {
      entry.onComplete(.failure(EngineError.failedPrecondition("Engine terminated")))
    }
    let writes = writeWaiters
    writeWaiters.removeAll()
    earlyWriteResults.removeAll()
    for (_, cont) in writes {
      cont.resume(throwing: EngineError.failedPrecondition("Engine terminated"))
    }
    await closeStreams(countWriteStop: false)
    activeTargetDataByID.removeAll(keepingCapacity: false)
    sentWatchTargets.removeAll(keepingCapacity: false)
    sentWatchTargetReadTimes.removeAll(keepingCapacity: false)
    targetIDByTargetCanonical.removeAll(keepingCapacity: false)
    queryViewsByCanonical.removeAll(keepingCapacity: false)
    queryCanonicalsByTargetID.removeAll(keepingCapacity: false)
    queryCanonicalByListenerToken.removeAll(keepingCapacity: false)
    limboRefCountByKey.removeAll(keepingCapacity: false)
    limboTargetsByKey.removeAll(keepingCapacity: false)
    limboResolutionsByTarget.removeAll(keepingCapacity: false)
    enqueuedLimboDocs.removeAll(keepingCapacity: false)
    snapshotsInSyncListeners.removeAll(keepingCapacity: false)
    let pendingWaiters = pendingWritesWaiters
    pendingWritesWaiters.removeAll(keepingCapacity: false)
    for waiters in pendingWaiters.values {
      for w in waiters {
        w(GRPCStatus(code: .failedPrecondition, message: "The client has already been terminated."))
      }
    }
    writeCompletions.removeAll(keepingCapacity: false)
    sessionWriteBatchIDs.removeAll(keepingCapacity: false)
    inFlightBatchIDs.removeAll(keepingCapacity: false)
    watchAggregator.reset()
    localStore.close()
    await transport.shutdown()
  }
}
