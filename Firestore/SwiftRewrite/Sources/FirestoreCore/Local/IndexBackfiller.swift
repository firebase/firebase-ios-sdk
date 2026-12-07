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
//   C++:     Firestore/core/src/local/index_backfiller.{h,cc}
//   Android: firebase-firestore/.../local/IndexBackfiller.java
//   Web:     packages/firestore/src/local/index_backfiller.ts
// Swift divergence: executes synchronous actor-isolated index backfilling via `PersistenceBackend`,
// merging remote documents with local overlays and persisting `index_state` watermarks.

import Foundation

/// Coordinates bounded incremental composite index backfilling for configured collection groups.
final class IndexBackfiller {
  /// Default per-cycle document cap matching C++ `kMaxDocumentsToProcess` and Android
  /// `MAX_DOCUMENTS_TO_PROCESS`.
  static let defaultMaxDocumentsToProcess = 50

  private let backend: any PersistenceBackend
  let maxDocumentsToProcess: Int

  init(backend: any PersistenceBackend,
       maxDocumentsToProcess: Int = IndexBackfiller.defaultMaxDocumentsToProcess) {
    self.backend = backend
    self.maxDocumentsToProcess = max(1, maxDocumentsToProcess)
  }

  func backfill(for user: User) throws -> Int {
    try backend.backfillIndexes(for: user, maxDocuments: maxDocumentsToProcess)
  }
}
