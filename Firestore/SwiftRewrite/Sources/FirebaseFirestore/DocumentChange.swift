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
