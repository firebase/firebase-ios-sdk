// Cross-SDK provenance:
//   C++:     Firestore/core/src/index/ordered_code.{h,cc}, firestore_index_value_writer.{h,cc}, index_entry.{h,cc}
//   Android: firebase-firestore/.../index/OrderedCodeWriter.java, FirestoreIndexValueWriter.java
//   Web:     packages/firestore/src/index/ordered_code_writer.ts
// Swift divergence: pure-Swift byte-order-preserving index encoder (`OrderedCode`,
// `IndexByteEncoder`, `TargetIndexMatcher`) matching C++ IEEE-754 double and UTF-8 sort keys.

import Foundation

/// Compact Firestore index byte encoder mirroring `index/ordered_code.cc` and
/// `index/firestore_index_value_writer.cc`. Produces big-endian, lexicographically sortable
/// byte keys for SQLite `index_entries` (supporting ascending and descending bit-inversion).
enum IndexByteEncoder {
  // Type order prefixes matching FirestoreIndexValueWriter (index_value_writer.cc).
  private static let typeNull: UInt8 = 5
  private static let typeBoolean: UInt8 = 10
  private static let typeNan: UInt8 = 13
  private static let typeNumber: UInt8 = 15
  private static let typeTimestamp: UInt8 = 20
  private static let typeString: UInt8 = 25
  private static let typeBlob: UInt8 = 30
  private static let typeReference: UInt8 = 37
  private static let typeGeoPoint: UInt8 = 45
  private static let typeArray: UInt8 = 50
  private static let typeVector: UInt8 = 53
  private static let typeMap: UInt8 = 55
  private static let terminatingByte: UInt8 = 2

  static func encode(_ value: FirestoreValue, descending: Bool) -> Data {
    var bytes: [UInt8] = []
    writeValue(value, into: &bytes, descending: descending)
    writeByte(terminatingByte, into: &bytes, descending: descending)
    return Data(bytes)
  }

  private static func writeByte(_ b: UInt8, into out: inout [UInt8], descending: Bool) {
    out.append(descending ? ~b : b)
  }

  private static func writeEscapedBytes(_ data: some Sequence<UInt8>, into out: inout [UInt8], descending: Bool) {
    for b in data {
      if b == 0x00 {
        writeByte(0x00, into: &out, descending: descending)
        writeByte(0xFF, into: &out, descending: descending)
      } else {
        writeByte(b, into: &out, descending: descending)
      }
    }
    writeByte(0x00, into: &out, descending: descending)
    writeByte(0x01, into: &out, descending: descending)
  }

  private static func writeSortableDouble(_ d: Double, into out: inout [UInt8], descending: Bool) {
    let normalized: Double = (d == 0.0) ? 0.0 : d
    var bits = normalized.bitPattern
    if (bits & (1 << 63)) != 0 {
      bits = ~bits
    } else {
      bits ^= (1 << 63)
    }
    var be = bits.bigEndian
    withUnsafeBytes(of: &be) { raw in
      for b in raw { writeByte(b, into: &out, descending: descending) }
    }
  }

  private static func writeSortableInt64(_ v: Int64, into out: inout [UInt8], descending: Bool) {
    // Use IEEE-754 sortable double encoding for numbers within exact double range, and exact
    // signed 64-bit tie-breaker so all numbers sort consistently with FirestoreCompare.mixedNumber.
    writeSortableDouble(Double(v), into: &out, descending: descending)
    let flipped = UInt64(bitPattern: v) ^ (1 << 63)
    var be = flipped.bigEndian
    withUnsafeBytes(of: &be) { raw in
      for b in raw { writeByte(b, into: &out, descending: descending) }
    }
  }

