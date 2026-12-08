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

internal import FirestoreCore
import Foundation

/// Manages local persistent cache composite indexes for accelerating offline queries.
// SAFETY: Delegates all index operations through the thread-safe `Firestore` instance.
@objc(FIRPersistentCacheIndexManager)
public final class PersistentCacheIndexManager: NSObject, @unchecked Sendable {
  private weak var firestore: Firestore?

  init(firestore: Firestore) {
    self.firestore = firestore
    super.init()
  }

  private func requireActiveClient() -> Firestore {
    guard let fs = firestore, !fs.isTerminated else {
      throwIllegalState("The client has already been terminated.")
    }
    return fs
  }

  /// Enables local index auto-creation for queries executed against persistent cache.
  @objc public func enableIndexAutoCreation() {
    let fs = requireActiveClient()
    fs.enqueueOperation {
      if let engine = try? fs.ensureEngine() {
        try? await engine.setIndexAutoCreationEnabled(true)
      }
    }
  }

  /// Disables local index auto-creation for queries executed against persistent cache.
  @objc public func disableIndexAutoCreation() {
    let fs = requireActiveClient()
    fs.enqueueOperation {
      if let engine = try? fs.ensureEngine() {
        try? await engine.setIndexAutoCreationEnabled(false)
      }
    }
  }

  /// Deletes all persistent cache composite indexes and their stored index entries.
  @objc public func deleteAllIndexes() {
    let fs = requireActiveClient()
    fs.enqueueOperation {
      if let engine = try? fs.ensureEngine() {
        try? await engine.deleteAllCompositeIndexes()
      }
    }
  }
}

// MARK: - SnapshotListenOptions & ListenSource
