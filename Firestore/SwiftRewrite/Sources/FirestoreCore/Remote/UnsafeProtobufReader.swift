// Cross-SDK provenance:
//   C++:     Firestore/core/src/nanopb/reader.{h,cc}
//   Android: protobuf-javalite CodedInputStream
//   Web:     packages/firestore/src/protos/firestore_proto_api.ts
// Swift divergence: stack-only zero-copy protobuf3 reader over an `UnsafeBufferPointer<UInt8>`
// so SQLite BLOB decoding avoids `Data` / `[UInt8]` copies and per-submessage ARC traffic while
// preserving all fuzz-hardened bounds, UTF-8, and recursion-depth invariants.

import Foundation

/// Stack-only, zero-copy, bounds-checked protobuf3 binary wire reader over borrowed bytes.
///
/// Safety invariants match `ProtobufReader`:
/// - Never traps on arbitrary untrusted byte slices (all errors thrown as `ProtobufWireError`).
/// - Enforces `maxDepth` (default 64) against maliciously nested messages.
/// - Enforces 10-byte varint cap, overflow-safe slice bounds, and strict RFC 3629 UTF-8.
/// - Callers must guarantee the backing buffer outlives the `UnsafeProtobufReader` instance.
public struct UnsafeProtobufReader {
  public static let defaultMaxDepth = ProtobufReader.defaultMaxDepth

  private let base: UnsafePointer<UInt8>?
  private var cursor: Int
  private let end: Int
  private let remainingDepth: Int

  public init(_ buffer: UnsafeBufferPointer<UInt8>, maxDepth: Int = UnsafeProtobufReader.defaultMaxDepth) {
    self.base = buffer.baseAddress
    self.cursor = 0
    self.end = buffer.count
    self.remainingDepth = maxDepth
  }

  private init(base: UnsafePointer<UInt8>?, start: Int, end: Int, maxDepth: Int) {
    self.base = base
    self.cursor = start
    self.end = end
    self.remainingDepth = maxDepth
  }

  public var hasMore: Bool {
    cursor < end
  }

  @inline(__always)
  public mutating func nextTag() throws -> (fieldNumber: Int, wireType: ProtobufWireType)? {
    guard cursor < end else { return nil }
    let raw = try readVarint()
    if raw == 0 { throw ProtobufWireError.invalidTag }
    let fieldNum64 = raw >> 3
    if fieldNum64 == 0 || fieldNum64 > 0x1FFF_FFFF {
      throw ProtobufWireError.invalidTag
    }
    let wtRaw = UInt8(raw & 0x7)
    guard let wt = ProtobufWireType(rawValue: wtRaw) else {
      throw ProtobufWireError.invalidWireType(wtRaw)
    }
    return (Int(fieldNum64), wt)
  }

  @inline(__always)
  public mutating func readVarint() throws -> UInt64 {
    guard cursor < end, let base else { throw ProtobufWireError.truncated }
    let first = base[cursor]
    if first < 0x80 {
      cursor &+= 1
      return UInt64(first)
    }
    var result: UInt64 = UInt64(first & 0x7F)
    cursor &+= 1
    var shift: UInt64 = 7
    for byteIndex in 1..<10 {
      guard cursor < end else { throw ProtobufWireError.truncated }
      let b = base[cursor]
      cursor &+= 1
      if byteIndex == 9 && b > 0x01 {
        throw ProtobufWireError.invalidVarint
      }
      result |= UInt64(b & 0x7F) << shift
      if (b & 0x80) == 0 {
        return result
      }
      shift &+= 7
    }
    throw ProtobufWireError.invalidVarint
  }

  @inline(__always)
  public mutating func readInt32() throws -> Int32 {
    let raw = try readVarint()
    return Int32(truncatingIfNeeded: Int64(bitPattern: raw))
  }

  @inline(__always)
  public mutating func readInt64() throws -> Int64 {
    Int64(bitPattern: try readVarint())
  }

  @inline(__always)
  public mutating func readBool() throws -> Bool {
    (try readVarint()) != 0
  }

