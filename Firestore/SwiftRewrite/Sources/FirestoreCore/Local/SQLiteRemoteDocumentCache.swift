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
//   C++:     Firestore/core/src/local/leveldb_remote_document_cache.{h,cc}
//   Android: firebase-firestore/.../local/SQLiteRemoteDocumentCache.java
//   Web:     packages/firestore/src/local/indexeddb_remote_document_cache.ts
// Swift divergence: uses chunked `IN (?1, ..., ?N)` prepared statements (chunks of 500) and
// `LocalSerializer` binary protobuf payloads via `libsqlite3`.

import Dispatch
import Foundation
import SQLite3

/// SQLite implementation of `RemoteDocumentCache`.
final class SQLiteRemoteDocumentCache: RemoteDocumentCache, SQLiteRollbackObserver {
  struct RawRowMeta: Sendable {
    let pathOffset: Int
    let pathLength: Int
    let blobOffset: Int
    let blobLength: Int
    let stateRaw: Int32
    let readSec: Int64
    let readNanos: Int32
  }

  struct CollectionPrefixInfo: Sendable {
    let prefixLen: Int
    let parentSegments: [String]
  }

  static let parallelDecodeThreshold = 64
  private static let swiftHeapCostMultiplier = 4

  /// Bounded read-through LRU cache for hot point lookups (`get(_ key:)`), isolated strictly to
  /// `FirestoreClient`'s serial worker executor and invalidated on writes, removals, or rollbacks.
  private final class HotDocumentLRU {
    private final class Node {
      let key: DocumentKey
      var doc: MutableDocument
      var costBytes: Int
      weak var prev: Node?
      var next: Node?

      init(key: DocumentKey, doc: MutableDocument, costBytes: Int) {
        self.key = key
        self.doc = doc
        self.costBytes = costBytes
      }
    }

    private let maxBytes: Int
    private let maxSingleEntryBytes: Int
    private var totalBytes: Int = 0
    private var map: [DocumentKey: Node] = [:]
    private var head: Node?
    private var tail: Node?

    init(maxBytes: Int = 2 * 1024 * 1024, maxSingleEntryBytes: Int = 128 * 1024) {
      self.maxBytes = maxBytes
      self.maxSingleEntryBytes = maxSingleEntryBytes
    }

    deinit {
      tearDownList()
    }

    func get(_ key: DocumentKey) -> MutableDocument? {
      guard let node = map[key] else { return nil }
      moveToHead(node)
      return node.doc
    }

    func updateIfPresent(_ doc: MutableDocument, costBytes: Int) {
      guard let existing = map[doc.key] else { return }
      if costBytes > maxSingleEntryBytes || costBytes > maxBytes {
        remove(doc.key)
        return
      }
      totalBytes += (costBytes - existing.costBytes)
      existing.doc = doc
      existing.costBytes = costBytes
      moveToHead(existing)
      evictIfNeeded()
    }

    func put(_ doc: MutableDocument, costBytes: Int) {
      if costBytes > maxSingleEntryBytes || costBytes > maxBytes {
        remove(doc.key)
        return
      }
      if let existing = map[doc.key] {
        totalBytes += (costBytes - existing.costBytes)
        existing.doc = doc
        existing.costBytes = costBytes
        moveToHead(existing)
      } else {
        let node = Node(key: doc.key, doc: doc, costBytes: costBytes)
        map[doc.key] = node
        totalBytes += costBytes
        insertAtHead(node)
      }
      evictIfNeeded()
    }

    func remove(_ key: DocumentKey) {
      guard let node = map.removeValue(forKey: key) else { return }
      totalBytes -= node.costBytes
      unlink(node)
    }

    func removeAll() {
      map.removeAll(keepingCapacity: false)
      tearDownList()
      totalBytes = 0
    }

    private func tearDownList() {
      var cur = head
      head = nil
      tail = nil
      while let node = cur {
        cur = node.next
        node.next = nil
        node.prev = nil
      }
    }

    private func insertAtHead(_ node: Node) {
      node.prev = nil
      node.next = head
      head?.prev = node
      head = node
      if tail == nil { tail = node }
    }

    private func unlink(_ node: Node) {
      let p = node.prev
      let n = node.next
      if let p { p.next = n } else { head = n }
      if let n { n.prev = p } else { tail = p }
      node.prev = nil
      node.next = nil
    }

    private func moveToHead(_ node: Node) {
      if head === node { return }
      unlink(node)
      insertAtHead(node)
    }

    private func evictIfNeeded() {
      while totalBytes > maxBytes, let oldest = tail {
        map.removeValue(forKey: oldest.key)
        totalBytes -= oldest.costBytes
        unlink(oldest)
      }
    }
  }

