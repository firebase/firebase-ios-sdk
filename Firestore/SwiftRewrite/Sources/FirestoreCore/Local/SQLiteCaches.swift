import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Local storage envelope for `MutationBatch` (JSON-safe metadata + real `Google_Firestore_V1_Write` protobufs).
private struct StoredMutationBatch: Codable {
  let batchID: Int32
  let localWriteSeconds: Int64
  let localWriteNanos: Int32
  let baseWritesProto: [Data]
  let writesProto: [Data]
}

/// Lossless raw-UTF-8 value encoding for local SQLite persistence.
/// Avoids `SwiftProtobuf`'s `Dictionary<String, Google_Firestore_V1_Value>` canonical-Unicode
/// key collision bug (which silently collapses NFD `"cafe\u{0301}"` and NFC `"caf\u{00E9}"`).
private indirect enum StoredValue: Codable {
  struct MapEntry: Codable {
    let keyUTF8: Data
    let value: StoredValue
  }
  case null
  case bool(Bool)
  case int(Int64)
  case doubleBits(UInt64)
  case timestamp(Int64, Int32)
  case serverTimestamp(Int64, Int32, StoredValue?)
  case stringUTF8(Data)
  case bytes(Data)
  case reference(String, String, [Data])
  case geoPoint(UInt64, UInt64)
  case array([StoredValue])
  case vector([UInt64])
  case map([MapEntry])

  static func from(_ v: FirestoreValue) -> StoredValue {
    switch v {
    case .null: return .null
    case .boolean(let b): return .bool(b)
    case .integer(let i): return .int(i)
    case .double(let d): return .doubleBits(d.bitPattern)
    case .timestamp(let ts): return .timestamp(ts.seconds, ts.nanoseconds)
    case .serverTimestamp(let ts, let prev):
      return .serverTimestamp(ts.seconds, ts.nanoseconds, prev.map(Self.from))
    case .string(let s): return .stringUTF8(Data(s.utf8))
    case .bytes(let b): return .bytes(b)
    case .reference(let r):
      return .reference(r.databaseID.projectID, r.databaseID.databaseID, r.key.path.segments.map { Data($0.utf8) })
    case .geoPoint(let g): return .geoPoint(g.latitude.bitPattern, g.longitude.bitPattern)
    case .array(let arr): return .array(arr.map(Self.from))
    case .vector(let vec): return .vector(vec.values.map(\.bitPattern))
    case .map(let m):
      let entries = m.keys.sorted().map { k in
        MapEntry(keyUTF8: Data(k.rawValue.utf8), value: Self.from(m[k]!))
      }
      return .map(entries)
    }
  }

  func toFirestoreValue() -> FirestoreValue {
    switch self {
    case .null: return .null
    case .bool(let b): return .boolean(b)
    case .int(let i): return .integer(i)
    case .doubleBits(let bits): return .double(Double(bitPattern: bits))
    case .timestamp(let s, let n): return .timestamp(Timestamp(seconds: s, nanoseconds: n))
    case .serverTimestamp(let s, let n, let prev):
      return .serverTimestamp(localWriteTime: Timestamp(seconds: s, nanoseconds: n), previousValue: prev?.toFirestoreValue())
    case .stringUTF8(let d): return .string(String(decoding: d, as: UTF8.self))
    case .bytes(let b): return .bytes(b)
    case .reference(let p, let db, let segs):
      let path = ResourcePath(segs.map { String(decoding: $0, as: UTF8.self) })
      return .reference(DocumentReferenceValue(databaseID: DatabaseID(projectID: p, databaseID: db), key: DocumentKey(path: path)))
    case .geoPoint(let lat, let lng):
      return .geoPoint(GeoPoint(latitude: Double(bitPattern: lat), longitude: Double(bitPattern: lng)))
    case .array(let arr): return .array(arr.map { $0.toFirestoreValue() })
    case .vector(let bits): return .vector(VectorValue(bits.map { Double(bitPattern: $0) }))
    case .map(let entries):
      var out: [RawUTF8Key: FirestoreValue] = [:]
      out.reserveCapacity(entries.count)
      for e in entries {
        out[RawUTF8Key(String(decoding: e.keyUTF8, as: UTF8.self))] = e.value.toFirestoreValue()
      }
      return .map(out)
    }
  }
}

private struct StoredDocumentMeta: Codable {
  let versionSeconds: Int64
  let versionNanos: Int32
  let syncState: Int
  let fields: [StoredValue.MapEntry]
}

private struct StoredFieldIndex: Codable {
  struct Seg: Codable {
    let fieldPath: [String]
    let kind: String
  }
  let collectionGroup: String
  let segments: [Seg]
}

// MARK: - SQLiteRemoteDocumentCache (mirrors Android SQLiteRemoteDocumentCache.java)

final class SQLiteRemoteDocumentCache: RemoteDocumentCache {
  private let sqlite: SQLitePersistence
  private let serializer: FirestoreSerializer

  init(sqlite: SQLitePersistence, serializer: FirestoreSerializer) {
    self.sqlite = sqlite
    self.serializer = serializer
  }

  func add(_ doc: MutableDocument, readTime: SnapshotVersion) throws {
    guard let db = sqlite.rawDB else {
      throw SQLiteError.execFailed(code: SQLITE_MISUSE, message: "DB closed", sql: "add")
    }
    let encodedPath = EncodedPath.encode(doc.key.path)
    let encodedCollection = EncodedPath.encode(doc.key.collectionPath)
    let encodedFields: [StoredValue.MapEntry]
    if doc.isFoundDocument {
      encodedFields = doc.data.fields.keys.sorted().map { k in
        StoredValue.MapEntry(keyUTF8: Data(k.rawValue.utf8), value: StoredValue.from(doc.data.fields[k]!))
      }
    } else {
      encodedFields = []
    }
    let syncCode: Int
    switch doc.syncState {
    case .synced: syncCode = 0
    case .hasLocalMutations: syncCode = 1
    case .hasCommittedMutations: syncCode = 2
    }
    let payload = try JSONEncoder().encode(
      StoredDocumentMeta(
        versionSeconds: doc.version.seconds,
        versionNanos: doc.version.nanoseconds,
        syncState: syncCode,
        fields: encodedFields
      )
    )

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
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }

