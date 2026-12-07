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
//   Swift-native optimization: transparent LZ4 BLOB compression for `remote_documents.contents`
//   using Apple's built-in `Compression` framework (zero external SPM dependencies).
//   Every non-empty protobuf3 payload starts with a tag byte >= 0x08 (fieldNumber >= 1), so
//   a leading `0x01` magic byte is unambiguous with zero schema version bump.

import Compression
import Foundation

/// Transparent LZ4 framing for local SQLite document BLOBs.
///
/// Envelope layout when compressed:
/// - Byte 0: `0x01` magic marker
/// - Bytes 1..4: uncompressed byte length (`UInt32`, little-endian)
/// - Bytes 5..N: raw LZ4 block (`COMPRESSION_LZ4_RAW`)
enum LocalBlobCompression {
  static let lz4MagicByte: UInt8 = 0x01
  static let headerSize = 5
  static let minCompressBytes = 256
  static let maxDecompressedBytes = 32 * 1024 * 1024

  /// Compresses `raw` using `COMPRESSION_LZ4_RAW` when `raw.count > minCompressBytes` (256 bytes)
  /// and the framed output is at least 10% smaller than `raw`; otherwise returns `raw` unchanged.
  static func compressIfBeneficial(_ raw: Data) -> Data {
    let rawCount = raw.count
    guard rawCount > minCompressBytes, rawCount <= maxDecompressedBytes else {
      return raw
    }
    let maxBeneficialTotal = (rawCount * 9) / 10
    guard maxBeneficialTotal > headerSize else { return raw }
    let maxCompressedPayload = maxBeneficialTotal - headerSize

    var out = Data(count: headerSize + maxCompressedPayload)
    let compressedSize: Int = raw.withUnsafeBytes { srcRaw in
      // SAFETY: `rawCount > minCompressBytes` ensures `raw` is non-empty and valid for this call.
      guard let srcPtr = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
      return out.withUnsafeMutableBytes { dstRaw in
        // SAFETY: `out` has `headerSize + maxCompressedPayload` bytes, so `dstBase + headerSize`
        // points to `maxCompressedPayload` writable bytes for `compression_encode_buffer`.
        guard let dstBase = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
        else { return 0 }
        return compression_encode_buffer(
          dstBase + headerSize,
          maxCompressedPayload,
          srcPtr,
          rawCount,
          nil,
          COMPRESSION_LZ4_RAW
        )
      }
    }

    guard compressedSize > 0 && compressedSize <= maxCompressedPayload else {
      return raw
    }

    out.withUnsafeMutableBytes { dstRaw in
      // SAFETY: `out.count >= headerSize` (5 bytes), so byte 0 and bytes `1..<5` are writable.
      guard let dstBase = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
      dstBase[0] = lz4MagicByte
      var leLen = UInt32(rawCount).littleEndian
      memcpy(dstBase + 1, &leLen, 4)
    }
    out.count = headerSize + compressedSize
    return out
  }

  /// Decompresses an `0x01`-prefixed LZ4 BLOB into `scratch` (reusing its capacity).
  /// Returns `true` if `buf` was compressed and decompressed into `scratch`, or `false` if `buf`
  /// is already an uncompressed protobuf payload. Rejects payloads decompressing beyond the
  /// stored header length by providing a 1-byte sentinel in the destination buffer.
  // SAFETY: `buf` is a caller-borrowed byte buffer valid for the duration of this call.
  static func decompressIfNeeded(_ buf: UnsafeBufferPointer<UInt8>,
                                 into scratch: inout [UInt8]) throws -> Bool {
    guard let base = buf.baseAddress, buf.count > 0, base[0] == lz4MagicByte else {
      return false
    }
    guard buf.count >= headerSize + 1 else {
      throw ProtobufWireError.truncated
    }
    // SAFETY: `buf.count >= headerSize + 1` guarantees bytes `1..<5` are readable.
    let rawLen = UnsafeRawPointer(base + 1).loadUnaligned(as: UInt32.self)
    let uncompressedUInt32 = UInt32(littleEndian: rawLen)
    guard uncompressedUInt32 > 0, uncompressedUInt32 <= UInt32(maxDecompressedBytes) else {
      throw ProtobufWireError.invalidLength(Int(clamping: uncompressedUInt32))
    }
    let uncompressedLen = Int(uncompressedUInt32)

    // Allocate one extra sentinel byte so `compression_decode_buffer` returns
    // `uncompressedLen + 1` (instead of truncating silently to `uncompressedLen`) whenever
    // the LZ4 block expands beyond the length claimed in the header.
    let sentinelLen = uncompressedLen + 1
    if scratch.count < sentinelLen {
      scratch.reserveCapacity(sentinelLen)
      scratch.append(contentsOf: repeatElement(UInt8(0), count: sentinelLen - scratch.count))
    } else if scratch.count > sentinelLen {
      scratch.removeLast(scratch.count - sentinelLen)
    }

    let decodedSize: Int = scratch.withUnsafeMutableBufferPointer { dstBuf in
      guard let dstPtr = dstBuf.baseAddress else { return 0 }
      return compression_decode_buffer(
        dstPtr,
        sentinelLen,
        base + headerSize,
        buf.count - headerSize,
        nil,
        COMPRESSION_LZ4_RAW
      )
    }

    guard decodedSize == uncompressedLen else {
      throw ProtobufWireError.truncated
    }
    scratch.removeLast()
    return true
  }

