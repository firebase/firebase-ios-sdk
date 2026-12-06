internal import FirestoreCore
internal import FirestoreTransport
import Foundation


// MARK: - Query

/// A `Query` refers to a query which you can read or listen to.
// SAFETY: All query parameters (`firestore`, `coreQuery`) are immutable `let` constants.
@objc(FIRQuery)
open class Query: NSObject, @unchecked Sendable {
  @objc public let firestore: Firestore
  let coreQuery: FirestoreCore.Query
  private let validationError: NSError?

  init(firestore: Firestore, coreQuery: FirestoreCore.Query, validationError: NSError? = nil) {
    self.firestore = firestore
    self.coreQuery = coreQuery
    self.validationError = validationError
    super.init()
  }

  private func derived(
    filters: [FirestoreCore.Filter]? = nil,
    orderBy: [OrderBy]? = nil,
    limit: Int?? = nil,
    limitType: FirestoreCore.Query.LimitType? = nil,
    startAt: Bound?? = nil,
    endAt: Bound?? = nil,
    error: NSError? = nil
  ) -> Query {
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
    return Query(firestore: firestore, coreQuery: q, validationError: validationError ?? error)
  }

  // MARK: Filtering

  private static func collectFilterOperators(_ filter: FirestoreCore.Filter, into ops: inout [FilterOperator]) {
    switch filter {
    case .field(_, let op, _):
      ops.append(op)
    case .and(let sub), .or(let sub):
      for f in sub {
        collectFilterOperators(f, into: &ops)
      }
    }
  }

