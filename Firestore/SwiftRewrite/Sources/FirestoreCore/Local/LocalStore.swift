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
//   C++:     Firestore/core/src/local/local_store.{h,cc}
//   Android: firebase-firestore/.../local/LocalStore.java
//   Web:     packages/firestore/src/local/local_store_impl.ts
// Swift divergence: synchronous actor-isolated class owned by `FirestoreClient` (running on
// `FirestoreWorkerExecutor`) so local transactions execute without async reentrancy hazards.

import Foundation

/// Core local store facade (owned inside `FirestoreClient`'s serial worker actor),
/// mirroring `local/local_store.cc` and Android `LocalStore.java`.
public final class LocalStore {
  /// Minimum elapsed seconds between resume-token-only target persists (`ShouldPersistTargetData`).
  private static let resumeTokenMaxAgeSeconds: Int64 = 5 * 60

  /// Backing SQLite persistence handle, or `nil` in memory-only mode.
  public let persistence: SQLitePersistence?
  /// Configured persistence mode for this local store.
  public let persistenceMode: PersistenceMode
  /// Configured cache byte threshold (`-1` disables LRU garbage collection).
  public let cacheSizeBytes: Int64
  /// Derived LRU garbage collection parameters.
  public let lruParams: LruParams
  /// Currently active authenticated or unauthenticated user.
  public private(set) var currentUser: User

  private let persistenceStore: any Persistence
  private let queryEngine = QueryEngine()
  private let lruGarbageCollector: LruGarbageCollector
  private let indexBackfiller: IndexBackfiller
  private let localViewReferences = ReferenceSet()
  private var queryDataByTarget: [Int32: TargetData] = [:]
  private var mutationQueue: any MutationQueue
  private var overlayCache: any DocumentOverlayCache
  private var indexManager: any IndexManager
  private var localDocuments: LocalDocumentsView

  /// Creates a SQLite-backed `LocalStore` for `databaseID` and `initialUser`.
  public init(persistence: SQLitePersistence,
              initialUser: User,
              databaseID: DatabaseID,
              cacheSizeBytes: Int64 = LruParams.defaultCacheSizeBytes) {
    self.persistence = persistence
    persistenceMode = persistence.fileURL.map { .sqlite(fileURL: $0) } ?? .memory(eagerGC: false)
    self.cacheSizeBytes = cacheSizeBytes
    lruParams = LruParams(minBytesThreshold: cacheSizeBytes)
    currentUser = initialUser
    let serializer = FirestoreSerializer(databaseID: databaseID)
    let sqliteBackend = SQLitePersistenceBackend(sqlite: persistence, serializer: serializer)
    sqliteBackend.referenceDelegate.setInMemoryPins(localViewReferences)
    persistenceStore = sqliteBackend
    lruGarbageCollector = LruGarbageCollector(persistence: sqliteBackend)
    indexBackfiller = IndexBackfiller(persistence: sqliteBackend)
    let mq = sqliteBackend.mutationQueue(for: initialUser)
    let ov = sqliteBackend.overlayCache(for: initialUser)
    let im = sqliteBackend.indexManager(for: initialUser)
    mutationQueue = mq
    overlayCache = ov
    indexManager = im
    localDocuments = LocalDocumentsView(
      remoteDocumentCache: sqliteBackend.remoteDocumentCache,
      mutationQueue: mq,
      overlayCache: ov
    )
  }

  /// Creates an in-memory `LocalStore` with either eager or LRU garbage collection.
  public init(memoryEagerGC: Bool,
              initialUser: User,
              cacheSizeBytes: Int64 = LruParams.defaultCacheSizeBytes) {
    persistence = nil
    persistenceMode = .memory(eagerGC: memoryEagerGC)
    self.cacheSizeBytes = cacheSizeBytes
    lruParams = LruParams(minBytesThreshold: cacheSizeBytes)
    currentUser = initialUser
    let memPersistence = MemoryPersistence(eagerGC: memoryEagerGC)
    memPersistence.referenceDelegate.setInMemoryPins(localViewReferences)
    persistenceStore = memPersistence
    lruGarbageCollector = LruGarbageCollector(persistence: memPersistence)
    indexBackfiller = IndexBackfiller(persistence: memPersistence)
    let mq = memPersistence.mutationQueue(for: initialUser)
    let ov = memPersistence.overlayCache(for: initialUser)
    let im = memPersistence.indexManager(for: initialUser)
    mutationQueue = mq
    overlayCache = ov
    indexManager = im
    localDocuments = LocalDocumentsView(
      remoteDocumentCache: memPersistence.remoteDocumentCache,
      mutationQueue: mq,
      overlayCache: ov
    )
  }

  var hasSQLitePersistence: Bool {
    persistence != nil
  }

  var hasLruGarbageCollector: Bool {
    persistenceStore.referenceDelegate is any LruDelegate
  }

  func installSQLTrace(_ callback: (@Sendable (String) -> Void)?) {
    persistence?.installSQLTrace(callback)
  }

