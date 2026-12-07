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
//   C++:     Firestore/core/src/remote/grpc_stream.{h,cc} (via gRPC C core hpack_parser)
//   Android: firebase-firestore/.../remote/FirestoreChannel.java (via OkHttp HPACK)
//   Web:     packages/firestore/src/platform/browser/webchannel_connection.ts
// Swift divergence: zero-dependency RFC 7541 HPACK decoder, Huffman trie, and minimal outbound
// encoder with raw-octet dynamic table accounting and strict RFC 9113 field validation.

import Foundation

/// Error thrown when decoding a malformed or oversized RFC 7541 HPACK header block.
public enum HPACKError: Error, Sendable, Equatable {
  case truncatedInput
  case invalidIndex(Int)
  case invalidHuffmanCode
  case headerListTooLarge(limit: Int)
  case dynamicTableSizeExceedsMax(requested: Int, max: Int)
  case invalidDynamicTableSizeUpdate
  case integerOverflow
}

/// Complete RFC 7541 inbound HPACK decoder (Static Table, Huffman Table, Dynamic Table with
/// FIFO eviction & size updates, and strict `maxHeaderListBytes` enforcement).
public struct HPACKDecoder: Sendable {
  private struct DynamicEntry: Sendable {
    let name: String
    let nameOctetCount: Int
    let value: String
    let valueOctetCount: Int
    let size: Int
  }

  /// Maximum dynamic table size in octets negotiated with the peer.
  public let maxDynamicTableSize: Int
  /// Maximum decoded header list size in octets accepted for a single header block.
  public let maxHeaderListBytes: Int
  private var currentMaxDynamicTableSize: Int
  private var dynamicTable: [DynamicEntry] = []
  private var dynamicTableBytes: Int = 0

  /// Creates an HPACK decoder with the given dynamic table and decoded header list caps.
  public init(maxDynamicTableSize: Int = 4096, maxHeaderListBytes: Int = 1024 * 1024) {
    self.maxDynamicTableSize = max(0, maxDynamicTableSize)
    currentMaxDynamicTableSize = self.maxDynamicTableSize
    self.maxHeaderListBytes = max(0, maxHeaderListBytes)
  }

  /// Decodes a complete HPACK header block fragment, updating dynamic table state in place.
  public mutating func decodeHeaderBlock(_ block: Data) throws -> [(name: String, value: String)] {
    try block.withUnsafeBytes { rawBuffer in
      try decodeHeaderBlock(bytes: rawBuffer)
    }
  }

