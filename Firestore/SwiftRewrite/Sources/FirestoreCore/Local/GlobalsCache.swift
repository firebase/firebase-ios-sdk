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
//   C++:     Firestore/core/src/local/globals_cache.h, leveldb_globals_cache.{h,cc},
//            memory_globals_cache.{h,cc}
//   Android: firebase-firestore/.../local/GlobalsCache.java, SQLiteGlobalsCache.java,
//            MemoryGlobalsCache.java
//   Web:     packages/firestore/src/local/globals_cache.ts

import Foundation

/// Persists global client state shared across users (such as backend `session_token`),
/// mirroring Android `GlobalsCache.java` and C++ `local/globals_cache.h`.
protocol GlobalsCache: AnyObject {
  /// Returns the last persisted backend session token, or empty `Data` if unset.
  func getSessionToken() throws -> Data

  /// Persists `sessionToken` in the globals store.
  func setSessionToken(_ sessionToken: Data) throws
}

/// In-memory `GlobalsCache` implementation.
final class MemoryGlobalsCache: GlobalsCache {
  private var sessionToken: Data = .init()

  func getSessionToken() throws -> Data {
    sessionToken
  }

  func setSessionToken(_ sessionToken: Data) throws {
    self.sessionToken = sessionToken
  }

  func clear() {
    sessionToken = Data()
  }
}

/// SQLite-backed `GlobalsCache` storing entries in the `globals(name, value)` table.
final class SQLiteGlobalsCache: GlobalsCache, SQLiteRollbackObserver {
  private static let sessionTokenKey = "session_token"

  private let sqlite: SQLitePersistence
  private var cachedSessionToken: Data?

  init(sqlite: SQLitePersistence) {
    self.sqlite = sqlite
    sqlite.registerRollbackObserver(self)
  }

  func invalidateInMemoryCacheAfterRollback() {
    cachedSessionToken = nil
  }

  func clearInMemoryCaches() {
    cachedSessionToken = nil
  }

  func getSessionToken() throws -> Data {
    if let cached = cachedSessionToken {
      return cached
    }
    guard sqlite.rawDB != nil else { return Data() }
    let sql = "SELECT value FROM globals WHERE name = ?1 LIMIT 1;"
    let token: Data = try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, Self.sessionTokenKey)
      if try sqlite.stepRow(stmt) {
        return try SQLitePersistence.columnBlob(stmt, index: 0) ?? Data()
      }
      return Data()
    }
    cachedSessionToken = token
    return token
  }

  func setSessionToken(_ sessionToken: Data) throws {
    guard sqlite.rawDB != nil else { return }
    let sql = "INSERT OR REPLACE INTO globals (name, value) VALUES (?1, ?2);"
    try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, Self.sessionTokenKey)
      try SQLitePersistence.bindBlob(stmt, index: 2, sessionToken)
      try sqlite.stepDone(stmt)
    }
    cachedSessionToken = sessionToken
  }
}
