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
//   C++:     Firestore/core/src/index/ordered_code.{h,cc}, firestore_index_value_writer.{h,cc}, index_entry.{h,cc}
//   Android: firebase-firestore/.../index/OrderedCodeWriter.java, FirestoreIndexValueWriter.java
//   Web:     packages/firestore/src/index/ordered_code_writer.ts
// Swift divergence: pure-Swift compact byte-order-preserving index encoder (`IndexByteEncoder`)
// and `TargetIndexMatcher` for SQLite `index_entries`, using fixed-width sortable big-endian
// encodings with `0x00`/`0xFF` byte escaping rather than C++'s variable-length `OrderedCode`
// format.

import Foundation

/// Compact Firestore index byte encoder mirroring `index/firestore_index_value_writer.cc`.
/// Produces big-endian, lexicographically sortable byte keys for SQLite `index_entries`
/// (supporting ascending and descending bit-inversion).
enum IndexByteEncoder {
  // Type order prefixes matching FirestoreIndexValueWriter (`firestore_index_value_writer.h`).
  private static let typeNull: UInt8 = 5
  private static let typeBoolean: UInt8 = 10
  private static let typeNan: UInt8 = 13
  private static let typeNumber: UInt8 = 15
  private static let typeTimestamp: UInt8 = 20
  private static let typeServerTimestamp: UInt8 = 23
  private static let typeString: UInt8 = 25
  private static let typeBlob: UInt8 = 30
  private static let typeReference: UInt8 = 37
  private static let typeGeoPoint: UInt8 = 45
  private static let typeArray: UInt8 = 50
  private static let typeVector: UInt8 = 53
  private static let typeMap: UInt8 = 55
  private static let typeReferenceSegment: UInt8 = 60
  private static let terminatingByte: UInt8 = 2

  // Numeric range discriminators separating doubles outside Int64 bounds from Int64 values.
  private static let numberBelowInt64Min: UInt8 = 0x00
  private static let numberInInt64Range: UInt8 = 0x01
  private static let numberAtOrAboveTwoPow63: UInt8 = 0x02

  static func encode(_ value: FirestoreValue, descending: Bool) -> Data {
    var bytes: [UInt8] = []
    writeValue(value, into: &bytes, descending: descending)
    writeByte(terminatingByte, into: &bytes, descending: descending)
    return Data(bytes)
  }

  private static func writeByte(_ b: UInt8, into out: inout [UInt8], descending: Bool) {
    out.append(descending ? ~b : b)
  }

  private static func writeBigEndianUInt64(_ value: UInt64,
                                           into out: inout [UInt8],
                                           descending: Bool) {
    for shift in stride(from: 56, through: 0, by: -8) {
      writeByte(UInt8(truncatingIfNeeded: value >> shift), into: &out, descending: descending)
    }
  }

  private static func writeBigEndianUInt32(_ value: UInt32,
                                           into out: inout [UInt8],
                                           descending: Bool) {
    for shift in stride(from: 24, through: 0, by: -8) {
      writeByte(UInt8(truncatingIfNeeded: value >> shift), into: &out, descending: descending)
    }
  }

  private static func writeSignedInt64(_ v: Int64, into out: inout [UInt8], descending: Bool) {
    let flipped = UInt64(bitPattern: v) ^ (1 << 63)
    writeBigEndianUInt64(flipped, into: &out, descending: descending)
  }

  private static func writeSignedInt32(_ v: Int32, into out: inout [UInt8], descending: Bool) {
    let flipped = UInt32(bitPattern: v) ^ (1 << 31)
    writeBigEndianUInt32(flipped, into: &out, descending: descending)
  }

  /// Escapes both `0x00` (`0x00 0xFF`) and `0xFF` (`0xFF 0x00`) with `0x00 0x01` terminator
  /// so arbitrary byte sequences preserve strict lexicographical order in ascending and descending
  /// scans.
  private static func writeEscapedBytes(_ data: some Sequence<UInt8>,
                                        into out: inout [UInt8],
                                        descending: Bool) {
    for b in data {
      if b == 0x00 {
        writeByte(0x00, into: &out, descending: descending)
        writeByte(0xFF, into: &out, descending: descending)
      } else if b == 0xFF {
        writeByte(0xFF, into: &out, descending: descending)
        writeByte(0x00, into: &out, descending: descending)
      } else {
        writeByte(b, into: &out, descending: descending)
      }
    }
    writeByte(0x00, into: &out, descending: descending)
    writeByte(0x01, into: &out, descending: descending)
  }

