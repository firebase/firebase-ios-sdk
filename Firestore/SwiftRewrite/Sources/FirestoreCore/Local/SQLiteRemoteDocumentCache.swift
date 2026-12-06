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
final class SQLiteRemoteDocumentCache: RemoteDocumentCache {
  private struct RawRowMeta: Sendable {
    let pathOffset: Int
    let pathLength: Int
    let blobOffset: Int
    let blobLength: Int
    let stateRaw: Int32
    let readSec: Int64
    let readNanos: Int32
  }

  private struct CollectionPrefixInfo: Sendable {
    let prefixLen: Int
    let parentSegments: [String]
  }

  private static let parallelDecodeThreshold = 64

  /// Bounded read-through LRU cache for hot point lookups (`get(_ key:)`), isolated strictly to
  /// `FirestoreClient`'s serial worker executor and invalidated on writes, removals, or rollbacks.
  private final class HotDocumentLRU {
    private final class Node {
      let key: DocumentKey
      var doc: MutableDocument
      var costBytes: Int
      var prev: Node?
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

    init(maxBytes: Int = 2 * 1024 * 1024, maxSingleEntryBytes: Int = 64 * 1024) {
      self.maxBytes = maxBytes
      self.maxSingleEntryBytes = maxSingleEntryBytes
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
      head = nil
      tail = nil
      totalBytes = 0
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

  private let sqlite: SQLitePersistence
  private let localSerializer: LocalSerializer
  private let hotCache = HotDocumentLRU()
  private var cachedRollbackGen: Int

  init(sqlite: SQLitePersistence, localSerializer: LocalSerializer) {
    self.sqlite = sqlite
    self.localSerializer = localSerializer
    self.cachedRollbackGen = sqlite.rollbackGeneration
  }

  private func syncHotCacheWithRollbackGeneration() {
    if cachedRollbackGen != sqlite.rollbackGeneration {
      cachedRollbackGen = sqlite.rollbackGeneration
      hotCache.removeAll()
    }
  }

  func clearHotCache() {
    hotCache.removeAll()
  }

  func add(_ doc: MutableDocument, readTime: SnapshotVersion) throws {
    guard let db = sqlite.rawDB else {
      throw SQLiteError.execFailed(code: SQLITE_MISUSE, message: "DB closed", sql: "add")
    }
    let encodedPath = EncodedPath.encode(doc.key.path)
    let encodedCollection = EncodedPath.encode(doc.key.collectionPath)
    let collectionGroup = doc.key.collectionGroup
    let payload = try localSerializer.encodeMaybeDocument(doc)

    let sql = """
      INSERT INTO remote_documents
        (path, collection_path, collection_group, document_type, read_time_seconds, read_time_nanos, contents)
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
      try encodedPath.withCString { pathC in
        try encodedCollection.withCString { colC in
          try collectionGroup.withCString { grpC in
            try payload.withUnsafeBytes { raw in
              sqlite3_bind_text(stmt, 1, pathC, -1, SQLitePersistence.staticDestructor)
              sqlite3_bind_text(stmt, 2, colC, -1, SQLitePersistence.staticDestructor)
              sqlite3_bind_text(stmt, 3, grpC, -1, SQLitePersistence.staticDestructor)
              sqlite3_bind_int(stmt, 4, doc.state.rawValue)
              sqlite3_bind_int64(stmt, 5, readTime.seconds)
              sqlite3_bind_int(stmt, 6, readTime.nanoseconds)
              _ = sqlite3_bind_blob(stmt, 7, raw.baseAddress, Int32(raw.count), SQLitePersistence.staticDestructor)
              let step = sqlite3_step(stmt)
              guard step == SQLITE_DONE else {
                throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
              }
            }
          }
        }
      }
    }
    syncHotCacheWithRollbackGeneration()
    let uncompressedCost: Int = payload.withUnsafeBytes { raw in
      LocalBlobCompression.uncompressedByteCount(raw.bindMemory(to: UInt8.self)) + 256
    }
    var stored = doc
    stored.readTime = readTime
    hotCache.updateIfPresent(stored, costBytes: uncompressedCost)
  }

  func removeAll(_ keys: [DocumentKey]) throws {
    guard !keys.isEmpty, let db = sqlite.rawDB else { return }
    syncHotCacheWithRollbackGeneration()
    for k in keys { hotCache.remove(k) }
    let chunkSize = SQLitePersistence.maxBatchChunkSize
    var start = 0
    while start < keys.count {
      let end = min(start + chunkSize, keys.count)
      let slice = keys[start..<end]
      let placeholders = (1...slice.count).map { "?\($0)" }.joined(separator: ", ")
      let sql = "DELETE FROM remote_documents WHERE path IN (\(placeholders));"
      let shouldCache = slice.count <= 16 || slice.count == chunkSize
      try sqlite.withPreparedStatement(sql, cache: shouldCache) { stmt in
        for (offset, key) in slice.enumerated() {
          let enc = EncodedPath.encode(key.path)
          sqlite3_bind_text(stmt, Int32(offset + 1), enc, -1, SQLitePersistence.transientDestructor)
        }
        let step = sqlite3_step(stmt)
        guard step == SQLITE_DONE else {
          throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
        }
      }
      start = end
    }
  }

  func get(_ key: DocumentKey) throws -> MutableDocument {
    guard sqlite.rawDB != nil else { return MutableDocument(key: key, state: .invalid) }
    syncHotCacheWithRollbackGeneration()
    if let cached = hotCache.get(key) {
      return cached
    }
    let sql = "SELECT document_type, read_time_seconds, read_time_nanos, contents FROM remote_documents WHERE path = ?1;"
    let enc = EncodedPath.encode(key.path)
    return try sqlite.withPreparedStatement(sql) { stmt in
      try enc.withCString { cstr in
        sqlite3_bind_text(stmt, 1, cstr, -1, SQLitePersistence.staticDestructor)
        if sqlite3_step(stmt) == SQLITE_ROW {
          let blobPtr = sqlite3_column_blob(stmt, 3)
          let blobLen = Int(sqlite3_column_bytes(stmt, 3))
          let uncompressedLen: Int
          if let blobPtr, blobLen > 0 {
            let buf = UnsafeBufferPointer(start: blobPtr.assumingMemoryBound(to: UInt8.self), count: blobLen)
            uncompressedLen = LocalBlobCompression.uncompressedByteCount(buf)
          } else {
            uncompressedLen = 0
          }
          let doc = try decodeRow(key: key, stmt: stmt, colOffset: 0)
          hotCache.put(doc, costBytes: uncompressedLen + 256)
          return doc
        }
        return MutableDocument(key: key, state: .invalid)
      }
    }
  }

  /// Batches lookups into chunked `WHERE path IN (?1, ..., ?N)` queries (`O(ceil(N/500))`
  /// statements, each using the primary-key B-tree index with zero full-table scans).
  func getAll(_ keys: [DocumentKey]) throws -> [DocumentKey: MutableDocument] {
    guard !keys.isEmpty else { return [:] }
    guard sqlite.rawDB != nil else {
      var invalid: [DocumentKey: MutableDocument] = [:]
      for k in keys { invalid[k] = MutableDocument(key: k, state: .invalid) }
      return invalid
    }

    var out: [DocumentKey: MutableDocument] = [:]
    out.reserveCapacity(keys.count)
    syncHotCacheWithRollbackGeneration()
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
      try fetchChunk(missingKeys[start..<end], metadataOnly: false, into: &out)
      start = end
    }
    return out
  }

  func getAllMetadata(_ keys: [DocumentKey]) throws -> [DocumentKey: MutableDocument] {
    guard !keys.isEmpty else { return [:] }
    guard sqlite.rawDB != nil else {
      var invalid: [DocumentKey: MutableDocument] = [:]
      for k in keys { invalid[k] = MutableDocument(key: k, state: .invalid) }
      return invalid
    }

    var out: [DocumentKey: MutableDocument] = [:]
    out.reserveCapacity(keys.count)
    syncHotCacheWithRollbackGeneration()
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
      try fetchChunk(missingKeys[start..<end], metadataOnly: true, into: &out)
      start = end
    }
    return out
  }

  private func fetchChunk(
    _ chunk: ArraySlice<DocumentKey>,
    metadataOnly: Bool,
    into out: inout [DocumentKey: MutableDocument]
  ) throws {
    let placeholders = (1...chunk.count).map { "?\($0)" }.joined(separator: ", ")
    let sql = """
      SELECT path, document_type, read_time_seconds, read_time_nanos, contents
      FROM remote_documents
      WHERE path IN (\(placeholders));
      """
    let shouldCache = chunk.count <= 16 || chunk.count == SQLitePersistence.maxBatchChunkSize
    try sqlite.withPreparedStatement(sql, cache: shouldCache) { stmt in
      for (offset, key) in chunk.enumerated() {
        let enc = EncodedPath.encode(key.path)
        sqlite3_bind_text(stmt, Int32(offset + 1), enc, -1, SQLitePersistence.transientDestructor)
      }
      while sqlite3_step(stmt) == SQLITE_ROW {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { continue }
        let byteCount = Int(sqlite3_column_bytes(stmt, 0))
        let resPath = try EncodedPath.decodeUTF8(UnsafeBufferPointer(start: rawPtr, count: byteCount))
        let key = DocumentKey(path: resPath)
        out[key] = try decodeRow(key: key, stmt: stmt, colOffset: 1, metadataOnly: metadataOnly)
      }
    }
  }

  func getDocumentsInCollection(
    _ path: ResourcePath,
    sinceReadTime: SnapshotVersion
  ) throws -> [DocumentKey: MutableDocument] {
    try getDocumentsInCollection(path, sinceReadTime: sinceReadTime, wirePredicate: nil)
  }

  func getDocumentsInCollection(
    _ path: ResourcePath,
    sinceReadTime: SnapshotVersion,
    wirePredicate: WireFieldPredicate?
  ) throws -> [DocumentKey: MutableDocument] {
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
        WHERE collection_path = ?1
          AND (read_time_seconds, read_time_nanos) > (?2, ?3);
        """
    }
    let prefixInfo = CollectionPrefixInfo(
      prefixLen: colEnc.utf8.count,
      parentSegments: path.segments
    )
    return try sqlite.withPreparedStatement(sql) { stmt in
      try colEnc.withCString { colC in
        sqlite3_bind_text(stmt, 1, colC, -1, SQLitePersistence.staticDestructor)
        if sinceReadTime != .zero {
          sqlite3_bind_int64(stmt, 2, sinceReadTime.seconds)
          sqlite3_bind_int(stmt, 3, sinceReadTime.nanoseconds)
        }
        return try collectAndDecodeScanRows(
          stmt: stmt,
          wirePredicate: wirePredicate,
          knownPrefix: prefixInfo
        )
      }
    }
  }

