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
//   Android: firebase-firestore/.../local/EncodedPath.java

import Foundation

/// Firestore SQLite EncodedPath helper matching Android `EncodedPath.java:78-208`.
/// Escapes `0x01` -> `0x01 0x11`, `0x00` -> `0x01 0x10`, separates segments with `0x01 0x01`,
/// and always terminates with `0x01 0x01` (including for `ResourcePath([])`).
public enum EncodedPath {
  private static let escapeByte: UInt8 = 0x01
  private static let encodedNullByte: UInt8 = 0x10
  private static let encodedEscapeByte: UInt8 = 0x11
  private static let encodedSeparatorByte: UInt8 = 0x01

  /// Encodes `path` into the order-preserving Firestore SQLite `EncodedPath` representation.
  public static func encode(_ path: ResourcePath) -> String {
    if path.segments.isEmpty {
      return "\u{01}\u{01}"
    }
    var bytes: [UInt8] = []
    var totalLen = 0
    for segment in path.segments {
      totalLen += segment.utf8.count + 2
    }
    bytes.reserveCapacity(totalLen)
    for segment in path.segments {
      for b in segment.utf8 {
        if b == escapeByte {
          bytes.append(escapeByte)
          bytes.append(encodedEscapeByte)
        } else if b == 0x00 {
          bytes.append(escapeByte)
          bytes.append(encodedNullByte)
        } else {
          bytes.append(b)
        }
      }
      bytes.append(escapeByte)
      bytes.append(encodedSeparatorByte)
    }
    return String(decoding: bytes, as: UTF8.self)
  }

  /// Decodes an `EncodedPath` string back into a `ResourcePath`, throwing
  /// `SQLiteError.invalidEncodedPath` if escape sequences or trailing separators are malformed.
  public static func decode(_ encoded: String) throws -> ResourcePath {
    if let result = try encoded.utf8.withContiguousStorageIfAvailable({ buf in
      try decodeUTF8(buf)
    }) {
      return result
    }
    let arr = Array(encoded.utf8)
    return try arr.withUnsafeBufferPointer { try decodeUTF8($0) }
  }

  // SAFETY: `buf` is a caller-borrowed UTF-8 byte span valid for this synchronous call.
  static func decodeUTF8(_ buf: UnsafeBufferPointer<UInt8>) throws -> ResourcePath {
    let count = buf.count
    guard count >= 2,
          buf[count - 2] == escapeByte,
          buf[count - 1] == encodedSeparatorByte
    else {
      throw SQLiteError.invalidEncodedPath("Missing trailing separator")
    }
    if count == 2 {
      return ResourcePath([])
    }
    var segments: [String] = []
    segments.reserveCapacity(4)
    var segStart = 0
    var scratch: [UInt8] = []
    var hasEscape = false
    var i = 0
    while i < count {
      let b = buf[i]
      if b == escapeByte {
        guard i + 1 < count else {
          throw SQLiteError.invalidEncodedPath("Truncated escape sequence")
        }
        let next = buf[i + 1]
        if next == encodedSeparatorByte {
          if hasEscape {
            if i > segStart {
              // SAFETY: `segStart..<i` is bounded inside `buf` (`0 <= segStart < i < count`).
              scratch.append(contentsOf: UnsafeBufferPointer(rebasing: buf[segStart ..< i]))
            }
            segments.append(String(decoding: scratch, as: UTF8.self))
            scratch.removeAll(keepingCapacity: true)
            hasEscape = false
          } else {
            // SAFETY: `segStart..<i` is bounded inside `buf` (`0 <= segStart <= i < count`).
            let slice = UnsafeBufferPointer(rebasing: buf[segStart ..< i])
            segments.append(String(decoding: slice, as: UTF8.self))
          }
          i &+= 2
          segStart = i
        } else if next == encodedEscapeByte || next == encodedNullByte {
          if !hasEscape {
            hasEscape = true
            scratch.removeAll(keepingCapacity: true)
          }
          if i > segStart {
            // SAFETY: `segStart..<i` is bounded inside `buf` (`0 <= segStart < i < count`).
            scratch.append(contentsOf: UnsafeBufferPointer(rebasing: buf[segStart ..< i]))
          }
          scratch.append(next == encodedEscapeByte ? escapeByte : 0x00)
          i &+= 2
          segStart = i
        } else {
          throw SQLiteError.invalidEncodedPath("Unknown escape code: \(next)")
        }
      } else {
        i &+= 1
      }
    }
    return ResourcePath(segments)
  }

  /// Fast path for `getDocumentsInCollection`: decodes only the final document ID segment when
  /// the encoded path begins with the known encoded collection prefix.
  // SAFETY: `buf` is a caller-borrowed UTF-8 byte span valid for this synchronous call.
  static func decodeDocumentKey(_ buf: UnsafeBufferPointer<UInt8>,
                                knownCollectionPrefixUTF8 prefixLen: Int,
                                parentSegments: [String]) throws -> DocumentKey {
    let count = buf.count
    if count >= prefixLen + 2,
       buf[count - 2] == escapeByte,
       buf[count - 1] == encodedSeparatorByte {
      let tailStart = prefixLen
      let tailEnd = count - 2
      var needsUnescape = false
      var i = tailStart
      while i < tailEnd {
        if buf[i] == escapeByte {
          needsUnescape = true
          break
        }
        i &+= 1
      }
      if !needsUnescape {
        // SAFETY: `tailStart..<tailEnd` is within `0..<count` because `count >= prefixLen + 2`.
        let tailSlice = UnsafeBufferPointer(rebasing: buf[tailStart ..< tailEnd])
        let docID = String(decoding: tailSlice, as: UTF8.self)
        var segs = parentSegments
        segs.append(docID)
        return DocumentKey(path: ResourcePath(segs))
      }
    }
    return try DocumentKey(path: decodeUTF8(buf))
  }

  /// Computes the exclusive upper bound for prefix range queries on non-empty encoded paths.
  public static func prefixSuccessor(_ encoded: String) throws -> String {
    var bytes = Array(encoded.utf8)
    guard bytes.count >= 2,
          bytes[bytes.count - 2] == escapeByte,
          bytes[bytes.count - 1] == encodedSeparatorByte
    else {
      throw SQLiteError.invalidEncodedPath("EncodedPath must end with separator 0x01 0x01")
    }
    guard bytes.count > 2 else {
      throw SQLiteError.invalidEncodedPath("Cannot compute prefixSuccessor of empty root path")
    }
    bytes[bytes.count - 1] = 0x02
    return String(decoding: bytes, as: UTF8.self)
  }
}
