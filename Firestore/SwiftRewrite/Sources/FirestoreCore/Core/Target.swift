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

import Foundation

/// Immutable normalized query target.
public struct Target: Sendable, Equatable, Hashable {
  public let path: ResourcePath
  public let collectionGroup: String?
  public let filters: [Filter]
  public let orderBy: [OrderBy]
  public let limit: Int?
  public let startAt: Bound?
  public let endAt: Bound?

  public init(path: ResourcePath,
              collectionGroup: String? = nil,
              filters: [Filter] = [],
              orderBy: [OrderBy] = [],
              limit: Int? = nil,
              startAt: Bound? = nil,
              endAt: Bound? = nil) {
    self.path = path
    self.collectionGroup = collectionGroup
    self.filters = filters
    self.orderBy = orderBy
    self.limit = limit
    self.startAt = startAt
    self.endAt = endAt
  }

  public var isDocumentQuery: Bool {
    collectionGroup == nil && DocumentKey.isDocumentKey(path) && filters.isEmpty
  }

  public var canonicalID: String {
    var out = path.canonicalString
    if let cg = collectionGroup {
      out += "|cg:\(cg)"
    }
    out += "|f:"
    for f in filters {
      out += f.canonicalID
    }
    out += "|ob:"
    for ob in orderBy {
      out += ob.canonicalID
    }
    if let limit {
      out += "|l:\(limit)"
    }
    if let startAt {
      out += startAt.inclusive ? "|lb:b:" : "|lb:a:"
      out += startAt.positionString
    }
    if let endAt {
      out += endAt.inclusive ? "|ub:a:" : "|ub:b:"
      out += endAt.positionString
    }
    return out
  }

  public static func == (lhs: Target, rhs: Target) -> Bool {
    let cgEqual: Bool
    switch (lhs.collectionGroup, rhs.collectionGroup) {
    case (nil, nil):
      cgEqual = true
    case let (a?, b?):
      cgEqual = FirestoreCompare.utf8Equal(a, b)
    default:
      cgEqual = false
    }
    return cgEqual
      && lhs.path == rhs.path
      && lhs.filters == rhs.filters
      && lhs.orderBy == rhs.orderBy
      && lhs.limit == rhs.limit
      && lhs.startAt == rhs.startAt
      && lhs.endAt == rhs.endAt
  }

  public func hash(into hasher: inout Hasher) {
    FirestoreCompare.hashUTF8(canonicalID, into: &hasher)
  }
}

/// Sentinel-capable bound element used by `Target` and `SQLiteIndexManager` to encode lower and
/// upper scan bounds for composite indexes without adding synthetic cases to `FirestoreValue`.
enum IndexBoundValue: Equatable {
  case internalMin
  case minKey
  case value(FirestoreValue)
  case maxKey
  case internalMax

  private static let minTimestampValue = FirestoreValue.timestamp(
    Timestamp(seconds: Int64.min, nanoseconds: 0)
  )
  private static let minServerTimestampValue = FirestoreValue.serverTimestamp(
    localWriteTime: Timestamp(seconds: Int64.min, nanoseconds: 0),
    previousValue: nil
  )
  private static let minReferenceValue = FirestoreValue.reference(
    DocumentReferenceValue(
      databaseID: DatabaseID(projectID: "", databaseID: ""),
      key: DocumentKey(path: ResourcePath([]))
    )
  )
  private static let minGeoPointValue = FirestoreValue.geoPoint(
    GeoPoint(latitude: -90.0, longitude: -180.0)
  )
  private static let minBsonTimestampValue = FirestoreValue.bsonTimestamp(seconds: 0, increment: 0)
  private static let minBsonObjectIdValue = FirestoreValue.bsonObjectId("")
  private static let minRegexValue = FirestoreValue.regex(pattern: "", options: "")
  private static let minVectorValue = FirestoreValue.vector(VectorValue([]))

