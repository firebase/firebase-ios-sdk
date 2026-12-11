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

import Foundation

/// Binary protobuf serializer for local SQLite persistence payloads (`remote_documents`,
/// `mutations`, `targets`, `index_configuration`, and `named_queries`).
public struct LocalSerializer: Sendable {
  /// Protobuf frame recursion limit for trusted local SQLite payloads.
  ///
  /// Unpacked Enterprise documents up to logical nesting depth 100 require up to 3 protobuf
  /// frames per map level (`Value` -> `MapValue` -> `FieldsEntry`) plus outer envelope frames
  /// (~305 frames total), exceeding the untrusted network `ProtobufReader.defaultMaxDepth` (128).
  public static let trustedLocalMaxDepth = 350

  /// Remote wire serializer used for embedded Firestore values, mutations, and timestamps.
  public let remoteSerializer: RemoteSerializer

  /// Creates a local persistence serializer backed by `remoteSerializer`.
  public init(remoteSerializer: RemoteSerializer) {
    self.remoteSerializer = remoteSerializer
  }

  // MARK: - MaybeDocument (`remote_documents.contents`)

  static let maybeDocumentDocumentFieldNumber = 4

  /// Encodes a `MutableDocument` as a local `MaybeDocument` protobuf payload, transparently
  /// wrapping compressible payloads exceeding 256 bytes in a `0x01`-prefixed LZ4 frame via
  /// `LocalBlobCompression.compressIfBeneficial`.
  ///
  /// Wire schema (uncompressed protobuf body):
  /// - 1 (`int64`): `version.seconds`
  /// - 2 (`int32`): `version.nanoseconds`
  /// - 3 (`enum`): `sync_state` (`0` = synced, `1` = hasLocalMutations, `2` =
  /// hasCommittedMutations)
  /// - 4 (`google.firestore.v1.Document`): `document` (present when `state == .found`)
  public func encodeMaybeDocument(_ doc: MutableDocument) throws -> Data {
    var w = ProtobufWriter(capacity: 128)
    w.writeInt64(fieldNumber: 1, value: doc.version.seconds)
    w.writeInt32(fieldNumber: 2, value: doc.version.nanoseconds)
    let syncCode: Int32
    switch doc.syncState {
    case .synced: syncCode = 0
    case .hasLocalMutations: syncCode = 1
    case .hasCommittedMutations: syncCode = 2
    }
    w.writeEnum(fieldNumber: 3, rawValue: syncCode)
    if doc.isFoundDocument {
      try w.writeMessage(fieldNumber: Self.maybeDocumentDocumentFieldNumber) { docWriter in
        try remoteSerializer.writeDocumentFieldsLocal(data: doc.data, to: &docWriter)
      }
    }
    return LocalBlobCompression.compressIfBeneficial(w.data)
  }

  /// Decodes a local `MaybeDocument` protobuf payload back into a `MutableDocument`.
  public func decodeMaybeDocument(_ data: Data,
                                  key: DocumentKey,
                                  state: MutableDocument.State,
                                  readTime: SnapshotVersion) throws -> MutableDocument {
    try data.withUnsafeBytes { raw in
      let buf = raw.bindMemory(to: UInt8.self)
      return try decodeMaybeDocument(bytes: buf, key: key, state: state, readTime: readTime)
    }
  }

  /// Zero-copy decode of a local `MaybeDocument` protobuf payload directly from borrowed bytes,
  /// transparently decompressing `0x01`-prefixed LZ4 BLOBs when present.
  // SAFETY: `bytes` is a caller-borrowed byte buffer valid for the duration of this call.
  public func decodeMaybeDocument(bytes: UnsafeBufferPointer<UInt8>,
                                  key: DocumentKey,
                                  state: MutableDocument.State,
                                  readTime: SnapshotVersion) throws -> MutableDocument {
    if bytes.first == LocalBlobCompression.lz4MagicByte {
      var decompressed: [UInt8] = []
      _ = try LocalBlobCompression.decompressIfNeeded(bytes, into: &decompressed)
      return try decompressed.withUnsafeBufferPointer { buf in
        try decodeUncompressedMaybeDocument(bytes: buf, key: key, state: state, readTime: readTime)
      }
    }
    return try decodeUncompressedMaybeDocument(
      bytes: bytes,
      key: key,
      state: state,
      readTime: readTime
    )
  }

