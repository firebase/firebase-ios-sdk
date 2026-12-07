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
//   C++:     Firestore/core/src/model/value_util.{h,cc}, object_value.{h,cc}
//   Android: firebase-firestore/.../model/Values.java, ObjectValue.java
//   Web:     packages/firestore/src/model/values.ts, object_value.ts
// Swift divergence: native unboxed `enum FirestoreValue` (with `indirect` only on
// `.serverTimestamp`) rather than raw protobuf structs, preserving exact C++
// `DoubleBitwiseEquals`, raw UTF-8 key equality (`RawUTF8Key`), and Firestore canonical total
// ordering. `FirestoreValue.==` also compares `previousValue` on `.serverTimestamp` so snapshot
// listeners configured with `.previous` observe local sentinel changes.

import Foundation

/// Safe Swift enum representation of a Firestore value.
/// Implements exact C++ `DoubleBitwiseEquals` + raw UTF-8 `Equatable` (distinguishing NFD vs NFC
/// strings/map keys, treating `NaN == NaN`, and treating `-0.0 != +0.0`), while `compare`
/// implements Firestore's canonical total ordering (`NaN` smallest, `-0.0 == +0.0`,
/// `serverTimestamp` between `timestamp` and `string`, and plain UTF-8 segment compare on
/// `.reference`).
public enum FirestoreValue: Sendable, Equatable {
  case null
  case boolean(Bool)
  case integer(Int64)
  case double(Double)
  case timestamp(Timestamp)
  indirect case serverTimestamp(localWriteTime: Timestamp, previousValue: FirestoreValue?)
  case string(String)
  case bytes(Data)
  case reference(DocumentReferenceValue)
  case geoPoint(GeoPoint)
  case array([FirestoreValue])
  case vector(VectorValue)
  case map([RawUTF8Key: FirestoreValue])

  /// Convenience builder accepting `[String: FirestoreValue]`.
  public static func mapFromStrings(_ fields: [String: FirestoreValue]) -> FirestoreValue {
    var out: [RawUTF8Key: FirestoreValue] = [:]
    out.reserveCapacity(fields.count)
    for (k, v) in fields {
      out[RawUTF8Key(k)] = v
    }
    return .map(out)
  }

  /// Firestore canonical type ordering matching `value_util.h:113-135` `TypeOrder`.
  public var typeOrder: Int {
    switch self {
    case .null: return 0
    case .boolean: return 1
    case .integer, .double: return 2
    case .timestamp: return 3
    case .serverTimestamp: return 4
    case .string: return 5
    case .bytes: return 6
    case .reference: return 7
    case .geoPoint: return 8
    case .array: return 9
    case .vector: return 10
    case .map: return decimal128String != nil ? 2 : 11
    }
  }

  public static func == (lhs: FirestoreValue, rhs: FirestoreValue) -> Bool {
    switch lhs {
    case .null:
      if case .null = rhs { return true }
      return false
    case let .boolean(a):
      if case let .boolean(b) = rhs { return a == b }
      return false
    case let .integer(a):
      if case let .integer(b) = rhs { return a == b }
      return false
    case let .double(a):
      if case let .double(b) = rhs { return FirestoreCompare.doubleBitwiseEqual(a, b) }
      return false
    case let .timestamp(a):
      if case let .timestamp(b) = rhs { return a == b }
      return false
    case let .serverTimestamp(aTime, aPrev):
      if case let .serverTimestamp(bTime, bPrev) = rhs {
        return aTime == bTime && aPrev == bPrev
      }
      return false
    case let .string(a):
      if case let .string(b) = rhs { return FirestoreCompare.utf8Equal(a, b) }
      return false
    case let .bytes(a):
      if case let .bytes(b) = rhs { return a == b }
      return false
    case let .reference(a):
      if case let .reference(b) = rhs { return a == b }
      return false
    case let .geoPoint(a):
      if case let .geoPoint(b) = rhs { return a == b }
      return false
    case let .array(a):
      if case let .array(b) = rhs { return a == b }
      return false
    case let .vector(a):
      if case let .vector(b) = rhs { return a == b }
      return false
    case let .map(a):
      if case let .map(b) = rhs {
        if let aDecStr = lhs.decimal128String, let bDecStr = rhs.decimal128String,
           let aNum = Decimal128Number.parse(aDecStr),
           let bNum = Decimal128Number.parse(bDecStr) {
          return Decimal128Number.compare(aNum, bNum) == .same
        }
        return a == b
      }
      return false
    }
  }

