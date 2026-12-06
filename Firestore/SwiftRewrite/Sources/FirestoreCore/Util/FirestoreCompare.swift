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
        if count > 0 && lbuf.baseAddress != rbuf.baseAddress {
          let cmp = memcmp(lbuf.baseAddress!, rbuf.baseAddress!, count)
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
        if lbuf.isEmpty || lbuf.baseAddress == rbuf.baseAddress { return true }
        return memcmp(lbuf.baseAddress!, rbuf.baseAddress!, lbuf.count) == 0
      }
    }
    if let inner = fast, let result = inner { return result }
    return lhs.utf8.elementsEqual(rhs.utf8)
  }

  /// Hashes raw UTF-8 bytes so hash identity matches `utf8Equal` rather than Swift's
  /// canonical Unicode equivalence.
  @inlinable
  public static func hashUTF8(_ s: String, into hasher: inout Hasher) {
    let hashed: Void? = s.utf8.withContiguousStorageIfAvailable { buf in
      hasher.combine(bytes: UnsafeRawBufferPointer(buf))
    }
    if hashed == nil {
      for b in s.utf8 {
        hasher.combine(b)
      }
    }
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

  /// Exact mixed Double vs Int64 comparison matching `firebase::firestore::util::CompareMixedNumber`.
  /// Preserves full 64-bit precision above 2^53 (e.g. `Double(9007199254740992) < Int64(9007199254740993)`).
  public static func mixedNumber(double d: Double, int64 i: Int64) -> Result {
    if d.isNaN {
      return .ascending
    }
    let minInt64AsDouble = -9223372036854775808.0
    let maxInt64PlusOneAsDouble = 9223372036854775808.0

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

  /// Parses Firestore numeric key segment `__id<int64>__` directly over raw UTF-8 bytes.
  /// Rejects `+` prefix, non-ASCII characters, and non-canonical leading zeros (e.g. `__id05__`).
  public static func parseNumericID(_ segment: String) -> Int64? {
    let bytes = Array(segment.utf8)
    guard bytes.count > 6 else { return nil }
    // Prefix "__id" (0x5F 0x5F 0x69 0x64), suffix "__" (0x5F 0x5F).
    guard bytes[0] == 0x5F, bytes[1] == 0x5F, bytes[2] == 0x69, bytes[3] == 0x64,
      bytes[bytes.count - 2] == 0x5F, bytes[bytes.count - 1] == 0x5F
    else {
      return nil
    }
    let body = bytes[4..<(bytes.count - 2)]
    guard !body.isEmpty else { return nil }
    var idx = body.startIndex
    var isNegative = false
    if body[idx] == 0x2D {  // '-'
      isNegative = true
      idx += 1
      guard idx < body.endIndex else { return nil }
    }
    // Reject leading zeros on multi-digit numbers or "-0".
    if body[idx] == 0x30 {
      if isNegative || idx + 1 < body.endIndex { return nil }
      return 0
    }
    for i in idx..<body.endIndex {
      let b = body[i]
      guard b >= 0x30 && b <= 0x39 else { return nil }
    }
    guard let ascii = String(bytes: body, encoding: .ascii) else { return nil }
    return Int64(ascii)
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