  // SAFETY: `bytes` is borrowed synchronously from `Data.withUnsafeBytes` for the duration of this
  // call, and every index access is bounds-checked against `bytes.count`.
  private mutating func decodeHeaderBlock(bytes: UnsafeRawBufferPointer) throws -> [(
    name: String,
    value: String
  )] {
    var idx = 0
    var result: [(name: String, value: String)] = []
    var totalHeaderListBytes = 0
    var allowTableSizeUpdate = true

    func recordHeader(name: String,
                      nameOctets: Int,
                      value: String,
                      valueOctets: Int) throws {
      let (kvSum, ov1) = nameOctets.addingReportingOverflow(valueOctets)
      let (entrySize, ov2) = kvSum.addingReportingOverflow(32)
      let (nextTotal, ov3) = totalHeaderListBytes.addingReportingOverflow(entrySize)
      if ov1 || ov2 || ov3 || nextTotal > maxHeaderListBytes {
        throw HPACKError.headerListTooLarge(limit: maxHeaderListBytes)
      }
      totalHeaderListBytes = nextTotal
      result.append((name, value))
    }

    while idx < bytes.count {
      let b = bytes[idx]
      if (b & 0x80) != 0 {
        // 6.1 Indexed Header Field Representation
        allowTableSizeUpdate = false
        let tableIndex = try decodeInt(bytes: bytes, idx: &idx, prefixBits: 7)
        let entry = try lookup(index: tableIndex)
        try recordHeader(
          name: entry.name,
          nameOctets: entry.nameOctets,
          value: entry.value,
          valueOctets: entry.valueOctets
        )
      } else if (b & 0x40) != 0 {
        // 6.2.1 Literal Header Field with Incremental Indexing
        allowTableSizeUpdate = false
        let nameIndex = try decodeInt(bytes: bytes, idx: &idx, prefixBits: 6)
        let nameField = try decodeName(index: nameIndex, bytes: bytes, idx: &idx)
        let valueField = try decodeString(bytes: bytes, idx: &idx)
        try recordHeader(
          name: nameField.text,
          nameOctets: nameField.rawOctets,
          value: valueField.text,
          valueOctets: valueField.rawOctets
        )
        insertDynamic(
          name: nameField.text,
          nameOctets: nameField.rawOctets,
          value: valueField.text,
          valueOctets: valueField.rawOctets
        )
      } else if (b & 0x20) != 0 {
        // 6.3 Dynamic Table Size Update
        guard allowTableSizeUpdate else {
          throw HPACKError.invalidDynamicTableSizeUpdate
        }
        let newSize = try decodeInt(bytes: bytes, idx: &idx, prefixBits: 5)
        guard newSize <= maxDynamicTableSize else {
          throw HPACKError.dynamicTableSizeExceedsMax(requested: newSize, max: maxDynamicTableSize)
        }
        currentMaxDynamicTableSize = newSize
        evictToFit(currentMaxDynamicTableSize)
      } else {
        // 6.2.2 Literal without Indexing (0000xxxx) or 6.2.3 Never Indexed (0001xxxx)
        allowTableSizeUpdate = false
        let nameIndex = try decodeInt(bytes: bytes, idx: &idx, prefixBits: 4)
        let nameField = try decodeName(index: nameIndex, bytes: bytes, idx: &idx)
        let valueField = try decodeString(bytes: bytes, idx: &idx)
        try recordHeader(
          name: nameField.text,
          nameOctets: nameField.rawOctets,
          value: valueField.text,
          valueOctets: valueField.rawOctets
        )
      }
    }
    return result
  }

  // SAFETY: `bytes` is borrowed synchronously from `Data.withUnsafeBytes` and bounds-checked.
  private func decodeName(index: Int,
                          bytes: UnsafeRawBufferPointer,
                          idx: inout Int) throws -> (text: String, rawOctets: Int) {
    if index == 0 {
      return try decodeString(bytes: bytes, idx: &idx)
    }
    let entry = try lookup(index: index)
    return (entry.name, entry.nameOctets)
  }

  private func lookup(index: Int) throws -> (
    name: String,
    nameOctets: Int,
    value: String,
    valueOctets: Int
  ) {
    guard index >= 1 else {
      throw HPACKError.invalidIndex(index)
    }
    if index <= Self.staticTable.count {
      let entry = Self.staticTable[index - 1]
      return (entry.name, entry.name.utf8.count, entry.value, entry.value.utf8.count)
    }
    let dynIdx = index - Self.staticTable.count - 1
    guard dynIdx >= 0 && dynIdx < dynamicTable.count else {
      throw HPACKError.invalidIndex(index)
    }
    let e = dynamicTable[dynIdx]
    return (e.name, e.nameOctetCount, e.value, e.valueOctetCount)
  }

  private mutating func insertDynamic(name: String,
                                      nameOctets: Int,
                                      value: String,
                                      valueOctets: Int) {
    let size = nameOctets + valueOctets + 32
    if size > currentMaxDynamicTableSize {
      dynamicTable.removeAll()
      dynamicTableBytes = 0
      return
    }
    evictToFit(currentMaxDynamicTableSize - size)
    dynamicTable.insert(
      DynamicEntry(
        name: name,
        nameOctetCount: nameOctets,
        value: value,
        valueOctetCount: valueOctets,
        size: size
      ),
      at: 0
    )
    dynamicTableBytes += size
  }

  private mutating func evictToFit(_ limit: Int) {
    while dynamicTableBytes > limit, let last = dynamicTable.popLast() {
      dynamicTableBytes -= last.size
    }
  }