    sqlite3_bind_text(stmt, 1, encodedPath, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 2, encodedCollection, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 3, doc.key.collectionGroup, -1, sqliteTransient)
    sqlite3_bind_int(stmt, 4, doc.state.rawValue)
    sqlite3_bind_int64(stmt, 5, readTime.seconds)
    sqlite3_bind_int(stmt, 6, readTime.nanoseconds)
    payload.withUnsafeBytes { raw in
      _ = sqlite3_bind_blob(stmt, 7, raw.baseAddress, Int32(raw.count), sqliteTransient)
    }
    let step = sqlite3_step(stmt)
    guard step == SQLITE_DONE else {
      throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
    }
  }

  func removeAll(_ keys: [DocumentKey]) throws {
    guard !keys.isEmpty, let db = sqlite.rawDB else { return }
    let sql = "DELETE FROM remote_documents WHERE path = ?1;"
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    for key in keys {
      sqlite3_reset(stmt)
      let enc = EncodedPath.encode(key.path)
      sqlite3_bind_text(stmt, 1, enc, -1, sqliteTransient)
      let step = sqlite3_step(stmt)
      guard step == SQLITE_DONE else {
        throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
      }
    }
  }

  func get(_ key: DocumentKey) throws -> MutableDocument {
    guard let db = sqlite.rawDB else { return MutableDocument(key: key, state: .invalid) }
    let sql = "SELECT document_type, read_time_seconds, read_time_nanos, contents FROM remote_documents WHERE path = ?1;"
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    let enc = EncodedPath.encode(key.path)
    sqlite3_bind_text(stmt, 1, enc, -1, sqliteTransient)
    if sqlite3_step(stmt) == SQLITE_ROW {
      return try decodeRow(key: key, stmt: stmt, colOffset: 0)
    }
    return MutableDocument(key: key, state: .invalid)
  }

  func getAll(_ keys: [DocumentKey]) throws -> [DocumentKey: MutableDocument] {
    var out: [DocumentKey: MutableDocument] = [:]
    out.reserveCapacity(keys.count)
    for k in keys {
      out[k] = try get(k)
    }
    return out
  }

  func getDocumentsInCollection(
    _ path: ResourcePath,
    sinceReadTime: SnapshotVersion
  ) throws -> [DocumentKey: MutableDocument] {
    guard let db = sqlite.rawDB else { return [:] }
    let colEnc = EncodedPath.encode(path)
    let sql: String
    if sinceReadTime == .zero {
      sql = """
        SELECT path, document_type, read_time_seconds, read_time_nanos, contents
        FROM remote_documents
        WHERE collection_path = ?1;
        """
    } else {
      sql = """
        SELECT path, document_type, read_time_seconds, read_time_nanos, contents
        FROM remote_documents
        WHERE collection_path = ?1
          AND (read_time_seconds > ?2 OR (read_time_seconds = ?2 AND read_time_nanos > ?3));
        """
    }
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, colEnc, -1, sqliteTransient)
    if sinceReadTime != .zero {
      sqlite3_bind_int64(stmt, 2, sinceReadTime.seconds)
      sqlite3_bind_int(stmt, 3, sinceReadTime.nanoseconds)
    }
    var out: [DocumentKey: MutableDocument] = [:]
    while sqlite3_step(stmt) == SQLITE_ROW {
      let pathStr = String(cString: sqlite3_column_text(stmt, 0))
      let resPath = try EncodedPath.decode(pathStr)
      let key = DocumentKey(path: resPath)
      out[key] = try decodeRow(key: key, stmt: stmt, colOffset: 1)
    }
    return out
  }

  func getDocumentsInCollectionGroup(
    _ collectionGroup: String,
    sinceReadTime: SnapshotVersion
  ) throws -> [DocumentKey: MutableDocument] {
    guard let db = sqlite.rawDB else { return [:] }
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
          AND (read_time_seconds > ?2 OR (read_time_seconds = ?2 AND read_time_nanos > ?3));
        """
    }
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, collectionGroup, -1, sqliteTransient)
    if sinceReadTime != .zero {
      sqlite3_bind_int64(stmt, 2, sinceReadTime.seconds)
      sqlite3_bind_int(stmt, 3, sinceReadTime.nanoseconds)
    }
    var out: [DocumentKey: MutableDocument] = [:]
    while sqlite3_step(stmt) == SQLITE_ROW {
      let pathStr = String(cString: sqlite3_column_text(stmt, 0))
      let resPath = try EncodedPath.decode(pathStr)
      let key = DocumentKey(path: resPath)
      out[key] = try decodeRow(key: key, stmt: stmt, colOffset: 1)
    }
    return out
  }

  func allKeys() throws -> [DocumentKey] {
    guard let db = sqlite.rawDB else { return [] }
    let sql = "SELECT path FROM remote_documents WHERE path >= '';"
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    var out: [DocumentKey] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      let pathStr = String(cString: sqlite3_column_text(stmt, 0))
      out.append(DocumentKey(path: try EncodedPath.decode(pathStr)))
    }
    return out
  }

  private func decodeRow(key: DocumentKey, stmt: OpaquePointer, colOffset: Int32) throws -> MutableDocument {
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
    let meta = try JSONDecoder().decode(StoredDocumentMeta.self, from: Data(bytes: blobPtr, count: blobLen))
    let ver = Timestamp(seconds: meta.versionSeconds, nanoseconds: meta.versionNanos)
    let sync: MutableDocument.DocumentSyncState
    switch meta.syncState {
    case 1: sync = .hasLocalMutations
    case 2: sync = .hasCommittedMutations
    default: sync = .synced
    }
    if state == .found {
      var fields: [RawUTF8Key: FirestoreValue] = [:]
      fields.reserveCapacity(meta.fields.count)
      for e in meta.fields {
        fields[RawUTF8Key(String(decoding: e.keyUTF8, as: UTF8.self))] = e.value.toFirestoreValue()
      }
      return MutableDocument(
        key: key,
        state: .found,
        version: ver,
        readTime: readTime,
        data: ObjectValue(fields),
        syncState: sync
      )
    }
    return MutableDocument(key: key, state: state, version: ver, readTime: readTime, syncState: sync)
  }
}

// MARK: - SQLiteDocumentOverlayCache (mirrors Android SQLiteDocumentOverlayCache.java)

final class SQLiteDocumentOverlayCache: DocumentOverlayCache {
  private let sqlite: SQLitePersistence
  private let uid: String
  private let serializer: FirestoreSerializer

  init(sqlite: SQLitePersistence, uid: String, serializer: FirestoreSerializer) {
    self.sqlite = sqlite
    self.uid = uid
    self.serializer = serializer
  }

  func getOverlay(for key: DocumentKey) throws -> Overlay? {
    guard let db = sqlite.rawDB else { return nil }
    let sql = """
      SELECT largest_batch_id, overlay_mutation
      FROM document_overlays
      WHERE uid = ?1 AND collection_path = ?2 AND document_id = ?3;
      """
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 2, EncodedPath.encode(key.collectionPath), -1, sqliteTransient)
    sqlite3_bind_text(stmt, 3, key.documentID, -1, sqliteTransient)
    if sqlite3_step(stmt) == SQLITE_ROW {
      let batchID = sqlite3_column_int(stmt, 0)
      let ptr = sqlite3_column_blob(stmt, 1)
      let len = Int(sqlite3_column_bytes(stmt, 1))
      if let ptr, len > 0 {
        let mut = try serializer.decodeMutationBytes(Data(bytes: ptr, count: len))
        return Overlay(largestBatchID: batchID, mutation: mut)
      }
    }
    return nil
  }

  func getOverlays(for keys: [DocumentKey]) throws -> [DocumentKey: Overlay] {
    var out: [DocumentKey: Overlay] = [:]
    for k in keys {
      if let ov = try getOverlay(for: k) { out[k] = ov }
    }
    return out
  }

  func saveOverlays(largestBatchID: Int32, overlays: [DocumentKey: Mutation]) throws {
    guard let db = sqlite.rawDB, !overlays.isEmpty else { return }
    let sql = """
      INSERT INTO document_overlays
        (uid, collection_path, document_id, collection_group, largest_batch_id, overlay_mutation)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6)
      ON CONFLICT(uid, collection_path, document_id) DO UPDATE SET
        collection_group = excluded.collection_group,
        largest_batch_id = excluded.largest_batch_id,
        overlay_mutation = excluded.overlay_mutation;
      """
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    for (key, mutation) in overlays {
      sqlite3_reset(stmt)
      let bytes = try serializer.encodeMutationBytes(mutation)
      sqlite3_bind_text(stmt, 1, uid, -1, sqliteTransient)
      sqlite3_bind_text(stmt, 2, EncodedPath.encode(key.collectionPath), -1, sqliteTransient)
      sqlite3_bind_text(stmt, 3, key.documentID, -1, sqliteTransient)
      sqlite3_bind_text(stmt, 4, key.collectionGroup, -1, sqliteTransient)
      sqlite3_bind_int(stmt, 5, largestBatchID)
      bytes.withUnsafeBytes { raw in
        _ = sqlite3_bind_blob(stmt, 6, raw.baseAddress, Int32(raw.count), sqliteTransient)
      }
      let step = sqlite3_step(stmt)
      guard step == SQLITE_DONE else {
        throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
      }
    }
  }

  func removeOverlays(forBatchID batchID: Int32) throws {
    guard let db = sqlite.rawDB else { return }
    let sql = "DELETE FROM document_overlays WHERE uid = ?1 AND largest_batch_id = ?2;"
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, sqliteTransient)
    sqlite3_bind_int(stmt, 2, batchID)
    let step = sqlite3_step(stmt)
    guard step == SQLITE_DONE else {
      throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
    }
  }

  func getOverlays(inCollection path: ResourcePath, sinceBatchID: Int32) throws -> [DocumentKey: Overlay] {
    guard let db = sqlite.rawDB else { return [:] }
    let sql = """
      SELECT document_id, largest_batch_id, overlay_mutation
      FROM document_overlays
      WHERE uid = ?1 AND collection_path = ?2 AND largest_batch_id > ?3;
      """
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 2, EncodedPath.encode(path), -1, sqliteTransient)
    sqlite3_bind_int(stmt, 3, sinceBatchID)
    var out: [DocumentKey: Overlay] = [:]
    while sqlite3_step(stmt) == SQLITE_ROW {
      let docID = String(cString: sqlite3_column_text(stmt, 0))
      let batchID = sqlite3_column_int(stmt, 1)
      let ptr = sqlite3_column_blob(stmt, 2)
      let len = Int(sqlite3_column_bytes(stmt, 2))
      if let ptr, len > 0 {
        let key = DocumentKey(path: ResourcePath(path.segments + [docID]))
        out[key] = Overlay(largestBatchID: batchID, mutation: try serializer.decodeMutationBytes(Data(bytes: ptr, count: len)))
      }
    }
    return out
  }

  func getOverlays(inCollectionGroup group: String, sinceBatchID: Int32) throws -> [DocumentKey: Overlay] {
    guard let db = sqlite.rawDB else { return [:] }
    let sql = """
      SELECT collection_path, document_id, largest_batch_id, overlay_mutation
      FROM document_overlays
      WHERE uid = ?1 AND collection_group = ?2 AND largest_batch_id > ?3;
      """
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, sqliteTransient)
    sqlite3_bind_text(stmt, 2, group, -1, sqliteTransient)
    sqlite3_bind_int(stmt, 3, sinceBatchID)
    var out: [DocumentKey: Overlay] = [:]
    while sqlite3_step(stmt) == SQLITE_ROW {
      let colPath = try EncodedPath.decode(String(cString: sqlite3_column_text(stmt, 0)))
      let docID = String(cString: sqlite3_column_text(stmt, 1))
      let batchID = sqlite3_column_int(stmt, 2)
      let ptr = sqlite3_column_blob(stmt, 3)
      let len = Int(sqlite3_column_bytes(stmt, 3))
      if let ptr, len > 0 {
        let key = DocumentKey(path: ResourcePath(colPath.segments + [docID]))
        out[key] = Overlay(largestBatchID: batchID, mutation: try serializer.decodeMutationBytes(Data(bytes: ptr, count: len)))
      }
    }
    return out
  }
}

// MARK: - SQLiteMutationQueue (mirrors Android SQLiteMutationQueue.java)

final class SQLiteMutationQueue: MutationQueue {
  private let sqlite: SQLitePersistence
  private let uid: String
  private let serializer: FirestoreSerializer

  init(sqlite: SQLitePersistence, uid: String, serializer: FirestoreSerializer) {
    self.sqlite = sqlite
    self.uid = uid
    self.serializer = serializer
  }

  private func ensureQueueRow() throws {
    guard let db = sqlite.rawDB else { return }
    let sql = """
      INSERT OR IGNORE INTO mutation_queues (uid, last_acknowledged_batch_id, last_stream_token)
      VALUES (?1, -1, X'');
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, sqliteTransient)
    _ = sqlite3_step(stmt)
  }

  private func allocateBatchID() throws -> Int32 {
    guard let db = sqlite.rawDB else { return 1 }
    let sql = "SELECT MAX(batch_id) FROM mutations WHERE uid = ?1;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 1 }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, sqliteTransient)
    var maxExisting: Int32 = 0
    if sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_type(stmt, 0) != SQLITE_NULL {
      maxExisting = sqlite3_column_int(stmt, 0)
    }
    let lastAck = try highestAcknowledgedBatchID()
    return max(maxExisting, lastAck) + 1
  }

  func addMutationBatch(localWriteTime: Timestamp, baseMutations: [Mutation], mutations: [Mutation]) throws -> MutationBatch {
    try ensureQueueRow()
    let batchID = try allocateBatchID()
    let batch = MutationBatch(batchID: batchID, localWriteTime: localWriteTime, baseMutations: baseMutations, mutations: mutations)
    guard let db = sqlite.rawDB else { return batch }

    let stored = StoredMutationBatch(
      batchID: batchID,
      localWriteSeconds: localWriteTime.seconds,
      localWriteNanos: localWriteTime.nanoseconds,
      baseWritesProto: try baseMutations.map { try serializer.encodeMutationBytes($0) },
      writesProto: try mutations.map { try serializer.encodeMutationBytes($0) }
    )
    let blob = try JSONEncoder().encode(stored)

    let sql = "INSERT INTO mutations (uid, batch_id, mutations) VALUES (?1, ?2, ?3);"
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, sqliteTransient)
    sqlite3_bind_int(stmt, 2, batchID)
    blob.withUnsafeBytes { raw in
      _ = sqlite3_bind_blob(stmt, 3, raw.baseAddress, Int32(raw.count), sqliteTransient)
    }
    let step = sqlite3_step(stmt)
    guard step == SQLITE_DONE else {
      throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
    }

    let dmSQL = "INSERT OR IGNORE INTO document_mutations (uid, path, batch_id) VALUES (?1, ?2, ?3);"
    var dmStmt: OpaquePointer?
    if sqlite3_prepare_v2(db, dmSQL, -1, &dmStmt, nil) == SQLITE_OK, let dmStmt {
      defer { sqlite3_finalize(dmStmt) }
      for key in batch.keys {
        sqlite3_reset(dmStmt)
        sqlite3_bind_text(dmStmt, 1, uid, -1, sqliteTransient)
        sqlite3_bind_text(dmStmt, 2, EncodedPath.encode(key.path), -1, sqliteTransient)
        sqlite3_bind_int(dmStmt, 3, batchID)
        _ = sqlite3_step(dmStmt)
      }
    }
    return batch
  }

  func lookupMutationBatch(_ batchID: Int32) throws -> MutationBatch? {
    guard let db = sqlite.rawDB else { return nil }
    let sql = "SELECT mutations FROM mutations WHERE uid = ?1 AND batch_id = ?2;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, sqliteTransient)
    sqlite3_bind_int(stmt, 2, batchID)
    if sqlite3_step(stmt) == SQLITE_ROW {
      return try decodeBatch(stmt: stmt, col: 0)
    }
    return nil
  }

  func nextMutationBatch(after batchID: Int32) throws -> MutationBatch? {
    guard let db = sqlite.rawDB else { return nil }
    let sql = "SELECT mutations FROM mutations WHERE uid = ?1 AND batch_id > ?2 ORDER BY batch_id ASC LIMIT 1;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, sqliteTransient)
    sqlite3_bind_int(stmt, 2, batchID)
    if sqlite3_step(stmt) == SQLITE_ROW {
      return try decodeBatch(stmt: stmt, col: 0)
    }
    return nil
  }

  func allMutationBatches() throws -> [MutationBatch] {
    guard let db = sqlite.rawDB else { return [] }
    let sql = "SELECT mutations FROM mutations WHERE uid = ?1 AND batch_id > -1 ORDER BY batch_id ASC;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, sqliteTransient)
    var out: [MutationBatch] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      if let b = try decodeBatch(stmt: stmt, col: 0) { out.append(b) }
    }
    return out
  }

  func allMutationBatchesAffecting(_ keys: Set<DocumentKey>) throws -> [MutationBatch] {
    guard let db = sqlite.rawDB, !keys.isEmpty else { return [] }
    var batchIDs: Set<Int32> = []
    let sql = "SELECT batch_id FROM document_mutations WHERE uid = ?1 AND path = ?2;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }
    for key in keys {
      sqlite3_reset(stmt)
      sqlite3_bind_text(stmt, 1, uid, -1, sqliteTransient)
      sqlite3_bind_text(stmt, 2, EncodedPath.encode(key.path), -1, sqliteTransient)
      while sqlite3_step(stmt) == SQLITE_ROW {
        batchIDs.insert(sqlite3_column_int(stmt, 0))
      }
    }
    var batches: [MutationBatch] = []
    for id in batchIDs.sorted() {
      if let b = try lookupMutationBatch(id) { batches.append(b) }
    }
    return batches
  }

  func removeMutationBatch(_ batch: MutationBatch) throws {
    guard let db = sqlite.rawDB else { return }
    let sql = "DELETE FROM mutations WHERE uid = ?1 AND batch_id = ?2;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, sqliteTransient)
    sqlite3_bind_int(stmt, 2, batch.batchID)
    _ = sqlite3_step(stmt)

    let dmSQL = "DELETE FROM document_mutations WHERE uid = ?1 AND path = ?2 AND batch_id = ?3;"
    var dmStmt: OpaquePointer?
    if sqlite3_prepare_v2(db, dmSQL, -1, &dmStmt, nil) == SQLITE_OK, let dmStmt {
      defer { sqlite3_finalize(dmStmt) }
      for key in batch.keys {
        sqlite3_reset(dmStmt)
        sqlite3_bind_text(dmStmt, 1, uid, -1, sqliteTransient)
        sqlite3_bind_text(dmStmt, 2, EncodedPath.encode(key.path), -1, sqliteTransient)
        sqlite3_bind_int(dmStmt, 3, batch.batchID)
        _ = sqlite3_step(dmStmt)
      }
    }
  }

  func highestAcknowledgedBatchID() throws -> Int32 {
    guard let db = sqlite.rawDB else { return -1 }
    let sql = "SELECT last_acknowledged_batch_id FROM mutation_queues WHERE uid = ?1;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return -1 }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, sqliteTransient)
    if sqlite3_step(stmt) == SQLITE_ROW {
      return sqlite3_column_int(stmt, 0)
    }
    return -1
  }

  func acknowledgeBatch(_ batch: MutationBatch, streamToken: Data) throws {
    try ensureQueueRow()
    guard let db = sqlite.rawDB else { return }
    let sql = "UPDATE mutation_queues SET last_acknowledged_batch_id = ?1, last_stream_token = ?2 WHERE uid = ?3;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_int(stmt, 1, batch.batchID)
    streamToken.withUnsafeBytes { raw in
      _ = sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), sqliteTransient)
    }
    sqlite3_bind_text(stmt, 3, uid, -1, sqliteTransient)
    _ = sqlite3_step(stmt)
  }

  func lastStreamToken() throws -> Data {
    guard let db = sqlite.rawDB else { return Data() }
    let sql = "SELECT last_stream_token FROM mutation_queues WHERE uid = ?1;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return Data() }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, uid, -1, sqliteTransient)
    if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_blob(stmt, 0) {
      return Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, 0)))
    }
    return Data()
  }

  func setLastStreamToken(_ token: Data) throws {
    try ensureQueueRow()
    guard let db = sqlite.rawDB else { return }
    let sql = "UPDATE mutation_queues SET last_stream_token = ?1 WHERE uid = ?2;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    token.withUnsafeBytes { raw in
      _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), sqliteTransient)
    }
    sqlite3_bind_text(stmt, 2, uid, -1, sqliteTransient)
    _ = sqlite3_step(stmt)
  }

  private func decodeBatch(stmt: OpaquePointer, col: Int32) throws -> MutationBatch? {
    guard let ptr = sqlite3_column_blob(stmt, col) else { return nil }
    let len = Int(sqlite3_column_bytes(stmt, col))
    guard len > 0 else { return nil }
    let stored = try JSONDecoder().decode(StoredMutationBatch.self, from: Data(bytes: ptr, count: len))
    let base = try stored.baseWritesProto.map { try serializer.decodeMutationBytes($0) }
    let muts = try stored.writesProto.map { try serializer.decodeMutationBytes($0) }
    return MutationBatch(
      batchID: stored.batchID,
      localWriteTime: Timestamp(seconds: stored.localWriteSeconds, nanoseconds: stored.localWriteNanos),
      baseMutations: base,
      mutations: muts
    )
  }
}