  private var asFirestoreValue: FirestoreValue? {
    switch self {
    case .internalMin: return nil
    case .minKey: return .minKey()
    case let .value(v): return v
    case .maxKey: return .maxKey()
    case .internalMax: return .internalMax
    }
  }

  /// Compares two bound values in canonical 18-rank Firestore ascending order.
  static func compare(_ lhs: IndexBoundValue, _ rhs: IndexBoundValue) -> FirestoreCompare.Result {
    switch (lhs.asFirestoreValue, rhs.asFirestoreValue) {
    case (nil, nil): return .same
    case (nil, _?): return .ascending
    case (_?, nil): return .descending
    case let (a?, b?): return FirestoreValue.compare(a, b)
    }
  }

  /// Smallest value in the same 18-rank Firestore type category as `value` (inclusive),
  /// matching Firestore C++ `value_util.cc:GetLowerBound`.
  static func typeLowerBound(for value: FirestoreValue) -> IndexBoundValue {
    switch value.typeOrderRank {
    case .null:
      return .value(.null)
    case .minKey:
      return .minKey
    case .boolean:
      return .value(.boolean(false))
    case .number:
      return .value(.double(.nan))
    case .timestamp:
      return .value(minTimestampValue)
    case .bsonTimestamp:
      return .value(minBsonTimestampValue)
    case .serverTimestamp:
      return .value(minServerTimestampValue)
    case .string:
      return .value(.string(""))
    case .blob:
      return .value(.bytes(Data()))
    case .reference:
      return .value(minReferenceValue)
    case .bsonObjectId:
      return .value(minBsonObjectIdValue)
    case .geoPoint:
      return .value(minGeoPointValue)
    case .regex:
      return .value(minRegexValue)
    case .array:
      return .value(.array([]))
    case .vector:
      return .value(minVectorValue)
    case .map:
      return .value(.map([:]))
    case .maxKey:
      return .maxKey
    case .internalMax:
      return .internalMax
    }
  }

  /// Exclusive upper bound for the 18-rank Firestore type category of `value` (smallest value of
  /// the next type category), matching Firestore C++ `value_util.cc:GetUpperBound`.
  static func typeUpperBound(for value: FirestoreValue) -> IndexBoundValue {
    switch value.typeOrderRank {
    case .null:
      return .minKey
    case .minKey:
      return .value(.boolean(false))
    case .boolean:
      return .value(.double(.nan))
    case .number:
      return .value(minTimestampValue)
    case .timestamp:
      return .value(minBsonTimestampValue)
    case .bsonTimestamp, .serverTimestamp:
      return .value(.string(""))
    case .string:
      return .value(.bytes(Data()))
    case .blob:
      return .value(minReferenceValue)
    case .reference:
      return .value(minBsonObjectIdValue)
    case .bsonObjectId:
      return .value(minGeoPointValue)
    case .geoPoint:
      return .value(minRegexValue)
    case .regex:
      return .value(.array([]))
    case .array:
      return .value(minVectorValue)
    case .vector:
      return .value(.map([:]))
    case .map:
      return .maxKey
    case .maxKey, .internalMax:
      return .internalMax
    }
  }
}

/// Multi-segment composite index scan bound produced by `Target.lowerBound(for:)` and
/// `Target.upperBound(for:)`.
struct IndexBound: Equatable {
  let values: [IndexBoundValue]
  let inclusive: Bool
}

extension Target {
  /// Expands any composite `OR`/`AND` filters into disjunctive normal form (DNF) sub-targets
  /// mirroring Android `LogicUtils.getDnfTerms` and `SQLiteIndexManager.getSubTargets`.
  func subTargets() -> [Target] {
    if filters.isEmpty {
      return [self]
    }
    let dnf = Self.computeDnfTerms(for: .and(filters))
    guard !dnf.isEmpty else { return [self] }
    return dnf.map { termFilters in
      Target(
        path: path,
        collectionGroup: collectionGroup,
        filters: termFilters,
        orderBy: orderBy,
        limit: limit,
        startAt: startAt,
        endAt: endAt
      )
    }
  }