  // SAFETY: `bytes` is borrowed synchronously from `Data.withUnsafeBytes` and every read checks
  // `idx < bytes.count` before dereferencing.
  private func decodeInt(bytes: UnsafeRawBufferPointer,
                         idx: inout Int,
                         prefixBits: Int) throws -> Int {
    guard idx < bytes.count else { throw HPACKError.truncatedInput }
    let mask = (1 << prefixBits) - 1
    var value = Int(bytes[idx]) & mask
    idx += 1
    if value < mask {
      return value
    }
    var shift = 0
    while true {
      guard idx < bytes.count else { throw HPACKError.truncatedInput }
      let b = bytes[idx]
      idx += 1
      if shift >= 28 { throw HPACKError.integerOverflow }
      value += Int(b & 0x7F) << shift
      shift += 7
      if (b & 0x80) == 0 {
        return value
      }
    }
  }

  // SAFETY: `bytes` is borrowed synchronously from `Data.withUnsafeBytes` and sliced only after
  // verifying `length >= 0` and `length <= bytes.count - idx`.
  private func decodeString(bytes: UnsafeRawBufferPointer,
                            idx: inout Int) throws -> (text: String, rawOctets: Int) {
    guard idx < bytes.count else { throw HPACKError.truncatedInput }
    let isHuffman = (bytes[idx] & 0x80) != 0
    let length = try decodeInt(bytes: bytes, idx: &idx, prefixBits: 7)
    guard length >= 0, length <= bytes.count - idx else {
      throw HPACKError.truncatedInput
    }
    let slice = bytes[idx ..< (idx + length)]
    idx += length
    if isHuffman {
      let decodedBytes = try HPACKHuffman.decode(slice)
      return (String(decoding: decodedBytes, as: UTF8.self), decodedBytes.count)
    }
    return (String(decoding: slice, as: UTF8.self), slice.count)
  }

  // RFC 7541 Appendix A: Static Table Definition (61 entries)
  static let staticTable: [(name: String, value: String)] = [
    (":authority", ""),
    (":method", "GET"),
    (":method", "POST"),
    (":path", "/"),
    (":path", "/index.html"),
    (":scheme", "http"),
    (":scheme", "https"),
    (":status", "200"),
    (":status", "204"),
    (":status", "206"),
    (":status", "304"),
    (":status", "400"),
    (":status", "404"),
    (":status", "500"),
    ("accept-charset", ""),
    ("accept-encoding", "gzip, deflate"),
    ("accept-language", ""),
    ("accept-ranges", ""),
    ("accept", ""),
    ("access-control-allow-origin", ""),
    ("age", ""),
    ("allow", ""),
    ("authorization", ""),
    ("cache-control", ""),
    ("content-disposition", ""),
    ("content-encoding", ""),
    ("content-language", ""),
    ("content-length", ""),
    ("content-location", ""),
    ("content-range", ""),
    ("content-type", ""),
    ("cookie", ""),
    ("date", ""),
    ("etag", ""),
    ("expect", ""),
    ("expires", ""),
    ("from", ""),
    ("host", ""),
    ("if-match", ""),
    ("if-modified-since", ""),
    ("if-none-match", ""),
    ("if-range", ""),
    ("if-unmodified-since", ""),
    ("last-modified", ""),
    ("link", ""),
    ("location", ""),
    ("max-forwards", ""),
    ("proxy-authenticate", ""),
    ("proxy-authorization", ""),
    ("range", ""),
    ("referer", ""),
    ("refresh", ""),
    ("retry-after", ""),
    ("server", ""),
    ("set-cookie", ""),
    ("strict-transport-security", ""),
    ("transfer-encoding", ""),
    ("user-agent", ""),
    ("vary", ""),
    ("via", ""),
    ("www-authenticate", ""),
  ]
}

/// Minimal outbound HPACK encoder (uses static indices + literal without indexing, zero dynamic
/// table). Validates RFC 9113 field names, values, and pseudo-header ordering before emitting
/// bytes on the wire.
enum HPACKEncoder {
  private static let allowedRequestPseudoHeaders: Set<String> = [
    ":method",
    ":scheme",
    ":path",
    ":authority",
  ]