  /// Decodes only document metadata (`state`, `version`, `syncState`, `readTime`) without
  /// deserializing the field map (`fieldNumber == 4`) or fully decompressing large LZ4 blobs,
  /// used by `applyRemoteDocuments` version guards.
  // SAFETY: `bytes` is a caller-borrowed byte buffer valid for the duration of this call.
  public func decodeMaybeDocumentMetadata(bytes: UnsafeBufferPointer<UInt8>,
                                          key: DocumentKey,
                                          state: MutableDocument.State,
                                          readTime: SnapshotVersion) throws -> MutableDocument {
    if bytes.first == LocalBlobCompression.lz4MagicByte {
      var prefix: [UInt8] = []
      let prefixLimit = 64
      let (_, complete) = try LocalBlobCompression.decompressPrefixIfNeeded(
        bytes,
        maxBytes: prefixLimit,
        into: &prefix
      )
      if complete, let meta = try prefix.withUnsafeBufferPointer({ buf in
        try tryDecodePrefixMetadata(bytes: buf, key: key, state: state, readTime: readTime)
      }) {
        return meta
      }
      var decompressed: [UInt8] = []
      _ = try LocalBlobCompression.decompressIfNeeded(bytes, into: &decompressed)
      return try decompressed.withUnsafeBufferPointer { buf in
        try decodeUncompressedMaybeDocumentMetadata(
          bytes: buf,
          key: key,
          state: state,
          readTime: readTime
        )
      }
    }
    return try decodeUncompressedMaybeDocumentMetadata(
      bytes: bytes,
      key: key,
      state: state,
      readTime: readTime
    )
  }

  /// Attempts to decode fields 1..3 from a truncated leading LZ4 prefix, returning a result only
  /// once field 4's tag is encountered (confirming all leading metadata fields were decoded).
  // SAFETY: `bytes` is a caller-borrowed byte buffer valid for the duration of this call.
  private func tryDecodePrefixMetadata(bytes: UnsafeBufferPointer<UInt8>,
                                       key: DocumentKey,
                                       state: MutableDocument.State,
                                       readTime: SnapshotVersion) throws -> MutableDocument? {
    var r = UnsafeProtobufReader(bytes, maxDepth: Self.trustedLocalMaxDepth)
    var versionSeconds: Int64 = 0
    var versionNanos: Int32 = 0
    var syncCode: Int32 = 0

    do {
      while let (fn, wt) = try r.nextTag() {
        switch fn {
        case 1:
          try r.expectWireType(wt, .varint)
          versionSeconds = try r.readInt64()
        case 2:
          try r.expectWireType(wt, .varint)
          versionNanos = try r.readInt32()
        case 3:
          try r.expectWireType(wt, .varint)
          syncCode = try r.readInt32()
        case 4:
          return makeMetadataDocument(
            key: key,
            state: state,
            versionSeconds: versionSeconds,
            versionNanos: versionNanos,
            syncCode: syncCode,
            readTime: readTime
          )
        default:
          return nil
        }
      }
    } catch {
      return nil
    }
    return nil
  }

  private func makeMetadataDocument(key: DocumentKey,
                                    state: MutableDocument.State,
                                    versionSeconds: Int64,
                                    versionNanos: Int32,
                                    syncCode: Int32,
                                    readTime: SnapshotVersion) -> MutableDocument {
    let version = Timestamp(seconds: versionSeconds, nanoseconds: versionNanos)
    let syncState: MutableDocument.DocumentSyncState
    switch syncCode {
    case 1: syncState = .hasLocalMutations
    case 2: syncState = .hasCommittedMutations
    default: syncState = .synced
    }
    return MutableDocument(
      key: key,
      state: state,
      version: version,
      readTime: readTime,
      syncState: syncState
    )
  }