  /// Partially decodes up to `maxBytes` from the leading edge of a `COMPRESSION_LZ4_RAW` block
  /// so metadata readers can inspect leading protobuf fields (1..3) without decompressing large
  /// payloads. Returns `(wasCompressed, isCompletePrefix)` where `isCompletePrefix == false`
  /// signals the caller to fall back to full `decompressIfNeeded`.
  // SAFETY: `buf` is a caller-borrowed byte buffer valid for the duration of this call.
  static func decompressPrefixIfNeeded(_ buf: UnsafeBufferPointer<UInt8>,
                                       maxBytes: Int,
                                       into scratch: inout [UInt8]) throws -> (
    wasCompressed: Bool,
    complete: Bool
  ) {
    guard let base = buf.baseAddress, buf.count > 0, base[0] == lz4MagicByte else {
      return (false, true)
    }
    guard buf.count >= headerSize + 1 else {
      throw ProtobufWireError.truncated
    }
    // SAFETY: `buf.count >= headerSize + 1` guarantees bytes `1..<5` are readable.
    let rawLen = UnsafeRawPointer(base + 1).loadUnaligned(as: UInt32.self)
    let uncompressedUInt32 = UInt32(littleEndian: rawLen)
    guard uncompressedUInt32 > 0, uncompressedUInt32 <= UInt32(maxDecompressedBytes) else {
      throw ProtobufWireError.invalidLength(Int(clamping: uncompressedUInt32))
    }
    let uncompressedLen = Int(uncompressedUInt32)

    let targetLen = min(maxBytes, uncompressedLen)
    scratch.removeAll(keepingCapacity: true)
    scratch.reserveCapacity(targetLen)

    var pos = headerSize
    let end = buf.count
    while pos < end, scratch.count < targetLen {
      let token = base[pos]
      pos += 1

      var litLen = Int(token >> 4)
      if litLen == 15 {
        var terminated = false
        while pos < end {
          let extra = Int(base[pos])
          pos += 1
          let remaining = end - pos
          if litLen > remaining || extra > remaining - litLen {
            return (true, false)
          }
          litLen += extra
          if extra != 255 {
            terminated = true
            break
          }
        }
        guard terminated else {
          return (true, false)
        }
      }
      guard litLen <= end - pos else {
        return (true, false)
      }
      let copyLit = min(litLen, targetLen - scratch.count)
      if copyLit > 0 {
        // SAFETY: `pos + copyLit <= pos + litLen <= end == buf.count`.
        scratch.append(contentsOf: UnsafeBufferPointer(start: base + pos, count: copyLit))
      }
      pos += litLen
      if scratch.count >= targetLen || pos == end {
        break
      }

      guard pos + 2 <= end else {
        return (true, false)
      }
      let offset = Int(base[pos]) | (Int(base[pos + 1]) << 8)
      pos += 2
      guard offset > 0, offset <= scratch.count else {
        return (true, false)
      }

      let needed = targetLen - scratch.count
      var matchLen = Int(token & 0x0F) + 4
      if (token & 0x0F) == 15 {
        var terminated = false
        while pos < end {
          let extra = Int(base[pos])
          pos += 1
          if matchLen < needed {
            matchLen = min(needed, matchLen + extra)
          }
          if extra != 255 {
            terminated = true
            break
          }
        }
        guard terminated else {
          return (true, false)
        }
      }
      let copyMatch = min(matchLen, needed)
      for _ in 0 ..< copyMatch {
        scratch.append(scratch[scratch.count - offset])
      }
    }

    return (true, scratch.count >= targetLen)
  }

  /// Returns the uncompressed byte length of `buf` (reading the 4-byte LE header if LZ4-framed).
  // SAFETY: `buf` is a caller-borrowed byte buffer valid for the duration of this call.
  static func uncompressedByteCount(_ buf: UnsafeBufferPointer<UInt8>) -> Int {
    guard let base = buf.baseAddress, buf.count >= headerSize + 1, base[0] == lz4MagicByte else {
      return buf.count
    }
    // SAFETY: `buf.count >= headerSize + 1` guarantees bytes `1..<5` are readable.
    let rawLen = UnsafeRawPointer(base + 1).loadUnaligned(as: UInt32.self)
    let uncompressedUInt32 = UInt32(littleEndian: rawLen)
    guard uncompressedUInt32 > 0, uncompressedUInt32 <= UInt32(maxDecompressedBytes) else {
      return buf.count
    }
    return Int(uncompressedUInt32)
  }

  /// Transparently decompresses an `0x01`-prefixed LZ4 `Data` payload, or returns `data` unchanged
  /// if it is an uncompressed protobuf payload.
  static func decompressDataIfNeeded(_ data: Data) throws -> Data {
    guard data.first == lz4MagicByte else { return data }
    return try data.withUnsafeBytes { raw in
      let buf = raw.bindMemory(to: UInt8.self)
      var scratch: [UInt8] = []
      guard try decompressIfNeeded(buf, into: &scratch) else {
        return data
      }
      return Data(scratch)
    }
  }
}
