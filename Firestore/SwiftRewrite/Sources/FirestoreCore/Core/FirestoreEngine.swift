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

public struct FieldIndexSegment: Sendable, Equatable, Hashable {
  public enum Kind: String, Sendable, Equatable, Hashable {
    case ascending
    case descending
    case contains
  }
  public let fieldPath: FieldPath
  public let kind: Kind

  public init(fieldPath: FieldPath, kind: Kind) {
    self.fieldPath = fieldPath
    self.kind = kind
  }
}

public struct FieldIndex: Sendable, Equatable, Hashable {
  public let indexID: Int32
  public let collectionGroup: String
  public let segments: [FieldIndexSegment]

  public init(indexID: Int32 = -1, collectionGroup: String, segments: [FieldIndexSegment]) {
    self.indexID = indexID
    self.collectionGroup = collectionGroup
    self.segments = segments
  }
}

public struct ViewSnapshot: Sendable, Equatable {
  public let query: Query
  public let documents: [MutableDocument]
  public let documentChanges: [DocumentChange]
  public let isFromCache: Bool
  public let hasPendingWrites: Bool
  public let syncStateChanged: Bool
  public let hasCachedResults: Bool
  public let mutatedKeys: Set<DocumentKey>

  public init(
    query: Query,
    documents: [MutableDocument],
    documentChanges: [DocumentChange] = [],
    isFromCache: Bool,
    hasPendingWrites: Bool,
    syncStateChanged: Bool,
    hasCachedResults: Bool = false,
    mutatedKeys: Set<DocumentKey> = []
  ) {
    self.query = query
    self.documents = documents
    self.documentChanges = documentChanges
    self.isFromCache = isFromCache
    self.hasPendingWrites = hasPendingWrites
    self.syncStateChanged = syncStateChanged
    self.hasCachedResults = hasCachedResults
    self.mutatedKeys = mutatedKeys
  }
}

/// Core local store facade (owned inside `FirestoreEngine`'s serial `WorkerQueue` actor),
/// mirroring `local/local_store.cc` and Android `LocalStore.java`.
public final class LocalStore {
  public let persistence: SQLitePersistence?
  public let persistenceMode: PersistenceMode
  public private(set) var currentUser: User

  let backend: any PersistenceBackend
  let queryEngine: QueryEngine
  private(set) var mutationQueue: any MutationQueue
  private(set) var overlayCache: any DocumentOverlayCache
  private(set) var localDocuments: LocalDocumentsView

  public init(
    persistence: SQLitePersistence,
    initialUser: User,
    databaseID: DatabaseID = DatabaseID(projectID: "test-project", databaseID: "(default)")
  ) {
    self.persistence = persistence
    self.persistenceMode = persistence.fileURL.map { .sqlite(fileURL: $0) } ?? .memory(eagerGC: false)
    self.currentUser = initialUser
    let serializer = FirestoreSerializer(databaseID: databaseID)
    let sqliteBackend = SQLitePersistenceBackend(sqlite: persistence, serializer: serializer)
    self.backend = sqliteBackend
    self.queryEngine = QueryEngine(backend: sqliteBackend)
    let mq = sqliteBackend.mutationQueue(for: initialUser)
    let ov = sqliteBackend.overlayCache(for: initialUser)
    self.mutationQueue = mq
    self.overlayCache = ov
    self.localDocuments = LocalDocumentsView(
      remoteDocumentCache: sqliteBackend.remoteDocumentCache,
      mutationQueue: mq,
      overlayCache: ov
    )
  }

  public init(memoryEagerGC: Bool, initialUser: User) {
    self.persistence = nil
    self.persistenceMode = .memory(eagerGC: memoryEagerGC)
    self.currentUser = initialUser
    let memBackend = MemoryPersistence(eagerGC: memoryEagerGC)
    self.backend = memBackend
    self.queryEngine = QueryEngine(backend: memBackend)
    let mq = memBackend.mutationQueue(for: initialUser)
    let ov = memBackend.overlayCache(for: initialUser)
    self.mutationQueue = mq
    self.overlayCache = ov
    self.localDocuments = LocalDocumentsView(
      remoteDocumentCache: memBackend.remoteDocumentCache,
      mutationQueue: mq,
      overlayCache: ov
    )
  }

  /// Applies remote document updates with `local_store.cc:726-781` (`PopulateDocumentChanges`)
  /// version-monotonicity guards, returning the resulting local view for all touched keys.
  @discardableResult
  public func applyRemoteDocuments(
    _ documents: [MutableDocument],
    snapshotVersion: SnapshotVersion
  ) throws -> [DocumentKey: MutableDocument] {
    try backend.runTransaction("applyRemoteDocuments") {
      let keys = documents.map(\.key)
      let existingDocs = try backend.remoteDocumentCache.getAll(keys)
      var changedKeys: Set<DocumentKey> = []
      var existenceStateChanged: Set<DocumentKey> = []
      var syntheticRemoved: [DocumentKey: MutableDocument] = [:]

      for doc in documents {
        let existing = existingDocs[doc.key]
        let existingFound = existing?.isFoundDocument ?? false
        if doc.isFoundDocument != existingFound {
          existenceStateChanged.insert(doc.key)
        }
        if doc.state == .noDocument && doc.version == .zero {
          // Manufactured event (e.g., rejected limbo resolution or single-doc existence filter 0):
          // remove from remote document cache rather than storing version 0.
          try backend.remoteDocumentCache.removeAll([doc.key])
          changedKeys.insert(doc.key)
          syntheticRemoved[doc.key] = doc
        } else {
          let existingValid = (existing != nil && existing!.state != .invalid)
          let existingPending = existing.map { $0.hasLocalMutations || $0.hasCommittedMutations } ?? false
          if !existingValid
            || doc.version > existing!.version
            || (doc.version == existing!.version && existingPending)
          {
            let readTime = (snapshotVersion != .zero) ? snapshotVersion : doc.readTime
            try backend.remoteDocumentCache.add(doc, readTime: readTime)
            changedKeys.insert(doc.key)
          }
        }
      }

      if snapshotVersion != .zero, snapshotVersion > (try backend.targetCache.lastRemoteSnapshotVersion()) {
        try backend.targetCache.setLastRemoteSnapshotVersion(snapshotVersion)
      }

      let updated = try localDocuments.getLocalViewOfDocuments(
        changedKeys: changedKeys,
        existenceStateChanged: existenceStateChanged
      )
      try backend.updateIndexEntries(for: Array(updated.values), user: currentUser)
      var result = updated
      for (k, synth) in syntheticRemoved where result[k] == nil {
        result[k] = synth
      }
      return result
    }
  }

  @discardableResult
  public func writeLocally(_ mutations: [Mutation], writeTime: Timestamp) throws -> Int32 {
    try backend.runTransaction("writeLocally") {
      let keys = Set(mutations.map(\.key))
      let existingDocs = try localDocuments.getDocuments(Array(keys))
      var baseMutations: [Mutation] = []
      for m in mutations {
        if case .patch(let key, _, _, _, let transforms) = m, !transforms.isEmpty {
          var baseObj = ObjectValue()
          var baseMask: Set<FieldPath> = []
          for ft in transforms {
            if case .increment = ft.operation,
              let cur = existingDocs[key]?.data.value(for: ft.fieldPath)
            {
              switch cur {
              case .integer, .double:
                baseObj.set(cur, at: ft.fieldPath)
                baseMask.insert(ft.fieldPath)
              default:
                if cur.decimal128String != nil {
                  baseObj.set(cur, at: ft.fieldPath)
                  baseMask.insert(ft.fieldPath)
                } else {
                  baseObj.set(.integer(0), at: ft.fieldPath)
                  baseMask.insert(ft.fieldPath)
                }
              }
            }
          }
          if !baseMask.isEmpty {
            baseMutations.append(
              .patch(key: key, data: baseObj, mask: baseMask, precondition: .none, transforms: [])
            )
          }
        }
      }
      let batch = try mutationQueue.addMutationBatch(
        localWriteTime: writeTime,
        baseMutations: baseMutations,
        mutations: mutations
      )
      let updated = try localDocuments.recalculateAndSaveOverlays(for: keys)
      try backend.updateIndexEntries(for: Array(updated.values), user: currentUser)
      return batch.batchID
    }
  }