  private static func writeSortableDouble(_ d: Double, into out: inout [UInt8], descending: Bool) {
    let bits: UInt64
    if d.isNaN {
      // Canonicalize every NaN payload to zero so NaN sorts strictly before -Infinity
      // (whose transformed bit pattern is 0x000F_FFFF_FFFF_FFFF) and all NaNs compare equal.
      bits = 0
    } else {
      let normalized: Double = (d == 0.0) ? 0.0 : d
      let raw = normalized.bitPattern
      bits = (raw & (1 << 63)) != 0 ? ~raw : (raw ^ (1 << 63))
    }
    writeBigEndianUInt64(bits, into: &out, descending: descending)
  }

  private static func writeNumericInt64(_ v: Int64, into out: inout [UInt8], descending: Bool) {
    // Pair the sortable double with a range discriminator and exact signed 64-bit tie-breaker
    // so numbers above 2^53 and at the Int64.max / Double(2^63) boundary preserve exact mixed
    // order.
    writeSortableDouble(Double(v), into: &out, descending: descending)
    writeByte(numberInInt64Range, into: &out, descending: descending)
    writeSignedInt64(v, into: &out, descending: descending)
  }

  private static func writeNumericDouble(_ d: Double, into out: inout [UInt8], descending: Bool) {
    writeSortableDouble(d, into: &out, descending: descending)
    if d < -9_223_372_036_854_775_808.0 {
      writeByte(numberBelowInt64Min, into: &out, descending: descending)
      writeBigEndianUInt64(0, into: &out, descending: descending)
    } else if d >= 9_223_372_036_854_775_808.0 {
      writeByte(numberAtOrAboveTwoPow63, into: &out, descending: descending)
      writeBigEndianUInt64(0, into: &out, descending: descending)
    } else {
      writeByte(numberInInt64Range, into: &out, descending: descending)
      writeSignedInt64(Int64(d), into: &out, descending: descending)
    }
  }

  private static func writeValue(_ value: FirestoreValue, into out: inout [UInt8],
                                 descending: Bool) {
    switch value {
    case .null:
      writeByte(typeNull, into: &out, descending: descending)
    case let .boolean(b):
      writeByte(typeBoolean, into: &out, descending: descending)
      writeByte(b ? 1 : 0, into: &out, descending: descending)
    case let .integer(i):
      writeByte(typeNumber, into: &out, descending: descending)
      writeNumericInt64(i, into: &out, descending: descending)
    case let .double(d):
      if d.isNaN {
        writeByte(typeNan, into: &out, descending: descending)
      } else {
        writeByte(typeNumber, into: &out, descending: descending)
        writeNumericDouble(d, into: &out, descending: descending)
      }
    case let .timestamp(ts):
      writeByte(typeTimestamp, into: &out, descending: descending)
      writeSignedInt64(ts.seconds, into: &out, descending: descending)
      writeSignedInt32(ts.nanoseconds, into: &out, descending: descending)
    case let .serverTimestamp(ts, _):
      writeByte(typeServerTimestamp, into: &out, descending: descending)
      writeSignedInt64(ts.seconds, into: &out, descending: descending)
      writeSignedInt32(ts.nanoseconds, into: &out, descending: descending)
    case let .string(s):
      writeByte(typeString, into: &out, descending: descending)
      writeEscapedBytes(s.utf8, into: &out, descending: descending)
    case let .bytes(data):
      writeByte(typeBlob, into: &out, descending: descending)
      writeEscapedBytes(data, into: &out, descending: descending)
    case let .reference(ref):
      writeByte(typeReference, into: &out, descending: descending)
      writeEscapedBytes(ref.databaseID.projectID.utf8, into: &out, descending: descending)
      writeEscapedBytes(ref.databaseID.databaseID.utf8, into: &out, descending: descending)
      for seg in ref.key.path.segments {
        writeByte(typeReferenceSegment, into: &out, descending: descending)
        writeEscapedBytes(seg.utf8, into: &out, descending: descending)
      }
      writeByte(terminatingByte, into: &out, descending: descending)
    case let .geoPoint(gp):
      writeByte(typeGeoPoint, into: &out, descending: descending)
      writeSortableDouble(gp.latitude, into: &out, descending: descending)
      writeSortableDouble(gp.longitude, into: &out, descending: descending)
    case let .array(arr):
      writeByte(typeArray, into: &out, descending: descending)
      for elem in arr {
        writeValue(elem, into: &out, descending: descending)
      }
      writeByte(terminatingByte, into: &out, descending: descending)
    case let .vector(vec):
      writeByte(typeVector, into: &out, descending: descending)
      writeSignedInt64(Int64(vec.values.count), into: &out, descending: descending)
      for d in vec.values {
        writeSortableDouble(d, into: &out, descending: descending)
      }
    case let .map(map):
      if let decStr = value.decimal128String, let decNum = Decimal128Number.parse(decStr) {
        if decNum.isNaN {
          writeByte(typeNan, into: &out, descending: descending)
        } else {
          writeByte(typeNumber, into: &out, descending: descending)
          writeNumericDouble(decNum.approxDouble, into: &out, descending: descending)
        }
        return
      }
      writeByte(typeMap, into: &out, descending: descending)
      for (key, val) in map.sorted(by: { $0.key < $1.key }) {
        writeValue(.string(key.rawValue), into: &out, descending: descending)
        writeValue(val, into: &out, descending: descending)
      }
      writeByte(terminatingByte, into: &out, descending: descending)
    }
  }
}

