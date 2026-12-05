// Cross-SDK provenance:
//   C++:     Firestore/core/src/model/mutable_document.{h,cc}
//   Android: firebase-firestore/.../model/MutableDocument.java
//   Web:     packages/firestore/src/model/document.ts
// Swift divergence: value-type `struct MutableDocument` with copy-on-write `ObjectValue` storage.

import Foundation

public struct MutableDocument: Sendable, Equatable {
  public enum State: Int32, Sendable, Equatable {
    case invalid = -1
    case noDocument = 0
    case found = 1
    case unknownDocument = 2
  }

  public enum DocumentSyncState: Sendable, Equatable {
    case synced
    case hasLocalMutations
    case hasCommittedMutations
  }

  public let key: DocumentKey
  public var state: State
  public var version: SnapshotVersion
  public var readTime: SnapshotVersion
  public var data: ObjectValue
  public var syncState: DocumentSyncState

  public init(
    key: DocumentKey,
    state: State,
    version: SnapshotVersion = .zero,
    readTime: SnapshotVersion = .zero,
    data: ObjectValue = ObjectValue(),
    syncState: DocumentSyncState = .synced
  ) {
    self.key = key
    self.state = state
    self.version = version
    self.readTime = readTime
    self.data = data
    self.syncState = syncState
  }

  public var isFoundDocument: Bool { state == .found }
  public var hasLocalMutations: Bool { syncState == .hasLocalMutations }
  public var hasCommittedMutations: Bool { syncState == .hasCommittedMutations }
}
