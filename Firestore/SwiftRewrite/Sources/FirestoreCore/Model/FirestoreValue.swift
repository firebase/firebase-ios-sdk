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

import Darwin
import Foundation

/// Safe Swift enum representation of a Firestore value.
/// Implements exact C++ `DoubleBitwiseEquals` + raw UTF-8 `Equatable` (distinguishing NFD vs NFC
/// strings/map keys, treating `NaN == NaN`, and treating `-0.0 != +0.0`), while `compare`
/// implements Firestore's 18-rank canonical total ordering (`NaN` smallest within numbers,
/// `-0.0 == +0.0`, all 4 numeric representations unified under rank `number`, standard `.bytes`
/// subtype `0` and BSON binary subtypes `1...255` unified under rank `blob`, and plain UTF-8
/// segment compare on `.reference`).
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

  /// Classification of wire map values matching Firestore C++ `model::MapType`.
  public enum MapType: Int, Sendable, Equatable {
    case normal = 0
    case serverTimestamp = 1
    case internalMax = 2
    case vector = 3
    case minKey = 4
    case maxKey = 5
    case regex = 6
    case int32 = 7
    case decimal128 = 8
    case bsonObjectId = 9
    case bsonTimestamp = 10
    case bsonBinary = 11
  }

  /// 18-rank Firestore canonical type order matching Firestore C++ `model::TypeOrder`.
  public enum TypeOrder: Int, Sendable, Equatable, Comparable {
    case null = 0
    case minKey = 1
    case boolean = 2
    case number = 3
    case timestamp = 4
    case bsonTimestamp = 5
    case serverTimestamp = 6
    case string = 7
    case blob = 8
    case reference = 9
    case bsonObjectId = 10
    case geoPoint = 11
    case regex = 12
    case array = 13
    case vector = 14
    case map = 15
    case maxKey = 16
    case internalMax = 17

    public static func < (lhs: TypeOrder, rhs: TypeOrder) -> Bool {
      lhs.rawValue < rhs.rawValue
    }
  }

  // MARK: - Reserved Wire Map Keys

  static let typeFieldKey = RawUTF8Key("__type__")
  static let vectorValueFieldKey = RawUTF8Key("value")
  static let localWriteTimeFieldKey = RawUTF8Key("__local_write_time__")
  static let previousValueFieldKey = RawUTF8Key("__previous_value__")
  static let minKeyFieldKey = RawUTF8Key("__min__")
  static let maxKeyFieldKey = RawUTF8Key("__max__")
  static let regexFieldKey = RawUTF8Key("__regex__")
  static let regexPatternFieldKey = RawUTF8Key("pattern")
  static let regexOptionsFieldKey = RawUTF8Key("options")
  static let int32FieldKey = RawUTF8Key("__int__")
  static let decimal128FieldKey = RawUTF8Key("__decimal128__")
  static let bsonObjectIdFieldKey = RawUTF8Key("__oid__")
  static let bsonTimestampFieldKey = RawUTF8Key("__request_timestamp__")
  static let bsonTimestampSecondsFieldKey = RawUTF8Key("seconds")
  static let bsonTimestampIncrementFieldKey = RawUTF8Key("increment")
  static let bsonBinaryFieldKey = RawUTF8Key("__binary__")

  // MARK: - Builders

  /// Convenience builder accepting `[String: FirestoreValue]`.
  public static func mapFromStrings(_ fields: [String: FirestoreValue]) -> FirestoreValue {
    var out: [RawUTF8Key: FirestoreValue] = [:]
    out.reserveCapacity(fields.count)
    for (k, v) in fields {
      out[RawUTF8Key(k)] = v
    }
    return .map(out)
  }

  /// Sentinel maximum value strictly greater than every user-constructible value (including
  /// `MaxKey`).
  public static let internalMax: FirestoreValue = .map([typeFieldKey: .string("__max__")])

  public static func minKey() -> FirestoreValue {
    .map([minKeyFieldKey: .null])
  }

  public static func maxKey() -> FirestoreValue {
    .map([maxKeyFieldKey: .null])
  }

  public static func int32(_ value: Int32) -> FirestoreValue {
    .map([int32FieldKey: .integer(Int64(value))])
  }

  /// Constructs a Firestore Decimal128 wire-compatible map value (`{"__decimal128__": "<str>"}`).
  /// Raw string is preserved even if invalid so server validation errors match shipping SDKs;
  /// `mapType` only classifies strings accepted by `Quadruple.parse` as `.decimal128`.
  public static func decimal128(_ value: String) -> FirestoreValue {
    .map([decimal128FieldKey: .string(value)])
  }

  public static func bsonObjectId(_ value: String) -> FirestoreValue {
    .map([bsonObjectIdFieldKey: .string(value)])
  }

  public static func bsonTimestamp(seconds: UInt32, increment: UInt32) -> FirestoreValue {
    .map([
      bsonTimestampFieldKey: .map([
        bsonTimestampSecondsFieldKey: .integer(Int64(seconds)),
        bsonTimestampIncrementFieldKey: .integer(Int64(increment)),
      ]),
    ])
  }

  /// Constructs a binary value: subtype `0` encodes as standard `.bytes(payload)`, while non-zero
  /// subtypes `1...255` encode as `{"__binary__": Data([subtype]) + payload}`.
  public static func bsonBinary(subtype: UInt8, payload: Data) -> FirestoreValue {
    if subtype == 0 {
      return .bytes(payload)
    }
    var concat = Data(capacity: 1 + payload.count)
    concat.append(subtype)
    concat.append(payload)
    return .map([bsonBinaryFieldKey: .bytes(concat)])
  }

  public static func regex(pattern: String, options: String) -> FirestoreValue {
    .map([
      regexFieldKey: .map([
        regexPatternFieldKey: .string(pattern),
        regexOptionsFieldKey: .string(options),
      ]),
    ])
  }

  // MARK: - Map Type Classification & Accessors

  /// Classifies special wire maps matching Firestore C++ `DetectMapType`, with strict `Quadruple`
  /// validation on `__decimal128__` so malformed decimal maps fall back to `.normal` and preserve
  /// strict weak ordering.
  public var mapType: MapType {
    guard case let .map(fields) = self, !fields.isEmpty else {
      return .normal
    }

    if case let .string(typeStr) = fields[Self.typeFieldKey] {
      if FirestoreCompare.utf8Equal(typeStr, "server_timestamp"),
         case .timestamp = fields[Self.localWriteTimeFieldKey] {
        return .serverTimestamp
      }
      if fields.count == 1, FirestoreCompare.utf8Equal(typeStr, "__max__") {
        return .internalMax
      }
      if fields.count == 2,
         FirestoreCompare.utf8Equal(typeStr, "__vector__"),
         case let .array(elems) = fields[Self.vectorValueFieldKey],
         elems.allSatisfy({ elem in
           if case .double = elem { return true }
           if case .integer = elem { return true }
           return false
         }) {
        return .vector
      }
    }

    guard fields.count == 1, let (key, val) = fields.first else {
      return .normal
    }
    switch key.rawValue {
    case "__min__":
      if case .null = val { return .minKey }
    case "__max__":
      if case .null = val { return .maxKey }
    case "__regex__":
      if case let .map(inner) = val, inner.count == 2,
         case .string = inner[Self.regexPatternFieldKey],
         case .string = inner[Self.regexOptionsFieldKey] {
        return .regex
      }
    case "__decimal128__":
      if case let .string(s) = val, Quadruple.parse(s) != nil {
        return .decimal128
      }
    case "__int__":
      if case .integer = val {
        return .int32
      }
    case "__oid__":
      if case .string = val {
        return .bsonObjectId
      }
    case "__request_timestamp__":
      if case let .map(inner) = val, inner.count == 2,
         case .integer = inner[Self.bsonTimestampSecondsFieldKey],
         case .integer = inner[Self.bsonTimestampIncrementFieldKey] {
        return .bsonTimestamp
      }
    case "__binary__":
      if case let .bytes(data) = val, !data.isEmpty, data[data.startIndex] != 0 {
        return .bsonBinary
      }
    default:
      break
    }
    return .normal
  }

  /// Returns the 18-rank `TypeOrder` enum case for this value.
  public var typeOrderRank: TypeOrder {
    switch self {
    case .null: return .null
    case .boolean: return .boolean
    case .integer, .double: return .number
    case .timestamp: return .timestamp
    case .serverTimestamp: return .serverTimestamp
    case .string: return .string
    case .bytes: return .blob
    case .reference: return .reference
    case .geoPoint: return .geoPoint
    case .array: return .array
    case .vector: return .vector
    case .map:
      switch mapType {
      case .serverTimestamp: return .serverTimestamp
      case .internalMax: return .internalMax
      case .vector: return .vector
      case .minKey: return .minKey
      case .maxKey: return .maxKey
      case .regex: return .regex
      case .int32, .decimal128: return .number
      case .bsonObjectId: return .bsonObjectId
      case .bsonTimestamp: return .bsonTimestamp
      case .bsonBinary: return .blob
      case .normal: return .map
      }
    }
  }

  /// 18-rank Firestore canonical type ordering integer (`0...17`).
  public var typeOrder: Int {
    typeOrderRank.rawValue
  }

  /// Returns `true` if this value is a numeric type (`Int64`, `Double`, `Int32`, or valid
  /// `Decimal128`).
  public var isNumericValue: Bool {
    typeOrderRank == .number
  }

  /// Returns `true` if this value is IEEE 754 `Double.nan` or a valid `Decimal128("NaN")`.
  public var isNaNValue: Bool {
    switch self {
    case let .double(d):
      return d.isNaN
    case .map:
      return decimal128Quadruple?.isNaN ?? false
    default:
      return false
    }
  }

  /// Extracts the `Int32` payload if this value is an `Int32` wire map (`{"__int__": int64}`).
  public var int32Value: Int32? {
    int32RawInt64Value.map { Int32(truncatingIfNeeded: $0) }
  }

  /// Extracts the underlying 64-bit integer stored inside an `Int32` wire map.
  public var int32RawInt64Value: Int64? {
    guard case let .map(m) = self, m.count == 1,
          case let .integer(v) = m[Self.int32FieldKey]
    else {
      return nil
    }
    return v
  }

  /// Parses and returns the exact `Quadruple` if this value is a valid `Decimal128` wire map.
  public var decimal128Quadruple: Quadruple? {
    guard case let .map(m) = self, m.count == 1,
          case let .string(s) = m[Self.decimal128FieldKey]
    else {
      return nil
    }
    return Quadruple.parse(s)
  }

  /// Returns the decimal string ONLY when this value is a valid `Decimal128` wire map whose string
  /// passes strict `Quadruple.parse`.
  public var decimal128String: String? {
    guard case let .map(m) = self, m.count == 1,
          case let .string(s) = m[Self.decimal128FieldKey],
          Quadruple.parse(s) != nil
    else {
      return nil
    }
    return s
  }

  /// Extracts `(seconds, increment)` if this value is a `BSONTimestamp` wire map.
  public var bsonTimestampValue: (seconds: UInt32, increment: UInt32)? {
    guard let raw = bsonTimestampRawInt64 else { return nil }
    return (UInt32(truncatingIfNeeded: raw.seconds), UInt32(truncatingIfNeeded: raw.increment))
  }

  var bsonTimestampRawInt64: (seconds: Int64, increment: Int64)? {
    guard case let .map(m) = self, m.count == 1,
          case let .map(inner) = m[Self.bsonTimestampFieldKey], inner.count == 2,
          case let .integer(seconds) = inner[Self.bsonTimestampSecondsFieldKey],
          case let .integer(increment) = inner[Self.bsonTimestampIncrementFieldKey]
    else {
      return nil
    }
    return (seconds, increment)
  }

  /// Extracts `(subtype, payload)` if this value is a non-zero subtype `BSONBinary` wire map.
  public var bsonBinaryValue: (subtype: UInt8, payload: Data)? {
    guard case let .map(m) = self, m.count == 1,
          case let .bytes(concat) = m[Self.bsonBinaryFieldKey],
          let subtype = concat.first,
          subtype != 0
    else {
      return nil
    }
    return (subtype, Data(concat.dropFirst()))
  }

  /// Extracts the hex string if this value is a `BSONObjectId` wire map.
  public var bsonObjectIdValue: String? {
    guard case let .map(m) = self, m.count == 1,
          case let .string(s) = m[Self.bsonObjectIdFieldKey]
    else {
      return nil
    }
    return s
  }

  /// Extracts `(pattern, options)` if this value is a `RegexValue` wire map.
  public var regexValue: (pattern: String, options: String)? {
    guard case let .map(m) = self, m.count == 1,
          case let .map(inner) = m[Self.regexFieldKey], inner.count == 2,
          case let .string(pattern) = inner[Self.regexPatternFieldKey],
          case let .string(options) = inner[Self.regexOptionsFieldKey]
    else {
      return nil
    }
    return (pattern, options)
  }

  // MARK: - Type-Strict Equality (Firestore `value_util.cc:Equals`)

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
      guard case let .map(b) = rhs else { return false }
      let lt = lhs.mapType
      let rt = rhs.mapType
      guard lt == rt else { return false }
      switch lt {
      case .decimal128:
        if let qa = lhs.decimal128Quadruple, let qb = rhs.decimal128Quadruple {
          return Quadruple.compare(qa, qb) == .same
        }
        return a == b
      case .minKey, .maxKey, .internalMax:
        return true
      default:
        return a == b
      }
    }
  }

  // MARK: - 18-Rank Total Ordering (Firestore `value_util.cc:Compare`)

  public static func compare(_ lhs: FirestoreValue,
                             _ rhs: FirestoreValue) -> FirestoreCompare.Result {
    let lo = lhs.typeOrderRank
    let ro = rhs.typeOrderRank
    if lo != ro {
      return lo < ro ? .ascending : .descending
    }
    switch lo {
    case .null, .minKey, .maxKey, .internalMax:
      return .same

    case .boolean:
      if case let .boolean(a) = lhs, case let .boolean(b) = rhs {
        return a == b ? .same : (a ? .descending : .ascending)
      }
      return .same

    case .number:
      return compareNumbers(lhs, rhs)

    case .timestamp:
      if case let .timestamp(a) = lhs, case let .timestamp(b) = rhs {
        return compareTimestamps(a, b)
      }
      return .same

    case .bsonTimestamp:
      if let a = lhs.bsonTimestampRawInt64, let b = rhs.bsonTimestampRawInt64 {
        if a.seconds != b.seconds {
          return a.seconds < b.seconds ? .ascending : .descending
        }
        if a.increment != b.increment {
          return a.increment < b.increment ? .ascending : .descending
        }
      }
      return .same

    case .serverTimestamp:
      if let a = lhs.serverTimestampLocalWriteTime, let b = rhs.serverTimestampLocalWriteTime {
        return compareTimestamps(a, b)
      }
      return .same

    case .string:
      if case let .string(a) = lhs, case let .string(b) = rhs {
        return FirestoreCompare.utf8(a, b)
      }
      return .same

    case .blob:
      return compareBlobs(lhs, rhs)

    case .reference:
      if case let .reference(a) = lhs, case let .reference(b) = rhs {
        return compareReferences(a, b)
      }
      return .same

    case .bsonObjectId:
      if let a = lhs.bsonObjectIdValue, let b = rhs.bsonObjectIdValue {
        return FirestoreCompare.utf8(a, b)
      }
      return .same

    case .geoPoint:
      if case let .geoPoint(a) = lhs, case let .geoPoint(b) = rhs {
        let lat = FirestoreCompare.double(a.latitude, b.latitude)
        return lat != .same ? lat : FirestoreCompare.double(a.longitude, b.longitude)
      }
      return .same

    case .regex:
      if let a = lhs.regexValue, let b = rhs.regexValue {
        let patCmp = FirestoreCompare.utf8(a.pattern, b.pattern)
        return patCmp != .same ? patCmp : FirestoreCompare.utf8(a.options, b.options)
      }
      return .same

    case .array:
      if case let .array(a) = lhs, case let .array(b) = rhs {
        return compareArrays(a, b)
      }
      return .same

    case .vector:
      if let a = lhs.vectorDoubles, let b = rhs.vectorDoubles {
        return compareVectorDoubles(a, b)
      }
      return .same

    case .map:
      if case let .map(a) = lhs, case let .map(b) = rhs {
        return compareMaps(a, b)
      }
      return .same
    }
  }

  // MARK: - Private Comparison Helpers

  private var serverTimestampLocalWriteTime: Timestamp? {
    switch self {
    case let .serverTimestamp(ts, _):
      return ts
    case let .map(m):
      if case let .timestamp(ts) = m[Self.localWriteTimeFieldKey] {
        return ts
      }
      return nil
    default:
      return nil
    }
  }

  private var vectorDoubles: [Double]? {
    switch self {
    case let .vector(v):
      return v.values
    case let .map(m):
      guard case let .array(elems) = m[Self.vectorValueFieldKey] else { return nil }
      var out: [Double] = []
      out.reserveCapacity(elems.count)
      for elem in elems {
        switch elem {
        case let .double(d): out.append(d)
        case let .integer(i): out.append(Double(i))
        default: return nil
        }
      }
      return out
    default:
      return nil
    }
  }

  private func toQuadruple() -> Quadruple? {
    switch self {
    case let .integer(i):
      return Quadruple(int64: i)
    case let .double(d):
      return Quadruple(double: d)
    case .map:
      if let quad = decimal128Quadruple {
        return quad
      }
      if let i64 = int32RawInt64Value {
        return Quadruple(int64: i64)
      }
      return nil
    default:
      return nil
    }
  }

  private static func compareNumbers(_ lhs: FirestoreValue,
                                     _ rhs: FirestoreValue) -> FirestoreCompare.Result {
    // If either operand is Decimal128, convert both losslessly to 128-bit Quadruple and compare
    // with Firestore's Compare128BitNumbers semantics (NaN < -Inf, -0 == +0).
    let lhsQuad = lhs.decimal128Quadruple
    let rhsQuad = rhs.decimal128Quadruple
    if lhsQuad != nil || rhsQuad != nil {
      guard let qa = lhsQuad ?? lhs.toQuadruple(),
            let qb = rhsQuad ?? rhs.toQuadruple()
      else {
        return .same
      }
      return Quadruple.compare(qa, qb)
    }

    // Otherwise only Int64, Int32 (promoted to Int64), and Double remain.
    switch (lhs, rhs) {
    case let (.double(a), .double(b)):
      return FirestoreCompare.double(a, b)
    case let (.double(a), _):
      let b = rhs.int64OrInt32Value ?? 0
      return FirestoreCompare.mixedNumber(double: a, int64: b)
    case let (_, .double(b)):
      let a = lhs.int64OrInt32Value ?? 0
      return FirestoreCompare.mixedNumber(int64: a, double: b)
    default:
      let a = lhs.int64OrInt32Value ?? 0
      let b = rhs.int64OrInt32Value ?? 0
      return a < b ? .ascending : (a > b ? .descending : .same)
    }
  }

  private var int64OrInt32Value: Int64? {
    if case let .integer(v) = self { return v }
    return int32RawInt64Value
  }

  private static func compareTimestamps(_ a: Timestamp, _ b: Timestamp) -> FirestoreCompare.Result {
    if a < b { return .ascending }
    if b < a { return .descending }
    return .same
  }

  private static func compareBlobs(_ lhs: FirestoreValue,
                                   _ rhs: FirestoreValue) -> FirestoreCompare.Result {
    let lSub: UInt8
    let lData: Data
    let lOffset: Int
    switch lhs {
    case let .bytes(d):
      lSub = 0
      lData = d
      lOffset = 0
    case let .map(m):
      if case let .bytes(concat) = m[Self.bsonBinaryFieldKey], let first = concat.first {
        lSub = first
        lData = concat
        lOffset = 1
      } else {
        lSub = 0
        lData = Data()
        lOffset = 0
      }
    default:
      lSub = 0
      lData = Data()
      lOffset = 0
    }

    let rSub: UInt8
    let rData: Data
    let rOffset: Int
    switch rhs {
    case let .bytes(d):
      rSub = 0
      rData = d
      rOffset = 0
    case let .map(m):
      if case let .bytes(concat) = m[Self.bsonBinaryFieldKey], let first = concat.first {
        rSub = first
        rData = concat
        rOffset = 1
      } else {
        rSub = 0
        rData = Data()
        rOffset = 0
      }
    default:
      rSub = 0
      rData = Data()
      rOffset = 0
    }

    if lSub != rSub {
      return lSub < rSub ? .ascending : .descending
    }
    return compareBytes(lData, offsetA: lOffset, rData, offsetB: rOffset)
  }

  private static func compareBytes(_ a: Data, offsetA: Int,
                                   _ b: Data, offsetB: Int) -> FirestoreCompare.Result {
    let lenA = max(0, a.count - offsetA)
    let lenB = max(0, b.count - offsetB)
    let count = min(lenA, lenB)
    if count > 0 {
      // SAFETY: Both `withUnsafeBytes` buffers have at least `offset + count` bytes valid in scope.
      let cmp: Int32 = a.withUnsafeBytes { aBuf in
        b.withUnsafeBytes { bBuf in
          guard let aBase = aBuf.baseAddress, let bBase = bBuf.baseAddress else { return 0 }
          return memcmp(aBase.advanced(by: offsetA), bBase.advanced(by: offsetB), count)
        }
      }
      if cmp != 0 {
        return cmp < 0 ? .ascending : .descending
      }
    }
    return lenA < lenB ? .ascending : (lenA > lenB ? .descending : .same)
  }

  /// Compares every reference path segment as plain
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

  private static func compareVectorDoubles(_ a: [Double],
                                           _ b: [Double]) -> FirestoreCompare.Result {
    if a.count != b.count {
      return a.count < b.count ? .ascending : .descending
    }
    for i in 0 ..< a.count {
      let cmp = FirestoreCompare.double(a[i], b[i])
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