/// Classifies how completely a composite `FieldIndex` covers a `Target`
/// (mirrors `IndexManager::IndexType` in C++/Android/Web).
enum IndexType: Sendable, Equatable {
  /// No configured index can serve the target.
  case none
  /// An index covers a prefix of the target's filters or ordering, so results must be
  /// re-filtered and sorted in memory without SQL `LIMIT` pushdown.
  case partial
  /// An index covers every filter and explicit ordering segment of the target in order.
  case full
}

/// Checks whether a `FieldIndex` satisfies a `Target` (mirrors `core/target_index_matcher.cc`).
enum TargetIndexMatcher {
  private static func containsOr(_ filter: Filter) -> Bool {
    switch filter {
    case .field:
      return false
    case .or:
      return true
    case let .and(sub):
      return sub.contains(where: containsOr)
    }
  }

  static func matches(target: Target, index: FieldIndex) -> Bool {
    indexType(target: target, index: index) != .none
  }

  private struct ExtractedTargetFilters {
    let eqFields: Set<FieldPath>
    let ineqField: FieldPath?
    let arrayContainsField: FieldPath?
  }

  private static func extractTargetFilters(from target: Target) -> ExtractedTargetFilters? {
    let flat = target.filters.flatMap { $0.flattenedFieldFilters() }
    var eqFields: Set<FieldPath> = []
    var ineqField: FieldPath?
    var arrayContainsField: FieldPath?
    for (fp, op, _) in flat {
      switch op {
      case .equal:
        eqFields.insert(fp)
      case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
        if ineqField == nil { ineqField = fp } else if ineqField != fp { return nil }
      case .arrayContains:
        if arrayContainsField == nil { arrayContainsField = fp }
        else if arrayContainsField != fp { return nil }
      case .arrayContainsAny, .in, .notIn, .notEqual:
        return nil
      }
    }
    return ExtractedTargetFilters(
      eqFields: eqFields,
      ineqField: ineqField,
      arrayContainsField: arrayContainsField
    )
  }

  private static func classifyCoverage(target: Target,
                                       filters: ExtractedTargetFilters,
                                       containsSegment: FieldIndexSegment?,
                                       matchedEqFields: Set<FieldPath>,
                                       matchedIneq: Bool,
                                       nextOrderIdx: Int) -> IndexType {
    let arrayCovered = filters.arrayContainsField == nil
      || containsSegment?.fieldPath == filters.arrayContainsField
    let eqCovered = filters.eqFields.allSatisfy { matchedEqFields.contains($0) }
    let ineqCovered = filters.ineqField == nil
      || matchedIneq
      || filters.ineqField.map { matchedEqFields.contains($0) } == true
    var orderCovered = true
    if nextOrderIdx < target.orderBy.count {
      for idx in nextOrderIdx ..< target.orderBy.count {
        let field = target.orderBy[idx].field
        if !field.isKeyFieldPath && !matchedEqFields.contains(field) {
          orderCovered = false
          break
        }
      }
    }
    return (arrayCovered && eqCovered && ineqCovered && orderCovered) ? .full : .partial
  }

