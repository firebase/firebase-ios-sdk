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
//   C++:     Firestore/core/src/remote/remote_event.{h,cc}
//   Android: firebase-firestore/.../remote/RemoteEvent.java, TargetChange.java
//   Web:     packages/firestore/src/remote/remote_event.ts

import Foundation

/// Per-target delta emitted within a `RemoteEvent`, mirroring `remote/remote_event.h`.
struct TargetChange: Sendable, Equatable {
  let resumeToken: Data
  let current: Bool
  let addedDocuments: Set<DocumentKey>
  let modifiedDocuments: Set<DocumentKey>
  let removedDocuments: Set<DocumentKey>

  init(resumeToken: Data = Data(),
       current: Bool = false,
       addedDocuments: Set<DocumentKey> = [],
       modifiedDocuments: Set<DocumentKey> = [],
       removedDocuments: Set<DocumentKey> = []) {
    self.resumeToken = resumeToken
    self.current = current
    self.addedDocuments = addedDocuments
    self.modifiedDocuments = modifiedDocuments
    self.removedDocuments = removedDocuments
  }
}

/// Aggregated atomic update emitted at a global Watch snapshot boundary.
struct RemoteEvent: Sendable {
  let snapshotVersion: SnapshotVersion
  let targetChanges: [Int32: TargetChange]
  let targetMismatches: Set<Int32>
  let targetMismatchPurposes: [Int32: QueryPurpose]
  let documentUpdates: [DocumentKey: MutableDocument]
  let resolvedLimboDocuments: Set<DocumentKey>
}
