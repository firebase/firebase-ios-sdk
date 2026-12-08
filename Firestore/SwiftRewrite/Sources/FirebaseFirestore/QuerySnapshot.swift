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

internal import FirestoreCore
import Foundation

/// A `QuerySnapshot` contains zero or more `QueryDocumentSnapshot` objects representing the results
/// of a query.
@objc(FIRQuerySnapshot)
public final class QuerySnapshot: NSObject, @unchecked Sendable {
  /// The `Query` on which `getDocuments` or `addSnapshotListener` was called.
  @objc public let query: Query
  /// Metadata about this snapshot concerning its source and local modifications.
  @objc public let metadata: SnapshotMetadata

  private let firestore: Firestore
  private let viewSnapshot: ViewSnapshot
  private let excludesMetadataChanges: Bool
  private let changesLock = NSLock()
  private var cachedDocuments: [QueryDocumentSnapshot]?
  private var cachedAllChanges: [DocumentChange]?
  private var cachedNonMetadataChanges: [DocumentChange]?

  init(firestore: Firestore,
       query: Query,
       snapshot: ViewSnapshot,
       excludesMetadataChanges: Bool = false) {
    self.firestore = firestore
    self.query = query
    viewSnapshot = snapshot
    self.excludesMetadataChanges = excludesMetadataChanges
    metadata = SnapshotMetadata.shared(
      hasPendingWrites: snapshot.hasPendingWrites,
      isFromCache: snapshot.isFromCache
    )
    super.init()
  }

  /// An array of the `QueryDocumentSnapshot` objects that make up this document set.
  @objc public var documents: [QueryDocumentSnapshot] {
    changesLock.lock()
    if let existing = cachedDocuments {
      changesLock.unlock()
      return existing
    }
    changesLock.unlock()

    let isFromCache = viewSnapshot.isFromCache
    let hasMutated = !viewSnapshot.mutatedKeys.isEmpty
    let defaultDocMeta = SnapshotMetadata.shared(hasPendingWrites: false, isFromCache: isFromCache)
    var docs: [QueryDocumentSnapshot] = []
    docs.reserveCapacity(viewSnapshot.documents.count)
    for doc in viewSnapshot.documents {
      let docMeta =
        hasMutated
          ? SnapshotMetadata.shared(
            hasPendingWrites: viewSnapshot.mutatedKeys.contains(doc.key),
            isFromCache: isFromCache
          )
          : defaultDocMeta
      docs.append(QueryDocumentSnapshot(firestore: firestore, document: doc, metadata: docMeta))
    }

    changesLock.lock()
    defer { changesLock.unlock() }
    if let existing = cachedDocuments {
      return existing
    }
    cachedDocuments = docs
    return docs
  }

