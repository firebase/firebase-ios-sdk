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

/// A single field ordering or array-contains segment in a local composite `FieldIndex`.
public struct FieldIndexSegment: Sendable, Equatable, Hashable {
  /// Sort direction or array membership indexing mode for a field segment.
  public enum Kind: String, Sendable, Equatable, Hashable {
    case ascending
    case descending
    case contains
  }

  /// Field path indexed by this segment.
  public let fieldPath: FieldPath
  /// Ordering or array-contains mode for this segment.
  public let kind: Kind

  /// Creates a `FieldIndexSegment` for `fieldPath` and `kind`.
  public init(fieldPath: FieldPath, kind: Kind) {
    self.fieldPath = fieldPath
    self.kind = kind
  }
}

/// Composite index configuration persisted in `index_configuration`.
public struct FieldIndex: Sendable, Equatable, Hashable {
  /// Locally assigned index identifier (`-1` prior to persistence).
  public let indexID: Int32
  /// Collection group indexed by this configuration.
  public let collectionGroup: String
  /// Ordered list of indexed field segments.
  public let segments: [FieldIndexSegment]

  /// Creates a `FieldIndex` definition for `collectionGroup` and `segments`.
  public init(indexID: Int32 = -1, collectionGroup: String, segments: [FieldIndexSegment]) {
    self.indexID = indexID
    self.collectionGroup = collectionGroup
    self.segments = segments
  }
}

/// Core local store facade (owned inside `FirestoreClient`'s serial worker actor),
/// mirroring `local/local_store.cc` and Android `LocalStore.java`.
public final class LocalStore {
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

