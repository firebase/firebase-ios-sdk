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
//   C++:     Firestore/core/src/remote/serializer.{h,cc} (`EncodeValue`, `DecodeValue`, `DecodeDocument`)
//   Android: firebase-firestore/.../remote/RemoteSerializer.java
//   Web:     packages/firestore/src/remote/serializer.ts
// Swift divergence: shares one generic `ProtobufWireReading` implementation across both
// `ProtobufReader` and zero-copy `UnsafeProtobufReader` to keep wire validation identical.

import Foundation

/// Common wire-reading interface shared by `ProtobufReader` and `UnsafeProtobufReader`.
protocol ProtobufWireReading {
  mutating func nextTag() throws -> (fieldNumber: Int, wireType: ProtobufWireType)?
  mutating func readVarint() throws -> UInt64
  mutating func readInt32() throws -> Int32
  mutating func readInt64() throws -> Int64
  mutating func readBool() throws -> Bool
  mutating func readDouble() throws -> Double
  mutating func readBytes() throws -> Data
  mutating func readString() throws -> String
  mutating func readRawUTF8Key() throws -> RawUTF8Key
  mutating func readSubmessage() throws -> Self
  mutating func skip(wireType: ProtobufWireType, fieldNumber: Int?) throws
  func expectWireType(_ actual: ProtobufWireType, _ expected: ProtobufWireType) throws
}

extension ProtobufReader: ProtobufWireReading {}
extension UnsafeProtobufReader: ProtobufWireReading {}

public extension FirestoreSerializer {
  // MARK: - Timestamp Encoding / Decoding (`google.protobuf.Timestamp`)

  func writeTimestamp(_ ts: Timestamp, to w: inout ProtobufWriter) {
    w.writeInt64(fieldNumber: 1, value: ts.seconds)
    w.writeInt32(fieldNumber: 2, value: ts.nanoseconds)
  }

  func readTimestamp(from r: inout ProtobufReader) throws -> Timestamp {
    try readTimestampGeneric(from: &r)
  }

  func readTimestamp(from r: inout UnsafeProtobufReader) throws -> Timestamp {
    try readTimestampGeneric(from: &r)
  }

  private func readTimestampGeneric<R: ProtobufWireReading>(from r: inout R) throws -> Timestamp {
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
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    guard seconds >= Self.minTimestampSeconds && seconds <= Self.maxTimestampSeconds else {
      throw SerializerError.invalidProto("Timestamp seconds out of range: \(seconds)")
    }
    guard nanos >= 0 && nanos < 1_000_000_000 else {
      throw SerializerError.invalidProto("Timestamp nanoseconds out of range: \(nanos)")
    }
    return Timestamp(seconds: seconds, nanoseconds: nanos)
  }

  // MARK: - Value Encoding / Decoding (`google.firestore.v1.Value`)

  func encodeValueBytes(_ value: FirestoreValue) throws -> Data {
    var w = ProtobufWriter()
    try writeValue(value, to: &w)
    return w.data
  }

  func decodeValueBytes(_ data: Data) throws -> FirestoreValue {
    var r = ProtobufReader(data)
    return try readValue(from: &r)
  }

  func writeValue(_ value: FirestoreValue, to w: inout ProtobufWriter) throws {
    // All Value arms live in `oneof value_type`, so zero/empty defaults must always be emitted.
    switch value {
    case .null:
      w.writeEnum(fieldNumber: 11, rawValue: 0, emitDefault: true)
    case let .boolean(b):
      w.writeBool(fieldNumber: 1, value: b, emitDefault: true)
    case let .integer(i):
      w.writeInt64(fieldNumber: 2, value: i, emitDefault: true)
    case let .double(d):
      w.writeDouble(fieldNumber: 3, value: d, emitDefault: true)
    case let .timestamp(ts):
      w.writeMessage(fieldNumber: 10) { writeTimestamp(ts, to: &$0) }
    case let .serverTimestamp(ts, prev):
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
    case let .string(s):
      w.writeString(fieldNumber: 17, value: s, emitDefault: true)
    case let .bytes(data):
      w.writeBytes(fieldNumber: 18, value: data, emitDefault: true)
    case let .reference(ref):
      let full =
        "projects/\(ref.databaseID.projectID)/databases/\(ref.databaseID.databaseID)/documents/\(ref.key.canonicalString)"
      w.writeString(fieldNumber: 5, value: full, emitDefault: true)
    case let .geoPoint(gp):
      w.writeMessage(fieldNumber: 8) { gw in
        gw.writeDouble(fieldNumber: 1, value: gp.latitude)
        gw.writeDouble(fieldNumber: 2, value: gp.longitude)
      }
    case let .array(items):
      try w.writeMessage(fieldNumber: 9) { aw in
        try writeArrayValue(items, to: &aw)
      }
    case let .vector(vec):
      writeVectorValue(vec, to: &w)
    case let .map(fields):
      try w.writeMessage(fieldNumber: 6) { mw in
        try writeMapFields(fields, fieldNumber: 1, to: &mw)
      }
    }
  }

