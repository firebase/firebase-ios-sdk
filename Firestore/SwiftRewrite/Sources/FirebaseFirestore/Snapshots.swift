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
// SAFETY: All stored snapshot fields (`query`, `documents`, `metadata`, changes) are immutable `let` constants.
@objc(FIRQuerySnapshot)
public final class QuerySnapshot: NSObject, @unchecked Sendable {
  @objc public let query: Query
  @objc public let metadata: SnapshotMetadata
  @objc public let documents: [QueryDocumentSnapshot]

  private let allChanges: [DocumentChange]
  private let nonMetadataChanges: [DocumentChange]

  init(firestore: Firestore, query: Query, snapshot: ViewSnapshot) {
    self.query = query
    self.metadata = SnapshotMetadata(
      hasPendingWrites: snapshot.hasPendingWrites,
      isFromCache: snapshot.isFromCache
    )
    self.documents = snapshot.documents.map { doc in
      QueryDocumentSnapshot(
        firestore: firestore,
        document: doc,
        metadata: SnapshotMetadata(
          hasPendingWrites: snapshot.mutatedKeys.contains(doc.key),
          isFromCache: snapshot.isFromCache
        )
      )
    }

    var all: [DocumentChange] = []
    var withoutMeta: [DocumentChange] = []
    for change in snapshot.documentChanges {
      let docSnap = QueryDocumentSnapshot(
        firestore: firestore,
        document: change.document,
        metadata: SnapshotMetadata(
          hasPendingWrites: snapshot.mutatedKeys.contains(change.document.key),
          isFromCache: snapshot.isFromCache
        )
      )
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
    self.allChanges = all
    self.nonMetadataChanges = withoutMeta
    super.init()
  }

  @objc public var isEmpty: Bool { documents.isEmpty }
  @objc public var count: Int { documents.count }

  @objc public var documentChanges: [DocumentChange] {
    nonMetadataChanges
  }

  @objc(documentChangesWithIncludeMetadataChanges:)
  public func documentChanges(includeMetadataChanges: Bool) -> [DocumentChange] {
    includeMetadataChanges ? allChanges : nonMetadataChanges
  }
}