  public func acknowledgeBatch(
    batchID: Int32,
    commitVersion: SnapshotVersion,
    mutationResults: [MutationResult] = [],
    pinnedViewKeys: Set<DocumentKey> = []
  ) throws {
    try backend.runTransaction("acknowledgeBatch") {
      guard let batch = try mutationQueue.lookupMutationBatch(batchID) else {
        return
      }
      let keys = batch.keys
      let existingRemote = try backend.remoteDocumentCache.getAll(Array(keys))
      var docVersions: [DocumentKey: SnapshotVersion] = [:]
      var resolvedResults: [MutationResult] = []
      resolvedResults.reserveCapacity(batch.mutations.count)
      for (idx, m) in batch.mutations.enumerated() {
        let rawRes = idx < mutationResults.count ? mutationResults[idx] : MutationResult(version: .zero)
        // Mirrors mutation_batch_result.cc:47-55: use mutationResult.version when present;
        // only fall back to commitVersion when update_time is omitted (e.g. deletes).
        let ver = rawRes.version != .zero ? rawRes.version : commitVersion
        docVersions[m.key] = ver
        resolvedResults.append(MutationResult(version: ver, transformResults: rawRes.transformResults))
      }
      for key in keys {
        let existing = existingRemote[key]
        let existingValid = (existing != nil && existing!.state != .invalid)
        // Mirrors local_store.cc:282: only apply ack if remote doc version < ackVersion!
        let existingVer = existingValid ? existing!.version : .zero
        let ackVer = docVersions[key] ?? commitVersion
        if !existingValid || existingVer < ackVer {
          var doc = existingValid ? existing! : MutableDocument(key: key, state: .noDocument, version: .zero)
          batch.applyToRemoteDocument(&doc, results: resolvedResults)
          try backend.remoteDocumentCache.add(doc, readTime: commitVersion)
        }
      }
      try mutationQueue.acknowledgeBatch(batch, streamToken: try mutationQueue.lastStreamToken())
      try mutationQueue.removeMutationBatch(batch)
      try overlayCache.removeOverlays(forBatchID: batchID)
      let updated = try localDocuments.recalculateAndSaveOverlays(for: keys)
      try backend.updateIndexEntries(for: Array(updated.values), user: currentUser)
      if case .memory(let eagerGC) = persistenceMode, eagerGC {
        try collectEagerOrphans(candidates: keys.subtracting(pinnedViewKeys))
      }
    }
  }

  public func rejectBatch(batchID: Int32, pinnedViewKeys: Set<DocumentKey> = []) throws {
    try backend.runTransaction("rejectBatch") {
      guard let batch = try mutationQueue.lookupMutationBatch(batchID) else {
        return
      }
      let keys = batch.keys
      try mutationQueue.removeMutationBatch(batch)
      try overlayCache.removeOverlays(forBatchID: batchID)
      let updated = try localDocuments.recalculateAndSaveOverlays(for: keys)
      try backend.updateIndexEntries(for: Array(updated.values), user: currentUser)
      if case .memory(let eagerGC) = persistenceMode, eagerGC {
        try collectEagerOrphans(candidates: keys.subtracting(pinnedViewKeys))
      }
    }
  }

  func collectEagerOrphans(candidates: Set<DocumentKey>) throws {
    guard !candidates.isEmpty else { return }
    let pendingBatches = try mutationQueue.allMutationBatches()
    var pinned: Set<DocumentKey> = []
    for b in pendingBatches { pinned.formUnion(b.keys) }
    var toRemove: [DocumentKey] = []
    for k in candidates {
      if pinned.contains(k) { continue }
      if try backend.targetCache.containsKey(k) { continue }
      toRemove.append(k)
    }
    if !toRemove.isEmpty {
      try backend.remoteDocumentCache.removeAll(toRemove)
    }
  }

  public func handleUserChange(_ user: User) throws {
    self.currentUser = user
    let mq = backend.mutationQueue(for: user)
    let ov = backend.overlayCache(for: user)
    self.mutationQueue = mq
    self.overlayCache = ov
    self.localDocuments = LocalDocumentsView(
      remoteDocumentCache: backend.remoteDocumentCache,
      mutationQueue: mq,
      overlayCache: ov
    )
  }

  public func executeQuery(_ query: Query) throws -> [MutableDocument] {
    try queryEngine.getDocumentsMatchingQuery(query, localDocuments: localDocuments, user: currentUser)
  }

  public func queryCanonicalID(_ query: Query) throws -> String {
    query.canonicalID
  }

  public func addCompositeIndex(_ index: FieldIndex) throws {
    try backend.addFieldIndex(index)
  }

  public func backfillIndexes() throws -> Int {
    try backend.backfillIndexes(for: currentUser)
  }

  public func triggerLruGC(targetByteSize: Int64, activeTargets: Set<Int32> = []) throws -> Int {
    let pendingBatches = try mutationQueue.allMutationBatches()
    var pinned: Set<DocumentKey> = []
    for b in pendingBatches { pinned.formUnion(b.keys) }
    return try backend.triggerLruGC(
      targetByteSize: targetByteSize,
      activeTargets: activeTargets,
      pinnedKeys: pinned
    )
  }

  // MARK: - Bundle & NamedQuery Persistence (mirrors local_store.cc:595-680)

  public func hasNewerBundle(_ metadata: BundleMetadata) throws -> Bool {
    guard let existing = try backend.bundleCache.bundleMetadata(forBundleID: metadata.bundleID) else {
      return false
    }
    return existing.createTime >= metadata.createTime
  }

  public func saveBundle(_ metadata: BundleMetadata) throws {
    try backend.runTransaction("saveBundle") {
      try backend.bundleCache.saveBundleMetadata(metadata)
    }
  }

  @discardableResult
  public func applyBundledDocuments(
    _ documents: [MutableDocument],
    bundleID: String
  ) throws -> [DocumentKey: MutableDocument] {
    try backend.runTransaction("applyBundledDocuments") {
      // Allocate an umbrella target for the bundle (mirrors local_store.cc:624, NewUmbrellaTarget).
      let umbrellaTarget = Target(path: ResourcePath(["__bundle__", "docs", bundleID]))
      let umbrellaTD: TargetData
      if let existing = try backend.targetCache.targetData(for: umbrellaTarget) {
        umbrellaTD = existing
      } else {
        let tid = try backend.targetCache.allocateTargetID()
        let seq = try backend.targetCache.nextSequenceNumber()
        let created = TargetData(target: umbrellaTarget, targetID: tid, sequenceNumber: seq)
        try backend.targetCache.addTargetData(created)
        umbrellaTD = created
      }

      let keys = Set(documents.map(\.key))
      try backend.targetCache.removeMatchingKeys(forTargetID: umbrellaTD.targetID)
      try backend.targetCache.addMatchingKeys(keys, forTargetID: umbrellaTD.targetID)

      // Apply bundled documents with PopulateDocumentChanges version guards (preserving per-doc readTime).
      let existingDocs = try backend.remoteDocumentCache.getAll(Array(keys))
      var changedKeys: Set<DocumentKey> = []
      for doc in documents {
        let existing = existingDocs[doc.key]
        let existingValid = (existing != nil && existing!.state != .invalid)
        let existingPending = existing.map { $0.hasLocalMutations || $0.hasCommittedMutations } ?? false
        if !existingValid
          || doc.version > existing!.version
          || (doc.version == existing!.version && existingPending)
        {
          let rt = doc.readTime != .zero ? doc.readTime : doc.version
          try backend.remoteDocumentCache.add(doc, readTime: rt)
          changedKeys.insert(doc.key)
        }
      }
      let updated = try localDocuments.recalculateAndSaveOverlays(for: changedKeys)
      try backend.updateIndexEntries(for: Array(updated.values), user: currentUser)
      return updated
    }
  }