  private func writeVectorValue(_ vec: VectorValue, to w: inout ProtobufWriter) {
    w.writeMessage(fieldNumber: 6) { mw in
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
  }

  internal func writeArrayValue(_ items: [FirestoreValue], to w: inout ProtobufWriter) throws {
    for item in items {
      try w.writeMessage(fieldNumber: 1) { ew in
        try writeValue(item, to: &ew)
      }
    }
  }

  /// Writes a `map<string, Value>` deterministically ordered by raw UTF-8 key bytes.
  internal func writeMapFields(_ fields: [RawUTF8Key: FirestoreValue],
                               fieldNumber: Int,
                               to w: inout ProtobufWriter) throws {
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

  func readValue(from r: inout ProtobufReader) throws -> FirestoreValue {
    try readValueGeneric(from: &r)
  }

  func readValue(from r: inout UnsafeProtobufReader) throws -> FirestoreValue {
    try readValueGeneric(from: &r)
  }

  internal func readArrayValue<R: ProtobufWireReading>(from r: inout R) throws -> [FirestoreValue] {
    var out: [FirestoreValue] = []
    out.reserveCapacity(4)
    while let (fn, wt) = try r.nextTag() {
      if fn == 1 {
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try out.append(readValueGeneric(from: &sub))
      } else {
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    return out
  }

  /// Reads one protobuf `map<string, Value>` entry submessage (`key = 1`, `value = 2`),
  /// preserving exact raw-UTF-8 keys (`RawUTF8Key`) and requiring a present `value` field.
  internal func readMapEntry<R: ProtobufWireReading>(from r: inout R) throws
    -> (RawUTF8Key, FirestoreValue) {
    var key = RawUTF8Key("")
    var value: FirestoreValue?
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        key = try r.readRawUTF8Key()
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        value = try readValueGeneric(from: &sub)
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    guard let value else {
      throw SerializerError
        .invalidProto("Map entry missing required value for key: \(key.rawValue)")
    }
    return (key, value)
  }

  private func readValueGeneric<R: ProtobufWireReading>(from r: inout R) throws -> FirestoreValue {
    var decoded: FirestoreValue? = nil
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1: // boolean_value
        try r.expectWireType(wt, .varint)
        decoded = try .boolean(r.readBool())
      case 2: // integer_value
        try r.expectWireType(wt, .varint)
        decoded = try .integer(r.readInt64())
      case 3: // double_value
        try r.expectWireType(wt, .fixed64)
        decoded = try .double(r.readDouble())
      case 5: // reference_value
        try r.expectWireType(wt, .lengthDelimited)
        decoded = try readReferenceValue(r.readString())
      case 6: // map_value
        try r.expectWireType(wt, .lengthDelimited)
        var mapReader = try r.readSubmessage()
        decoded = try readMapValue(from: &mapReader)
      case 8: // geo_point_value (`google.type.LatLng`)
        try r.expectWireType(wt, .lengthDelimited)
        var gpReader = try r.readSubmessage()
        decoded = try readGeoPoint(from: &gpReader)
      case 9: // array_value
        try r.expectWireType(wt, .lengthDelimited)
        var arrReader = try r.readSubmessage()
        decoded = try .array(readArrayValue(from: &arrReader))
      case 10: // timestamp_value
        try r.expectWireType(wt, .lengthDelimited)
        var tsReader = try r.readSubmessage()
        decoded = try .timestamp(readTimestampGeneric(from: &tsReader))
      case 11: // null_value
        try r.expectWireType(wt, .varint)
        _ = try r.readVarint()
        decoded = .null
      case 17: // string_value
        try r.expectWireType(wt, .lengthDelimited)
        decoded = try .string(r.readString())
      case 18: // bytes_value
        try r.expectWireType(wt, .lengthDelimited)
        decoded = try .bytes(r.readBytes())
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    guard let decoded else {
      throw SerializerError.invalidProto("Empty Value.valueType")
    }
    return decoded
  }

  private func readReferenceValue(_ full: String) throws -> FirestoreValue {
    let parts = try Self.splitUTF8PathSegments(full[...].utf8)
    guard parts.count >= 7,
          parts[0] == "projects",
          parts[2] == "databases",
          parts[4] == "documents",
          (parts.count - 5) % 2 == 0
    else {
      throw SerializerError.invalidProto("Invalid referenceValue: \(full)")
    }
    return .reference(
      DocumentReferenceValue(
        databaseID: DatabaseID(projectID: parts[1], databaseID: parts[3]),
        key: DocumentKey(path: ResourcePath(Array(parts[5...])))
      )
    )
  }

  private func readGeoPoint<R: ProtobufWireReading>(from gpReader: inout R) throws
    -> FirestoreValue {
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
        try gpReader.skip(wireType: gwt, fieldNumber: gfn)
      }
    }
    return .geoPoint(GeoPoint(latitude: lat, longitude: lng))
  }

  private func readMapValue<R: ProtobufWireReading>(from mapReader: inout R) throws
    -> FirestoreValue {
    var fields: [RawUTF8Key: FirestoreValue] = [:]
    fields.reserveCapacity(4)
    var sawTypeKey = false
    while let (mfn, mwt) = try mapReader.nextTag() {
      if mfn == 1 {
        try mapReader.expectWireType(mwt, .lengthDelimited)
        var entryReader = try mapReader.readSubmessage()
        let (k, v) = try readMapEntry(from: &entryReader)
        if !sawTypeKey && k.rawValue.utf8.count == 8 && FirestoreCompare.utf8Equal(
          k.rawValue,
          "__type__"
        ) {
          sawTypeKey = true
        }
        fields[k] = v
      } else {
        try mapReader.skip(wireType: mwt, fieldNumber: mfn)
      }
    }
    if sawTypeKey, case let .string(typeStr) = fields[RawUTF8Key("__type__")] {
      if typeStr == "__vector__",
         fields.count == 2,
         case let .array(vecElems) = fields[RawUTF8Key("value")] {
        var doubles: [Double] = []
        doubles.reserveCapacity(vecElems.count)
        var allNumeric = true
        for elem in vecElems {
          switch elem {
          case let .double(d): doubles.append(d)
          case let .integer(i): doubles.append(Double(i))
          default: allNumeric = false
          }
          if !allNumeric { break }
        }
        if allNumeric {
          return .vector(VectorValue(doubles))
        }
      }
      if typeStr == "server_timestamp",
         case let .timestamp(localTime) = fields[RawUTF8Key("__local_write_time__")] {
        return .serverTimestamp(
          localWriteTime: localTime,
          previousValue: fields[RawUTF8Key("__previous_value__")]
        )
      }
    }
    return .map(fields)
  }

  // MARK: - Document Encoding / Decoding (`google.firestore.v1.Document`)

  func encodeDocumentBytes(key: DocumentKey, data: ObjectValue) throws -> Data {
    var w = ProtobufWriter()
    try writeDocument(key: key, data: data, to: &w)
    return w.data
  }

  func decodeDocumentBytes(_ data: Data) throws -> MutableDocument {
    var r = ProtobufReader(data)
    return try readDocument(from: &r)
  }

  func writeDocument(key: DocumentKey, data: ObjectValue, to w: inout ProtobufWriter) throws {
    w.writeString(fieldNumber: 1, value: encodeKey(key))
    try writeMapFields(data.fields, fieldNumber: 2, to: &w)
  }

  func readDocument(from r: inout ProtobufReader,
                    requireUpdateTime: Bool = false) throws -> MutableDocument {
    var name = ""
    var fields: [RawUTF8Key: FirestoreValue] = [:]
    var updateTime: SnapshotVersion?
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1: // name
        try r.expectWireType(wt, .lengthDelimited)
        name = try r.readString()
      case 2: // fields map entry
        try r.expectWireType(wt, .lengthDelimited)
        var entryReader = try r.readSubmessage()
        let (k, v) = try readMapEntry(from: &entryReader)
        fields[k] = v
      case 4: // update_time
        try r.expectWireType(wt, .lengthDelimited)
        var tsReader = try r.readSubmessage()
        updateTime = try readTimestamp(from: &tsReader)
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    let key = try decodeKey(name)
    let resolvedUpdateTime: SnapshotVersion
    if requireUpdateTime {
      guard let updateTime else {
        throw SerializerError.invalidProto("Got a document response with no snapshot version")
      }
      resolvedUpdateTime = updateTime
    } else {
      resolvedUpdateTime = updateTime ?? .zero
    }
    return MutableDocument(
      key: key,
      state: .found,
      version: resolvedUpdateTime,
      readTime: resolvedUpdateTime,
      data: ObjectValue(fields),
      syncState: .synced
    )
  }

  /// Writes only `Document.fields` (field 2), omitting field 1 (`name`) and map-key sorting,
  /// for compact local SQLite `remote_documents` persistence payloads.
  internal func writeDocumentFieldsLocal(data: ObjectValue, to w: inout ProtobufWriter) throws {
    for (key, val) in data.fields {
      try w.writeMessage(fieldNumber: 2) { entry in
        entry.writeString(fieldNumber: 1, value: key.rawValue)
        try entry.writeMessage(fieldNumber: 2) { vw in
          try writeValue(val, to: &vw)
        }
      }
    }
  }

  /// Decodes `Document.fields` (field 2) directly into an `ObjectValue`, ignoring legacy
  /// field 1 (`name`) when present.
  func readDocumentFields(from r: inout UnsafeProtobufReader) throws -> ObjectValue {
    var fields: [RawUTF8Key: FirestoreValue] = [:]
    fields.reserveCapacity(12)
    while let (fn, wt) = try r.nextTag() {
      if fn == 2 {
        try r.expectWireType(wt, .lengthDelimited)
        var entryReader = try r.readSubmessage()
        let (k, v) = try readMapEntry(from: &entryReader)
        fields[k] = v
      } else {
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    return ObjectValue(fields)
  }
}
