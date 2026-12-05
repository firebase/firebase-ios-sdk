// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/serializer.{h,cc}
//   Android: firebase-firestore/.../remote/RemoteSerializer.java
//   Web:     packages/firestore/src/remote/serializer.ts
// Swift divergence: zero-dependency `ProtobufWireCodec` wire codec for `google.firestore.v1`
// RPCs, preserving raw UTF-8 map keys (`RawUTF8Key`) and IEEE-754 double bit patterns.

import FirestoreTransport
import Foundation

public enum SerializerError: Error, Sendable, Equatable {
  case unimplemented(String)
  case invalidProto(String)
}

/// Aggregation field specification for `RunAggregationQuery` (`count`, `sum`, `avg`).
public enum AggregateField: Sendable, Equatable, Hashable {
  case count(alias: String, upTo: Int64? = nil)
  case sum(field: FieldPath, alias: String)
  case average(field: FieldPath, alias: String)

  public var alias: String {
    switch self {
    case .count(let a, _), .sum(_, let a), .average(_, let a): return a
    }
  }
}

/// Result of `FirestoreEngine.runAggregationQuery`.
public struct AggregateQuerySnapshot: Sendable, Equatable {
  public let query: Query
  public let results: [String: FirestoreValue]

  public init(query: Query, results: [String: FirestoreValue]) {
    self.query = query
    self.results = results
  }
}

/// Decoded `google.firestore.v1.WriteResponse` payload.
public struct DecodedWriteResponse: Sendable, Equatable {
  public let streamID: String
  public let streamToken: Data
  public let commitTime: SnapshotVersion?
  public let writeResults: [MutationResult]

  public init(
    streamID: String = "",
    streamToken: Data = Data(),
    commitTime: SnapshotVersion? = nil,
    writeResults: [MutationResult] = []
  ) {
    self.streamID = streamID
    self.streamToken = streamToken
    self.commitTime = commitTime
    self.writeResults = writeResults
  }
}

/// Decoded `google.firestore.v1.BatchGetDocumentsResponse` payload.
public enum DecodedBatchGetDocument: Sendable, Equatable {
  case found(MutableDocument)
  case missing(DocumentKey)
  case empty
}

/// Zero-dependency protobuf3 wire serializer between `FirestoreCore` domain types and
/// `google.firestore.v1` binary wire payloads, mirroring `firebase-ios-sdk/Firestore/core/src/remote/serializer.cc`.
///
/// Preserves exact raw-UTF-8 map keys (`RawUTF8Key`) across wire encode/decode so NFD and NFC
/// sibling keys never collapse under Swift `String` canonical Unicode equality.
public struct FirestoreSerializer: Sendable {
  public let databaseID: DatabaseID

  public init(databaseID: DatabaseID) {
    self.databaseID = databaseID
  }

  public var databaseName: String {
    "projects/\(databaseID.projectID)/databases/\(databaseID.databaseID)"
  }

  public var documentsRootName: String {
    "\(databaseName)/documents"
  }

  public func encodeKey(_ key: DocumentKey) -> String {
    "\(documentsRootName)/\(key.canonicalString)"
  }

  public func encodeQueryPath(_ path: ResourcePath) -> String {
    if path.segments.isEmpty {
      return documentsRootName
    }
    return "\(documentsRootName)/\(path.canonicalString)"
  }

  public func decodeKey(_ name: String) throws -> DocumentKey {
    let prefix = "\(documentsRootName)/"
    guard name.hasPrefix(prefix) else {
      throw SerializerError.invalidProto("Document name does not match database prefix: \(name)")
    }
    return DocumentKey(canonical: String(name.dropFirst(prefix.count)))
  }

  // MARK: - Timestamp Encoding / Decoding (`google.protobuf.Timestamp`)

  public func writeTimestamp(_ ts: Timestamp, to w: inout ProtobufWriter) {
    w.writeInt64(fieldNumber: 1, value: ts.seconds)
    w.writeInt32(fieldNumber: 2, value: ts.nanoseconds)
  }