  public func saveNamedQuery(_ namedQuery: NamedQuery, matchingKeys: Set<DocumentKey>) throws {
    try backend.runTransaction("saveNamedQuery") {
      let target = namedQuery.bundledQuery.target
      let existing: TargetData
      if let cached = try backend.targetCache.targetData(for: target) {
        existing = cached
      } else {
        let tid = try backend.targetCache.allocateTargetID()
        let seq = try backend.targetCache.nextSequenceNumber()
        let created = TargetData(target: target, targetID: tid, sequenceNumber: seq)
        try backend.targetCache.addTargetData(created)
        existing = created
      }
      if namedQuery.readTime > existing.snapshotVersion {
        var updated = existing
        updated.resumeToken = Data()
        updated.snapshotVersion = namedQuery.readTime
        try backend.targetCache.updateTargetData(updated)
        try backend.targetCache.removeMatchingKeys(forTargetID: updated.targetID)
        try backend.targetCache.addMatchingKeys(matchingKeys, forTargetID: updated.targetID)
      }
      try backend.bundleCache.saveNamedQuery(namedQuery)
    }
  }

  public func namedQuery(named name: String) throws -> NamedQuery? {
    try backend.bundleCache.namedQuery(forName: name)
  }

  public func close() {
    backend.close()
  }
}

/// Snapshot of internal sync state exposed for locked spec-test assertions (`expectedState`).
public struct SyncEngineDiagnostics: Sendable, Equatable {
  public var activeTargets: [Int32: Data]
  public var activeTargetReadTimes: [Int32: SnapshotVersion]
  public var activeLimboDocs: Set<DocumentKey>
  public var enqueuedLimboDocs: Set<DocumentKey>
  public var numOutstandingWrites: Int
  public var watchStreamRequestCount: Int
  public var writeStreamRequestCount: Int
  public var acknowledgedKeys: [DocumentKey]
  public var rejectedKeys: [DocumentKey]

  public init(
    activeTargets: [Int32: Data] = [:],
    activeTargetReadTimes: [Int32: SnapshotVersion] = [:],
    activeLimboDocs: Set<DocumentKey> = [],
    enqueuedLimboDocs: Set<DocumentKey> = [],
    numOutstandingWrites: Int = 0,
    watchStreamRequestCount: Int = 0,
    writeStreamRequestCount: Int = 0,
    acknowledgedKeys: [DocumentKey] = [],
    rejectedKeys: [DocumentKey] = []
  ) {
    self.activeTargets = activeTargets
    self.activeTargetReadTimes = activeTargetReadTimes
    self.activeLimboDocs = activeLimboDocs
    self.enqueuedLimboDocs = enqueuedLimboDocs
    self.numOutstandingWrites = numOutstandingWrites
    self.watchStreamRequestCount = watchStreamRequestCount
    self.writeStreamRequestCount = writeStreamRequestCount
    self.acknowledgedKeys = acknowledgedKeys
    self.rejectedKeys = rejectedKeys
  }
}

public enum GetSource: Sendable, Equatable {
  case `default`
  case server
  case cache
}

