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
//   C++:     Firestore/core/src/core/query.{h,cc}, order_by.{h,cc}, bound.{h,cc}
//   Android: firebase-firestore/.../core/Query.java, OrderBy.java, Bound.java
//   Web:     packages/firestore/src/core/query.ts
// Swift divergence: immutable `Sendable` value types (`OrderBy`, `Bound`, `Query`) with direct
// normalization and matching helpers.

import Foundation

public struct OrderBy: Sendable, Equatable {
  public enum Direction: String, Sendable, Equatable {
    case ascending = "asc"
    case descending = "desc"
  }

  public let field: FieldPath
  public let direction: Direction

  public init(field: FieldPath, direction: Direction = .ascending) {
    self.field = field
    self.direction = direction
  }

  public var canonicalID: String {
    "\(field.serverFormatString)\(direction.rawValue)"
  }

  public func compare(_ lhs: MutableDocument, _ rhs: MutableDocument) -> FirestoreCompare.Result {
    let raw: FirestoreCompare.Result
    if field.isKeyFieldPath {
      raw = ResourcePath.compare(lhs.key.path, rhs.key.path)
    } else {
      guard let lv = lhs.data.value(for: field), let rv = rhs.data.value(for: field) else {
        return .same
      }
      raw = FirestoreValue.compare(lv, rv)
    }
    switch direction {
    case .ascending: return raw
    case .descending:
      switch raw {
      case .ascending: return .descending
      case .same: return .same
      case .descending: return .ascending
      }
    }
  }
}

public struct Bound: Sendable, Equatable {
  public let position: [FirestoreValue]
  public let inclusive: Bool

  public init(position: [FirestoreValue], inclusive: Bool) {
    self.position = position
    self.inclusive = inclusive
  }

  /// Comma-separated canonical cursor position string matching Android `Bound.java:74`
  /// (intentionally separates components with `,` to avoid multi-field concatenation ambiguity).
  public var positionString: String {
    position.map(\.canonicalDescription).joined(separator: ",")
  }

  private func compareToDocument(_ orderBys: [OrderBy],
                                 _ doc: MutableDocument) -> FirestoreCompare.Result? {
    for i in 0 ..< min(position.count, orderBys.count) {
      let ob = orderBys[i]
      let boundVal = position[i]
      let cmp: FirestoreCompare.Result
      if ob.field.isKeyFieldPath {
        if case let .reference(ref) = boundVal {
          cmp = ResourcePath.compare(ref.key.path, doc.key.path)
        } else if case let .string(s) = boundVal {
          cmp = ResourcePath.compare(ResourcePath(canonical: s), doc.key.path)
        } else {
          cmp = .same
        }
      } else {
        guard let docVal = doc.data.value(for: ob.field) else {
          return nil
        }
        cmp = FirestoreValue.compare(boundVal, docVal)
      }
      if cmp != .same {
        switch ob.direction {
        case .ascending: return cmp
        case .descending: return cmp == .ascending ? .descending : .ascending
        }
      }
    }
    return .same
  }

  public func sortsBeforeDocument(_ orderBys: [OrderBy], _ doc: MutableDocument) -> Bool {
    guard let cmp = compareToDocument(orderBys, doc) else { return false }
    return inclusive ? (cmp == .ascending || cmp == .same) : (cmp == .ascending)
  }

  public func sortsAfterDocument(_ orderBys: [OrderBy], _ doc: MutableDocument) -> Bool {
    guard let cmp = compareToDocument(orderBys, doc) else { return false }
    return inclusive ? (cmp == .descending || cmp == .same) : (cmp == .descending)
  }
}

public struct Query: Sendable, Equatable, Hashable {
  public enum LimitType: String, Sendable, Equatable, Hashable {
    case first
    case last
  }

  public let path: ResourcePath
  public let collectionGroup: String?
  public let filters: [Filter]
  public let orderBy: [OrderBy]
  public let limit: Int?
  public let limitType: LimitType
  public let startAt: Bound?
  public let endAt: Bound?
  private let cachedNormalizedOrderBys: [OrderBy]

  public init(path: ResourcePath = ResourcePath([]),
              collectionGroup: String? = nil,
              filters: [Filter] = [],
              orderBy: [OrderBy] = [],
              limit: Int? = nil,
              limitType: LimitType = .first,
              startAt: Bound? = nil,
              endAt: Bound? = nil) {
    self.path = path
    self.collectionGroup = collectionGroup
    self.filters = filters
    self.orderBy = orderBy
    self.limit = limit
    self.limitType = limitType
    self.startAt = startAt
    self.endAt = endAt
    cachedNormalizedOrderBys = Self.computeNormalizedOrderBys(orderBy: orderBy, filters: filters)
  }

  public var isDocumentQuery: Bool {
    collectionGroup == nil && DocumentKey.isDocumentKey(path) && filters.isEmpty
  }

  /// Mirrors `Query::operator==` (`query.cc:340-343`), comparing normalized target identity and
  /// limit type (ignoring `limitType` when no limit is configured).
  public static func == (lhs: Query, rhs: Query) -> Bool {
    let lhsLimitType: LimitType = lhs.limit == nil ? .first : lhs.limitType
    let rhsLimitType: LimitType = rhs.limit == nil ? .first : rhs.limitType
    return lhsLimitType == rhsLimitType && lhs.toTarget() == rhs.toTarget()
  }

  public func hash(into hasher: inout Hasher) {
    let effectiveLimitType: LimitType = limit == nil ? .first : limitType
    hasher.combine(effectiveLimitType)
    hasher.combine(toTarget())
  }