  func getDocumentsInCollectionGroup(
    _ collectionGroup: String,
    sinceReadTime: SnapshotVersion
  ) throws -> [DocumentKey: MutableDocument] {
    try getDocumentsInCollectionGroup(collectionGroup, sinceReadTime: sinceReadTime, wirePredicate: nil)
  }

  func getDocumentsInCollectionGroup(
    _ collectionGroup: String,
    sinceReadTime: SnapshotVersion,
    wirePredicate: WireFieldPredicate?
  ) throws -> [DocumentKey: MutableDocument] {
    guard sqlite.rawDB != nil else { return [:] }
    let sql: String
    if sinceReadTime == .zero {
      sql = """
        SELECT path, document_type, read_time_seconds, read_time_nanos, contents
        FROM remote_documents
        WHERE collection_group = ?1;
        """
    } else {
      sql = """
        SELECT path, document_type, read_time_seconds, read_time_nanos, contents
        FROM remote_documents
        WHERE collection_group = ?1
          AND (read_time_seconds, read_time_nanos) > (?2, ?3);
        """
    }
    return try sqlite.withPreparedStatement(sql) { stmt in
      try collectionGroup.withCString { grpC in
        sqlite3_bind_text(stmt, 1, grpC, -1, SQLitePersistence.staticDestructor)
        if sinceReadTime != .zero {
          sqlite3_bind_int64(stmt, 2, sinceReadTime.seconds)
          sqlite3_bind_int(stmt, 3, sinceReadTime.nanoseconds)
        }
        return try collectAndDecodeScanRows(
          stmt: stmt,
          wirePredicate: wirePredicate,
          knownPrefix: nil
        )
      }
    }
  }

