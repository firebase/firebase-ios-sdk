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

  // SAFETY: Borrowed non-owning base pointer valid for `[0, end)` for the lifetime of this reader.
  private let base: UnsafePointer<UInt8>?
  private var cursor: Int
  private let end: Int
  private let remainingDepth: Int
  private var lastFieldNumber: Int = 0

  // SAFETY: Caller guarantees `buffer` outlives this reader; all reads remain within `[0, buffer.count)`.
  public init(_ buffer: UnsafeBufferPointer<UInt8>,
              maxDepth: Int = UnsafeProtobufReader.defaultMaxDepth) {
    base = buffer.baseAddress
    cursor = 0
    end = buffer.count
    remainingDepth = max(0, maxDepth)
  }

  // SAFETY: Internal initializer preserving validated `[start, end)` bounds for submessages and `ProtobufReader` delegation.
  init(base: UnsafePointer<UInt8>?,
       start: Int,
       end: Int,
       maxDepth: Int,
       lastFieldNumber: Int = 0) {
    self.base = base
    cursor = start
    self.end = end
    remainingDepth = max(0, maxDepth)
    self.lastFieldNumber = lastFieldNumber
  }

  var currentCursor: Int { cursor }
  var currentLastFieldNumber: Int { lastFieldNumber }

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
    let fieldNumber = Int(fieldNum64)
    lastFieldNumber = fieldNumber
    return (fieldNumber, wt)
  }

  @inline(__always)
  public mutating func readVarint() throws -> UInt64 {
    guard cursor < end, let base else { throw ProtobufWireError.truncated }
    let first = base[cursor]
    if first < 0x80 {
      cursor &+= 1
      return UInt64(first)
    }
    var result = UInt64(first & 0x7F)
    cursor &+= 1
    var shift: UInt64 = 7
    for byteIndex in 1 ..< 10 {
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
    try Int64(bitPattern: readVarint())
  }

  @inline(__always)
  public mutating func readBool() throws -> Bool {
    try (readVarint()) != 0
  }

  @inline(__always)
  public mutating func readFixed64() throws -> UInt64 {
    guard end - cursor >= 8, let base else { throw ProtobufWireError.truncated }
    // SAFETY: `end - cursor >= 8` guarantees 8 readable bytes at `base + cursor`; `loadUnaligned` handles arbitrary alignment.
    let raw = UnsafeRawPointer(base + cursor).loadUnaligned(as: UInt64.self)
    cursor &+= 8
    return UInt64(littleEndian: raw)
  }

  @inline(__always)
  public mutating func readFixed32() throws -> UInt32 {
    guard end - cursor >= 4, let base else { throw ProtobufWireError.truncated }
    // SAFETY: `end - cursor >= 4` guarantees 4 readable bytes at `base + cursor`; `loadUnaligned` handles arbitrary alignment.
    let raw = UnsafeRawPointer(base + cursor).loadUnaligned(as: UInt32.self)
    cursor &+= 4
    return UInt32(littleEndian: raw)
  }

  @inline(__always)
  public mutating func readDouble() throws -> Double {
    try Double(bitPattern: readFixed64())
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
    return start ..< (start + len)
  }

  /// Returns a borrowed zero-copy view of a length-delimited field without allocating.
  // SAFETY: Returned slice borrows `[base + range.lowerBound, base + range.upperBound)` validated against `end`.
  @inline(__always)
  public mutating func readLengthDelimitedSlice() throws -> UnsafeBufferPointer<UInt8> {
    let range = try readLengthDelimitedRange()
    // SAFETY: Either returns an empty nil-based slice or borrows the validated range `[range.lowerBound, range.upperBound)` inside `base`.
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
    try RawUTF8Key(readString())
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

  public mutating func skip(wireType: ProtobufWireType, fieldNumber: Int? = nil) throws {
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
      let expectedGroupField = fieldNumber ?? lastFieldNumber
      var sub = UnsafeProtobufReader(
        base: base,
        start: cursor,
        end: end,
        maxDepth: remainingDepth - 1
      )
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

  @inline(__always)
  public func expectWireType(_ actual: ProtobufWireType, _ expected: ProtobufWireType) throws {
    guard actual == expected else {
      throw ProtobufWireError.invalidWireType(actual.rawValue)
    }
  }
}
