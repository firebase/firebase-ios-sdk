// Cross-SDK provenance:
//   C++:     Firestore/core/src/nanopb/reader.{h,cc}, writer.{h,cc}
//   Android: protobuf-javalite (generated wire codec)
//   Web:     packages/firestore/src/protos/firestore_proto_api.ts (JSON REST encoding)
// Swift divergence: zero-dependency, bounds-checked, fuzz-hardened protobuf3 binary wire reader
// and writer (`ProtobufReader`, `ProtobufWriter`) with `maxDepth = 64` and raw UTF-8 key reads.

import Foundation

/// Errors thrown by `ProtobufReader` on malformed, truncated, or overly nested wire payloads.
public enum ProtobufWireError: Error, Sendable, Equatable {
  case truncated
  case invalidVarint
  case invalidTag
  case invalidWireType(UInt8)
  case invalidUTF8
  case invalidLength(Int)
  case recursionLimitExceeded
  case unsupportedGroupWireType
}

/// Protobuf binary wire types (RFC / protobuf3 wire encoding specification).
public enum ProtobufWireType: UInt8, Sendable, Equatable {
  case varint = 0
  case fixed64 = 1
  case lengthDelimited = 2
  case startGroup = 3
  case endGroup = 4
  case fixed32 = 5
}

/// Zero-dependency, bounds-checked protobuf3 binary wire encoder with raw-UTF-8 preservation.
///
/// Follows standard proto3 presence rules:
/// - Scalar write helpers (`writeInt32`, `writeInt64`, `writeBool`, `writeEnum`, `writeDouble`,
///   `writeString`, `writeBytes`) omit default zero/empty values unless `emitDefault: true`
///   is passed (required for `oneof` arms such as `Value.boolean_value = false`,
///   `Value.integer_value = 0`, `Value.null_value = 0`, `Precondition.exists = false`).
/// - Embedded submessages (`writeMessage`) always emit their length-delimited tag (even when
///   empty, e.g., empty `DocumentMask {}`, `MapValue {}`, `ArrayValue {}`, `Int32Value { value: 0 }`).
public struct ProtobufWriter: Sendable {
  public private(set) var bytes: [UInt8]

  public init(capacity: Int = 64) {
    self.bytes = []
    self.bytes.reserveCapacity(capacity)
  }

  public var data: Data {
    Data(bytes)
  }

  // MARK: - Primitives

  public mutating func writeVarint(_ value: UInt64) {
    var v = value
    while v >= 0x80 {
      bytes.append(UInt8(v & 0x7F) | 0x80)
      v >>= 7
    }
    bytes.append(UInt8(v))
  }

  public mutating func writeTag(fieldNumber: Int, wireType: ProtobufWireType) {
    precondition(fieldNumber > 0 && fieldNumber <= 0x1FFF_FFFF, "Invalid protobuf field number")
    writeVarint(UInt64((fieldNumber << 3) | Int(wireType.rawValue)))
  }

