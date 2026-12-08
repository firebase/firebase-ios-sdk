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
