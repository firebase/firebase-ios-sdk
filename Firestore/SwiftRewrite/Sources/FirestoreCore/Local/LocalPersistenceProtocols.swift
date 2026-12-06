// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/persistence.h, remote_document_cache.h, mutation_queue.h, target_cache.h
//   Android: firebase-firestore/.../local/Persistence.java, RemoteDocumentCache.java, TargetCache.java
//   Web:     packages/firestore/src/local/persistence.ts
// Swift divergence: synchronous protocols isolated to `FirestoreClient`'s serial actor executor.

import Foundation

/// Target metadata persisted in `targets` table (mirrors `local/target_data.h`).
public struct TargetData: Sendable, Equatable {
  public let target: Target
  public let targetID: Int32
  public let sequenceNumber: Int64
  public var snapshotVersion: SnapshotVersion
  public var lastLimboFreeSnapshotVersion: SnapshotVersion
  public var resumeToken: Data
  public var expectedCount: Int32?

  public init(
    target: Target,
    targetID: Int32,
    sequenceNumber: Int64 = 0,
    snapshotVersion: SnapshotVersion = .zero,
    lastLimboFreeSnapshotVersion: SnapshotVersion = .zero,
    resumeToken: Data = Data(),
    expectedCount: Int32? = nil
  ) {
    self.target = target
    self.targetID = targetID
    self.sequenceNumber = sequenceNumber
    self.snapshotVersion = snapshotVersion
    self.lastLimboFreeSnapshotVersion = lastLimboFreeSnapshotVersion
    self.resumeToken = resumeToken
    self.expectedCount = expectedCount
  }
}

/// Persistence cache interfaces mirroring Android `local/` (`RemoteDocumentCache`,
/// `DocumentOverlayCache`, `MutationQueue`, `TargetCache`, `IndexManager`).
protocol RemoteDocumentCache: AnyObject {
  func add(_ doc: MutableDocument, readTime: SnapshotVersion) throws
  func removeAll(_ keys: [DocumentKey]) throws
  func get(_ key: DocumentKey) throws -> MutableDocument
  func getAll(_ keys: [DocumentKey]) throws -> [DocumentKey: MutableDocument]
  func getAllMetadata(_ keys: [DocumentKey]) throws -> [DocumentKey: MutableDocument]
  func getDocumentsInCollection(_ path: ResourcePath, sinceReadTime: SnapshotVersion) throws -> [DocumentKey: MutableDocument]
  func getDocumentsInCollection(
    _ path: ResourcePath,
    sinceReadTime: SnapshotVersion,
    wirePredicate: WireFieldPredicate?
  ) throws -> [DocumentKey: MutableDocument]
  func getDocumentsInCollectionGroup(_ collectionGroup: String, sinceReadTime: SnapshotVersion) throws -> [DocumentKey: MutableDocument]
  func getDocumentsInCollectionGroup(
    _ collectionGroup: String,
    sinceReadTime: SnapshotVersion,
    wirePredicate: WireFieldPredicate?
  ) throws -> [DocumentKey: MutableDocument]
  func allKeys() throws -> [DocumentKey]
}

extension RemoteDocumentCache {
  func getAllMetadata(_ keys: [DocumentKey]) throws -> [DocumentKey: MutableDocument] {
    try getAll(keys)
  }
  func getDocumentsInCollection(
    _ path: ResourcePath,
    sinceReadTime: SnapshotVersion,
    wirePredicate: WireFieldPredicate?
  ) throws -> [DocumentKey: MutableDocument] {
    try getDocumentsInCollection(path, sinceReadTime: sinceReadTime)
  }

  func getDocumentsInCollectionGroup(
    _ collectionGroup: String,
    sinceReadTime: SnapshotVersion,
    wirePredicate: WireFieldPredicate?
  ) throws -> [DocumentKey: MutableDocument] {
    try getDocumentsInCollectionGroup(collectionGroup, sinceReadTime: sinceReadTime)
  }
}