  public mutating func writeFixed64(_ value: UInt64) {
    var le = value.littleEndian
    withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) }
  }

  public mutating func writeFixed32(_ value: UInt32) {
    var le = value.littleEndian
    withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) }
  }

  // MARK: - Typed Fields

  public mutating func writeInt32(fieldNumber: Int, value: Int32, emitDefault: Bool = false) {
    guard emitDefault || value != 0 else { return }
    writeTag(fieldNumber: fieldNumber, wireType: .varint)
    // Protobuf encodes negative int32 as 10-byte sign-extended 64-bit two's complement.
    writeVarint(UInt64(bitPattern: Int64(value)))
  }

  public mutating func writeInt64(fieldNumber: Int, value: Int64, emitDefault: Bool = false) {
    guard emitDefault || value != 0 else { return }
    writeTag(fieldNumber: fieldNumber, wireType: .varint)
    writeVarint(UInt64(bitPattern: value))
  }

  public mutating func writeEnum(fieldNumber: Int, rawValue: Int32, emitDefault: Bool = false) {
    writeInt32(fieldNumber: fieldNumber, value: rawValue, emitDefault: emitDefault)
  }

  public mutating func writeBool(fieldNumber: Int, value: Bool, emitDefault: Bool = false) {
    guard emitDefault || value else { return }
    writeTag(fieldNumber: fieldNumber, wireType: .varint)
    bytes.append(value ? 1 : 0)
  }

  public mutating func writeDouble(fieldNumber: Int, value: Double, emitDefault: Bool = false) {
    guard emitDefault || value.bitPattern != 0 else { return }
    writeTag(fieldNumber: fieldNumber, wireType: .fixed64)
    writeFixed64(value.bitPattern)
  }

  public mutating func writeBytes(fieldNumber: Int, value: Data, emitDefault: Bool = false) {
    guard emitDefault || !value.isEmpty else { return }
    writeTag(fieldNumber: fieldNumber, wireType: .lengthDelimited)
    writeVarint(UInt64(value.count))
    bytes.append(contentsOf: value)
  }

  public mutating func writeRawBytes(fieldNumber: Int, value: [UInt8], emitDefault: Bool = false) {
    guard emitDefault || !value.isEmpty else { return }
    writeTag(fieldNumber: fieldNumber, wireType: .lengthDelimited)
    writeVarint(UInt64(value.count))
    bytes.append(contentsOf: value)
  }

  public mutating func writeString(fieldNumber: Int, value: String, emitDefault: Bool = false) {
    guard emitDefault || !value.isEmpty else { return }
    let utf8 = Array(value.utf8)
    writeTag(fieldNumber: fieldNumber, wireType: .lengthDelimited)
    writeVarint(UInt64(utf8.count))
    bytes.append(contentsOf: utf8)
  }

  /// Writes a length-delimited submessage built by `body` (always emits tag, even if empty).
  public mutating func writeMessage(fieldNumber: Int, _ body: (inout ProtobufWriter) throws -> Void) rethrows {
    var sub = ProtobufWriter()
    try body(&sub)
    writeTag(fieldNumber: fieldNumber, wireType: .lengthDelimited)
    writeVarint(UInt64(sub.bytes.count))
    bytes.append(contentsOf: sub.bytes)
  }

  /// Writes pre-encoded submessage bytes under `fieldNumber` (always emits tag, even if empty).
  public mutating func writePreencodedMessage(fieldNumber: Int, payload: Data) {
    writeTag(fieldNumber: fieldNumber, wireType: .lengthDelimited)
    writeVarint(UInt64(payload.count))
    bytes.append(contentsOf: payload)
  }

  /// Writes a packed repeated `int32` field (omits if empty, standard proto3 default).
  public mutating func writePackedInt32(fieldNumber: Int, values: [Int32]) {
    guard !values.isEmpty else { return }
    var sub = ProtobufWriter(capacity: values.count * 2)
    for v in values {
      sub.writeVarint(UInt64(bitPattern: Int64(v)))
    }
    writeTag(fieldNumber: fieldNumber, wireType: .lengthDelimited)
    writeVarint(UInt64(sub.bytes.count))
    bytes.append(contentsOf: sub.bytes)
  }
}

/// Zero-dependency, bounds-checked, fuzz-hardened protobuf3 binary wire decoder.
///
/// Key safety invariants:
/// - Never traps on arbitrary untrusted byte slices (all errors thrown as `ProtobufWireError`).
/// - Enforces `maxDepth` (default 64) against maliciously nested messages.
/// - Enforces 10-byte varint cap and integer-overflow-safe slice bounds.
/// - Preserves exact raw UTF-8 byte sequences (`readRawUTF8Key()`) so NFD/NFC sibling map keys
///   never collide under Swift `String` canonical Unicode equality.
public struct ProtobufReader: Sendable {
  public static let defaultMaxDepth = 64

  private let buffer: [UInt8]
  private var cursor: Int
  private let end: Int
  private let remainingDepth: Int

  public init(_ data: Data, maxDepth: Int = ProtobufReader.defaultMaxDepth) {
    let arr = Array(data)
    self.buffer = arr
    self.cursor = 0
    self.end = arr.count
    self.remainingDepth = maxDepth
  }

  public init(_ bytes: [UInt8], start: Int = 0, end: Int? = nil, maxDepth: Int = ProtobufReader.defaultMaxDepth) {
    self.buffer = bytes
    self.cursor = start
    self.end = end ?? bytes.count
    self.remainingDepth = maxDepth
  }

  public var hasMore: Bool {
    cursor < end
  }

  public var bytesRemaining: Int {
    end - cursor
  }

  // MARK: - Tag & Primitive Reads

  /// Reads the next `(fieldNumber, wireType)` pair, or `nil` at end of message.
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