  /// Mirrors `Query::CalculateNormalizedOrderBys` (`query.cc:96-132`), cached once at `init`.
  public func normalizedOrderBys() -> [OrderBy] {
    cachedNormalizedOrderBys
  }

  private static func computeNormalizedOrderBys(orderBy: [OrderBy],
                                                filters: [Filter]) -> [OrderBy] {
    var result = orderBy
    var seen = Set(orderBy.map(\.field))
    let lastDir = orderBy.last?.direction ?? .ascending

    var inequalityFields: Set<FieldPath> = []
    for f in filters {
      for (fp, op, _) in f.flattenedFieldFilters() where op.isInequality {
        inequalityFields.insert(fp)
      }
    }
    for fp in inequalityFields.sorted() {
      if !seen.contains(fp) && !fp.isKeyFieldPath {
        result.append(OrderBy(field: fp, direction: lastDir))
        seen.insert(fp)
      }
    }
    if !seen.contains(.keyFieldPath) {
      result.append(OrderBy(field: .keyFieldPath, direction: lastDir))
    }
    return result
  }

  /// Mirrors `Query::ToTarget` (`query.cc:307-334`).
  public func toTarget() -> Target {
    toTarget(orderBys: normalizedOrderBys())
  }

  private func toTarget(orderBys: [OrderBy]) -> Target {
    if limit != nil && limitType == .last {
      let flippedOrders = orderBys.map {
        OrderBy(field: $0.field, direction: $0.direction == .descending ? .ascending : .descending)
      }
      let newStartAt = endAt.map { Bound(position: $0.position, inclusive: $0.inclusive) }
      let newEndAt = startAt.map { Bound(position: $0.position, inclusive: $0.inclusive) }
      return Target(
        path: path,
        collectionGroup: collectionGroup,
        filters: filters,
        orderBy: flippedOrders,
        limit: limit,
        startAt: newStartAt,
        endAt: newEndAt
      )
    }
    return Target(
      path: path,
      collectionGroup: collectionGroup,
      filters: filters,
      orderBy: orderBys,
      limit: limit,
      startAt: startAt,
      endAt: endAt
    )
  }

  /// Mirrors `Query::CanonicalId` (`query.cc:283-289`).
  public var canonicalID: String {
    let targetCID = toTarget().canonicalID
    if limit != nil {
      return "\(targetCID)|lt:\(limitType == .last ? "l" : "f")"
    }
    return targetCID
  }

  public func matchesPathAndCollectionGroup(_ key: DocumentKey) -> Bool {
    if let cg = collectionGroup {
      guard FirestoreCompare.utf8Equal(key.collectionGroup, cg) else { return false }
      if path.segments.isEmpty { return true }
      guard key.path.segments.count > path.segments.count else { return false }
      for i in 0 ..< path.segments.count {
        if !FirestoreCompare.utf8Equal(key.path.segments[i], path.segments[i]) {
          return false
        }
      }
      return true
    } else if DocumentKey.isDocumentKey(path) {
      return key.path == path
    } else {
      return key.collectionPath == path
    }
  }

  public func matchesOrderBy(_ doc: MutableDocument) -> Bool {
    for ob in cachedNormalizedOrderBys {
      if !ob.field.isKeyFieldPath && doc.data.value(for: ob.field) == nil {
        return false
      }
    }
    return true
  }

  public func matchesBounds(_ doc: MutableDocument) -> Bool {
    if startAt == nil && endAt == nil {
      return true
    }
    if let startAt, !startAt.sortsBeforeDocument(cachedNormalizedOrderBys, doc) {
      return false
    }
    if let endAt, !endAt.sortsAfterDocument(cachedNormalizedOrderBys, doc) {
      return false
    }
    return true
  }

  public func matches(_ doc: MutableDocument) -> Bool {
    guard doc.isFoundDocument else { return false }
    guard matchesPathAndCollectionGroup(doc.key) else { return false }
    guard matchesOrderBy(doc) else { return false }
    for f in filters {
      if !f.matches(doc) { return false }
    }
    guard matchesBounds(doc) else { return false }
    return true
  }

  public func compare(_ lhs: MutableDocument, _ rhs: MutableDocument) -> FirestoreCompare.Result {
    for ob in cachedNormalizedOrderBys {
      let cmp = ob.compare(lhs, rhs)
      if cmp != .same { return cmp }
    }
    return .same
  }
}

extension Query {
  /// Converts this query to an aggregation target mirroring `Query::CalculateAggregateTarget`
  /// (`core/query.cc:303-334`). Explicit order-bys are preserved without adding the implicit
  /// `__name__` tiebreaker, while `limitType == .last` reverses order-by directions and swaps
  /// `startAt` and `endAt` to match `Query.toTarget()`.
  func toAggregateTarget() -> Target {
    if limit != nil && limitType == .last {
      let flippedOrders = orderBy.map {
        OrderBy(field: $0.field, direction: $0.direction == .descending ? .ascending : .descending)
      }
      let newStartAt = endAt.map { Bound(position: $0.position, inclusive: $0.inclusive) }
      let newEndAt = startAt.map { Bound(position: $0.position, inclusive: $0.inclusive) }
      return Target(
        path: path,
        collectionGroup: collectionGroup,
        filters: filters,
        orderBy: flippedOrders,
        limit: limit,
        startAt: newStartAt,
        endAt: newEndAt
      )
    }
    return Target(
      path: path,
      collectionGroup: collectionGroup,
      filters: filters,
      orderBy: orderBy,
      limit: limit,
      startAt: startAt,
      endAt: endAt
    )
  }
}
