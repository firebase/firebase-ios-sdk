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
