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
internal import FirestoreTransport
import Foundation

// MARK: - CollectionReference

// SAFETY: Inherits immutable `Query` state; all operations dispatch through the thread-safe
// `Firestore` client.
/// A `CollectionReference` object can be used for adding documents, getting document references,
/// and querying for documents.
@objc(FIRCollectionReference)
public final class CollectionReference: Query, @unchecked Sendable {
  init(firestore: Firestore, path: ResourcePath) {
    super.init(firestore: firestore, coreQuery: FirestoreCore.Query(path: path))
  }

  /// The identifier of the collection referenced by this `CollectionReference`.
  @objc public var collectionID: String {
    coreQuery.path.lastSegment ?? ""
  }

  /// The slash-separated path of the referenced collection relative to the root of the database.
  @objc public var path: String {
    coreQuery.path.canonicalString
  }

  /// A reference to the containing `DocumentReference` if this is a subcollection, or `nil` for a
  /// root collection.
  @objc public var parent: DocumentReference? {
    guard coreQuery.path.segments.count >= 2 else { return nil }
    return DocumentReference(firestore: firestore, key: DocumentKey(path: coreQuery.path.parent))
  }

  /// Returns a `DocumentReference` pointing to a new document with an auto-generated ID.
  @objc(documentWithAutoID)
  public func document() -> DocumentReference {
    document(Self.generateAutoID())
  }

  /// Gets a `DocumentReference` referring to the document at `documentPath` relative to this
  /// collection.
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

  /// Objective-C bridge for `document(_:)` validating non-nil `documentPath`.
  @available(swift, obsoleted: 1.0)
  @objc(documentWithPath:)
  public func _objcDocument(_ documentPath: String?) -> DocumentReference {
    guard let documentPath else {
      throwInvalidArgument("Document path cannot be nil.")
    }
    return document(documentPath)
  }

  /// Objective-C bridge for `addDocument(data:)` validating `rawData`.
  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(addDocumentWithData:)
  public func _objcAddDocument(_ rawData: NSDictionary?) -> DocumentReference {
    guard let dict = rawData,
          dict.isKind(of: NSDictionary.self),
          let data = dict as? [String: Any]
    else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return addDocument(data: data, completion: nil)
  }

  /// Objective-C bridge for `addDocument(data:completion:)` validating `rawData`.
  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(addDocumentWithData:completion:)
  public func _objcAddDocument(_ rawData: NSDictionary?,
                               completion: ((Error?) -> Void)?) -> DocumentReference {
    guard let dict = rawData,
          dict.isKind(of: NSDictionary.self),
          let data = dict as? [String: Any]
    else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return addDocument(data: data, completion: completion)
  }

  /// Adds a new document to this collection with an auto-generated ID and writes `data` to it.
  @discardableResult
  public func addDocument(data: [String: Any],
                          completion: ((Error?) -> Void)? = nil) -> DocumentReference {
    let ref = document()
    ref.setData(data, completion: completion)
    return ref
  }

  /// Adds a new document to this collection with an auto-generated ID and awaits write completion.
  @discardableResult
  public func addDocument(data: [String: Any]) async throws -> DocumentReference {
    let ref = document()
    try await ref.setData(data)
    return ref
  }

  private static let autoIDAlphabet = Array(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
  )

  static func generateAutoID() -> String {
    var rng = SystemRandomNumberGenerator()
    var chars: [Character] = []
    chars.reserveCapacity(20)
    for _ in 0 ..< 20 {
      let idx = Int.random(in: 0 ..< autoIDAlphabet.count, using: &rng)
      chars.append(autoIDAlphabet[idx])
    }
    return String(chars)
  }
}
