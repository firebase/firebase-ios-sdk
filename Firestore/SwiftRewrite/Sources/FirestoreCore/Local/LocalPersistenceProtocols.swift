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
//   C++:     Firestore/core/src/local/persistence.h, remote_document_cache.h,
//            mutation_queue.h, target_cache.h, index_manager.h
//   Android: firebase-firestore/.../local/Persistence.java, RemoteDocumentCache.java,
//            TargetCache.java, IndexManager.java
//   Web:     packages/firestore/src/local/persistence.ts
// Swift divergence: synchronous protocols isolated to `FirestoreClient`'s serial actor executor.

import Foundation

/// Target metadata persisted in `targets` table (mirrors `local/target_data.h`).
public struct TargetData: Sendable, Equatable {
  /// The normalized query target associated with this entry.
  public let target: Target
  /// The locally allocated even target identifier.
  public let targetID: Int32
  /// The monotonic LRU listen sequence number for this target.
  public let sequenceNumber: Int64
  /// The latest Watch snapshot version observed for this target.
  public var snapshotVersion: SnapshotVersion
  /// The latest synced snapshot version where this target had zero limbo documents.
  public var lastLimboFreeSnapshotVersion: SnapshotVersion
  /// The opaque Watch stream resume token for incremental target resumption.
  public var resumeToken: Data
  /// Optional expected document count sent when resuming via `read_time`.
  public var expectedCount: Int32?

  /// Creates a `TargetData` record for local target persistence and Watch tracking.
  public init(target: Target,
              targetID: Int32,
              sequenceNumber: Int64 = 0,
              snapshotVersion: SnapshotVersion = .zero,
              lastLimboFreeSnapshotVersion: SnapshotVersion = .zero,
              resumeToken: Data = Data(),
              expectedCount: Int32? = nil) {
    self.target = target
    self.targetID = targetID
    self.sequenceNumber = sequenceNumber
    self.snapshotVersion = snapshotVersion
    self.lastLimboFreeSnapshotVersion = lastLimboFreeSnapshotVersion
    self.resumeToken = resumeToken
    self.expectedCount = expectedCount
  }
}

/// Wrapper enforcing exact `Target` equality including raw UTF-8 `collectionGroup` bytes
/// so NFD and NFC strings and type-colliding `canonicalID` values remain distinct map keys.
struct ExactTargetKey: Hashable {
  let target: Target

  static func == (lhs: ExactTargetKey, rhs: ExactTargetKey) -> Bool {
    guard lhs.target == rhs.target else { return false }
    switch (lhs.target.collectionGroup, rhs.target.collectionGroup) {
    case (nil, nil):
      return true
    case let (a?, b?):
      return FirestoreCompare.utf8Equal(a, b)
    default:
      return false
    }
  }

  func hash(into hasher: inout Hasher) {
    target.hash(into: &hasher)
  }
}

/// Classifies how completely a composite `FieldIndex` covers a `Target`
/// (mirrors `IndexManager::IndexType` in C++/Android/Web).
enum IndexType: Sendable, Equatable {
  /// No configured index can serve the target.
  case none
  /// An index covers a prefix of the target's filters or ordering, so results must be
  /// re-filtered and sorted in memory without SQL `LIMIT` pushdown.
  case partial
  /// An index covers every filter and explicit ordering segment of the target in order.
  case full
}

/// Tracks the highest `(readTime, documentKey, largestBatchID)` processed by a composite index
/// for a given user (`index_state`), matching Android `FieldIndex.IndexOffset`.
struct IndexOffset: Sendable, Equatable, Comparable {
  let readTime: SnapshotVersion
  let documentKey: DocumentKey
  let largestBatchID: Int32

  static let none = IndexOffset(
    readTime: .zero,
    documentKey: DocumentKey(path: ResourcePath([])),
    largestBatchID: -1
  )

  static func < (lhs: IndexOffset, rhs: IndexOffset) -> Bool {
    if lhs.readTime != rhs.readTime { return lhs.readTime < rhs.readTime }
    if lhs.documentKey != rhs.documentKey { return lhs.documentKey < rhs.documentKey }
    return lhs.largestBatchID < rhs.largestBatchID
  }
}

/// Per-collection-group composite index backfill metadata consumed by `IndexBackfiller`.
struct IndexGroupBackfillState {
  let group: String
  let indexes: [FieldIndex]
  let offset: IndexOffset
  let allHaveState: Bool
  let minSequenceNumber: Int64
}

/// Tracks per-query document read counts for index auto-creation heuristics, mirroring
/// Android `local/QueryContext.java` and C++ `local/query_context.h`.
final class QueryContext {
  private(set) var documentReadCount: Int = 0

  func incrementDocumentReadCount(by delta: Int = 1) {
    documentReadCount += delta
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
  func getDocumentsInCollection(_ path: ResourcePath,
                                sinceReadTime: SnapshotVersion) throws
    -> [DocumentKey: MutableDocument]
  func getDocumentsInCollectionGroup(_ collectionGroup: String,
                                     sinceReadTime: SnapshotVersion) throws
    -> [DocumentKey: MutableDocument]
  func getDocumentsInCollectionGroup(_ collectionGroup: String,
                                     after offset: IndexOffset,
                                     limit: Int,
                                     includeTombstones: Bool) throws
    -> [DocumentKey: MutableDocument]
  func getDocumentsMatchingQuery(_ query: Query,
                                 offset: IndexOffset,
                                 context: QueryContext?) throws
    -> [DocumentKey: MutableDocument]
  func allKeys() throws -> [DocumentKey]
}

extension RemoteDocumentCache {
  func getAllMetadata(_ keys: [DocumentKey]) throws -> [DocumentKey: MutableDocument] {
    try getAll(keys)
  }