  // SAFETY: `bytes` is a caller-borrowed byte buffer valid for the duration of this call.
  private func decodeUncompressedMaybeDocumentMetadata(bytes: UnsafeBufferPointer<UInt8>,
                                                       key: DocumentKey,
                                                       state: MutableDocument.State,
                                                       readTime: SnapshotVersion) throws
    -> MutableDocument {
    var r = UnsafeProtobufReader(bytes, maxDepth: Self.trustedLocalMaxDepth)
    var versionSeconds: Int64 = 0
    var versionNanos: Int32 = 0
    var syncCode: Int32 = 0

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .varint)
        versionSeconds = try r.readInt64()
      case 2:
        try r.expectWireType(wt, .varint)
        versionNanos = try r.readInt32()
      case 3:
        try r.expectWireType(wt, .varint)
        syncCode = try r.readInt32()
      case 4:
        return makeMetadataDocument(
          key: key,
          state: state,
          versionSeconds: versionSeconds,
          versionNanos: versionNanos,
          syncCode: syncCode,
          readTime: readTime
        )
      default:
        try r.skip(wireType: wt)
      }
    }

    return makeMetadataDocument(
      key: key,
      state: state,
      versionSeconds: versionSeconds,
      versionNanos: versionNanos,
      syncCode: syncCode,
      readTime: readTime
    )
  }

  // SAFETY: `bytes` is a caller-borrowed byte buffer valid for the duration of this call.
  private func decodeUncompressedMaybeDocument(bytes: UnsafeBufferPointer<UInt8>,
                                               key: DocumentKey,
                                               state: MutableDocument.State,
                                               readTime: SnapshotVersion) throws
    -> MutableDocument {
    var r = UnsafeProtobufReader(bytes, maxDepth: Self.trustedLocalMaxDepth)
    var versionSeconds: Int64 = 0
    var versionNanos: Int32 = 0
    var syncCode: Int32 = 0
    var objectValue = ObjectValue()

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .varint)
        versionSeconds = try r.readInt64()
      case 2:
        try r.expectWireType(wt, .varint)
        versionNanos = try r.readInt32()
      case 3:
        try r.expectWireType(wt, .varint)
        syncCode = try r.readInt32()
      case 4:
        try r.expectWireType(wt, .lengthDelimited)
        var docReader = try r.readSubmessage()
        objectValue = try remoteSerializer.readDocumentFields(
          from: &docReader,
          unpackSerializedContainers: false
        )
      default:
        try r.skip(wireType: wt)
      }
    }

    let version = Timestamp(seconds: versionSeconds, nanoseconds: versionNanos)
    let syncState: MutableDocument.DocumentSyncState
    switch syncCode {
    case 1: syncState = .hasLocalMutations
    case 2: syncState = .hasCommittedMutations
    default: syncState = .synced
    }

    if state == .found {
      return MutableDocument(
        key: key,
        state: .found,
        version: version,
        readTime: readTime,
        data: objectValue,
        syncState: syncState
      )
    }
    return MutableDocument(
      key: key,
      state: state,
      version: version,
      readTime: readTime,
      syncState: syncState
    )
  }

  // MARK: - MutationBatch (`mutations.mutations`)

  /// Encodes a `MutationBatch` using the official `WriteBatch` proto field layout, transparently
  /// wrapping compressible payloads exceeding 256 bytes in a `0x01`-prefixed LZ4 frame via
  /// `LocalBlobCompression.compressIfBeneficial`.
  ///
  /// Wire schema (uncompressed protobuf body):
  /// - 1 (`int32`): `batch_id`
  /// - 2 (repeated `google.firestore.v1.Write`): `writes`
  /// - 3 (`google.protobuf.Timestamp`): `local_write_time`
  /// - 4 (repeated `google.firestore.v1.Write`): `base_writes`
  public func encodeMutationBatch(_ batch: MutationBatch) throws -> Data {
    var w = ProtobufWriter(capacity: 128)
    w.writeInt32(fieldNumber: 1, value: batch.batchID)
    for mutation in batch.mutations {
      try w.writeMessage(fieldNumber: 2) { mw in
        try remoteSerializer.writeMutation(mutation, to: &mw)
      }
    }
    if batch.localWriteTime != .zero {
      w.writeMessage(fieldNumber: 3) { tw in
        remoteSerializer.writeTimestamp(batch.localWriteTime, to: &tw)
      }
    }
    for baseMutation in batch.baseMutations {
      try w.writeMessage(fieldNumber: 4) { bw in
        try remoteSerializer.writeMutation(baseMutation, to: &bw)
      }
    }
    return LocalBlobCompression.compressIfBeneficial(w.data)
  }

  /// Decodes a `WriteBatch` protobuf payload (uncompressed or LZ4-framed) back into a
  /// `MutationBatch`.
  public func decodeMutationBatch(_ data: Data) throws -> MutationBatch {
    let rawData = try LocalBlobCompression.decompressDataIfNeeded(data)
    var r = ProtobufReader(rawData, maxDepth: Self.trustedLocalMaxDepth)
    var batchID: Int32 = 0
    var localWriteTime: Timestamp = .zero
    var baseMutations: [Mutation] = []
    var mutations: [Mutation] = []

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .varint)
        batchID = try r.readInt32()
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try mutations.append(
          remoteSerializer.readMutation(from: &sub, unpackSerializedContainers: false)
        )
      case 3:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        localWriteTime = try remoteSerializer.readTimestamp(from: &sub)
      case 4:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try baseMutations.append(
          remoteSerializer.readMutation(from: &sub, unpackSerializedContainers: false)
        )
      default:
        try r.skip(wireType: wt)
      }
    }
    return MutationBatch(
      batchID: batchID,
      localWriteTime: localWriteTime,
      baseMutations: baseMutations,
      mutations: mutations
    )
  }

  // MARK: - TargetData (`targets.target_proto`)

  /// Encodes `TargetData` as a local `Target` protobuf payload.
  ///
  /// Wire schema:
  /// - 1 (`int32`): `target_id`
  /// - 2 (`Timestamp`): `snapshot_version`
  /// - 3 (`bytes`): `resume_token`
  /// - 4 (`int64`): `last_listen_sequence_number`
  /// - 5 (`TargetSpec`): normalized `Target` specification
  /// - 7 (`Timestamp`): `last_limbo_free_snapshot_version`
  public func encodeTargetData(_ targetData: TargetData) throws -> Data {
    var w = ProtobufWriter(capacity: 128)
    w.writeInt32(fieldNumber: 1, value: targetData.targetID)
    if targetData.snapshotVersion != .zero {
      w.writeMessage(fieldNumber: 2) { remoteSerializer.writeTimestamp(
        targetData.snapshotVersion,
        to: &$0
      ) }
    }
    w.writeBytes(fieldNumber: 3, value: targetData.resumeToken)
    w.writeInt64(fieldNumber: 4, value: targetData.sequenceNumber)
    try w.writeMessage(fieldNumber: 5) { try writeTargetSpec(targetData.target, to: &$0) }
    if targetData.lastLimboFreeSnapshotVersion != .zero {
      w.writeMessage(fieldNumber: 7) {
        remoteSerializer.writeTimestamp(targetData.lastLimboFreeSnapshotVersion, to: &$0)
      }
    }
    return w.data
  }

  /// Decodes a local `Target` protobuf payload back into `TargetData`.
  public func decodeTargetData(_ data: Data) throws -> TargetData {
    var r = ProtobufReader(data, maxDepth: Self.trustedLocalMaxDepth)
    var targetID: Int32 = 0
    var snapshotVersion: SnapshotVersion = .zero
    var resumeToken = Data()
    var sequenceNumber: Int64 = 0
    var target: Target? = nil
    var lastLimboFreeVersion: SnapshotVersion = .zero

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .varint)
        targetID = try r.readInt32()
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        snapshotVersion = try remoteSerializer.readTimestamp(from: &sub)
      case 3:
        try r.expectWireType(wt, .lengthDelimited)
        resumeToken = try r.readBytes()
      case 4:
        try r.expectWireType(wt, .varint)
        sequenceNumber = try r.readInt64()
      case 5:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        target = try readTargetSpec(from: &sub)
      case 7:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        lastLimboFreeVersion = try remoteSerializer.readTimestamp(from: &sub)
      default:
        try r.skip(wireType: wt)
      }
    }

    guard let target else {
      throw SerializerError.invalidProto("TargetData proto missing TargetSpec")
    }
    return TargetData(
      target: target,
      targetID: targetID,
      sequenceNumber: sequenceNumber,
      snapshotVersion: snapshotVersion,
      lastLimboFreeSnapshotVersion: lastLimboFreeVersion,
      resumeToken: resumeToken
    )
  }

  // MARK: - FieldIndex (`index_configuration.index_proto`)

  /// Encodes a `FieldIndex` using the `google.firestore.admin.v1.Index` layout:
  /// - 1 (`string`): `collection_group`
  /// - 3 (repeated `IndexField`): field_path (1), order (2: 1=ASC, 2=DESC), array_config (3:
  /// 1=CONTAINS)
  public func encodeFieldIndex(_ index: FieldIndex) -> Data {
    var w = ProtobufWriter(capacity: 64)
    w.writeString(fieldNumber: 1, value: index.collectionGroup)
    for seg in index.segments {
      w.writeMessage(fieldNumber: 3) { sw in
        sw.writeString(fieldNumber: 1, value: seg.fieldPath.serverFormatString)
        switch seg.kind {
        case .ascending:
          sw.writeEnum(fieldNumber: 2, rawValue: 1)
        case .descending:
          sw.writeEnum(fieldNumber: 2, rawValue: 2)
        case .contains:
          sw.writeEnum(fieldNumber: 3, rawValue: 1)
        }
      }
    }
    return w.data
  }

  /// Decodes a `FieldIndex` protobuf payload.
  public func decodeFieldIndex(_ data: Data, indexID: Int32) throws -> FieldIndex {
    var r = ProtobufReader(data, maxDepth: Self.trustedLocalMaxDepth)
    var collectionGroup = ""
    var segments: [FieldIndexSegment] = []

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        collectionGroup = try r.readString()
      case 3:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try segments.append(readFieldIndexSegment(from: &sub))
      default:
        try r.skip(wireType: wt)
      }
    }
    return FieldIndex(indexID: indexID, collectionGroup: collectionGroup, segments: segments)
  }

  private func readFieldIndexSegment(from r: inout ProtobufReader) throws -> FieldIndexSegment {
    var pathStr = ""
    var kind: FieldIndexSegment.Kind = .ascending
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        pathStr = try r.readString()
      case 2:
        try r.expectWireType(wt, .varint)
        let orderRaw = try r.readInt32()
        guard orderRaw == 1 || orderRaw == 2 else {
          throw SerializerError.invalidProto("Unknown FieldIndexSegment order: \(orderRaw)")
        }
        kind = (orderRaw == 2) ? .descending : .ascending
      case 3:
        try r.expectWireType(wt, .varint)
        let arrayRaw = try r.readInt32()
        guard arrayRaw == 1 else {
          throw SerializerError.invalidProto("Unknown FieldIndexSegment array_config: \(arrayRaw)")
        }
        kind = .contains
      default:
        try r.skip(wireType: wt)
      }
    }
    return try FieldIndexSegment(fieldPath: FieldPath.parseServerFormat(pathStr), kind: kind)
  }

  // MARK: - BundledQuery (`named_queries.bundled_query_proto`)

  /// Encodes a `BundledQuery` (`target` + `limitType`) losslessly as protobuf bytes.
  public func encodeBundledQuery(_ bundledQuery: BundledQuery) throws -> Data {
    var w = ProtobufWriter(capacity: 96)
    try w.writeMessage(fieldNumber: 1) { try writeTargetSpec(bundledQuery.target, to: &$0) }
    w.writeEnum(fieldNumber: 2, rawValue: bundledQuery.limitType == .last ? 1 : 0)
    return w.data
  }

  /// Decodes a `BundledQuery` protobuf payload back into `BundledQuery`.
  public func decodeBundledQuery(_ data: Data) throws -> BundledQuery {
    var r = ProtobufReader(data, maxDepth: Self.trustedLocalMaxDepth)
    var target: Target? = nil
    var limitType: Query.LimitType = .first

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        target = try readTargetSpec(from: &sub)
      case 2:
        try r.expectWireType(wt, .varint)
        let limitRaw = try r.readInt32()
        guard limitRaw == 0 || limitRaw == 1 else {
          throw SerializerError.invalidProto("Unknown BundledQuery limitType: \(limitRaw)")
        }
        limitType = (limitRaw == 1) ? .last : .first
      default:
        try r.skip(wireType: wt)
      }
    }
    guard let target else {
      throw SerializerError.invalidProto("BundledQuery proto missing TargetSpec")
    }
    return BundledQuery(target: target, limitType: limitType)
  }
}

