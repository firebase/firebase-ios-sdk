// Cross-SDK provenance:
//   C++:     Firestore/core/src/core/view_snapshot.{h,cc} (`DocumentViewChange`)
//   Android: firebase-firestore/.../core/DocumentViewChange.java
//   Web:     packages/firestore/src/core/view_snapshot.ts
// Swift divergence: value-type `struct DocumentChange` carrying optional `oldIndex` and `newIndex`.

import Foundation

public struct DocumentChange: Sendable, Equatable {
  public enum ChangeType: String, Sendable, Equatable {
    case added
    case removed
    case modified
    case metadata
  }

  public let type: ChangeType
  public let document: MutableDocument
  public let oldIndex: Int?
  public let newIndex: Int?

  public init(type: ChangeType, document: MutableDocument, oldIndex: Int?, newIndex: Int?) {
    self.type = type
    self.document = document
    self.oldIndex = oldIndex
    self.newIndex = newIndex
  }
}