  /// Number of explicit segments a full composite index requires for a conjunctive target.
  var segmentCount: Int {
    var fields: Set<FieldPath> = []
    var hasArraySegment = false
    for filter in filters {
      for (fp, op, _) in filter.flattenedFieldFilters() {
        if fp.isKeyFieldPath { continue }
        if op == .arrayContains || op == .arrayContainsAny {
          hasArraySegment = true
        } else {
          fields.insert(fp)
        }
      }
    }
    for ob in orderBy where !ob.field.isKeyFieldPath {
      fields.insert(ob.field)
    }
    return fields.count + (hasArraySegment ? 1 : 0)
  }

  /// Direction of the implicit or explicit `__name__` tie-breaker order.
  var keyOrder: OrderBy.Direction {
    orderBy.last?.direction ?? .ascending
  }

  /// Returns the array element values required by `.arrayContains` or `.arrayContainsAny` on the
  /// index's `.contains` segment, or `nil` if the index has no `.contains` segment or no matching
  /// array filter exists.
  func arrayValues(for index: FieldIndex) -> [FirestoreValue]? {
    guard let arraySeg = index.segments.first(where: { $0.kind == .contains }) else {
      return nil
    }
    for (fp, op, rhs) in conjunctiveFieldFilters() where fp == arraySeg.fieldPath {
      switch op {
      case .arrayContains:
        return [rhs]
      case .arrayContainsAny:
        if case let .array(elems) = rhs {
          return elems
        }
        return []
      default:
        continue
      }
    }
    return nil
  }

  /// Returns the equality-prefix + `!=`/`not-in` suffix values for `index`'s directional segments,
  /// or `nil` if no `!=`/`not-in` filter applies to `index`.
  func notInValues(for index: FieldIndex) -> [(fieldPath: FieldPath, value: FirestoreValue)]? {
    let flat = conjunctiveFieldFilters()
    var result: [(FieldPath, FirestoreValue)] = []
    for seg in index.segments where seg.kind != .contains {
      for (fp, op, rhs) in flat where fp == seg.fieldPath {
        switch op {
        case .equal, .in:
          result.append((fp, rhs))
        case .notEqual, .notIn:
          result.append((fp, rhs))
          return result
        default:
          continue
        }
      }
    }
    return nil
  }

  /// Computes the composite index lower scan bound across `index`'s directional segments,
  /// incorporating filters and `startAt` cursor bounds.
  func lowerBound(for index: FieldIndex) -> IndexBound {
    let dirSegments = index.segments.filter { $0.kind != .contains }
    var values: [IndexBoundValue] = []
    values.reserveCapacity(dirSegments.count)
    var inclusive = true
    var tightExclusivePrefix = false

    for seg in dirSegments {
      if tightExclusivePrefix {
        // Once an earlier segment has a strict exclusive bound, fill unconstrained suffix
        // segments with the maximum byte value for that segment's direction so rows matching
        // the excluded prefix are skipped by `>`.
        values.append(seg.kind == .ascending ? .internalMax : .internalMin)
        continue
      }
      let (segVal, segInc) = seg.kind == .ascending
        ? ascendingBound(for: seg, cursor: startAt)
        : descendingBound(for: seg, cursor: startAt)
      values.append(segVal)
      if !segInc {
        inclusive = false
        if !hasFieldFilterOrCursor(on: seg.fieldPath, cursor: startAt) {
          // Should not happen when segInc is false, keep scanning.
        } else {
          tightExclusivePrefix = true
        }
      }
    }
    return IndexBound(values: values, inclusive: inclusive)
  }