  public static func compare(_ lhs: FirestoreValue, _ rhs: FirestoreValue) -> FirestoreCompare
    .Result {
    let lo = lhs.typeOrder
    let ro = rhs.typeOrder
    if lo != ro {
      return lo < ro ? .ascending : .descending
    }
    switch lhs {
    case .null:
      return .same
    case let .boolean(a):
      if case let .boolean(b) = rhs { return a == b ? .same : (a ? .descending : .ascending) }
    case let .integer(a):
      return compareInteger(a, rhs)
    case let .double(a):
      return compareDouble(a, rhs)
    case let .timestamp(a):
      if case let .timestamp(b) = rhs { return compareTimestamps(a, b) }
    case let .serverTimestamp(aTime, _):
      if case let .serverTimestamp(bTime, _) = rhs { return compareTimestamps(aTime, bTime) }
    case let .string(a):
      if case let .string(b) = rhs { return FirestoreCompare.utf8(a, b) }
    case let .bytes(a):
      if case let .bytes(b) = rhs { return compareBytes(a, b) }
    case let .reference(a):
      if case let .reference(b) = rhs { return compareReferences(a, b) }
    case let .geoPoint(a):
      if case let .geoPoint(b) = rhs {
        let lat = FirestoreCompare.double(a.latitude, b.latitude)
        return lat != .same ? lat : FirestoreCompare.double(a.longitude, b.longitude)
      }
    case let .array(a):
      if case let .array(b) = rhs { return compareArrays(a, b) }
    case let .vector(a):
      if case let .vector(b) = rhs { return compareVectors(a, b) }
    case let .map(a):
      if let aDecStr = lhs.decimal128String, let aNum = Decimal128Number.parse(aDecStr) {
        return compareDecimal128(aNum, rhs)
      }
      if case let .map(b) = rhs { return compareMaps(a, b) }
    }
    return .same
  }

  private static func compareDecimal128(_ a: Decimal128Number,
                                        _ rhs: FirestoreValue) -> FirestoreCompare.Result {
    switch rhs {
    case let .integer(b):
      return Decimal128Number.compare(a, .from(int64: b))
    case let .double(b):
      return Decimal128Number.compare(a, .from(double: b))
    case .map:
      if let bDecStr = rhs.decimal128String, let bNum = Decimal128Number.parse(bDecStr) {
        return Decimal128Number.compare(a, bNum)
      }
      return .same
    default:
      return .same
    }
  }

  private static func compareInteger(_ a: Int64, _ rhs: FirestoreValue) -> FirestoreCompare.Result {
    switch rhs {
    case let .integer(b):
      return a < b ? .ascending : (a > b ? .descending : .same)
    case let .double(b):
      return FirestoreCompare.mixedNumber(int64: a, double: b)
    case .map:
      if let bDecStr = rhs.decimal128String, let bNum = Decimal128Number.parse(bDecStr) {
        return Decimal128Number.compare(.from(int64: a), bNum)
      }
      return .same
    default:
      return .same
    }
  }

  private static func compareDouble(_ a: Double, _ rhs: FirestoreValue) -> FirestoreCompare.Result {
    switch rhs {
    case let .double(b):
      return FirestoreCompare.double(a, b)
    case let .integer(b):
      return FirestoreCompare.mixedNumber(double: a, int64: b)
    case .map:
      if let bDecStr = rhs.decimal128String, let bNum = Decimal128Number.parse(bDecStr) {
        return Decimal128Number.compare(.from(double: a), bNum)
      }
      return .same
    default:
      return .same
    }
  }

  private static func compareTimestamps(_ a: Timestamp, _ b: Timestamp) -> FirestoreCompare.Result {
    if a < b { return .ascending }
    if b < a { return .descending }
    return .same
  }

  private static func compareBytes(_ a: Data, _ b: Data) -> FirestoreCompare.Result {
    let count = min(a.count, b.count)
    if count > 0 {
      // SAFETY: Both `withUnsafeBytes` buffers stay valid for at least `count` bytes in scope.
      let cmp: Int32 = a.withUnsafeBytes { aBuf in
        b.withUnsafeBytes { bBuf in
          guard let aBase = aBuf.baseAddress, let bBase = bBuf.baseAddress else { return 0 }
          return memcmp(aBase, bBase, count)
        }
      }
      if cmp != 0 {
        return cmp < 0 ? .ascending : .descending
      }
    }
    return a.count < b.count ? .ascending : (a.count > b.count ? .descending : .same)
  }

  /// Matches C++ `CompareReferences` (`value_util.cc:384-399`): compares every segment as plain
  /// UTF-8 string (NOT numeric `__id<int64>__` ordering).
  private static func compareReferences(_ a: DocumentReferenceValue,
                                        _ b: DocumentReferenceValue) -> FirestoreCompare.Result {
    let p = FirestoreCompare.utf8(a.databaseID.projectID, b.databaseID.projectID)
    if p != .same { return p }
    let d = FirestoreCompare.utf8(a.databaseID.databaseID, b.databaseID.databaseID)
    if d != .same { return d }
    let ls = a.key.path.segments
    let rs = b.key.path.segments
    let count = min(ls.count, rs.count)
    for i in 0 ..< count {
      let scmp = FirestoreCompare.utf8(ls[i], rs[i])
      if scmp != .same { return scmp }
    }
    return ls.count < rs.count ? .ascending : (ls.count > rs.count ? .descending : .same)
  }