// MARK: - SQLiteTargetCache (mirrors Android SQLiteTargetCache.java)

final class SQLiteTargetCache: TargetCache {
  private let sqlite: SQLitePersistence
  private var inMemoryTargetsByCanonical: [String: TargetData] = [:]
  private var highestTargetID: Int32 = 0
  private var highestSeq: Int64 = 0
  private var lastSnapVer: SnapshotVersion = .zero

  init(sqlite: SQLitePersistence) {
    self.sqlite = sqlite
    loadGlobals()
  }

  private func loadGlobals() {
    guard let db = sqlite.rawDB else { return }
    let sql = "SELECT highest_target_id, highest_listen_sequence_number, last_remote_snapshot_version_seconds, last_remote_snapshot_version_nanos FROM target_globals LIMIT 1;"
    var stmt: OpaquePointer?
    if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
      defer { sqlite3_finalize(stmt) }
      if sqlite3_step(stmt) == SQLITE_ROW {
        highestTargetID = sqlite3_column_int(stmt, 0)
        highestSeq = sqlite3_column_int64(stmt, 1)
        lastSnapVer = Timestamp(seconds: sqlite3_column_int64(stmt, 2), nanoseconds: sqlite3_column_int(stmt, 3))
      }
    }
  }

  private func saveGlobals() {
    guard let db = sqlite.rawDB else { return }
    let sql = """
      UPDATE target_globals
      SET highest_target_id = ?1,
          highest_listen_sequence_number = ?2,
          last_remote_snapshot_version_seconds = ?3,
          last_remote_snapshot_version_nanos = ?4,
          target_count = ?5;
      """
    var stmt: OpaquePointer?
    if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
      defer { sqlite3_finalize(stmt) }
      sqlite3_bind_int(stmt, 1, highestTargetID)
      sqlite3_bind_int64(stmt, 2, highestSeq)
      sqlite3_bind_int64(stmt, 3, lastSnapVer.seconds)
      sqlite3_bind_int(stmt, 4, lastSnapVer.nanoseconds)
      sqlite3_bind_int64(stmt, 5, Int64(inMemoryTargetsByCanonical.count))
      _ = sqlite3_step(stmt)
    }
  }

  func allocateTargetID() throws -> Int32 {
    highestTargetID += 2
    saveGlobals()
    return highestTargetID
  }

  func nextSequenceNumber() throws -> Int64 {
    highestSeq += 1
    saveGlobals()
    return highestSeq
  }

  func addTargetData(_ targetData: TargetData) throws {
    inMemoryTargetsByCanonical[targetData.target.canonicalID] = targetData
    highestTargetID = max(highestTargetID, targetData.targetID)
    highestSeq = max(highestSeq, targetData.sequenceNumber)
    guard let db = sqlite.rawDB else { return }
    let sql = """
      INSERT INTO targets
        (target_id, canonical_id, snapshot_version_seconds, snapshot_version_nanos, resume_token, last_listen_sequence_number, target_proto)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
      ON CONFLICT(target_id) DO UPDATE SET
        canonical_id = excluded.canonical_id,
        snapshot_version_seconds = excluded.snapshot_version_seconds,
        snapshot_version_nanos = excluded.snapshot_version_nanos,
        resume_token = excluded.resume_token,
        last_listen_sequence_number = excluded.last_listen_sequence_number,
        target_proto = excluded.target_proto;
      """
    var stmt: OpaquePointer?
    if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
      defer { sqlite3_finalize(stmt) }
      sqlite3_bind_int(stmt, 1, targetData.targetID)
      sqlite3_bind_text(stmt, 2, targetData.target.canonicalID, -1, sqliteTransient)
      sqlite3_bind_int64(stmt, 3, targetData.snapshotVersion.seconds)
      sqlite3_bind_int(stmt, 4, targetData.snapshotVersion.nanoseconds)
      targetData.resumeToken.withUnsafeBytes { raw in
        _ = sqlite3_bind_blob(stmt, 5, raw.baseAddress, Int32(raw.count), sqliteTransient)
      }
      sqlite3_bind_int64(stmt, 6, targetData.sequenceNumber)
      sqlite3_bind_zeroblob(stmt, 7, 0)
      _ = sqlite3_step(stmt)
    }
    saveGlobals()
  }

  func updateTargetData(_ targetData: TargetData) throws {
    try addTargetData(targetData)
  }

  func removeTargetData(_ targetData: TargetData) throws {
    inMemoryTargetsByCanonical.removeValue(forKey: targetData.target.canonicalID)
    try removeMatchingKeys(forTargetID: targetData.targetID)
    guard let db = sqlite.rawDB else { return }
    let sql = "DELETE FROM targets WHERE target_id = ?1;"
    var stmt: OpaquePointer?
    if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
      defer { sqlite3_finalize(stmt) }
      sqlite3_bind_int(stmt, 1, targetData.targetID)
      _ = sqlite3_step(stmt)
    }
    saveGlobals()
  }

  func targetData(for target: Target) throws -> TargetData? {
    if let cached = inMemoryTargetsByCanonical[target.canonicalID] {
      return cached
    }
    guard let db = sqlite.rawDB else { return nil }
    let sql = """
      SELECT target_id, snapshot_version_seconds, snapshot_version_nanos, resume_token, last_listen_sequence_number
      FROM targets WHERE canonical_id = ?1 LIMIT 1;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, target.canonicalID, -1, sqliteTransient)
    if sqlite3_step(stmt) == SQLITE_ROW {
      let tid = sqlite3_column_int(stmt, 0)
      let snap = Timestamp(seconds: sqlite3_column_int64(stmt, 1), nanoseconds: sqlite3_column_int(stmt, 2))
      let tok: Data
      if let ptr = sqlite3_column_blob(stmt, 3) {
        tok = Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, 3)))
      } else {
        tok = Data()
      }
      let seq = sqlite3_column_int64(stmt, 4)
      let td = TargetData(target: target, targetID: tid, sequenceNumber: seq, snapshotVersion: snap, resumeToken: tok)
      inMemoryTargetsByCanonical[target.canonicalID] = td
      return td
    }
    return nil
  }

  func addMatchingKeys(_ keys: Set<DocumentKey>, forTargetID targetID: Int32) throws {
    guard let db = sqlite.rawDB, !keys.isEmpty else { return }
    let sql = "INSERT OR IGNORE INTO target_documents (target_id, path, sequence_number) VALUES (?1, ?2, ?3);"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    for key in keys {
      sqlite3_reset(stmt)
      sqlite3_bind_int(stmt, 1, targetID)
      sqlite3_bind_text(stmt, 2, EncodedPath.encode(key.path), -1, sqliteTransient)
      sqlite3_bind_int64(stmt, 3, highestSeq)
      _ = sqlite3_step(stmt)
    }
  }

  func removeMatchingKeys(_ keys: Set<DocumentKey>, forTargetID targetID: Int32) throws {
    guard let db = sqlite.rawDB, !keys.isEmpty else { return }
    let sql = "DELETE FROM target_documents WHERE target_id = ?1 AND path = ?2;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    for key in keys {
      sqlite3_reset(stmt)
      sqlite3_bind_int(stmt, 1, targetID)
      sqlite3_bind_text(stmt, 2, EncodedPath.encode(key.path), -1, sqliteTransient)
      _ = sqlite3_step(stmt)
    }
  }

  func removeMatchingKeys(forTargetID targetID: Int32) throws {
    guard let db = sqlite.rawDB else { return }
    let sql = "DELETE FROM target_documents WHERE target_id = ?1;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_int(stmt, 1, targetID)
    _ = sqlite3_step(stmt)
  }

  func matchingKeys(forTargetID targetID: Int32) throws -> Set<DocumentKey> {
    guard let db = sqlite.rawDB else { return [] }
    let sql = "SELECT path FROM target_documents WHERE target_id = ?1;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_int(stmt, 1, targetID)
    var out: Set<DocumentKey> = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      let pathStr = String(cString: sqlite3_column_text(stmt, 0))
      out.insert(DocumentKey(path: try EncodedPath.decode(pathStr)))
    }
    return out
  }

  func containsKey(_ key: DocumentKey) throws -> Bool {
    guard let db = sqlite.rawDB else { return false }
    let sql = "SELECT target_id FROM target_documents WHERE path = ?1 LIMIT 1;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, EncodedPath.encode(key.path), -1, sqliteTransient)
    return sqlite3_step(stmt) == SQLITE_ROW
  }

  func lastRemoteSnapshotVersion() throws -> SnapshotVersion { lastSnapVer }

  func setLastRemoteSnapshotVersion(_ version: SnapshotVersion) throws {
    lastSnapVer = version
    saveGlobals()
  }

  func allTargetData() throws -> [TargetData] { Array(inMemoryTargetsByCanonical.values) }
}

// MARK: - SQLitePersistenceBackend (Coordinates all SQLite caches + IndexManager + LRU GC)

private struct StoredNamedQueryPayload: Codable {
  let pathSegments: [String]
  let collectionGroup: String?
  let limit: Int?
  let limitType: String
}

final class SQLiteBundleCache: BundleCache {
  private let sqlite: SQLitePersistence
  private var inMemoryNamedQueries: [String: NamedQuery] = [:]

  init(sqlite: SQLitePersistence) {
    self.sqlite = sqlite
  }

  func bundleMetadata(forBundleID bundleID: String) throws -> BundleMetadata? {
    guard let db = sqlite.rawDB else { return nil }
    let sql = """
      SELECT create_time_seconds, create_time_nanos, schema_version, total_documents, total_bytes
      FROM bundles WHERE bundle_id = ?1;
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, bundleID, -1, sqliteTransient)
    if sqlite3_step(stmt) == SQLITE_ROW {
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

  func saveBundleMetadata(_ metadata: BundleMetadata) throws {
    guard let db = sqlite.rawDB else { return }
    let sql = """
      INSERT INTO bundles (bundle_id, create_time_seconds, create_time_nanos, schema_version, total_documents, total_bytes)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6)
      ON CONFLICT(bundle_id) DO UPDATE SET
        create_time_seconds = excluded.create_time_seconds,
        create_time_nanos = excluded.create_time_nanos,
        schema_version = excluded.schema_version,
        total_documents = excluded.total_documents,
        total_bytes = excluded.total_bytes;
      """
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, metadata.bundleID, -1, sqliteTransient)
    sqlite3_bind_int64(stmt, 2, metadata.createTime.seconds)
    sqlite3_bind_int(stmt, 3, metadata.createTime.nanoseconds)
    sqlite3_bind_int(stmt, 4, metadata.schemaVersion)
    sqlite3_bind_int(stmt, 5, metadata.totalDocuments)
    sqlite3_bind_int64(stmt, 6, metadata.totalBytes)
    let step = sqlite3_step(stmt)
    guard step == SQLITE_DONE else {
      throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
    }
  }

  func namedQuery(forName name: String) throws -> NamedQuery? {
    if let cached = inMemoryNamedQueries[name] { return cached }
    guard let db = sqlite.rawDB else { return nil }
    let sql = "SELECT read_time_seconds, read_time_nanos, bundled_query_json FROM named_queries WHERE name = ?1;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, name, -1, sqliteTransient)
    if sqlite3_step(stmt) == SQLITE_ROW {
      let sec = sqlite3_column_int64(stmt, 0)
      let nanos = sqlite3_column_int(stmt, 1)
      let ptr = sqlite3_column_blob(stmt, 2)
      let len = Int(sqlite3_column_bytes(stmt, 2))
      if let ptr, len > 0,
        let payload = try? JSONDecoder().decode(StoredNamedQueryPayload.self, from: Data(bytes: ptr, count: len))
      {
        let lt: Query.LimitType = (payload.limitType == "last") ? .last : .first
        let q = Query(
          path: ResourcePath(payload.pathSegments),
          collectionGroup: payload.collectionGroup,
          limit: payload.limit,
          limitType: lt
        )
        return NamedQuery(
          name: name,
          bundledQuery: BundledQuery(target: q.toTarget(), limitType: lt),
          readTime: Timestamp(seconds: sec, nanoseconds: nanos)
        )
      }
    }
    return nil
  }

  func saveNamedQuery(_ query: NamedQuery) throws {
    inMemoryNamedQueries[query.name] = query
    guard let db = sqlite.rawDB else { return }
    let payload = StoredNamedQueryPayload(
      pathSegments: query.bundledQuery.target.path.segments,
      collectionGroup: query.bundledQuery.target.collectionGroup,
      limit: query.bundledQuery.target.limit,
      limitType: query.bundledQuery.limitType == .last ? "last" : "first"
    )
    let jsonBytes = try JSONEncoder().encode(payload)
    let sql = """
      INSERT INTO named_queries (name, read_time_seconds, read_time_nanos, bundled_query_json)
      VALUES (?1, ?2, ?3, ?4)
      ON CONFLICT(name) DO UPDATE SET
        read_time_seconds = excluded.read_time_seconds,
        read_time_nanos = excluded.read_time_nanos,
        bundled_query_json = excluded.bundled_query_json;
      """
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, query.name, -1, sqliteTransient)
    sqlite3_bind_int64(stmt, 2, query.readTime.seconds)
    sqlite3_bind_int(stmt, 3, query.readTime.nanoseconds)
    jsonBytes.withUnsafeBytes { raw in
      _ = sqlite3_bind_blob(stmt, 4, raw.baseAddress, Int32(raw.count), sqliteTransient)
    }
    let step = sqlite3_step(stmt)
    guard step == SQLITE_DONE else {
      throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
    }
  }
}

