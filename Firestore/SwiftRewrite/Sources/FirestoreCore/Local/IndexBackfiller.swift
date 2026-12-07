// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/index_backfiller.{h,cc}
//   Android: firebase-firestore/.../local/IndexBackfiller.java
//   Web:     packages/firestore/src/local/index_backfiller.ts
// Swift divergence: executes synchronous actor-isolated index backfilling via `PersistenceBackend`,
// merging remote documents with local overlays and persisting `index_state` watermarks.

import Foundation

/// Coordinates local composite index backfilling for configured collection groups.
final class IndexBackfiller {
  private let backend: any PersistenceBackend

  init(backend: any PersistenceBackend) {
    self.backend = backend
  }

  func backfill(for user: User) throws -> Int {
    try backend.backfillIndexes(for: user)
  }
}
