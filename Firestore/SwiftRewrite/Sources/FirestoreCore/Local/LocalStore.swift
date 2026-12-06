// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/local_store.{h,cc}
//   Android: firebase-firestore/.../local/LocalStore.java
//   Web:     packages/firestore/src/local/local_store_impl.ts
// Swift divergence: synchronous actor-isolated class owned by `FirestoreClient` (running on
// `FirestoreWorkerExecutor`) so local transactions execute without async reentrancy hazards.

import Foundation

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

/// Core local store facade (owned inside `FirestoreClient`'s serial worker actor),
/// mirroring `local/local_store.cc` and Android `LocalStore.java`.
public final class LocalStore {
  public let persistence: SQLitePersistence?
  public let persistenceMode: PersistenceMode
  public private(set) var currentUser: User

  let backend: any PersistenceBackend
  let queryEngine: QueryEngine
  let lruGarbageCollector: LruGarbageCollector
  let indexBackfiller: IndexBackfiller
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
    self.lruGarbageCollector = LruGarbageCollector(backend: sqliteBackend)
    self.indexBackfiller = IndexBackfiller(backend: sqliteBackend)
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
    self.lruGarbageCollector = LruGarbageCollector(backend: memBackend)
    self.indexBackfiller = IndexBackfiller(backend: memBackend)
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

  var needsPinnedViewKeys: Bool {
    if case .memory(let eagerGC) = persistenceMode { return eagerGC }
    return false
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
      let existingDocs = try backend.remoteDocumentCache.getAllMetadata(keys)
      var changedKeys: Set<DocumentKey> = []
      changedKeys.reserveCapacity(documents.count)
      var existenceStateChanged: Set<DocumentKey> = []
      var syntheticRemoved: [DocumentKey: MutableDocument] = [:]
      var appliedDocs: [DocumentKey: MutableDocument] = [:]
      appliedDocs.reserveCapacity(documents.count)

      for doc in documents {
        let existing = existingDocs[doc.key]
        let existingFound = existing?.isFoundDocument ?? false
        if doc.isFoundDocument != existingFound {
          existenceStateChanged.insert(doc.key)
        }
        if doc.state == .noDocument && doc.version == .zero {
          try backend.remoteDocumentCache.removeAll([doc.key])
          changedKeys.insert(doc.key)
          syntheticRemoved[doc.key] = doc
          appliedDocs[doc.key] = MutableDocument(key: doc.key, state: .invalid)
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
            var stored = doc
            stored.readTime = readTime
            appliedDocs[doc.key] = stored
          }
        }
      }