final class SQLitePersistenceBackend: PersistenceBackend {
  let sqlite: SQLitePersistence
  let serializer: FirestoreSerializer
  let remoteDocumentCache: any RemoteDocumentCache
  let targetCache: any TargetCache
  let bundleCache: any BundleCache

  private var queues: [String: SQLiteMutationQueue] = [:]
  private var overlays: [String: SQLiteDocumentOverlayCache] = [:]
  private var inTransaction = false

  init(sqlite: SQLitePersistence, serializer: FirestoreSerializer) {
    self.sqlite = sqlite
    self.serializer = serializer
    self.remoteDocumentCache = SQLiteRemoteDocumentCache(sqlite: sqlite, serializer: serializer)
    self.targetCache = SQLiteTargetCache(sqlite: sqlite)
    self.bundleCache = SQLiteBundleCache(sqlite: sqlite)
  }

  func mutationQueue(for user: User) -> any MutationQueue {
    let uid = user.uid ?? ""
    if let q = queues[uid] { return q }
    let q = SQLiteMutationQueue(sqlite: sqlite, uid: uid, serializer: serializer)
    queues[uid] = q
    return q
  }

  func overlayCache(for user: User) -> any DocumentOverlayCache {
    let uid = user.uid ?? ""
    if let ov = overlays[uid] { return ov }
    let ov = SQLiteDocumentOverlayCache(sqlite: sqlite, uid: uid, serializer: serializer)
    overlays[uid] = ov
    return ov
  }