  static func encode(_ headers: [(name: String, value: String)],
                     dynamicTableSizeUpdate: Int? = nil) throws -> Data {
    var out: [UInt8] = []
    out.reserveCapacity(headers.count * 32 + 8)
    if let tableSize = dynamicTableSizeUpdate {
      appendInt(max(0, tableSize), prefixBits: 5, firstByteMask: 0x20, into: &out)
    }

    var seenRegularHeader = false
    for (name, value) in headers {
      guard HTTP2FrameCodec.isValidHTTP2FieldValue(value, rejectControlChars: true) else {
        throw TransportError.protocolViolation("Invalid outbound HTTP/2 header value for '\(name)'")
      }
      if name.hasPrefix(":") {
        guard !seenRegularHeader, allowedRequestPseudoHeaders.contains(name) else {
          throw TransportError.protocolViolation(
            "Illegal outbound HTTP/2 pseudo-header '\(name)'"
          )
        }
      } else {
        seenRegularHeader = true
        guard HTTP2FrameCodec.isValidHTTP2FieldName(name) else {
          throw TransportError.protocolViolation("Invalid outbound HTTP/2 header name '\(name)'")
        }
      }

      if name == ":method" && value == "POST" {
        out.append(0x83) // static index 3
        continue
      }
      if name == ":scheme" && value == "https" {
        out.append(0x87) // static index 7
        continue
      }
      if name == ":scheme" && value == "http" {
        out.append(0x86) // static index 6
        continue
      }
      // Literal Header Field without Indexing (0x00) or Never Indexed (0x10) for credentials.
      let prefix: UInt8 =
        (name == "authorization" || name == "x-firebase-appcheck") ? 0x10 : 0x00
      out.append(prefix)
      appendString(name, into: &out)
      appendString(value, into: &out)
    }
    return Data(out)
  }

  private static func appendString(_ s: String, into out: inout [UInt8]) {
    let utf8 = s.utf8
    appendInt(utf8.count, prefixBits: 7, firstByteMask: 0x00, into: &out)
    out.append(contentsOf: utf8)
  }

  private static func appendInt(_ value: Int,
                                prefixBits: Int,
                                firstByteMask: UInt8,
                                into out: inout [UInt8]) {
    let maxPrefix = (1 << prefixBits) - 1
    if value < maxPrefix {
      out.append(firstByteMask | UInt8(value))
      return
    }
    out.append(firstByteMask | UInt8(maxPrefix))
    var rem = value - maxPrefix
    while rem >= 128 {
      out.append(UInt8((rem & 0x7F) | 0x80))
      rem >>= 7
    }
    out.append(UInt8(rem))
  }
}

/// Official RFC 7541 Appendix B Huffman decoder (trie-backed, strict EOS/padding validation).
enum HPACKHuffman {
  private struct Node: Sendable {
    var child0: Int = -1
    var child1: Int = -1
    var symbol: Int = -1 // 0..255 or 256 (EOS)
  }