  /// Computes the composite index upper scan bound across `index`'s directional segments,
  /// incorporating filters and `endAt` cursor bounds.
  func upperBound(for index: FieldIndex) -> IndexBound {
    let dirSegments = index.segments.filter { $0.kind != .contains }
    var values: [IndexBoundValue] = []
    values.reserveCapacity(dirSegments.count)
    var inclusive = true
    var tightExclusivePrefix = false

    for seg in dirSegments {
      if tightExclusivePrefix {
        // Once an earlier segment has a strict exclusive upper bound, fill unconstrained suffix
        // segments with the minimum byte value for that segment's direction so rows matching
        // the excluded prefix are skipped by `<`.
        values.append(seg.kind == .ascending ? .internalMin : .internalMax)
        continue
      }
      let (segVal, segInc) = seg.kind == .ascending
        ? descendingBound(for: seg, cursor: endAt)
        : ascendingBound(for: seg, cursor: endAt)
      values.append(segVal)
      if !segInc {
        inclusive = false
        tightExclusivePrefix = true
      }
    }
    return IndexBound(values: values, inclusive: inclusive)
  }

  func conjunctiveFieldFilters() -> [(FieldPath, FilterOperator, FirestoreValue)] {
    filters.flatMap { $0.flattenedFieldFilters() }
  }

  private func hasFieldFilterOrCursor(on fieldPath: FieldPath, cursor: Bound?) -> Bool {
    if conjunctiveFieldFilters().contains(where: { $0.0 == fieldPath }) {
      return true
    }
    if let cursor {
      for i in 0 ..< min(orderBy.count, cursor.position.count)
        where orderBy[i].field == fieldPath {
        return true
      }
    }
    return false
  }

  private func ascendingBound(for segment: FieldIndexSegment,
                              cursor: Bound?) -> (IndexBoundValue, Bool) {
    var segValue: IndexBoundValue = .internalMin
    var segInclusive = true

    for (fp, op, rhs) in conjunctiveFieldFilters() where fp == segment.fieldPath {
      var filterVal: IndexBoundValue = .internalMin
      var filterInc = true
      switch op {
      case .lessThan, .lessThanOrEqual:
        filterVal = IndexBoundValue.typeLowerBound(for: rhs)
      case .equal, .in, .greaterThanOrEqual:
        filterVal = .value(rhs)
      case .greaterThan:
        filterVal = .value(rhs)
        filterInc = false
      case .notEqual, .notIn:
        filterVal = .minKey
      case .arrayContains, .arrayContainsAny:
        continue
      }
      if Self.lowerBoundLess(segValue, segInclusive, filterVal, filterInc) {
        segValue = filterVal
        segInclusive = filterInc
      }
    }

    if let cursor {
      for i in 0 ..< min(orderBy.count, cursor.position.count)
        where orderBy[i].field == segment.fieldPath {
        let cursorVal: IndexBoundValue = .value(cursor.position[i])
        if Self.lowerBoundLess(segValue, segInclusive, cursorVal, cursor.inclusive) {
          segValue = cursorVal
          segInclusive = cursor.inclusive
        }
        break
      }
    }
    return (segValue, segInclusive)
  }

  private func descendingBound(for segment: FieldIndexSegment,
                               cursor: Bound?) -> (IndexBoundValue, Bool) {
    var segValue: IndexBoundValue = .internalMax
    var segInclusive = true

    for (fp, op, rhs) in conjunctiveFieldFilters() where fp == segment.fieldPath {
      var filterVal: IndexBoundValue = .internalMax
      var filterInc = true
      switch op {
      case .greaterThan, .greaterThanOrEqual:
        filterVal = IndexBoundValue.typeUpperBound(for: rhs)
        filterInc = (rhs.typeOrderRank == .internalMax)
      case .equal, .in, .lessThanOrEqual:
        filterVal = .value(rhs)
      case .lessThan:
        filterVal = .value(rhs)
        filterInc = false
      case .notEqual, .notIn:
        filterVal = .internalMax
      case .arrayContains, .arrayContainsAny:
        continue
      }
      if Self.upperBoundGreater(segValue, segInclusive, filterVal, filterInc) {
        segValue = filterVal
        segInclusive = filterInc
      }
    }

    if let cursor {
      for i in 0 ..< min(orderBy.count, cursor.position.count)
        where orderBy[i].field == segment.fieldPath {
        let cursorVal: IndexBoundValue = .value(cursor.position[i])
        if Self.upperBoundGreater(segValue, segInclusive, cursorVal, cursor.inclusive) {
          segValue = cursorVal
          segInclusive = cursor.inclusive
        }
        break
      }
    }
    return (segValue, segInclusive)
  }

