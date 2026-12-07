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
//   C++:     Firestore/core/src/model/mutation.{h,cc}, field_transform.{h,cc}, precondition.{h,cc}
//   Android: firebase-firestore/.../model/mutation/Mutation.java, Precondition.java
//   Web:     packages/firestore/src/model/mutation.ts
// Swift divergence: algebraic `enum Mutation` and `enum FieldTransformOperation` rather than
// virtual class hierarchies.

import Foundation

public enum Precondition: Sendable, Equatable {
  case none
  case exists(Bool)
  case updateTime(SnapshotVersion)
}

public enum FieldTransformOperation: Sendable, Equatable {
  case serverTimestamp
  case increment(FirestoreValue)
  case minimum(FirestoreValue)
  case maximum(FirestoreValue)
  case arrayUnion([FirestoreValue])
  case arrayRemove([FirestoreValue])
}

public struct FieldTransform: Sendable, Equatable {
  public let fieldPath: FieldPath
  public let operation: FieldTransformOperation

  public init(fieldPath: FieldPath, operation: FieldTransformOperation) {
    self.fieldPath = fieldPath
    self.operation = operation
  }
}

public enum Mutation: Sendable, Equatable {
  case set(
    key: DocumentKey,
    data: ObjectValue,
    precondition: Precondition,
    transforms: [FieldTransform]
  )
  case patch(
    key: DocumentKey,
    data: ObjectValue,
    mask: Set<FieldPath>,
    precondition: Precondition,
    transforms: [FieldTransform]
  )
  case delete(key: DocumentKey, precondition: Precondition)
  case verify(key: DocumentKey, precondition: Precondition)

  public var key: DocumentKey {
    switch self {
    case let .set(key, _, _, _),
         let .patch(key, _, _, _, _),
         let .delete(key, _),
         let .verify(key, _):
      return key
    }
  }

  public var precondition: Precondition {
    switch self {
    case let .set(_, _, p, _),
         let .patch(_, _, _, p, _),
         let .delete(_, p),
         let .verify(_, p):
      return p
    }
  }
}

public struct MutationResult: Sendable, Equatable {
  public let version: SnapshotVersion
  public let transformResults: [FirestoreValue?]

  public init(version: SnapshotVersion, transformResults: [FirestoreValue?] = []) {
    self.version = version
    self.transformResults = transformResults
  }
}
