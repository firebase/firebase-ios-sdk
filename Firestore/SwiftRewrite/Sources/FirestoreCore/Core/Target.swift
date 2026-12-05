import Foundation

/// Immutable normalized query target mirroring `firebase-ios-sdk/Firestore/core/src/core/target.cc`.
public struct Target: Sendable, Equatable, Hashable {
  public let path: ResourcePath
  public let collectionGroup: String?
  public let filters: [Filter]
  public let orderBy: [OrderBy]
  public let limit: Int?
  public let startAt: Bound?
  public let endAt: Bound?

  public init(
    path: ResourcePath,
    collectionGroup: String? = nil,
    filters: [Filter] = [],
    orderBy: [OrderBy] = [],
    limit: Int? = nil,
    startAt: Bound? = nil,
    endAt: Bound? = nil
  ) {
    self.path = path
    self.collectionGroup = collectionGroup
    self.filters = filters
    self.orderBy = orderBy
    self.limit = limit
    self.startAt = startAt
    self.endAt = endAt
  }

  public var isDocumentQuery: Bool {
    collectionGroup == nil && path.segments.count % 2 == 0 && !path.segments.isEmpty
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

  public func hash(into hasher: inout Hasher) {
    FirestoreCompare.hashUTF8(canonicalID, into: &hasher)
  }
}

extension FilterOperator {
  public var canonicalName: String {
    switch self {
    case .arrayContains: return "array_contains"
    default: return rawValue
    }
  }

  public var isInequality: Bool {
    switch self {
    case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual, .notEqual, .notIn:
      return true
    case .equal, .arrayContains, .in, .arrayContainsAny:
      return false
    }
  }
}

extension Filter {
  public func flattenedFieldFilters() -> [(FieldPath, FilterOperator, FirestoreValue)] {
    switch self {
    case .field(let fp, let op, let val):
      return [(fp, op, val)]
    case .and(let sub), .or(let sub):
      return sub.flatMap { $0.flattenedFieldFilters() }
    }
  }

  public var canonicalID: String {
    switch self {
    case .field(let fp, let op, let val):
      return "\(fp.serverFormatString)\(op.canonicalName)\(val.canonicalDescription)"
    case .and(let sub):
      return "and(\(sub.map(\.canonicalID).joined(separator: ",")))"
    case .or(let sub):
      return "or(\(sub.map(\.canonicalID).joined(separator: ",")))"
    }
  }

  public func matches(_ doc: MutableDocument) -> Bool {
    switch self {
    case .and(let sub):
      return sub.allSatisfy { $0.matches(doc) }
    case .or(let sub):
      return sub.contains { $0.matches(doc) }
    case .field(let fieldPath, let op, let rhs):
      return Self.matchesFieldFilter(doc: doc, fieldPath: fieldPath, op: op, rhs: rhs)
    }
  }

  private static func matchesFieldFilter(
    doc: MutableDocument,
    fieldPath: FieldPath,
    op: FilterOperator,
    rhs: FirestoreValue
  ) -> Bool {
    let fieldValue: FirestoreValue
    if fieldPath.isKeyFieldPath {
      // Compare against DocumentKey directly for __name__ filters.
      return matchesKeyFilter(key: doc.key, op: op, rhs: rhs)
    } else {
      guard let v = doc.data.value(for: fieldPath) else {
        return false
      }
      fieldValue = v
    }

    switch op {
    case .equal:
      return FirestoreValue.compare(fieldValue, rhs) == .same
    case .notEqual:
      // In Firestore, != does not match null unless comparing to null; matching C++ FieldFilter::Matches:
      // Returns true if field exists and compare != .same (note: null != x is false for non-null x!).
      if case .null = fieldValue {
        if case .null = rhs { return false }
        return false
      }
      return FirestoreValue.compare(fieldValue, rhs) != .same
    case .lessThan:
      return sameTypeOrderCompare(fieldValue, rhs) == .ascending
    case .lessThanOrEqual:
      let c = sameTypeOrderCompare(fieldValue, rhs)
      return c == .ascending || c == .same
    case .greaterThan:
      return sameTypeOrderCompare(fieldValue, rhs) == .descending
    case .greaterThanOrEqual:
      let c = sameTypeOrderCompare(fieldValue, rhs)
      return c == .descending || c == .same
    case .arrayContains:
      guard case .array(let arr) = fieldValue else { return false }
      return arr.contains { FirestoreValue.compare($0, rhs) == .same }
    case .in:
      guard case .array(let arr) = rhs else { return false }
      return arr.contains { FirestoreValue.compare(fieldValue, $0) == .same }
    case .notIn:
      guard case .array(let arr) = rhs else { return false }
      // Mirrors not_in_filter.cc:43: `not-in` with `null` in the array never matches any document.
      if arr.contains(where: { if case .null = $0 { return true }; return false }) { return false }
      if case .null = fieldValue { return false }
      return !arr.contains { FirestoreValue.compare(fieldValue, $0) == .same }
    case .arrayContainsAny:
      guard case .array(let arr) = fieldValue, case .array(let targets) = rhs else { return false }
      return arr.contains { elem in targets.contains { FirestoreValue.compare(elem, $0) == .same } }
    }
  }

  private static func sameTypeOrderCompare(_ lhs: FirestoreValue, _ rhs: FirestoreValue) -> FirestoreCompare.Result? {
    // Matches C++ FieldFilter: range comparisons (<, <=, >, >=) only match values of the same TypeOrder
    // (and never match NaN against non-NaN numbers).
    guard lhs.typeOrder == rhs.typeOrder else { return nil }
    if case .double(let d) = lhs, d.isNaN { return nil }
    if case .double(let d) = rhs, d.isNaN { return nil }
    return FirestoreValue.compare(lhs, rhs)
  }

