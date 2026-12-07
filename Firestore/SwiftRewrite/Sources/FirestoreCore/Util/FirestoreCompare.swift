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
//   C++:     Firestore/core/src/util/comparison.{h,cc}, model/value_util.cc
//   Android: firebase-firestore/.../util/Util.java, model/Values.java
//   Web:     packages/firestore/src/util/misc.ts, model/values.ts
// Swift divergence: explicitly compares UTF-8 byte sequences (`utf8Equal`, `utf8`, `hashUTF8`)
// and IEEE-754 bit patterns so Swift's canonical Unicode `String` equality cannot collapse
// NFD/NFC keys or conflate `-0.0` with `+0.0`.

import Darwin
import Foundation

/// Exact Firestore comparison & equality primitives matching
/// `firebase-ios-sdk/Firestore/core/src/util/comparison.cc` and `model/value_util.cc`.
public enum FirestoreCompare {
  public enum Result: Int, Sendable, Equatable {
    case ascending = -1
    case same = 0
    case descending = 1
  }

  /// Raw UTF-8 byte-order string comparison (NOT Swift's Unicode-normalized `String.<`).
  /// Single-pass over contiguous UTF-8 storage when available, falling back to `UTF8View.Iterator`.
  @inlinable
  public static func utf8(_ lhs: String, _ rhs: String) -> Result {
    let fast: Result?? = lhs.utf8.withContiguousStorageIfAvailable { lbuf in
      rhs.utf8.withContiguousStorageIfAvailable { rbuf in
        let count = min(lbuf.count, rbuf.count)
        if count > 0, let lBase = lbuf.baseAddress, let rBase = rbuf.baseAddress, lBase != rBase {
          let cmp = memcmp(lBase, rBase, count)
          if cmp != 0 {
            return cmp < 0 ? .ascending : .descending
          }
        }
        if lbuf.count != rbuf.count {
          return lbuf.count < rbuf.count ? .ascending : .descending
        }
        return .same
      }
    }
    if let inner = fast, let result = inner { return result }

    var li = lhs.utf8.makeIterator()
    var ri = rhs.utf8.makeIterator()
    while true {
      switch (li.next(), ri.next()) {
      case let (a?, b?):
        if a != b { return a < b ? .ascending : .descending }
      case (nil, _?):
        return .ascending
      case (_?, nil):
        return .descending
      case (nil, nil):
        return .same
      }
    }
  }

  @inlinable
  public static func utf8Less(_ lhs: String, _ rhs: String) -> Bool {
    utf8(lhs, rhs) == .ascending
  }

  /// Raw UTF-8 byte equality (distinguishes NFD `"cafe\u{0301}"` from NFC `"caf\u{00E9}"`).
  @inlinable
  public static func utf8Equal(_ lhs: String, _ rhs: String) -> Bool {
    let fast: Bool?? = lhs.utf8.withContiguousStorageIfAvailable { lbuf in
      rhs.utf8.withContiguousStorageIfAvailable { rbuf in
        guard lbuf.count == rbuf.count else { return false }
        if lbuf.isEmpty { return true }
        guard let lBase = lbuf.baseAddress, let rBase = rbuf.baseAddress else { return false }
        if lBase == rBase { return true }
        return memcmp(lBase, rBase, lbuf.count) == 0
      }
    }
    if let inner = fast, let result = inner { return result }
    return lhs.utf8.elementsEqual(rhs.utf8)
  }

  /// Hashes raw UTF-8 bytes with a `0xFF` trailing delimiter so adjacent segments
  /// (for example `["a", "bc"]` vs `["ab", "c"]`) do not collapse to identical hashes.
  @inlinable
  public static func hashUTF8(_ s: String, into hasher: inout Hasher) {
    let hashed: Void? = s.utf8.withContiguousStorageIfAvailable { buf in
      // SAFETY: `buf` is a non-escaping contiguous UTF-8 view valid for this closure call.
      hasher.combine(bytes: UnsafeRawBufferPointer(buf))
    }
    if hashed == nil {
      for b in s.utf8 {
        hasher.combine(b)
      }
    }
    hasher.combine(0xFF as UInt8)
  }

  /// Bitwise double equality matching `firebase::firestore::model::DoubleBitwiseEquals`:
  /// - All `NaN` values are equal (`NaN == NaN` is `true`).
  /// - `-0.0` and `+0.0` are distinct (`-0.0 == +0.0` is `false`).
  @inlinable
  public static func doubleBitwiseEqual(_ lhs: Double, _ rhs: Double) -> Bool {
    if lhs.isNaN && rhs.isNaN { return true }
    return lhs.bitPattern == rhs.bitPattern
  }

