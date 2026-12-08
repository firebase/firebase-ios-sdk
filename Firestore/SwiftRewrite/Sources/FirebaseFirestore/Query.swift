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

internal import FirestoreCore
internal import FirestoreTransport
import Foundation

// MARK: - Query

/// A `Query` refers to a query which you can read or listen to.
// SAFETY: All query parameters (`firestore`, `coreQuery`) are immutable `let` constants.
@objc(FIRQuery)
open class Query: NSObject, @unchecked Sendable {
  /// The `Firestore` instance that created this query.
  @objc public let firestore: Firestore
  let coreQuery: FirestoreCore.Query

  init(firestore: Firestore, coreQuery: FirestoreCore.Query) {
    self.firestore = firestore
    self.coreQuery = coreQuery
    super.init()
  }

  /// Initializes a minimal `Query` stub for testing fakes in `FirebaseFirestoreTestingSupport`.
  @_spi(FirebaseFirestoreTestingSupport)
  public init(_testingStub: ()) {
    firestore = Firestore(projectID: "testing-stub")
    coreQuery = FirestoreCore.Query(path: ResourcePath(["testing-stub"]))
    super.init()
  }

  private func derived(filters: [FirestoreCore.Filter]? = nil,
                       orderBy: [OrderBy]? = nil,
                       limit: Int?? = nil,
                       limitType: FirestoreCore.Query.LimitType? = nil,
                       startAt: Bound?? = nil,
                       endAt: Bound?? = nil) -> Query {
    let q = FirestoreCore.Query(
      path: coreQuery.path,
      collectionGroup: coreQuery.collectionGroup,
      filters: filters ?? coreQuery.filters,
      orderBy: orderBy ?? coreQuery.orderBy,
      limit: limit ?? coreQuery.limit,
      limitType: limitType ?? coreQuery.limitType,
      startAt: startAt ?? coreQuery.startAt,
      endAt: endAt ?? coreQuery.endAt
    )
    return Query(firestore: firestore, coreQuery: q)
  }

  // MARK: Filtering

  private static func collectFilterOperators(_ filter: FirestoreCore.Filter,
                                             into ops: inout [FilterOperator]) {
    switch filter {
    case let .field(_, op, _):
      ops.append(op)
    case let .and(sub), let .or(sub):
      for f in sub {
        collectFilterOperators(f, into: &ops)
      }
    }
  }

  private static func validateAddedFilter(_ newFilter: FirestoreCore.Filter,
                                          against existingFilters: [FirestoreCore.Filter]) {
    var existingOps: [FilterOperator] = []
    for f in existingFilters {
      collectFilterOperators(f, into: &existingOps)
    }
    var newOps: [FilterOperator] = []
    collectFilterOperators(newFilter, into: &newOps)

    // Validate newOps sequentially against accumulated existingOps so the error names
    // the conflicting added operator first, matching query_core.cc.
    var seen = existingOps
    for op in newOps {
      switch op {
      case .notIn:
        if seen.contains(.notIn) {
          throwInvalidArgument("Invalid Query. You cannot use more than one 'notIn' filter.")
        }
        if seen.contains(.notEqual) {
          throwInvalidArgument(
            "Invalid Query. You cannot use 'notIn' filters with 'notEqual' filters."
          )
        }
        if seen.contains(.in) {
          throwInvalidArgument("Invalid Query. You cannot use 'notIn' filters with 'in' filters.")
        }
        if seen.contains(.arrayContainsAny) {
          throwInvalidArgument(
            "Invalid Query. You cannot use 'notIn' filters with 'arrayContainsAny' filters."
          )
        }
      case .notEqual:
        if seen.contains(.notEqual) {
          throwInvalidArgument("Invalid Query. You cannot use more than one 'notEqual' filter.")
        }
        if seen.contains(.notIn) {
          throwInvalidArgument(
            "Invalid Query. You cannot use 'notEqual' filters with 'notIn' filters."
          )
        }
      case .in:
        if seen.contains(.notIn) {
          throwInvalidArgument("Invalid Query. You cannot use 'in' filters with 'notIn' filters.")
        }
      case .arrayContainsAny:
        if seen.contains(.notIn) {
          throwInvalidArgument(
            "Invalid Query. You cannot use 'arrayContainsAny' filters with 'notIn' filters."
          )
        }
      default:
        break
      }
      seen.append(op)
    }
  }