  // RFC 7541 Appendix B: (code, bitLength) for symbols 0..256
  private static let codes: [(UInt32, UInt8)] = [
    (0x1FF8, 13), (0x7FFFD8, 23), (0xFFFFFE2, 28), (0xFFFFFE3, 28),
    (0xFFFFFE4, 28), (0xFFFFFE5, 28), (0xFFFFFE6, 28), (0xFFFFFE7, 28),
    (0xFFFFFE8, 28), (0xFFFFEA, 24), (0x3FFF_FFFC, 30), (0xFFFFFE9, 28),
    (0xFFFFFEA, 28), (0x3FFF_FFFD, 30), (0xFFFFFEB, 28), (0xFFFFFEC, 28),
    (0xFFFFFED, 28), (0xFFFFFEE, 28), (0xFFFFFEF, 28), (0xFFFFFF0, 28),
    (0xFFFFFF1, 28), (0xFFFFFF2, 28), (0x3FFF_FFFE, 30), (0xFFFFFF3, 28),
    (0xFFFFFF4, 28), (0xFFFFFF5, 28), (0xFFFFFF6, 28), (0xFFFFFF7, 28),
    (0xFFFFFF8, 28), (0xFFFFFF9, 28), (0xFFFFFFA, 28), (0xFFFFFFB, 28),
    (0x14, 6), (0x3F8, 10), (0x3F9, 10), (0xFFA, 12),
    (0x1FF9, 13), (0x15, 6), (0xF8, 8), (0x7FA, 11),
    (0x3FA, 10), (0x3FB, 10), (0xF9, 8), (0x7FB, 11),
    (0xFA, 8), (0x16, 6), (0x17, 6), (0x18, 6),
    (0x0, 5), (0x1, 5), (0x2, 5), (0x19, 6),
    (0x1A, 6), (0x1B, 6), (0x1C, 6), (0x1D, 6),
    (0x1E, 6), (0x1F, 6), (0x5C, 7), (0xFB, 8),
    (0x7FFC, 15), (0x20, 6), (0xFFB, 12), (0x3FC, 10),
    (0x1FFA, 13), (0x21, 6), (0x5D, 7), (0x5E, 7),
    (0x5F, 7), (0x60, 7), (0x61, 7), (0x62, 7),
    (0x63, 7), (0x64, 7), (0x65, 7), (0x66, 7),
    (0x67, 7), (0x68, 7), (0x69, 7), (0x6A, 7),
    (0x6B, 7), (0x6C, 7), (0x6D, 7), (0x6E, 7),
    (0x6F, 7), (0x70, 7), (0x71, 7), (0x72, 7),
    (0xFC, 8), (0x73, 7), (0xFD, 8), (0x1FFB, 13),
    (0x7FFF0, 19), (0x1FFC, 13), (0x3FFC, 14), (0x22, 6),
    (0x7FFD, 15), (0x3, 5), (0x23, 6), (0x4, 5),
    (0x24, 6), (0x5, 5), (0x25, 6), (0x26, 6),
    (0x27, 6), (0x6, 5), (0x74, 7), (0x75, 7),
    (0x28, 6), (0x29, 6), (0x2A, 6), (0x7, 5),
    (0x2B, 6), (0x76, 7), (0x2C, 6), (0x8, 5),
    (0x9, 5), (0x2D, 6), (0x77, 7), (0x78, 7),
    (0x79, 7), (0x7A, 7), (0x7B, 7), (0x7FFE, 15),
    (0x7FC, 11), (0x3FFD, 14), (0x1FFD, 13), (0xFFFFFFC, 28),
    (0xFFFE6, 20), (0x3FFFD2, 22), (0xFFFE7, 20), (0xFFFE8, 20),
    (0x3FFFD3, 22), (0x3FFFD4, 22), (0x3FFFD5, 22), (0x7FFFD9, 23),
    (0x3FFFD6, 22), (0x7FFFDA, 23), (0x7FFFDB, 23), (0x7FFFDC, 23),
    (0x7FFFDD, 23), (0x7FFFDE, 23), (0xFFFFEB, 24), (0x7FFFDF, 23),
    (0xFFFFEC, 24), (0xFFFFED, 24), (0x3FFFD7, 22), (0x7FFFE0, 23),
    (0xFFFFEE, 24), (0x7FFFE1, 23), (0x7FFFE2, 23), (0x7FFFE3, 23),
    (0x7FFFE4, 23), (0x1FFFDC, 21), (0x3FFFD8, 22), (0x7FFFE5, 23),
    (0x3FFFD9, 22), (0x7FFFE6, 23), (0x7FFFE7, 23), (0xFFFFEF, 24),
    (0x3FFFDA, 22), (0x1FFFDD, 21), (0xFFFE9, 20), (0x3FFFDB, 22),
    (0x3FFFDC, 22), (0x7FFFE8, 23), (0x7FFFE9, 23), (0x1FFFDE, 21),
    (0x7FFFEA, 23), (0x3FFFDD, 22), (0x3FFFDE, 22), (0xFFFFF0, 24),
    (0x1FFFDF, 21), (0x3FFFDF, 22), (0x7FFFEB, 23), (0x7FFFEC, 23),
    (0x1FFFE0, 21), (0x1FFFE1, 21), (0x3FFFE0, 22), (0x1FFFE2, 21),
    (0x7FFFED, 23), (0x3FFFE1, 22), (0x7FFFEE, 23), (0x7FFFEF, 23),
    (0xFFFEA, 20), (0x3FFFE2, 22), (0x3FFFE3, 22), (0x3FFFE4, 22),
    (0x7FFFF0, 23), (0x3FFFE5, 22), (0x3FFFE6, 22), (0x7FFFF1, 23),
    (0x3FFFFE0, 26), (0x3FFFFE1, 26), (0xFFFEB, 20), (0x7FFF1, 19),
    (0x3FFFE7, 22), (0x7FFFF2, 23), (0x3FFFE8, 22), (0x1FFFFEC, 25),
    (0x3FFFFE2, 26), (0x3FFFFE3, 26), (0x3FFFFE4, 26), (0x7FFFFDE, 27),
    (0x7FFFFDF, 27), (0x3FFFFE5, 26), (0xFFFFF1, 24), (0x1FFFFED, 25),
    (0x7FFF2, 19), (0x1FFFE3, 21), (0x3FFFFE6, 26), (0x7FFFFE0, 27),
    (0x7FFFFE1, 27), (0x3FFFFE7, 26), (0x7FFFFE2, 27), (0xFFFFF2, 24),
    (0x1FFFE4, 21), (0x1FFFE5, 21), (0x3FFFFE8, 26), (0x3FFFFE9, 26),
    (0xFFFFFFD, 28), (0x7FFFFE3, 27), (0x7FFFFE4, 27), (0x7FFFFE5, 27),
    (0xFFFEC, 20), (0xFFFFF3, 24), (0xFFFED, 20), (0x1FFFE6, 21),
    (0x3FFFE9, 22), (0x1FFFE7, 21), (0x1FFFE8, 21), (0x7FFFF3, 23),
    (0x3FFFEA, 22), (0x3FFFEB, 22), (0x1FFFFEE, 25), (0x1FFFFEF, 25),
    (0xFFFFF4, 24), (0xFFFFF5, 24), (0x3FFFFEA, 26), (0x7FFFF4, 23),
    (0x3FFFFEB, 26), (0x7FFFFE6, 27), (0x3FFFFEC, 26), (0x3FFFFED, 26),
    (0x7FFFFE7, 27), (0x7FFFFE8, 27), (0x7FFFFE9, 27), (0x7FFFFEA, 27),
    (0x7FFFFEB, 27), (0xFFFFFFE, 28), (0x7FFFFEC, 27), (0x7FFFFED, 27),
    (0x7FFFFEE, 27), (0x7FFFFEF, 27), (0x7FFFFF0, 27), (0x3FFFFEE, 26),
    (0x3FFF_FFFF, 30), // 256 = EOS
  ]

