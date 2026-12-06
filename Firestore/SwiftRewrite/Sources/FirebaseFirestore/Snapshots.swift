internal import FirestoreCore
import Foundation

/// A `DocumentSnapshot` contains data read from a document in your Cloud Firestore database.
// SAFETY: All stored document, metadata, and reference properties are immutable `let` constants.
@objc(FIRDocumentSnapshot)
open class DocumentSnapshot: NSObject, @unchecked Sendable {
  public let firestore: Firestore
  let key: DocumentKey
  let document: MutableDocument?

  @objc public let metadata: SnapshotMetadata

  init(
    firestore: Firestore,
    key: DocumentKey,
    document: MutableDocument?,
    metadata: SnapshotMetadata
  ) {
    self.firestore = firestore
    self.key = key
    self.document = document
    self.metadata = metadata
    super.init()
  }

  @objc public var exists: Bool {
    document?.isFoundDocument == true
  }

  @objc public var reference: DocumentReference {
    DocumentReference(firestore: firestore, key: key)
  }

  @objc public var documentID: String {
    key.documentID
  }

  @objc open func data() -> [String: Any]? {
    data(with: .none)
  }

  @objc(dataWithServerTimestampBehavior:)
  open func data(with behavior: ServerTimestampBehavior) -> [String: Any]? {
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

  @objc(valueForField:)
  public func get(_ field: Any) -> Any? {
    get(field, serverTimestampBehavior: .none)
  }

  @objc(valueForField:serverTimestampBehavior:)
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
    return UserDataConverter.toSwiftValue(val, firestore: firestore, serverTimestampBehavior: behavior)
  }

  @objc
  public subscript(key: Any) -> Any? {
    self.get(key)
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? DocumentSnapshot else { return false }
    return firestore === other.firestore
      && key == other.key
      && document == other.document
      && metadata == other.metadata
  }

  public override var hash: Int {
    var hasher = Hasher()
    hasher.combine(key)
    hasher.combine(exists)
    hasher.combine(metadata)
    return hasher.finalize()
  }
}

/// A `QueryDocumentSnapshot` contains data read from a document as part of a query, guaranteed to exist.
// SAFETY: Inherits strictly immutable `DocumentSnapshot` storage.
@objc(FIRQueryDocumentSnapshot)
public final class QueryDocumentSnapshot: DocumentSnapshot, @unchecked Sendable {
  init(
    firestore: Firestore,
    document: MutableDocument,
    metadata: SnapshotMetadata
  ) {
    super.init(firestore: firestore, key: document.key, document: document, metadata: metadata)
  }

  @objc public override func data() -> [String: Any] {
    super.data(with: .none) ?? [:]
  }

  @objc(dataWithServerTimestampBehavior:)
  public override func data(with behavior: ServerTimestampBehavior) -> [String: Any] {
    super.data(with: behavior) ?? [:]
  }
}

/// A `DocumentChange` represents a change to the documents matching a query.
// SAFETY: All stored properties (`type`, `document`, `oldIndex`, `newIndex`) are immutable `let` constants.
@objc(FIRDocumentChange)
public final class DocumentChange: NSObject, @unchecked Sendable {
  @objc public let type: DocumentChangeType
  @objc public let document: QueryDocumentSnapshot
  @objc public let oldIndex: UInt
  @objc public let newIndex: UInt

  init(
    type: DocumentChangeType,
    document: QueryDocumentSnapshot,
    oldIndex: UInt,
    newIndex: UInt
  ) {
    self.type = type
    self.document = document
    self.oldIndex = oldIndex
    self.newIndex = newIndex
    super.init()
  }
}

/// A `QuerySnapshot` contains zero or more `QueryDocumentSnapshot` objects representing the results of a query.
// SAFETY: Immutable `query`, `metadata`, `documents`, and `viewSnapshot`; lazy change caches are synchronized by `changesLock`.
@objc(FIRQuerySnapshot)
public final class QuerySnapshot: NSObject, @unchecked Sendable {
  @objc public let query: Query
  @objc public let metadata: SnapshotMetadata
  @objc public let documents: [QueryDocumentSnapshot]