extension LocalSerializer {
  // MARK: - TargetSpec Protobuf Helpers

  func writeTargetSpec(_ target: Target, to w: inout ProtobufWriter) throws {
    for segment in target.path.segments {
      w.writeString(fieldNumber: 1, value: segment, emitDefault: true)
    }
    if let cg = target.collectionGroup {
      w.writeString(fieldNumber: 2, value: cg, emitDefault: true)
    }
    for filter in target.filters {
      try w.writeMessage(fieldNumber: 3) { try writeFilter(filter, to: &$0) }
    }
    for ob in target.orderBy {
      w.writeMessage(fieldNumber: 4) { ow in
        ow.writeString(fieldNumber: 1, value: ob.field.serverFormatString)
        ow.writeEnum(fieldNumber: 2, rawValue: ob.direction == .descending ? 2 : 1)
      }
    }
    if let limit = target.limit {
      w.writeMessage(fieldNumber: 5) { lw in
        lw.writeInt64(fieldNumber: 1, value: Int64(limit), emitDefault: true)
      }
    }
    if let startAt = target.startAt {
      try w.writeMessage(fieldNumber: 6) { try writeBound(startAt, to: &$0) }
    }
    if let endAt = target.endAt {
      try w.writeMessage(fieldNumber: 7) { try writeBound(endAt, to: &$0) }
    }
  }

