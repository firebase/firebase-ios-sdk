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
///   empty, e.g., empty `DocumentMask {}`, `MapValue {}`, `ArrayValue {}`, `Int32Value { value: 0
/// }`).
public struct ProtobufWriter: Sendable {
  public private(set) var bytes: [UInt8]

  public init(capacity: Int = 64) {
    bytes = []
    bytes.reserveCapacity(capacity)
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
    writeVarint((UInt64(fieldNumber) << 3) | UInt64(wireType.rawValue))
  }

  public mutating func writeFixed64(_ value: UInt64) {
    var le = value.littleEndian
    // SAFETY: `le` is a local `UInt64` value whose 8 bytes are copied synchronously.
    withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) }
  }

  public mutating func writeFixed32(_ value: UInt32) {
    var le = value.littleEndian
    // SAFETY: `le` is a local `UInt32` value whose 4 bytes are copied synchronously.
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
    writeTag(fieldNumber: fieldNumber, wireType: .lengthDelimited)
    let utf8 = value.utf8
    writeVarint(UInt64(utf8.count))
    bytes.append(contentsOf: utf8)
  }

  /// Writes a length-delimited submessage built by `body` (always emits tag, even if empty)
  /// directly into the parent buffer using an optimistic 1-byte length reservation.
  public mutating func writeMessage(fieldNumber: Int,
                                    _ body: (inout ProtobufWriter) throws -> Void) rethrows {
    let savedCount = bytes.count
    writeTag(fieldNumber: fieldNumber, wireType: .lengthDelimited)
    let lenPos = bytes.count
    bytes.append(0)
    let startPos = bytes.count
    do {
      try body(&self)
    } catch {
      bytes.removeSubrange(savedCount ..< bytes.count)
      throw error
    }
    let msgLen = bytes.count - startPos
    if msgLen < 0x80 {
      bytes[lenPos] = UInt8(msgLen)
    } else {
      patchLargeLength(at: lenPos, payloadStart: startPos, payloadLength: msgLen)
    }
  }

  private mutating func patchLargeLength(at lenPos: Int, payloadStart: Int, payloadLength: Int) {
    var varintBuf: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
      (0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    var v = UInt64(payloadLength)
    var varintLen = 0
    // SAFETY: `varintBuf` is a 10-byte stack tuple; `varintLen` stays within `0 ..< 10` for any
    // 64-bit unsigned length, and the pointer never escapes the closure.
    withUnsafeMutableBytes(of: &varintBuf) { raw in
      let ptr = raw.bindMemory(to: UInt8.self)
      while v >= 0x80 {
        ptr[varintLen] = UInt8(v & 0x7F) | 0x80
        v >>= 7
        varintLen &+= 1
      }
      ptr[varintLen] = UInt8(v)
      varintLen &+= 1
      let extra = varintLen - 1
      bytes.append(contentsOf: repeatElement(UInt8(0), count: extra))
      // SAFETY: `bytes` grew by `extra`, so `[payloadStart + extra, ...)` and `[lenPos, ...)`
      // fit inside `buf`, and `varintBuf` holds `varintLen <= 10` bytes.
      bytes.withUnsafeMutableBufferPointer { buf in
        guard let base = buf.baseAddress, let src = ptr.baseAddress else { return }
        memmove(base + payloadStart + extra, base + payloadStart, payloadLength)
        memcpy(base + lenPos, src, varintLen)
      }
    }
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
    writeMessage(fieldNumber: fieldNumber) { w in
      for v in values {
        w.writeVarint(UInt64(bitPattern: Int64(v)))
      }
    }
  }
}

