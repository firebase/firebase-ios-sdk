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
//   C++:     Firestore/core/src/remote/bloom_filter.{h,cc}
//   Android: firebase-firestore/.../remote/BloomFilter.java
//   Web:     packages/firestore/src/remote/bloom_filter.ts
// Swift divergence: uses `CryptoKit.Insecure.MD5` (Apple system framework) with 64-bit
// Kirsch-Mitzenmacher double hashing matching the Firestore Watch existence-filter spec.

import CryptoKit
import Foundation

public enum BloomFilterError: Error, Sendable, Equatable {
  case invalidPadding(Int32)
  case invalidHashCount(Int32)
  case invalidEmptyBitmapPadding(Int32)
  case bitmapTooLarge(Int)
}

/// Raw wire parameters for a server-provided Bloom filter (`google.firestore.v1.BloomFilter`),
/// preserved even when `BloomFilter.init` rejects malformed parameters (mirroring C++
/// `BloomFilterParameters` in `existence_filter.h`).
public struct BloomFilterParameters: Sendable, Equatable {
  public let bitmap: Data
  public let padding: Int32
  public let hashCount: Int32

  public init(bitmap: Data, padding: Int32, hashCount: Int32) {
    self.bitmap = bitmap
    self.padding = padding
    self.hashCount = hashCount
  }
}

/// Pure-Swift MD5 Bloom filter matching
/// `firebase-ios-sdk/Firestore/core/src/remote/bloom_filter.cc`.
public struct BloomFilter: Sendable, Equatable {
  public let bitmap: Data
  public let padding: Int32
  public let hashCount: Int32
  public let bitCount: Int32

  public init(bitmap: Data, padding: Int32, hashCount: Int32) throws {
    guard padding >= 0 && padding < 8 else {
      throw BloomFilterError.invalidPadding(padding)
    }
    guard hashCount >= 0 else {
      throw BloomFilterError.invalidHashCount(hashCount)
    }
    if !bitmap.isEmpty && hashCount == 0 {
      throw BloomFilterError.invalidHashCount(hashCount)
    }
    if bitmap.isEmpty && padding != 0 {
      throw BloomFilterError.invalidEmptyBitmapPadding(padding)
    }
    if bitmap.count > Int(Int32.max) / 8 {
      throw BloomFilterError.bitmapTooLarge(bitmap.count)
    }
    self.bitmap = bitmap
    self.padding = padding
    self.hashCount = hashCount
    bitCount = Int32(bitmap.count) * 8 - padding
  }

  /// Matches `HasSameBits` in `bloom_filter.cc:34-59`: ignores unused padding bits in the last
  /// byte.
  public static func == (lhs: BloomFilter, rhs: BloomFilter) -> Bool {
    guard lhs.hashCount == rhs.hashCount, lhs.bitCount == rhs.bitCount else {
      return false
    }
    if lhs.bitCount == 0 {
      return true
    }
    guard lhs.bitmap.count == rhs.bitmap.count else {
      return false
    }
    let count = lhs.bitmap.count
    let pad = UInt8(truncatingIfNeeded: (count * 8) - Int(lhs.bitCount))
    // SAFETY: Both raw buffers are borrowed synchronously within these closures; `count >= 1`
    // because `lhs.bitCount > 0` and `lhs.bitmap.count == rhs.bitmap.count`.
    return lhs.bitmap.withUnsafeBytes { lRaw in
      rhs.bitmap.withUnsafeBytes { rRaw in
        for i in 0 ..< (count - 1) {
          if lRaw[i] != rRaw[i] { return false }
        }
        let lLast = lRaw[count - 1] &<< pad
        let rLast = rRaw[count - 1] &<< pad
        return lLast == rLast
      }
    }
  }

  public func mightContain(_ value: String) -> Bool {
    if bitCount == 0 {
      return false
    }
    let digest = Array(Insecure.MD5.hash(data: Data(value.utf8)))
    let h1 = Self.readLittleEndianUInt64(digest, offset: 0)
    let h2 = Self.readLittleEndianUInt64(digest, offset: 8)
    let bitCount64 = UInt64(bitCount)

    // SAFETY: `raw` is borrowed synchronously within this closure, and `bitIndex >> 3` stays
    // in `0 ..< bitmap.count` because `0 <= bitIndex < bitCount <= bitmap.count * 8`.
    return bitmap.withUnsafeBytes { raw in
      for i in 0 ..< hashCount {
        let combined = h1 &+ (UInt64(i) &* h2)
        let bitIndex = Int(combined % bitCount64)
        let byte = raw[bitIndex >> 3]
        let mask = UInt8(1) << (bitIndex & 7)
        if (byte & mask) == 0 {
          return false
        }
      }
      return true
    }
  }

  @inline(__always)
  private static func readLittleEndianUInt64(_ bytes: [UInt8], offset: Int) -> UInt64 {
    var value: UInt64 = 0
    for i in 0 ..< 8 {
      value |= UInt64(bytes[offset + i]) << (UInt64(i) * 8)
    }
    return value
  }
}