  @inlinable
  public static func hashDoubleBitwise(_ value: Double, into hasher: inout Hasher) {
    hasher.combine(value.isNaN ? Double.nan.bitPattern : value.bitPattern)
  }

  /// Exact Firestore double ordering: `NaN` sorts smallest (equal to `NaN`), `-0.0 == +0.0`.
  @inlinable
  public static func double(_ lhs: Double, _ rhs: Double) -> Result {
    if lhs.isNaN {
      return rhs.isNaN ? .same : .ascending
    }
    if rhs.isNaN {
      return .descending
    }
    if lhs < rhs { return .ascending }
    if lhs > rhs { return .descending }
    return .same
  }

  /// Exact mixed Double vs Int64 comparison matching
  /// `firebase::firestore::util::CompareMixedNumber`.
  /// Preserves full 64-bit precision above 2^53 (e.g. `Double(9007199254740992) <
  /// Int64(9007199254740993)`).
  public static func mixedNumber(double d: Double, int64 i: Int64) -> Result {
    if d.isNaN {
      return .ascending
    }
    let minInt64AsDouble = -9_223_372_036_854_775_808.0
    let maxInt64PlusOneAsDouble = 9_223_372_036_854_775_808.0

    if d < minInt64AsDouble {
      return .ascending
    }
    if d >= maxInt64PlusOneAsDouble {
      return .descending
    }
    let truncated = Int64(d)
    if truncated < i { return .ascending }
    if truncated > i { return .descending }
    let asDouble = Double(truncated)
    if d < asDouble { return .ascending }
    if d > asDouble { return .descending }
    return .same
  }

  public static func mixedNumber(int64 i: Int64, double d: Double) -> Result {
    switch mixedNumber(double: d, int64: i) {
    case .ascending: return .descending
    case .same: return .same
    case .descending: return .ascending
    }
  }

  /// Parses Firestore numeric key segment `__id<int64>__` directly over raw UTF-8 bytes
  /// without intermediate heap allocation. Rejects `+` prefix, non-ASCII characters,
  /// overflow, and non-canonical leading zeros (e.g. `__id05__`).
  public static func parseNumericID(_ segment: String) -> Int64? {
    let utf8 = segment.utf8
    guard utf8.first == 0x5F, utf8.count > 6 else { return nil }
    var idx = utf8.startIndex
    let i1 = utf8.index(after: idx)
    let i2 = utf8.index(after: i1)
    let i3 = utf8.index(after: i2)
    let endMinus1 = utf8.index(before: utf8.endIndex)
    let endMinus2 = utf8.index(before: endMinus1)
    // Prefix "__id" (0x5F 0x5F 0x69 0x64), suffix "__" (0x5F 0x5F).
    guard utf8[idx] == 0x5F, utf8[i1] == 0x5F, utf8[i2] == 0x69, utf8[i3] == 0x64,
          utf8[endMinus2] == 0x5F, utf8[endMinus1] == 0x5F
    else {
      return nil
    }
    idx = utf8.index(after: i3)
    guard idx < endMinus2 else { return nil }

    var isNegative = false
    if utf8[idx] == 0x2D { // '-'
      isNegative = true
      idx = utf8.index(after: idx)
      guard idx < endMinus2 else { return nil }
    }
    // Reject leading zeros on multi-digit numbers or "-0".
    if utf8[idx] == 0x30 {
      let next = utf8.index(after: idx)
      if isNegative || next < endMinus2 { return nil }
      return 0
    }

    var acc: UInt64 = 0
    let maxMag: UInt64 = isNegative ? (UInt64(Int64.max) + 1) : UInt64(Int64.max)
    while idx < endMinus2 {
      let b = utf8[idx]
      guard b >= 0x30, b <= 0x39 else { return nil }
      let digit = UInt64(b - 0x30)
      if acc > (maxMag - digit) / 10 { return nil }
      acc = acc * 10 + digit
      idx = utf8.index(after: idx)
    }
    if isNegative {
      if acc == UInt64(Int64.max) + 1 { return Int64.min }
      return -Int64(acc)
    }
    return Int64(acc)
  }

  /// Compares two Firestore path segments matching `BasePath::CompareSegments`:
  /// numeric `__id<int64>__` segments sort numerically before string segments.
  public static func pathSegment(_ lhs: String, _ rhs: String) -> Result {
    let lNum = parseNumericID(lhs)
    let rNum = parseNumericID(rhs)
    switch (lNum, rNum) {
    case let (a?, b?):
      if a < b { return .ascending }
      if a > b { return .descending }
      return .same
    case (_?, nil):
      return .ascending
    case (nil, _?):
      return .descending
    case (nil, nil):
      return utf8(lhs, rhs)
    }
  }
}