  private static func writeValue(_ value: FirestoreValue, into out: inout [UInt8], descending: Bool) {
    switch value {
    case .null:
      writeByte(typeNull, into: &out, descending: descending)
    case .boolean(let b):
      writeByte(typeBoolean, into: &out, descending: descending)
      writeByte(b ? 1 : 0, into: &out, descending: descending)
    case .integer(let i):
      writeByte(typeNumber, into: &out, descending: descending)
      writeSortableInt64(i, into: &out, descending: descending)
    case .double(let d):
      if d.isNaN {
        writeByte(typeNan, into: &out, descending: descending)
      } else {
        writeByte(typeNumber, into: &out, descending: descending)
        writeSortableDouble(d, into: &out, descending: descending)
        let exactInt: Int64
        if d < -9223372036854775808.0 { exactInt = Int64.min }
        else if d >= 9223372036854775808.0 { exactInt = Int64.max }
        else { exactInt = Int64(d) }
        let flipped = UInt64(bitPattern: exactInt) ^ (1 << 63)
        var be = flipped.bigEndian
        withUnsafeBytes(of: &be) { raw in
          for b in raw { writeByte(b, into: &out, descending: descending) }
        }
      }
    case .timestamp(let ts), .serverTimestamp(let ts, _):
      writeByte(typeTimestamp, into: &out, descending: descending)
      writeSortableInt64(ts.seconds, into: &out, descending: descending)
      writeSortableInt64(Int64(ts.nanoseconds), into: &out, descending: descending)
    case .string(let s):
      writeByte(typeString, into: &out, descending: descending)
      writeEscapedBytes(s.utf8, into: &out, descending: descending)
    case .bytes(let data):
      writeByte(typeBlob, into: &out, descending: descending)
      writeEscapedBytes(data, into: &out, descending: descending)
    case .reference(let ref):
      writeByte(typeReference, into: &out, descending: descending)
      writeEscapedBytes(ref.databaseID.projectID.utf8, into: &out, descending: descending)
      writeEscapedBytes(ref.databaseID.databaseID.utf8, into: &out, descending: descending)
      for seg in ref.key.path.segments {
        writeEscapedBytes(seg.utf8, into: &out, descending: descending)
      }
    case .geoPoint(let gp):
      writeByte(typeGeoPoint, into: &out, descending: descending)
      writeSortableDouble(gp.latitude, into: &out, descending: descending)
      writeSortableDouble(gp.longitude, into: &out, descending: descending)
    case .array(let arr):
      writeByte(typeArray, into: &out, descending: descending)
      for elem in arr {
        writeValue(elem, into: &out, descending: descending)
      }
      writeByte(terminatingByte, into: &out, descending: descending)
    case .vector(let vec):
      writeByte(typeVector, into: &out, descending: descending)
      writeSortableInt64(Int64(vec.values.count), into: &out, descending: descending)
      for d in vec.values {
        writeSortableDouble(d, into: &out, descending: descending)
      }
    case .map(let map):
      writeByte(typeMap, into: &out, descending: descending)
      for key in map.keys.sorted() {
        writeValue(.string(key.rawValue), into: &out, descending: descending)
        writeValue(map[key]!, into: &out, descending: descending)
      }
      writeByte(terminatingByte, into: &out, descending: descending)
    }
  }
}

/// Checks whether a `FieldIndex` satisfies a `Target` (mirrors `core/target_index_matcher.cc`).
enum TargetIndexMatcher {
  static func matches(target: Target, index: FieldIndex) -> Bool {
    let targetGroup = target.collectionGroup ?? target.path.lastSegment ?? ""
    guard FirestoreCompare.utf8Equal(targetGroup, index.collectionGroup) else { return false }
    // Avoid using partial index matching on OR composite filters.
    for f in target.filters {
      if case .or = f { return false }
    }
    let flat = target.filters.flatMap { $0.flattenedFieldFilters() }
    var eqFields: Set<FieldPath> = []
    var ineqField: FieldPath?
    var arrayContainsField: FieldPath?
    for (fp, op, _) in flat {
      switch op {
      case .equal:
        eqFields.insert(fp)
      case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
        if ineqField == nil { ineqField = fp } else if ineqField != fp { return false }
      case .arrayContains:
        if arrayContainsField == nil { arrayContainsField = fp } else if arrayContainsField != fp { return false }
      case .arrayContainsAny, .in, .notIn, .notEqual:
        return false
      }
    }

    let containsSegments = index.segments.filter { $0.kind == .contains }
    if containsSegments.count > 1 { return false }
    if let containsSeg = containsSegments.first {
      guard arrayContainsField == containsSeg.fieldPath else { return false }
    } else if arrayContainsField != nil {
      return false
    }

    let nonContainsSegments = index.segments.filter { $0.kind != .contains }
    if nonContainsSegments.isEmpty {
      // Pure array-contains index satisfies query when no equality/inequality/non-key orderBys need directional segments.
      return !containsSegments.isEmpty
        && eqFields.isEmpty
        && ineqField == nil
        && target.orderBy.allSatisfy { $0.field.isKeyFieldPath }
    }

    var segIdx = 0
    // Match leading equality fields first.
    while segIdx < nonContainsSegments.count && eqFields.contains(nonContainsSegments[segIdx].fieldPath) {
      segIdx += 1
    }
    if segIdx < eqFields.count { return false }

    // Match optional inequality field on the next directional segment if not already matched as orderBy.
    var matchedIneqAtSeg: Int? = nil
    if let ineqField, segIdx < nonContainsSegments.count, nonContainsSegments[segIdx].fieldPath == ineqField {
      matchedIneqAtSeg = segIdx
    }

    // Remaining segments must align with query orderBy prefix.
    var orderIdx = 0
    while segIdx < nonContainsSegments.count && orderIdx < target.orderBy.count {
      let ob = target.orderBy[orderIdx]
      if ob.field.isKeyFieldPath { break }
      let seg = nonContainsSegments[segIdx]
      if seg.fieldPath != ob.field { return false }
      let expectedKind: FieldIndexSegment.Kind = (ob.direction == .descending) ? .descending : .ascending
      if seg.kind != expectedKind { return false }
      segIdx += 1
      orderIdx += 1
    }
    if segIdx < nonContainsSegments.count, let ineqPos = matchedIneqAtSeg, ineqPos == segIdx {
      segIdx += 1
    }
    return segIdx == nonContainsSegments.count
  }
}
