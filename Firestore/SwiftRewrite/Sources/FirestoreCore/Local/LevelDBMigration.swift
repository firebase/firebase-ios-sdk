// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/leveldb_key.{h,cc}, leveldb_persistence.{h,cc}
//   Android: N/A (Android has always used SQLite)
//   Web:     N/A (Web uses IndexedDB)
// Swift divergence: pure-Swift LevelDB SSTable/WAL scanner recovering pending mutations into
// SQLite; kept disabled during beta under Path 3A (`sqlite_beta/main.sqlite3`).

import Foundation

/// Pure-Swift, zero-dependency migrator for recovering unacknowledged offline `MutationBatch`es
/// from a legacy C++ LevelDB persistence directory into `SQLitePersistence`.
///
/// Remote document caches and target caches are disposable (the server is authoritative), so
/// migration only needs to recover unacknowledged `mutation` batches (`batch_id > last_acknowledged_batch_id`)
/// from LevelDB WAL `.log` files (and archive/clean the legacy directory after atomic SQLite commit).
public enum LevelDBMigrationError: Error, Sendable, Equatable {
  case invalidRecord(String)
  case invalidWriteBatch(String)
}

public struct LevelDBMigrationSummary: Sendable, Equatable {
  public let migratedBatchCount: Int
  public let migratedUsers: Set<String>
  public let archivedLegacyDirectory: Bool

  public init(migratedBatchCount: Int, migratedUsers: Set<String>, archivedLegacyDirectory: Bool) {
    self.migratedBatchCount = migratedBatchCount
    self.migratedUsers = migratedUsers
    self.archivedLegacyDirectory = archivedLegacyDirectory
  }
}

/// Decoded LevelDB Firestore key for mutation/mutation_queue tables (matching `leveldb_key.cc`).
public enum LevelDBDecodedKey: Sendable, Equatable {
  case mutation(uid: String, batchID: Int32)
  case mutationQueue(uid: String)
  case other
}

public enum LevelDBMigrationCoordinator {
  private static let blockSize = 32_768
  private static let headerSize = 7

  private static let labelTerminator: UInt64 = 0
  private static let labelTableName: UInt64 = 5
  private static let labelBatchID: UInt64 = 10
  private static let labelUserID: UInt64 = 13

  /// Detects a legacy LevelDB directory (`CURRENT` file present), extracts any unacknowledged
  /// `MutationBatch`es from its `.log` WAL files, inserts them atomically into `sqlite`, and
  /// renames the legacy directory aside (`.migrated`) so migration runs at most once.
  @discardableResult
  public static func migratePendingMutationsIfNeeded(
    legacyDirectory: URL,
    sqlite: SQLitePersistence,
    databaseID: DatabaseID
  ) throws -> LevelDBMigrationSummary {
    let fm = FileManager.default
    let currentFile = legacyDirectory.appendingPathComponent("CURRENT")
    guard fm.fileExists(atPath: currentFile.path) else {
      return LevelDBMigrationSummary(migratedBatchCount: 0, migratedUsers: [], archivedLegacyDirectory: false)
    }

    let entries = (try? fm.contentsOfDirectory(at: legacyDirectory, includingPropertiesForKeys: nil)) ?? []
    let logFiles = entries
      .filter { $0.pathExtension == "log" }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }

    var kvState: [Data: Data] = [:]
    for logURL in logFiles {
      let data = try Data(contentsOf: logURL)
      let records = try parseWALRecords(from: data)
      for rec in records {
        applyLevelDBWriteBatch(rec, into: &kvState)
      }
    }

    let serializer = FirestoreSerializer(databaseID: databaseID)
    var lastAckByUser: [String: Int32] = [:]
    var streamTokenByUser: [String: Data] = [:]
    var batchesByUser: [String: [MutationBatch]] = [:]

    for (rawKey, rawVal) in kvState {
      switch decodeKey(rawKey) {
      case .mutationQueue(let uid):
        let (lastAck, token) = try decodeMutationQueueProto(rawVal)
        lastAckByUser[uid] = lastAck
        if !token.isEmpty { streamTokenByUser[uid] = token }
      case .mutation(let uid, let batchID):
        let batch = try decodeWriteBatchProto(rawVal, fallbackBatchID: batchID, serializer: serializer)
        batchesByUser[uid, default: []].append(batch)
      case .other:
        break
      }
    }

    var totalMigrated = 0
    var migratedUsers: Set<String> = []