  /// Returns `true` when lower bound `(v1, i1)` is looser (smaller) than `(v2, i2)`.
  private static func lowerBoundLess(_ v1: IndexBoundValue, _ i1: Bool,
                                     _ v2: IndexBoundValue, _ i2: Bool) -> Bool {
    let cmp = IndexBoundValue.compare(v1, v2)
    if cmp != .same { return cmp == .ascending }
    return i1 && !i2
  }

  /// Returns `true` when upper bound `(v1, i1)` is looser (larger) than `(v2, i2)`.
  private static func upperBoundGreater(_ v1: IndexBoundValue, _ i1: Bool,
                                        _ v2: IndexBoundValue, _ i2: Bool) -> Bool {
    let cmp = IndexBoundValue.compare(v1, v2)
    if cmp != .same { return cmp == .descending }
    return i1 && !i2
  }

  private static func computeDnfTerms(for filter: Filter) -> [[Filter]] {
    switch filter {
    case .field:
      return [[filter]]
    case let .or(children):
      return children.flatMap { computeDnfTerms(for: $0) }
    case let .and(children):
      var acc: [[Filter]] = [[]]
      for child in children {
        let childTerms = computeDnfTerms(for: child)
        if childTerms.isEmpty { continue }
        var next: [[Filter]] = []
        next.reserveCapacity(acc.count * childTerms.count)
        for lhs in acc {
          for rhs in childTerms {
            next.append(lhs + rhs)
          }
        }
        acc = next
      }
      return acc
    }
  }
}

extension FirestoreValue {
  private static let lowercaseHexDigits: [UInt8] = Array("0123456789abcdef".utf8)

  private static func hexEncode(_ data: Data) -> String {
    guard !data.isEmpty else { return "" }
    var out = [UInt8]()
    out.reserveCapacity(data.count * 2)
    for byte in data {
      out.append(lowercaseHexDigits[Int(byte >> 4)])
      out.append(lowercaseHexDigits[Int(byte & 0x0F)])
    }
    return String(decoding: out, as: UTF8.self)
  }

  private static func canonicalDouble(_ value: Double) -> String {
    if value.isNaN { return "NaN" }
    if value.isInfinite { return value < 0 ? "-Infinity" : "Infinity" }
    let normalized = value == 0.0 ? 0.0 : value
    return String(normalized)
  }

  /// Canonical string description of a `FirestoreValue` for target identifiers.
  public var canonicalDescription: String {
    switch self {
    case .null: return "null"
    case let .boolean(b): return b ? "true" : "false"
    case let .integer(i): return String(i)
    case let .double(d):
      return Self.canonicalDouble(d)
    case let .timestamp(ts):
      return "time(\(ts.seconds),\(ts.nanoseconds))"
    case let .serverTimestamp(ts, _):
      return "time(\(ts.seconds),\(ts.nanoseconds))"
    case let .string(s): return s
    case let .bytes(b):
      return Self.hexEncode(b)
    case let .reference(r):
      return r.key.canonicalString
    case let .geoPoint(g):
      return "geo(\(Self.canonicalDouble(g.latitude)),\(Self.canonicalDouble(g.longitude)))"
    case let .array(arr):
      return "[\(arr.map(\.canonicalDescription).joined(separator: ","))]"
    case let .vector(v):
      let vals = v.values.map { Self.canonicalDouble($0) }.joined(separator: ",")
      return "{__type__:__vector__,value:[\(vals)]}"
    case let .map(m):
      if let quad = decimal128Quadruple {
        return "decimal128(\(quad.canonicalString))"
      }
      let inner = m.sorted { $0.key < $1.key }
        .map { "\($0.key.rawValue):\($0.value.canonicalDescription)" }
        .joined(separator: ",")
      return "{\(inner)}"
    }
  }
}