  private let firestore: Firestore
  private let viewSnapshot: ViewSnapshot
  private let changesLock = NSLock()
  private var cachedAllChanges: [DocumentChange]?
  private var cachedNonMetadataChanges: [DocumentChange]?

  init(firestore: Firestore, query: Query, snapshot: ViewSnapshot) {
    self.firestore = firestore
    self.query = query
    self.viewSnapshot = snapshot
    self.metadata = SnapshotMetadata.shared(
      hasPendingWrites: snapshot.hasPendingWrites,
      isFromCache: snapshot.isFromCache
    )
    let isFromCache = snapshot.isFromCache
    let hasMutated = !snapshot.mutatedKeys.isEmpty
    let defaultDocMeta = SnapshotMetadata.shared(hasPendingWrites: false, isFromCache: isFromCache)
    var docs: [QueryDocumentSnapshot] = []
    docs.reserveCapacity(snapshot.documents.count)
    for doc in snapshot.documents {
      let docMeta = hasMutated
        ? SnapshotMetadata.shared(hasPendingWrites: snapshot.mutatedKeys.contains(doc.key), isFromCache: isFromCache)
        : defaultDocMeta
      docs.append(QueryDocumentSnapshot(firestore: firestore, document: doc, metadata: docMeta))
    }
    self.documents = docs
    super.init()
  }

  private func buildChangesIfNeeded() -> (all: [DocumentChange], nonMeta: [DocumentChange]) {
    changesLock.lock()
    if let all = cachedAllChanges, let nonMeta = cachedNonMetadataChanges {
      changesLock.unlock()
      return (all, nonMeta)
    }
    changesLock.unlock()

    var all: [DocumentChange] = []
    var withoutMeta: [DocumentChange] = []
    if viewSnapshot.synthesizeInitialAddedChanges {
      all.reserveCapacity(documents.count)
      for (idx, docSnap) in documents.enumerated() {
        all.append(DocumentChange(type: .added, document: docSnap, oldIndex: UInt(NSNotFound), newIndex: UInt(idx)))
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
        if let newIdx = change.newIndex, newIdx < documents.count, documents[newIdx].key == change.document.key {
          docSnap = documents[newIdx]
        } else {
          let docMeta = SnapshotMetadata.shared(
            hasPendingWrites: hasMutated && viewSnapshot.mutatedKeys.contains(change.document.key),
            isFromCache: isFromCache
          )
          docSnap = QueryDocumentSnapshot(firestore: firestore, document: change.document, metadata: docMeta)
        }
        let oldIdx = change.oldIndex.map(UInt.init) ?? UInt(NSNotFound)
        let newIdx = change.newIndex.map(UInt.init) ?? UInt(NSNotFound)
        switch change.type {
        case .added:
          let dc = DocumentChange(type: .added, document: docSnap, oldIndex: oldIdx, newIndex: newIdx)
          all.append(dc)
          withoutMeta.append(dc)
        case .modified:
          let dc = DocumentChange(type: .modified, document: docSnap, oldIndex: oldIdx, newIndex: newIdx)
          all.append(dc)
          withoutMeta.append(dc)
        case .removed:
          let dc = DocumentChange(type: .removed, document: docSnap, oldIndex: oldIdx, newIndex: newIdx)
          all.append(dc)
          withoutMeta.append(dc)
        case .metadata:
          let dc = DocumentChange(type: .modified, document: docSnap, oldIndex: oldIdx, newIndex: newIdx)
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

  @objc public var isEmpty: Bool { documents.isEmpty }
  @objc public var count: Int { documents.count }

  @objc public var documentChanges: [DocumentChange] {
    buildChangesIfNeeded().nonMeta
  }

  @objc(documentChangesWithIncludeMetadataChanges:)
  public func documentChanges(includeMetadataChanges: Bool) -> [DocumentChange] {
    let pair = buildChangesIfNeeded()
    return includeMetadataChanges ? pair.all : pair.nonMeta
  }
}
