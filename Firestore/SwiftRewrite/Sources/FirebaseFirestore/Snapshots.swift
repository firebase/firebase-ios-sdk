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

/// A `DocumentSnapshot` contains data read from a document in your Cloud Firestore database.
// SAFETY: All stored document, metadata, and reference properties are immutable `let` constants.
@objc(FIRDocumentSnapshot)
public class DocumentSnapshot: NSObject, @unchecked Sendable {
  let firestore: Firestore
  let key: DocumentKey
  let document: MutableDocument?

  /// Metadata about this snapshot concerning its source and local modifications.
  @objc public let metadata: SnapshotMetadata

  init(firestore: Firestore,
       key: DocumentKey,
       document: MutableDocument?,
       metadata: SnapshotMetadata) {
    self.firestore = firestore
    self.key = key
    self.document = document
    self.metadata = metadata
    super.init()
  }

  /// Whether the document exists.
  @objc public var exists: Bool {
    document?.isFoundDocument == true
  }

  /// A `DocumentReference` to the location that this snapshot was read from.
  @objc public var reference: DocumentReference {
    DocumentReference(firestore: firestore, key: key)
  }

  /// The ID of the document for which this `DocumentSnapshot` contains data.
  @objc public var documentID: String {
    key.documentID
  }

  /// Retrieves all fields in the document as a dictionary, or `nil` if the document does not exist.
  @objc public func data() -> [String: Any]? {
    data(with: .none)
  }

  /// Retrieves all fields in the document as a dictionary using the given
  /// `ServerTimestampBehavior`.
  @objc(dataWithServerTimestampBehavior:)
  public func data(with behavior: ServerTimestampBehavior) -> [String: Any]? {
    guard let doc = document, doc.isFoundDocument else { return nil }
    var out: [String: Any] = [:]
    out.reserveCapacity(doc.data.fields.count)
    for (k, v) in doc.data.fields {
      out[k.rawValue] = UserDataConverter.toSwiftValue(
        v,
        firestore: firestore,
        serverTimestampBehavior: behavior
      )
    }
    return out
  }

  /// Retrieves a specific field from the document by dot-separated name or `FieldPath`.
  public func get(_ field: Any) -> Any? {
    get(field, serverTimestampBehavior: .none)
  }

  /// Retrieves a specific field from the document using the given `ServerTimestampBehavior`.
  public func get(_ field: Any, serverTimestampBehavior behavior: ServerTimestampBehavior) -> Any? {
    let fp: FirestoreCore.FieldPath
    if let s = field as? String {
      do {
        fp = try UserDataConverter.parseDottedFieldPath(s)
      } catch {
        throwInvalidArgument(error.localizedDescription)
      }
    } else if let f = field as? FieldPath {
      fp = f.corePath
    } else if let f = field as? FirestoreCore.FieldPath {
      fp = f
    } else {
      throwInvalidArgument("Subscript key must be NSString or FIRFieldPath.")
    }
    guard let doc = document, doc.isFoundDocument else { return nil }
    guard let val = doc.data.value(for: fp) else { return nil }
    return UserDataConverter.toSwiftValue(
      val,
      firestore: firestore,
      serverTimestampBehavior: behavior
    )
  }

  /// Objective-C bridge for `get(_:)` validating non-nil `field`.
  @available(swift, obsoleted: 1.0)
  @objc(valueForField:)
  public func _objcGet(_ field: Any?) -> Any? {
    guard let field else {
      throwInvalidArgument("Subscript key must be NSString or FIRFieldPath.")
    }
    return get(field, serverTimestampBehavior: .none)
  }

  /// Objective-C bridge for `get(_:serverTimestampBehavior:)` validating non-nil `field`.
  @available(swift, obsoleted: 1.0)
  @objc(valueForField:serverTimestampBehavior:)
  public func _objcGet(_ field: Any?,
                       serverTimestampBehavior behavior: ServerTimestampBehavior) -> Any? {
    guard let field else {
      throwInvalidArgument("Subscript key must be NSString or FIRFieldPath.")
    }
    return get(field, serverTimestampBehavior: behavior)
  }