  static func indexType(target: Target, index: FieldIndex) -> IndexType {
    let targetGroup = target.collectionGroup ?? target.path.lastSegment ?? ""
    guard FirestoreCompare.utf8Equal(targetGroup, index.collectionGroup) else { return .none }
    // Reject any query containing an OR node anywhere in its filter tree until DNF sub-target
    // index unioning is supported.
    if target.filters.contains(where: containsOr) {
      return .none
    }
    guard let filters = extractTargetFilters(from: target) else { return .none }

    let containsSegments = index.segments.filter { $0.kind == .contains }
    if containsSegments.count > 1 { return .none }
    if let containsSeg = containsSegments.first {
      guard filters.arrayContainsField == containsSeg.fieldPath else { return .none }
    }

    let nonContainsSegments = index.segments.filter { $0.kind != .contains }
    if nonContainsSegments.isEmpty {
      guard !containsSegments.isEmpty else { return .none }
      return classifyCoverage(
        target: target,
        filters: filters,
        containsSegment: containsSegments.first,
        matchedEqFields: [],
        matchedIneq: false,
        nextOrderIdx: 0
      )
    }

    // Reject malformed indexes that repeat the same field path across directional segments.
    var seenSegFields: Set<FieldPath> = []
    for seg in nonContainsSegments {
      guard seenSegFields.insert(seg.fieldPath).inserted else { return .none }
    }

    var matchedEqFields: Set<FieldPath> = []
    var segIdx = 0
    while segIdx < nonContainsSegments.count {
      let field = nonContainsSegments[segIdx].fieldPath
      if filters.eqFields.contains(field) && !matchedEqFields.contains(field) {
        matchedEqFields.insert(field)
        segIdx += 1
      } else {
        break
      }
    }
    // Partial equality prefix indexes are valid once all directional segments match distinct
    // equality filters, matching `TargetIndexMatcher::ServedByIndex`
    // (`target_index_matcher.cc:88`).
    if segIdx == nonContainsSegments.count {
      return classifyCoverage(
        target: target,
        filters: filters,
        containsSegment: containsSegments.first,
        matchedEqFields: matchedEqFields,
        matchedIneq: false,
        nextOrderIdx: 0
      )
    }

    var orderIdx = 0
    while orderIdx < target.orderBy.count,
          matchedEqFields.contains(target.orderBy[orderIdx].field) {
      orderIdx += 1
    }

    var matchedIneq = false
    if let ineqField = filters.ineqField, !matchedEqFields.contains(ineqField) {
      let seg = nonContainsSegments[segIdx]
      guard seg.fieldPath == ineqField,
            orderIdx < target.orderBy.count,
            target.orderBy[orderIdx].field == ineqField
      else {
        return .none
      }
      let expectedKind: FieldIndexSegment.Kind =
        (target.orderBy[orderIdx].direction == .descending) ? .descending : .ascending
      guard seg.kind == expectedKind else { return .none }
      matchedIneq = true
      orderIdx += 1
      segIdx += 1
    }

    while segIdx < nonContainsSegments.count {
      while orderIdx < target.orderBy.count,
            matchedEqFields.contains(target.orderBy[orderIdx].field) {
        orderIdx += 1
      }
      guard orderIdx < target.orderBy.count else { return .none }
      let ob = target.orderBy[orderIdx]
      if ob.field.isKeyFieldPath { return .none }
      let seg = nonContainsSegments[segIdx]
      guard seg.fieldPath == ob.field else { return .none }
      let expectedKind: FieldIndexSegment.Kind =
        (ob.direction == .descending) ? .descending : .ascending
      guard seg.kind == expectedKind else { return .none }
      segIdx += 1
      orderIdx += 1
    }
    return classifyCoverage(
      target: target,
      filters: filters,
      containsSegment: containsSegments.first,
      matchedEqFields: matchedEqFields,
      matchedIneq: matchedIneq,
      nextOrderIdx: orderIdx
    )
  }

  /// Builds a full composite `FieldIndex` definition for `target` when index auto-creation
  /// decides a full collection scan is expensive (mirrors `TargetIndexMatcher::BuildTargetIndex`).
  static func buildTargetIndex(for target: Target) -> FieldIndex? {
    let targetGroup = target.collectionGroup ?? target.path.lastSegment ?? ""
    guard !targetGroup.isEmpty else { return nil }
    if target.filters.contains(where: containsOr) {
      return nil
    }

    let flat = target.filters.flatMap { $0.flattenedFieldFilters() }
    var uniqueFields: Set<FieldPath> = []
    var ineqField: FieldPath?
    var hasArrayContains = false
    var segments: [FieldIndexSegment] = []

    for (fp, op, _) in flat {
      switch op {
      case .equal:
        if !fp.isKeyFieldPath, uniqueFields.insert(fp).inserted {
          segments.append(FieldIndexSegment(fieldPath: fp, kind: .ascending))
        }
      case .arrayContains:
        guard !hasArrayContains else { return nil }
        if !fp.isKeyFieldPath {
          hasArrayContains = true
          segments.append(FieldIndexSegment(fieldPath: fp, kind: .contains))
        }
      case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
        if ineqField == nil { ineqField = fp } else if ineqField != fp { return nil }
      case .arrayContainsAny, .in, .notIn, .notEqual:
        return nil
      }
    }

    for ob in target.orderBy {
      if ob.field.isKeyFieldPath { continue }
      if uniqueFields.insert(ob.field).inserted {
        let kind: FieldIndexSegment.Kind = (ob.direction == .descending) ? .descending : .ascending
        segments.append(FieldIndexSegment(fieldPath: ob.field, kind: kind))
      }
    }

    guard !segments.isEmpty else { return nil }
    return FieldIndex(collectionGroup: targetGroup, segments: segments)
  }
}