      if snapshotVersion != .zero, snapshotVersion > (try backend.targetCache.lastRemoteSnapshotVersion()) {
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
      for (k, synth) in syntheticRemoved where result[k] == nil {
        result[k] = synth
      }
      if documents.count >= 100 {
        persistence?.scheduleTruncateCheckpointAfterCommit()
      }
      return result
    }
  }

  @discardableResult
  public func writeLocally(_ mutations: [Mutation], writeTime: Timestamp) throws -> Int32 {
    try writeLocallyReturningChanges(mutations, writeTime: writeTime).batchID
  }

  func writeLocallyReturningChanges(
    _ mutations: [Mutation],
    writeTime: Timestamp
  ) throws -> (batchID: Int32, updatedDocs: [DocumentKey: MutableDocument]) {
    try backend.runTransaction("writeLocally") {
      let (keys, keysNeedingState, needsBaseDocs) = classifyMutationsForWrite(mutations)
      var (localDocs, masks) = try localDocuments.loadLocalStateForWrite(keys: keysNeedingState)
      let baseMutations = needsBaseDocs ? computeBaseMutations(for: mutations, existingDocs: localDocs) : []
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
      if mutations.count >= 100 {
        persistence?.scheduleTruncateCheckpointAfterCommit()
      }
      return (batch.batchID, updated)
    }
  }

  /// Classifies a write batch into all touched keys, keys requiring prior remote/overlay state,
  /// and whether `baseMutations` must be computed for `.increment` transforms.
  private func classifyMutationsForWrite(
    _ mutations: [Mutation]
  ) -> (keys: Set<DocumentKey>, keysNeedingState: [DocumentKey], needsBaseDocs: Bool) {
    if mutations.count == 1, let only = mutations.first {
      let key = only.key
      switch only {
      case .set(_, _, .none, let transforms) where transforms.isEmpty:
        return ([key], [], false)
      case .delete(_, .none):
        return ([key], [], false)
      case .patch(_, _, _, _, let transforms):
        let hasIncrement = transforms.contains {
          if case .increment = $0.operation { return true }
          return false
        }
        return ([key], [key], hasIncrement)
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
      if !needsBaseDocs, case .patch(_, _, _, _, let transforms) = m {
        if transforms.contains(where: { if case .increment = $0.operation { return true }; return false }) {
          needsBaseDocs = true
        }
      }
    }

    var keysNeedingState: [DocumentKey] = []
    var seenNeedingState: Set<DocumentKey> = []
    for m in mutations {
      let k = m.key
      if keyCounts[k] == 1 {
        switch m {
        case .set(_, _, .none, let transforms) where transforms.isEmpty:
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

  private func computeBaseMutations(
    for mutations: [Mutation],
    existingDocs: [DocumentKey: MutableDocument]
  ) -> [Mutation] {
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
    return baseMutations
  }

  public func acknowledgeBatch(
    batchID: Int32,
    commitVersion: SnapshotVersion,
    mutationResults: [MutationResult] = [],
    pinnedViewKeys: Set<DocumentKey> = []
  ) throws {
    _ = try acknowledgeBatchReturningChanges(
      batchID: batchID,
      commitVersion: commitVersion,
      mutationResults: mutationResults,
      pinnedViewKeys: pinnedViewKeys
    )
  }

  func acknowledgeBatchReturningChanges(
    batchID: Int32,
    commitVersion: SnapshotVersion,
    mutationResults: [MutationResult] = [],
    pinnedViewKeys: Set<DocumentKey> = [],
    preloadedBatch: MutationBatch? = nil
  ) throws -> [DocumentKey: MutableDocument] {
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
        let rawRes = idx < mutationResults.count ? mutationResults[idx] : MutationResult(version: .zero)
        let ver = rawRes.version != .zero ? rawRes.version : commitVersion
        docVersions[m.key] = ver
        resolvedResults.append(MutationResult(version: ver, transformResults: rawRes.transformResults))
      }
      for key in keys {
        let existing = existingRemote[key]
        let existingValid = (existing != nil && existing!.state != .invalid)
        let existingVer = existingValid ? existing!.version : .zero
        let ackVer = docVersions[key] ?? commitVersion
        if !existingValid || existingVer < ackVer {
          var doc = existingValid ? existing! : MutableDocument(key: key, state: .noDocument, version: .zero)
          batch.applyToRemoteDocument(&doc, results: resolvedResults)
          doc.readTime = commitVersion
          try backend.remoteDocumentCache.add(doc, readTime: commitVersion)
          updatedRemote[key] = doc
        }
      }
      try mutationQueue.acknowledgeBatch(batch, streamToken: try mutationQueue.lastStreamToken())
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
        persistence?.scheduleTruncateCheckpointIfWALExceeds(bytes: 256 * 1024)
      }
      if !updated.isEmpty {
        try backend.updateIndexEntries(for: Array(updated.values), user: currentUser)
      }
      if case .memory(let eagerGC) = persistenceMode, eagerGC {
        try collectEagerOrphans(candidates: keys.subtracting(pinnedViewKeys))
      }
      return updated
    }
  }

  public func rejectBatch(batchID: Int32, pinnedViewKeys: Set<DocumentKey> = []) throws {
    _ = try rejectBatchReturningChanges(batchID: batchID, pinnedViewKeys: pinnedViewKeys)
  }

  func rejectBatchReturningChanges(
    batchID: Int32,
    pinnedViewKeys: Set<DocumentKey> = []
  ) throws -> [DocumentKey: MutableDocument] {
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
      if case .memory(let eagerGC) = persistenceMode, eagerGC {
        try collectEagerOrphans(candidates: keys.subtracting(pinnedViewKeys))
      }
      return updated
    }
  }

  func collectEagerOrphans(candidates: Set<DocumentKey>) throws {
    try lruGarbageCollector.collectEagerOrphans(candidates: candidates, mutationQueue: mutationQueue)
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

  public func executeQuery(_ query: Query, usePreviousResults: Bool = true) throws -> [MutableDocument] {
    try backend.runReadTransaction("executeQuery") {
      var lastLimboFreeVersion: SnapshotVersion = .zero
      var remoteKeys: Set<DocumentKey> = []
      if usePreviousResults,
        let targetData = try backend.targetCache.targetData(for: query.toTarget()),
        targetData.lastLimboFreeSnapshotVersion != .zero
      {
        lastLimboFreeVersion = targetData.lastLimboFreeSnapshotVersion
        remoteKeys = try backend.targetCache.matchingKeys(forTargetID: targetData.targetID)
      }
      return try queryEngine.getDocumentsMatchingQuery(
        query,
        lastLimboFreeSnapshotVersion: lastLimboFreeVersion,
        remoteKeys: remoteKeys,
        localDocuments: localDocuments,
        user: currentUser
      )
    }
  }

  public func queryCanonicalID(_ query: Query) throws -> String {
    query.canonicalID
  }

  public func addCompositeIndex(_ index: FieldIndex) throws {
    try backend.addFieldIndex(index)
  }

  public func backfillIndexes() throws -> Int {
    try indexBackfiller.backfill(for: currentUser)
  }

  public func triggerLruGC(targetByteSize: Int64, activeTargets: Set<Int32> = []) throws -> Int {
    try lruGarbageCollector.collect(
      targetByteSize: targetByteSize,
      activeTargets: activeTargets,
      mutationQueue: mutationQueue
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

      let existingDocs = try backend.remoteDocumentCache.getAllMetadata(Array(keys))
      var changedKeys: Set<DocumentKey> = []
      for doc in documents {
        let existing = existingDocs[doc.key]
        let existingValid = (existing != nil && existing!.state != .invalid)
        if !existingValid || doc.version >= existing!.version {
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
        updated.lastLimboFreeSnapshotVersion = namedQuery.readTime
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
