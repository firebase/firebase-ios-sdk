// Cross-SDK provenance:
//   C++:     Firestore/core/src/model/value_util.{h,cc}, object_value.{h,cc}
//   Android: firebase-firestore/.../model/Values.java, ObjectValue.java
//   Web:     packages/firestore/src/model/values.ts, object_value.ts
// Swift divergence: native unboxed `enum FirestoreValue` (with `indirect` only on
// `.serverTimestamp`) rather than raw protobuf structs, preserving exact C++
// `DoubleBitwiseEquals`, raw UTF-8 key equality (`RawUTF8Key`), and Firestore canonical total ordering.

import Foundation

/// Safe Swift enum representation of a Firestore value.
/// Implements exact C++ `DoubleBitwiseEquals` + raw UTF-8 `Equatable` (distinguishing NFD vs NFC
/// strings/map keys, treating `NaN == NaN`, and treating `-0.0 != +0.0`), while `compare`
/// implements Firestore's canonical total ordering (`NaN` smallest, `-0.0 == +0.0`,
/// `serverTimestamp` between `timestamp` and `string`, and plain UTF-8 segment compare on `.reference`).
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
    case .map: return 11
    }
  }

  public static func == (lhs: FirestoreValue, rhs: FirestoreValue) -> Bool {
    switch lhs {
    case .null:
      if case .null = rhs { return true }
      return false
    case .boolean(let a):
      if case .boolean(let b) = rhs { return a == b }
      return false
    case .integer(let a):
      if case .integer(let b) = rhs { return a == b }
      return false
    case .double(let a):
      if case .double(let b) = rhs { return FirestoreCompare.doubleBitwiseEqual(a, b) }
      return false
    case .timestamp(let a):
      if case .timestamp(let b) = rhs { return a == b }
      return false
    case .serverTimestamp(let aTime, let aPrev):
      if case .serverTimestamp(let bTime, let bPrev) = rhs {
        return aTime == bTime && aPrev == bPrev
      }
      return false
    case .string(let a):
      if case .string(let b) = rhs { return FirestoreCompare.utf8Equal(a, b) }
      return false
    case .bytes(let a):
      if case .bytes(let b) = rhs { return a == b }
      return false
    case .reference(let a):
      if case .reference(let b) = rhs { return a == b }
      return false
    case .geoPoint(let a):
      if case .geoPoint(let b) = rhs { return a == b }
      return false
    case .array(let a):
      if case .array(let b) = rhs { return a == b }
      return false
    case .vector(let a):
      if case .vector(let b) = rhs { return a == b }
      return false
    case .map(let a):
      if case .map(let b) = rhs { return a == b }
      return false
    }
  }

  public static func compare(_ lhs: FirestoreValue, _ rhs: FirestoreValue) -> FirestoreCompare.Result {
    let lo = lhs.typeOrder
    let ro = rhs.typeOrder
    if lo != ro {
      return lo < ro ? .ascending : .descending
    }
    switch lhs {
    case .null:
      return .same
    case .boolean(let a):
      if case .boolean(let b) = rhs { return a == b ? .same : (a ? .descending : .ascending) }
    case .integer(let a):
      return compareInteger(a, rhs)
    case .double(let a):
      return compareDouble(a, rhs)
    case .timestamp(let a):
      if case .timestamp(let b) = rhs { return compareTimestamps(a, b) }
    case .serverTimestamp(let aTime, _):
      if case .serverTimestamp(let bTime, _) = rhs { return compareTimestamps(aTime, bTime) }
    case .string(let a):
      if case .string(let b) = rhs { return FirestoreCompare.utf8(a, b) }
    case .bytes(let a):
      if case .bytes(let b) = rhs { return compareBytes(a, b) }
    case .reference(let a):
      if case .reference(let b) = rhs { return compareReferences(a, b) }
    case .geoPoint(let a):
      if case .geoPoint(let b) = rhs {
        let lat = FirestoreCompare.double(a.latitude, b.latitude)
        return lat != .same ? lat : FirestoreCompare.double(a.longitude, b.longitude)
      }
    case .array(let a):
      if case .array(let b) = rhs { return compareArrays(a, b) }
    case .vector(let a):
      if case .vector(let b) = rhs { return compareVectors(a, b) }
    case .map(let a):
      if case .map(let b) = rhs { return compareMaps(a, b) }
    }
    return .same
  }

  private static func compareInteger(_ a: Int64, _ rhs: FirestoreValue) -> FirestoreCompare.Result {
    switch rhs {
    case .integer(let b):
      return a < b ? .ascending : (a > b ? .descending : .same)
    case .double(let b):
      return FirestoreCompare.mixedNumber(int64: a, double: b)
    default:
      return .same
    }
  }

  private static func compareDouble(_ a: Double, _ rhs: FirestoreValue) -> FirestoreCompare.Result {
    switch rhs {
    case .double(let b):
      return FirestoreCompare.double(a, b)
    case .integer(let b):
      return FirestoreCompare.mixedNumber(double: a, int64: b)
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
    for i in 0..<count {
      let x = a[a.index(a.startIndex, offsetBy: i)]
      let y = b[b.index(b.startIndex, offsetBy: i)]
      if x != y { return x < y ? .ascending : .descending }
    }
    return a.count < b.count ? .ascending : (a.count > b.count ? .descending : .same)
  }

  /// Matches C++ `CompareReferences` (`value_util.cc:384-399`): compares every segment as plain
  /// UTF-8 string (NOT numeric `__id<int64>__` ordering).
  private static func compareReferences(
    _ a: DocumentReferenceValue,
    _ b: DocumentReferenceValue
  ) -> FirestoreCompare.Result {
    let p = FirestoreCompare.utf8(a.databaseID.projectID, b.databaseID.projectID)
    if p != .same { return p }
    let d = FirestoreCompare.utf8(a.databaseID.databaseID, b.databaseID.databaseID)
    if d != .same { return d }
    let ls = a.key.path.segments
    let rs = b.key.path.segments
    let count = min(ls.count, rs.count)
    for i in 0..<count {
      let scmp = FirestoreCompare.utf8(ls[i], rs[i])
      if scmp != .same { return scmp }
    }
    return ls.count < rs.count ? .ascending : (ls.count > rs.count ? .descending : .same)
  }

  private static func compareArrays(_ a: [FirestoreValue], _ b: [FirestoreValue]) -> FirestoreCompare.Result {
    let count = min(a.count, b.count)
    for i in 0..<count {
      let cmp = compare(a[i], b[i])
      if cmp != .same { return cmp }
    }
    return a.count < b.count ? .ascending : (a.count > b.count ? .descending : .same)
  }

  private static func compareVectors(_ a: VectorValue, _ b: VectorValue) -> FirestoreCompare.Result {
    if a.values.count != b.values.count {
      return a.values.count < b.values.count ? .ascending : .descending
    }
    for i in 0..<a.values.count {
      let cmp = FirestoreCompare.double(a.values[i], b.values[i])
      if cmp != .same { return cmp }
    }
    return .same
  }

  private static func compareMaps(
    _ a: [RawUTF8Key: FirestoreValue],
    _ b: [RawUTF8Key: FirestoreValue]
  ) -> FirestoreCompare.Result {
    let aKeys = a.keys.sorted()
    let bKeys = b.keys.sorted()
    let count = min(aKeys.count, bKeys.count)
    for i in 0..<count {
      let kcmp = FirestoreCompare.utf8(aKeys[i].rawValue, bKeys[i].rawValue)
      if kcmp != .same { return kcmp }
      let vcmp = compare(a[aKeys[i]]!, b[bKeys[i]]!)
      if vcmp != .same { return vcmp }
    }
    return aKeys.count < bKeys.count ? .ascending : (aKeys.count > bKeys.count ? .descending : .same)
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
    self.fields = out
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
      guard case .map(let dict) = current, let next = dict[RawUTF8Key(segs[i])] else {
        return nil
      }
      current = next
      i &+= 1
    }
    return current
  }
}
