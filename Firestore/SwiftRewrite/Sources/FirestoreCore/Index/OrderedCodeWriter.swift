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
//   C++:     Firestore/core/src/util/ordered_code.{h,cc}
//   Android: firebase-firestore/.../index/OrderedCodeWriter.java
//   Web:     packages/firestore/src/index/ordered_code_writer.ts

import Foundation

/// Variable-length order-preserving byte encoder mirroring Android `OrderedCodeWriter` and
/// C++ `OrderedCode`. Supports both ascending and descending (bit-complemented) encodings.
final class OrderedCodeWriter {
  static let escape1: UInt8 = 0x00
  static let nullByte: UInt8 = 0xFF // Combined with escape1
  static let separator: UInt8 = 0x01 // Combined with escape1

  static let escape2: UInt8 = 0xFF
  static let infinity: UInt8 = 0xFF // Combined with escape2
  static let ffByte: UInt8 = 0x00 // Combined with escape2

  private static let doubleSignMask: UInt64 = 0x8000_0000_0000_0000
  private static let doubleAllBits: UInt64 = 0xFFFF_FFFF_FFFF_FFFF

  /// Maps encoding length (0..10) to header bits in the first two bytes for
  /// `writeSignedLongAscending`.
  private static let lengthToHeaderBits: [(UInt8, UInt8)] = [
    (0x00, 0x00),
    (0x80, 0x00),
    (0xC0, 0x00),
    (0xE0, 0x00),
    (0xF0, 0x00),
    (0xF8, 0x00),
    (0xFC, 0x00),
    (0xFE, 0x00),
    (0xFF, 0x00),
    (0xFF, 0x80),
    (0xFF, 0xC0),
  ]

  private var buffer: [UInt8]

  init(capacity: Int = 128) {
    buffer = []
    buffer.reserveCapacity(capacity)
  }

  func reset() {
    buffer.removeAll(keepingCapacity: true)
  }

  func seed(_ encodedBytes: [UInt8]) {
    buffer.append(contentsOf: encodedBytes)
  }

  func encodedBytes() -> [UInt8] {
    buffer
  }

  func encodedData() -> Data {
    Data(buffer)
  }

  // MARK: - Bytes & UTF-8

  func writeBytesAscending(_ bytes: some Sequence<UInt8>) {
    for b in bytes {
      writeByteAscending(b)
    }
    writeSeparatorAscending()
  }

  func writeBytesDescending(_ bytes: some Sequence<UInt8>) {
    for b in bytes {
      writeByteDescending(b)
    }
    writeSeparatorDescending()
  }

  func writeUTF8Ascending(_ value: String) {
    writeBytesAscending(value.utf8)
  }

  func writeUTF8Descending(_ value: String) {
    writeBytesDescending(value.utf8)
  }

  // MARK: - Unsigned & Signed 64-bit Integers

  func writeUnsignedLongAscending(_ value: UInt64) {
    let len = Self.unsignedNumLength(value)
    buffer.append(UInt8(len))
    if len > 0 {
      var v = value
      let start = buffer.count
      buffer.append(contentsOf: repeatElement(UInt8(0), count: len))
      for i in stride(from: start + len - 1, through: start, by: -1) {
        buffer[i] = UInt8(v & 0xFF)
        v >>= 8
      }
    }
  }

  func writeUnsignedLongDescending(_ value: UInt64) {
    let len = Self.unsignedNumLength(value)
    buffer.append(~UInt8(len))
    if len > 0 {
      var v = value
      let start = buffer.count
      buffer.append(contentsOf: repeatElement(UInt8(0), count: len))
      for i in stride(from: start + len - 1, through: start, by: -1) {
        buffer[i] = ~UInt8(v & 0xFF)
        v >>= 8
      }
    }
  }

  func writeSignedLongAscending(_ value: Int64) {
    let val = value < 0 ? ~value : value
    if val < 64 {
      buffer.append(Self.lengthToHeaderBits[1].0 ^ UInt8(truncatingIfNeeded: value))
      return
    }
    let len = Self.signedNumLength(val)
    let signByte: UInt8 = value < 0 ? 0xFF : 0x00
    let base = buffer.count
    buffer.append(contentsOf: repeatElement(UInt8(0), count: len))
    var startIndex = base
    if len == 10 {
      startIndex += 2
      buffer[base] = signByte
      buffer[base + 1] = signByte
    } else if len == 9 {
      startIndex += 1
      buffer[base] = signByte
    }
    var x = value
    for i in stride(from: base + len - 1, through: startIndex, by: -1) {
      buffer[i] = UInt8(truncatingIfNeeded: x)
      x >>= 8
    }
    buffer[base] ^= Self.lengthToHeaderBits[len].0
    buffer[base + 1] ^= Self.lengthToHeaderBits[len].1
  }

  func writeSignedLongDescending(_ value: Int64) {
    writeSignedLongAscending(~value)
  }

  // MARK: - Doubles & Infinity

  func writeDoubleAscending(_ value: Double) {
    let normalized = value.isNaN ? Double.nan : value
    let raw = normalized.bitPattern
    let sortable = (raw & Self.doubleSignMask) != 0
      ? (raw ^ Self.doubleAllBits)
      : (raw ^ Self.doubleSignMask)
    writeUnsignedLongAscending(sortable)
  }

  func writeDoubleDescending(_ value: Double) {
    let normalized = value.isNaN ? Double.nan : value
    let raw = normalized.bitPattern
    let sortable = (raw & Self.doubleSignMask) != 0
      ? (raw ^ Self.doubleAllBits)
      : (raw ^ Self.doubleSignMask)
    writeUnsignedLongDescending(sortable)
  }

  func writeInfinityAscending() {
    buffer.append(Self.escape2)
    buffer.append(Self.infinity)
  }

  func writeInfinityDescending() {
    buffer.append(~Self.escape2)
    buffer.append(~Self.infinity)
  }

  // MARK: - Helpers

  private func writeByteAscending(_ b: UInt8) {
    if b == Self.escape1 {
      buffer.append(Self.escape1)
      buffer.append(Self.nullByte)
    } else if b == Self.escape2 {
      buffer.append(Self.escape2)
      buffer.append(Self.ffByte)
    } else {
      buffer.append(b)
    }
  }

  private func writeByteDescending(_ b: UInt8) {
    if b == Self.escape1 {
      buffer.append(~Self.escape1)
      buffer.append(~Self.nullByte)
    } else if b == Self.escape2 {
      buffer.append(~Self.escape2)
      buffer.append(~Self.ffByte)
    } else {
      buffer.append(~b)
    }
  }

  private func writeSeparatorAscending() {
    buffer.append(Self.escape1)
    buffer.append(Self.separator)
  }

  private func writeSeparatorDescending() {
    buffer.append(~Self.escape1)
    buffer.append(~Self.separator)
  }

  private static func signedNumLength(_ n: Int64) -> Int {
    let magnitude = n < 0 ? ~n : n
    let numBits = (64 - magnitude.leadingZeroBitCount) + 1
    return (numBits + 6) / 7
  }

  private static func unsignedNumLength(_ value: UInt64) -> Int {
    let numBits = 64 - value.leadingZeroBitCount
    return (numBits + 7) / 8
  }
}
