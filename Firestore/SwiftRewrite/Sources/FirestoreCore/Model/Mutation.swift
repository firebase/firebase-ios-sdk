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
  case set(key: DocumentKey, data: ObjectValue, precondition: Precondition, transforms: [FieldTransform])
  case patch(key: DocumentKey, data: ObjectValue, mask: Set<FieldPath>, precondition: Precondition, transforms: [FieldTransform])
  case delete(key: DocumentKey, precondition: Precondition)
  case verify(key: DocumentKey, precondition: Precondition)

  public var key: DocumentKey {
    switch self {
    case .set(let key, _, _, _),
      .patch(let key, _, _, _, _),
      .delete(let key, _),
      .verify(let key, _):
      return key
    }
  }

  public var precondition: Precondition {
    switch self {
    case .set(_, _, let p, _),
      .patch(_, _, _, let p, _),
      .delete(_, let p),
      .verify(_, let p):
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
