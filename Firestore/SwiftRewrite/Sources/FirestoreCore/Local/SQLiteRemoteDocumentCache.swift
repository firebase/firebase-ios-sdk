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
  private static let swiftHeapCostMultiplier = 4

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

    init(maxBytes: Int = 2 * 1024 * 1024, maxSingleEntryBytes: Int = 128 * 1024) {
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
    cachedRollbackGen = sqlite.rollbackGeneration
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
      SQLitePersistence.bindUTF8(stmt, index: 1, encodedPath)
      SQLitePersistence.bindUTF8(stmt, index: 2, encodedCollection)
      SQLitePersistence.bindUTF8(stmt, index: 3, collectionGroup)
      sqlite3_bind_int(stmt, 4, doc.state.rawValue)
      sqlite3_bind_int64(stmt, 5, readTime.seconds)
      sqlite3_bind_int(stmt, 6, readTime.nanoseconds)
      try SQLitePersistence.withStaticBlob(stmt, index: 7, payload) {
        try sqlite.stepDone(stmt)
      }
    }
    syncHotCacheWithRollbackGeneration()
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
    guard !keys.isEmpty, sqlite.rawDB != nil else { return }
    syncHotCacheWithRollbackGeneration()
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
          SQLitePersistence.bindUTF8(stmt, index: Int32(offset + 1), enc)
        }
        try sqlite.stepDone(stmt)
      }
      start = end
    }
    for k in keys {
      hotCache.remove(k)
    }
  }

  func get(_ key: DocumentKey) throws -> MutableDocument {
    guard sqlite.rawDB != nil else { return MutableDocument(key: key, state: .invalid) }
    syncHotCacheWithRollbackGeneration()
    if let cached = hotCache.get(key) {
      return cached
    }
    let sql = """
    SELECT document_type, read_time_seconds, read_time_nanos, contents
    FROM remote_documents WHERE path = ?1;
    """
    let enc = EncodedPath.encode(key.path)
    return try sqlite.withPreparedStatement(sql) { stmt in
      SQLitePersistence.bindUTF8(stmt, index: 1, enc)
      if try sqlite.stepRow(stmt) {
        let blobPtr = sqlite3_column_blob(stmt, 3)
        let blobLen = Int(sqlite3_column_bytes(stmt, 3))
        let uncompressedLen: Int
        if let blobPtr, blobLen > 0 {
          // SAFETY: SQLite guarantees `blobPtr` points to `blobLen` valid bytes until statement reset.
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
        SQLitePersistence.bindUTF8(stmt, index: Int32(offset + 1), enc)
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

  func getDocumentsInCollection(_ path: ResourcePath,
                                sinceReadTime: SnapshotVersion) throws
    -> [DocumentKey: MutableDocument] {
    try getDocumentsInCollection(path, sinceReadTime: sinceReadTime, wirePredicate: nil)
  }

  func getDocumentsInCollection(_ path: ResourcePath,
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
      SQLitePersistence.bindUTF8(stmt, index: 1, colEnc)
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

  func getDocumentsInCollectionGroup(_ collectionGroup: String,
                                     sinceReadTime: SnapshotVersion) throws
    -> [DocumentKey: MutableDocument] {
    try getDocumentsInCollectionGroup(
      collectionGroup,
      sinceReadTime: sinceReadTime,
      wirePredicate: nil
    )
  }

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
      SQLitePersistence.bindUTF8(stmt, index: 1, collectionGroup)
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

  private func collectAndDecodeScanRows(stmt: OpaquePointer,
                                        wirePredicate: WireFieldPredicate?,
                                        knownPrefix: CollectionPrefixInfo?) throws
    -> [DocumentKey: MutableDocument] {
    var pathSlab: [UInt8] = []
    var blobSlab: [UInt8] = []
    var entries: [RawRowMeta] = []
    var decompressScratch: [UInt8] = []
    let remoteSerializer = localSerializer.remoteSerializer

    try sqlite.stepRows(stmt) {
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
      // SAFETY: `resultsAddr` addresses the live `resultsPtr` buffer and `chunkIdx` is unique per worker.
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
    if let pathBase, meta.pathLength > 0 {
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
    } else {
      key = DocumentKey(path: ResourcePath([]))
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

  private func decodeRow(key: DocumentKey,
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
