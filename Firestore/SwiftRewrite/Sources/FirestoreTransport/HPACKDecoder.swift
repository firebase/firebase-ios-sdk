import Foundation

public enum HPACKError: Error, Sendable, Equatable {
  case unimplemented(String)
  case truncatedInput
  case invalidIndex(Int)
  case invalidHuffmanCode
  case headerListTooLarge(limit: Int)
  case dynamicTableSizeExceedsMax(requested: Int, max: Int)
  case integerOverflow
}

/// Complete RFC 7541 inbound HPACK decoder (Static Table, Huffman Table, Dynamic Table with
/// FIFO eviction & size updates, and strict `maxHeaderListBytes` enforcement).
public struct HPACKDecoder: Sendable {
  public let maxDynamicTableSize: Int
  public let maxHeaderListBytes: Int
  private var currentMaxDynamicTableSize: Int
  private var dynamicTable: [(name: String, value: String, size: Int)] = []
  private var dynamicTableBytes: Int = 0

  public init(maxDynamicTableSize: Int = 4096, maxHeaderListBytes: Int = 1024 * 1024) {
    self.maxDynamicTableSize = maxDynamicTableSize
    self.currentMaxDynamicTableSize = maxDynamicTableSize
    self.maxHeaderListBytes = maxHeaderListBytes
  }