  public mutating func readVarint() throws -> UInt64 {
    var result: UInt64 = 0
    var shift: UInt64 = 0
    for byteIndex in 0..<10 {
      guard cursor < end else { throw ProtobufWireError.truncated }
      let b = buffer[cursor]
      cursor += 1
      if byteIndex == 9 && b > 0x01 {
        throw ProtobufWireError.invalidVarint
      }
      result |= UInt64(b & 0x7F) << shift
      if (b & 0x80) == 0 {
        return result
      }
      shift += 7
    }
    throw ProtobufWireError.invalidVarint
  }

  public mutating func readInt32() throws -> Int32 {
    let raw = try readVarint()
    return Int32(truncatingIfNeeded: Int64(bitPattern: raw))
  }

  public mutating func readInt64() throws -> Int64 {
    Int64(bitPattern: try readVarint())
  }

  public mutating func readBool() throws -> Bool {
    (try readVarint()) != 0
  }

  public mutating func readFixed64() throws -> UInt64 {
    guard end - cursor >= 8 else { throw ProtobufWireError.truncated }
    var val: UInt64 = 0
    for i in 0..<8 {
      val |= UInt64(buffer[cursor + i]) << UInt64(i * 8)
    }
    cursor += 8
    return val
  }

  public mutating func readFixed32() throws -> UInt32 {
    guard end - cursor >= 4 else { throw ProtobufWireError.truncated }
    var val: UInt32 = 0
    for i in 0..<4 {
      val |= UInt32(buffer[cursor + i]) << UInt32(i * 8)
    }
    cursor += 4
    return val
  }

  public mutating func readDouble() throws -> Double {
    Double(bitPattern: try readFixed64())
  }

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
    cursor += len
    return start..<(start + len)
  }

  public mutating func readBytes() throws -> Data {
    let range = try readLengthDelimitedRange()
    return Data(buffer[range])
  }

  public mutating func readByteArray() throws -> [UInt8] {
    let range = try readLengthDelimitedRange()
    return Array(buffer[range])
  }

  public mutating func readString() throws -> String {
    let range = try readLengthDelimitedRange()
    guard let s = String(bytes: buffer[range], encoding: .utf8) else {
      throw ProtobufWireError.invalidUTF8
    }
    return s
  }

  /// Reads a UTF-8 string into a `RawUTF8Key`, preserving exact NFD/NFC byte sequences.
  public mutating func readRawUTF8Key() throws -> RawUTF8Key {
    let range = try readLengthDelimitedRange()
    guard let s = String(bytes: buffer[range], encoding: .utf8) else {
      throw ProtobufWireError.invalidUTF8
    }
    return RawUTF8Key(s)
  }

  /// Creates a bounded sub-reader for an embedded length-delimited submessage, enforcing `maxDepth`.
  public mutating func readSubmessage() throws -> ProtobufReader {
    guard remainingDepth > 0 else {
      throw ProtobufWireError.recursionLimitExceeded
    }
    let range = try readLengthDelimitedRange()
    return ProtobufReader(buffer, start: range.lowerBound, end: range.upperBound, maxDepth: remainingDepth - 1)
  }

  /// Reads a repeated `int32` field supporting BOTH packed (`lengthDelimited`) and unpacked (`varint`) encodings.
  public mutating func readRepeatedInt32(wireType: ProtobufWireType, into target: inout [Int32]) throws {
    switch wireType {
    case .varint:
      target.append(try readInt32())
    case .lengthDelimited:
      var sub = try readSubmessage()
      while sub.hasMore {
        target.append(try sub.readInt32())
      }
    default:
      throw ProtobufWireError.invalidWireType(wireType.rawValue)
    }
  }

  /// Skips an unknown field cleanly according to its wire type.
  public mutating func skip(wireType: ProtobufWireType) throws {
    switch wireType {
    case .varint:
      _ = try readVarint()
    case .fixed64:
      _ = try readFixed64()
    case .lengthDelimited:
      _ = try readLengthDelimitedRange()
    case .fixed32:
      _ = try readFixed32()
    case .startGroup:
      guard remainingDepth > 0 else { throw ProtobufWireError.recursionLimitExceeded }
      // Skip legacy protobuf group until matching endGroup
      var sub = ProtobufReader(buffer, start: cursor, end: end, maxDepth: remainingDepth - 1)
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

  public func expectWireType(_ actual: ProtobufWireType, _ expected: ProtobufWireType) throws {
    guard actual == expected else {
      throw ProtobufWireError.invalidWireType(actual.rawValue)
    }
  }
}