protocol DocumentOverlayCache: AnyObject {
  func hasOverlays() throws -> Bool
  func getOverlay(for key: DocumentKey) throws -> Overlay?
  func getOverlays(for keys: [DocumentKey]) throws -> [DocumentKey: Overlay]
  func saveOverlays(largestBatchID: Int32, overlays: [DocumentKey: Mutation]) throws
  func removeOverlays(forBatchID batchID: Int32) throws
  func getOverlays(inCollection path: ResourcePath, sinceBatchID: Int32) throws -> [DocumentKey: Overlay]
  func getOverlays(inCollectionGroup group: String, sinceBatchID: Int32) throws -> [DocumentKey: Overlay]
}

protocol MutationQueue: AnyObject {
  func hasPendingMutations() throws -> Bool
  func addMutationBatch(localWriteTime: Timestamp, baseMutations: [Mutation], mutations: [Mutation]) throws -> MutationBatch
  func lookupMutationBatch(_ batchID: Int32) throws -> MutationBatch?
  func nextMutationBatch(after batchID: Int32) throws -> MutationBatch?
  func nextMutationBatches(after batchID: Int32, limit: Int) throws -> [MutationBatch]
  func highestPendingBatchID() throws -> Int32?
  func allMutationBatches() throws -> [MutationBatch]
  func allMutationBatchesAffecting(_ keys: Set<DocumentKey>) throws -> [MutationBatch]
  func removeMutationBatch(_ batch: MutationBatch) throws
  func highestAcknowledgedBatchID() throws -> Int32
  func acknowledgeBatch(_ batch: MutationBatch, streamToken: Data) throws
  func lastStreamToken() throws -> Data
  func setLastStreamToken(_ token: Data) throws
}

protocol TargetCache: AnyObject {
  func allocateTargetID() throws -> Int32
  func nextSequenceNumber() throws -> Int64
  func addTargetData(_ targetData: TargetData) throws
  func updateTargetData(_ targetData: TargetData) throws
  func removeTargetData(_ targetData: TargetData) throws
  func targetData(for target: Target) throws -> TargetData?
  func addMatchingKeys(_ keys: Set<DocumentKey>, forTargetID targetID: Int32) throws
  func removeMatchingKeys(_ keys: Set<DocumentKey>, forTargetID targetID: Int32) throws
  func removeMatchingKeys(forTargetID targetID: Int32) throws
  func matchingKeys(forTargetID targetID: Int32) throws -> Set<DocumentKey>
  func containsKey(_ key: DocumentKey) throws -> Bool
  func lastRemoteSnapshotVersion() throws -> SnapshotVersion
  func setLastRemoteSnapshotVersion(_ version: SnapshotVersion) throws
  func allTargetData() throws -> [TargetData]
}

protocol BundleCache: AnyObject {
  func bundleMetadata(forBundleID bundleID: String) throws -> BundleMetadata?
  func saveBundleMetadata(_ metadata: BundleMetadata) throws
  func namedQuery(forName name: String) throws -> NamedQuery?
  func saveNamedQuery(_ query: NamedQuery) throws
}

protocol PersistenceBackend: AnyObject {
  var remoteDocumentCache: any RemoteDocumentCache { get }
  var targetCache: any TargetCache { get }
  var bundleCache: any BundleCache { get }
  func mutationQueue(for user: User) -> any MutationQueue
  func overlayCache(for user: User) -> any DocumentOverlayCache
  func runTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T
  func runReadTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T
  func addFieldIndex(_ index: FieldIndex) throws
  func fieldIndexes(for collectionGroup: String) throws -> [FieldIndex]
  func updateIndexEntries(for docs: [MutableDocument], user: User) throws
  func documentsMatchingIndex(for target: Target, user: User) throws -> [DocumentKey]?
  func backfillIndexes(for user: User) throws -> Int
  func triggerLruGC(targetByteSize: Int64, activeTargets: Set<Int32>, pinnedKeys: Set<DocumentKey>) throws -> Int
  func close()
}