  private static func compareArrays(_ a: [FirestoreValue],
                                    _ b: [FirestoreValue]) -> FirestoreCompare.Result {
    let count = min(a.count, b.count)
    for i in 0 ..< count {
      let cmp = compare(a[i], b[i])
      if cmp != .same { return cmp }
    }
    return a.count < b.count ? .ascending : (a.count > b.count ? .descending : .same)
  }

  private static func compareVectors(_ a: VectorValue, _ b: VectorValue) -> FirestoreCompare
    .Result {
    if a.values.count != b.values.count {
      return a.values.count < b.values.count ? .ascending : .descending
    }
    for i in 0 ..< a.values.count {
      let cmp = FirestoreCompare.double(a.values[i], b.values[i])
      if cmp != .same { return cmp }
    }
    return .same
  }

  private static func compareMaps(_ a: [RawUTF8Key: FirestoreValue],
                                  _ b: [RawUTF8Key: FirestoreValue]) -> FirestoreCompare.Result {
    let aEntries = a.sorted { $0.key < $1.key }
    let bEntries = b.sorted { $0.key < $1.key }
    let count = min(aEntries.count, bEntries.count)
    for i in 0 ..< count {
      let kcmp = FirestoreCompare.utf8(aEntries[i].key.rawValue, bEntries[i].key.rawValue)
      if kcmp != .same { return kcmp }
      let vcmp = compare(aEntries[i].value, bEntries[i].value)
      if vcmp != .same { return vcmp }
    }
    return aEntries.count < bEntries.count
      ? .ascending : (aEntries.count > bEntries.count ? .descending : .same)
  }
}

/// Exact normalized decimal representation used to order and equate Firestore Decimal128
/// strings (`{"__decimal128__": "<str>"}`) against integers, doubles, and other Decimal128 values.
enum Decimal128Number: Sendable {
  case nan
  case infinity(negative: Bool)
  /// Normalized finite decimal `(-1)^isNegative * (0.<digits>) * 10^scale`.
  /// Zero is canonically represented as `finite(isNegative: false, digits: [], scale: 0)`.
  case finite(isNegative: Bool, digits: [UInt8], scale: Int)

  var isNaN: Bool {
    if case .nan = self { return true }
    return false
  }

  var approxDouble: Double {
    switch self {
    case .nan:
      return .nan
    case let .infinity(neg):
      return neg ? -.infinity : .infinity
    case let .finite(isNeg, digits, scale):
      if digits.isEmpty { return 0.0 }
      let sign = isNeg ? "-" : ""
      let mantissa = digits.map { String($0) }.joined()
      let exp = scale - digits.count
      return Double("\(sign)\(mantissa)e\(exp)") ?? (isNeg ? -.infinity : .infinity)
    }
  }

  static func from(int64 value: Int64) -> Decimal128Number {
    parse(String(value)) ?? .finite(isNegative: false, digits: [], scale: 0)
  }

  static func from(double value: Double) -> Decimal128Number {
    if value.isNaN { return .nan }
    if value.isInfinite { return .infinity(negative: value < 0) }
    if value == 0.0 { return .finite(isNegative: false, digits: [], scale: 0) }
    return parse(String(value)) ?? .nan
  }

  static func parse(_ raw: String) -> Decimal128Number? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    var slice = trimmed[...]
    var isNegative = false
    if let first = slice.first {
      if first == "-" {
        isNegative = true
        slice = slice.dropFirst()
      } else if first == "+" {
        slice = slice.dropFirst()
      }
    }
    guard !slice.isEmpty else { return nil }
    let lower = slice.lowercased()
    if lower == "nan" || lower == "snan" || lower == "qnan" {
      return .nan
    }
    if lower == "inf" || lower == "infinity" {
      return .infinity(negative: isNegative)
    }

    var digits: [UInt8] = []
    var decimalOffset = 0
    var seenDot = false
    var seenDigit = false
    var idx = slice.startIndex

    while idx < slice.endIndex {
      let ch = slice[idx]
      if ch >= "0" && ch <= "9", let ascii = ch.asciiValue {
        seenDigit = true
        let d = ascii - 0x30
        if digits.isEmpty && d == 0 {
          if seenDot { decimalOffset &-= 1 }
        } else {
          digits.append(d)
          if !seenDot { decimalOffset &+= 1 }
        }
        idx = slice.index(after: idx)
      } else if ch == "." && !seenDot {
        seenDot = true
        idx = slice.index(after: idx)
      } else if ch == "e" || ch == "E" {
        idx = slice.index(after: idx)
        break
      } else {
        return nil
      }
    }
    guard seenDigit else { return nil }