  private static func validateAddedFilter(
    _ newFilter: FirestoreCore.Filter,
    against existingFilters: [FirestoreCore.Filter]
  ) {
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
          throwInvalidArgument("Invalid Query. You cannot use 'notIn' filters with 'notEqual' filters.")
        }
        if seen.contains(.in) {
          throwInvalidArgument("Invalid Query. You cannot use 'notIn' filters with 'in' filters.")
        }
        if seen.contains(.arrayContainsAny) {
          throwInvalidArgument("Invalid Query. You cannot use 'notIn' filters with 'arrayContainsAny' filters.")
        }
      case .notEqual:
        if seen.contains(.notEqual) {
          throwInvalidArgument("Invalid Query. You cannot use more than one 'notEqual' filter.")
        }
        if seen.contains(.notIn) {
          throwInvalidArgument("Invalid Query. You cannot use 'notEqual' filters with 'notIn' filters.")
        }
      case .in:
        if seen.contains(.notIn) {
          throwInvalidArgument("Invalid Query. You cannot use 'in' filters with 'notIn' filters.")
        }
      case .arrayContainsAny:
        if seen.contains(.notIn) {
          throwInvalidArgument("Invalid Query. You cannot use 'arrayContainsAny' filters with 'notIn' filters.")
        }
      default:
        break
      }
      seen.append(op)
    }
  }

  @objc(queryWhereFilter:)
  public func whereFilter(_ filter: Filter) -> Query {
    let coreFilter: FirestoreCore.Filter
    do {
      coreFilter = try filter.toCoreFilter(
        databaseID: firestore.databaseID,
        collectionPath: coreQuery.path,
        isCollectionGroup: coreQuery.collectionGroup != nil
      )
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    Self.validateAddedFilter(coreFilter, against: coreQuery.filters)
    return derived(filters: coreQuery.filters + [coreFilter])
  }

  @objc(queryFilteredUsingPredicate:)
  public func filter(using predicate: NSPredicate) -> Query {
    if let compound = predicate as? NSCompoundPredicate {
      switch compound.compoundPredicateType {
      case .and:
        var current = self
        for sub in compound.subpredicates {
          guard let subPred = sub as? NSPredicate else { continue }
          current = current.filter(using: subPred)
        }
        return current
      default:
        NSException(
          name: NSExceptionName(rawValue: "FIRInvalidArgumentException"),
          reason: "Invalid predicate type. Only AND compound predicates are supported.",
          userInfo: nil
        ).raise()
        return self
      }
    }
    guard let cmp = predicate as? NSComparisonPredicate else {
      NSException(
        name: NSExceptionName(rawValue: "FIRInvalidArgumentException"),
        reason: "Invalid predicate type. Only comparison and AND compound predicates are supported.",
        userInfo: nil
      ).raise()
      return self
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
      NSException(
        name: NSExceptionName(rawValue: "FIRInvalidArgumentException"),
        reason: "Invalid predicate: one side must be a key path and the other a constant value.",
        userInfo: nil
      ).raise()
      return self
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
        NSException(
          name: NSExceptionName(rawValue: "FIRInvalidArgumentException"),
          reason: "IN predicate requires an array value.",
          userInfo: nil
        ).raise()
        return self
      }
      return whereField(fieldName, in: arr)
    case .contains:
      return whereField(fieldName, arrayContains: value)
    default:
      NSException(
        name: NSExceptionName(rawValue: "FIRInvalidArgumentException"),
        reason: "Unsupported predicate operator type.",
        userInfo: nil
      ).raise()
      return self
    }
  }

  @objc(queryWhereField:isEqualTo:)
  public func whereField(_ field: String, isEqualTo value: Any) -> Query {
    whereFilter(.whereField(field, isEqualTo: value))
  }

  @objc(queryWhereField:isNotEqualTo:)
  public func whereField(_ field: String, isNotEqualTo value: Any) -> Query {
    whereFilter(.whereField(field, isNotEqualTo: value))
  }

  @objc(queryWhereField:isLessThan:)
  public func whereField(_ field: String, isLessThan value: Any) -> Query {
    whereFilter(.whereField(field, isLessThan: value))
  }

  @objc(queryWhereField:isLessThanOrEqualTo:)
  public func whereField(_ field: String, isLessThanOrEqualTo value: Any) -> Query {
    whereFilter(.whereField(field, isLessThanOrEqualTo: value))
  }

  @objc(queryWhereField:isGreaterThan:)
  public func whereField(_ field: String, isGreaterThan value: Any) -> Query {
    whereFilter(.whereField(field, isGreaterThan: value))
  }

  @objc(queryWhereField:isGreaterThanOrEqualTo:)
  public func whereField(_ field: String, isGreaterThanOrEqualTo value: Any) -> Query {
    whereFilter(.whereField(field, isGreaterThanOrEqualTo: value))
  }

  @objc(queryWhereField:arrayContains:)
  public func whereField(_ field: String, arrayContains value: Any) -> Query {
    whereFilter(.whereField(field, arrayContains: value))
  }

  @objc(queryWhereField:arrayContainsAny:)
  public func whereField(_ field: String, arrayContainsAny values: [Any]) -> Query {
    whereFilter(.whereField(field, arrayContainsAny: values))
  }

  @objc(queryWhereField:in:)
  public func whereField(_ field: String, in values: [Any]) -> Query {
    whereFilter(.whereField(field, in: values))
  }

  @objc(queryWhereField:notIn:)
  public func whereField(_ field: String, notIn values: [Any]) -> Query {
    whereFilter(.whereField(field, notIn: values))
  }

  @objc(queryWhereFieldPath:isEqualTo:)
  public func whereField(_ path: FieldPath, isEqualTo value: Any) -> Query {
    whereFilter(.whereField(path, isEqualTo: value))
  }

  @objc(queryWhereFieldPath:isNotEqualTo:)
  public func whereField(_ path: FieldPath, isNotEqualTo value: Any) -> Query {
    whereFilter(.whereField(path, isNotEqualTo: value))
  }

  @objc(queryWhereFieldPath:isLessThan:)
  public func whereField(_ path: FieldPath, isLessThan value: Any) -> Query {
    whereFilter(.whereField(path, isLessThan: value))
  }

  @objc(queryWhereFieldPath:isLessThanOrEqualTo:)
  public func whereField(_ path: FieldPath, isLessThanOrEqualTo value: Any) -> Query {
    whereFilter(.whereField(path, isLessThanOrEqualTo: value))
  }

  @objc(queryWhereFieldPath:isGreaterThan:)
  public func whereField(_ path: FieldPath, isGreaterThan value: Any) -> Query {
    whereFilter(.whereField(path, isGreaterThan: value))
  }

  @objc(queryWhereFieldPath:isGreaterThanOrEqualTo:)
  public func whereField(_ path: FieldPath, isGreaterThanOrEqualTo value: Any) -> Query {
    whereFilter(.whereField(path, isGreaterThanOrEqualTo: value))
  }

  @objc(queryWhereFieldPath:arrayContains:)
  public func whereField(_ path: FieldPath, arrayContains value: Any) -> Query {
    whereFilter(.whereField(path, arrayContains: value))
  }

  @objc(queryWhereFieldPath:arrayContainsAny:)
  public func whereField(_ path: FieldPath, arrayContainsAny values: [Any]) -> Query {
    whereFilter(.whereField(path, arrayContainsAny: values))
  }

  @objc(queryWhereFieldPath:in:)
  public func whereField(_ path: FieldPath, in values: [Any]) -> Query {
    whereFilter(.whereField(path, in: values))
  }

  @objc(queryWhereFieldPath:notIn:)
  public func whereField(_ path: FieldPath, notIn values: [Any]) -> Query {
    whereFilter(.whereField(path, notIn: values))
  }

  // MARK: Ordering & Limits

  @objc(queryOrderedByField:)
  public func _objcOrder(by field: String) -> Query {
    order(by: field, descending: false)
  }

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

  @objc(queryOrderedByFieldPath:)
  public func _objcOrder(by path: FieldPath) -> Query {
    order(by: path, descending: false)
  }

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

  @objc(queryLimitedTo:)
  public func limit(to limit: Int) -> Query {
    if limit <= 0 {
      throwInvalidArgument("Invalid Query. Query limit (\(limit)) is invalid. Limit must be positive.")
    }
    return derived(limit: .some(limit), limitType: .first)
  }

  @objc(queryLimitedToLast:)
  public func limit(toLast limit: Int) -> Query {
    if limit <= 0 {
      throwInvalidArgument("Invalid Query. Query limit (\(limit)) is invalid. Limit must be positive.")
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
        values.append(.reference(DocumentReferenceValue(databaseID: firestore.databaseID, key: doc.key)))
      } else {
        guard let v = doc.data.value(for: ob.field) else {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Invalid query. You are trying to start or end a query using a document for which the field '\(ob.field.serverFormatString)' (used as the order by) does not exist."
          )
        }
        if case .serverTimestamp = v {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Invalid query. You are trying to start or end a query using a document for which the field '\(ob.field.serverFormatString)' is an uncommitted server timestamp. (Since the value of this field is unknown, you cannot start/end a query with it.)"
          )
        }
        values.append(v)
      }
    }
    return Bound(position: values, inclusive: inclusive)
  }

  private func boundFromFieldValues(_ fieldValues: [Any], inclusive: Bool) throws -> Bound {
    let orders = coreQuery.normalizedOrderBys()
    let maxComponents = coreQuery.orderBy.isEmpty ? orders.count : coreQuery.orderBy.count
    guard fieldValues.count <= maxComponents else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid query. You are trying to start or end a query using more values than were specified in the order by."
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
        values.append(
          try UserDataConverter.parseSingleDocumentKeyValue(
            raw,
            databaseID: firestore.databaseID,
            collectionPath: coreQuery.path,
            isCollectionGroup: coreQuery.collectionGroup != nil,
            forOrderByBound: true
          )
        )
      } else {
        values.append(try UserDataConverter.parseQueryValue(raw, databaseID: firestore.databaseID))
      }
    }
    return Bound(position: values, inclusive: inclusive)
  }

  @objc(queryStartingAtDocument:)
  public func start(atDocument document: DocumentSnapshot) -> Query {
    do {
      return derived(startAt: .some(try boundFromSnapshot(document, inclusive: true)))
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  @objc(queryStartingAfterDocument:)
  public func start(afterDocument document: DocumentSnapshot) -> Query {
    do {
      return derived(startAt: .some(try boundFromSnapshot(document, inclusive: false)))
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  @objc(queryEndingAtDocument:)
  public func end(atDocument document: DocumentSnapshot) -> Query {
    do {
      return derived(endAt: .some(try boundFromSnapshot(document, inclusive: true)))
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  @objc(queryEndingBeforeDocument:)
  public func end(beforeDocument document: DocumentSnapshot) -> Query {
    do {
      return derived(endAt: .some(try boundFromSnapshot(document, inclusive: false)))
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  @objc(queryStartingAtValues:)
  public func start(at fieldValues: [Any]) -> Query {
    do {
      return derived(startAt: .some(try boundFromFieldValues(fieldValues, inclusive: true)))
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  @objc(queryStartingAfterValues:)
  public func start(after fieldValues: [Any]) -> Query {
    do {
      return derived(startAt: .some(try boundFromFieldValues(fieldValues, inclusive: false)))
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  @objc(queryEndingAtValues:)
  public func end(at fieldValues: [Any]) -> Query {
    do {
      return derived(endAt: .some(try boundFromFieldValues(fieldValues, inclusive: true)))
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  @objc(queryEndingBeforeValues:)
  public func end(before fieldValues: [Any]) -> Query {
    do {
      return derived(endAt: .some(try boundFromFieldValues(fieldValues, inclusive: false)))
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  // MARK: Aggregates

  @objc public var count: AggregateQuery {
    AggregateQuery(query: self, aggregateFields: [.count()])
  }

  @objc(aggregate:)
  public func aggregate(_ aggregateFields: [AggregateField]) -> AggregateQuery {
    AggregateQuery(query: self, aggregateFields: aggregateFields)
  }

  // MARK: Execution & Listeners

  @discardableResult
  public func getDocuments(source: FirestoreSource = .default) async throws -> QuerySnapshot {
    if let validationError { throw validationError }
    await firestore.drainPendingOperations()
    return try await getDocumentsDirect(source: source)
  }

  private func getDocumentsDirect(source: FirestoreSource) async throws -> QuerySnapshot {
    if let validationError { throw validationError }
    let engine = try firestore.ensureEngine()
    do {
      let viewSnap = try await engine.getDocuments(query: coreQuery, source: source.coreSource)
      return QuerySnapshot(firestore: firestore, query: self, snapshot: viewSnap)
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  @objc(getDocumentsWithCompletion:)
  public func _objcGetDocuments(completion: @escaping (QuerySnapshot?, Error?) -> Void) {
    getDocuments(source: .default, completion: completion)
  }

  private func validateLimitToLastOrThrow() {
    if coreQuery.limitType == .last && coreQuery.orderBy.isEmpty {
      NSException(
        name: NSExceptionName(rawValue: "FIRInvalidArgumentException"),
        reason: "limit(toLast:) queries require specifying at least one OrderBy() clause.",
        userInfo: nil
      ).raise()
    }
  }

  @objc(getDocumentsWithSource:completion:)
  public func getDocuments(
    source: FirestoreSource = .default,
    completion: @escaping (QuerySnapshot?, Error?) -> Void
  ) {
    validateLimitToLastOrThrow()
    let selfRef = self
    let fs = firestore
    let completionBox = UncheckedSendableBox(value: completion)
    fs.enqueueOperation {
      if fs.isTerminated { return }
      if let validationError = selfRef.validationError {
        let mapped = FirestoreErrorMapper.map(validationError)
        fs.dispatchUserCallback {
          completionBox.value(nil, mapped)
        }
        return
      }
      do {
        let engine = try fs.ensureEngine()
        await engine.startGetDocuments(query: selfRef.coreQuery, source: source.coreSource) { result in
          if fs.isTerminated { return }
          switch result {
          case .success(let viewSnap):
            let snap = QuerySnapshot(firestore: fs, query: selfRef, snapshot: viewSnap)
            fs.dispatchUserCallback {
              completionBox.value(snap, nil)
            }
          case .failure(let error):
            let mapped = FirestoreErrorMapper.map(error)
            fs.dispatchUserCallback {
              completionBox.value(nil, mapped)
            }
          }
        }
      } catch {
        if fs.isTerminated { return }
        let mapped = FirestoreErrorMapper.map(error)
        fs.dispatchUserCallback {
          completionBox.value(nil, mapped)
        }
      }
    }
  }

  @discardableResult
  @objc(addSnapshotListener:)
  public dynamic func addSnapshotListener(
    _ listener: @escaping (QuerySnapshot?, Error?) -> Void
  ) -> any ListenerRegistration {
    addSnapshotListener(includeMetadataChanges: false, listener: listener)
  }

  @discardableResult
  @objc(addSnapshotListenerWithIncludeMetadataChanges:listener:)
  public dynamic func addSnapshotListener(
    includeMetadataChanges: Bool,
    listener: @escaping (QuerySnapshot?, Error?) -> Void
  ) -> any ListenerRegistration {
    addSnapshotListener(
      options: SnapshotListenOptions(includeMetadataChanges: includeMetadataChanges, source: .default),
      listener: listener
    )
  }

  @discardableResult
  @objc(addSnapshotListenerWithOptions:listener:)
  public dynamic func addSnapshotListener(
    options: SnapshotListenOptions,
    listener: @escaping (QuerySnapshot?, Error?) -> Void
  ) -> any ListenerRegistration {
    validateLimitToLastOrThrow()
    if let validationError {
      let listenerBox = UncheckedSendableBox(value: listener)
      let err = validationError
      firestore.dispatchUserCallback {
        listenerBox.value(nil, err)
      }
      return TokenListenerRegistration {}
    }
    let fs = firestore
    let q = self
    let core = coreQuery
    let box = ListenerTokenBox()
    let listenerBox = UncheckedSendableBox(value: listener)
    let includeMetadataChanges = options.includeMetadataChanges
    let listenSource = options.source.coreSource
    fs.enqueueOperation {
      if box.isRemoved { return }
      do {
        let engine = try fs.ensureEngine()
        let token = try await engine.listen(
          to: core,
          includeMetadataChanges: includeMetadataChanges,
          source: listenSource
        ) { result in
          switch result {
          case .failure(let status):
            let mapped = FirestoreErrorMapper.map(status)
            fs.dispatchUserCallback {
              box.invokeIfActive {
                listenerBox.value(nil, mapped)
              }
            }
          case .success(let viewSnap):
            let snap = QuerySnapshot(firestore: fs, query: q, snapshot: viewSnap)
            fs.dispatchUserCallback {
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
        let mapped = FirestoreErrorMapper.map(error)
        fs.dispatchUserCallback {
          box.invokeIfActive {
            listenerBox.value(nil, mapped)
          }
        }
      }
    }
    return TokenListenerRegistration {
      let maybeToken = box.markRemoved()
      if let token = maybeToken {
        fs.enqueueOperation {
          if let engine = try? fs.ensureEngine() {
            try? await engine.unlisten(token: token)
          }
        }
      }
    }
  }

  public var snapshots: AsyncThrowingStream<QuerySnapshot, any Error> {
    snapshots(includeMetadataChanges: false)
  }

  public func snapshots(includeMetadataChanges: Bool) -> AsyncThrowingStream<QuerySnapshot, any Error> {
    AsyncThrowingStream { continuation in
      let reg = self.addSnapshotListener(includeMetadataChanges: includeMetadataChanges) { snap, err in
        if let err {
          continuation.finish(throwing: err)
        } else if let snap {
          continuation.yield(snap)
        }
      }
      let regBox = UncheckedSendableBox<any ListenerRegistration>(value: reg)
      continuation.onTermination = { _ in
        regBox.value.remove()
      }
    }
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? Query else { return false }
    return firestore === other.firestore && coreQuery == other.coreQuery
  }

  public override var hash: Int {
    coreQuery.canonicalID.hashValue
  }
}