  private static let trie: [Node] = {
    var nodes = [Node()]
    nodes.reserveCapacity(520)
    for (sym, entry) in codes.enumerated() {
      let (code, bitLen) = entry
      var cur = 0
      for shift in stride(from: Int(bitLen) - 1, through: 0, by: -1) {
        let bit = (code >> UInt32(shift)) & 1
        if bit == 0 {
          if nodes[cur].child0 == -1 {
            nodes[cur].child0 = nodes.count
            nodes.append(Node())
          }
          cur = nodes[cur].child0
        } else {
          if nodes[cur].child1 == -1 {
            nodes[cur].child1 = nodes.count
            nodes.append(Node())
          }
          cur = nodes[cur].child1
        }
      }
      nodes[cur].symbol = sym
    }
    return nodes
  }()

  static func decode<C: Collection>(_ input: C) throws -> [UInt8] where C.Element == UInt8 {
    var out: [UInt8] = []
    out.reserveCapacity(input.count * 2)
    var cur = 0
    var bitsInCurrent = 0
    var allOnesSinceRoot = true

    for byte in input {
      for shift in stride(from: 7, through: 0, by: -1) {
        let bit = (byte >> shift) & 1
        if bit == 0 { allOnesSinceRoot = false }
        let next = (bit == 0) ? trie[cur].child0 : trie[cur].child1
        guard next != -1 else {
          throw HPACKError.invalidHuffmanCode
        }
        cur = next
        bitsInCurrent += 1
        let sym = trie[cur].symbol
        if sym != -1 {
          if sym == 256 {
            // RFC 7541 Section 5.2: EOS symbol in encoded string is a decoding error.
            throw HPACKError.invalidHuffmanCode
          }
          out.append(UInt8(sym))
          cur = 0
          bitsInCurrent = 0
          allOnesSinceRoot = true
        }
      }
    }

    // Trailing padding must be < 8 bits and strictly all-1s (MSB prefix of EOS).
    if bitsInCurrent > 0 {
      if bitsInCurrent >= 8 || !allOnesSinceRoot {
        throw HPACKError.invalidHuffmanCode
      }
    }
    return out
  }
}