  private func collectAndDecodeScanRows(
    stmt: OpaquePointer,
    wirePredicate: WireFieldPredicate?,
    knownPrefix: CollectionPrefixInfo?
  ) throws -> [DocumentKey: MutableDocument] {
    var pathSlab: [UInt8] = []
    var blobSlab: [UInt8] = []
    var entries: [RawRowMeta] = []
    var decompressScratch: [UInt8] = []
    let remoteSerializer = localSerializer.remoteSerializer

    while sqlite3_step(stmt) == SQLITE_ROW {
      let typeRaw = sqlite3_column_int(stmt, 1)
      let blobPtr = sqlite3_column_blob(stmt, 4)
      let blobLen = Int(sqlite3_column_bytes(stmt, 4))

      if let wirePredicate {
        guard typeRaw == MutableDocument.State.found.rawValue, let blobPtr, blobLen > 0 else {
          continue
        }
        let rawBuf = UnsafeBufferPointer(start: blobPtr.assumingMemoryBound(to: UInt8.self), count: blobLen)
        if !wirePredicate.mightMatch(
          maybeDocumentBytes: rawBuf,
          serializer: remoteSerializer,
          scratch: &decompressScratch
        ) {
          continue
        }
      }

      guard let pathPtr = sqlite3_column_text(stmt, 0) else { continue }
      let pathLen = Int(sqlite3_column_bytes(stmt, 0))
      let pathOffset = pathSlab.count
      pathSlab.append(contentsOf: UnsafeBufferPointer(start: pathPtr, count: pathLen))

      let blobOffset = blobSlab.count
      if let blobPtr, blobLen > 0 {
        blobSlab.append(
          contentsOf: UnsafeBufferPointer(
            start: blobPtr.assumingMemoryBound(to: UInt8.self),
            count: blobLen
          )
        )
      }

      entries.append(
        RawRowMeta(
          pathOffset: pathOffset,
          pathLength: pathLen,
          blobOffset: blobOffset,
          blobLength: blobLen,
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

  private func decodeCollectedRows(
    entries: [RawRowMeta],
    pathSlab: [UInt8],
    blobSlab: [UInt8],
    knownPrefix: CollectionPrefixInfo?
  ) throws -> [DocumentKey: MutableDocument] {
    let serializer = self.localSerializer
    let workerCount =
      entries.count >= Self.parallelDecodeThreshold
      ? min(ProcessInfo.processInfo.activeProcessorCount, max(1, entries.count / Self.parallelDecodeThreshold))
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
    let resultsPtr = UnsafeMutablePointer<ChunkResult?>.allocate(capacity: chunkCount)
    resultsPtr.initialize(repeating: nil, count: chunkCount)
    defer {
      resultsPtr.deinitialize(count: chunkCount)
      resultsPtr.deallocate()
    }
    // `concurrentPerform` is synchronous and joins all workers before returning; each chunk
    // writes strictly to its own disjoint slot `chunkIdx`.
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
            for i in start..<end {
              localPairs.append(
                try Self.decodeOneMeta(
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
      if let slotBase = UnsafeMutablePointer<ChunkResult?>(bitPattern: resultsAddr) {
        slotBase[chunkIdx] = chunkResult
      }
    }

    var out: [DocumentKey: MutableDocument] = [:]
    out.reserveCapacity(entries.count)
    for c in 0..<chunkCount {
      guard let res = resultsPtr[c] else { continue }
      let pairs = try res.get()
      for (k, d) in pairs {
        out[k] = d
      }
    }
    return out
  }

  private static func decodeOneMeta(
    _ meta: RawRowMeta,
    pathBase: UnsafePointer<UInt8>?,
    blobBase: UnsafePointer<UInt8>?,
    knownPrefix: CollectionPrefixInfo?,
    serializer: LocalSerializer
  ) throws -> (DocumentKey, MutableDocument) {
    let key: DocumentKey
    if let pathBase, meta.pathLength > 0 {
      let pSlice = UnsafeBufferPointer(start: pathBase + meta.pathOffset, count: meta.pathLength)
      if let knownPrefix {
        key = try EncodedPath.decodeDocumentKey(
          pSlice,
          knownCollectionPrefixUTF8: knownPrefix.prefixLen,
          parentSegments: knownPrefix.parentSegments
        )
      } else {
        key = DocumentKey(path: try EncodedPath.decodeUTF8(pSlice))
      }
    } else {
      key = DocumentKey(path: ResourcePath([]))
    }
    let state = MutableDocument.State(rawValue: meta.stateRaw) ?? .invalid
    let readTime = Timestamp(seconds: meta.readSec, nanoseconds: meta.readNanos)
    let doc: MutableDocument
    if let blobBase, meta.blobLength > 0 {
      let bSlice = UnsafeBufferPointer(start: blobBase + meta.blobOffset, count: meta.blobLength)
      doc = try serializer.decodeMaybeDocument(bytes: bSlice, key: key, state: state, readTime: readTime)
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
      while sqlite3_step(stmt) == SQLITE_ROW {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { continue }
        let byteCount = Int(sqlite3_column_bytes(stmt, 0))
        out.append(DocumentKey(path: try EncodedPath.decodeUTF8(UnsafeBufferPointer(start: rawPtr, count: byteCount))))
      }
      return out
    }
  }

  private func decodeRow(
    key: DocumentKey,
    stmt: OpaquePointer,
    colOffset: Int32,
    metadataOnly: Bool = false
  ) throws -> MutableDocument {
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
