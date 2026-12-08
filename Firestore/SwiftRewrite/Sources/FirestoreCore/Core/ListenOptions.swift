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
//   C++:     Firestore/core/src/core/listen_options.h, core/types.h
//   Android: firebase-firestore/.../core/OnlineState.java, EventManager.java (`ListenOptions`)
//   Web:     packages/firestore/src/core/types.ts, core/event_manager.ts

import Foundation

/// Tracks the client's online/offline connectivity state for snapshot metadata (`isFromCache`).
public enum OnlineState: Sendable, Equatable {
  case unknown
  case online
  case offline
}

/// Selects whether a query listener reads from both server and cache or from cache only.
public enum ListenSource: Sendable, Equatable {
  case `default`
  case cache
}

/// Per-listener options separating document-level and query-level metadata updates,
/// mirroring `core/listen_options.h` and Android `EventManager.ListenOptions`.
public struct ListenOptions: Sendable, Equatable {
  public let includeDocumentMetadataChanges: Bool
  public let includeQueryMetadataChanges: Bool
  public let waitForSyncWhenOnline: Bool
  public let source: ListenSource

  public init(includeDocumentMetadataChanges: Bool = false,
              includeQueryMetadataChanges: Bool = false,
              waitForSyncWhenOnline: Bool = false,
              source: ListenSource = .default) {
    self.includeDocumentMetadataChanges = includeDocumentMetadataChanges
    self.includeQueryMetadataChanges = includeQueryMetadataChanges
    self.waitForSyncWhenOnline = waitForSyncWhenOnline
    self.source = source
  }

  public init(includeMetadataChanges: Bool,
              waitForSyncWhenOnline: Bool = false,
              source: ListenSource = .default) {
    includeDocumentMetadataChanges = includeMetadataChanges
    includeQueryMetadataChanges = includeMetadataChanges
    self.waitForSyncWhenOnline = waitForSyncWhenOnline
    self.source = source
  }
}