/// Strict RFC 3629 UTF-8 validator with an 8-byte ASCII SWAR fast path, bypassing Foundation
/// `NSString` bridging when decoding protobuf strings.
enum FastUTF8 {
  // SAFETY: Callers guarantee `[base, base + count)` points to initialized memory valid for the call duration.
  @inline(__always)
  static func isValid(_ base: UnsafePointer<UInt8>, count: Int) -> Bool {
    var i = 0
    // SAFETY: `raw` aliases `base` for unaligned 8-byte reads guarded by `i &+ 8 <= count`.
    let raw = UnsafeRawPointer(base)
    while i &+ 8 <= count {
      let word = raw.loadUnaligned(fromByteOffset: i, as: UInt64.self)
      if (word & 0x8080_8080_8080_8080) != 0 {
        break
      }
      i &+= 8
    }
    while i < count {
      let b0 = base[i]
      if b0 < 0x80 {
        i &+= 1
      } else if b0 >= 0xC2 && b0 <= 0xDF {
        guard i &+ 1 < count else { return false }
        let b1 = base[i &+ 1]
        guard (b1 & 0xC0) == 0x80 else { return false }
        i &+= 2
      } else if b0 >= 0xE0 && b0 <= 0xEF {
        guard i &+ 2 < count else { return false }
        let b1 = base[i &+ 1]
        let b2 = base[i &+ 2]
        guard (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 else { return false }
        if b0 == 0xE0 && b1 < 0xA0 { return false }
        if b0 == 0xED && b1 >= 0xA0 { return false }
        i &+= 3
      } else if b0 >= 0xF0 && b0 <= 0xF4 {
        guard i &+ 3 < count else { return false }
        let b1 = base[i &+ 1]
        let b2 = base[i &+ 2]
        let b3 = base[i &+ 3]
        guard (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80
        else { return false }
        if b0 == 0xF0 && b1 < 0x90 { return false }
        if b0 == 0xF4 && b1 >= 0x90 { return false }
        i &+= 4
      } else {
        return false
      }
    }
    return true
  }

  // SAFETY: Callers guarantee `[base, base + count)` points to valid initialized memory.
  @inline(__always)
  static func decodeValidString(_ base: UnsafePointer<UInt8>, count: Int) throws -> String {
    if count == 0 { return "" }
    guard isValid(base, count: count) else {
      throw ProtobufWireError.invalidUTF8
    }
    // SAFETY: `count > 0` and `[base, base + count)` has been validated as UTF-8 within caller-owned memory.
    return String(decoding: UnsafeBufferPointer(start: base, count: count), as: UTF8.self)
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
  private var lastFieldNumber: Int = 0

  public init(_ data: Data, maxDepth: Int = ProtobufReader.defaultMaxDepth) {
    let arr = Array(data)
    buffer = arr
    cursor = 0
    end = arr.count
    remainingDepth = max(0, maxDepth)
  }

  public init(_ bytes: [UInt8], start: Int = 0, end: Int? = nil,
              maxDepth: Int = ProtobufReader.defaultMaxDepth) {
    let clampedStart = min(max(0, start), bytes.count)
    let rawEnd = end ?? bytes.count
    let clampedEnd = min(max(clampedStart, rawEnd), bytes.count)
    buffer = bytes
    cursor = clampedStart
    self.end = clampedEnd
    remainingDepth = max(0, maxDepth)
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
    let fieldNumber = Int(fieldNum64)
    lastFieldNumber = fieldNumber
    return (fieldNumber, wt)
  }

  public mutating func readVarint() throws -> UInt64 {
    guard cursor < end else { throw ProtobufWireError.truncated }
    let first = buffer[cursor]
    if first < 0x80 {
      cursor &+= 1
      return UInt64(first)
    }
    var result = UInt64(first & 0x7F)
    cursor &+= 1
    var shift: UInt64 = 7
    for byteIndex in 1 ..< 10 {
      guard cursor < end else { throw ProtobufWireError.truncated }
      let b = buffer[cursor]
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

  public mutating func readInt32() throws -> Int32 {
    let raw = try readVarint()
    return Int32(truncatingIfNeeded: Int64(bitPattern: raw))
  }

  public mutating func readInt64() throws -> Int64 {
    try Int64(bitPattern: readVarint())
  }

  public mutating func readBool() throws -> Bool {
    try (readVarint()) != 0
  }

  public mutating func readFixed64() throws -> UInt64 {
    guard end - cursor >= 8 else { throw ProtobufWireError.truncated }
    var val: UInt64 = 0
    for i in 0 ..< 8 {
      val |= UInt64(buffer[cursor + i]) << UInt64(i * 8)
    }
    cursor += 8
    return val
  }

  public mutating func readFixed32() throws -> UInt32 {
    guard end - cursor >= 4 else { throw ProtobufWireError.truncated }
    var val: UInt32 = 0
    for i in 0 ..< 4 {
      val |= UInt32(buffer[cursor + i]) << UInt32(i * 8)
    }
    cursor += 4
    return val
  }

  public mutating func readDouble() throws -> Double {
    try Double(bitPattern: readFixed64())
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
    return start ..< (start + len)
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
    if range.isEmpty { return "" }
    // SAFETY: `range` is non-empty and bounds-checked against `cursor ..< end <= buffer.count`,
    // so `[base + range.lowerBound, base + range.upperBound)` lies within `buffer`.
    return try buffer.withUnsafeBufferPointer { buf in
      guard let base = buf.baseAddress else { throw ProtobufWireError.truncated }
      return try FastUTF8.decodeValidString(base + range.lowerBound, count: range.count)
    }
  }

  /// Reads a UTF-8 string into a `RawUTF8Key`, preserving exact NFD/NFC byte sequences.
  public mutating func readRawUTF8Key() throws -> RawUTF8Key {
    try RawUTF8Key(readString())
  }

  /// Creates a bounded sub-reader for an embedded length-delimited submessage, enforcing
  /// `maxDepth`.
  public mutating func readSubmessage() throws -> ProtobufReader {
    guard remainingDepth > 0 else {
      throw ProtobufWireError.recursionLimitExceeded
    }
    let range = try readLengthDelimitedRange()
    return ProtobufReader(
      buffer,
      start: range.lowerBound,
      end: range.upperBound,
      maxDepth: remainingDepth - 1
    )
  }

  /// Reads a repeated `int32` field supporting BOTH packed (`lengthDelimited`) and unpacked
  /// (`varint`) encodings.
  public mutating func readRepeatedInt32(wireType: ProtobufWireType,
                                         into target: inout [Int32]) throws {
    switch wireType {
    case .varint:
      try target.append(readInt32())
    case .lengthDelimited:
      var sub = try readSubmessage()
      while sub.hasMore {
        try target.append(sub.readInt32())
      }
    default:
      throw ProtobufWireError.invalidWireType(wireType.rawValue)
    }
  }

  /// Skips an unknown field cleanly according to its wire type.
  public mutating func skip(wireType: ProtobufWireType, fieldNumber: Int? = nil) throws {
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
      let expectedGroupField = fieldNumber ?? lastFieldNumber
      // Skip legacy protobuf group until matching endGroup with the same field number.
      var sub = ProtobufReader(buffer, start: cursor, end: end, maxDepth: remainingDepth - 1)
      while let (subFieldNumber, wt) = try sub.nextTag() {
        if wt == .endGroup {
          guard expectedGroupField == 0 || subFieldNumber == expectedGroupField else {
            throw ProtobufWireError.invalidTag
          }
          cursor = sub.cursor
          return
        }
        try sub.skip(wireType: wt, fieldNumber: subFieldNumber)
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