  /// Creates and returns a new `Query` with the additional `filter`.
  @objc(queryWhereFilter:)
  public func whereFilter(_ filter: Filter) -> Query {
    let maybeCoreFilter: FirestoreCore.Filter?
    do {
      maybeCoreFilter = try filter.toOptionalCoreFilter(
        databaseID: firestore.databaseID,
        collectionPath: coreQuery.path,
        isCollectionGroup: coreQuery.collectionGroup != nil
      )
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    guard let coreFilter = maybeCoreFilter else {
      return self
    }
    Self.validateAddedFilter(coreFilter, against: coreQuery.filters)
    return derived(filters: coreQuery.filters + [coreFilter])
  }

  /// Creates and returns a new `Query` filtered using an `NSPredicate`.
  @objc(queryFilteredUsingPredicate:)
  public func filter(using predicate: NSPredicate) -> Query {
    if let compound = predicate as? NSCompoundPredicate {
      switch compound.compoundPredicateType {
      case .and:
        guard !compound.subpredicates.isEmpty else {
          throwInvalidArgument(
            "Invalid predicate: AND compound predicate must contain at least one subpredicate."
          )
        }
        var current = self
        for sub in compound.subpredicates {
          guard let subPred = sub as? NSPredicate else {
            throwInvalidArgument(
              "Invalid predicate type. Only comparison and AND compound predicates are supported."
            )
          }
          current = current.filter(using: subPred)
        }
        return current
      default:
        throwInvalidArgument("Invalid predicate type. Only AND compound predicates are supported.")
      }
    }
    guard let cmp = predicate as? NSComparisonPredicate else {
      throwInvalidArgument(
        "Invalid predicate type. Only comparison and AND compound predicates are supported."
      )
    }
    guard cmp.comparisonPredicateModifier == .direct else {
      throwInvalidArgument(
        "Invalid predicate: comparison predicates must use the direct modifier."
      )
    }
    let lhs = cmp.leftExpression
    let rhs = cmp.rightExpression
    let fieldName: String
    let value: Any
    var op = cmp.predicateOperatorType
    if lhs.expressionType == .keyPath && rhs.expressionType == .constantValue {
      fieldName = lhs.keyPath
      value = rhs.constantValue ?? NSNull()
    } else if rhs.expressionType == .keyPath && lhs.expressionType == .constantValue {
      fieldName = rhs.keyPath
      value = lhs.constantValue ?? NSNull()
      switch op {
      case .lessThan: op = .greaterThan
      case .lessThanOrEqualTo: op = .greaterThanOrEqualTo
      case .greaterThan: op = .lessThan
      case .greaterThanOrEqualTo: op = .lessThanOrEqualTo
      default: break
      }
    } else {
      throwInvalidArgument(
        "Invalid predicate: one side must be a key path and the other a constant value."
      )
    }
    switch op {
    case .equalTo: return whereField(fieldName, isEqualTo: value)
    case .notEqualTo: return whereField(fieldName, isNotEqualTo: value)
    case .lessThan: return whereField(fieldName, isLessThan: value)
    case .lessThanOrEqualTo: return whereField(fieldName, isLessThanOrEqualTo: value)
    case .greaterThan: return whereField(fieldName, isGreaterThan: value)
    case .greaterThanOrEqualTo: return whereField(fieldName, isGreaterThanOrEqualTo: value)
    case .in:
      guard let arr = value as? [Any] else {
        throwInvalidArgument("IN predicate requires an array value.")
      }
      return whereField(fieldName, in: arr)
    case .contains:
      return whereField(fieldName, arrayContains: value)
    default:
      throwInvalidArgument("Unsupported predicate operator type.")
    }
  }

  /// Creates and returns a new `Query` that filters documents where `field` equals `value`.
  @objc(queryWhereField:isEqualTo:)
  public func whereField(_ field: String, isEqualTo value: Any) -> Query {
    whereFilter(.whereField(field, isEqualTo: value))
  }

  /// Creates and returns a new `Query` that filters documents where `field` does not equal `value`.
  @objc(queryWhereField:isNotEqualTo:)
  public func whereField(_ field: String, isNotEqualTo value: Any) -> Query {
    whereFilter(.whereField(field, isNotEqualTo: value))
  }

  /// Creates and returns a new `Query` that filters documents where `field` is less than `value`.
  @objc(queryWhereField:isLessThan:)
  public func whereField(_ field: String, isLessThan value: Any) -> Query {
    whereFilter(.whereField(field, isLessThan: value))
  }

  /// Creates and returns a new `Query` where `field` is less than or equal to `value`.
  @objc(queryWhereField:isLessThanOrEqualTo:)
  public func whereField(_ field: String, isLessThanOrEqualTo value: Any) -> Query {
    whereFilter(.whereField(field, isLessThanOrEqualTo: value))
  }

  /// Creates and returns a new `Query` where `field` is greater than `value`.
  @objc(queryWhereField:isGreaterThan:)
  public func whereField(_ field: String, isGreaterThan value: Any) -> Query {
    whereFilter(.whereField(field, isGreaterThan: value))
  }

  /// Creates and returns a new `Query` where `field` is greater than or equal to `value`.
  @objc(queryWhereField:isGreaterThanOrEqualTo:)
  public func whereField(_ field: String, isGreaterThanOrEqualTo value: Any) -> Query {
    whereFilter(.whereField(field, isGreaterThanOrEqualTo: value))
  }

  /// Creates and returns a new `Query` where array `field` contains `value`.
  @objc(queryWhereField:arrayContains:)
  public func whereField(_ field: String, arrayContains value: Any) -> Query {
    whereFilter(.whereField(field, arrayContains: value))
  }

  /// Creates and returns a new `Query` where array `field` contains any element in `values`.
  @objc(queryWhereField:arrayContainsAny:)
  public func whereField(_ field: String, arrayContainsAny values: [Any]) -> Query {
    whereFilter(.whereField(field, arrayContainsAny: values))
  }

  /// Creates and returns a new `Query` where `field` equals any element in `values`.
  @objc(queryWhereField:in:)
  public func whereField(_ field: String, in values: [Any]) -> Query {
    whereFilter(.whereField(field, in: values))
  }

  /// Creates and returns a new `Query` where `field` does not equal any element in `values`.
  @objc(queryWhereField:notIn:)
  public func whereField(_ field: String, notIn values: [Any]) -> Query {
    whereFilter(.whereField(field, notIn: values))
  }

  /// Creates and returns a new `Query` that filters documents where `path` equals `value`.
  @objc(queryWhereFieldPath:isEqualTo:)
  public func whereField(_ path: FieldPath, isEqualTo value: Any) -> Query {
    whereFilter(.whereField(path, isEqualTo: value))
  }

  /// Creates and returns a new `Query` that filters documents where `path` does not equal `value`.
  @objc(queryWhereFieldPath:isNotEqualTo:)
  public func whereField(_ path: FieldPath, isNotEqualTo value: Any) -> Query {
    whereFilter(.whereField(path, isNotEqualTo: value))
  }

  /// Creates and returns a new `Query` where `path` is less than `value`.
  @objc(queryWhereFieldPath:isLessThan:)
  public func whereField(_ path: FieldPath, isLessThan value: Any) -> Query {
    whereFilter(.whereField(path, isLessThan: value))
  }

  /// Creates and returns a new `Query` where `path` is less than or equal to `value`.
  @objc(queryWhereFieldPath:isLessThanOrEqualTo:)
  public func whereField(_ path: FieldPath, isLessThanOrEqualTo value: Any) -> Query {
    whereFilter(.whereField(path, isLessThanOrEqualTo: value))
  }

  /// Creates and returns a new `Query` where `path` is greater than `value`.
  @objc(queryWhereFieldPath:isGreaterThan:)
  public func whereField(_ path: FieldPath, isGreaterThan value: Any) -> Query {
    whereFilter(.whereField(path, isGreaterThan: value))
  }

  /// Creates and returns a new `Query` where `path` is greater than or equal to `value`.
  @objc(queryWhereFieldPath:isGreaterThanOrEqualTo:)
  public func whereField(_ path: FieldPath, isGreaterThanOrEqualTo value: Any) -> Query {
    whereFilter(.whereField(path, isGreaterThanOrEqualTo: value))
  }

  /// Creates and returns a new `Query` where array `path` contains `value`.
  @objc(queryWhereFieldPath:arrayContains:)
  public func whereField(_ path: FieldPath, arrayContains value: Any) -> Query {
    whereFilter(.whereField(path, arrayContains: value))
  }

  /// Creates and returns a new `Query` where array `path` contains any element in `values`.
  @objc(queryWhereFieldPath:arrayContainsAny:)
  public func whereField(_ path: FieldPath, arrayContainsAny values: [Any]) -> Query {
    whereFilter(.whereField(path, arrayContainsAny: values))
  }

  /// Creates and returns a new `Query` where `path` equals any element in `values`.
  @objc(queryWhereFieldPath:in:)
  public func whereField(_ path: FieldPath, in values: [Any]) -> Query {
    whereFilter(.whereField(path, in: values))
  }

  /// Creates and returns a new `Query` where `path` does not equal any element in `values`.
  @objc(queryWhereFieldPath:notIn:)
  public func whereField(_ path: FieldPath, notIn values: [Any]) -> Query {
    whereFilter(.whereField(path, notIn: values))
  }

  // MARK: Ordering & Limits

  /// Objective-C bridge for `order(by:)` sorting ascending by a dot-separated field path.
  @available(swift, obsoleted: 1.0)
  @objc(queryOrderedByField:)
  public func _objcOrder(by field: String) -> Query {
    order(by: field, descending: false)
  }

  /// Creates and returns a new `Query` that sorts results by the given dot-separated `field`.
  @objc(queryOrderedByField:descending:)
  public func order(by field: String, descending: Bool = false) -> Query {
    let fp: FirestoreCore.FieldPath
    do {
      fp = try UserDataConverter.parseDottedFieldPath(field)
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    return order(by: FieldPath(core: fp), descending: descending)
  }

  /// Objective-C bridge for `order(by:)` sorting ascending by a `FieldPath`.
  @available(swift, obsoleted: 1.0)
  @objc(queryOrderedByFieldPath:)
  public func _objcOrder(by path: FieldPath) -> Query {
    order(by: path, descending: false)
  }

  /// Creates and returns a new `Query` that sorts results by the given `FieldPath`.
  @objc(queryOrderedByFieldPath:descending:)
  public func order(by path: FieldPath, descending: Bool = false) -> Query {
    if coreQuery.startAt != nil {
      throwInvalidArgument(
        "Invalid query. You must not specify a starting point before specifying the order by."
      )
    }
    if coreQuery.endAt != nil {
      throwInvalidArgument(
        "Invalid query. You must not specify an ending point before specifying the order by."
      )
    }
    let ob = OrderBy(field: path.corePath, direction: descending ? .descending : .ascending)
    return derived(orderBy: coreQuery.orderBy + [ob])
  }

  /// Creates and returns a new `Query` returning at most the first `limit` matching documents.
  @objc(queryLimitedTo:)
  public func limit(to limit: Int) -> Query {
    if limit <= 0 {
      throwInvalidArgument(
        "Invalid Query. Query limit (\(limit)) is invalid. Limit must be positive."
      )
    }
    if limit == NSNotFound || limit >= Int(Int32.max) {
      return derived(limit: .some(nil), limitType: .first)
    }
    return derived(limit: .some(limit), limitType: .first)
  }

  /// Creates and returns a new `Query` returning at most the last `limit` matching documents.
  @objc(queryLimitedToLast:)
  public func limit(toLast limit: Int) -> Query {
    if limit <= 0 {
      throwInvalidArgument(
        "Invalid Query. Query limit (\(limit)) is invalid. Limit must be positive."
      )
    }
    if limit == NSNotFound || limit >= Int(Int32.max) {
      return derived(limit: .some(nil), limitType: .first)
    }
    return derived(limit: .some(limit), limitType: .last)
  }

  // MARK: Cursors

  private func boundFromSnapshot(_ snapshot: DocumentSnapshot, inclusive: Bool) throws -> Bound {
    guard let doc = snapshot.document, doc.isFoundDocument else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Can't use a DocumentSnapshot that doesn't exist for a query cursor."
      )
    }
    let orders = coreQuery.normalizedOrderBys()
    var values: [FirestoreValue] = []
    values.reserveCapacity(orders.count)
    for ob in orders {
      if ob.field.isKeyFieldPath {
        values.append(
          .reference(DocumentReferenceValue(databaseID: firestore.databaseID, key: doc.key))
        )
      } else {
        guard let v = doc.data.value(for: ob.field) else {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description:
            "Invalid query. You are trying to start or end a query using a document for which the field '\(ob.field.serverFormatString)' (used as the order by) does not exist."
          )
        }
        if case .serverTimestamp = v {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description:
            "Invalid query. You are trying to start or end a query using a document for which the field '\(ob.field.serverFormatString)' is an uncommitted server timestamp. (Since the value of this field is unknown, you cannot start/end a query with it.)"
          )
        }
        values.append(v)
      }
    }
    return Bound(position: values, inclusive: inclusive)
  }

  private func boundFromFieldValues(_ fieldValues: [Any], inclusive: Bool) throws -> Bound {
    let orders = coreQuery.normalizedOrderBys()
    guard fieldValues.count <= coreQuery.orderBy.count else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description:
        "Invalid query. You are trying to start or end a query using more values than were specified in the order by."
      )
    }
    var values: [FirestoreValue] = []
    values.reserveCapacity(fieldValues.count)
    for (idx, raw) in fieldValues.enumerated() {
      let ob = orders[idx]
      if ob.field.isKeyFieldPath {
        guard raw is String else {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Invalid query. Expected a string for the document ID."
          )
        }
        try values.append(
          UserDataConverter.parseSingleDocumentKeyValue(
            raw,
            databaseID: firestore.databaseID,
            collectionPath: coreQuery.path,
            isCollectionGroup: coreQuery.collectionGroup != nil,
            forOrderByBound: true
          )
        )
      } else {
        try values.append(UserDataConverter.parseQueryValue(raw, databaseID: firestore.databaseID))
      }
    }
    return Bound(position: values, inclusive: inclusive)
  }

  /// Creates and returns a new `Query` starting at the provided `DocumentSnapshot` (inclusive).
  @objc(queryStartingAtDocument:)
  public func start(atDocument document: DocumentSnapshot) -> Query {
    do {
      return try derived(startAt: .some(boundFromSnapshot(document, inclusive: true)))
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  /// Creates and returns a new `Query` starting after the provided `DocumentSnapshot` (exclusive).
  @objc(queryStartingAfterDocument:)
  public func start(afterDocument document: DocumentSnapshot) -> Query {
    do {
      return try derived(startAt: .some(boundFromSnapshot(document, inclusive: false)))
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  /// Creates and returns a new `Query` ending at the provided `DocumentSnapshot` (inclusive).
  @objc(queryEndingAtDocument:)
  public func end(atDocument document: DocumentSnapshot) -> Query {
    do {
      return try derived(endAt: .some(boundFromSnapshot(document, inclusive: true)))
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  /// Creates and returns a new `Query` ending before the provided `DocumentSnapshot` (exclusive).
  @objc(queryEndingBeforeDocument:)
  public func end(beforeDocument document: DocumentSnapshot) -> Query {
    do {
      return try derived(endAt: .some(boundFromSnapshot(document, inclusive: false)))
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  /// Creates and returns a new `Query` starting at the provided field values (inclusive).
  @objc(queryStartingAtValues:)
  public func start(at fieldValues: [Any]) -> Query {
    do {
      return try derived(startAt: .some(boundFromFieldValues(fieldValues, inclusive: true)))
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  /// Creates and returns a new `Query` starting after the provided field values (exclusive).
  @objc(queryStartingAfterValues:)
  public func start(after fieldValues: [Any]) -> Query {
    do {
      return try derived(startAt: .some(boundFromFieldValues(fieldValues, inclusive: false)))
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  /// Creates and returns a new `Query` ending at the provided field values (inclusive).
  @objc(queryEndingAtValues:)
  public func end(at fieldValues: [Any]) -> Query {
    do {
      return try derived(endAt: .some(boundFromFieldValues(fieldValues, inclusive: true)))
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  /// Creates and returns a new `Query` ending before the provided field values (exclusive).
  @objc(queryEndingBeforeValues:)
  public func end(before fieldValues: [Any]) -> Query {
    do {
      return try derived(endAt: .some(boundFromFieldValues(fieldValues, inclusive: false)))
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  // MARK: Aggregates

  /// Returns an `AggregateQuery` that counts the documents in the result set of this query.
  @objc public var count: AggregateQuery {
    AggregateQuery(query: self, aggregateFields: [.count()])
  }

  /// Returns an `AggregateQuery` that performs the specified aggregations over this query.
  @objc(aggregate:)
  public func aggregate(_ aggregateFields: [AggregateField]) -> AggregateQuery {
    AggregateQuery(query: self, aggregateFields: aggregateFields)
  }

  /// Reads the documents matching this query asynchronously from `source`.
  open func getDocuments(source: FirestoreSource = .default) async throws -> QuerySnapshot {
    if type(of: self) != Query.self && type(of: self) != CollectionReference.self {
      return try await withCheckedThrowingContinuation { continuation in
        self.getDocuments(source: source) { snapshot, error in
          if let error {
            continuation.resume(throwing: error)
          } else if let snapshot {
            continuation.resume(returning: snapshot)
          } else {
            continuation.resume(
              throwing: FirestoreErrorCode.internal.makeNSError(
                description: "Query getDocuments completed without a snapshot or error."
              )
            )
          }
        }
      }
    }
    if coreQuery.limit != nil, coreQuery.limitType == .last, coreQuery.orderBy.isEmpty {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "limit(toLast:) queries require specifying at least one OrderBy() clause."
      )
    }
    await firestore.drainPendingOperations()
    return try await getDocumentsDirect(source: source)
  }

  /// Reads the documents matching this query and passes the result to `completion`.
  @objc(getDocumentsWithSource:completion:)
  open func getDocuments(source: FirestoreSource = .default,
                         completion: @escaping (QuerySnapshot?, Error?) -> Void) {
    validateLimitToLastOrThrow()
    firestore.verifyNotTerminated()
    let selfRef = self
    let fs = firestore
    let completionBox = UncheckedSendableBox(value: completion)
    fs.enqueueOperation {
      if fs.isTerminated { return }
      do {
        let engine = try fs.ensureEngine()
        await engine.startGetDocuments(query: selfRef.coreQuery, source: source.coreSource) {
          result in
          if fs.isTerminated { return }
          switch result {
          case let .success(viewSnap):
            let snap = QuerySnapshot(
              firestore: fs,
              query: selfRef,
              snapshot: viewSnap,
              excludesMetadataChanges: false
            )
            fs.dispatchUserCallback {
              if fs.isTerminated { return }
              completionBox.value(snap, nil)
            }
          case let .failure(error):
            let mapped = FirestoreErrorMapper.map(error)
            fs.dispatchUserCallback {
              if fs.isTerminated { return }
              completionBox.value(nil, mapped)
            }
          }
        }
      } catch {
        if fs.isTerminated { return }
        let mapped = FirestoreErrorMapper.map(error)
        fs.dispatchUserCallback {
          if fs.isTerminated { return }
          completionBox.value(nil, mapped)
        }
      }
    }
  }

  // MARK: Equality

  /// Returns whether `object` is an instance of the exact same `Query` class with equal parameters.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? Query else { return false }
    guard type(of: self) == type(of: other) else { return false }
    return firestore === other.firestore && coreQuery == other.coreQuery
  }

  /// A hash value derived from the canonical representation of this query.
  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(ObjectIdentifier(type(of: self)))
    hasher.combine(coreQuery.canonicalID)
    return hasher.finalize()
  }
}

// MARK: - Query Execution, Listeners & AsyncSequence

extension Query {
  func validateLimitToLastOrThrow() {
    if coreQuery.limit != nil, coreQuery.limitType == .last, coreQuery.orderBy.isEmpty {
      throwInvalidArgument(
        "limit(toLast:) queries require specifying at least one OrderBy() clause."
      )
    }
  }

  func getDocumentsDirect(source: FirestoreSource) async throws -> QuerySnapshot {
    do {
      let engine = try firestore.ensureEngine()
      let viewSnap = try await engine.getDocuments(query: coreQuery, source: source.coreSource)
      return QuerySnapshot(
        firestore: firestore,
        query: self,
        snapshot: viewSnap,
        excludesMetadataChanges: false
      )
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }
}

public extension Query {
  /// Objective-C bridge for `getDocuments(completion:)` using the default source.
  @available(swift, obsoleted: 1.0)
  @objc(getDocumentsWithCompletion:)
  func _objcGetDocuments(completion: @escaping (QuerySnapshot?, Error?) -> Void) {
    getDocuments(source: .default, completion: completion)
  }

  /// Attaches a listener for `QuerySnapshot` events.
  @discardableResult
  @objc(addSnapshotListener:)
  dynamic func addSnapshotListener(_ listener: @escaping (QuerySnapshot?, Error?) -> Void)
    -> any ListenerRegistration {
    addSnapshotListener(includeMetadataChanges: false, listener: listener)
  }

  /// Attaches a listener for `QuerySnapshot` events, optionally including metadata-only changes.
  @discardableResult
  @objc(addSnapshotListenerWithIncludeMetadataChanges:listener:)
  dynamic func addSnapshotListener(includeMetadataChanges: Bool,
                                   listener: @escaping (QuerySnapshot?, Error?) -> Void)
    -> any ListenerRegistration {
    addSnapshotListener(
      options: SnapshotListenOptions(
        includeMetadataChanges: includeMetadataChanges,
        source: .default
      ),
      listener: listener
    )
  }

  /// Attaches a listener for `QuerySnapshot` events configured with `options`.
  @discardableResult
  @objc(addSnapshotListenerWithOptions:listener:)
  dynamic func addSnapshotListener(options: SnapshotListenOptions,
                                   listener: @escaping (QuerySnapshot?, Error?) -> Void)
    -> any ListenerRegistration {
    validateLimitToLastOrThrow()
    firestore.verifyNotTerminated()
    let fs = firestore
    let q = self
    let core = coreQuery
    let box = ListenerTokenBox()
    let listenerBox = UncheckedSendableBox(value: listener)
    let includeMetadataChanges = options.includeMetadataChanges
    let listenSource = options.source.coreSource
    fs.enqueueOperation {
      if box.isRemoved || fs.isTerminated { return }
      do {
        let engine = try fs.ensureEngine()
        let token = try await engine.listen(
          to: core,
          includeMetadataChanges: includeMetadataChanges,
          source: listenSource
        ) { result in
          if fs.isTerminated { return }
          switch result {
          case let .failure(status):
            let mapped = FirestoreErrorMapper.map(status)
            fs.dispatchUserCallback {
              if fs.isTerminated { return }
              box.invokeIfActive {
                listenerBox.value(nil, mapped)
              }
            }
          case let .success(viewSnap):
            let snap = QuerySnapshot(
              firestore: fs,
              query: q,
              snapshot: viewSnap,
              excludesMetadataChanges: !includeMetadataChanges
            )
            fs.dispatchUserCallback {
              if fs.isTerminated { return }
              box.invokeIfActive {
                listenerBox.value(snap, nil)
              }
            }
          }
        }
        if box.setTokenOrAlreadyRemoved(token) {
          try? await engine.unlisten(token: token)
        }
      } catch {
        if fs.isTerminated { return }
        let mapped = FirestoreErrorMapper.map(error)
        fs.dispatchUserCallback {
          if fs.isTerminated { return }
          box.invokeIfActive {
            listenerBox.value(nil, mapped)
          }
        }
      }
    }
    return TokenListenerRegistration(box: box) {
      let maybeToken = box.markRemoved()
      if let token = maybeToken {
        fs.enqueueOperation {
          if let engine = fs.existingEngineIfActive() {
            try? await engine.unlisten(token: token)
          }
        }
      }
    }
  }

  /// An asynchronous sequence of query snapshots that attaches a listener lazily upon iteration.
  // TODO: Lower this availability floor to iOS 15 / macOS 11 once alignment with the legacy
  // C++/Swift SDK availability constraint is revisited separately.
  @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
  var snapshots: QuerySnapshotsSequence {
    snapshots(includeMetadataChanges: false)
  }

  /// Returns an asynchronous sequence of query snapshots that attaches a listener lazily upon
  /// iteration.
  // TODO: Lower this availability floor to iOS 15 / macOS 11 once alignment with the legacy
  // C++/Swift SDK availability constraint is revisited separately.
  @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
  func snapshots(includeMetadataChanges: Bool) -> QuerySnapshotsSequence {
    QuerySnapshotsSequence(self, includeMetadataChanges: includeMetadataChanges)
  }

  /// An `AsyncSequence` that emits `QuerySnapshot` values whenever query results change.
  @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
  struct QuerySnapshotsSequence: AsyncSequence, Sendable {
    /// The snapshot element type produced by this sequence.
    public typealias Element = QuerySnapshot
    /// The iterator type produced by this sequence.
    public typealias AsyncIterator = Iterator

    let query: Query
    let includeMetadataChanges: Bool

    /// Creates a lazy sequence for monitoring snapshots of `query`.
    public init(_ query: Query, includeMetadataChanges: Bool) {
      self.query = query
      self.includeMetadataChanges = includeMetadataChanges
    }

    /// Creates and returns an iterator that attaches the underlying snapshot listener.
    public func makeAsyncIterator() -> Iterator {
      Iterator(query: query, includeMetadataChanges: includeMetadataChanges)
    }

    /// The asynchronous iterator for `QuerySnapshotsSequence`.
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    public struct Iterator: AsyncIteratorProtocol {
      /// The snapshot element type produced by this iterator.
      public typealias Element = QuerySnapshot
      let stream: AsyncThrowingStream<QuerySnapshot, Error>
      var streamIterator: AsyncThrowingStream<QuerySnapshot, Error>.Iterator

      init(query: Query, includeMetadataChanges: Bool) {
        stream = AsyncThrowingStream { continuation in
          let listener = query.addSnapshotListener(
            includeMetadataChanges: includeMetadataChanges
          ) { snapshot, error in
            if let error {
              continuation.finish(throwing: error)
            } else if let snapshot {
              continuation.yield(snapshot)
            }
          }
          let regBox = UncheckedSendableBox<any ListenerRegistration>(value: listener)
          continuation.onTermination = { @Sendable _ in
            regBox.value.remove()
          }
        }
        streamIterator = stream.makeAsyncIterator()
      }

      /// Produces the next `QuerySnapshot` in the sequence, or `nil` when terminated.
      public mutating func next() async throws -> Element? {
        try await streamIterator.next()
      }
    }
  }
}

@available(*, unavailable)
extension Query.QuerySnapshotsSequence.Iterator: Sendable {}
