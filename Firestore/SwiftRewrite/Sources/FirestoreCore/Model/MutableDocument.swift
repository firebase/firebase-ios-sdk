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

  public init(key: DocumentKey,
              state: State,
              version: SnapshotVersion = .zero,
              readTime: SnapshotVersion = .zero,
              data: ObjectValue = ObjectValue(),
              syncState: DocumentSyncState = .synced) {
    self.key = key
    self.state = state
    self.version = version
    self.readTime = readTime
    self.data = data
    self.syncState = syncState
  }

  public var isValidDocument: Bool { state != .invalid }
  public var isFoundDocument: Bool { state == .found }
  public var isNoDocument: Bool { state == .noDocument }
  public var isUnknownDocument: Bool { state == .unknownDocument }
  public var hasLocalMutations: Bool { syncState == .hasLocalMutations }
  public var hasCommittedMutations: Bool { syncState == .hasCommittedMutations }
  public var hasPendingWrites: Bool { hasLocalMutations || hasCommittedMutations }

  /// Marks this document as carrying unacknowledged local mutations and resets its version
  /// to `.zero`, matching C++ `MutableDocument::SetHasLocalMutations`
  /// (`mutable_document.cc:93-97`).
  public mutating func setHasLocalMutations() {
    version = .zero
    syncState = .hasLocalMutations
  }

  /// Compares document identity, state, version, data, and sync state while excluding `readTime`,
  /// matching C++ `MutableDocument::operator==` and Android `MutableDocument.equals`.
  public static func == (lhs: MutableDocument, rhs: MutableDocument) -> Bool {
    lhs.key == rhs.key
      && lhs.state == rhs.state
      && lhs.version == rhs.version
      && lhs.data == rhs.data
      && lhs.syncState == rhs.syncState
  }
}