  func runTransaction<T>(_ label: String, _ block: () throws -> T) throws -> T {
    if inTransaction {
      return try block()
    }
    inTransaction = true
    try sqlite.execute("BEGIN IMMEDIATE;")
    do {
      let result = try block()
      try sqlite.execute("COMMIT;")
      inTransaction = false
      return result
    } catch {
      try? sqlite.execute("ROLLBACK;")
      inTransaction = false
      throw error
    }
  }

  func addFieldIndex(_ index: FieldIndex) throws {
    guard let db = sqlite.rawDB else { return }
    let stored = StoredFieldIndex(
      collectionGroup: index.collectionGroup,
      segments: index.segments.map { StoredFieldIndex.Seg(fieldPath: $0.fieldPath.segments, kind: $0.kind.rawValue) }
    )
    let blob = try JSONEncoder().encode(stored)
    let sql = "INSERT INTO index_configuration (collection_group, index_proto) VALUES (?1, ?2);"
    var stmt: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
    guard rc == SQLITE_OK, let stmt else {
      throw SQLiteError.prepareFailed(code: rc, message: String(cString: sqlite3_errmsg(db)), sql: sql)
    }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, index.collectionGroup, -1, sqliteTransient)
    blob.withUnsafeBytes { raw in
      _ = sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), sqliteTransient)
    }
    let step = sqlite3_step(stmt)
    guard step == SQLITE_DONE else {
      throw SQLiteError.stepFailed(code: step, message: String(cString: sqlite3_errmsg(db)))
    }
  }

  func fieldIndexes(for collectionGroup: String) throws -> [FieldIndex] {
    guard let db = sqlite.rawDB else { return [] }
    let sql = "SELECT index_id, index_proto FROM index_configuration WHERE collection_group = ?1;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_text(stmt, 1, collectionGroup, -1, sqliteTransient)
    var out: [FieldIndex] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      let id = sqlite3_column_int(stmt, 0)
      if let ptr = sqlite3_column_blob(stmt, 1) {
        let len = Int(sqlite3_column_bytes(stmt, 1))
        let stored = try JSONDecoder().decode(StoredFieldIndex.self, from: Data(bytes: ptr, count: len))
        let segs = stored.segments.compactMap { s -> FieldIndexSegment? in
          guard let kind = FieldIndexSegment.Kind(rawValue: s.kind) else { return nil }
          return FieldIndexSegment(fieldPath: FieldPath(s.fieldPath), kind: kind)
        }
        out.append(FieldIndex(indexID: id, collectionGroup: stored.collectionGroup, segments: segs))
      }
    }
    return out
  }

  func updateIndexEntries(for docs: [MutableDocument], user: User) throws {
    guard let db = sqlite.rawDB, !docs.isEmpty else { return }
    let uid = user.uid ?? ""
    var cacheByGroup: [String: [FieldIndex]] = [:]

    let delSQL = "DELETE FROM index_entries WHERE uid = ?1 AND document_key = ?2;"
    var delStmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, delSQL, -1, &delStmt, nil) == SQLITE_OK, let delStmt else { return }
    defer { sqlite3_finalize(delStmt) }

    let insSQL = """
      INSERT OR IGNORE INTO index_entries (index_id, uid, array_value, directional_value, document_key)
      VALUES (?1, ?2, ?3, ?4, ?5);
      """
    var insStmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, insSQL, -1, &insStmt, nil) == SQLITE_OK, let insStmt else { return }
    defer { sqlite3_finalize(insStmt) }

    for doc in docs {
      let encodedDocKey = EncodedPath.encode(doc.key.path)
      sqlite3_reset(delStmt)
      sqlite3_bind_text(delStmt, 1, uid, -1, sqliteTransient)
      sqlite3_bind_text(delStmt, 2, encodedDocKey, -1, sqliteTransient)
      _ = sqlite3_step(delStmt)

      guard doc.isFoundDocument else { continue }
      let group = doc.key.collectionGroup
      let indexes: [FieldIndex]
      if let cached = cacheByGroup[group] {
        indexes = cached
      } else {
        indexes = try fieldIndexes(for: group)
        cacheByGroup[group] = indexes
      }
      for idx in indexes {
        var dirBytes = Data()
        var valid = true
        for seg in idx.segments where seg.kind != .contains {
          guard let val = doc.data.value(for: seg.fieldPath) else {
            valid = false
            break
          }
          dirBytes.append(IndexByteEncoder.encode(val, descending: seg.kind == .descending))
        }
        guard valid else { continue }
        sqlite3_reset(insStmt)
        sqlite3_bind_int(insStmt, 1, idx.indexID)
        sqlite3_bind_text(insStmt, 2, uid, -1, sqliteTransient)
        sqlite3_bind_zeroblob(insStmt, 3, 0)
        dirBytes.withUnsafeBytes { raw in
          _ = sqlite3_bind_blob(insStmt, 4, raw.baseAddress, Int32(raw.count), sqliteTransient)
        }
        sqlite3_bind_text(insStmt, 5, encodedDocKey, -1, sqliteTransient)
        _ = sqlite3_step(insStmt)
      }
    }
  }

  func documentsMatchingIndex(for target: Target, user: User) throws -> [DocumentKey]? {
    guard let db = sqlite.rawDB else { return nil }
    let group = target.collectionGroup ?? target.path.lastSegment ?? ""
    let indexes = try fieldIndexes(for: group)
    guard let matchedIndex = indexes.first(where: { TargetIndexMatcher.matches(target: target, index: $0) }) else {
      return nil
    }
    let uid = user.uid ?? ""
    // Build prefix byte range from equality filters on matched index segments.
    let flat = target.filters.flatMap { $0.flattenedFieldFilters() }
    var prefix = Data()
    for seg in matchedIndex.segments where seg.kind != .contains {
      if let eq = flat.first(where: { $0.0 == seg.fieldPath && $0.1 == .equal }) {
        prefix.append(IndexByteEncoder.encode(eq.2, descending: seg.kind == .descending))
      } else {
        break
      }
    }
    let upperPrefix: Data?
    if !prefix.isEmpty {
      var up = Array(prefix)
      var carried = false
      for i in stride(from: up.count - 1, through: 0, by: -1) {
        if up[i] < 0xFF {
          up[i] &+= 1
          carried = true
          break
        } else {
          up[i] = 0
        }
      }
      upperPrefix = carried ? Data(up) : nil
    } else {
      upperPrefix = nil
    }

    let sql: String
    if upperPrefix != nil {
      sql = """
        SELECT document_key FROM index_entries
        WHERE index_id = ?1 AND uid = ?2 AND array_value = X''
          AND directional_value >= ?3 AND directional_value < ?4;
        """
    } else {
      sql = """
        SELECT document_key FROM index_entries
        WHERE index_id = ?1 AND uid = ?2 AND array_value = X'';
        """
    }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_int(stmt, 1, matchedIndex.indexID)
    sqlite3_bind_text(stmt, 2, uid, -1, sqliteTransient)
    if let upperPrefix {
      prefix.withUnsafeBytes { raw in
        _ = sqlite3_bind_blob(stmt, 3, raw.baseAddress, Int32(raw.count), sqliteTransient)
      }
      upperPrefix.withUnsafeBytes { raw in
        _ = sqlite3_bind_blob(stmt, 4, raw.baseAddress, Int32(raw.count), sqliteTransient)
      }
    }
    var keys: [DocumentKey] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      let pathStr = String(cString: sqlite3_column_text(stmt, 0))
      keys.append(DocumentKey(path: try EncodedPath.decode(pathStr)))
    }
    return keys
  }

  func backfillIndexes(for user: User) throws -> Int {
    guard let db = sqlite.rawDB else { return 0 }
    // Find distinct configured collection groups.
    let sql = "SELECT DISTINCT collection_group FROM index_configuration;"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
    var groups: [String] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      groups.append(String(cString: sqlite3_column_text(stmt, 0)))
    }
    sqlite3_finalize(stmt)

    var totalProcessed = 0
    try runTransaction("backfillIndexes") {
      for group in groups {
        let docs = try remoteDocumentCache.getDocumentsInCollectionGroup(group, sinceReadTime: .zero)
        let docList = Array(docs.values)
        try updateIndexEntries(for: docList, user: user)
        totalProcessed += docList.count
      }
    }
    return totalProcessed
  }

  func triggerLruGC(targetByteSize: Int64, activeTargets: Set<Int32>, pinnedKeys: Set<DocumentKey>) throws -> Int {
    if targetByteSize > 0 {
      let pageCount = Int64((try? sqlite.querySingleString("PRAGMA page_count;")) ?? "") ?? 0
      let pageSize = Int64((try? sqlite.querySingleString("PRAGMA page_size;")) ?? "") ?? 4096
      if pageCount * pageSize < targetByteSize {
        return 0
      }
    }
    var removed = 0
    try runTransaction("triggerLruGC") {
      let allTargets = try targetCache.allTargetData()
      for td in allTargets where !activeTargets.contains(td.targetID) {
        try targetCache.removeTargetData(td)
      }
      // Collect orphaned remote_documents not referenced by any active target or pending mutation.
      let all = try remoteDocumentCache.allKeys()
      var toDelete: [DocumentKey] = []
      for key in all {
        if pinnedKeys.contains(key) { continue }
        if try targetCache.containsKey(key) { continue }
        toDelete.append(key)
      }
      if !toDelete.isEmpty {
        try remoteDocumentCache.removeAll(toDelete)
        removed = toDelete.count
      }
    }
    if removed > 0 {
      try? sqlite.execute("PRAGMA incremental_vacuum(64);")
    }
    return removed
  }

  func close() {
    sqlite.close()
  }
}
