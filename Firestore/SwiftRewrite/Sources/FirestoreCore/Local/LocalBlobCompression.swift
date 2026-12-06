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
internal enum LocalBlobCompression {
  static let lz4MagicByte: UInt8 = 0x01
  static let headerSize = 5
  static let minCompressBytes = 256
  static let maxDecompressedBytes = 32 * 1024 * 1024

  /// Compresses `raw` using `COMPRESSION_LZ4_RAW` when `raw.count > 512` and the framed
  /// output is at least 10% smaller than `raw`; otherwise returns `raw` unchanged.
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
      guard let srcPtr = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
      return out.withUnsafeMutableBytes { dstRaw in
        guard let dstBase = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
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
  /// is already an uncompressed protobuf payload.
  static func decompressIfNeeded(
    _ buf: UnsafeBufferPointer<UInt8>,
    into scratch: inout [UInt8]
  ) throws -> Bool {
    guard let base = buf.baseAddress, buf.count > 0, base[0] == lz4MagicByte else {
      return false
    }
    guard buf.count >= headerSize + 1 else {
      throw ProtobufWireError.truncated
    }
    let rawLen = UnsafeRawPointer(base + 1).loadUnaligned(as: UInt32.self)
    let uncompressedLen = Int(UInt32(littleEndian: rawLen))
    guard uncompressedLen > 0 && uncompressedLen <= maxDecompressedBytes else {
      throw ProtobufWireError.invalidLength(uncompressedLen)
    }

    if scratch.count < uncompressedLen {
      scratch.reserveCapacity(uncompressedLen)
      scratch.append(contentsOf: repeatElement(UInt8(0), count: uncompressedLen - scratch.count))
    } else if scratch.count > uncompressedLen {
      scratch.removeLast(scratch.count - uncompressedLen)
    }

    let decodedSize: Int = scratch.withUnsafeMutableBufferPointer { dstBuf in
      guard let dstPtr = dstBuf.baseAddress else { return 0 }
      return compression_decode_buffer(
        dstPtr,
        uncompressedLen,
        base + headerSize,
        buf.count - headerSize,
        nil,
        COMPRESSION_LZ4_RAW
      )
    }

    guard decodedSize == uncompressedLen else {
      throw ProtobufWireError.truncated
    }
    return true
  }

  /// Returns the uncompressed byte length of `buf` (reading the 4-byte LE header if LZ4-framed).
  static func uncompressedByteCount(_ buf: UnsafeBufferPointer<UInt8>) -> Int {
    guard let base = buf.baseAddress, buf.count >= headerSize, base[0] == lz4MagicByte else {
      return buf.count
    }
    let rawLen = UnsafeRawPointer(base + 1).loadUnaligned(as: UInt32.self)
    return Int(UInt32(littleEndian: rawLen))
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
