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
//   C++:     Firestore/core/src/local/leveldb_bundle_cache.{h,cc}
//   Android: firebase-firestore/.../local/SQLiteBundleCache.java
//   Web:     packages/firestore/src/local/indexeddb_bundle_cache.ts
// Swift divergence: persists full `BundledQuery` protobuf bytes (including filters, ordering,
// bounds, and limit type) via `LocalSerializer` into `named_queries.bundled_query_proto`.

import Foundation
import SQLite3

/// SQLite implementation of `BundleCache`.
final class SQLiteBundleCache: BundleCache {
  private let sqlite: SQLitePersistence
  private let localSerializer: LocalSerializer
  private var cachedRollbackGen: Int
  private var inMemoryNamedQueries: [RawUTF8Key: NamedQuery] = [:]

  init(sqlite: SQLitePersistence, localSerializer: LocalSerializer) {
    self.sqlite = sqlite
    self.localSerializer = localSerializer
    cachedRollbackGen = sqlite.rollbackGeneration
  }

  func clearInMemoryCaches() {
    inMemoryNamedQueries.removeAll(keepingCapacity: false)
  }

  private func syncCacheWithRollbackGeneration() {
    if cachedRollbackGen != sqlite.rollbackGeneration {
      cachedRollbackGen = sqlite.rollbackGeneration
      inMemoryNamedQueries.removeAll()
    }
  }

  func bundleMetadata(forBundleID bundleID: String) throws -> BundleMetadata? {
    guard sqlite.rawDB != nil else { return nil }
    let sql = """
    SELECT create_time_seconds, create_time_nanos, schema_version, total_documents, total_bytes
    FROM bundles WHERE bundle_id = ?1;
    """
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, bundleID)
      if try sqlite.stepRow(stmt) {
        let sec = sqlite3_column_int64(stmt, 0)
        let nanos = sqlite3_column_int(stmt, 1)
        let ver = sqlite3_column_int(stmt, 2)
        let docs = sqlite3_column_int(stmt, 3)
        let bytes = sqlite3_column_int64(stmt, 4)
        return BundleMetadata(
          bundleID: bundleID,
          schemaVersion: ver,
          createTime: Timestamp(seconds: sec, nanoseconds: nanos),
          totalDocuments: docs,
          totalBytes: bytes
        )
      }
      return nil
    }
  }

  func saveBundleMetadata(_ metadata: BundleMetadata) throws {
    let sql = """
    INSERT INTO bundles
      (bundle_id, create_time_seconds, create_time_nanos,
       schema_version, total_documents, total_bytes)
    VALUES (?1, ?2, ?3, ?4, ?5, ?6)
    ON CONFLICT(bundle_id) DO UPDATE SET
      create_time_seconds = excluded.create_time_seconds,
      create_time_nanos = excluded.create_time_nanos,
      schema_version = excluded.schema_version,
      total_documents = excluded.total_documents,
      total_bytes = excluded.total_bytes;
    """
    try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, metadata.bundleID)
      try SQLitePersistence.bindInt64(stmt, index: 2, metadata.createTime.seconds)
      try SQLitePersistence.bindInt(stmt, index: 3, metadata.createTime.nanoseconds)
      try SQLitePersistence.bindInt(stmt, index: 4, metadata.schemaVersion)
      try SQLitePersistence.bindInt(stmt, index: 5, metadata.totalDocuments)
      try SQLitePersistence.bindInt64(stmt, index: 6, metadata.totalBytes)
      try sqlite.stepDone(stmt)
    }
  }

  func namedQuery(forName name: String) throws -> NamedQuery? {
    guard sqlite.rawDB != nil else { return nil }
    syncCacheWithRollbackGeneration()
    let cacheKey = RawUTF8Key(name)
    if let cached = inMemoryNamedQueries[cacheKey] { return cached }
    let sql = """
    SELECT read_time_seconds, read_time_nanos, bundled_query_proto
    FROM named_queries WHERE name = ?1;
    """
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, name)
      if try sqlite.stepRow(stmt) {
        let sec = sqlite3_column_int64(stmt, 0)
        let nanos = sqlite3_column_int(stmt, 1)
        if let blob = try SQLitePersistence.columnBlob(stmt, index: 2), !blob.isEmpty {
          let bundled = try localSerializer.decodeBundledQuery(blob)
          let named = NamedQuery(
            name: name,
            bundledQuery: bundled,
            readTime: Timestamp(seconds: sec, nanoseconds: nanos)
          )
          inMemoryNamedQueries[cacheKey] = named
          return named
        }
      }
      return nil
    }
  }

  func saveNamedQuery(_ query: NamedQuery) throws {
    syncCacheWithRollbackGeneration()
    let protoBytes = try localSerializer.encodeBundledQuery(query.bundledQuery)
    let sql = """
    INSERT INTO named_queries (name, read_time_seconds, read_time_nanos, bundled_query_proto)
    VALUES (?1, ?2, ?3, ?4)
    ON CONFLICT(name) DO UPDATE SET
      read_time_seconds = excluded.read_time_seconds,
      read_time_nanos = excluded.read_time_nanos,
      bundled_query_proto = excluded.bundled_query_proto;
    """
    try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, query.name)
      try SQLitePersistence.bindInt64(stmt, index: 2, query.readTime.seconds)
      try SQLitePersistence.bindInt(stmt, index: 3, query.readTime.nanoseconds)
      try SQLitePersistence.withStaticBlob(stmt, index: 4, protoBytes) {
        try sqlite.stepDone(stmt)
      }
    }
    inMemoryNamedQueries[RawUTF8Key(query.name)] = query
  }
}