  @inline(__always)
  public mutating func readFixed64() throws -> UInt64 {
    guard end - cursor >= 8, let base else { throw ProtobufWireError.truncated }
    let raw = UnsafeRawPointer(base + cursor).loadUnaligned(as: UInt64.self)
    cursor &+= 8
    return UInt64(littleEndian: raw)
  }

  @inline(__always)
  public mutating func readFixed32() throws -> UInt32 {
    guard end - cursor >= 4, let base else { throw ProtobufWireError.truncated }
    let raw = UnsafeRawPointer(base + cursor).loadUnaligned(as: UInt32.self)
    cursor &+= 4
    return UInt32(littleEndian: raw)
  }

  @inline(__always)
  public mutating func readDouble() throws -> Double {
    Double(bitPattern: try readFixed64())
  }

  @inline(__always)
  public mutating func readLengthDelimitedRange() throws -> Range<Int> {
    let len64 = try readVarint()
    guard len64 <= UInt64(Int.max) else {
      throw ProtobufWireError.invalidLength(-1)
    }
    let len = Int(len64)
    guard len >= 0, len <= end - cursor else {
      throw ProtobufWireError.truncated
    }
    let start = cursor
    cursor &+= len
    return start..<(start + len)
  }

  /// Returns a borrowed zero-copy view of a length-delimited field without allocating.
  @inline(__always)
  public mutating func readLengthDelimitedSlice() throws -> UnsafeBufferPointer<UInt8> {
    let range = try readLengthDelimitedRange()
    guard let base, !range.isEmpty else {
      return UnsafeBufferPointer(start: nil, count: 0)
    }
    return UnsafeBufferPointer(start: base + range.lowerBound, count: range.count)
  }

  @inline(__always)
  public mutating func readBytes() throws -> Data {
    let slice = try readLengthDelimitedSlice()
    guard let ptr = slice.baseAddress, !slice.isEmpty else { return Data() }
    return Data(bytes: ptr, count: slice.count)
  }

  @inline(__always)
  public mutating func readString() throws -> String {
    let range = try readLengthDelimitedRange()
    if range.isEmpty { return "" }
    guard let base else { throw ProtobufWireError.truncated }
    return try FastUTF8.decodeValidString(base + range.lowerBound, count: range.count)
  }

  @inline(__always)
  public mutating func readRawUTF8Key() throws -> RawUTF8Key {
    RawUTF8Key(try readString())
  }

  @inline(__always)
  public mutating func readSubmessage() throws -> UnsafeProtobufReader {
    guard remainingDepth > 0 else {
      throw ProtobufWireError.recursionLimitExceeded
    }
    let range = try readLengthDelimitedRange()
    return UnsafeProtobufReader(
      base: base,
      start: range.lowerBound,
      end: range.upperBound,
      maxDepth: remainingDepth - 1
    )
  }

  public mutating func skip(wireType: ProtobufWireType) throws {
    switch wireType {
    case .varint:
      _ = try readVarint()
    case .fixed64:
      guard end - cursor >= 8 else { throw ProtobufWireError.truncated }
      cursor &+= 8
    case .lengthDelimited:
      _ = try readLengthDelimitedRange()
    case .fixed32:
      guard end - cursor >= 4 else { throw ProtobufWireError.truncated }
      cursor &+= 4
    case .startGroup:
      guard remainingDepth > 0 else { throw ProtobufWireError.recursionLimitExceeded }
      var sub = UnsafeProtobufReader(base: base, start: cursor, end: end, maxDepth: remainingDepth - 1)
      while let (_, wt) = try sub.nextTag() {
        if wt == .endGroup {
          cursor = sub.cursor
          return
        }
        try sub.skip(wireType: wt)
      }
      throw ProtobufWireError.truncated
    case .endGroup:
      throw ProtobufWireError.unsupportedGroupWireType
    }
  }

  @inline(__always)
  public func expectWireType(_ actual: ProtobufWireType, _ expected: ProtobufWireType) throws {
    guard actual == expected else {
      throw ProtobufWireError.invalidWireType(actual.rawValue)
    }
  }
}