  let sqlite: SQLitePersistence
  let localSerializer: LocalSerializer
  private let hotCache = HotDocumentLRU()

  init(sqlite: SQLitePersistence, localSerializer: LocalSerializer) {
    self.sqlite = sqlite
    self.localSerializer = localSerializer
    sqlite.registerRollbackObserver(self)
  }

  func invalidateInMemoryCacheAfterRollback() {
    hotCache.removeAll()
  }

  func clearHotCache() {
    hotCache.removeAll()
  }

  private static func estimatedHeapCost(uncompressedBytes: Int) -> Int {
    uncompressedBytes * swiftHeapCostMultiplier + 512
  }

  func add(_ doc: MutableDocument, readTime: SnapshotVersion) throws {
    guard sqlite.rawDB != nil else {
      throw SQLiteError.execFailed(code: SQLITE_MISUSE, message: "DB closed", sql: "add")
    }
    let encodedPath = EncodedPath.encode(doc.key.path)
    let encodedCollection = EncodedPath.encode(doc.key.collectionPath)
    let collectionGroup = doc.key.collectionGroup
    let payload = try localSerializer.encodeMaybeDocument(doc)

    let sql = """
    INSERT INTO remote_documents
      (path, collection_path, collection_group, document_type,
       read_time_seconds, read_time_nanos, contents)
    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
    ON CONFLICT(path) DO UPDATE SET
      collection_path = excluded.collection_path,
      collection_group = excluded.collection_group,
      document_type = excluded.document_type,
      read_time_seconds = excluded.read_time_seconds,
      read_time_nanos = excluded.read_time_nanos,
      contents = excluded.contents;
    """
    try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, encodedPath)
      try SQLitePersistence.bindUTF8(stmt, index: 2, encodedCollection)
      try SQLitePersistence.bindUTF8(stmt, index: 3, collectionGroup)
      try SQLitePersistence.bindInt(stmt, index: 4, doc.state.rawValue)
      try SQLitePersistence.bindInt64(stmt, index: 5, readTime.seconds)
      try SQLitePersistence.bindInt(stmt, index: 6, readTime.nanoseconds)
      try SQLitePersistence.withStaticBlob(stmt, index: 7, payload) {
        try sqlite.stepDone(stmt)
      }
    }
    let uncompressedLen: Int = payload.withUnsafeBytes { raw in
      LocalBlobCompression.uncompressedByteCount(raw.bindMemory(to: UInt8.self))
    }
    var stored = doc
    stored.readTime = readTime
    hotCache.updateIfPresent(
      stored,
      costBytes: Self.estimatedHeapCost(uncompressedBytes: uncompressedLen)
    )
  }

  func removeAll(_ keys: [DocumentKey]) throws {
    guard sqlite.rawDB != nil else {
      throw SQLiteError.prepareFailed(
        code: SQLITE_MISUSE,
        message: "Database closed",
        sql: "DELETE FROM remote_documents"
      )
    }
    guard !keys.isEmpty else { return }
    let chunkSize = SQLitePersistence.maxBatchChunkSize
    var start = 0
    while start < keys.count {
      let end = min(start + chunkSize, keys.count)
      let slice = keys[start ..< end]
      let placeholders = (1 ... slice.count).map { "?\($0)" }.joined(separator: ", ")
      let sql = "DELETE FROM remote_documents WHERE path IN (\(placeholders));"
      let shouldCache = slice.count <= 16 || slice.count == chunkSize
      try sqlite.withPreparedStatement(sql, cache: shouldCache) { stmt in
        for (offset, key) in slice.enumerated() {
          let enc = EncodedPath.encode(key.path)
          try SQLitePersistence.bindUTF8(stmt, index: Int32(offset + 1), enc)
        }
        try sqlite.stepDone(stmt)
      }
      for k in slice {
        hotCache.remove(k)
      }
      start = end
    }
  }

  func get(_ key: DocumentKey) throws -> MutableDocument {
    guard sqlite.rawDB != nil else { return MutableDocument(key: key, state: .invalid) }
    if let cached = hotCache.get(key) {
      return cached
    }
    let sql = """
    SELECT document_type, read_time_seconds, read_time_nanos, contents
    FROM remote_documents WHERE path = ?1;
    """
    let enc = EncodedPath.encode(key.path)
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, enc)
      if try sqlite.stepRow(stmt) {
        let blobPtr = sqlite3_column_blob(stmt, 3)
        let blobLen = Int(sqlite3_column_bytes(stmt, 3))
        let uncompressedLen: Int
        if let blobPtr, blobLen > 0 {
          // SAFETY: SQLite keeps `blobPtr` valid for `blobLen` bytes until statement reset.
          let buf = UnsafeBufferPointer(
            start: blobPtr.assumingMemoryBound(to: UInt8.self), count: blobLen
          )
          uncompressedLen = LocalBlobCompression.uncompressedByteCount(buf)
        } else {
          uncompressedLen = 0
        }
        let doc = try decodeRow(key: key, stmt: stmt, colOffset: 0)
        hotCache.put(doc, costBytes: Self.estimatedHeapCost(uncompressedBytes: uncompressedLen))
        return doc
      }
      return MutableDocument(key: key, state: .invalid)
    }
  }

  /// Batches lookups into chunked `WHERE path IN (?1, ..., ?N)` queries (`O(ceil(N/500))`
  /// statements, each using the primary-key B-tree index with zero full-table scans).
  func getAll(_ keys: [DocumentKey]) throws -> [DocumentKey: MutableDocument] {
    try fetchBatch(keys, metadataOnly: false)
  }

  func getAllMetadata(_ keys: [DocumentKey]) throws -> [DocumentKey: MutableDocument] {
    try fetchBatch(keys, metadataOnly: true)
  }

  private func fetchBatch(_ keys: [DocumentKey],
                          metadataOnly: Bool) throws -> [DocumentKey: MutableDocument] {
    guard !keys.isEmpty else { return [:] }
    guard sqlite.rawDB != nil else {
      var invalid: [DocumentKey: MutableDocument] = [:]
      for k in keys {
        invalid[k] = MutableDocument(key: k, state: .invalid)
      }
      return invalid
    }

    var out: [DocumentKey: MutableDocument] = [:]
    out.reserveCapacity(keys.count)
    var missingKeys: [DocumentKey] = []
    missingKeys.reserveCapacity(keys.count)
    for k in keys {
      if let cached = hotCache.get(k) {
        out[k] = cached
      } else if out[k] == nil {
        out[k] = MutableDocument(key: k, state: .invalid)
        missingKeys.append(k)
      }
    }
    guard !missingKeys.isEmpty else { return out }

    let chunkSize = SQLitePersistence.maxBatchChunkSize
    var start = 0
    while start < missingKeys.count {
      let end = min(start + chunkSize, missingKeys.count)
      try fetchChunk(missingKeys[start ..< end], metadataOnly: metadataOnly, into: &out)
      start = end
    }
    return out
  }

  private func fetchChunk(_ chunk: ArraySlice<DocumentKey>,
                          metadataOnly: Bool,
                          into out: inout [DocumentKey: MutableDocument]) throws {
    let placeholders = (1 ... chunk.count).map { "?\($0)" }.joined(separator: ", ")
    let sql = """
    SELECT path, document_type, read_time_seconds, read_time_nanos, contents
    FROM remote_documents
    WHERE path IN (\(placeholders));
    """
    let shouldCache = chunk.count <= 16 || chunk.count == SQLitePersistence.maxBatchChunkSize
    try sqlite.withPreparedStatement(sql, cache: shouldCache) { stmt in
      for (offset, key) in chunk.enumerated() {
        let enc = EncodedPath.encode(key.path)
        try SQLitePersistence.bindUTF8(stmt, index: Int32(offset + 1), enc)
      }
      try sqlite.stepRows(stmt) {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return }
        let byteCount = Int(sqlite3_column_bytes(stmt, 0))
        // SAFETY: SQLite guarantees `rawPtr` is valid for `byteCount` bytes until the next step.
        let resPath = try EncodedPath.decodeUTF8(UnsafeBufferPointer(
          start: rawPtr,
          count: byteCount
        ))
        let key = DocumentKey(path: resPath)
        out[key] = try decodeRow(key: key, stmt: stmt, colOffset: 1, metadataOnly: metadataOnly)
      }
    }
  }

  func getDocumentsMatchingQuery(_ query: Query,
                                 offset: IndexOffset,
                                 context: QueryContext?) throws
    -> [DocumentKey: MutableDocument] {
    let isFullScan = (offset == .none)
    let wirePredicate = isFullScan ? WireFieldPredicate.extract(from: query) : nil
    var scannedRowCount = 0
    let docs: [DocumentKey: MutableDocument]
    if let cg = query.collectionGroup {
      if isFullScan || !offset.documentKey.path.segments.isEmpty || offset.readTime == .zero {
        docs = try getDocumentsInCollectionGroup(
          cg,
          sinceOffset: offset,
          wirePredicate: wirePredicate,
          scannedRowCount: &scannedRowCount
        )
      } else {
        docs = try getDocumentsInCollectionGroup(
          cg,
          sinceReadTime: offset.readTime,
          wirePredicate: nil
        )
        scannedRowCount = docs.count
      }
    } else {
      if isFullScan || !offset.documentKey.path.segments.isEmpty || offset.readTime == .zero {
        docs = try getDocumentsInCollection(
          query.path,
          sinceOffset: offset,
          wirePredicate: wirePredicate,
          scannedRowCount: &scannedRowCount
        )
      } else {
        docs = try getDocumentsInCollection(
          query.path,
          sinceReadTime: offset.readTime,
          wirePredicate: nil
        )
        scannedRowCount = docs.count
      }
    }
    context?.incrementDocumentReadCount(by: scannedRowCount)
    return docs
  }

  func getDocumentsInCollection(_ path: ResourcePath,
                                sinceReadTime: SnapshotVersion) throws
    -> [DocumentKey: MutableDocument] {
    try getDocumentsInCollection(path, sinceReadTime: sinceReadTime, wirePredicate: nil)
  }

  private func getDocumentsInCollection(_ path: ResourcePath,
                                        sinceReadTime: SnapshotVersion,
                                        wirePredicate: WireFieldPredicate?) throws
    -> [DocumentKey: MutableDocument] {
    guard sqlite.rawDB != nil else { return [:] }
    let colEnc = EncodedPath.encode(path)
    let sql: String
    if sinceReadTime == .zero {
      sql = """
      SELECT path, document_type, read_time_seconds, read_time_nanos, contents
      FROM remote_documents
      WHERE collection_path = ?1 AND document_type = 1;
      """
    } else {
      sql = """
      SELECT path, document_type, read_time_seconds, read_time_nanos, contents
      FROM remote_documents
      WHERE collection_path = ?1 AND document_type=1
        AND (read_time_seconds, read_time_nanos) > (?2, ?3);
      """
    }
    let prefixInfo = CollectionPrefixInfo(
      prefixLen: colEnc.utf8.count,
      parentSegments: path.segments
    )
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, colEnc)
      if sinceReadTime != .zero {
        try SQLitePersistence.bindInt64(stmt, index: 2, sinceReadTime.seconds)
        try SQLitePersistence.bindInt(stmt, index: 3, sinceReadTime.nanoseconds)
      }
      var unusedCount = 0
      return try collectAndDecodeScanRows(
        stmt: stmt,
        wirePredicate: wirePredicate,
        knownPrefix: prefixInfo,
        scannedRowCount: &unusedCount
      )
    }
  }

  private func getDocumentsInCollection(_ path: ResourcePath,
                                        sinceOffset: IndexOffset,
                                        wirePredicate: WireFieldPredicate?,
                                        scannedRowCount: inout Int) throws
    -> [DocumentKey: MutableDocument] {
    guard sqlite.rawDB != nil else { return [:] }
    let colEnc = EncodedPath.encode(path)
    let isFullScan = (sinceOffset == .none)
    let sql: String
    if isFullScan {
      sql = """
      SELECT path, document_type, read_time_seconds, read_time_nanos, contents
      FROM remote_documents
      WHERE collection_path = ?1 AND document_type = 1;
      """
    } else {
      sql = """
      SELECT path, document_type, read_time_seconds, read_time_nanos, contents
      FROM remote_documents
      WHERE collection_path = ?1 AND document_type=1
        AND (read_time_seconds, read_time_nanos) >= (?2, ?3);
      """
    }
    let prefixInfo = CollectionPrefixInfo(
      prefixLen: colEnc.utf8.count,
      parentSegments: path.segments
    )
    let decoded: [DocumentKey: MutableDocument] = try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, colEnc)
      if !isFullScan {
        try SQLitePersistence.bindInt64(stmt, index: 2, sinceOffset.readTime.seconds)
        try SQLitePersistence.bindInt(stmt, index: 3, sinceOffset.readTime.nanoseconds)
      }
      return try collectAndDecodeScanRows(
        stmt: stmt,
        wirePredicate: isFullScan ? wirePredicate : nil,
        knownPrefix: prefixInfo,
        scannedRowCount: &scannedRowCount
      )
    }
    if isFullScan {
      return decoded
    }
    return Self.filterDeltaByOffset(decoded, sinceOffset: sinceOffset)
  }

  func getDocumentsInCollectionGroup(_ collectionGroup: String,
                                     sinceReadTime: SnapshotVersion) throws
    -> [DocumentKey: MutableDocument] {
    try getDocumentsInCollectionGroup(
      collectionGroup,
      sinceReadTime: sinceReadTime,
      wirePredicate: nil
    )
  }
}