  private static func matchesKeyFilter(
    key: DocumentKey,
    op: FilterOperator,
    rhs: FirestoreValue
  ) -> Bool {
    switch op {
    case .in:
      guard case .array(let arr) = rhs else { return false }
      return arr.contains { elem in
        if case .reference(let ref) = elem { return ref.key == key }
        return false
      }
    case .notIn:
      guard case .array(let arr) = rhs else { return false }
      return !arr.contains { elem in
        if case .reference(let ref) = elem { return ref.key == key }
        return false
      }
    default:
      guard case .reference(let ref) = rhs else { return false }
      let cmp = ResourcePath.compare(key.path, ref.key.path)
      switch op {
      case .equal: return cmp == .same
      case .notEqual: return cmp != .same
      case .lessThan: return cmp == .ascending
      case .lessThanOrEqual: return cmp == .ascending || cmp == .same
      case .greaterThan: return cmp == .descending
      case .greaterThanOrEqual: return cmp == .descending || cmp == .same
      default: return false
      }
    }
  }
}

extension OrderBy {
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

extension Bound {
  public var positionString: String {
    position.map(\.canonicalDescription).joined(separator: ",")
  }

  private func compareToDocument(_ orderBys: [OrderBy], _ doc: MutableDocument) -> FirestoreCompare.Result {
    for i in 0..<min(position.count, orderBys.count) {
      let ob = orderBys[i]
      let boundVal = position[i]
      let cmp: FirestoreCompare.Result
      if ob.field.isKeyFieldPath {
        if case .reference(let ref) = boundVal {
          cmp = ResourcePath.compare(ref.key.path, doc.key.path)
        } else if case .string(let s) = boundVal {
          cmp = ResourcePath.compare(ResourcePath(canonical: s), doc.key.path)
        } else {
          cmp = .same
        }
      } else {
        guard let docVal = doc.data.value(for: ob.field) else {
          return .descending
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
    let cmp = compareToDocument(orderBys, doc)
    return inclusive ? (cmp == .ascending || cmp == .same) : (cmp == .ascending)
  }

  public func sortsAfterDocument(_ orderBys: [OrderBy], _ doc: MutableDocument) -> Bool {
    let cmp = compareToDocument(orderBys, doc)
    return inclusive ? (cmp == .descending || cmp == .same) : (cmp == .descending)
  }
}

extension FirestoreValue {
  /// Canonical description string matching C++ `CanonicalId(google_firestore_v1_Value)` in `value_util.cc`.
  public var canonicalDescription: String {
    switch self {
    case .null: return "null"
    case .boolean(let b): return b ? "true" : "false"
    case .integer(let i): return String(i)
    case .double(let d):
      if d.isNaN { return "NaN" }
      return String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), d)
    case .timestamp(let ts):
      return "time(\(ts.seconds),\(ts.nanoseconds))"
    case .serverTimestamp(let ts, _):
      return "time(\(ts.seconds),\(ts.nanoseconds))"
    case .string(let s): return s
    case .bytes(let b):
      return b.map { String(format: "%02x", $0) }.joined()
    case .reference(let r):
      return r.key.canonicalString
    case .geoPoint(let g):
      let lat = String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), g.latitude)
      let lng = String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), g.longitude)
      return "geo(\(lat),\(lng))"
    case .array(let arr):
      return "[\(arr.map(\.canonicalDescription).joined(separator: ","))]"
    case .vector(let v):
      let vals = v.values.map { String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), $0) }.joined(separator: ",")
      return "{__type__:__vector__,value:[\(vals)]}"
    case .map(let m):
      let keys = m.keys.sorted()
      let inner = keys.map { "\($0.rawValue):\(m[$0]!.canonicalDescription)" }.joined(separator: ",")
      return "{\(inner)}"
    }
  }
}

extension Query {
  public var isDocumentQuery: Bool {
    collectionGroup == nil && path.segments.count % 2 == 0 && !path.segments.isEmpty
  }

  /// Mirrors `Query::CalculateNormalizedOrderBys` (`query.cc:96-132`).
  public func normalizedOrderBys() -> [OrderBy] {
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
    let orders = normalizedOrderBys()
    if limit != nil && limitType == .last {
      let flippedOrders = orders.map {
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
      orderBy: orders,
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
      for i in 0..<path.segments.count {
        if !FirestoreCompare.utf8Equal(key.path.segments[i], path.segments[i]) {
          return false
        }
      }
      return true
    } else if isDocumentQuery {
      return key.path == path
    } else {
      return key.collectionPath == path
    }
  }

  public func matchesOrderBy(_ doc: MutableDocument) -> Bool {
    for ob in normalizedOrderBys() {
      if !ob.field.isKeyFieldPath && doc.data.value(for: ob.field) == nil {
        return false
      }
    }
    return true
  }

  public func matchesBounds(_ doc: MutableDocument) -> Bool {
    let orders = normalizedOrderBys()
    if let startAt, !startAt.sortsBeforeDocument(orders, doc) {
      return false
    }
    if let endAt, !endAt.sortsAfterDocument(orders, doc) {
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
    for ob in normalizedOrderBys() {
      let cmp = ob.compare(lhs, rhs)
      if cmp != .same { return cmp }
    }
    return .same
  }
}
