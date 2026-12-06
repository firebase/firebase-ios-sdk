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
    guard firestore === other.firestore, key == other.key, metadata == other.metadata else {
      return false
    }
    if exists != other.exists { return false }
    if exists {
      return document?.data == other.document?.data
    }
    return true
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
// SAFETY: Immutable `query`, `metadata`, `firestore`, and `viewSnapshot`; lazy `cachedDocuments` and change caches are synchronized by `changesLock`.
@objc(FIRQuerySnapshot)
public final class QuerySnapshot: NSObject, @unchecked Sendable {
  @objc public let query: Query
  @objc public let metadata: SnapshotMetadata

  private let firestore: Firestore
  private let viewSnapshot: ViewSnapshot
  private let changesLock = NSLock()
  private var cachedDocuments: [QueryDocumentSnapshot]?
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
    super.init()
  }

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
      let docMeta = hasMutated
        ? SnapshotMetadata.shared(hasPendingWrites: viewSnapshot.mutatedKeys.contains(doc.key), isFromCache: isFromCache)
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
        if let existingDocs,
          let newIdx = change.newIndex,
          newIdx < existingDocs.count,
          existingDocs[newIdx].key == change.document.key
        {
          docSnap = existingDocs[newIdx]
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

  @objc public var isEmpty: Bool { viewSnapshot.documents.isEmpty }
  @objc public var count: Int { viewSnapshot.documents.count }

  @objc public var documentChanges: [DocumentChange] {
    buildChangesIfNeeded().nonMeta
  }

  @objc(documentChangesWithIncludeMetadataChanges:)
  public func documentChanges(includeMetadataChanges: Bool) -> [DocumentChange] {
    let pair = buildChangesIfNeeded()
    return includeMetadataChanges ? pair.all : pair.nonMeta
  }
}