  /// Retrieves a specific field from the document via subscripting.
  public subscript(key: Any) -> Any? {
    // swiftformat:disable:next redundantSelf
    self.get(key)
  }

  /// Objective-C bridge for keyed subscript access validating non-nil `key`.
  @available(swift, obsoleted: 1.0)
  @objc(objectForKeyedSubscript:)
  public func _objcObject(forKeyedSubscript key: Any?) -> Any? {
    guard let key else {
      throwInvalidArgument("Subscript key must be NSString or FIRFieldPath.")
    }
    return get(key)
  }

  /// Returns whether `object` is a `DocumentSnapshot` with equal Firestore instance, key, metadata,
  /// and document contents.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? DocumentSnapshot else { return false }
    guard firestore === other.firestore, key == other.key, metadata == other.metadata else {
      return false
    }
    if exists != other.exists { return false }
    if exists {
      return document?.data == other.document?.data
    }
    return true
  }

  /// A hash value derived from the document key, existence, and metadata.
  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(key)
    hasher.combine(exists)
    hasher.combine(metadata)
    return hasher.finalize()
  }
}

/// A `QueryDocumentSnapshot` contains data read from a document as part of a query, guaranteed to
/// exist.
// SAFETY: Inherits strictly immutable `DocumentSnapshot` storage.
@objc(FIRQueryDocumentSnapshot)
public final class QueryDocumentSnapshot: DocumentSnapshot, @unchecked Sendable {
  init(firestore: Firestore,
       document: MutableDocument,
       metadata: SnapshotMetadata) {
    super.init(firestore: firestore, key: document.key, document: document, metadata: metadata)
  }

  /// Retrieves all fields in the document as a non-optional dictionary.
  @objc override public func data() -> [String: Any] {
    super.data(with: .none) ?? [:]
  }

  /// Retrieves all fields in the document as a non-optional dictionary using `behavior`.
  @objc(dataWithServerTimestampBehavior:)
  override public func data(with behavior: ServerTimestampBehavior) -> [String: Any] {
    super.data(with: behavior) ?? [:]
  }
}

// SAFETY: All stored properties (`type`, `document`, `oldIndex`, `newIndex`) are immutable `let`
// constants.
/// A `DocumentChange` represents a change to the documents matching a query.
@objc(FIRDocumentChange)
public final class DocumentChange: NSObject, @unchecked Sendable {
  /// The type of change that occurred (`.added`, `.modified`, or `.removed`).
  @objc public let type: DocumentChangeType
  /// The document affected by this change.
  @objc public let document: QueryDocumentSnapshot
  /// The index of the changed document in the result set immediately prior to this change, or
  /// `UInt(NSNotFound)` for `.added`.
  @objc public let oldIndex: UInt
  /// The index of the changed document in the result set immediately after this change, or
  /// `UInt(NSNotFound)` for `.removed`.
  @objc public let newIndex: UInt

  init(type: DocumentChangeType,
       document: QueryDocumentSnapshot,
       oldIndex: UInt,
       newIndex: UInt) {
    self.type = type
    self.document = document
    self.oldIndex = oldIndex
    self.newIndex = newIndex
    super.init()
  }

  /// Returns whether `object` is a `DocumentChange` with equal type, document, and indices.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? DocumentChange else { return false }
    return type == other.type
      && document.isEqual(other.document)
      && oldIndex == other.oldIndex
      && newIndex == other.newIndex
  }

  /// A hash value combining `type`, `document`, `oldIndex`, and `newIndex`.
  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(type.rawValue)
    hasher.combine(document.hash)
    hasher.combine(oldIndex)
    hasher.combine(newIndex)
    return hasher.finalize()
  }
}

// SAFETY: Immutable `query`, `metadata`, `firestore`, `viewSnapshot`, and `excludesMetadataChanges`;
// lazy `cachedDocuments` and change caches are synchronized by `changesLock`.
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