    try sqlite.execute("BEGIN IMMEDIATE;")
    do {
      for (uid, rawBatches) in batchesByUser.sorted(by: { $0.key < $1.key }) {
        let lastAck = lastAckByUser[uid] ?? -1
        let pending = rawBatches
          .filter { $0.batchID > lastAck }
          .sorted { $0.batchID < $1.batchID }
        guard !pending.isEmpty else { continue }

        let localSerializer = LocalSerializer(remoteSerializer: serializer)
        let queue = SQLiteMutationQueue(sqlite: sqlite, uid: uid, localSerializer: localSerializer)
        let remoteDocs = SQLiteRemoteDocumentCache(sqlite: sqlite, localSerializer: localSerializer)
        let overlayCache = SQLiteDocumentOverlayCache(sqlite: sqlite, uid: uid, serializer: serializer)
        let localDocs = LocalDocumentsView(
          remoteDocumentCache: remoteDocs,
          mutationQueue: queue,
          overlayCache: overlayCache
        )
        if let token = streamTokenByUser[uid] {
          try queue.setLastStreamToken(token)
        }
        var touchedKeys: Set<DocumentKey> = []
        for batch in pending {
          _ = try queue.addMutationBatch(
            localWriteTime: batch.localWriteTime,
            baseMutations: batch.baseMutations,
            mutations: batch.mutations
          )
          touchedKeys.formUnion(batch.keys)
          totalMigrated += 1
        }
        if !touchedKeys.isEmpty {
          try localDocs.recalculateAndSaveOverlays(for: touchedKeys)
        }
        migratedUsers.insert(uid)
      }
      try sqlite.execute("COMMIT;")
    } catch {
      try? sqlite.execute("ROLLBACK;")
      throw error
    }

    let archivedURL = URL(fileURLWithPath: legacyDirectory.path + ".migrated")
    if fm.fileExists(atPath: archivedURL.path) {
      try? fm.removeItem(at: archivedURL)
    }
    try fm.moveItem(at: legacyDirectory, to: archivedURL)