// MARK: - Zero-Copy `FirestoreSerializer` Document & Value Decoding

extension FirestoreSerializer {
  public func readTimestamp(from r: inout UnsafeProtobufReader) throws -> Timestamp {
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
  public func readDocumentFields(from r: inout UnsafeProtobufReader) throws -> ObjectValue {
    var fields: [RawUTF8Key: FirestoreValue] = [:]
    fields.reserveCapacity(12)
    while let (fn, wt) = try r.nextTag() {
      if fn == 2 {
        try r.expectWireType(wt, .lengthDelimited)
        var entryReader = try r.readSubmessage()
        let (k, v) = try readMapEntry(from: &entryReader)
        fields[k] = v
      } else {
        try r.skip(wireType: wt)
      }
    }
    return ObjectValue(fields)
  }

  private func readArrayValue(from r: inout UnsafeProtobufReader) throws -> [FirestoreValue] {
    var out: [FirestoreValue] = []
    out.reserveCapacity(4)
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

  private func readMapEntry(from r: inout UnsafeProtobufReader) throws -> (RawUTF8Key, FirestoreValue) {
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

  public func readValue(from r: inout UnsafeProtobufReader) throws -> FirestoreValue {
    var decoded: FirestoreValue? = nil
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .varint)
        decoded = .boolean(try r.readBool())
      case 2:
        try r.expectWireType(wt, .varint)
        decoded = .integer(try r.readInt64())
      case 3:
        try r.expectWireType(wt, .fixed64)
        decoded = .double(try r.readDouble())
      case 5:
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
      case 6:
        try r.expectWireType(wt, .lengthDelimited)
        var mapReader = try r.readSubmessage()
        decoded = try readMapValue(from: &mapReader)
      case 8:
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
      case 9:
        try r.expectWireType(wt, .lengthDelimited)
        var arrReader = try r.readSubmessage()
        decoded = .array(try readArrayValue(from: &arrReader))
      case 10:
        try r.expectWireType(wt, .lengthDelimited)
        var tsReader = try r.readSubmessage()
        decoded = .timestamp(try readTimestamp(from: &tsReader))
      case 11:
        try r.expectWireType(wt, .varint)
        _ = try r.readVarint()
        decoded = .null
      case 17:
        try r.expectWireType(wt, .lengthDelimited)
        decoded = .string(try r.readString())
      case 18:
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

  private func readMapValue(from mapReader: inout UnsafeProtobufReader) throws -> FirestoreValue {
    var fields: [RawUTF8Key: FirestoreValue] = [:]
    fields.reserveCapacity(4)
    var sawTypeKey = false
    while let (mfn, mwt) = try mapReader.nextTag() {
      if mfn == 1 {
        try mapReader.expectWireType(mwt, .lengthDelimited)
        var entryReader = try mapReader.readSubmessage()
        let (k, v) = try readMapEntry(from: &entryReader)
        if !sawTypeKey && k.rawValue.utf8.count == 8 && FirestoreCompare.utf8Equal(k.rawValue, "__type__") {
          sawTypeKey = true
        }
        fields[k] = v
      } else {
        try mapReader.skip(wireType: mwt)
      }
    }
    if sawTypeKey, case .string(let typeStr) = fields[RawUTF8Key("__type__")] {
      if typeStr == "__vector__", case .array(let vecElems) = fields[RawUTF8Key("value")] {
        var doubles: [Double] = []
        doubles.reserveCapacity(vecElems.count)
        for elem in vecElems {
          switch elem {
          case .double(let d): doubles.append(d)
          case .integer(let i): doubles.append(Double(i))
          default: break
          }
        }
        return .vector(VectorValue(doubles))
      }
      if typeStr == "server_timestamp",
        case .timestamp(let localTime) = fields[RawUTF8Key("__local_write_time__")]
      {
        return .serverTimestamp(
          localWriteTime: localTime,
          previousValue: fields[RawUTF8Key("__previous_value__")]
        )
      }
    }
    return .map(fields)
  }
}
