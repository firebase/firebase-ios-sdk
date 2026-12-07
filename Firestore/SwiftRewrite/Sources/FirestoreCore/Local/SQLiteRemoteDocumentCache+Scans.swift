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
// Swift divergence: collection-group scans, slab-buffered parallel protobuf decoding, and row
// decoders for `SQLiteRemoteDocumentCache`.

import Dispatch
import Foundation
import SQLite3

extension SQLiteRemoteDocumentCache {
  func getDocumentsInCollectionGroup(_ collectionGroup: String,
                                     sinceReadTime: SnapshotVersion,
                                     wirePredicate: WireFieldPredicate?) throws
    -> [DocumentKey: MutableDocument] {
    guard sqlite.rawDB != nil else { return [:] }
    let sql: String
    if sinceReadTime == .zero {
      sql = """
      SELECT path, document_type, read_time_seconds, read_time_nanos, contents
      FROM remote_documents
      WHERE collection_group = ?1 AND document_type = 1;
      """
    } else {
      sql = """
      SELECT path, document_type, read_time_seconds, read_time_nanos, contents
      FROM remote_documents
      WHERE collection_group = ?1 AND document_type=1
        AND (read_time_seconds, read_time_nanos) > (?2, ?3);
      """
    }
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, collectionGroup)
      if sinceReadTime != .zero {
        try SQLitePersistence.bindInt64(stmt, index: 2, sinceReadTime.seconds)
        try SQLitePersistence.bindInt(stmt, index: 3, sinceReadTime.nanoseconds)
      }
      var unusedCount = 0
      return try collectAndDecodeScanRows(
        stmt: stmt,
        wirePredicate: wirePredicate,
        knownPrefix: nil,
        scannedRowCount: &unusedCount
      )
    }
  }

  func getDocumentsInCollectionGroup(_ collectionGroup: String,
                                     sinceOffset: IndexOffset,
                                     wirePredicate: WireFieldPredicate?,
                                     scannedRowCount: inout Int) throws
    -> [DocumentKey: MutableDocument] {
    guard sqlite.rawDB != nil else { return [:] }
    let isFullScan = (sinceOffset == .none)
    let sql: String
    if isFullScan {
      sql = """
      SELECT path, document_type, read_time_seconds, read_time_nanos, contents
      FROM remote_documents
      WHERE collection_group = ?1 AND document_type = 1;
      """
    } else {
      sql = """
      SELECT path, document_type, read_time_seconds, read_time_nanos, contents
      FROM remote_documents
      WHERE collection_group = ?1 AND document_type=1
        AND (read_time_seconds, read_time_nanos) >= (?2, ?3);
      """
    }
    let decoded: [DocumentKey: MutableDocument] = try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, collectionGroup)
      if !isFullScan {
        try SQLitePersistence.bindInt64(stmt, index: 2, sinceOffset.readTime.seconds)
        try SQLitePersistence.bindInt(stmt, index: 3, sinceOffset.readTime.nanoseconds)
      }
      return try collectAndDecodeScanRows(
        stmt: stmt,
        wirePredicate: isFullScan ? wirePredicate : nil,
        knownPrefix: nil,
        scannedRowCount: &scannedRowCount
      )
    }
    if isFullScan {
      return decoded
    }
    return Self.filterDeltaByOffset(decoded, sinceOffset: sinceOffset)
  }

  /// Bounded collection-group pagination for incremental index backfilling, using
  /// `idx_remote_docs_group` and optionally including `.noDocument` tombstones so deletions
  /// applied under other users purge stale `index_entries`.
  func getDocumentsInCollectionGroup(_ collectionGroup: String,
                                     after offset: IndexOffset,
                                     limit: Int,
                                     includeTombstones: Bool) throws
    -> [DocumentKey: MutableDocument] {
    guard sqlite.rawDB != nil, limit > 0 else { return [:] }
    let sqlLimit = Int32(clamping: limit)
    let typeFilter = includeTombstones ? "" : " AND document_type=1"
    let hasCursor = (offset.readTime != .zero || !offset.documentKey.path.segments.isEmpty)
    let sql: String
    if hasCursor {
      sql = """
      SELECT path, document_type, read_time_seconds, read_time_nanos, contents
      FROM remote_documents
      WHERE collection_group = ?1\(typeFilter)
        AND (read_time_seconds, read_time_nanos, path) > (?2, ?3, ?4)
      ORDER BY read_time_seconds ASC, read_time_nanos ASC, path ASC
      LIMIT ?5;
      """
    } else {
      sql = """
      SELECT path, document_type, read_time_seconds, read_time_nanos, contents
      FROM remote_documents
      WHERE collection_group = ?1\(typeFilter)
      ORDER BY read_time_seconds ASC, read_time_nanos ASC, path ASC
      LIMIT ?2;
      """
    }
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindUTF8(stmt, index: 1, collectionGroup)
      if hasCursor {
        let encodedKey = offset.documentKey.path.segments.isEmpty
          ? ""
          : EncodedPath.encode(offset.documentKey.path)
        try SQLitePersistence.bindInt64(stmt, index: 2, offset.readTime.seconds)
        try SQLitePersistence.bindInt(stmt, index: 3, offset.readTime.nanoseconds)
        try SQLitePersistence.bindUTF8(stmt, index: 4, encodedKey)
        try SQLitePersistence.bindInt(stmt, index: 5, sqlLimit)
      } else {
        try SQLitePersistence.bindInt(stmt, index: 2, sqlLimit)
      }
      var unusedCount = 0
      return try collectAndDecodeScanRows(
        stmt: stmt,
        wirePredicate: nil,
        knownPrefix: nil,
        scannedRowCount: &unusedCount
      )
    }
  }

  /// Filters rows returned at `(read_time_seconds, read_time_nanos) >= sinceOffset.readTime` so
  /// documents sharing the exact tie timestamp are kept whenever they sort after
  /// `sinceOffset.documentKey` under either `ResourcePath.compare` or `EncodedPath` order.
  static func filterDeltaByOffset(_ docs: [DocumentKey: MutableDocument],
                                  sinceOffset: IndexOffset)
    -> [DocumentKey: MutableDocument] {
    let offsetHasKey = !sinceOffset.documentKey.path.segments.isEmpty
    let encodedOffset = offsetHasKey ? EncodedPath.encode(sinceOffset.documentKey.path) : ""
    return docs.filter { key, doc in
      if doc.readTime != sinceOffset.readTime {
        return doc.readTime > sinceOffset.readTime
      }
      if !offsetHasKey {
        return true
      }
      if key > sinceOffset.documentKey {
        return true
      }
      return FirestoreCompare.utf8Less(encodedOffset, EncodedPath.encode(key.path))
    }
  }

  func collectAndDecodeScanRows(stmt: OpaquePointer,
                                wirePredicate: WireFieldPredicate?,
                                knownPrefix: CollectionPrefixInfo?,
                                scannedRowCount: inout Int) throws
    -> [DocumentKey: MutableDocument] {
    var pathSlab: [UInt8] = []
    var blobSlab: [UInt8] = []
    var entries: [RawRowMeta] = []
    var decompressScratch: [UInt8] = []
    let remoteSerializer = localSerializer.remoteSerializer

    try sqlite.stepRows(stmt) {
      scannedRowCount += 1
      let typeRaw = sqlite3_column_int(stmt, 1)
      let blobPtr = sqlite3_column_blob(stmt, 4)
      let blobLen = Int(sqlite3_column_bytes(stmt, 4))
      var reusedDecompressedScratch = false

      if let wirePredicate {
        guard typeRaw == MutableDocument.State.found.rawValue, let blobPtr, blobLen > 0 else {
          return
        }
        // SAFETY: SQLite keeps `blobPtr` valid for `blobLen` bytes until the next `sqlite3_step`.
        let rawBuf = UnsafeBufferPointer(
          start: blobPtr.assumingMemoryBound(to: UInt8.self), count: blobLen
        )
        let eval = wirePredicate.evaluateWithScratch(
          maybeDocumentBytes: rawBuf,
          serializer: remoteSerializer,
          scratch: &decompressScratch
        )
        if !eval.matches { return }
        reusedDecompressedScratch = eval.usedScratch
      }

      guard let pathPtr = sqlite3_column_text(stmt, 0) else { return }
      let pathLen = Int(sqlite3_column_bytes(stmt, 0))
      let pathOffset = pathSlab.count
      // SAFETY: SQLite keeps `pathPtr` valid for `pathLen` bytes until the next `sqlite3_step`.
      pathSlab.append(contentsOf: UnsafeBufferPointer(start: pathPtr, count: pathLen))

      let blobOffset = blobSlab.count
      let storedBlobLen: Int
      if reusedDecompressedScratch {
        blobSlab.append(contentsOf: decompressScratch)
        storedBlobLen = decompressScratch.count
      } else if let blobPtr, blobLen > 0 {
        // SAFETY: SQLite keeps `blobPtr` valid for `blobLen` bytes until the next `sqlite3_step`.
        blobSlab.append(
          contentsOf: UnsafeBufferPointer(
            start: blobPtr.assumingMemoryBound(to: UInt8.self),
            count: blobLen
          )
        )
        storedBlobLen = blobLen
      } else {
        storedBlobLen = 0
      }

      entries.append(
        RawRowMeta(
          pathOffset: pathOffset,
          pathLength: pathLen,
          blobOffset: blobOffset,
          blobLength: storedBlobLen,
          stateRaw: typeRaw,
          readSec: sqlite3_column_int64(stmt, 2),
          readNanos: sqlite3_column_int(stmt, 3)
        )
      )
    }

    guard !entries.isEmpty else { return [:] }
    return try decodeCollectedRows(
      entries: entries,
      pathSlab: pathSlab,
      blobSlab: blobSlab,
      knownPrefix: knownPrefix
    )
  }

  private func decodeCollectedRows(entries: [RawRowMeta],
                                   pathSlab: [UInt8],
                                   blobSlab: [UInt8],
                                   knownPrefix: CollectionPrefixInfo?) throws
    -> [DocumentKey: MutableDocument] {
    let serializer = localSerializer
    let workerCount =
      entries.count >= Self.parallelDecodeThreshold
        ? min(
          ProcessInfo.processInfo.activeProcessorCount,
          max(1, entries.count / Self.parallelDecodeThreshold)
        )
        : 1

    if workerCount <= 1 {
      return try pathSlab.withUnsafeBufferPointer { pathBuf in
        try blobSlab.withUnsafeBufferPointer { blobBuf in
          var out: [DocumentKey: MutableDocument] = [:]
          out.reserveCapacity(entries.count)
          let pathBase = pathBuf.baseAddress
          let blobBase = blobBuf.baseAddress
          for meta in entries {
            let (key, doc) = try Self.decodeOneMeta(
              meta,
              pathBase: pathBase,
              blobBase: blobBase,
              knownPrefix: knownPrefix,
              serializer: serializer
            )
            out[key] = doc
          }
          return out
        }
      }
    }

    let chunkSize = (entries.count + workerCount - 1) / workerCount
    let chunkCount = (entries.count + chunkSize - 1) / chunkSize
    typealias ChunkResult = Result<[(DocumentKey, MutableDocument)], any Error>
    // SAFETY: `resultsPtr` is allocated for `chunkCount` elements, outlives the synchronous
    // `DispatchQueue.concurrentPerform` join, and is deinitialized/deallocated in `defer`.
    let resultsPtr = UnsafeMutablePointer<ChunkResult?>.allocate(capacity: chunkCount)
    resultsPtr.initialize(repeating: nil, count: chunkCount)
    defer {
      resultsPtr.deinitialize(count: chunkCount)
      resultsPtr.deallocate()
    }
    // SAFETY: `concurrentPerform` joins all workers before returning and each worker writes only
    // to its own disjoint slot `chunkIdx`, avoiding shared mutable access.
    let resultsAddr = UInt(bitPattern: resultsPtr)

    DispatchQueue.concurrentPerform(iterations: chunkCount) { chunkIdx in
      let start = chunkIdx * chunkSize
      let end = min(start + chunkSize, entries.count)
      var localPairs: [(DocumentKey, MutableDocument)] = []
      localPairs.reserveCapacity(end - start)
      let chunkResult: ChunkResult
      do {
        try pathSlab.withUnsafeBufferPointer { pathBuf in
          try blobSlab.withUnsafeBufferPointer { blobBuf in
            let pathBase = pathBuf.baseAddress
            let blobBase = blobBuf.baseAddress
            for i in start ..< end {
              try localPairs.append(
                Self.decodeOneMeta(
                  entries[i],
                  pathBase: pathBase,
                  blobBase: blobBase,
                  knownPrefix: knownPrefix,
                  serializer: serializer
                )
              )
            }
          }
        }
        chunkResult = .success(localPairs)
      } catch {
        chunkResult = .failure(error)
      }
      // SAFETY: `resultsAddr` addresses the live `resultsPtr` buffer and `chunkIdx` is unique.
      if let slotBase = UnsafeMutablePointer<ChunkResult?>(bitPattern: resultsAddr) {
        slotBase[chunkIdx] = chunkResult
      }
    }

    var out: [DocumentKey: MutableDocument] = [:]
    out.reserveCapacity(entries.count)
    for c in 0 ..< chunkCount {
      guard let res = resultsPtr[c] else { continue }
      let pairs = try res.get()
      for (k, d) in pairs {
        out[k] = d
      }
    }
    return out
  }

  // SAFETY: `pathBase` and `blobBase` point into immutable slab arrays valid across `decodeOneMeta`.
  private static func decodeOneMeta(_ meta: RawRowMeta,
                                    pathBase: UnsafePointer<UInt8>?,
                                    blobBase: UnsafePointer<UInt8>?,
                                    knownPrefix: CollectionPrefixInfo?,
                                    serializer: LocalSerializer) throws -> (
    DocumentKey,
    MutableDocument
  ) {
    let key: DocumentKey
    guard let pathBase, meta.pathLength > 0 else {
      throw SQLiteError.invalidEncodedPath("Empty encoded path in remote_documents")
    }
    // SAFETY: `meta.pathOffset ..< meta.pathOffset + meta.pathLength` was appended into `pathSlab`.
    let pSlice = UnsafeBufferPointer(start: pathBase + meta.pathOffset, count: meta.pathLength)
    if let knownPrefix {
      key = try EncodedPath.decodeDocumentKey(
        pSlice,
        knownCollectionPrefixUTF8: knownPrefix.prefixLen,
        parentSegments: knownPrefix.parentSegments
      )
    } else {
      key = try DocumentKey(path: EncodedPath.decodeUTF8(pSlice))
    }
    let state = MutableDocument.State(rawValue: meta.stateRaw) ?? .invalid
    let readTime = Timestamp(seconds: meta.readSec, nanoseconds: meta.readNanos)
    let doc: MutableDocument
    if let blobBase, meta.blobLength > 0 {
      // SAFETY: `meta.blobOffset ..< meta.blobOffset + meta.blobLength` was appended into `blobSlab`.
      let bSlice = UnsafeBufferPointer(start: blobBase + meta.blobOffset, count: meta.blobLength)
      doc = try serializer.decodeMaybeDocument(
        bytes: bSlice,
        key: key,
        state: state,
        readTime: readTime
      )
    } else {
      doc = MutableDocument(key: key, state: state, version: .zero, readTime: readTime)
    }
    return (key, doc)
  }

  func allKeys() throws -> [DocumentKey] {
    guard sqlite.rawDB != nil else { return [] }
    let sql = "SELECT path FROM remote_documents WHERE path >= '';"
    return try sqlite.withPreparedStatement(sql) { stmt in
      var out: [DocumentKey] = []
      try sqlite.stepRows(stmt) {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return }
        let byteCount = Int(sqlite3_column_bytes(stmt, 0))
        // SAFETY: SQLite keeps `rawPtr` valid for `byteCount` bytes until the next `sqlite3_step`.
        let buf = UnsafeBufferPointer(start: rawPtr, count: byteCount)
        try out.append(DocumentKey(path: EncodedPath.decodeUTF8(buf)))
      }
      return out
    }
  }

  func decodeRow(key: DocumentKey,
                 stmt: OpaquePointer,
                 colOffset: Int32,
                 metadataOnly: Bool = false) throws -> MutableDocument {
    let typeRaw = sqlite3_column_int(stmt, colOffset)
    let readSec = sqlite3_column_int64(stmt, colOffset + 1)
    let readNanos = sqlite3_column_int(stmt, colOffset + 2)
    let state = MutableDocument.State(rawValue: typeRaw) ?? .invalid
    let readTime = Timestamp(seconds: readSec, nanoseconds: readNanos)

    let blobPtr = sqlite3_column_blob(stmt, colOffset + 3)
    let blobLen = Int(sqlite3_column_bytes(stmt, colOffset + 3))
    guard let blobPtr, blobLen > 0 else {
      return MutableDocument(key: key, state: state, version: .zero, readTime: readTime)
    }
    // SAFETY: SQLite keeps `blobPtr` valid for `blobLen` bytes until the statement resets.
    let buf = UnsafeBufferPointer(
      start: blobPtr.assumingMemoryBound(to: UInt8.self),
      count: blobLen
    )
    if metadataOnly {
      return try localSerializer.decodeMaybeDocumentMetadata(
        bytes: buf,
        key: key,
        state: state,
        readTime: readTime
      )
    }
    return try localSerializer.decodeMaybeDocument(
      bytes: buf,
      key: key,
      state: state,
      readTime: readTime
    )
  }
}