  func readTargetSpec(from r: inout ProtobufReader) throws -> Target {
    var segments: [String] = []
    var collectionGroup: String? = nil
    var filters: [Filter] = []
    var orderBy: [OrderBy] = []
    var limit: Int? = nil
    var startAt: Bound? = nil
    var endAt: Bound? = nil

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        try segments.append(r.readString())
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        collectionGroup = try r.readString()
      case 3:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try filters.append(readFilter(from: &sub))
      case 4:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try orderBy.append(readOrderBy(from: &sub))
      case 5:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        limit = try readInt64Wrapper(from: &sub)
      case 6:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        startAt = try readBound(from: &sub)
      case 7:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        endAt = try readBound(from: &sub)
      default:
        try r.skip(wireType: wt)
      }
    }

    return Target(
      path: ResourcePath(segments),
      collectionGroup: collectionGroup,
      filters: filters,
      orderBy: orderBy,
      limit: limit,
      startAt: startAt,
      endAt: endAt
    )
  }

  private func readOrderBy(from r: inout ProtobufReader) throws -> OrderBy {
    var fieldStr = ""
    var dir: OrderBy.Direction = .ascending
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        fieldStr = try r.readString()
      case 2:
        try r.expectWireType(wt, .varint)
        let dirRaw = try r.readInt32()
        guard dirRaw == 1 || dirRaw == 2 else {
          throw SerializerError.invalidProto("Unknown OrderBy direction: \(dirRaw)")
        }
        dir = (dirRaw == 2) ? .descending : .ascending
      default:
        try r.skip(wireType: wt)
      }
    }
    return try OrderBy(field: FieldPath.parseServerFormat(fieldStr), direction: dir)
  }

  private func readInt64Wrapper(from r: inout ProtobufReader) throws -> Int {
    var value: Int64 = 0
    while let (fn, wt) = try r.nextTag() {
      if fn == 1 {
        try r.expectWireType(wt, .varint)
        value = try r.readInt64()
      } else {
        try r.skip(wireType: wt)
      }
    }
    guard let converted = Int(exactly: value) else {
      throw SerializerError.invalidProto("Int64 wrapper out of Int range: \(value)")
    }
    return converted
  }

  private func writeBound(_ bound: Bound, to w: inout ProtobufWriter) throws {
    for value in bound.position {
      try w.writeMessage(fieldNumber: 1) { try remoteSerializer.writeValue(value, to: &$0) }
    }
    w.writeBool(fieldNumber: 2, value: bound.inclusive)
  }

  private func readBound(from r: inout ProtobufReader) throws -> Bound {
    var position: [FirestoreValue] = []
    var inclusive = false
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try position.append(
          remoteSerializer.readValue(from: &sub, unpackSerializedContainers: false)
        )
      case 2:
        try r.expectWireType(wt, .varint)
        inclusive = try r.readBool()
      default:
        try r.skip(wireType: wt)
      }
    }
    return Bound(position: position, inclusive: inclusive)
  }

  private func writeFilter(_ filter: Filter, to w: inout ProtobufWriter) throws {
    switch filter {
    case let .and(sub):
      try w.writeMessage(fieldNumber: 1) { cw in
        cw.writeEnum(fieldNumber: 1, rawValue: 1)
        for child in sub {
          try cw.writeMessage(fieldNumber: 2) { try writeFilter(child, to: &$0) }
        }
      }
    case let .or(sub):
      try w.writeMessage(fieldNumber: 1) { cw in
        cw.writeEnum(fieldNumber: 1, rawValue: 2)
        for child in sub {
          try cw.writeMessage(fieldNumber: 2) { try writeFilter(child, to: &$0) }
        }
      }
    case let .field(fp, op, value):
      try w.writeMessage(fieldNumber: 2) { fw in
        fw.writeString(fieldNumber: 1, value: fp.serverFormatString)
        fw.writeString(fieldNumber: 2, value: op.rawValue)
        try fw.writeMessage(fieldNumber: 3) { try remoteSerializer.writeValue(value, to: &$0) }
      }
    }
  }

  private func readFilter(from r: inout ProtobufReader) throws -> Filter {
    var result: Filter? = nil
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        result = try readCompositeFilter(from: &sub)
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        result = try readFieldFilter(from: &sub)
      default:
        try r.skip(wireType: wt)
      }
    }
    guard let result else {
      throw SerializerError.invalidProto("Empty Filter message")
    }
    return result
  }

  private func readCompositeFilter(from r: inout ProtobufReader) throws -> Filter {
    var opCode: Int32 = 1
    var children: [Filter] = []
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .varint)
        opCode = try r.readInt32()
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try children.append(readFilter(from: &sub))
      default:
        try r.skip(wireType: wt)
      }
    }
    guard opCode == 1 || opCode == 2 else {
      throw SerializerError.invalidProto("Unknown CompositeFilter operator: \(opCode)")
    }
    return opCode == 2 ? .or(children) : .and(children)
  }

  private func readFieldFilter(from r: inout ProtobufReader) throws -> Filter {
    var fieldStr = ""
    var opStr = ""
    var value: FirestoreValue = .null
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        fieldStr = try r.readString()
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        opStr = try r.readString()
      case 3:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        value = try remoteSerializer.readValue(from: &sub, unpackSerializedContainers: false)
      default:
        try r.skip(wireType: wt)
      }
    }
    guard let op = FilterOperator(rawValue: opStr) else {
      throw SerializerError.invalidProto("Unknown FilterOperator: \(opStr)")
    }
    return try .field(FieldPath.parseServerFormat(fieldStr), op, value)
  }
}