  private func buildChangesIfNeeded() -> (all: [DocumentChange], nonMeta: [DocumentChange]) {
    changesLock.lock()
    if let all = cachedAllChanges, let nonMeta = cachedNonMetadataChanges {
      changesLock.unlock()
      return (all, nonMeta)
    }
    let existingDocs = cachedDocuments
    changesLock.unlock()

    var all: [DocumentChange] = []
    var withoutMeta: [DocumentChange] = []
    if viewSnapshot.synthesizeInitialAddedChanges {
      let docs = documents
      all.reserveCapacity(docs.count)
      for (idx, docSnap) in docs.enumerated() {
        all.append(
          DocumentChange(
            type: .added,
            document: docSnap,
            oldIndex: UInt(NSNotFound),
            newIndex: UInt(idx)
          )
        )
      }
      withoutMeta = all
    } else {
      let rawChanges = viewSnapshot.documentChanges
      all.reserveCapacity(rawChanges.count)
      withoutMeta.reserveCapacity(rawChanges.count)
      let isFromCache = viewSnapshot.isFromCache
      let hasMutated = !viewSnapshot.mutatedKeys.isEmpty
      for change in rawChanges {
        let docSnap: QueryDocumentSnapshot
        if let existingDocs,
           let newIdx = change.newIndex,
           newIdx < existingDocs.count,
           existingDocs[newIdx].key == change.document.key {
          docSnap = existingDocs[newIdx]
        } else {
          let docMeta = SnapshotMetadata.shared(
            hasPendingWrites: hasMutated && viewSnapshot.mutatedKeys.contains(change.document.key),
            isFromCache: isFromCache
          )
          docSnap = QueryDocumentSnapshot(
            firestore: firestore,
            document: change.document,
            metadata: docMeta
          )
        }
        let oldIdx = change.oldIndex.map(UInt.init) ?? UInt(NSNotFound)
        let newIdx = change.newIndex.map(UInt.init) ?? UInt(NSNotFound)
        switch change.type {
        case .added:
          let dc = DocumentChange(
            type: .added,
            document: docSnap,
            oldIndex: oldIdx,
            newIndex: newIdx
          )
          all.append(dc)
          withoutMeta.append(dc)
        case .modified:
          let dc = DocumentChange(
            type: .modified,
            document: docSnap,
            oldIndex: oldIdx,
            newIndex: newIdx
          )
          all.append(dc)
          withoutMeta.append(dc)
        case .removed:
          let dc = DocumentChange(
            type: .removed,
            document: docSnap,
            oldIndex: oldIdx,
            newIndex: newIdx
          )
          all.append(dc)
          withoutMeta.append(dc)
        case .metadata:
          let dc = DocumentChange(
            type: .modified,
            document: docSnap,
            oldIndex: oldIdx,
            newIndex: newIdx
          )
          all.append(dc)
        }
      }
    }

    changesLock.lock()
    defer { changesLock.unlock() }
    if let existingAll = cachedAllChanges, let existingNonMeta = cachedNonMetadataChanges {
      return (existingAll, existingNonMeta)
    }
    cachedAllChanges = all
    cachedNonMetadataChanges = withoutMeta
    return (all, withoutMeta)
  }

  /// Indicates whether this `QuerySnapshot` contains no documents.
  @objc public var isEmpty: Bool { viewSnapshot.documents.isEmpty }

  /// Objective-C getter alias for `isEmpty`.
  @available(swift, obsoleted: 1.0)
  @objc(empty)
  public var _objcEmpty: Bool { viewSnapshot.documents.isEmpty }

  /// The count of documents in this `QuerySnapshot`.
  @objc public var count: Int { viewSnapshot.documents.count }

  /// An array of the documents that changed since the last snapshot, excluding metadata-only
  /// changes.
  @objc public var documentChanges: [DocumentChange] {
    buildChangesIfNeeded().nonMeta
  }

  /// Returns an array of the documents that changed since the last snapshot, optionally including
  /// metadata-only changes.
  @objc(documentChangesWithIncludeMetadataChanges:)
  public func documentChanges(includeMetadataChanges: Bool) -> [DocumentChange] {
    if includeMetadataChanges, excludesMetadataChanges {
      throwInvalidArgument(
        "To include metadata changes with your document changes, you must call addSnapshotListener(includeMetadataChanges:true)."
      )
    }
    let pair = buildChangesIfNeeded()
    return includeMetadataChanges ? pair.all : pair.nonMeta
  }

  /// Returns whether `object` is a `QuerySnapshot` representing the same query, metadata,
  /// document set, document changes, and view flags.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? QuerySnapshot else { return false }
    if self === other { return true }
    return firestore === other.firestore
      && query.isEqual(other.query)
      && metadata.isEqual(other.metadata)
      && viewSnapshot == other.viewSnapshot
      && excludesMetadataChanges == other.excludesMetadataChanges
  }

  /// A hash value derived from this snapshot's query, metadata, matching documents, and changes.
  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(query.hash)
    hasher.combine(metadata.hash)
    hasher.combine(viewSnapshot.documents.count)
    for doc in viewSnapshot.documents {
      hasher.combine(doc.key)
    }
    hasher.combine(viewSnapshot.documentChanges.count)
    hasher.combine(viewSnapshot.synthesizeInitialAddedChanges)
    hasher.combine(viewSnapshot.hasCachedResults)
    hasher.combine(excludesMetadataChanges)
    return hasher.finalize()
  }
}