/// Single `DispatchSerialQueue`-backed actor owning all mutable `LocalStore`, `RemoteStore`,
/// `SyncEngine`, and `EventManager` state. Enforces Swift 6 compile-time serial isolation
/// with zero `@unchecked Sendable`.
public actor FirestoreEngine {
  private static let listenRPCPath = "/google.firestore.v1.Firestore/Listen"
  private static let writeRPCPath = "/google.firestore.v1.Firestore/Write"
  private static let commitRPCPath = "/google.firestore.v1.Firestore/Commit"
  private static let batchGetRPCPath = "/google.firestore.v1.Firestore/BatchGetDocuments"
  private static let runAggregationQueryRPCPath = "/google.firestore.v1.Firestore/RunAggregationQuery"
  private static let maxPendingWrites = 10

  /// Mirrors `core/query_listener.cc`.
  private struct QueryRegistration {
    let token: Int32
    let query: Query
    let targetID: Int32?  // nil when source == .cache
    let includeMetadataChanges: Bool
    let source: ListenSource
    var raisedInitialEvent: Bool = false
    var lastSnapshot: ViewSnapshot? = nil
    let onSnapshot: @Sendable (Result<ViewSnapshot, GRPCStatus>) -> Void

    var listensToRemoteStore: Bool { source != .cache }

    func shouldRaiseInitialEvent(snapshot: ViewSnapshot, onlineState: OnlineState) -> Bool {
      if !snapshot.isFromCache { return true }
      if !listensToRemoteStore { return true }
      return !snapshot.documents.isEmpty || snapshot.hasCachedResults || onlineState == .offline
    }

    func shouldRaiseEvent(snapshot: ViewSnapshot) -> Bool {
      if !snapshot.documentChanges.isEmpty { return true }
      let hasPendingChanged = (lastSnapshot?.hasPendingWrites != snapshot.hasPendingWrites)
      if snapshot.syncStateChanged || hasPendingChanged {
        return includeMetadataChanges
      }
      return false
    }

    mutating func onViewSnapshot(_ snapshot: ViewSnapshot, onlineState: OnlineState) -> Bool {
      var effective = snapshot
      if !includeMetadataChanges {
        let filtered = snapshot.documentChanges.filter { $0.type != .metadata }
        effective = ViewSnapshot(
          query: snapshot.query,
          documents: snapshot.documents,
          documentChanges: filtered,
          isFromCache: snapshot.isFromCache,
          hasPendingWrites: snapshot.hasPendingWrites,
          syncStateChanged: snapshot.syncStateChanged,
          hasCachedResults: snapshot.hasCachedResults,
          mutatedKeys: snapshot.mutatedKeys
        )
      }
      var raised = false
      if !raisedInitialEvent {
        if shouldRaiseInitialEvent(snapshot: effective, onlineState: onlineState) {
          raisedInitialEvent = true
          let initialSnap = ViewSnapshot(
            query: effective.query,
            documents: effective.documents,
            documentChanges: effective.documents.enumerated().map {
              DocumentChange(type: .added, document: $0.element, oldIndex: nil, newIndex: $0.offset)
            },
            isFromCache: effective.isFromCache,
            hasPendingWrites: effective.hasPendingWrites,
            syncStateChanged: true,
            hasCachedResults: effective.hasCachedResults,
            mutatedKeys: effective.mutatedKeys
          )
          onSnapshot(.success(initialSnap))
          raised = true
        }
      } else if shouldRaiseEvent(snapshot: effective) {
        onSnapshot(.success(effective))
        raised = true
      }
      lastSnapshot = effective
      return raised
    }

    mutating func onOnlineStateChanged(_ onlineState: OnlineState) -> Bool {
      guard let snap = lastSnapshot, !raisedInitialEvent else { return false }
      if shouldRaiseInitialEvent(snapshot: snap, onlineState: onlineState) {
        raisedInitialEvent = true
        let initialSnap = ViewSnapshot(
          query: snap.query,
          documents: snap.documents,
          documentChanges: snap.documents.enumerated().map {
            DocumentChange(type: .added, document: $0.element, oldIndex: nil, newIndex: $0.offset)
          },
          isFromCache: snap.isFromCache,
          hasPendingWrites: snap.hasPendingWrites,
          syncStateChanged: true,
          hasCachedResults: snap.hasCachedResults,
          mutatedKeys: snap.mutatedKeys
        )
        onSnapshot(.success(initialSnap))
        return true
      }
      return false
    }
  }

  private struct ActiveQueryView {
    let queryCanonicalID: String
    var targetID: Int32?  // nil if only cache-source listeners are attached
    let view: View
    var registrations: [Int32: QueryRegistration]
  }

  private struct LimboResolution {
    let key: DocumentKey
    var documentReceived: Bool = false
  }

  private let queueLabel: String

  public let databaseID: DatabaseID
  private let serializer: FirestoreSerializer
  private var localStore: LocalStore
  private let transport: any FirestoreTransport
  private let clock: any FirestoreClock
  private let random: any FirestoreRandomSource
  private let authProvider: (any AuthTokenProvider)?
  private let appCheckProvider: (any AppCheckTokenProvider)?
  private let metadataProvider: (any FirebaseMetadataProvider)?
  public let maxConcurrentLimboResolutions: Int

  // SyncEngine & RemoteStore state
  private var networkEnabled: Bool = true
  public var isNetworkEnabled: Bool { networkEnabled }
  private let onlineStateTracker = OnlineStateTracker()
  private var isTerminated: Bool = false
  private var userGeneration: Int = 0

  private var nextListenerToken: Int32 = 1
  private var nextLimboTargetID: Int32 = 1  // Odd target IDs (1, 3, 5, ...) mirroring TargetIdGenerator
  private var processedTransportEvents: Int = 0
  private var transportEventWaiters: [(id: Int32, target: Int, cont: CheckedContinuation<Void, Never>)] = []

  // Separate Target tracking (targetID -> TargetData) from Query View tracking (queryCanonicalID -> ActiveQueryView)
  // so mirror queries (e.g. limitToFirst & limitToLast with same Target) share one TargetID!
  private var activeTargetDataByID: [Int32: TargetData] = [:]
  /// Exact `resumeToken` sent on the wire in `ListenRequest.addTarget` (mirrors `FSTMockDatastore::ActiveTargets()`).
  private var sentWatchTargets: [Int32: Data] = [:]
  private var sentWatchTargetReadTimes: [Int32: SnapshotVersion] = [:]
  private var targetIDByTargetCanonical: [String: Int32] = [:]
  private var queryViewsByCanonical: [String: ActiveQueryView] = [:]
  private var queryCanonicalsByTargetID: [Int32: Set<String>] = [:]
  private var queryCanonicalByListenerToken: [Int32: String] = [:]

  // Limbo reference tracking (mirrors SyncEngine::limbo_document_refs_)
  private var limboRefCountByKey: [DocumentKey: Set<Int32>] = [:]
  private var limboTargetsByKey: [DocumentKey: Int32] = [:]
  private var limboResolutionsByTarget: [Int32: LimboResolution] = [:]
  private var enqueuedLimboDocs: [DocumentKey] = []

  private var snapshotsInSyncListeners: [Int32: @Sendable () -> Void] = [:]
  private var pendingWritesWaiters: [Int32: [@Sendable () -> Void]] = [:]
  private var writeCompletions: [Int32: @Sendable (GRPCStatus?) -> Void] = [:]
  private var sessionWriteBatchIDs: [User: Set<Int32>] = [:]
  private var inFlightBatchIDs: [Int32] = []
  private var acknowledgedKeys: [DocumentKey] = []
  private var rejectedKeys: [DocumentKey] = []

  // One-shot read & write waiters (100% actor-isolated, zero `@unchecked Sendable`)
  private struct OneShotRead {
    let source: GetSource
    let token: Int32
    let continuation: CheckedContinuation<ViewSnapshot, any Error>
  }
  private var oneShotReads: [Int32: OneShotRead] = [:]
  private var oneShotPendingMeta: [Int32: (source: GetSource, token: Int32?)] = [:]
  private var earlyOneShotResults: [Int32: Result<ViewSnapshot, any Error>] = [:]
  private var writeWaiters: [Int32: CheckedContinuation<Void, any Error>] = [:]
  private var earlyWriteResults: [Int32: GRPCStatus?] = [:]

  // Streams
  private var watchStream: (any TransportBidiStream)?
  private var watchReaderTask: Task<Void, Never>?
  private var watchReconnectTask: Task<Void, Never>?
  private var watchBackoff = ExponentialBackoff()
  private var watchAggregator = WatchChangeAggregator()
  private var watchStreamRequestCount: Int = 0

  private var writeStream: (any TransportBidiStream)?
  private var writeReaderTask: Task<Void, Never>?
  private var writeReconnectTask: Task<Void, Never>?
  private var writeBackoff = ExponentialBackoff()
  private var writeStreamHandshakeComplete: Bool = false
  private var writeStreamRequestCount: Int = 0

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
    maxConcurrentLimboResolutions: Int = 100,
    queueLabel: String = "com.google.firebase.firestore.engine"
  ) throws {
    self.queueLabel = queueLabel
    self.databaseID = databaseID
    self.serializer = FirestoreSerializer(databaseID: databaseID)
    self.transport = transport
    self.clock = clock
    self.random = random
    self.authProvider = authProvider
    self.appCheckProvider = appCheckProvider
    self.metadataProvider = metadataProvider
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

  // MARK: - Auth/AppCheck Metadata Builder (Race-Safe Across Suspension)

  private func fetchCurrentMetadata(expectedGeneration: Int) async throws -> GRPCMetadata? {
    var authTok: String?
    if let authProvider {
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
    // If attaching a mirror query to an already-current TargetID, inherit its current state!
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
        // Persist latest in-memory resume token on unlisten (mirrors local_store.cc:ReleaseTarget).
        try? localStore.backend.targetCache.updateTargetData(td)
        targetIDByTargetCanonical.removeValue(forKey: td.target.canonicalID)
        sentWatchTargets.removeValue(forKey: targetID)
        sentWatchTargetReadTimes.removeValue(forKey: targetID)
        if let ws = watchStream {
          // Record pending remove response so re-listening to same targetID waits for server watchRemove!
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
          let candidateOrphans = orphaned.subtracting(viewKeys)
          try localStore.collectEagerOrphans(candidates: candidateOrphans)
        }
      }
      // If no watch targets remain active while network is enabled, reset online state tracker.
      if networkEnabled && activeTargetDataByID.isEmpty && limboResolutionsByTarget.isEmpty {
        if let nextState = onlineStateTracker.updateState(.unknown) {
          broadcastOnlineState(nextState)
        }
      }
    }
  }

  // MARK: - SnapshotsInSync & WaitForPendingWrites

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

  private func notifySnapshotsInSync() {
    for cb in snapshotsInSyncListeners.values { cb() }
  }

  public func waitForPendingWrites(_ completion: @escaping @Sendable () -> Void) async throws {
    let batches = try localStore.mutationQueue.allMutationBatches()
    if let last = batches.last {
      pendingWritesWaiters[last.batchID, default: []].append(completion)
    } else {
      completion()
    }
  }

  public func waitForPendingWrites() async throws {
    let batches = try localStore.mutationQueue.allMutationBatches()
    guard let last = batches.last else { return }
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      pendingWritesWaiters[last.batchID, default: []].append {
        cont.resume()
      }
    }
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
      // Mirrors view.cc:193-198: Only consider local mutations on a fresh cache read.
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
    // Mirrors Query::GetDocumentsViaSnapshotListener -> ViewSnapshot::FromInitialDocuments:
    // a one-shot read has no prior snapshot, so every returned document is an `.added` change.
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

  /// Writes mutations locally and suspends until the server acknowledges or rejects the batch.
  public func writeAndWait(_ mutations: [Mutation]) async throws {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    let now = clock.now()
    let sec = Int64(now.timeIntervalSince1970)
    let nanos = Int32((now.timeIntervalSince1970 - Double(sec)) * 1_000_000_000)
    let batchID = try localStore.writeLocally(mutations, writeTime: Timestamp(seconds: sec, nanoseconds: nanos))
    sessionWriteBatchIDs[localStore.currentUser, default: []].insert(batchID)
    writeCompletions[batchID] = { [weak self] status in
      Task {
        await self?.completeWriteWaiter(batchID: batchID, status: status)
      }
    }

    let touchedKeys = Set(mutations.map(\.key))
    let updatedDocs = try localStore.localDocuments.getDocuments(Array(touchedKeys))
    await emitLocalDocChanges(updatedDocs)

    if networkEnabled {
      try await fillWritePipeline()
    }
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
      if let early = earlyWriteResults.removeValue(forKey: batchID) {
        if let err = early, err.code != .ok {
          cont.resume(throwing: err)
        } else {
          cont.resume()
        }
        return
      }
      if isTerminated {
        cont.resume(throwing: EngineError.failedPrecondition("Engine terminated"))
        return
      }
      writeWaiters[batchID] = cont
    }
  }

  private func completeWriteWaiter(batchID: Int32, status: GRPCStatus?) {
    if let cont = writeWaiters.removeValue(forKey: batchID) {
      if let status, status.code != .ok {
        cont.resume(throwing: status)
      } else {
        cont.resume()
      }
    } else {
      earlyWriteResults[batchID] = status
    }
  }

  // MARK: - Writes & WriteStream

  public func write(
    _ mutations: [Mutation],
    completion: (@Sendable (GRPCStatus?) -> Void)? = nil
  ) async throws -> Int32 {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    let now = clock.now()
    let sec = Int64(now.timeIntervalSince1970)
    let nanos = Int32((now.timeIntervalSince1970 - Double(sec)) * 1_000_000_000)
    let batchID = try localStore.writeLocally(mutations, writeTime: Timestamp(seconds: sec, nanoseconds: nanos))
    sessionWriteBatchIDs[localStore.currentUser, default: []].insert(batchID)
    if let completion { writeCompletions[batchID] = completion }

    let touchedKeys = Set(mutations.map(\.key))
    let updatedDocs = try localStore.localDocuments.getDocuments(Array(touchedKeys))
    await emitLocalDocChanges(updatedDocs)

    if networkEnabled {
      if transport.supportsAutoReconnect {
        Task { [weak self] in
          await self?.fillWritePipelineInBackground()
        }
      } else {
        try await fillWritePipeline()
      }
    }
    return batchID
  }

  // MARK: - Bundles & Aggregate Queries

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

  public func runAggregationQuery(
    _ query: Query,
    aggregates: [AggregateField]
  ) async throws -> AggregateQuerySnapshot {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    guard networkEnabled else {
      throw GRPCStatus(
        code: .unavailable,
        message: "Failed to get aggregate result because the client is offline."
      )
    }
    let gen = userGeneration
    let md = (try await fetchCurrentMetadata(expectedGeneration: gen))
      ?? serializer.requiredGRPCMetadata(authToken: nil, appCheckToken: nil)
    let reqBytes = try serializer.encodeRunAggregationQueryRequestBytes(query: query, aggregates: aggregates)
    let stream = try await transport.openServerStream(
      path: Self.runAggregationQueryRPCPath,
      request: reqBytes,
      metadata: md
    )
    var merged: [String: FirestoreValue] = [:]
    for await ev in stream.incoming {
      switch ev {
      case .initialHeaders:
        break
      case .message(let bytes):
        let fields = try serializer.decodeRunAggregationQueryResponseBytes(bytes)
        for (k, v) in fields { merged[k] = v }
      case .closed(let status):
        if status.code != .ok { throw status }
      }
    }
    return AggregateQuerySnapshot(query: query, results: merged)
  }

  func runRawServerStreamPipeline(path: String, requestBytes: Data) async throws -> PipelineExecutionResult {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    let gen = userGeneration
    let md = (try await fetchCurrentMetadata(expectedGeneration: gen))
      ?? serializer.requiredGRPCMetadata(authToken: nil, appCheckToken: nil)
    let stream = try await transport.openServerStream(path: path, request: requestBytes, metadata: md)
    var allDocs: [MutableDocument] = []
    var lastExecTime: SnapshotVersion? = nil
    var txID: Data? = nil
    for await ev in stream.incoming {
      switch ev {
      case .initialHeaders:
        break
      case .message(let bytes):
        let res = try serializer.decodeExecutePipelineResponseBytes(bytes)
        allDocs.append(contentsOf: res.results)
        if let t = res.executionTime { lastExecTime = t }
        if let tx = res.transaction { txID = tx }
      case .closed(let status):
        if status.code != .ok { throw status }
      }
    }
    return PipelineExecutionResult(results: allDocs, executionTime: lastExecTime, transaction: txID)
  }

  // MARK: - Network, User Change, Timers, Transactions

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

  /// Handles OS network reachability changes (e.g., `NWPathMonitor` Wi-Fi <-> Cellular transitions),
  /// mirroring `RemoteStore::HandleCredentialChange` / `ConnectivityMonitor` callback.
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

  private func broadcastOnlineState(_ next: OnlineState) {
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
    userGeneration += 1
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

  private func reopenActiveWatchTargets() async throws {
    guard networkEnabled else { return }
    let sortedTargets = activeTargetDataByID.values.sorted { $0.targetID < $1.targetID }
    for var td in sortedTargets {
      if !td.resumeToken.isEmpty {
        let keys = (try? localStore.backend.targetCache.matchingKeys(forTargetID: td.targetID)) ?? []
        td.expectedCount = Int32(keys.count)
        activeTargetDataByID[td.targetID] = td
      }
      try await ensureWatchStreamAndSendTarget(td)
    }
    for (tid, res) in limboResolutionsByTarget.sorted(by: { $0.key < $1.key }) {
      try await ensureWatchStreamAndSendTarget(TargetData(target: Target(path: res.key.path), targetID: tid))
    }
  }

  private static func isRetryableTransactionStatus(_ code: GRPCStatusCode) -> Bool {
    // Mirrors transaction_runner.cc:34-43 (`IsRetryableTransactionError`).
    code == .aborted
      || code == .alreadyExists
      || code == .failedPrecondition
      || !DatastoreErrorClassifier.isPermanentError(code)
  }

  public func runTransaction<T: Sendable>(
    maxAttempts: Int = 5,
    _ update: @escaping @Sendable (TransactionContext) async throws -> T
  ) async throws -> T {
    let gen = userGeneration
    let md = (try await fetchCurrentMetadata(expectedGeneration: gen))
      ?? serializer.requiredGRPCMetadata(authToken: nil, appCheckToken: nil)
    var lastError: (any Error)?
    for attempt in 0..<max(1, maxAttempts) {
      let tx = TransactionContext(
        databaseID: databaseID,
        transport: transport,
        metadata: md,
        localLookup: { [weak self] keys in
          guard let self else { return [] }
          return try await self.lookupForTransaction(keys: keys, metadata: md)
        }
      )
      do {
        let value = try await update(tx)
        let commitMuts = try await tx.buildCommitMutations()
        if commitMuts.isEmpty { return value }
        let reqBytes = try serializer.encodeCommitRequestBytes(mutations: commitMuts)
        do {
          _ = try await transport.unaryCall(path: Self.commitRPCPath, request: reqBytes, metadata: md)
          return value
        } catch let tErr as TransportError {
          if case .unimplemented = tErr {
            let nonVerify = commitMuts.filter { if case .verify = $0 { return false }; return true }
            if !nonVerify.isEmpty {
              _ = try localStore.writeLocally(
                nonVerify,
                writeTime: Timestamp(seconds: Int64(clock.now().timeIntervalSince1970), nanoseconds: 0)
              )
            }
            return value
          }
          throw tErr
        }
      } catch let status as GRPCStatus {
        lastError = status
        let retriable = Self.isRetryableTransactionStatus(status.code)
        if !retriable || attempt + 1 >= maxAttempts { throw status }
      } catch {
        let nsErr = error as NSError
        if nsErr.domain == "FIRFirestoreErrorDomain",
          let code = GRPCStatusCode(rawValue: Int32(nsErr.code)),
          Self.isRetryableTransactionStatus(code)
        {
          lastError = error
          if attempt + 1 >= maxAttempts { throw error }
        } else {
          throw error
        }
      }
    }
    throw lastError ?? EngineError.aborted("Transaction failed after \(maxAttempts) attempts")
  }

  private func lookupForTransaction(keys: [DocumentKey], metadata: GRPCMetadata) async throws -> [MutableDocument] {
    let reqBytes = serializer.encodeBatchGetDocumentsRequestBytes(keys: keys)
    do {
      let stream = try await transport.openServerStream(
        path: Self.batchGetRPCPath,
        request: reqBytes,
        metadata: metadata
      )
      var foundByKey: [DocumentKey: MutableDocument] = [:]
      for await ev in stream.incoming {
        switch ev {
        case .initialHeaders:
          break
        case .message(let bytes):
          switch try serializer.decodeBatchGetDocumentsResponseBytes(bytes) {
          case .found(let d):
            foundByKey[d.key] = d
          case .missing(let k):
            foundByKey[k] = MutableDocument(key: k, state: .noDocument, version: .zero)
          case .empty:
            break
          }
        case .closed(let status):
          if !status.isOK {
            throw status
          }
        }
      }
      return keys.map { foundByKey[$0] ?? MutableDocument(key: $0, state: .noDocument, version: .zero) }
    } catch let tErr as TransportError {
      if case .unimplemented = tErr {
        let local = try localStore.localDocuments.getDocuments(keys)
        return keys.map { local[$0] ?? MutableDocument(key: $0, state: .noDocument, version: .zero) }
      }
      throw tErr
    }
  }

  public func diagnostics() -> SyncEngineDiagnostics {
    let acks = acknowledgedKeys
    let rejs = rejectedKeys
    acknowledgedKeys.removeAll()
    rejectedKeys.removeAll()
    return SyncEngineDiagnostics(
      activeTargets: sentWatchTargets,
      activeTargetReadTimes: sentWatchTargetReadTimes,
      activeLimboDocs: Set(limboTargetsByKey.keys),
      enqueuedLimboDocs: Set(enqueuedLimboDocs),
      numOutstandingWrites: inFlightBatchIDs.count,
      watchStreamRequestCount: watchStreamRequestCount,
      writeStreamRequestCount: writeStreamRequestCount,
      acknowledgedKeys: acks,
      rejectedKeys: rejs
    )
  }

  public func waitForProcessedTransportEvents(_ count: Int) async {
    if processedTransportEvents >= count || isTerminated { return }
    let waiterID = nextListenerToken
    nextListenerToken += 1
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      transportEventWaiters.append((id: waiterID, target: count, cont: cont))
      Task { [weak self] in
        try? await Task.sleep(nanoseconds: 50_000_000)
        await self?.timeoutTransportWaiter(id: waiterID)
      }
    }
  }

  private func timeoutTransportWaiter(id: Int32) {
    if let idx = transportEventWaiters.firstIndex(where: { $0.id == id }) {
      let w = transportEventWaiters.remove(at: idx)
      w.cont.resume()
    }
  }

  private func markTransportEventProcessed() {
    processedTransportEvents += 1
    var remaining: [(id: Int32, target: Int, cont: CheckedContinuation<Void, Never>)] = []
    for w in transportEventWaiters {
      if processedTransportEvents >= w.target {
        w.cont.resume()
      } else {
        remaining.append(w)
      }
    }
    transportEventWaiters = remaining
  }

  public func terminate() async {
    isTerminated = true
    userGeneration += 1
    let waiters = transportEventWaiters
    transportEventWaiters.removeAll()
    for w in waiters { w.cont.resume() }
    let reads = oneShotReads
    oneShotReads.removeAll()
    oneShotPendingMeta.removeAll()
    earlyOneShotResults.removeAll()
    for (_, entry) in reads {
      entry.continuation.resume(throwing: EngineError.failedPrecondition("Engine terminated"))
    }
    let writes = writeWaiters
    writeWaiters.removeAll()
    earlyWriteResults.removeAll()
    for (_, cont) in writes {
      cont.resume(throwing: EngineError.failedPrecondition("Engine terminated"))
    }
    await closeStreams(countWriteStop: false)
    localStore.close()
    await transport.shutdown()
  }

  // MARK: - Internal Watch & Write Stream Plumbing

  private func startWatchTargetInBackground(targetID: Int32) async {
    guard !isTerminated, networkEnabled, let td = activeTargetDataByID[targetID] else { return }
    do {
      try await ensureWatchStreamAndSendTarget(td)
    } catch {
      guard !isTerminated, networkEnabled else { return }
      let hasActiveTargets = !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty
      if hasActiveTargets {
        if let nextState = onlineStateTracker.handleWatchStreamFailure() {
          broadcastOnlineState(nextState)
        }
        scheduleWatchReconnect()
      }
    }
  }

  private func fillWritePipelineInBackground() async {
    guard !isTerminated, networkEnabled else { return }
    do {
      try await fillWritePipeline()
    } catch {
      guard !isTerminated, networkEnabled else { return }
      let hasPending = ((try? localStore.mutationQueue.allMutationBatches()) ?? []).isEmpty == false
      if hasPending {
        scheduleWriteReconnect()
      }
    }
  }

  private func ensureWatchStreamAndSendTarget(_ td: TargetData) async throws {
    let gen = userGeneration
    if watchStream == nil {
      if let nextState = onlineStateTracker.handleWatchStreamStart() {
        broadcastOnlineState(nextState)
      }
      guard let md = try await fetchCurrentMetadata(expectedGeneration: gen) else { return }
      let stream = try await transport.openBidiStream(path: Self.listenRPCPath, metadata: md)
      guard !isTerminated, gen == userGeneration, networkEnabled else {
        await stream.cancel()
        return
      }
      if watchStream != nil {
        await stream.cancel()
      } else {
        watchStream = stream
        watchReaderTask = Task { [weak self] in
          for await ev in stream.incoming {
            await self?.handleWatchEvent(ev)
          }
        }
      }
    }
    let currentTD: TargetData
    if let active = activeTargetDataByID[td.targetID] {
      currentTD = active
    } else if limboResolutionsByTarget[td.targetID] != nil {
      currentTD = td
    } else {
      return
    }
    if sentWatchTargets[currentTD.targetID] != nil {
      return
    }
    if let ws = watchStream {
      sentWatchTargets[currentTD.targetID] = currentTD.resumeToken
      if currentTD.resumeToken.isEmpty && currentTD.snapshotVersion != .zero {
        sentWatchTargetReadTimes[currentTD.targetID] = currentTD.snapshotVersion
      } else {
        sentWatchTargetReadTimes.removeValue(forKey: currentTD.targetID)
      }
      watchStreamRequestCount += 1
      watchAggregator.recordPendingTargetRequest(currentTD.targetID)
      let reqBytes = try serializer.encodeListenAddTargetBytes(targetData: currentTD)
      try await ws.send(reqBytes)
    }
  }

  private func targetDataForAggregator(_ targetID: Int32) -> TargetData? {
    if let td = activeTargetDataByID[targetID] {
      return td
    }
    if let limbo = limboResolutionsByTarget[targetID] {
      return TargetData(target: Target(path: limbo.key.path), targetID: targetID)
    }
    return nil
  }

  private func remoteKeysForAggregator(_ targetID: Int32) -> Set<DocumentKey> {
    if let limbo = limboResolutionsByTarget[targetID] {
      return limbo.documentReceived ? [limbo.key] : []
    }
    guard let qCids = queryCanonicalsByTargetID[targetID] else { return [] }
    var keys: Set<DocumentKey> = []
    for qcid in qCids {
      if let qv = queryViewsByCanonical[qcid] {
        keys.formUnion(qv.view.syncedDocuments)
      }
    }
    return keys
  }

  private func handleWatchEvent(_ event: TransportEvent) async {
    defer { markTransportEventProcessed() }
    guard !isTerminated else { return }
    switch event {
    case .initialHeaders:
      break
    case .message(let bytes):
      guard let change = try? serializer.decodeListenResponseBytes(bytes) else { return }
      watchBackoff.reset()
      // Any message received on the watch stream marks the client online (online_state_tracker.cc).
      if let nextState = onlineStateTracker.updateState(.online) {
        broadcastOnlineState(nextState)
      }
      await processWatchChange(change)
    case .closed(let status):
      await closeWatchStream()
      let hasActiveTargets = !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty
      if hasActiveTargets {
        if let nextState = onlineStateTracker.handleWatchStreamFailure() {
          broadcastOnlineState(nextState)
        }
      }
      if status.code == .unauthenticated {
        await authProvider?.invalidateToken()
        await appCheckProvider?.invalidateToken()
      } else if status.code == .resourceExhausted {
        watchBackoff.resetToMax()
      }
      if transport.supportsAutoReconnect && networkEnabled && !isTerminated && hasActiveTargets {
        scheduleWatchReconnect()
      }
    }
  }

  private func processWatchChange(_ change: WatchChange) async {
    switch change {
    case .documentChange(let updatedTargets, let removedTargets, let key, let doc):
      watchAggregator.handleDocumentChange(
        updatedTargets: updatedTargets,
        removedTargets: removedTargets,
        key: key,
        document: doc,
        targetDataProvider: { self.targetDataForAggregator($0) },
        remoteKeysProvider: { self.remoteKeysForAggregator($0) }
      )
    case .existenceFilter(let targetID, let count, let bloom):
      watchAggregator.handleExistenceFilter(
        targetID: targetID,
        expectedCount: count,
        bloomFilter: bloom,
        serializer: serializer,
        targetDataProvider: { self.targetDataForAggregator($0) },
        remoteKeysProvider: { self.remoteKeysForAggregator($0) }
      )
    case .watchTargetChange(let type, let targetIDs, let resumeToken, let cause, let readTime):
      if type == .remove, let cause {
        for tid in targetIDs {
          sentWatchTargets.removeValue(forKey: tid)
          watchAggregator.removeTarget(tid)
          if let limbo = limboResolutionsByTarget.removeValue(forKey: tid) {
            // Limbo resolution denied (e.g. PERMISSION_DENIED) -> synthesize NoDocument with version .zero!
            limboTargetsByKey.removeValue(forKey: limbo.key)
            let noDoc = MutableDocument(key: limbo.key, state: .noDocument, version: .zero)
            let updated = (try? localStore.applyRemoteDocuments([noDoc], snapshotVersion: .zero)) ?? [limbo.key: noDoc]
            await emitLocalDocChanges(updated)
            await pumpEnqueuedLimboDocs()
            continue
          }
          if let td = activeTargetDataByID.removeValue(forKey: tid) {
            targetIDByTargetCanonical.removeValue(forKey: td.target.canonicalID)
            if let qCids = queryCanonicalsByTargetID.removeValue(forKey: tid) {
              for qcid in qCids {
                if let qv = queryViewsByCanonical.removeValue(forKey: qcid) {
                  for key in qv.view.limboDocuments {
                    await removeLimboRef(key: key, targetID: tid)
                  }
                  for reg in qv.registrations.values {
                    queryCanonicalByListenerToken.removeValue(forKey: reg.token)
                    reg.onSnapshot(.failure(cause))
                  }
                }
              }
            }
          }
        }
        return
      }

      watchAggregator.handleTargetChange(
        type: type,
        targetIDs: targetIDs,
        resumeToken: resumeToken,
        targetDataProvider: { self.targetDataForAggregator($0) },
        remoteKeysProvider: { self.remoteKeysForAggregator($0) }
      )

      if type == .noChange && targetIDs.isEmpty {
        let snapVer = readTime
        // Ignore reverting global snapshots (mirrors remote_store.cc:RaiseWatchSnapshot).
        let lastRemote = (try? localStore.backend.targetCache.lastRemoteSnapshotVersion()) ?? .zero
        if snapVer != .zero && snapVer < lastRemote {
          return
        }
        await commitWatchSnapshot(version: snapVer)
      }
    }
  }

  private func commitWatchSnapshot(version: SnapshotVersion) async {
    let remoteEvent = watchAggregator.createRemoteEvent(
      snapshotVersion: version,
      targetDataProvider: { self.targetDataForAggregator($0) },
      isLimboTarget: { self.limboResolutionsByTarget[$0] != nil },
      remoteKeysProvider: { self.remoteKeysForAggregator($0) }
    )

    // 1. Update limbo resolution `documentReceived` state (mirrors sync_engine.cc:322-360).
    //    Limbo targets are removed ONLY when View.updateLimboDocuments() emits removal!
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

    // 2. Apply remote documents (with version-monotonicity guard!) to LocalStore.
    var resolvedDocs: [DocumentKey: MutableDocument] = [:]
    if !remoteEvent.documentUpdates.isEmpty {
      resolvedDocs = (try? localStore.applyRemoteDocuments(
        Array(remoteEvent.documentUpdates.values),
        snapshotVersion: version
      )) ?? [:]
    } else if version != .zero {
      let lastVer = (try? localStore.backend.targetCache.lastRemoteSnapshotVersion()) ?? .zero
      if version > lastVer {
        try? localStore.backend.targetCache.setLastRemoteSnapshotVersion(version)
      }
    }

    // 3. Update TargetCache for each active query target (honoring ShouldPersistTargetData),
    //    then update every active QueryView.
    var emittedAny = false
    for (tid, tc) in remoteEvent.targetChanges {
      guard let oldTD = activeTargetDataByID[tid] else { continue }
      var td = oldTD
      try? localStore.backend.targetCache.removeMatchingKeys(tc.removedDocuments, forTargetID: tid)
      try? localStore.backend.targetCache.addMatchingKeys(tc.addedDocuments, forTargetID: tid)
      let isMismatch = remoteEvent.targetMismatches.contains(tid)
      if isMismatch {
        td.resumeToken = Data()
        td.snapshotVersion = .zero
      } else if !tc.resumeToken.isEmpty {
        td.resumeToken = tc.resumeToken
        if version > td.snapshotVersion { td.snapshotVersion = version }
      }
      activeTargetDataByID[tid] = td
      // Mirrors local_store.cc:403-439 (ShouldPersistTargetData): omit persisting
      // global resume-token-only updates for 5 minutes (300s) when no doc changes occurred.
      let timeDelta = td.snapshotVersion.seconds - oldTD.snapshotVersion.seconds
      let docChangeCount = tc.addedDocuments.count + tc.modifiedDocuments.count + tc.removedDocuments.count
      let shouldPersist = isMismatch || oldTD.resumeToken.isEmpty || timeDelta >= 300 || docChangeCount > 0
      if shouldPersist {
        try? localStore.backend.targetCache.updateTargetData(td)
      }
    }

    // Recompute all views (sorted by canonicalID for deterministic event ordering).
    for qcid in queryViewsByCanonical.keys.sorted() {
      guard var qv = queryViewsByCanonical[qcid] else { continue }
      let tid = qv.targetID
      let tc = tid.flatMap { remoteEvent.targetChanges[$0] }
      let isPendingReset = tid.map { remoteEvent.targetMismatches.contains($0) } ?? false

      var docChanges = qv.view.computeDocumentChanges(resolvedDocs)
      if docChanges.needsRefill, let refilled = try? localStore.executeQuery(qv.view.query) {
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

    // 5. Re-send targets that hit an existence-filter mismatch (remove + re-add with empty resumeToken).
    for tid in remoteEvent.targetMismatches.sorted() {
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

    await pumpEnqueuedLimboDocs()
    if emittedAny {
      notifySnapshotsInSync()
    }
  }

  private func addLimboRef(key: DocumentKey, targetID: Int32) async {
    limboRefCountByKey[key, default: []].insert(targetID)
    guard limboTargetsByKey[key] == nil, !enqueuedLimboDocs.contains(key) else { return }
    enqueuedLimboDocs.append(key)
    await pumpEnqueuedLimboDocs()
  }

  private func removeLimboRef(key: DocumentKey, targetID: Int32) async {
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

  private func pumpEnqueuedLimboDocs() async {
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

  private func fillWritePipeline() async throws {
    guard networkEnabled else { return }
    let gen = userGeneration
    let allBatches = try localStore.mutationQueue.allMutationBatches()
    let availableSlots = max(0, Self.maxPendingWrites - inFlightBatchIDs.count)
    guard availableSlots > 0 else { return }
    let toSend = Array(allBatches.filter { !inFlightBatchIDs.contains($0.batchID) }.prefix(availableSlots))
    guard !toSend.isEmpty else { return }

    if writeStream == nil {
      guard let md = try await fetchCurrentMetadata(expectedGeneration: gen) else { return }
      let stream = try await transport.openBidiStream(path: Self.writeRPCPath, metadata: md)
      guard !isTerminated, gen == userGeneration, networkEnabled else {
        await stream.cancel()
        return
      }
      if writeStream != nil {
        await stream.cancel()
      } else {
        writeStream = stream
        writeStreamHandshakeComplete = !transport.requiresWriteStreamHandshakeAck
        writeStreamRequestCount += 1  // Handshake request
        try await stream.send(serializer.encodeWriteHandshakeBytes())
        writeReaderTask = Task { [weak self] in
          for await ev in stream.incoming {
            await self?.handleWriteEvent(ev)
          }
        }
      }
    }

    // Production `firestore.googleapis.com` requires waiting for the handshake `WriteResponse`
    // and echoing its `stream_token` before sending mutation batches (`write_stream.cc`).
    guard writeStreamHandshakeComplete, let ws = writeStream else { return }
    let refreshedBatches = try localStore.mutationQueue.allMutationBatches()
    let refreshedSlots = max(0, Self.maxPendingWrites - inFlightBatchIDs.count)
    guard refreshedSlots > 0 else { return }
    let refreshedToSend = Array(
      refreshedBatches.filter { !inFlightBatchIDs.contains($0.batchID) }.prefix(refreshedSlots)
    )
    let streamToken = (try? localStore.mutationQueue.lastStreamToken()) ?? Data()
    for batch in refreshedToSend {
      inFlightBatchIDs.append(batch.batchID)
      writeStreamRequestCount += 1
      let reqBytes = try serializer.encodeWriteMutationsBytes(mutations: batch.mutations, streamToken: streamToken)
      try await ws.send(reqBytes)
    }
  }

  private func handleWriteEvent(_ event: TransportEvent) async {
    defer { markTransportEventProcessed() }
    guard !isTerminated else { return }
    switch event {
    case .initialHeaders:
      break
    case .message(let bytes):
      guard let resp = try? serializer.decodeWriteResponseBytes(bytes) else { return }
      writeBackoff.reset()
      if !resp.streamToken.isEmpty {
        try? localStore.mutationQueue.setLastStreamToken(resp.streamToken)
      }
      if !writeStreamHandshakeComplete {
        writeStreamHandshakeComplete = true
        try? await fillWritePipeline()
        if resp.writeResults.isEmpty && resp.commitTime == nil { return }
      }
      if resp.writeResults.isEmpty && resp.commitTime == nil { return }
      guard !inFlightBatchIDs.isEmpty else { return }
      let batchID = inFlightBatchIDs.removeFirst()
      let commitVer = resp.commitTime ?? .zero
      let results = resp.writeResults
      if let batch = try? localStore.mutationQueue.lookupMutationBatch(batchID) {
        if sessionWriteBatchIDs[localStore.currentUser]?.remove(batchID) != nil {
          acknowledgedKeys.append(contentsOf: batch.keys.sorted())
        }
        let viewKeys = Set(queryViewsByCanonical.values.flatMap { $0.view.documents.map(\.key) })
        try? localStore.acknowledgeBatch(
          batchID: batchID,
          commitVersion: commitVer,
          mutationResults: results,
          pinnedViewKeys: viewKeys
        )
        let updated = (try? localStore.localDocuments.getDocuments(Array(batch.keys))) ?? [:]
        await emitLocalDocChanges(updated)
      }
      writeCompletions.removeValue(forKey: batchID)?(nil)
      if let waiters = pendingWritesWaiters.removeValue(forKey: batchID) {
        for w in waiters { w() }
      }
      try? await fillWritePipeline()

    case .closed(let status):
      let firstInFlight = inFlightBatchIDs.first
      await closeWriteStream(countStop: false)
      if DatastoreErrorClassifier.isPermanentWriteError(status.code), let batchID = firstInFlight {
        if let batch = try? localStore.mutationQueue.lookupMutationBatch(batchID) {
          if sessionWriteBatchIDs[localStore.currentUser]?.remove(batchID) != nil {
            rejectedKeys.append(contentsOf: batch.keys.sorted())
          }
          let viewKeys = Set(queryViewsByCanonical.values.flatMap { $0.view.documents.map(\.key) })
          try? localStore.rejectBatch(batchID: batchID, pinnedViewKeys: viewKeys)
          let updated = (try? localStore.localDocuments.getDocuments(Array(batch.keys))) ?? [:]
          await emitLocalDocChanges(updated)
        }
        writeCompletions.removeValue(forKey: batchID)?(status)
        if let waiters = pendingWritesWaiters.removeValue(forKey: batchID) {
          for w in waiters { w() }
        }
        if networkEnabled {
          try? await fillWritePipeline()
        }
      } else {
        if status.code == .unauthenticated {
          await authProvider?.invalidateToken()
          await appCheckProvider?.invalidateToken()
        } else if status.code == .resourceExhausted {
          writeBackoff.resetToMax()
        }
        if networkEnabled {
          if transport.supportsAutoReconnect {
            scheduleWriteReconnect()
          } else {
            try? await fillWritePipeline()
          }
        }
      }
    }
  }

  private func scheduleWatchReconnect() {
    watchReconnectTask?.cancel()
    let delaySeconds = watchBackoff.nextDelay(random: random)
    let delayNanos = UInt64(max(0, delaySeconds) * 1_000_000_000)
    watchReconnectTask = Task { [weak self] in
      if delayNanos > 0 {
        try? await Task.sleep(nanoseconds: delayNanos)
      }
      guard !Task.isCancelled else { return }
      await self?.performScheduledWatchReconnect()
    }
  }

  private func performScheduledWatchReconnect() async {
    watchReconnectTask = nil
    guard networkEnabled, !isTerminated, watchStream == nil else { return }
    guard !activeTargetDataByID.isEmpty || !limboResolutionsByTarget.isEmpty else { return }
    do {
      try await reopenActiveWatchTargets()
    } catch {
      if transport.supportsAutoReconnect && networkEnabled && !isTerminated {
        scheduleWatchReconnect()
      }
    }
  }

  private func scheduleWriteReconnect() {
    writeReconnectTask?.cancel()
    let delaySeconds = writeBackoff.nextDelay(random: random)
    let delayNanos = UInt64(max(0, delaySeconds) * 1_000_000_000)
    writeReconnectTask = Task { [weak self] in
      if delayNanos > 0 {
        try? await Task.sleep(nanoseconds: delayNanos)
      }
      guard !Task.isCancelled else { return }
      await self?.performScheduledWriteReconnect()
    }
  }

  private func performScheduledWriteReconnect() async {
    writeReconnectTask = nil
    guard networkEnabled, !isTerminated, writeStream == nil else { return }
    do {
      try await fillWritePipeline()
    } catch {
      if transport.supportsAutoReconnect && networkEnabled && !isTerminated {
        scheduleWriteReconnect()
      }
    }
  }

  private func emitLocalDocChanges(_ docs: [DocumentKey: MutableDocument]) async {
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

  private func closeWatchStream() async {
    watchReconnectTask?.cancel()
    watchReconnectTask = nil
    watchReaderTask?.cancel()
    watchReaderTask = nil
    if let ws = watchStream {
      watchStream = nil
      await ws.cancel()
    }
    sentWatchTargets.removeAll()
    sentWatchTargetReadTimes.removeAll()
    watchAggregator.reset()
  }

  private func closeWriteStream(countStop: Bool) async {
    writeReconnectTask?.cancel()
    writeReconnectTask = nil
    writeReaderTask?.cancel()
    writeReaderTask = nil
    writeStreamHandshakeComplete = false
    inFlightBatchIDs.removeAll()
    if let ws = writeStream {
      if countStop {
        writeStreamRequestCount += 1
      }
      writeStream = nil
      await ws.cancel()
    }
  }

  private func closeStreams(countWriteStop: Bool) async {
    await closeWatchStream()
    await closeWriteStream(countStop: countWriteStop)
  }
}

/// Pure-Swift Firestore gRPC status classification matching `datastore.cc:453-487`.
public enum DatastoreErrorClassifier {
  public static func isPermanentError(_ code: GRPCStatusCode) -> Bool {
    switch code {
    case .ok:
      return false
    case .cancelled, .unknown, .deadlineExceeded, .resourceExhausted, .internal, .unavailable, .unauthenticated:
      return false
    case .invalidArgument, .notFound, .alreadyExists, .permissionDenied, .failedPrecondition, .aborted, .outOfRange, .unimplemented, .dataLoss:
      return true
    }
  }

  public static func isPermanentWriteError(_ code: GRPCStatusCode) -> Bool {
    isPermanentError(code) && code != .aborted
  }
}