  let backend: any PersistenceBackend
  let queryEngine: QueryEngine
  let lruGarbageCollector: LruGarbageCollector
  let indexBackfiller: IndexBackfiller
  private(set) var mutationQueue: any MutationQueue
  private(set) var overlayCache: any DocumentOverlayCache
  private(set) var localDocuments: LocalDocumentsView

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
    backend = sqliteBackend
    queryEngine = QueryEngine(backend: sqliteBackend)
    lruGarbageCollector = LruGarbageCollector(backend: sqliteBackend)
    indexBackfiller = IndexBackfiller(backend: sqliteBackend)
    let mq = sqliteBackend.mutationQueue(for: initialUser)
    let ov = sqliteBackend.overlayCache(for: initialUser)
    mutationQueue = mq
    overlayCache = ov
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
    let memBackend = MemoryPersistence(eagerGC: memoryEagerGC)
    backend = memBackend
    queryEngine = QueryEngine(backend: memBackend)
    lruGarbageCollector = LruGarbageCollector(backend: memBackend)
    indexBackfiller = IndexBackfiller(backend: memBackend)
    let mq = memBackend.mutationQueue(for: initialUser)
    let ov = memBackend.overlayCache(for: initialUser)
    mutationQueue = mq
    overlayCache = ov
    localDocuments = LocalDocumentsView(
      remoteDocumentCache: memBackend.remoteDocumentCache,
      mutationQueue: mq,
      overlayCache: ov
    )
  }

  var needsPinnedViewKeys: Bool {
    if case let .memory(eagerGC) = persistenceMode { return eagerGC }
    return false
  }

  /// Runs `block` inside an atomic persistence write transaction (or nested savepoint).
  public func runTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    try backend.runTransaction(label, block)
  }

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
    var existingDocs = try backend.remoteDocumentCache.getAllMetadata(keys)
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
        try backend.remoteDocumentCache.removeAll([doc.key])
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
          try backend.remoteDocumentCache.add(doc, readTime: readTime)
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
      try backend.removeDocumentSentinels(for: removedZeroKeys)
    }
    if !storedKeys.isEmpty {
      try backend.touchDocumentKeys(storedKeys)
    }
    return (changedKeys, existenceStateChanged, syntheticRemoved, appliedDocs)
  }

  /// Applies remote document updates with `local_store.cc:726-781` (`PopulateDocumentChanges`)
  /// version-monotonicity guards, returning the resulting local view for all touched keys.
  @discardableResult
  public func applyRemoteDocuments(_ documents: [MutableDocument],
                                   snapshotVersion: SnapshotVersion) throws
    -> [DocumentKey: MutableDocument] {
    try backend.runTransaction("applyRemoteDocuments") {
      let (changedKeys, existenceStateChanged, syntheticRemoved, appliedDocs) =
        try populateDocumentChanges(
          documents,
          snapshotVersion: snapshotVersion,
          useDocumentReadTimeFallback: false
        )

      if snapshotVersion != .zero,
         try snapshotVersion > (backend.targetCache.lastRemoteSnapshotVersion()) {
        try backend.targetCache.setLastRemoteSnapshotVersion(snapshotVersion)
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
        try backend.updateIndexEntries(for: Array(updated.values), user: currentUser)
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
  }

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
    return try backend.runTransaction("writeLocally") {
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
        try backend.updateIndexEntries(for: Array(updated.values), user: currentUser)
      }
      try backend.touchDocumentKeys(Array(keys))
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
    try backend.runTransaction("acknowledgeBatch") {
      guard let batch = try preloadedBatch ?? mutationQueue.lookupMutationBatch(batchID) else {
        return [:]
      }
      let keys = batch.keys
      let existingRemote = try backend.remoteDocumentCache.getAll(Array(keys))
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
            try backend.remoteDocumentCache.add(doc, readTime: commitVersion)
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
        try backend.updateIndexEntries(for: Array(updated.values), user: currentUser)
      }
      try backend.touchDocumentKeys(Array(keys))
      if case let .memory(eagerGC) = persistenceMode, eagerGC {
        try collectEagerOrphans(candidates: keys.subtracting(pinnedViewKeys))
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
    try backend.runTransaction("rejectBatch") {
      guard let batch = try mutationQueue.lookupMutationBatch(batchID) else {
        return [:]
      }
      let keys = batch.keys
      try mutationQueue.removeMutationBatch(batch)
      try overlayCache.removeOverlays(forBatchID: batchID)
      let updated = try localDocuments.recalculateAndSaveOverlays(for: keys)
      if !updated.isEmpty {
        try backend.updateIndexEntries(for: Array(updated.values), user: currentUser)
      }
      try backend.touchDocumentKeys(Array(keys))
      if case let .memory(eagerGC) = persistenceMode, eagerGC {
        try collectEagerOrphans(candidates: keys.subtracting(pinnedViewKeys))
      }
      return updated
    }
  }

  func collectEagerOrphans(candidates: Set<DocumentKey>) throws {
    try lruGarbageCollector.collectEagerOrphans(
      candidates: candidates,
      mutationQueue: mutationQueue
    )
  }

  /// Switches the active user's mutation queue, overlay cache, and `LocalDocumentsView`.
  public func handleUserChange(_ user: User) throws {
    currentUser = user
    let mq = backend.mutationQueue(for: user)
    let ov = backend.overlayCache(for: user)
    mutationQueue = mq
    overlayCache = ov
    localDocuments = LocalDocumentsView(
      remoteDocumentCache: backend.remoteDocumentCache,
      mutationQueue: mq,
      overlayCache: ov
    )
  }

  /// Executes `query` locally using composite indexes, incremental remote keys (preferring live
  /// `activeTargetData` when provided), or a full collection scan.
  public func executeQuery(_ query: Query,
                           usePreviousResults: Bool = true,
                           activeTargetData: TargetData? = nil) throws -> [MutableDocument] {
    var autoCreateTarget: Target?
    let results: [MutableDocument] = try backend.runReadTransaction("executeQuery") {
      var lastLimboFreeVersion: SnapshotVersion = .zero
      var remoteKeys: Set<DocumentKey> = []
      if usePreviousResults {
        let resolvedTD: TargetData?
        if let activeTargetData {
          resolvedTD = activeTargetData
        } else {
          resolvedTD = try backend.targetCache.targetData(for: query.toTarget())
        }
        if let targetData = resolvedTD, targetData.lastLimboFreeSnapshotVersion != .zero {
          lastLimboFreeVersion = targetData.lastLimboFreeSnapshotVersion
          remoteKeys = try backend.targetCache.matchingKeys(forTargetID: targetData.targetID)
        }
      }
      return try queryEngine.getDocumentsMatchingQuery(
        query,
        lastLimboFreeSnapshotVersion: lastLimboFreeVersion,
        remoteKeys: remoteKeys,
        localDocuments: localDocuments,
        user: currentUser,
        autoCreateTarget: &autoCreateTarget
      )
    }
    if let target = autoCreateTarget {
      try backend.createTargetIndexes(for: target)
    }
    return results
  }

  /// Returns the canonical target identifier string for `query`.
  public func queryCanonicalID(_ query: Query) throws -> String {
    query.canonicalID
  }

  /// Registers a composite `FieldIndex` configuration in persistence.
  public func addCompositeIndex(_ index: FieldIndex) throws {
    try backend.addFieldIndex(index)
  }

  /// Replaces all configured composite `FieldIndex` definitions in persistence.
  public func configureCompositeIndexes(_ indexes: [FieldIndex]) throws {
    try backend.configureFieldIndexes(indexes)
  }

  /// Removes all configured composite `FieldIndex` definitions and entries from persistence.
  public func deleteAllCompositeIndexes() throws {
    try backend.deleteAllFieldIndexes()
  }

  /// Controls whether local persistent cache index auto-creation is enabled.
  public func setIndexAutoCreationEnabled(_ enabled: Bool) {
    queryEngine.indexAutoCreationEnabled = enabled
    backend.setIndexAutoCreationEnabled(enabled)
  }

  /// Backfills composite index entries and `index_state` watermarks for the active user.
  public func backfillIndexes() throws -> Int {
    try indexBackfiller.backfill(for: currentUser)
  }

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
    guard let existing = try backend.bundleCache.bundleMetadata(forBundleID: metadata.bundleID)
    else {
      return false
    }
    return existing.createTime >= metadata.createTime
  }

  /// Persists bundle metadata in `bundles`.
  public func saveBundle(_ metadata: BundleMetadata) throws {
    try backend.runTransaction("saveBundle") {
      try backend.bundleCache.saveBundleMetadata(metadata)
    }
  }

  /// Applies bundled documents with version monotonicity guards, pinning only existing `.found`
  /// documents to the bundle umbrella target and preserving existing non-patch overlays.
  @discardableResult
  public func applyBundledDocuments(_ documents: [MutableDocument],
                                    bundleID: String) throws -> [DocumentKey: MutableDocument] {
    try backend.runTransaction("applyBundledDocuments") {
      let umbrellaTarget = Target(path: ResourcePath(["__bundle__", "docs", bundleID]))
      let seq = try backend.targetCache.nextSequenceNumber()
      let umbrellaTD: TargetData
      if let existing = try backend.targetCache.targetData(for: umbrellaTarget) {
        let refreshed = TargetData(
          target: existing.target,
          targetID: existing.targetID,
          sequenceNumber: seq,
          snapshotVersion: existing.snapshotVersion,
          lastLimboFreeSnapshotVersion: existing.lastLimboFreeSnapshotVersion,
          resumeToken: existing.resumeToken,
          expectedCount: existing.expectedCount
        )
        try backend.targetCache.updateTargetData(refreshed)
        umbrellaTD = refreshed
      } else {
        let tid = try backend.targetCache.allocateTargetID()
        let created = TargetData(target: umbrellaTarget, targetID: tid, sequenceNumber: seq)
        try backend.targetCache.addTargetData(created)
        umbrellaTD = created
      }

      let foundKeys = Set(documents.filter(\.isFoundDocument).map(\.key))
      try backend.targetCache.removeMatchingKeys(forTargetID: umbrellaTD.targetID)
      if !foundKeys.isEmpty {
        try backend.targetCache.addMatchingKeys(foundKeys, forTargetID: umbrellaTD.targetID)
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
        try backend.updateIndexEntries(for: Array(updated.values), user: currentUser)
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
    try backend.runTransaction("saveNamedQuery") {
      let target = namedQuery.bundledQuery.target
      let seq = try backend.targetCache.nextSequenceNumber()
      var resolved: TargetData
      if let cached = try backend.targetCache.targetData(for: target) {
        resolved = TargetData(
          target: cached.target,
          targetID: cached.targetID,
          sequenceNumber: seq,
          snapshotVersion: cached.snapshotVersion,
          lastLimboFreeSnapshotVersion: cached.lastLimboFreeSnapshotVersion,
          resumeToken: cached.resumeToken,
          expectedCount: cached.expectedCount
        )
        if namedQuery.readTime > resolved.snapshotVersion {
          resolved.resumeToken = Data()
          resolved.snapshotVersion = namedQuery.readTime
          try backend.targetCache.updateTargetData(resolved)
          try backend.targetCache.removeMatchingKeys(forTargetID: resolved.targetID)
          try backend.targetCache.addMatchingKeys(matchingKeys, forTargetID: resolved.targetID)
        } else {
          try backend.targetCache.updateTargetData(resolved)
        }
      } else {
        let tid = try backend.targetCache.allocateTargetID()
        var created = TargetData(target: target, targetID: tid, sequenceNumber: seq)
        if namedQuery.readTime > created.snapshotVersion {
          created.resumeToken = Data()
          created.snapshotVersion = namedQuery.readTime
        }
        try backend.targetCache.addTargetData(created)
        if namedQuery.readTime > .zero && !matchingKeys.isEmpty {
          try backend.targetCache.addMatchingKeys(matchingKeys, forTargetID: created.targetID)
        }
        resolved = created
      }
      try backend.bundleCache.saveNamedQuery(namedQuery)
      return resolved
    }
  }

  /// Loads a previously persisted bundled `NamedQuery` by name.
  public func namedQuery(named name: String) throws -> NamedQuery? {
    try backend.bundleCache.namedQuery(forName: name)
  }

  /// Closes the underlying persistence backend and releases cached resources.
  public func close() {
    backend.close()
  }
}