  public func readTimestamp(from r: inout ProtobufReader) throws -> Timestamp {
    var seconds: Int64 = 0
    var nanos: Int32 = 0
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .varint)
        seconds = try r.readInt64()
      case 2:
        try r.expectWireType(wt, .varint)
        nanos = try r.readInt32()
      default:
        try r.skip(wireType: wt)
      }
    }
    return Timestamp(seconds: seconds, nanoseconds: nanos)
  }

  // MARK: - Value Encoding / Decoding (`google.firestore.v1.Value`)

  public func encodeValueBytes(_ value: FirestoreValue) throws -> Data {
    var w = ProtobufWriter()
    try writeValue(value, to: &w)
    return w.data
  }

  public func decodeValueBytes(_ data: Data) throws -> FirestoreValue {
    var r = ProtobufReader(data)
    return try readValue(from: &r)
  }

  public func writeValue(_ value: FirestoreValue, to w: inout ProtobufWriter) throws {
    // All Value arms live in `oneof value_type`, so zero/empty defaults MUST be emitted!
    switch value {
    case .null:
      w.writeEnum(fieldNumber: 11, rawValue: 0, emitDefault: true)
    case .boolean(let b):
      w.writeBool(fieldNumber: 1, value: b, emitDefault: true)
    case .integer(let i):
      w.writeInt64(fieldNumber: 2, value: i, emitDefault: true)
    case .double(let d):
      w.writeDouble(fieldNumber: 3, value: d, emitDefault: true)
    case .timestamp(let ts):
      w.writeMessage(fieldNumber: 10) { writeTimestamp(ts, to: &$0) }
    case .serverTimestamp(let ts, let prev):
      var sentinel: [RawUTF8Key: FirestoreValue] = [
        RawUTF8Key("__type__"): .string("server_timestamp"),
        RawUTF8Key("__local_write_time__"): .timestamp(ts),
      ]
      if let prev {
        sentinel[RawUTF8Key("__previous_value__")] = prev
      }
      try w.writeMessage(fieldNumber: 6) { mw in
        try writeMapFields(sentinel, fieldNumber: 1, to: &mw)
      }
    case .string(let s):
      w.writeString(fieldNumber: 17, value: s, emitDefault: true)
    case .bytes(let data):
      w.writeBytes(fieldNumber: 18, value: data, emitDefault: true)
    case .reference(let ref):
      let full =
        "projects/\(ref.databaseID.projectID)/databases/\(ref.databaseID.databaseID)/documents/\(ref.key.canonicalString)"
      w.writeString(fieldNumber: 5, value: full, emitDefault: true)
    case .geoPoint(let gp):
      w.writeMessage(fieldNumber: 8) { gw in
        gw.writeDouble(fieldNumber: 1, value: gp.latitude)
        gw.writeDouble(fieldNumber: 2, value: gp.longitude)
      }
    case .array(let items):
      try w.writeMessage(fieldNumber: 9) { aw in
        try writeArrayValue(items, to: &aw)
      }
    case .vector(let vec):
      w.writeMessage(fieldNumber: 6) { mw in
        // Vector wire encoding: MapValue { "__type__": "__vector__", "value": ArrayValue([doubles...]) }
        mw.writeMessage(fieldNumber: 1) { entry in
          entry.writeString(fieldNumber: 1, value: "__type__")
          entry.writeMessage(fieldNumber: 2) { vw in
            vw.writeString(fieldNumber: 17, value: "__vector__", emitDefault: true)
          }
        }
        mw.writeMessage(fieldNumber: 1) { entry in
          entry.writeString(fieldNumber: 1, value: "value")
          entry.writeMessage(fieldNumber: 2) { vw in
            vw.writeMessage(fieldNumber: 9) { aw in
              for d in vec.values {
                aw.writeMessage(fieldNumber: 1) { ew in
                  ew.writeDouble(fieldNumber: 3, value: d, emitDefault: true)
                }
              }
            }
          }
        }
      }
    case .map(let fields):
      try w.writeMessage(fieldNumber: 6) { mw in
        try writeMapFields(fields, fieldNumber: 1, to: &mw)
      }
    }
  }

  private func writeArrayValue(_ items: [FirestoreValue], to w: inout ProtobufWriter) throws {
    for item in items {
      try w.writeMessage(fieldNumber: 1) { ew in
        try writeValue(item, to: &ew)
      }
    }
  }

  private func readArrayValue(from r: inout ProtobufReader) throws -> [FirestoreValue] {
    var out: [FirestoreValue] = []
    while let (fn, wt) = try r.nextTag() {
      if fn == 1 {
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        out.append(try readValue(from: &sub))
      } else {
        try r.skip(wireType: wt)
      }
    }
    return out
  }

  /// Writes a `map<string, Value>` deterministically ordered by raw UTF-8 key bytes.
  private func writeMapFields(
    _ fields: [RawUTF8Key: FirestoreValue],
    fieldNumber: Int,
    to w: inout ProtobufWriter
  ) throws {
    for key in fields.keys.sorted() {
      guard let val = fields[key] else { continue }
      try w.writeMessage(fieldNumber: fieldNumber) { entry in
        entry.writeString(fieldNumber: 1, value: key.rawValue)
        try entry.writeMessage(fieldNumber: 2) { vw in
          try writeValue(val, to: &vw)
        }
      }
    }
  }

  /// Reads one protobuf `map<string, Value>` entry submessage (`key = 1`, `value = 2`),
  /// preserving exact raw-UTF-8 keys (`RawUTF8Key`).
  private func readMapEntry(from r: inout ProtobufReader) throws -> (RawUTF8Key, FirestoreValue) {
    var key = RawUTF8Key("")
    var value: FirestoreValue? = nil
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        key = try r.readRawUTF8Key()
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        value = try readValue(from: &sub)
      default:
        try r.skip(wireType: wt)
      }
    }
    return (key, value ?? .null)
  }

  public func readValue(from r: inout ProtobufReader) throws -> FirestoreValue {
    var decoded: FirestoreValue? = nil
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:  // boolean_value
        try r.expectWireType(wt, .varint)
        decoded = .boolean(try r.readBool())
      case 2:  // integer_value
        try r.expectWireType(wt, .varint)
        decoded = .integer(try r.readInt64())
      case 3:  // double_value
        try r.expectWireType(wt, .fixed64)
        decoded = .double(try r.readDouble())
      case 5:  // reference_value
        try r.expectWireType(wt, .lengthDelimited)
        let full = try r.readString()
        let parts = full.split(separator: "/").map(String.init)
        guard parts.count >= 6, parts[0] == "projects", parts[2] == "databases", parts[4] == "documents" else {
          throw SerializerError.invalidProto("Invalid referenceValue: \(full)")
        }
        decoded = .reference(
          DocumentReferenceValue(
            databaseID: DatabaseID(projectID: parts[1], databaseID: parts[3]),
            key: DocumentKey(path: ResourcePath(Array(parts[5...])))
          )
        )
      case 6:  // map_value
        try r.expectWireType(wt, .lengthDelimited)
        var mapReader = try r.readSubmessage()
        var fields: [RawUTF8Key: FirestoreValue] = [:]
        while let (mfn, mwt) = try mapReader.nextTag() {
          if mfn == 1 {
            try mapReader.expectWireType(mwt, .lengthDelimited)
            var entryReader = try mapReader.readSubmessage()
            let (k, v) = try readMapEntry(from: &entryReader)
            fields[k] = v
          } else {
            try mapReader.skip(wireType: mwt)
          }
        }
        if case .string(let typeStr) = fields[RawUTF8Key("__type__")],
          typeStr == "__vector__",
          case .array(let vecElems) = fields[RawUTF8Key("value")]
        {
          var doubles: [Double] = []
          doubles.reserveCapacity(vecElems.count)
          for elem in vecElems {
            switch elem {
            case .double(let d): doubles.append(d)
            case .integer(let i): doubles.append(Double(i))
            default: break
            }
          }
          decoded = .vector(VectorValue(doubles))
        } else if case .string(let typeStr) = fields[RawUTF8Key("__type__")],
          typeStr == "server_timestamp",
          case .timestamp(let localTime) = fields[RawUTF8Key("__local_write_time__")]
        {
          decoded = .serverTimestamp(
            localWriteTime: localTime,
            previousValue: fields[RawUTF8Key("__previous_value__")]
          )
        } else {
          decoded = .map(fields)
        }
      case 8:  // geo_point_value (`google.type.LatLng`)
        try r.expectWireType(wt, .lengthDelimited)
        var gpReader = try r.readSubmessage()
        var lat = 0.0
        var lng = 0.0
        while let (gfn, gwt) = try gpReader.nextTag() {
          switch gfn {
          case 1:
            try gpReader.expectWireType(gwt, .fixed64)
            lat = try gpReader.readDouble()
          case 2:
            try gpReader.expectWireType(gwt, .fixed64)
            lng = try gpReader.readDouble()
          default:
            try gpReader.skip(wireType: gwt)
          }
        }
        decoded = .geoPoint(GeoPoint(latitude: lat, longitude: lng))
      case 9:  // array_value
        try r.expectWireType(wt, .lengthDelimited)
        var arrReader = try r.readSubmessage()
        decoded = .array(try readArrayValue(from: &arrReader))
      case 10:  // timestamp_value
        try r.expectWireType(wt, .lengthDelimited)
        var tsReader = try r.readSubmessage()
        decoded = .timestamp(try readTimestamp(from: &tsReader))
      case 11:  // null_value
        try r.expectWireType(wt, .varint)
        _ = try r.readVarint()
        decoded = .null
      case 17:  // string_value
        try r.expectWireType(wt, .lengthDelimited)
        decoded = .string(try r.readString())
      case 18:  // bytes_value
        try r.expectWireType(wt, .lengthDelimited)
        decoded = .bytes(try r.readBytes())
      default:
        try r.skip(wireType: wt)
      }
    }
    guard let decoded else {
      throw SerializerError.invalidProto("Empty Value.valueType")
    }
    return decoded
  }

  // MARK: - Document Encoding / Decoding (`google.firestore.v1.Document`)

  public func encodeDocumentBytes(key: DocumentKey, data: ObjectValue) throws -> Data {
    var w = ProtobufWriter()
    try writeDocument(key: key, data: data, to: &w)
    return w.data
  }

  public func decodeDocumentBytes(_ data: Data) throws -> MutableDocument {
    var r = ProtobufReader(data)
    return try readDocument(from: &r)
  }

  public func writeDocument(key: DocumentKey, data: ObjectValue, to w: inout ProtobufWriter) throws {
    w.writeString(fieldNumber: 1, value: encodeKey(key))
    try writeMapFields(data.fields, fieldNumber: 2, to: &w)
  }

  public func readDocument(from r: inout ProtobufReader) throws -> MutableDocument {
    var name = ""
    var fields: [RawUTF8Key: FirestoreValue] = [:]
    var updateTime: SnapshotVersion = .zero
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:  // name
        try r.expectWireType(wt, .lengthDelimited)
        name = try r.readString()
      case 2:  // fields map entry
        try r.expectWireType(wt, .lengthDelimited)
        var entryReader = try r.readSubmessage()
        let (k, v) = try readMapEntry(from: &entryReader)
        fields[k] = v
      case 4:  // update_time
        try r.expectWireType(wt, .lengthDelimited)
        var tsReader = try r.readSubmessage()
        updateTime = try readTimestamp(from: &tsReader)
      default:
        try r.skip(wireType: wt)
      }
    }
    let key = try decodeKey(name)
    return MutableDocument(
      key: key,
      state: .found,
      version: updateTime,
      readTime: updateTime,
      data: ObjectValue(fields),
      syncState: .synced
    )
  }

  // MARK: - Precondition, FieldTransform, Mutation (`google.firestore.v1.Write`)

  private func writePrecondition(_ precondition: Precondition, fieldNumber: Int, to w: inout ProtobufWriter) {
    switch precondition {
    case .none:
      return
    case .exists(let exists):
      w.writeMessage(fieldNumber: fieldNumber) { pw in
        pw.writeBool(fieldNumber: 1, value: exists, emitDefault: true)
      }
    case .updateTime(let ver):
      w.writeMessage(fieldNumber: fieldNumber) { pw in
        pw.writeMessage(fieldNumber: 2) { writeTimestamp(ver, to: &$0) }
      }
    }
  }

  private func readPrecondition(from r: inout ProtobufReader) throws -> Precondition {
    var pre: Precondition = .none
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:  // exists
        try r.expectWireType(wt, .varint)
        pre = .exists(try r.readBool())
      case 2:  // update_time
        try r.expectWireType(wt, .lengthDelimited)
        var tsReader = try r.readSubmessage()
        pre = .updateTime(try readTimestamp(from: &tsReader))
      default:
        try r.skip(wireType: wt)
      }
    }
    return pre
  }

  private func writeFieldTransform(_ transform: FieldTransform, to w: inout ProtobufWriter) throws {
    w.writeString(fieldNumber: 1, value: transform.fieldPath.serverFormatString)
    switch transform.operation {
    case .serverTimestamp:
      w.writeEnum(fieldNumber: 2, rawValue: 1, emitDefault: true)  // REQUEST_TIME = 1
    case .increment(let operand):
      try w.writeMessage(fieldNumber: 3) { try writeValue(operand, to: &$0) }
    case .maximum(let operand):
      try w.writeMessage(fieldNumber: 4) { try writeValue(operand, to: &$0) }
    case .minimum(let operand):
      try w.writeMessage(fieldNumber: 5) { try writeValue(operand, to: &$0) }
    case .arrayUnion(let elems):
      try w.writeMessage(fieldNumber: 6) { try writeArrayValue(elems, to: &$0) }
    case .arrayRemove(let elems):
      try w.writeMessage(fieldNumber: 7) { try writeArrayValue(elems, to: &$0) }
    }
  }

  private func readFieldTransform(from r: inout ProtobufReader) throws -> FieldTransform {
    var fieldPathStr = ""
    var op: FieldTransformOperation? = nil
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        fieldPathStr = try r.readString()
      case 2:  // set_to_server_value
        try r.expectWireType(wt, .varint)
        _ = try r.readVarint()
        op = .serverTimestamp
      case 3:  // increment
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = .increment(try readValue(from: &sub))
      case 4:  // maximum
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = .maximum(try readValue(from: &sub))
      case 5:  // minimum
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = .minimum(try readValue(from: &sub))
      case 6:  // append_missing_elements
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = .arrayUnion(try readArrayValue(from: &sub))
      case 7:  // remove_all_from_array
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = .arrayRemove(try readArrayValue(from: &sub))
      default:
        try r.skip(wireType: wt)
      }
    }
    let fp = try FieldPath.parseServerFormat(fieldPathStr)
    guard let op else {
      throw SerializerError.invalidProto("Empty FieldTransform.transformType")
    }
    return FieldTransform(fieldPath: fp, operation: op)
  }

  public func encodeMutationBytes(_ mutation: Mutation) throws -> Data {
    var w = ProtobufWriter()
    try writeMutation(mutation, to: &w)
    return w.data
  }

  public func decodeMutationBytes(_ data: Data) throws -> Mutation {
    var r = ProtobufReader(data)
    return try readMutation(from: &r)
  }

  public func writeMutation(_ mutation: Mutation, to w: inout ProtobufWriter) throws {
    switch mutation {
    case .set(let key, let data, let precondition, let transforms):
      try w.writeMessage(fieldNumber: 1) { try writeDocument(key: key, data: data, to: &$0) }
      writePrecondition(precondition, fieldNumber: 4, to: &w)
      for t in transforms {
        try w.writeMessage(fieldNumber: 7) { try writeFieldTransform(t, to: &$0) }
      }
    case .patch(let key, let data, let mask, let precondition, let transforms):
      try w.writeMessage(fieldNumber: 1) { try writeDocument(key: key, data: data, to: &$0) }
      w.writeMessage(fieldNumber: 3) { mw in
        for fp in mask.sorted() {
          mw.writeString(fieldNumber: 1, value: fp.serverFormatString)
        }
      }
      writePrecondition(precondition, fieldNumber: 4, to: &w)
      for t in transforms {
        try w.writeMessage(fieldNumber: 7) { try writeFieldTransform(t, to: &$0) }
      }
    case .delete(let key, let precondition):
      w.writeString(fieldNumber: 2, value: encodeKey(key), emitDefault: true)
      writePrecondition(precondition, fieldNumber: 4, to: &w)
    case .verify(let key, let precondition):
      w.writeString(fieldNumber: 5, value: encodeKey(key), emitDefault: true)
      writePrecondition(precondition, fieldNumber: 4, to: &w)
    }
  }

  public func readMutation(from r: inout ProtobufReader) throws -> Mutation {
    enum Op {
      case update(MutableDocument)
      case delete(String)
      case verify(String)
      case legacyTransform
    }
    var op: Op? = nil
    var hasMask = false
    var maskPaths: [String] = []
    var precondition: Precondition = .none
    var transforms: [FieldTransform] = []

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:  // update (Document)
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = .update(try readDocument(from: &sub))
      case 2:  // delete
        try r.expectWireType(wt, .lengthDelimited)
        op = .delete(try r.readString())
      case 3:  // update_mask (DocumentMask)
        try r.expectWireType(wt, .lengthDelimited)
        hasMask = true
        var sub = try r.readSubmessage()
        while let (mfn, mwt) = try sub.nextTag() {
          if mfn == 1 {
            try sub.expectWireType(mwt, .lengthDelimited)
            maskPaths.append(try sub.readString())
          } else {
            try sub.skip(wireType: mwt)
          }
        }
      case 4:  // current_document (Precondition)
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        precondition = try readPrecondition(from: &sub)
      case 5:  // verify
        try r.expectWireType(wt, .lengthDelimited)
        op = .verify(try r.readString())
      case 6:  // legacy transform
        try r.skip(wireType: wt)
        op = .legacyTransform
      case 7:  // update_transforms
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        transforms.append(try readFieldTransform(from: &sub))
      default:
        try r.skip(wireType: wt)
      }
    }

    guard let op else {
      throw SerializerError.invalidProto("Empty Write.operation")
    }
    switch op {
    case .update(let doc):
      if hasMask {
        let paths = Set(try maskPaths.map { try FieldPath.parseServerFormat($0) })
        return .patch(key: doc.key, data: doc.data, mask: paths, precondition: precondition, transforms: transforms)
      }
      return .set(key: doc.key, data: doc.data, precondition: precondition, transforms: transforms)
    case .delete(let name):
      return .delete(key: try decodeKey(name), precondition: precondition)
    case .verify(let name):
      return .verify(key: try decodeKey(name), precondition: precondition)
    case .legacyTransform:
      throw SerializerError.invalidProto("Legacy Write.transform not supported")
    }
  }

  // MARK: - Target & StructuredQuery Encoding (`google.firestore.v1.Target`)

  public func encodeTargetBytes(
    query: Query,
    targetID: Int32,
    resumeToken: Data = Data(),
    readTime: SnapshotVersion = .zero,
    expectedCount: Int32? = nil
  ) throws -> Data {
    let target = query.toTarget()
    var w = ProtobufWriter()
    try writeTarget(
      target: target,
      targetID: targetID,
      resumeToken: resumeToken,
      readTime: readTime,
      expectedCount: expectedCount,
      to: &w
    )
    return w.data
  }

  func writeTarget(
    target: Target,
    targetID: Int32,
    resumeToken: Data,
    readTime: SnapshotVersion = .zero,
    expectedCount: Int32?,
    to w: inout ProtobufWriter
  ) throws {
    if target.isDocumentQuery {
      w.writeMessage(fieldNumber: 3) { dw in
        dw.writeString(fieldNumber: 2, value: encodeQueryPath(target.path))
      }
    } else {
      try w.writeMessage(fieldNumber: 2) { qw in
        try writeQueryTarget(target, to: &qw)
      }
    }
    if !resumeToken.isEmpty {
      w.writeBytes(fieldNumber: 4, value: resumeToken, emitDefault: true)
      if let expectedCount {
        w.writeMessage(fieldNumber: 12) { ew in
          ew.writeInt32(fieldNumber: 1, value: expectedCount)
        }
      }
    } else if readTime != .zero {
      w.writeMessage(fieldNumber: 11) { writeTimestamp(readTime, to: &$0) }
    }
    w.writeInt32(fieldNumber: 5, value: targetID)
  }

  private func writeStructuredQuery(_ target: Target, to sq: inout ProtobufWriter) throws {
    let collectionID: String
    let allDescendants: Bool
    if let cg = target.collectionGroup {
      collectionID = cg
      allDescendants = true
    } else {
      collectionID = target.path.lastSegment ?? ""
      allDescendants = false
    }
    // from = 2 (CollectionSelector { collection_id = 2, all_descendants = 3 })
    sq.writeMessage(fieldNumber: 2) { sel in
      sel.writeString(fieldNumber: 2, value: collectionID)
      sel.writeBool(fieldNumber: 3, value: allDescendants)
    }
    if !target.filters.isEmpty {
      try sq.writeMessage(fieldNumber: 3) { fw in
        if target.filters.count == 1 {
          try writeFilter(target.filters[0], to: &fw)
        } else {
          try writeFilter(.and(target.filters), to: &fw)
        }
      }
    }
    for ob in target.orderBy {
      sq.writeMessage(fieldNumber: 4) { ow in
        ow.writeMessage(fieldNumber: 1) { fr in
          fr.writeString(fieldNumber: 2, value: ob.field.serverFormatString)
        }
        // Direction: ASCENDING = 1, DESCENDING = 2
        ow.writeEnum(fieldNumber: 2, rawValue: ob.direction == .descending ? 2 : 1)
      }
    }
    if let limit = target.limit {
      sq.writeMessage(fieldNumber: 5) { lw in
        lw.writeInt32(fieldNumber: 1, value: Int32(limit))
      }
    }
    if let startAt = target.startAt {
      try sq.writeMessage(fieldNumber: 7) { cw in
        for v in startAt.position {
          try cw.writeMessage(fieldNumber: 1) { try writeValue(v, to: &$0) }
        }
        cw.writeBool(fieldNumber: 2, value: startAt.inclusive)
      }
    }
    if let endAt = target.endAt {
      try sq.writeMessage(fieldNumber: 8) { cw in
        for v in endAt.position {
          try cw.writeMessage(fieldNumber: 1) { try writeValue(v, to: &$0) }
        }
        cw.writeBool(fieldNumber: 2, value: !endAt.inclusive)
      }
    }
  }

  private func writeQueryTarget(_ target: Target, to w: inout ProtobufWriter) throws {
    let parentPath = (target.collectionGroup != nil)
      ? encodeQueryPath(target.path)
      : encodeQueryPath(target.path.parent)
    w.writeString(fieldNumber: 1, value: parentPath)
    try w.writeMessage(fieldNumber: 2) { sq in
      try writeStructuredQuery(target, to: &sq)
    }
  }

  // MARK: - RunAggregationQuery Encoding / Decoding

  public func encodeRunAggregationQueryRequestBytes(
    query: Query,
    aggregates: [AggregateField]
  ) throws -> Data {
    // Mirrors Query::ToAggregateTarget() (`core/query.cc`): omit implicit `__name__` tiebreaker
    // ordering so server-side sum/avg aggregations do not fail with "fields after __name__".
    let target = Target(
      path: query.path,
      collectionGroup: query.collectionGroup,
      filters: query.filters,
      orderBy: query.orderBy,
      limit: query.limit,
      startAt: query.startAt,
      endAt: query.endAt
    )
    let parentPath = (target.collectionGroup != nil)
      ? encodeQueryPath(target.path)
      : encodeQueryPath(target.path.parent)
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: parentPath)
    try w.writeMessage(fieldNumber: 2) { saq in
      try saq.writeMessage(fieldNumber: 1) { sq in
        try writeStructuredQuery(target, to: &sq)
      }
      for agg in aggregates {
        saq.writeMessage(fieldNumber: 3) { aw in
          switch agg {
          case .count(let alias, let upTo):
            aw.writeMessage(fieldNumber: 1) { cw in
              if let upTo {
                cw.writeMessage(fieldNumber: 1) { iw in
                  iw.writeInt64(fieldNumber: 1, value: upTo)
                }
              }
            }
            aw.writeString(fieldNumber: 7, value: alias)
          case .sum(let field, let alias):
            aw.writeMessage(fieldNumber: 2) { sw in
              sw.writeMessage(fieldNumber: 1) { fr in
                fr.writeString(fieldNumber: 2, value: field.serverFormatString)
              }
            }
            aw.writeString(fieldNumber: 7, value: alias)
          case .average(let field, let alias):
            aw.writeMessage(fieldNumber: 3) { avgw in
              avgw.writeMessage(fieldNumber: 1) { fr in
                fr.writeString(fieldNumber: 2, value: field.serverFormatString)
              }
            }
            aw.writeString(fieldNumber: 7, value: alias)
          }
        }
      }
    }
    return w.data
  }

  public func decodeRunAggregationQueryResponseBytes(_ data: Data) throws -> [String: FirestoreValue] {
    var r = ProtobufReader(data)
    var results: [String: FirestoreValue] = [:]
    while let (fn, wt) = try r.nextTag() {
      if fn == 1 {  // result (`AggregationResult`)
        try r.expectWireType(wt, .lengthDelimited)
        var ar = try r.readSubmessage()
        while let (afn, awt) = try ar.nextTag() {
          if afn == 2 {  // aggregate_fields (map<string, Value>)
            try ar.expectWireType(awt, .lengthDelimited)
            var entry = try ar.readSubmessage()
            let (k, v) = try readMapEntry(from: &entry)
            results[k.rawValue] = v
          } else {
            try ar.skip(wireType: awt)
          }
        }
      } else {
        try r.skip(wireType: wt)
      }
    }
    return results
  }

  private func writeFilter(_ filter: Filter, to w: inout ProtobufWriter) throws {
    switch filter {
    case .and(let sub):
      try w.writeMessage(fieldNumber: 1) { cf in
        cf.writeEnum(fieldNumber: 1, rawValue: 1)  // AND = 1
        for child in sub {
          try cf.writeMessage(fieldNumber: 2) { try writeFilter(child, to: &$0) }
        }
      }
    case .or(let sub):
      try w.writeMessage(fieldNumber: 1) { cf in
        cf.writeEnum(fieldNumber: 1, rawValue: 2)  // OR = 2
        for child in sub {
          try cf.writeMessage(fieldNumber: 2) { try writeFilter(child, to: &$0) }
        }
      }
    case .field(let fp, let op, let val):
      if op == .equal || op == .notEqual {
        if case .null = val {
          w.writeMessage(fieldNumber: 3) { uf in
            // IS_NULL = 3, IS_NOT_NULL = 5
            uf.writeEnum(fieldNumber: 1, rawValue: op == .equal ? 3 : 5)
            uf.writeMessage(fieldNumber: 2) { fr in
              fr.writeString(fieldNumber: 2, value: fp.serverFormatString)
            }
          }
          return
        }
        if case .double(let d) = val, d.isNaN {
          w.writeMessage(fieldNumber: 3) { uf in
            // IS_NAN = 2, IS_NOT_NAN = 4
            uf.writeEnum(fieldNumber: 1, rawValue: op == .equal ? 2 : 4)
            uf.writeMessage(fieldNumber: 2) { fr in
              fr.writeString(fieldNumber: 2, value: fp.serverFormatString)
            }
          }
          return
        }
      }
      try w.writeMessage(fieldNumber: 2) { ff in
        ff.writeMessage(fieldNumber: 1) { fr in
          fr.writeString(fieldNumber: 2, value: fp.serverFormatString)
        }
        ff.writeEnum(fieldNumber: 2, rawValue: fieldFilterOpRawValue(op))
        try ff.writeMessage(fieldNumber: 3) { try writeValue(val, to: &$0) }
      }
    }
  }

  private func fieldFilterOpRawValue(_ op: FilterOperator) -> Int32 {
    switch op {
    case .lessThan: return 1
    case .lessThanOrEqual: return 2
    case .greaterThan: return 3
    case .greaterThanOrEqual: return 4
    case .equal: return 5
    case .notEqual: return 6
    case .arrayContains: return 7
    case .in: return 8
    case .arrayContainsAny: return 9
    case .notIn: return 10
    }
  }

  // MARK: - RPC Request / Response Codecs (`Commit`, `BatchGetDocuments`, `Write`)

  public func encodeCommitRequestBytes(mutations: [Mutation], transaction: Data = Data()) throws -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    for m in mutations {
      try w.writeMessage(fieldNumber: 2) { try writeMutation(m, to: &$0) }
    }
    w.writeBytes(fieldNumber: 3, value: transaction)
    return w.data
  }

  public func encodeBatchGetDocumentsRequestBytes(keys: [DocumentKey]) -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    for k in keys {
      w.writeString(fieldNumber: 2, value: encodeKey(k))
    }
    return w.data
  }

  public func decodeBatchGetDocumentsResponseBytes(_ data: Data) throws -> DecodedBatchGetDocument {
    var r = ProtobufReader(data)
    var out: DecodedBatchGetDocument = .empty
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:  // found (Document)
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        out = .found(try readDocument(from: &sub))
      case 2:  // missing (string)
        try r.expectWireType(wt, .lengthDelimited)
        out = .missing(try decodeKey(try r.readString()))
      default:
        try r.skip(wireType: wt)
      }
    }
    return out
  }

  public func encodeWriteHandshakeBytes() -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    return w.data
  }

  public func encodeWriteMutationsBytes(mutations: [Mutation], streamToken: Data) throws -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    for m in mutations {
      try w.writeMessage(fieldNumber: 3) { try writeMutation(m, to: &$0) }
    }
    w.writeBytes(fieldNumber: 4, value: streamToken)
    return w.data
  }

  public func decodeWriteResponseBytes(_ data: Data) throws -> DecodedWriteResponse {
    var r = ProtobufReader(data)
    var streamID = ""
    var streamToken = Data()
    var commitTime: SnapshotVersion? = nil
    var rawResults: [(updateTime: SnapshotVersion?, transformResults: [FirestoreValue?])] = []

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:  // stream_id
        try r.expectWireType(wt, .lengthDelimited)
        streamID = try r.readString()
      case 2:  // stream_token
        try r.expectWireType(wt, .lengthDelimited)
        streamToken = try r.readBytes()
      case 3:  // write_results (repeated WriteResult)
        try r.expectWireType(wt, .lengthDelimited)
        var wr = try r.readSubmessage()
        var upd: SnapshotVersion? = nil
        var tr: [FirestoreValue?] = []
        while let (wfn, wwt) = try wr.nextTag() {
          switch wfn {
          case 1:  // update_time
            try wr.expectWireType(wwt, .lengthDelimited)
            var ts = try wr.readSubmessage()
            upd = try readTimestamp(from: &ts)
          case 2:  // transform_results
            try wr.expectWireType(wwt, .lengthDelimited)
            var vs = try wr.readSubmessage()
            tr.append(try? readValue(from: &vs))
          default:
            try wr.skip(wireType: wwt)
          }
        }
        rawResults.append((upd, tr))
      case 4:  // commit_time
        try r.expectWireType(wt, .lengthDelimited)
        var ts = try r.readSubmessage()
        commitTime = try readTimestamp(from: &ts)
      default:
        try r.skip(wireType: wt)
      }
    }

    let fallback = commitTime ?? .zero
    let results = rawResults.map {
      MutationResult(version: $0.updateTime ?? fallback, transformResults: $0.transformResults)
    }
    return DecodedWriteResponse(
      streamID: streamID,
      streamToken: streamToken,
      commitTime: commitTime,
      writeResults: results
    )
  }

  // MARK: - Mandatory GFE gRPC Routing & Auth Metadata

  public func requiredGRPCMetadata(
    authToken: String?,
    appCheckToken: String?,
    gmpAppID: String? = nil,
    extraHeaders: [(String, String)] = []
  ) -> GRPCMetadata {
    var md = GRPCMetadata([
      ("google-cloud-resource-prefix", databaseName),
      ("x-goog-request-params", "project_id=\(databaseID.projectID)&database_id=\(databaseID.databaseID)"),
      ("x-goog-api-client", "gl-swift/ fire/13.3.0-proto grpc/"),
    ])
    if let authToken, !authToken.isEmpty {
      md.append(name: "authorization", value: "Bearer \(authToken)")
    }
    if let appCheckToken, !appCheckToken.isEmpty {
      md.append(name: "x-firebase-appcheck", value: appCheckToken)
    }
    if let gmpAppID, !gmpAppID.isEmpty {
      md.append(name: "x-firebase-gmpid", value: gmpAppID)
    }
    for (name, value) in extraHeaders where !value.isEmpty {
      md.append(name: name, value: value)
    }
    return md
  }
}
