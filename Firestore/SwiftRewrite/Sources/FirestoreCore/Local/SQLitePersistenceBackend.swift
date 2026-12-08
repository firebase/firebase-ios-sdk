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
//   C++:     Firestore/core/src/local/leveldb_persistence.{h,cc}
//   Android: firebase-firestore/.../local/SQLitePersistence.java
//   Web:     packages/firestore/src/local/indexeddb_persistence.ts

import Foundation
import SQLite3

/// Coordinates all SQLite cache implementations, atomic transactions, and
/// `SQLiteLruReferenceDelegate`
/// behind the `Persistence` protocol (mirrors Android `SQLitePersistence.java`).
final class SQLitePersistenceBackend: Persistence {
  let sqlite: SQLitePersistence
  let serializer: FirestoreSerializer
  let localSerializer: LocalSerializer
  let sqliteRemoteCache: SQLiteRemoteDocumentCache
  let sqliteTargetCache: SQLiteTargetCache
  private let sqliteBundleCache: SQLiteBundleCache
  private let sqliteGlobalsCache: SQLiteGlobalsCache
  private let sharedIndexConfigCache: SQLiteIndexConfigurationCache
  private var sqliteLruDelegate: SQLiteLruReferenceDelegate!

  var remoteDocumentCache: any RemoteDocumentCache { sqliteRemoteCache }
  var targetCache: any TargetCache { sqliteTargetCache }
  var bundleCache: any BundleCache { sqliteBundleCache }
  var globalsCache: any GlobalsCache { sqliteGlobalsCache }
  var referenceDelegate: any ReferenceDelegate { sqliteLruDelegate }

  private var queues: [RawUTF8Key: SQLiteMutationQueue] = [:]
  private var overlays: [RawUTF8Key: SQLiteDocumentOverlayCache] = [:]
  private var indexManagers: [RawUTF8Key: SQLiteIndexManager] = [:]
  private var transactionDepth: Int = 0

  init(sqlite: SQLitePersistence, serializer: FirestoreSerializer) {
    self.sqlite = sqlite
    self.serializer = serializer
    let localSer = LocalSerializer(remoteSerializer: serializer)
    localSerializer = localSer
    sqliteRemoteCache = SQLiteRemoteDocumentCache(sqlite: sqlite, localSerializer: localSer)
    sqliteTargetCache = SQLiteTargetCache(sqlite: sqlite, localSerializer: localSer)
    sqliteBundleCache = SQLiteBundleCache(sqlite: sqlite, localSerializer: localSer)
    sqliteGlobalsCache = SQLiteGlobalsCache(sqlite: sqlite)
    sharedIndexConfigCache = SQLiteIndexConfigurationCache(sqlite: sqlite)
    sqliteLruDelegate = SQLiteLruReferenceDelegate(backend: self)
  }

  func mutationQueue(for user: User) -> any MutationQueue {
    let uid = user.uid ?? ""
    let key = RawUTF8Key(uid)
    if let q = queues[key] { return q }
    let q = SQLiteMutationQueue(sqlite: sqlite, uid: uid, localSerializer: localSerializer)
    queues[key] = q
    return q
  }

  func overlayCache(for user: User) -> any DocumentOverlayCache {
    let uid = user.uid ?? ""
    let key = RawUTF8Key(uid)
    if let ov = overlays[key] { return ov }
    let ov = SQLiteDocumentOverlayCache(sqlite: sqlite, uid: uid, serializer: serializer)
    overlays[key] = ov
    return ov
  }

  func indexManager(for user: User) -> any IndexManager {
    let uid = user.uid ?? ""
    let key = RawUTF8Key(uid)
    if let mgr = indexManagers[key] { return mgr }
    let mgr = SQLiteIndexManager(
      sqlite: sqlite,
      localSerializer: localSerializer,
      uid: uid,
      configCache: sharedIndexConfigCache
    )
    indexManagers[key] = mgr
    return mgr
  }

  func removeIndexEntriesAcrossAllUsers(for keys: [DocumentKey]) throws {
    guard !keys.isEmpty else { return }
    let mgr = indexManagers.values.first ?? SQLiteIndexManager(
      sqlite: sqlite,
      localSerializer: localSerializer,
      uid: "",
      configCache: sharedIndexConfigCache
    )
    try mgr.removeIndexEntries(for: keys)
  }

  func runTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    let isOutermost = (transactionDepth == 0)
    transactionDepth += 1
    if isOutermost {
      sqliteLruDelegate.onTransactionStarted()
    }
    do {
      let result = try sqlite.runTransaction(label) {
        let value = try block()
        if isOutermost {
          try sqliteLruDelegate.onTransactionCommitted()
        }
        return value
      }
      transactionDepth -= 1
      return result
    } catch {
      transactionDepth -= 1
      if isOutermost {
        sqliteLruDelegate.onTransactionRolledBack()
      }
      throw error
    }
  }

  func runReadTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    try sqlite.runReadTransaction(label, block)
  }

  func allPendingMutationKeys() throws -> Set<DocumentKey> {
    guard sqlite.rawDB != nil else { return [] }
    let sql = "SELECT DISTINCT path FROM document_mutations WHERE path >= '';"
    return try sqlite.withPreparedStatement(sql) { stmt in
      var out: Set<DocumentKey> = []
      try sqlite.stepRows(stmt) {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return }
        let len = Int(sqlite3_column_bytes(stmt, 0))
        // SAFETY: SQLite keeps `rawPtr` valid for `len` bytes until the next `sqlite3_step`.
        let path = try EncodedPath.decodeUTF8(UnsafeBufferPointer(start: rawPtr, count: len))
        out.insert(DocumentKey(path: path))
      }
      return out
    }
  }

  func close() {
    sqliteRemoteCache.clearHotCache()
    sqliteTargetCache.clearInMemoryCaches()
    sqliteBundleCache.clearInMemoryCaches()
    sqliteGlobalsCache.clearInMemoryCaches()
    sharedIndexConfigCache.clearInMemoryCaches()
    indexManagers.removeAll(keepingCapacity: false)
    queues.removeAll(keepingCapacity: false)
    overlays.removeAll(keepingCapacity: false)
    sqlite.close()
  }
}