  public mutating func decodeHeaderBlock(_ block: Data) throws -> [(name: String, value: String)] {
    let bytes = Array(block)
    var idx = 0
    var result: [(name: String, value: String)] = []
    var totalHeaderListBytes = 0
    var allowTableSizeUpdate = true

    func recordHeader(name: String, value: String) throws {
      let entrySize = name.utf8.count + value.utf8.count + 32
      totalHeaderListBytes += entrySize
      if totalHeaderListBytes > maxHeaderListBytes {
        throw HPACKError.headerListTooLarge(limit: maxHeaderListBytes)
      }
      result.append((name, value))
    }

    while idx < bytes.count {
      let b = bytes[idx]
      if (b & 0x80) != 0 {
        // 6.1 Indexed Header Field Representation
        allowTableSizeUpdate = false
        let tableIndex = try decodeInt(bytes: bytes, idx: &idx, prefixBits: 7)
        let entry = try lookup(index: tableIndex)
        try recordHeader(name: entry.name, value: entry.value)
      } else if (b & 0x40) != 0 {
        // 6.2.1 Literal Header Field with Incremental Indexing
        allowTableSizeUpdate = false
        let nameIndex = try decodeInt(bytes: bytes, idx: &idx, prefixBits: 6)
        let name = (nameIndex == 0) ? try decodeString(bytes: bytes, idx: &idx) : try lookup(index: nameIndex).name
        let value = try decodeString(bytes: bytes, idx: &idx)
        try recordHeader(name: name, value: value)
        insertDynamic(name: name, value: value)
      } else if (b & 0x20) != 0 {
        // 6.3 Dynamic Table Size Update
        guard allowTableSizeUpdate else {
          throw HPACKError.dynamicTableSizeExceedsMax(requested: -1, max: maxDynamicTableSize)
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
        let name = (nameIndex == 0) ? try decodeString(bytes: bytes, idx: &idx) : try lookup(index: nameIndex).name
        let value = try decodeString(bytes: bytes, idx: &idx)
        try recordHeader(name: name, value: value)
      }
    }
    return result
  }

  private func lookup(index: Int) throws -> (name: String, value: String) {
    guard index >= 1 else {
      throw HPACKError.invalidIndex(index)
    }
    if index <= Self.staticTable.count {
      return Self.staticTable[index - 1]
    }
    let dynIdx = index - Self.staticTable.count - 1
    guard dynIdx >= 0 && dynIdx < dynamicTable.count else {
      throw HPACKError.invalidIndex(index)
    }
    let e = dynamicTable[dynIdx]
    return (e.name, e.value)
  }

  private mutating func insertDynamic(name: String, value: String) {
    let size = name.utf8.count + value.utf8.count + 32
    if size > currentMaxDynamicTableSize {
      dynamicTable.removeAll()
      dynamicTableBytes = 0
      return
    }
    evictToFit(currentMaxDynamicTableSize - size)
    dynamicTable.insert((name, value, size), at: 0)
    dynamicTableBytes += size
  }

  private mutating func evictToFit(_ limit: Int) {
    while dynamicTableBytes > limit, let last = dynamicTable.popLast() {
      dynamicTableBytes -= last.size
    }
  }

  private func decodeInt(bytes: [UInt8], idx: inout Int, prefixBits: Int) throws -> Int {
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

  private func decodeString(bytes: [UInt8], idx: inout Int) throws -> String {
    guard idx < bytes.count else { throw HPACKError.truncatedInput }
    let isHuffman = (bytes[idx] & 0x80) != 0
    let length = try decodeInt(bytes: bytes, idx: &idx, prefixBits: 7)
    guard length >= 0, idx + length <= bytes.count else {
      throw HPACKError.truncatedInput
    }
    let slice = bytes[idx..<(idx + length)]
    idx += length
    if isHuffman {
      let decodedBytes = try HPACKHuffman.decode(slice)
      return String(decoding: decodedBytes, as: UTF8.self)
    }
    return String(decoding: slice, as: UTF8.self)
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

/// Minimal outbound HPACK encoder (uses static indices + literal without indexing, zero dynamic table).
enum HPACKEncoder {
  static func encode(_ headers: [(name: String, value: String)]) -> Data {
    var out: [UInt8] = []
    out.reserveCapacity(headers.count * 32)
    for (name, value) in headers {
      let lowerName = name.lowercased()
      if lowerName == ":method" && value == "POST" {
        out.append(0x83)  // static index 3
        continue
      }
      if lowerName == ":scheme" && value == "https" {
        out.append(0x87)  // static index 7
        continue
      }
      if lowerName == ":scheme" && value == "http" {
        out.append(0x86)  // static index 6
        continue
      }
      // Literal Header Field without Indexing - New Name (0x00)
      // (Never indexes authorization tokens either -> use 0x10 never-indexed for sensitive headers)
      let prefix: UInt8 = (lowerName == "authorization" || lowerName == "x-firebase-appcheck") ? 0x10 : 0x00
      out.append(prefix)
      appendString(lowerName, into: &out)
      appendString(value, into: &out)
    }
    return Data(out)
  }

  private static func appendString(_ s: String, into out: inout [UInt8]) {
    let bytes = Array(s.utf8)
    appendInt(bytes.count, prefixBits: 7, firstByteMask: 0x00, into: &out)
    out.append(contentsOf: bytes)
  }

  private static func appendInt(_ value: Int, prefixBits: Int, firstByteMask: UInt8, into out: inout [UInt8]) {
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
    var symbol: Int = -1  // 0..255 or 256 (EOS)
  }

  // RFC 7541 Appendix B: (code, bitLength) for symbols 0..256
  private static let codes: [(UInt32, UInt8)] = [
    (0x1ff8, 13), (0x7fffd8, 23), (0xfffffe2, 28), (0xfffffe3, 28), (0xfffffe4, 28), (0xfffffe5, 28), (0xfffffe6, 28), (0xfffffe7, 28),
    (0xfffffe8, 28), (0xffffea, 24), (0x3ffffffc, 30), (0xfffffe9, 28), (0xfffffea, 28), (0x3ffffffd, 30), (0xfffffeb, 28), (0xfffffec, 28),
    (0xfffffed, 28), (0xfffffee, 28), (0xfffffef, 28), (0xffffff0, 28), (0xffffff1, 28), (0xffffff2, 28), (0x3ffffffe, 30), (0xffffff3, 28),
    (0xffffff4, 28), (0xffffff5, 28), (0xffffff6, 28), (0xffffff7, 28), (0xffffff8, 28), (0xffffff9, 28), (0xffffffa, 28), (0xffffffb, 28),
    (0x14, 6), (0x3f8, 10), (0x3f9, 10), (0xffa, 12), (0x1ff9, 13), (0x15, 6), (0xf8, 8), (0x7fa, 11),
    (0x3fa, 10), (0x3fb, 10), (0xf9, 8), (0x7fb, 11), (0xfa, 8), (0x16, 6), (0x17, 6), (0x18, 6),
    (0x0, 5), (0x1, 5), (0x2, 5), (0x19, 6), (0x1a, 6), (0x1b, 6), (0x1c, 6), (0x1d, 6),
    (0x1e, 6), (0x1f, 6), (0x5c, 7), (0xfb, 8), (0x7ffc, 15), (0x20, 6), (0xffb, 12), (0x3fc, 10),
    (0x1ffa, 13), (0x21, 6), (0x5d, 7), (0x5e, 7), (0x5f, 7), (0x60, 7), (0x61, 7), (0x62, 7),
    (0x63, 7), (0x64, 7), (0x65, 7), (0x66, 7), (0x67, 7), (0x68, 7), (0x69, 7), (0x6a, 7),
    (0x6b, 7), (0x6c, 7), (0x6d, 7), (0x6e, 7), (0x6f, 7), (0x70, 7), (0x71, 7), (0x72, 7),
    (0xfc, 8), (0x73, 7), (0xfd, 8), (0x1ffb, 13), (0x7fff0, 19), (0x1ffc, 13), (0x3ffc, 14), (0x22, 6),
    (0x7ffd, 15), (0x3, 5), (0x23, 6), (0x4, 5), (0x24, 6), (0x5, 5), (0x25, 6), (0x26, 6),
    (0x27, 6), (0x6, 5), (0x74, 7), (0x75, 7), (0x28, 6), (0x29, 6), (0x2a, 6), (0x7, 5),
    (0x2b, 6), (0x76, 7), (0x2c, 6), (0x8, 5), (0x9, 5), (0x2d, 6), (0x77, 7), (0x78, 7),
    (0x79, 7), (0x7a, 7), (0x7b, 7), (0x7ffe, 15), (0x7fc, 11), (0x3ffd, 14), (0x1ffd, 13), (0xffffffc, 28),
    (0xfffe6, 20), (0x3fffd2, 22), (0xfffe7, 20), (0xfffe8, 20), (0x3fffd3, 22), (0x3fffd4, 22), (0x3fffd5, 22), (0x7fffd9, 23),
    (0x3fffd6, 22), (0x7fffda, 23), (0x7fffdb, 23), (0x7fffdc, 23), (0x7fffdd, 23), (0x7fffde, 23), (0xffffeb, 24), (0x7fffdf, 23),
    (0xffffec, 24), (0xffffed, 24), (0x3fffd7, 22), (0x7fffe0, 23), (0xffffee, 24), (0x7fffe1, 23), (0x7fffe2, 23), (0x7fffe3, 23),
    (0x7fffe4, 23), (0x1fffdc, 21), (0x3fffd8, 22), (0x7fffe5, 23), (0x3fffd9, 22), (0x7fffe6, 23), (0x7fffe7, 23), (0xffffef, 24),
    (0x3fffda, 22), (0x1fffdd, 21), (0xfffe9, 20), (0x3fffdb, 22), (0x3fffdc, 22), (0x7fffe8, 23), (0x7fffe9, 23), (0x1fffde, 21),
    (0x7fffea, 23), (0x3fffdd, 22), (0x3fffde, 22), (0xfffff0, 24), (0x1fffdf, 21), (0x3fffdf, 22), (0x7fffeb, 23), (0x7fffec, 23),
    (0x1fffe0, 21), (0x1fffe1, 21), (0x3fffe0, 22), (0x1fffe2, 21), (0x7fffed, 23), (0x3fffe1, 22), (0x7fffee, 23), (0x7fffef, 23),
    (0xfffea, 20), (0x3fffe2, 22), (0x3fffe3, 22), (0x3fffe4, 22), (0x7ffff0, 23), (0x3fffe5, 22), (0x3fffe6, 22), (0x7ffff1, 23),
    (0x3ffffe0, 26), (0x3ffffe1, 26), (0xfffeb, 20), (0x7fff1, 19), (0x3fffe7, 22), (0x7ffff2, 23), (0x3fffe8, 22), (0x1ffffec, 25),
    (0x3ffffe2, 26), (0x3ffffe3, 26), (0x3ffffe4, 26), (0x7ffffde, 27), (0x7ffffdf, 27), (0x3ffffe5, 26), (0xfffff1, 24), (0x1ffffed, 25),
    (0x7fff2, 19), (0x1fffe3, 21), (0x3ffffe6, 26), (0x7ffffe0, 27), (0x7ffffe1, 27), (0x3ffffe7, 26), (0x7ffffe2, 27), (0xfffff2, 24),
    (0x1fffe4, 21), (0x1fffe5, 21), (0x3ffffe8, 26), (0x3ffffe9, 26), (0xffffffd, 28), (0x7ffffe3, 27), (0x7ffffe4, 27), (0x7ffffe5, 27),
    (0xfffec, 20), (0xfffff3, 24), (0xfffed, 20), (0x1fffe6, 21), (0x3fffe9, 22), (0x1fffe7, 21), (0x1fffe8, 21), (0x7ffff3, 23),
    (0x3fffea, 22), (0x3fffeb, 22), (0x1ffffee, 25), (0x1ffffef, 25), (0xfffff4, 24), (0xfffff5, 24), (0x3ffffea, 26), (0x7ffff4, 23),
    (0x3ffffeb, 26), (0x7ffffe6, 27), (0x3ffffec, 26), (0x3ffffed, 26), (0x7ffffe7, 27), (0x7ffffe8, 27), (0x7ffffe9, 27), (0x7ffffea, 27),
    (0x7ffffeb, 27), (0xffffffe, 28), (0x7ffffec, 27), (0x7ffffed, 27), (0x7ffffee, 27), (0x7ffffef, 27), (0x7fffff0, 27), (0x3ffffee, 26),
    (0x3fffffff, 30),  // 256 = EOS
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

  static func decode(_ input: ArraySlice<UInt8>) throws -> [UInt8] {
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
