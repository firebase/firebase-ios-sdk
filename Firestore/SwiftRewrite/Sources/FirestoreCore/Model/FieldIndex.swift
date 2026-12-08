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

// Cross-SDK provenance:
//   C++:     Firestore/core/src/model/field_index.{h,cc}
//   Android: firebase-firestore/.../model/FieldIndex.java
//   Web:     packages/firestore/src/model/field_index.ts

import Foundation

/// A single field ordering or array-contains segment in a local composite `FieldIndex`.
public struct FieldIndexSegment: Sendable, Equatable, Hashable {
  /// Sort direction or array membership indexing mode for a field segment.
  public enum Kind: String, Sendable, Equatable, Hashable {
    case ascending
    case descending
    case contains
  }

  /// Field path indexed by this segment.
  public let fieldPath: FieldPath
  /// Ordering or array-contains mode for this segment.
  public let kind: Kind

  /// Creates a `FieldIndexSegment` for `fieldPath` and `kind`.
  public init(fieldPath: FieldPath, kind: Kind) {
    self.fieldPath = fieldPath
    self.kind = kind
  }
}

/// Composite index configuration persisted in `index_configuration`.
public struct FieldIndex: Sendable, Equatable, Hashable {
  /// Locally assigned index identifier (`-1` prior to persistence).
  public let indexID: Int32
  /// Collection group indexed by this configuration.
  public let collectionGroup: String
  /// Ordered list of indexed field segments.
  public let segments: [FieldIndexSegment]

  /// Creates a `FieldIndex` definition for `collectionGroup` and `segments`.
  public init(indexID: Int32 = -1, collectionGroup: String, segments: [FieldIndexSegment]) {
    self.indexID = indexID
    self.collectionGroup = collectionGroup
    self.segments = segments
  }
}
