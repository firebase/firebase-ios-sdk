internal import FirestoreCore
internal import FirestoreTransport
import Foundation


// MARK: - CollectionReference

/// A `CollectionReference` object can be used for adding documents, getting document references, and querying for documents.
// SAFETY: Inherits immutable `Query` state; all operations dispatch through the thread-safe `Firestore` client.
@objc(FIRCollectionReference)
public final class CollectionReference: Query, @unchecked Sendable {
  init(firestore: Firestore, path: ResourcePath) {
    super.init(firestore: firestore, coreQuery: FirestoreCore.Query(path: path))
  }

  @objc public var collectionID: String {
    coreQuery.path.lastSegment ?? ""
  }

  @objc public var path: String {
    coreQuery.path.canonicalString
  }

  @objc public var parent: DocumentReference? {
    guard coreQuery.path.segments.count >= 2 else { return nil }
    return DocumentReference(firestore: firestore, key: DocumentKey(path: coreQuery.path.parent))
  }

  @objc(documentWithAutoID)
  public func document() -> DocumentReference {
    document(Self.generateAutoID())
  }

  public func document(_ documentPath: String) -> DocumentReference {
    let parsed = parseValidatedResourcePath(documentPath, kind: "Document")
    let combined = ResourcePath(coreQuery.path.segments + parsed.segments)
    if combined.segments.count % 2 != 0 {
      throwInvalidArgument(
        "Invalid document reference. Document references must have an even number of segments, but \(combined.canonicalString) has \(combined.segments.count)"
      )
    }
    return DocumentReference(firestore: firestore, key: DocumentKey(path: combined))
  }

  @objc(documentWithPath:)
  public func _objcDocument(_ documentPath: String?) -> DocumentReference {
    guard let documentPath else {
      throwInvalidArgument("Document path cannot be nil.")
    }
    return document(documentPath)
  }

  @discardableResult
  @objc(addDocumentWithData:)
  public func _objcAddDocument(data: [String: Any]) -> DocumentReference {
    addDocument(data: data, completion: nil)
  }

  @discardableResult
  @objc(addDocumentWithData:completion:)
  public func addDocument(
    data: [String: Any],
    completion: ((Error?) -> Void)? = nil
  ) -> DocumentReference {
    let ref = document()
    ref.setData(data, completion: completion)
    return ref
  }

  @discardableResult
  public func addDocument(data: [String: Any]) async throws -> DocumentReference {
    let ref = document()
    try await ref.setData(data)
    return ref
  }

  private static let autoIDAlphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")

  static func generateAutoID() -> String {
    var rng = SystemRandomNumberGenerator()
    var chars: [Character] = []
    chars.reserveCapacity(20)
    for _ in 0..<20 {
      let idx = Int.random(in: 0..<autoIDAlphabet.count, using: &rng)
      chars.append(autoIDAlphabet[idx])
    }
    return String(chars)
  }
}