  /// Runs `block` inside an atomic persistence write transaction (or nested savepoint).
  public func runTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    try persistenceStore.runTransaction(label, block)
  }

  // MARK: - Target & View Reference Lifecycle

  /// Allocates or reuses a cached `TargetData` record for `target` and tracks it as active.
  public func allocateTarget(_ target: Target) throws -> TargetData {
    try persistenceStore.runTransaction("allocateTarget") {
      let seq = persistenceStore.referenceDelegate.currentSequenceNumber
      let effectiveSeq = try seq >= 0 ? seq : (persistenceStore.targetCache.nextSequenceNumber())
      let resolved: TargetData
      if let persisted = try persistenceStore.targetCache.targetData(for: target) {
        let refreshed = TargetData(
          target: persisted.target,
          targetID: persisted.targetID,
          sequenceNumber: effectiveSeq,
          snapshotVersion: persisted.snapshotVersion,
          lastLimboFreeSnapshotVersion: persisted.lastLimboFreeSnapshotVersion,
          resumeToken: persisted.resumeToken,
          expectedCount: persisted.expectedCount
        )
        try persistenceStore.targetCache.updateTargetData(refreshed)
        resolved = refreshed
      } else {
        let newTID = try persistenceStore.targetCache.allocateTargetID()
        let created = TargetData(target: target, targetID: newTID, sequenceNumber: effectiveSeq)
        try persistenceStore.targetCache.addTargetData(created)
        resolved = created
      }
      queryDataByTarget[resolved.targetID] = resolved
      return resolved
    }
  }

  /// Releases an active target by ID, dropping its in-memory view pins and delegating removal or
  /// LRU sequence-number update to `ReferenceDelegate` (mirrors `LocalStore.releaseTarget`).
  public func releaseTarget(_ targetID: Int32, fallbackTargetData: TargetData? = nil) throws {
    try persistenceStore.runTransaction("releaseTarget") {
      let removedRefs = localViewReferences.removeReferences(forTargetID: targetID)
      for key in removedRefs {
        try persistenceStore.referenceDelegate.removeReference(key)
      }
      if let td = queryDataByTarget.removeValue(forKey: targetID) ?? fallbackTargetData {
        try persistenceStore.referenceDelegate.removeTarget(td)
      }
    }
  }

  /// Records view document additions/removals in `ReferenceSet`, updates `ReferenceDelegate`
  /// sentinels/orphans, and advances `lastLimboFreeSnapshotVersion` for synced views
  /// (mirrors `LocalStore.notifyLocalViewChanges`).
  @discardableResult
  public func notifyLocalViewChanges(_ viewChanges: [LocalViewChanges]) throws
    -> [Int32: TargetData] {
    guard !viewChanges.isEmpty else { return [:] }
    return try persistenceStore.runTransaction("notifyLocalViewChanges") {
      var updatedTargets: [Int32: TargetData] = [:]
      for vc in viewChanges {
        if !vc.addedKeys.isEmpty {
          localViewReferences.addReferences(vc.addedKeys, forTargetID: vc.targetID)
          for key in vc.addedKeys {
            try persistenceStore.referenceDelegate.addReference(key)
          }
        }
        if !vc.removedKeys.isEmpty {
          localViewReferences.removeReferences(vc.removedKeys, forTargetID: vc.targetID)
          for key in vc.removedKeys {
            try persistenceStore.referenceDelegate.removeReference(key)
          }
        }
        if !vc.fromCache,
           let oldTD = queryDataByTarget[vc.targetID],
           oldTD.snapshotVersion != .zero,
           oldTD.snapshotVersion > oldTD.lastLimboFreeSnapshotVersion {
          var newTD = oldTD
          newTD.lastLimboFreeSnapshotVersion = oldTD.snapshotVersion
          queryDataByTarget[vc.targetID] = newTD
          updatedTargets[vc.targetID] = newTD
          if Self.shouldPersistTargetData(old: oldTD, new: newTD, change: nil) {
            try persistenceStore.targetCache.updateTargetData(newTD)
          }
        }
      }
      return updatedTargets
    }
  }

  /// Updates an active target's in-memory `TargetData` when reset after an existence filter
  /// mismatch or bundle load.
  func setActiveTargetData(_ targetData: TargetData) {
    queryDataByTarget[targetData.targetID] = targetData
  }

  /// Notifies `ReferenceDelegate` when a limbo document transitions in or out of limbo.
  func updateLimboDocument(_ key: DocumentKey) throws {
    try persistenceStore.runTransaction("updateLimboDocument") {
      try persistenceStore.referenceDelegate.updateLimboDocument(key)
    }
  }

  /// Returns cached remote document keys associated with `targetID`.
  public func getRemoteDocumentKeys(forTarget targetID: Int32) throws -> Set<DocumentKey> {
    try persistenceStore.targetCache.matchingKeys(forTargetID: targetID)
  }

  /// Returns the latest consistent Watch snapshot version persisted in `target_globals`.
  public func getLastRemoteSnapshotVersion() throws -> SnapshotVersion {
    try persistenceStore.targetCache.lastRemoteSnapshotVersion()
  }

  /// Applies a full `RemoteEvent` atomically: updates target matching keys and metadata (using the
  /// 300-second `shouldPersistTargetData` heuristic), updates limbo document references, applies
  /// remote document updates, advances `lastRemoteSnapshotVersion`, and updates composite indexes.
  func applyRemoteEvent(_ remoteEvent: RemoteEvent) throws -> (
    changedDocs: [DocumentKey: MutableDocument],
    updatedTargets: [Int32: TargetData]
  ) {
    let version = remoteEvent.snapshotVersion
    return try persistenceStore.runTransaction("applyRemoteEvent") {
      var updatedTargets: [Int32: TargetData] = [:]
      let affectedTargetIDs = Set(remoteEvent.targetChanges.keys)
        .union(remoteEvent.targetMismatches)
      let seq = persistenceStore.referenceDelegate.currentSequenceNumber

      for tid in affectedTargetIDs {
        guard let oldTD = queryDataByTarget[tid] else { continue }
        let tc = remoteEvent.targetChanges[tid]
        if let tc {
          try persistenceStore.targetCache.removeMatchingKeys(
            tc.removedDocuments,
            forTargetID: tid
          )
          try persistenceStore.targetCache.addMatchingKeys(tc.addedDocuments, forTargetID: tid)
        }
        var newTD = TargetData(
          target: oldTD.target,
          targetID: oldTD.targetID,
          sequenceNumber: seq >= 0 ? seq : oldTD.sequenceNumber,
          snapshotVersion: oldTD.snapshotVersion,
          lastLimboFreeSnapshotVersion: oldTD.lastLimboFreeSnapshotVersion,
          resumeToken: oldTD.resumeToken,
          expectedCount: oldTD.expectedCount
        )
        let isMismatch = remoteEvent.targetMismatches.contains(tid)
        if isMismatch {
          newTD.resumeToken = Data()
          newTD.snapshotVersion = .zero
          newTD.lastLimboFreeSnapshotVersion = .zero
          newTD.expectedCount = nil
        } else if let tc, !tc.resumeToken.isEmpty {
          newTD.resumeToken = tc.resumeToken
          if version > newTD.snapshotVersion {
            newTD.snapshotVersion = version
          }
        }
        queryDataByTarget[tid] = newTD
        updatedTargets[tid] = newTD

        if isMismatch || Self.shouldPersistTargetData(old: oldTD, new: newTD, change: tc) {
          try persistenceStore.targetCache.updateTargetData(newTD)
        }
      }

      for key in remoteEvent.resolvedLimboDocuments {
        try persistenceStore.referenceDelegate.updateLimboDocument(key)
      }

      let changedDocs: [DocumentKey: MutableDocument]
      if !remoteEvent.documentUpdates.isEmpty {
        changedDocs = try applyRemoteDocumentsInCurrentTransaction(
          Array(remoteEvent.documentUpdates.values),
          snapshotVersion: version
        )
      } else {
        if version != .zero {
          let lastVer = try persistenceStore.targetCache.lastRemoteSnapshotVersion()
          if version > lastVer {
            try persistenceStore.targetCache.setLastRemoteSnapshotVersion(version)
          }
        }
        changedDocs = [:]
      }
      return (changedDocs, updatedTargets)
    }
  }

  /// Mirrors `LocalStore::ShouldPersistTargetData` (`local_store.cc:403-439`): skips persisting
  /// resume-token-only heartbeat updates for 5 minutes when no documents changed.
  static func shouldPersistTargetData(old: TargetData,
                                      new: TargetData,
                                      change: TargetChange?) -> Bool {
    if old.resumeToken.isEmpty { return true }
    let snapDelta = new.snapshotVersion.seconds - old.snapshotVersion.seconds
    if snapDelta >= resumeTokenMaxAgeSeconds { return true }
    let limboDelta =
      new.lastLimboFreeSnapshotVersion.seconds - old.lastLimboFreeSnapshotVersion.seconds
    if old.lastLimboFreeSnapshotVersion == .zero && new.lastLimboFreeSnapshotVersion != .zero {
      return true
    }
    if limboDelta >= resumeTokenMaxAgeSeconds { return true }
    if let change {
      let changes =
        change.addedDocuments.count + change.modifiedDocuments.count + change.removedDocuments.count
      if changes > 0 { return true }
    }
    return false
  }

  // MARK: - Document Reads & Mutation Queue Accessors

  /// Reads the local view of a single document (remote base + active user's overlay).
  public func readDocument(_ key: DocumentKey) throws -> MutableDocument {
    try localDocuments.getDocument(key)
  }

  /// Reads the local view of multiple documents (remote base + active user's overlays).
  public func readDocuments(_ keys: [DocumentKey]) throws -> [DocumentKey: MutableDocument] {
    try localDocuments.getDocuments(keys)
  }

  /// Returns whether the active user has any unacknowledged local mutation batches.
  public func hasPendingMutations() throws -> Bool {
    try mutationQueue.hasPendingMutations()
  }

  /// Returns the highest pending mutation batch ID for the active user, or `nil` when empty.
  public func getHighestUnacknowledgedBatchID() throws -> Int32? {
    try mutationQueue.highestPendingBatchID()
  }

  /// Returns the highest server-acknowledged mutation batch ID for the active user.
  public func getHighestAcknowledgedBatchID() throws -> Int32 {
    try mutationQueue.highestAcknowledgedBatchID()
  }

  /// Returns up to `limit` pending mutation batches after `batchID` for the active user.
  public func getNextMutationBatches(after batchID: Int32, limit: Int) throws -> [MutationBatch] {
    try mutationQueue.nextMutationBatches(after: batchID, limit: limit)
  }

  /// Looks up a pending mutation batch by ID for the active user.
  public func lookupMutationBatch(_ batchID: Int32) throws -> MutationBatch? {
    try mutationQueue.lookupMutationBatch(batchID)
  }

  /// Returns the last recorded Write stream token for the active user.
  public func getLastStreamToken() throws -> Data {
    try mutationQueue.lastStreamToken()
  }

  /// Persists the Write stream token for the active user inside a transaction.
  public func setLastStreamToken(_ token: Data) throws {
    try persistenceStore.runTransaction("setLastStreamToken") {
      try mutationQueue.setLastStreamToken(token)
    }
  }

  /// Returns the last persisted backend session token from `GlobalsCache`.
  public func getSessionToken() throws -> Data {
    try persistenceStore.globalsCache.getSessionToken()
  }

  /// Persists the backend session token in `GlobalsCache`.
  public func setSessionToken(_ token: Data) throws {
    try persistenceStore.runTransaction("setSessionToken") {
      try persistenceStore.globalsCache.setSessionToken(token)
    }
  }

  // MARK: - Remote Document Application

  /// Shared document-change population helper mirroring `LocalStore::PopulateDocumentChanges`
  /// (`local_store.cc:726-781`), enforcing version monotonicity, removing `.noDocument(.zero)`
  /// entries, and recording LRU sentinel sequence numbers for stored documents.
  private func populateDocumentChanges(_ documents: [MutableDocument],
                                       snapshotVersion: SnapshotVersion,
                                       useDocumentReadTimeFallback: Bool) throws -> (
    changedKeys: Set<DocumentKey>,
    existenceStateChanged: Set<DocumentKey>,
    syntheticRemoved: [DocumentKey: MutableDocument],
    appliedDocs: [DocumentKey: MutableDocument]
  ) {
    let keys = Array(Set(documents.map(\.key)))
    var existingDocs = try persistenceStore.remoteDocumentCache.getAllMetadata(keys)
    var changedKeys: Set<DocumentKey> = []
    changedKeys.reserveCapacity(documents.count)
    var existenceStateChanged: Set<DocumentKey> = []
    var syntheticRemoved: [DocumentKey: MutableDocument] = [:]
    var appliedDocs: [DocumentKey: MutableDocument] = [:]
    appliedDocs.reserveCapacity(documents.count)
    var storedKeys: [DocumentKey] = []
    storedKeys.reserveCapacity(documents.count)
    var removedZeroKeys: [DocumentKey] = []

    for doc in documents {
      let validExisting = existingDocs[doc.key].flatMap { $0.state != .invalid ? $0 : nil }
      let existingFound = validExisting?.isFoundDocument ?? false
      if doc.isFoundDocument != existingFound {
        existenceStateChanged.insert(doc.key)
      }
      if doc.state == .noDocument, doc.version == .zero {
        try persistenceStore.remoteDocumentCache.removeAll([doc.key])
        existingDocs.removeValue(forKey: doc.key)
        changedKeys.insert(doc.key)
        syntheticRemoved[doc.key] = doc
        appliedDocs[doc.key] = MutableDocument(key: doc.key, state: .invalid)
        removedZeroKeys.append(doc.key)
      } else {
        let shouldUpdate: Bool
        if let existing = validExisting {
          let existingPending = existing.hasLocalMutations || existing.hasCommittedMutations
          shouldUpdate =
            doc.version > existing.version
              || (doc.version == existing.version && existingPending)
        } else {
          shouldUpdate = true
        }
        if shouldUpdate {
          let readTime: SnapshotVersion
          if snapshotVersion != .zero {
            readTime = snapshotVersion
          } else if useDocumentReadTimeFallback {
            readTime = doc.readTime != .zero ? doc.readTime : doc.version
          } else {
            readTime = doc.readTime
          }
          try persistenceStore.remoteDocumentCache.add(doc, readTime: readTime)
          changedKeys.insert(doc.key)
          storedKeys.append(doc.key)
          var stored = doc
          stored.readTime = readTime
          existingDocs[doc.key] = stored
          appliedDocs[doc.key] = stored
        }
      }
    }

    if !removedZeroKeys.isEmpty {
      try persistenceStore.referenceDelegate.removeDocumentSentinels(removedZeroKeys)
    }
    if !storedKeys.isEmpty {
      try persistenceStore.referenceDelegate.markDocumentKeys(storedKeys)
    }
    return (changedKeys, existenceStateChanged, syntheticRemoved, appliedDocs)
  }

  private func applyRemoteDocumentsInCurrentTransaction(_ documents: [MutableDocument],
                                                        snapshotVersion: SnapshotVersion) throws
    -> [DocumentKey: MutableDocument] {
    let (changedKeys, existenceStateChanged, syntheticRemoved, appliedDocs) =
      try populateDocumentChanges(
        documents,
        snapshotVersion: snapshotVersion,
        useDocumentReadTimeFallback: false
      )

    if snapshotVersion != .zero,
       try snapshotVersion > (persistenceStore.targetCache.lastRemoteSnapshotVersion()) {
      try persistenceStore.targetCache.setLastRemoteSnapshotVersion(snapshotVersion)
    }

    let updated: [DocumentKey: MutableDocument]
    if try !overlayCache.hasOverlays() && !mutationQueue.hasPendingMutations() {
      updated = appliedDocs
    } else {
      updated = try localDocuments.getLocalViewOfDocuments(
        changedKeys: changedKeys,
        existenceStateChanged: existenceStateChanged
      )
    }
    if !updated.isEmpty {
      try indexManager.updateIndexEntries(for: Array(updated.values))
    }
    var result = updated
    for (k, synth) in syntheticRemoved where result[k] == nil || result[k]?.state == .invalid {
      result[k] = synth
    }
    if documents.count >= 100 {
      persistence?.schedulePassiveCheckpointAfterCommit()
    }
    return result
  }

  /// Applies remote document updates with `local_store.cc:726-781` (`PopulateDocumentChanges`)
  /// version-monotonicity guards, returning the resulting local view for all touched keys.
  @discardableResult
  public func applyRemoteDocuments(_ documents: [MutableDocument],
                                   snapshotVersion: SnapshotVersion) throws
    -> [DocumentKey: MutableDocument] {
    try persistenceStore.runTransaction("applyRemoteDocuments") {
      try applyRemoteDocumentsInCurrentTransaction(documents, snapshotVersion: snapshotVersion)
    }
  }

  // MARK: - Local Mutations

  /// Writes a non-empty batch of user mutations locally, updating overlays and composite indexes.
  @discardableResult
  public func writeLocally(_ mutations: [Mutation], writeTime: Timestamp) throws -> Int32 {
    try writeLocallyReturningChanges(mutations, writeTime: writeTime).batchID
  }

  func writeLocallyReturningChanges(_ mutations: [Mutation],
                                    writeTime: Timestamp) throws -> (batchID: Int32, updatedDocs: [
    DocumentKey: MutableDocument
  ]) {
    guard !mutations.isEmpty else {
      throw EngineError.invalidArgument("writeLocally requires at least one mutation")
    }
    return try persistenceStore.runTransaction("writeLocally") {
      let (keys, keysNeedingState, needsBaseDocs) = classifyMutationsForWrite(mutations)
      var (localDocs, masks) = try localDocuments.loadLocalStateForWrite(keys: keysNeedingState)
      let baseMutations = needsBaseDocs ? computeBaseMutations(
        for: mutations,
        existingDocs: localDocs
      ) : []
      let batch = try mutationQueue.addMutationBatch(
        localWriteTime: writeTime,
        baseMutations: baseMutations,
        mutations: mutations
      )
      let updated = try localDocuments.applyNewBatchAndSaveOverlays(
        batch,
        keys: keys,
        docs: &localDocs,
        masks: &masks
      )
      if !updated.isEmpty {
        try indexManager.updateIndexEntries(for: Array(updated.values))
      }
      try persistenceStore.referenceDelegate.markDocumentKeys(Array(keys))
      if mutations.count >= 100 {
        persistence?.schedulePassiveCheckpointAfterCommit()
      }
      return (batch.batchID, updated)
    }
  }

  private static func hasIncrementTransform(_ transforms: [FieldTransform]) -> Bool {
    transforms.contains {
      if case .increment = $0.operation { return true }
      return false
    }
  }

  /// Classifies a write batch into all touched keys, keys requiring prior remote/overlay state,
  /// and whether `baseMutations` must be computed for `.increment` transforms.
  private func classifyMutationsForWrite(_ mutations: [Mutation])
    -> (keys: Set<DocumentKey>, keysNeedingState: [
      DocumentKey
    ], needsBaseDocs: Bool) {
    if mutations.count == 1, let only = mutations.first {
      let key = only.key
      switch only {
      case let .set(_, _, .none, transforms) where transforms.isEmpty:
        return ([key], [], false)
      case .delete(_, .none):
        return ([key], [], false)
      case let .set(_, _, _, transforms), let .patch(_, _, _, _, transforms):
        return ([key], [key], Self.hasIncrementTransform(transforms))
      default:
        return ([key], [key], false)
      }
    }

    var keys: Set<DocumentKey> = []
    keys.reserveCapacity(mutations.count)
    var keyCounts: [DocumentKey: Int] = [:]
    keyCounts.reserveCapacity(mutations.count)
    var needsBaseDocs = false
    var hasDuplicates = false

    for m in mutations {
      let k = m.key
      keys.insert(k)
      let nextCount = (keyCounts[k] ?? 0) + 1
      keyCounts[k] = nextCount
      if nextCount > 1 { hasDuplicates = true }
      if !needsBaseDocs {
        switch m {
        case let .set(_, _, _, transforms), let .patch(_, _, _, _, transforms):
          if Self.hasIncrementTransform(transforms) {
            needsBaseDocs = true
          }
        default:
          break
        }
      }
    }

    var keysNeedingState: [DocumentKey] = []
    var seenNeedingState: Set<DocumentKey> = []
    for m in mutations {
      let k = m.key
      if keyCounts[k] == 1 {
        switch m {
        case let .set(_, _, .none, transforms) where transforms.isEmpty:
          continue
        case .delete(_, .none):
          continue
        default:
          break
        }
      }
      if !hasDuplicates || seenNeedingState.insert(k).inserted {
        keysNeedingState.append(k)
      }
    }
    return (keys, keysNeedingState, needsBaseDocs)
  }

  private func computeBaseMutations(for mutations: [Mutation],
                                    existingDocs: [DocumentKey: MutableDocument]) -> [Mutation] {
    var baseMutations: [Mutation] = []
    for m in mutations {
      let key: DocumentKey
      let transforms: [FieldTransform]
      switch m {
      case let .patch(k, _, _, _, t) where !t.isEmpty:
        key = k
        transforms = t
      case let .set(k, _, _, t) where !t.isEmpty:
        key = k
        transforms = t
      default:
        continue
      }
      var baseObj = ObjectValue()
      var baseMask: Set<FieldPath> = []
      for ft in transforms {
        guard case .increment = ft.operation else { continue }
        if let cur = existingDocs[key]?.data.value(for: ft.fieldPath) {
          switch cur {
          case .integer, .double:
            baseObj.set(cur, at: ft.fieldPath)
          default:
            if cur.decimal128String != nil {
              baseObj.set(cur, at: ft.fieldPath)
            } else {
              baseObj.set(.integer(0), at: ft.fieldPath)
            }
          }
        } else {
          baseObj.set(.integer(0), at: ft.fieldPath)
        }
        baseMask.insert(ft.fieldPath)
      }
      if !baseMask.isEmpty {
        baseMutations.append(
          .patch(
            key: key,
            data: baseObj,
            mask: baseMask,
            precondition: .exists(true),
            transforms: []
          )
        )
      }
    }
    return baseMutations
  }

  /// Acknowledges a server-committed mutation batch, updating remote documents, overlays, and
  /// optionally persisting `streamToken` atomically inside the acknowledgement transaction.
  public func acknowledgeBatch(batchID: Int32,
                               commitVersion: SnapshotVersion,
                               mutationResults: [MutationResult] = [],
                               pinnedViewKeys: Set<DocumentKey> = [],
                               streamToken: Data? = nil) throws {
    _ = try acknowledgeBatchReturningChanges(
      batchID: batchID,
      commitVersion: commitVersion,
      mutationResults: mutationResults,
      pinnedViewKeys: pinnedViewKeys,
      streamToken: streamToken
    )
  }

  func acknowledgeBatchReturningChanges(batchID: Int32,
                                        commitVersion: SnapshotVersion,
                                        mutationResults: [MutationResult] = [],
                                        pinnedViewKeys: Set<DocumentKey> = [],
                                        preloadedBatch: MutationBatch? = nil,
                                        streamToken: Data? = nil) throws
    -> [DocumentKey: MutableDocument] {
    try persistenceStore.runTransaction("acknowledgeBatch") {
      guard let batch = try preloadedBatch ?? mutationQueue.lookupMutationBatch(batchID) else {
        return [:]
      }
      let keys = batch.keys
      let existingRemote = try persistenceStore.remoteDocumentCache.getAll(Array(keys))
      var updatedRemote = existingRemote
      var docVersions: [DocumentKey: SnapshotVersion] = [:]
      var resolvedResults: [MutationResult] = []
      resolvedResults.reserveCapacity(batch.mutations.count)
      for (idx, m) in batch.mutations.enumerated() {
        let rawRes = idx < mutationResults
          .count ? mutationResults[idx] : MutationResult(version: .zero)
        let ver = rawRes.version != .zero ? rawRes.version : commitVersion
        docVersions[m.key] = ver
        resolvedResults.append(MutationResult(
          version: ver,
          transformResults: rawRes.transformResults
        ))
      }
      for key in keys {
        let validExisting = existingRemote[key].flatMap { $0.state != .invalid ? $0 : nil }
        let existingVer = validExisting?.version ?? .zero
        let ackVer = docVersions[key] ?? commitVersion
        if validExisting == nil || existingVer < ackVer {
          var doc = validExisting ?? MutableDocument(key: key, state: .invalid, version: .zero)
          batch.applyToRemoteDocument(&doc, results: resolvedResults)
          if doc.state != .invalid {
            doc.readTime = commitVersion
            try persistenceStore.remoteDocumentCache.add(doc, readTime: commitVersion)
            updatedRemote[key] = doc
          }
        }
      }
      let tokenToPersist = try streamToken ?? mutationQueue.lastStreamToken()
      try mutationQueue.acknowledgeBatch(batch, streamToken: tokenToPersist)
      try mutationQueue.removeMutationBatch(batch)
      try overlayCache.removeOverlays(forBatchID: batchID)
      let updated: [DocumentKey: MutableDocument]
      if try mutationQueue.hasPendingMutations() {
        updated = try localDocuments.recalculateAndSaveOverlays(
          for: keys,
          preloadedRemoteDocs: updatedRemote
        )
      } else {
        updated = updatedRemote
        persistence?.schedulePassiveCheckpointIfWALExceeds(bytes: 256 * 1024)
      }
      if !updated.isEmpty {
        try indexManager.updateIndexEntries(for: Array(updated.values))
      }
      for key in keys {
        if pinnedViewKeys.contains(key) {
          try persistenceStore.referenceDelegate.addReference(key)
        } else {
          try persistenceStore.referenceDelegate.removeMutationReference(key)
        }
      }
      return updated
    }
  }

  /// Removes a server-rejected mutation batch and recalculates local overlays for affected keys.
  public func rejectBatch(batchID: Int32, pinnedViewKeys: Set<DocumentKey> = []) throws {
    _ = try rejectBatchReturningChanges(batchID: batchID, pinnedViewKeys: pinnedViewKeys)
  }

  func rejectBatchReturningChanges(batchID: Int32,
                                   pinnedViewKeys: Set<DocumentKey> = []) throws
    -> [DocumentKey: MutableDocument] {
    try persistenceStore.runTransaction("rejectBatch") {
      guard let batch = try mutationQueue.lookupMutationBatch(batchID) else {
        return [:]
      }
      let keys = batch.keys
      try mutationQueue.removeMutationBatch(batch)
      try overlayCache.removeOverlays(forBatchID: batchID)
      let updated = try localDocuments.recalculateAndSaveOverlays(for: keys)
      if !updated.isEmpty {
        try indexManager.updateIndexEntries(for: Array(updated.values))
      }
      for key in keys {
        if pinnedViewKeys.contains(key) {
          try persistenceStore.referenceDelegate.addReference(key)
        } else {
          try persistenceStore.referenceDelegate.removeMutationReference(key)
        }
      }
      return updated
    }
  }

  /// Switches the active user's mutation queue, overlay cache, `IndexManager`, and
  /// `LocalDocumentsView`, returning the updated local view of all documents whose pending
  /// mutations differed between the previous and new users (mirrors `LocalStore.handleUserChange`).
  @discardableResult
  public func handleUserChange(_ user: User) throws -> [DocumentKey: MutableDocument] {
    let previousKeys = try Set(mutationQueue.allMutationBatches().flatMap(\.keys))
    currentUser = user
    let mq = persistenceStore.mutationQueue(for: user)
    let ov = persistenceStore.overlayCache(for: user)
    let im = persistenceStore.indexManager(for: user)
    im.setIndexAutoCreationEnabled(queryEngine.indexAutoCreationEnabled)
    mutationQueue = mq
    overlayCache = ov
    indexManager = im
    localDocuments = LocalDocumentsView(
      remoteDocumentCache: persistenceStore.remoteDocumentCache,
      mutationQueue: mq,
      overlayCache: ov
    )
    let newKeys = try Set(mutationQueue.allMutationBatches().flatMap(\.keys))
    let affected = previousKeys.union(newKeys)
    guard !affected.isEmpty else { return [:] }
    return try localDocuments.getDocuments(Array(affected))
  }

  // MARK: - Queries & Composite Indexes

  /// Executes `query` locally using composite indexes, incremental remote keys (preferring live
  /// `activeTargetData` when provided), or a full collection scan.
  public func executeQuery(_ query: Query,
                           usePreviousResults: Bool = true,
                           activeTargetData: TargetData? = nil) throws -> [MutableDocument] {
    var autoCreateTarget: Target?
    let results: [MutableDocument] = try persistenceStore.runReadTransaction("executeQuery") {
      var lastLimboFreeVersion: SnapshotVersion = .zero
      var remoteKeys: Set<DocumentKey> = []
      if usePreviousResults {
        let resolvedTD: TargetData?
        if let activeTargetData {
          resolvedTD = activeTargetData
        } else {
          resolvedTD = try persistenceStore.targetCache.targetData(for: query.toTarget())
        }
        if let targetData = resolvedTD, targetData.lastLimboFreeSnapshotVersion != .zero {
          lastLimboFreeVersion = targetData.lastLimboFreeSnapshotVersion
          remoteKeys = try persistenceStore.targetCache
            .matchingKeys(forTargetID: targetData.targetID)
        }
      }
      return try queryEngine.getDocumentsMatchingQuery(
        query,
        lastLimboFreeSnapshotVersion: lastLimboFreeVersion,
        remoteKeys: remoteKeys,
        localDocuments: localDocuments,
        indexManager: indexManager,
        autoCreateTarget: &autoCreateTarget
      )
    }
    if let target = autoCreateTarget {
      try persistenceStore.runTransaction("createTargetIndexes") {
        try indexManager.createTargetIndexes(for: target)
      }
    }
    return results
  }

  /// Returns the canonical target identifier string for `query`.
  public func queryCanonicalID(_ query: Query) throws -> String {
    query.canonicalID
  }

  /// Registers a composite `FieldIndex` configuration in persistence.
  public func addCompositeIndex(_ index: FieldIndex) throws {
    try indexManager.addFieldIndex(index)
  }

  /// Replaces all configured composite `FieldIndex` definitions in persistence.
  public func configureCompositeIndexes(_ indexes: [FieldIndex]) throws {
    try indexManager.configureFieldIndexes(indexes)
  }

  /// Removes all configured composite `FieldIndex` definitions and entries from persistence.
  public func deleteAllCompositeIndexes() throws {
    try indexManager.deleteAllFieldIndexes()
  }

  /// Controls whether local persistent cache index auto-creation is enabled.
  public func setIndexAutoCreationEnabled(_ enabled: Bool) {
    queryEngine.indexAutoCreationEnabled = enabled
    indexManager.setIndexAutoCreationEnabled(enabled)
  }

  /// Backfills composite index entries and `index_state` watermarks for the active user.
  public func backfillIndexes() throws -> Int {
    try indexBackfiller.backfill(for: currentUser)
  }

  // MARK: - Garbage Collection

  /// Runs LRU garbage collection with an explicit `targetByteSize` threshold (`-1` is a no-op).
  public func triggerLruGC(targetByteSize: Int64,
                           activeTargets: Set<Int32> = [],
                           pinnedDocumentKeys: Set<DocumentKey> = []) throws -> Int {
    try lruGarbageCollector.collect(
      targetByteSize: targetByteSize,
      activeTargets: activeTargets,
      pinnedDocumentKeys: pinnedDocumentKeys,
      mutationQueue: mutationQueue
    )
  }

  /// Runs scheduled LRU garbage collection using this store's configured `lruParams`.
  public func triggerScheduledLruGC(activeTargets: Set<Int32> = [],
                                    pinnedDocumentKeys: Set<DocumentKey> = []) throws -> Int {
    try lruGarbageCollector.collect(
      params: lruParams,
      activeTargets: activeTargets,
      pinnedDocumentKeys: pinnedDocumentKeys,
      mutationQueue: mutationQueue
    )
  }

  // MARK: - Bundle & NamedQuery Persistence (mirrors local_store.cc:595-680)

  /// Returns `true` if a bundle with the same ID and an equal or newer create time is already
  /// stored.
  public func hasNewerBundle(_ metadata: BundleMetadata) throws -> Bool {
    guard let existing = try persistenceStore.bundleCache.bundleMetadata(
      forBundleID: metadata.bundleID
    ) else {
      return false
    }
    return existing.createTime >= metadata.createTime
  }

  /// Persists bundle metadata in `bundles`.
  public func saveBundle(_ metadata: BundleMetadata) throws {
    try persistenceStore.runTransaction("saveBundle") {
      try persistenceStore.bundleCache.saveBundleMetadata(metadata)
    }
  }

  /// Saves only the `NamedQuery` record in `bundleCache` without altering cached target state.
  func saveNamedQueryMetadata(_ namedQuery: NamedQuery) throws {
    try persistenceStore.runTransaction("saveNamedQueryMetadata") {
      try persistenceStore.bundleCache.saveNamedQuery(namedQuery)
    }
  }

  /// Applies bundled documents with version monotonicity guards, pinning only existing `.found`
  /// documents to the bundle umbrella target and preserving existing non-patch overlays.
  @discardableResult
  public func applyBundledDocuments(_ documents: [MutableDocument],
                                    bundleID: String) throws -> [DocumentKey: MutableDocument] {
    try persistenceStore.runTransaction("applyBundledDocuments") {
      let umbrellaTarget = Target(path: ResourcePath(["__bundle__", "docs", bundleID]))
      let seq = persistenceStore.referenceDelegate.currentSequenceNumber
      let effectiveSeq = try seq >= 0 ? seq : (persistenceStore.targetCache.nextSequenceNumber())
      let umbrellaTD: TargetData
      if let existing = try persistenceStore.targetCache.targetData(for: umbrellaTarget) {
        let refreshed = TargetData(
          target: existing.target,
          targetID: existing.targetID,
          sequenceNumber: effectiveSeq,
          snapshotVersion: existing.snapshotVersion,
          lastLimboFreeSnapshotVersion: existing.lastLimboFreeSnapshotVersion,
          resumeToken: existing.resumeToken,
          expectedCount: existing.expectedCount
        )
        try persistenceStore.targetCache.updateTargetData(refreshed)
        umbrellaTD = refreshed
      } else {
        let tid = try persistenceStore.targetCache.allocateTargetID()
        let created = TargetData(
          target: umbrellaTarget,
          targetID: tid,
          sequenceNumber: effectiveSeq
        )
        try persistenceStore.targetCache.addTargetData(created)
        umbrellaTD = created
      }

      let foundKeys = Set(documents.filter(\.isFoundDocument).map(\.key))
      try persistenceStore.targetCache.removeMatchingKeys(forTargetID: umbrellaTD.targetID)
      if !foundKeys.isEmpty {
        try persistenceStore.targetCache.addMatchingKeys(
          foundKeys,
          forTargetID: umbrellaTD.targetID
        )
      }

      let (changedKeys, existenceStateChanged, _, _) = try populateDocumentChanges(
        documents,
        snapshotVersion: .zero,
        useDocumentReadTimeFallback: true
      )
      let updated = try localDocuments.getLocalViewOfDocuments(
        changedKeys: changedKeys,
        existenceStateChanged: existenceStateChanged
      )
      if !updated.isEmpty {
        try indexManager.updateIndexEntries(for: Array(updated.values))
      }
      return updated
    }
  }

  /// Persists a bundled named query and updates its cached target metadata and matching keys.
  public func saveNamedQuery(_ namedQuery: NamedQuery, matchingKeys: Set<DocumentKey>) throws {
    _ = try saveNamedQueryReturningTargetData(namedQuery, matchingKeys: matchingKeys)
  }

  /// Persists a bundled named query and returns its resulting `TargetData` so callers can
  /// synchronize any active in-memory listener target state.
  func saveNamedQueryReturningTargetData(_ namedQuery: NamedQuery,
                                         matchingKeys: Set<DocumentKey>) throws -> TargetData {
    try persistenceStore.runTransaction("saveNamedQuery") {
      let target = namedQuery.bundledQuery.target
      let seq = persistenceStore.referenceDelegate.currentSequenceNumber
      let effectiveSeq = try seq >= 0 ? seq : (persistenceStore.targetCache.nextSequenceNumber())
      var resolved: TargetData
      if let cached = try persistenceStore.targetCache.targetData(for: target) {
        resolved = TargetData(
          target: cached.target,
          targetID: cached.targetID,
          sequenceNumber: effectiveSeq,
          snapshotVersion: cached.snapshotVersion,
          lastLimboFreeSnapshotVersion: cached.lastLimboFreeSnapshotVersion,
          resumeToken: cached.resumeToken,
          expectedCount: cached.expectedCount
        )
        if namedQuery.readTime > resolved.snapshotVersion {
          resolved.resumeToken = Data()
          resolved.snapshotVersion = namedQuery.readTime
          try persistenceStore.targetCache.updateTargetData(resolved)
          try persistenceStore.targetCache.removeMatchingKeys(forTargetID: resolved.targetID)
          try persistenceStore.targetCache.addMatchingKeys(
            matchingKeys,
            forTargetID: resolved.targetID
          )
        } else {
          try persistenceStore.targetCache.updateTargetData(resolved)
        }
      } else {
        let tid = try persistenceStore.targetCache.allocateTargetID()
        var created = TargetData(target: target, targetID: tid, sequenceNumber: effectiveSeq)
        if namedQuery.readTime > created.snapshotVersion {
          created.resumeToken = Data()
          created.snapshotVersion = namedQuery.readTime
        }
        try persistenceStore.targetCache.addTargetData(created)
        if namedQuery.readTime > .zero && !matchingKeys.isEmpty {
          try persistenceStore.targetCache.addMatchingKeys(
            matchingKeys,
            forTargetID: created.targetID
          )
        }
        resolved = created
      }
      try persistenceStore.bundleCache.saveNamedQuery(namedQuery)
      return resolved
    }
  }

  /// Loads a previously persisted bundled `NamedQuery` by name.
  public func namedQuery(named name: String) throws -> NamedQuery? {
    try persistenceStore.bundleCache.namedQuery(forName: name)
  }

  /// Closes the underlying persistence backend and releases cached resources.
  public func close() {
    localViewReferences.removeAllReferences()
    queryDataByTarget.removeAll(keepingCapacity: false)
    persistenceStore.close()
  }

  // MARK: - Internal Testing Inspection Hooks

  /// Exposes low-level cache inspection solely for `@testable import FirestoreCore` unit tests.
  func testingTargetData(for target: Target) throws -> TargetData? {
    try persistenceStore.targetCache.targetData(for: target)
  }

  func testingAllTargetData() throws -> [TargetData] {
    try persistenceStore.targetCache.allTargetData()
  }

  func testingAllRemoteDocumentKeys() throws -> [DocumentKey] {
    try persistenceStore.remoteDocumentCache.allKeys()
  }

  func testingRemoteDocument(_ key: DocumentKey) throws -> MutableDocument {
    try persistenceStore.remoteDocumentCache.get(key)
  }

  func testingAddRemoteDocument(_ doc: MutableDocument, readTime: SnapshotVersion) throws {
    try persistenceStore.remoteDocumentCache.add(doc, readTime: readTime)
  }

  func testingAddTargetData(_ targetData: TargetData, matchingKeys: Set<DocumentKey> = []) throws {
    try persistenceStore.runTransaction("testingAddTargetData") {
      try persistenceStore.targetCache.addTargetData(targetData)
      if !matchingKeys.isEmpty {
        try persistenceStore.targetCache.addMatchingKeys(
          matchingKeys,
          forTargetID: targetData.targetID
        )
      }
    }
  }

  func testingAllocateTargetID() throws -> Int32 {
    try persistenceStore.targetCache.allocateTargetID()
  }

  func testingNextSequenceNumber() throws -> Int64 {
    try persistenceStore.targetCache.nextSequenceNumber()
  }

  func testingFieldIndexes(for collectionGroup: String) throws -> [FieldIndex] {
    try indexManager.fieldIndexes(for: collectionGroup)
  }

  func testingIndexType(for target: Target) throws -> IndexType {
    try indexManager.indexType(for: target)
  }

  func testingIndexOffset(for target: Target) throws -> IndexOffset? {
    try indexManager.indexOffset(for: target)
  }

  func testingDocumentsMatchingIndex(for target: Target) throws -> [DocumentKey]? {
    try indexManager.documentsMatchingIndex(for: target)
  }

  func testingTriggerLruGC(params: LruParams,
                           activeTargets: Set<Int32> = [],
                           pinnedKeys: Set<DocumentKey> = []) throws -> Int {
    try lruGarbageCollector.collect(
      params: params,
      activeTargets: activeTargets,
      pinnedDocumentKeys: pinnedKeys,
      mutationQueue: mutationQueue
    )
  }

  func testingAllMutationBatches() throws -> [MutationBatch] {
    try mutationQueue.allMutationBatches()
  }

  func testingOverlay(for key: DocumentKey) throws -> Overlay? {
    try overlayCache.getOverlay(for: key)
  }

  func testingRemoteDocuments(inCollection path: ResourcePath,
                              sinceReadTime: SnapshotVersion) throws
    -> [DocumentKey: MutableDocument] {
    try persistenceStore.remoteDocumentCache.getDocumentsInCollection(
      path,
      sinceReadTime: sinceReadTime
    )
  }

  func testingRemoteDocuments(inCollectionGroup group: String,
                              sinceReadTime: SnapshotVersion) throws
    -> [DocumentKey: MutableDocument] {
    try persistenceStore.remoteDocumentCache.getDocumentsInCollectionGroup(
      group,
      sinceReadTime: sinceReadTime
    )
  }
}