    var exp = 0
    if idx < slice.endIndex {
      guard let parsedExp = parseExponent(slice[idx...]) else { return nil }
      exp = parsedExp
    } else if slice.last == "e" || slice.last == "E" {
      return nil
    }

    while digits.last == 0 {
      digits.removeLast()
    }
    if digits.isEmpty {
      return .finite(isNegative: false, digits: [], scale: 0)
    }
    let scale = saturatingAdd(decimalOffset, exp)
    return .finite(isNegative: isNegative, digits: digits, scale: scale)
  }

  private static func parseExponent(_ sub: Substring) -> Int? {
    var rest = sub
    var negExp = false
    if let first = rest.first {
      if first == "-" {
        negExp = true
        rest = rest.dropFirst()
      } else if first == "+" {
        rest = rest.dropFirst()
      }
    }
    guard !rest.isEmpty else { return nil }
    let cap = Int.max / 4
    var mag = 0
    for ch in rest {
      guard ch >= "0" && ch <= "9", let ascii = ch.asciiValue else { return nil }
      let d = Int(ascii - 0x30)
      if mag > (cap - d) / 10 {
        mag = cap
      } else {
        mag = mag * 10 + d
      }
    }
    return negExp ? -mag : mag
  }

  private static func saturatingAdd(_ a: Int, _ b: Int) -> Int {
    let (res, overflow) = a.addingReportingOverflow(b)
    if overflow {
      return b >= 0 ? Int.max : Int.min
    }
    return res
  }

  static func compare(_ lhs: Decimal128Number, _ rhs: Decimal128Number) -> FirestoreCompare.Result {
    switch (lhs, rhs) {
    case (.nan, .nan):
      return .same
    case (.nan, _):
      return .ascending
    case (_, .nan):
      return .descending
    case let (.infinity(lNeg), .infinity(rNeg)):
      if lNeg == rNeg { return .same }
      return lNeg ? .ascending : .descending
    case let (.infinity(lNeg), .finite):
      return lNeg ? .ascending : .descending
    case let (.finite, .infinity(rNeg)):
      return rNeg ? .descending : .ascending
    case let (.finite(lNeg, lDigits, lScale), .finite(rNeg, rDigits, rScale)):
      if lDigits.isEmpty && rDigits.isEmpty { return .same }
      if lDigits.isEmpty { return rNeg ? .descending : .ascending }
      if rDigits.isEmpty { return lNeg ? .ascending : .descending }
      if lNeg != rNeg { return lNeg ? .ascending : .descending }

      let magCmp: FirestoreCompare.Result
      if lScale != rScale {
        magCmp = lScale < rScale ? .ascending : .descending
      } else {
        magCmp = compareDigitSlices(lDigits, rDigits)
      }
      if !lNeg { return magCmp }
      switch magCmp {
      case .ascending: return .descending
      case .same: return .same
      case .descending: return .ascending
      }
    }
  }

  private static func compareDigitSlices(_ lhs: [UInt8], _ rhs: [UInt8]) -> FirestoreCompare
    .Result {
    let count = min(lhs.count, rhs.count)
    for i in 0 ..< count {
      if lhs[i] != rhs[i] {
        return lhs[i] < rhs[i] ? .ascending : .descending
      }
    }
    if lhs.count != rhs.count {
      return lhs.count < rhs.count ? .ascending : .descending
    }
    return .same
  }
}

public struct ObjectValue: Sendable, Equatable {
  public var fields: [RawUTF8Key: FirestoreValue]

  public init(_ fields: [RawUTF8Key: FirestoreValue] = [:]) {
    self.fields = fields
  }

  public init(stringKeyed: [String: FirestoreValue]) {
    var out: [RawUTF8Key: FirestoreValue] = [:]
    out.reserveCapacity(stringKeyed.count)
    for (k, v) in stringKeyed {
      out[RawUTF8Key(k)] = v
    }
    fields = out
  }

  public func value(for fieldPath: FieldPath) -> FirestoreValue? {
    let segs = fieldPath.segments
    let count = segs.count
    if count == 0 {
      return .map(fields)
    }
    guard var current = fields[RawUTF8Key(segs[0])] else {
      return nil
    }
    if count == 1 {
      return current
    }
    var i = 1
    while i < count {
      guard case let .map(dict) = current, let next = dict[RawUTF8Key(segs[i])] else {
        return nil
      }
      current = next
      i &+= 1
    }
    return current
  }
}