  func getDocumentsInCollectionGroup(_ collectionGroup: String,
                                     after offset: IndexOffset,
                                     limit: Int,
                                     includeTombstones: Bool) throws
    -> [DocumentKey: MutableDocument] {
    _ = includeTombstones
    guard limit > 0 else { return [:] }
    let docs = try getDocumentsInCollectionGroup(collectionGroup, sinceReadTime: offset.readTime)
    let sorted = docs.values.sorted { lhs, rhs in
      if lhs.readTime != rhs.readTime { return lhs.readTime < rhs.readTime }
      return lhs.key < rhs.key
    }
    var out: [DocumentKey: MutableDocument] = [:]
    for doc in sorted {
      if doc.readTime == offset.readTime, doc.key <= offset.documentKey { continue }
      out[doc.key] = doc
      if out.count >= limit { break }
    }
    return out
  }

  func getDocumentsMatchingQuery(_ query: Query,
                                 offset: IndexOffset,
                                 context: QueryContext?) throws
    -> [DocumentKey: MutableDocument] {
    let docs: [DocumentKey: MutableDocument]
    if let cg = query.collectionGroup {
      docs = try getDocumentsInCollectionGroup(cg, sinceReadTime: offset.readTime)
    } else {
      docs = try getDocumentsInCollection(query.path, sinceReadTime: offset.readTime)
    }
    context?.incrementDocumentReadCount(by: docs.count)
    return docs
  }
}

protocol DocumentOverlayCache: AnyObject {
  func hasOverlays() throws -> Bool
  func getOverlay(for key: DocumentKey) throws -> Overlay?
  func getOverlays(for keys: [DocumentKey]) throws -> [DocumentKey: Overlay]
  func saveOverlays(largestBatchID: Int32, overlays: [DocumentKey: Mutation]) throws
  func removeOverlays(forBatchID batchID: Int32) throws
  func removeOverlays(for keys: Set<DocumentKey>) throws
  func getOverlays(inCollection path: ResourcePath, sinceBatchID: Int32) throws
    -> [DocumentKey: Overlay]
  func getOverlays(inCollectionGroup group: String, sinceBatchID: Int32) throws
    -> [DocumentKey: Overlay]
  func getOverlays(inCollectionGroup group: String,
                   sinceBatchID: Int32,
                   count: Int) throws -> [DocumentKey: Overlay]
}

extension DocumentOverlayCache {
  func getOverlays(inCollectionGroup group: String,
                   sinceBatchID: Int32,
                   count: Int) throws -> [DocumentKey: Overlay] {
    guard count > 0 else { return [:] }
    let all = try getOverlays(inCollectionGroup: group, sinceBatchID: sinceBatchID)
    guard all.count > count else { return all }
    let sorted = all.sorted { lhs, rhs in
      if lhs.value.largestBatchID != rhs.value.largestBatchID {
        return lhs.value.largestBatchID < rhs.value.largestBatchID
      }
      return lhs.key < rhs.key
    }
    var out: [DocumentKey: Overlay] = [:]
    var lastBatchID: Int32?
    for (idx, entry) in sorted.enumerated() {
      if idx < count {
        out[entry.key] = entry.value
        lastBatchID = entry.value.largestBatchID
      } else if entry.value.largestBatchID == lastBatchID {
        out[entry.key] = entry.value
      } else {
        break
      }
    }
    return out
  }
}

protocol MutationQueue: AnyObject {
  func hasPendingMutations() throws -> Bool
  func addMutationBatch(localWriteTime: Timestamp,
                        baseMutations: [Mutation],
                        mutations: [Mutation]) throws -> MutationBatch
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

/// Per-user composite index manager mirroring Android `IndexManager.java` and C++
/// `local/index_manager.h`.
protocol IndexManager: AnyObject {
  func addFieldIndex(_ index: FieldIndex) throws
  func configureFieldIndexes(_ indexes: [FieldIndex]) throws
  func deleteAllFieldIndexes() throws
  func setIndexAutoCreationEnabled(_ enabled: Bool)
  func createTargetIndexes(for target: Target) throws
  func fieldIndexes(for collectionGroup: String) throws -> [FieldIndex]
  func configuredCollectionGroups() throws -> [String]
  func groupBackfillState(for collectionGroup: String) throws -> IndexGroupBackfillState?
  func updateIndexState(for indexID: Int32, offset: IndexOffset) throws
  func updateIndexEntries(for docs: [MutableDocument]) throws
  func removeIndexEntries(for keys: [DocumentKey]) throws
  func indexType(for target: Target) throws -> IndexType
  func indexOffset(for target: Target) throws -> IndexOffset?
  func documentsMatchingIndex(for target: Target) throws -> [DocumentKey]?
}

/// Core persistence facade mirroring Android `Persistence.java` and C++ `local/persistence.h`.
protocol Persistence: AnyObject {
  var remoteDocumentCache: any RemoteDocumentCache { get }
  var targetCache: any TargetCache { get }
  var bundleCache: any BundleCache { get }
  var globalsCache: any GlobalsCache { get }
  var referenceDelegate: any ReferenceDelegate { get }
  func mutationQueue(for user: User) -> any MutationQueue
  func overlayCache(for user: User) -> any DocumentOverlayCache
  func indexManager(for user: User) -> any IndexManager
  func runTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T
  func runReadTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T
  func allPendingMutationKeys() throws -> Set<DocumentKey>
  func close()
}