    return LevelDBMigrationSummary(
      migratedBatchCount: totalMigrated,
      migratedUsers: migratedUsers,
      archivedLegacyDirectory: true
    )
  }

  // MARK: - LevelDB WAL Record Framing (32 KiB Blocks)

  /// Parses LevelDB write-ahead log records (`FULL=1`, `FIRST=2`, `MIDDLE=3`, `LAST=4`).
  public static func parseWALRecords(from data: Data) throws -> [Data] {
    let bytes = [UInt8](data)
    var records: [Data] = []
    var fragmented = Data()
    var inFragment = false
    var blockStart = 0

    while blockStart < bytes.count {
      let blockEnd = min(bytes.count, blockStart + blockSize)
      var pos = blockStart
      while pos + headerSize <= blockEnd {
        // Header: 4-byte masked CRC32C, 2-byte little-endian length, 1-byte record type.
        let length = Int(bytes[pos + 4]) | (Int(bytes[pos + 5]) << 8)
        let type = bytes[pos + 6]
        if length == 0 && type == 0 {
          // Zero-padded trailer at end of block.
          break
        }
        let payloadStart = pos + headerSize
        let payloadEnd = payloadStart + length
        guard payloadEnd <= blockEnd else {
          throw LevelDBMigrationError.invalidRecord("WAL record length \(length) exceeds block bounds")
        }
        let chunk = Data(bytes[payloadStart..<payloadEnd])
        switch type {
        case 1:  // FULL
          records.append(chunk)
          inFragment = false
          fragmented.removeAll(keepingCapacity: false)
        case 2:  // FIRST
          fragmented = chunk
          inFragment = true
        case 3:  // MIDDLE
          if inFragment { fragmented.append(chunk) }
        case 4:  // LAST
          if inFragment {
            fragmented.append(chunk)
            records.append(fragmented)
            fragmented.removeAll(keepingCapacity: false)
            inFragment = false
          }
        default:
          break
        }
        pos = payloadEnd
      }
      blockStart += blockSize
    }
    return records
  }

  /// Encodes a single LevelDB `FULL` WAL record (useful for tests and tools).
  public static func encodeWALRecord(_ payload: Data) -> Data {
    var out = Data(capacity: headerSize + payload.count)
    // 4-byte checksum placeholder (0) + 2-byte LE length + 1-byte type=1 (FULL)
    out.append(contentsOf: [0, 0, 0, 0])
    out.append(UInt8(payload.count & 0xFF))
    out.append(UInt8((payload.count >> 8) & 0xFF))
    out.append(1)
    out.append(payload)
    return out
  }

  // MARK: - LevelDB WriteBatch Format (`seq:8 | count:4 | entries...`)

  private static func applyLevelDBWriteBatch(_ batchData: Data, into kv: inout [Data: Data]) {
    let bytes = [UInt8](batchData)
    guard bytes.count >= 12 else { return }
    var pos = 12  // skip 8-byte sequence + 4-byte count
    while pos < bytes.count {
      let tag = bytes[pos]
      pos += 1
      guard let keyLen = readVarint32(bytes, pos: &pos), pos + keyLen <= bytes.count else { break }
      let key = Data(bytes[pos..<(pos + keyLen)])
      pos += keyLen
      if tag == 1 {  // kTypeValue
        guard let valLen = readVarint32(bytes, pos: &pos), pos + valLen <= bytes.count else { break }
        let val = Data(bytes[pos..<(pos + valLen)])
        pos += valLen
        kv[key] = val
      } else if tag == 0 {  // kTypeDeletion
        kv.removeValue(forKey: key)
      } else {
        break
      }
    }
  }

  /// Encodes a LevelDB `WriteBatch` record containing Put (`value != nil`) and Delete (`value == nil`) ops.
  public static func encodeLevelDBWriteBatch(
    sequence: UInt64 = 1,
    entries: [(key: Data, value: Data?)]
  ) -> Data {
    var out = Data()
    var seqLE = sequence.littleEndian
    withUnsafeBytes(of: &seqLE) { out.append(contentsOf: $0) }
    var countLE = UInt32(entries.count).littleEndian
    withUnsafeBytes(of: &countLE) { out.append(contentsOf: $0) }
    for (k, vOpt) in entries {
      if let v = vOpt {
        out.append(1)
        appendVarint32(k.count, to: &out)
        out.append(k)
        appendVarint32(v.count, to: &out)
        out.append(v)
      } else {
        out.append(0)
        appendVarint32(k.count, to: &out)
        out.append(k)
      }
    }
    return out
  }

  // MARK: - LevelDB OrderedCode Key Encoding/Decoding (`leveldb_key.cc`)

  public static func encodeMutationKey(uid: String, batchID: Int32) -> Data {
    var out = Data()
    appendOrderedUInt64(labelTableName, to: &out)
    appendOrderedString("mutation", to: &out)
    appendOrderedUInt64(labelUserID, to: &out)
    appendOrderedString(uid, to: &out)
    appendOrderedUInt64(labelBatchID, to: &out)
    appendOrderedUInt64(UInt64(max(0, batchID)), to: &out)
    appendOrderedUInt64(labelTerminator, to: &out)
    return out
  }

  public static func encodeMutationQueueKey(uid: String) -> Data {
    var out = Data()
    appendOrderedUInt64(labelTableName, to: &out)
    appendOrderedString("mutation_queue", to: &out)
    appendOrderedUInt64(labelUserID, to: &out)
    appendOrderedString(uid, to: &out)
    appendOrderedUInt64(labelTerminator, to: &out)
    return out
  }

  public static func decodeKey(_ raw: Data) -> LevelDBDecodedKey {
    let bytes = [UInt8](raw)
    var pos = 0
    guard readOrderedUInt64(bytes, pos: &pos) == labelTableName,
      let table = readOrderedString(bytes, pos: &pos)
    else {
      return .other
    }
    if table == "mutation" {
      guard readOrderedUInt64(bytes, pos: &pos) == labelUserID,
        let uid = readOrderedString(bytes, pos: &pos),
        readOrderedUInt64(bytes, pos: &pos) == labelBatchID,
        let batchU64 = readOrderedUInt64(bytes, pos: &pos)
      else {
        return .other
      }
      return .mutation(uid: uid, batchID: Int32(truncatingIfNeeded: batchU64))
    } else if table == "mutation_queue" {
      guard readOrderedUInt64(bytes, pos: &pos) == labelUserID,
        let uid = readOrderedString(bytes, pos: &pos)
      else {
        return .other
      }
      return .mutationQueue(uid: uid)
    }
    return .other
  }

  // MARK: - firestore.client.WriteBatch & MutationQueue Proto3 Wire Codecs

  public static func encodeWriteBatchProto(
    _ batch: MutationBatch,
    serializer: FirestoreSerializer
  ) throws -> Data {
    var w = ProtobufWriter()
    w.writeInt32(fieldNumber: 1, value: batch.batchID)
    for m in batch.mutations {
      let bytes = try serializer.encodeMutationBytes(m)
      w.writeBytes(fieldNumber: 2, value: bytes)
    }
    w.writeMessage(fieldNumber: 3) { tw in
      serializer.writeTimestamp(batch.localWriteTime, to: &tw)
    }
    for bm in batch.baseMutations {
      let bytes = try serializer.encodeMutationBytes(bm)
      w.writeBytes(fieldNumber: 4, value: bytes)
    }
    return w.data
  }

  private static func decodeWriteBatchProto(
    _ data: Data,
    fallbackBatchID: Int32,
    serializer: FirestoreSerializer
  ) throws -> MutationBatch {
    var r = ProtobufReader(data)
    var batchID = fallbackBatchID
    var writeTime = Timestamp.zero
    var mutations: [Mutation] = []
    var baseMutations: [Mutation] = []
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .varint)
        batchID = try r.readInt32()
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        let bytes = try r.readBytes()
        mutations.append(try serializer.decodeMutationBytes(bytes))
      case 3:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        writeTime = try serializer.readTimestamp(from: &sub)
      case 4:
        try r.expectWireType(wt, .lengthDelimited)
        let bytes = try r.readBytes()
        baseMutations.append(try serializer.decodeMutationBytes(bytes))
      default:
        try r.skip(wireType: wt)
      }
    }
    return MutationBatch(
      batchID: batchID,
      localWriteTime: writeTime,
      baseMutations: baseMutations,
      mutations: mutations
    )
  }

  private static func decodeMutationQueueProto(_ data: Data) throws -> (lastAck: Int32, token: Data) {
    var r = ProtobufReader(data)
    var lastAck: Int32 = -1
    var token = Data()
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .varint)
        lastAck = try r.readInt32()
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        token = try r.readBytes()
      default:
        try r.skip(wireType: wt)
      }
    }
    return (lastAck, token)
  }

  // MARK: - OrderedCode & Varint Primitives

  private static func readVarint32(_ bytes: [UInt8], pos: inout Int) -> Int? {
    var result: UInt32 = 0
    var shift: UInt32 = 0
    while pos < bytes.count && shift < 35 {
      let b = bytes[pos]
      pos += 1
      result |= UInt32(b & 0x7F) << shift
      if (b & 0x80) == 0 { return Int(result) }
      shift += 7
    }
    return nil
  }

  private static func appendVarint32(_ value: Int, to out: inout Data) {
    var v = UInt32(value)
    while v >= 0x80 {
      out.append(UInt8((v & 0x7F) | 0x80))
      v >>= 7
    }
    out.append(UInt8(v))
  }

  private static func appendOrderedUInt64(_ v: UInt64, to out: inout Data) {
    if v == 0 {
      out.append(0)
      return
    }
    var buf: [UInt8] = []
    var x = v
    while x > 0 {
      buf.append(UInt8(x & 0xFF))
      x >>= 8
    }
    out.append(UInt8(buf.count))
    for b in buf.reversed() {
      out.append(b)
    }
  }

  private static func readOrderedUInt64(_ bytes: [UInt8], pos: inout Int) -> UInt64? {
    guard pos < bytes.count else { return nil }
    let len = Int(bytes[pos])
    pos += 1
    guard len <= 8, pos + len <= bytes.count else { return nil }
    var v: UInt64 = 0
    for _ in 0..<len {
      v = (v << 8) | UInt64(bytes[pos])
      pos += 1
    }
    return v
  }

  private static func appendOrderedString(_ s: String, to out: inout Data) {
    for b in s.utf8 {
      if b == 0x00 {
        out.append(0x00)
        out.append(0xFF)
      } else {
        out.append(b)
      }
    }
    out.append(0x00)
    out.append(0x01)
  }

  private static func readOrderedString(_ bytes: [UInt8], pos: inout Int) -> String? {
    var out: [UInt8] = []
    while pos < bytes.count {
      let b = bytes[pos]
      pos += 1
      if b == 0x00 {
        guard pos < bytes.count else { return nil }
        let esc = bytes[pos]
        pos += 1
        if esc == 0x01 {
          return String(bytes: out, encoding: .utf8)
        } else if esc == 0xFF {
          out.append(0x00)
        } else {
          return nil
        }
      } else {
        out.append(b)
      }
    }
    return nil
  }
}
