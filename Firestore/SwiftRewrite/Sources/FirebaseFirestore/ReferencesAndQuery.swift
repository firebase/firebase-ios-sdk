internal import FirestoreCore
internal import FirestoreTransport
import Foundation

final class TokenListenerRegistration: NSObject, ListenerRegistration, @unchecked Sendable {
  private let lock = NSLock()
  private var removed = false
  private var removeAction: (@Sendable () -> Void)?

  init(onRemove: @escaping @Sendable () -> Void) {
    self.removeAction = onRemove
    super.init()
  }

  @objc public func remove() {
    let action: (@Sendable () -> Void)?
    lock.lock()
    if removed {
      action = nil
    } else {
      removed = true
      action = removeAction
      removeAction = nil
    }
    lock.unlock()
    action?()
  }
}

// MARK: - DocumentReference

@objc(FIRDocumentReference)
public final class DocumentReference: NSObject, @unchecked Sendable {
  @objc public let firestore: Firestore
  let key: DocumentKey

  init(firestore: Firestore, key: DocumentKey) {
    self.firestore = firestore
    self.key = key
    super.init()
  }

  @objc public var documentID: String { key.documentID }
  @objc public var path: String { key.canonicalString }

  @objc public var parent: CollectionReference {
    CollectionReference(firestore: firestore, path: key.collectionPath)
  }

  public func collection(_ collectionPath: String) -> CollectionReference {
    let parsed = parseValidatedResourcePath(collectionPath, kind: "Collection")
    let combined = ResourcePath(key.path.segments + parsed.segments)
    if combined.segments.count % 2 != 1 {
      throwInvalidArgument(
        "Invalid collection reference. Collection references must have an odd number of segments, but \(combined.canonicalString) has \(combined.segments.count)"
      )
    }
    return CollectionReference(firestore: firestore, path: combined)
  }

  @objc(collectionWithPath:)
  public func _objcCollection(_ collectionPath: String?) -> CollectionReference {
    guard let collectionPath else {
      throwInvalidArgument("Collection path cannot be nil.")
    }
    return collection(collectionPath)
  }

  // MARK: Writes

  public func setData(_ documentData: [String: Any]) async throws {
    let parsed = try UserDataConverter.parseSetData(documentData, databaseID: firestore.databaseID)
    let engine = try firestore.ensureEngine()
    do {
      try await engine.writeAndWait([
        .set(key: key, data: parsed.data, precondition: .none, transforms: parsed.transforms)
      ])
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  public func setData(_ documentData: [String: Any], merge: Bool) async throws {
    if !merge {
      try await setData(documentData)
      return
    }
    let parsed = try UserDataConverter.parseMergeData(documentData, databaseID: firestore.databaseID)
    let engine = try firestore.ensureEngine()
    do {
      try await engine.writeAndWait([
        .patch(
          key: key,
          data: parsed.data,
          mask: parsed.fieldMask ?? [],
          precondition: .none,
          transforms: parsed.transforms
        )
      ])
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  public func setData(_ documentData: [String: Any], mergeFields: [Any]) async throws {
    let parsed = try UserDataConverter.parseMergeData(
      documentData,
      mergeFields: mergeFields,
      databaseID: firestore.databaseID
    )
    let engine = try firestore.ensureEngine()
    do {
      try await engine.writeAndWait([
        .patch(
          key: key,
          data: parsed.data,
          mask: parsed.fieldMask ?? [],
          precondition: .none,
          transforms: parsed.transforms
        )
      ])
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  @objc(setData:)
  public func _objcSetData(_ rawData: Any?) {
    _objcSetData(rawData, completion: nil)
  }

  @objc(setData:merge:)
  public func _objcSetData(_ rawData: Any?, merge: Bool) {
    _objcSetData(rawData, merge: merge, completion: nil)
  }

  @objc(setData:mergeFields:)
  public func _objcSetData(_ rawData: Any?, mergeFields: [Any]) {
    _objcSetData(rawData, mergeFields: mergeFields, completion: nil)
  }

  @objc(setData:completion:)
  public func _objcSetData(
    _ rawData: Any?,
    completion: ((Error?) -> Void)?
  ) {
    guard let documentData = rawData as? [String: Any] else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    setData(documentData, completion: completion)
  }

  @objc(setData:merge:completion:)
  public func _objcSetData(
    _ rawData: Any?,
    merge: Bool,
    completion: ((Error?) -> Void)?
  ) {
    guard let documentData = rawData as? [String: Any] else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    setData(documentData, merge: merge, completion: completion)
  }

  @objc(setData:mergeFields:completion:)
  public func _objcSetData(
    _ rawData: Any?,
    mergeFields: [Any],
    completion: ((Error?) -> Void)?
  ) {
    guard let documentData = rawData as? [String: Any] else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    setData(documentData, mergeFields: mergeFields, completion: completion)
  }

  public func setData(
    _ documentData: [String: Any],
    completion: ((Error?) -> Void)? = nil
  ) {
    let parsed: ParsedSetData
    do {
      parsed = try UserDataConverter.parseSetData(documentData, databaseID: firestore.databaseID)
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    enqueueMutation(
      .set(key: key, data: parsed.data, precondition: .none, transforms: parsed.transforms),
      completion: completion
    )
  }

  public func setData(
    _ documentData: [String: Any],
    merge: Bool,
    completion: ((Error?) -> Void)? = nil
  ) {
    if !merge {
      setData(documentData, completion: completion)
      return
    }
    let parsed: ParsedSetData
    do {
      parsed = try UserDataConverter.parseMergeData(documentData, databaseID: firestore.databaseID)
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    enqueueMutation(
      .patch(
        key: key,
        data: parsed.data,
        mask: parsed.fieldMask ?? [],
        precondition: .none,
        transforms: parsed.transforms
      ),
      completion: completion
    )
  }

  public func setData(
    _ documentData: [String: Any],
    mergeFields: [Any],
    completion: ((Error?) -> Void)? = nil
  ) {
    let parsed: ParsedSetData
    do {
      parsed = try UserDataConverter.parseMergeData(
        documentData,
        mergeFields: mergeFields,
        databaseID: firestore.databaseID
      )
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    enqueueMutation(
      .patch(
        key: key,
        data: parsed.data,
        mask: parsed.fieldMask ?? [],
        precondition: .none,
        transforms: parsed.transforms
      ),
      completion: completion
    )
  }

  public func updateData(_ fields: [AnyHashable: Any]) async throws {
    let (data, mask, transforms) = try UserDataConverter.parseUpdateData(fields, databaseID: firestore.databaseID)
    let engine = try firestore.ensureEngine()
    do {
      try await engine.writeAndWait([
        .patch(key: key, data: data, mask: mask, precondition: .exists(true), transforms: transforms)
      ])
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  @objc(updateData:)
  public func _objcUpdateData(_ rawFields: Any?) {
    _objcUpdateData(rawFields, completion: nil)
  }

  @objc(updateData:completion:)
  public func _objcUpdateData(
    _ rawFields: Any?,
    completion: ((Error?) -> Void)?
  ) {
    guard let fields = rawFields as? [AnyHashable: Any] else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    updateData(fields, completion: completion)
  }

  public func updateData(
    _ fields: [AnyHashable: Any],
    completion: ((Error?) -> Void)? = nil
  ) {
    let parsed: (data: ObjectValue, mask: Set<FirestoreCore.FieldPath>, transforms: [FieldTransform])
    do {
      parsed = try UserDataConverter.parseUpdateData(fields, databaseID: firestore.databaseID)
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    enqueueMutation(
      .patch(key: key, data: parsed.data, mask: parsed.mask, precondition: .exists(true), transforms: parsed.transforms),
      completion: completion
    )
  }

  public func delete() async throws {
    let engine = try firestore.ensureEngine()
    do {
      try await engine.writeAndWait([.delete(key: key, precondition: .none)])
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  @objc(deleteDocument)
  public func _objcDeleteDocument() {
    delete(completion: nil)
  }

  @objc(deleteDocumentWithCompletion:)
  public func delete(completion: ((Error?) -> Void)? = nil) {
    enqueueMutation(.delete(key: key, precondition: .none), completion: completion)
  }

  func enqueueMutation(_ mutation: Mutation, completion: ((Error?) -> Void)?) {
    let fs = firestore
    let completionBox = completion.map(AnySendableBox.init)
    fs.enqueueOperation {
      do {
        let engine = try fs.ensureEngine()
        _ = try await engine.write([mutation]) { status in
          guard let completionBox else { return }
          let mapped: Error? =
            if let status, status.code != .ok {
              FirestoreErrorMapper.map(status)
            } else {
              nil
            }
          fs.dispatchUserCallback {
            let done = completionBox.value as? (Error?) -> Void
            done?(mapped)
          }
        }
      } catch {
        guard let completionBox else { return }
        let mapped = FirestoreErrorMapper.map(error)
        fs.dispatchUserCallback {
          let done = completionBox.value as? (Error?) -> Void
          done?(mapped)
        }
      }
    }
  }

  // MARK: Reads & Listeners

  @discardableResult
  public func getDocument(source: FirestoreSource = .default) async throws -> DocumentSnapshot {
    await firestore.drainPendingOperations()
    return try await getDocumentDirect(source: source)
  }

  private func getDocumentDirect(source: FirestoreSource) async throws -> DocumentSnapshot {
    let engine = try firestore.ensureEngine()
    do {
      let (doc, isFromCache, hasPendingWrites) = try await engine.getDocument(
        key: key,
        source: source.coreSource
      )
      let meta = SnapshotMetadata(
        hasPendingWrites: hasPendingWrites,
        isFromCache: isFromCache
      )
      return DocumentSnapshot(
        firestore: firestore,
        key: key,
        document: doc.isFoundDocument ? doc : nil,
        metadata: meta
      )
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  @objc(getDocumentWithCompletion:)
  public func _objcGetDocument(completion: @escaping (DocumentSnapshot?, Error?) -> Void) {
    getDocument(source: .default, completion: completion)
  }

  @objc(getDocumentWithSource:completion:)
  public func getDocument(
    source: FirestoreSource = .default,
    completion: @escaping (DocumentSnapshot?, Error?) -> Void
  ) {
    let selfRef = self
    let fs = firestore
    let completionBox = AnySendableBox(value: completion)
    if source == .cache {
      fs.enqueueOperation {
        do {
          let snap = try await selfRef.getDocumentDirect(source: .cache)
          fs.dispatchUserCallback {
            let done = completionBox.value as! (DocumentSnapshot?, Error?) -> Void
            done(snap, nil)
          }
        } catch {
          if fs.isTerminated { return }
          let mapped = error
          fs.dispatchUserCallback {
            let done = completionBox.value as! (DocumentSnapshot?, Error?) -> Void
            done(nil, mapped)
          }
        }
      }
    } else {
      fs.enqueueOperation {
        if fs.isTerminated { return }
        // Launch network read in a detached task so `operationQueue` is never held across RPC awaits.
        Task {
          do {
            let snap = try await selfRef.getDocumentDirect(source: source)
            if fs.isTerminated { return }
            fs.dispatchUserCallback {
              let done = completionBox.value as! (DocumentSnapshot?, Error?) -> Void
              done(snap, nil)
            }
          } catch {
            if fs.isTerminated { return }
            let mapped = error
            fs.dispatchUserCallback {
              let done = completionBox.value as! (DocumentSnapshot?, Error?) -> Void
              done(nil, mapped)
            }
          }
        }
      }
    }
  }

  @discardableResult
  @objc(addSnapshotListener:)
  public dynamic func addSnapshotListener(
    _ listener: @escaping (DocumentSnapshot?, Error?) -> Void
  ) -> any ListenerRegistration {
    addSnapshotListener(includeMetadataChanges: false, listener: listener)
  }

  @discardableResult
  @objc(addSnapshotListenerWithIncludeMetadataChanges:listener:)
  public dynamic func addSnapshotListener(
    includeMetadataChanges: Bool,
    listener: @escaping (DocumentSnapshot?, Error?) -> Void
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
    listener: @escaping (DocumentSnapshot?, Error?) -> Void
  ) -> any ListenerRegistration {
    let fs = firestore
    let docKey = key
    let box = ListenerTokenBox()
    let listenerBox = AnySendableBox(value: listener)
    let includeMetadataChanges = options.includeMetadataChanges
    let listenSource = options.source.coreSource
    fs.enqueueOperation {
      if box.isRemoved { return }
      do {
        let engine = try fs.ensureEngine()
        let token = try await engine.listen(
          to: FirestoreCore.Query(path: docKey.path),
          includeMetadataChanges: includeMetadataChanges,
          source: listenSource
        ) { result in
          switch result {
          case .failure(let status):
            let mapped = FirestoreErrorMapper.map(status)
            fs.dispatchUserCallback {
              guard !box.isRemoved else { return }
              let cb = listenerBox.value as! (DocumentSnapshot?, Error?) -> Void
              cb(nil, mapped)
            }
          case .success(let viewSnap):
            let found = viewSnap.documents.first(where: { $0.key == docKey })
            let meta = SnapshotMetadata(
              hasPendingWrites: found.map { $0.hasLocalMutations || $0.hasCommittedMutations } ?? false,
              isFromCache: viewSnap.isFromCache
            )
            let snap = DocumentSnapshot(
              firestore: fs,
              key: docKey,
              document: found,
              metadata: meta
            )
            fs.dispatchUserCallback {
              guard !box.isRemoved else { return }
              let cb = listenerBox.value as! (DocumentSnapshot?, Error?) -> Void
              cb(snap, nil)
            }
          }
        }
        if box.setTokenOrAlreadyRemoved(token) {
          try? await engine.unlisten(token: token)
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        fs.dispatchUserCallback {
          guard !box.isRemoved else { return }
          let cb = listenerBox.value as! (DocumentSnapshot?, Error?) -> Void
          cb(nil, mapped)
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

  public var snapshots: AsyncThrowingStream<DocumentSnapshot, any Error> {
    snapshots(includeMetadataChanges: false)
  }

  public func snapshots(includeMetadataChanges: Bool) -> AsyncThrowingStream<DocumentSnapshot, any Error> {
    AsyncThrowingStream { continuation in
      let reg = self.addSnapshotListener(includeMetadataChanges: includeMetadataChanges) { snap, err in
        if let err {
          continuation.finish(throwing: err)
        } else if let snap {
          continuation.yield(snap)
        }
      }
      let regBox = AnySendableBox(value: reg)
      continuation.onTermination = { _ in
        (regBox.value as! any ListenerRegistration).remove()
      }
    }
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? DocumentReference else { return false }
    return firestore === other.firestore && key == other.key
  }

  public override var hash: Int {
    key.hashValue
  }
}

final class ListenerTokenBox: @unchecked Sendable {
  private let lock = NSLock()
  private var token: Int32?
  private var removed = false

  var isRemoved: Bool {
    lock.lock()
    defer { lock.unlock() }
    return removed
  }

  /// Returns `true` if already removed before the token arrived.
  func setTokenOrAlreadyRemoved(_ token: Int32) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if removed { return true }
    self.token = token
    return false
  }

  func markRemoved() -> Int32? {
    lock.lock()
    defer { lock.unlock() }
    removed = true
    let t = token
    token = nil
    return t
  }
}

// MARK: - Query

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
    let completionBox = AnySendableBox(value: completion)
    if source == .cache {
      fs.enqueueOperation {
        do {
          let snap = try await selfRef.getDocumentsDirect(source: .cache)
          fs.dispatchUserCallback {
            let done = completionBox.value as! (QuerySnapshot?, Error?) -> Void
            done(snap, nil)
          }
        } catch {
          if fs.isTerminated { return }
          let mapped = error
          fs.dispatchUserCallback {
            let done = completionBox.value as! (QuerySnapshot?, Error?) -> Void
            done(nil, mapped)
          }
        }
      }
    } else {
      fs.enqueueOperation {
        if fs.isTerminated { return }
        // Launch network read in a detached task so `operationQueue` is never held across RPC awaits.
        Task {
          do {
            let snap = try await selfRef.getDocumentsDirect(source: source)
            if fs.isTerminated { return }
            fs.dispatchUserCallback {
              let done = completionBox.value as! (QuerySnapshot?, Error?) -> Void
              done(snap, nil)
            }
          } catch {
            if fs.isTerminated { return }
            let mapped = error
            fs.dispatchUserCallback {
              let done = completionBox.value as! (QuerySnapshot?, Error?) -> Void
              done(nil, mapped)
            }
          }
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
      let listenerBox = AnySendableBox(value: listener)
      let err = validationError
      firestore.dispatchUserCallback {
        let cb = listenerBox.value as! (QuerySnapshot?, Error?) -> Void
        cb(nil, err)
      }
      return TokenListenerRegistration {}
    }
    let fs = firestore
    let q = self
    let core = coreQuery
    let box = ListenerTokenBox()
    let listenerBox = AnySendableBox(value: listener)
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
              guard !box.isRemoved else { return }
              let cb = listenerBox.value as! (QuerySnapshot?, Error?) -> Void
              cb(nil, mapped)
            }
          case .success(let viewSnap):
            let snap = QuerySnapshot(firestore: fs, query: q, snapshot: viewSnap)
            fs.dispatchUserCallback {
              guard !box.isRemoved else { return }
              let cb = listenerBox.value as! (QuerySnapshot?, Error?) -> Void
              cb(snap, nil)
            }
          }
        }
        if box.setTokenOrAlreadyRemoved(token) {
          try? await engine.unlisten(token: token)
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        fs.dispatchUserCallback {
          guard !box.isRemoved else { return }
          let cb = listenerBox.value as! (QuerySnapshot?, Error?) -> Void
          cb(nil, mapped)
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
      let regBox = AnySendableBox(value: reg)
      continuation.onTermination = { _ in
        (regBox.value as! any ListenerRegistration).remove()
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

// MARK: - CollectionReference

@objc(FIRCollectionReference)
public final class CollectionReference: Query, @unchecked Sendable {
  init(firestore: Firestore, path: ResourcePath) {
    super.init(firestore: firestore, coreQuery: FirestoreCore.Query(path: path))
  }

  @objc public var collectionID: String {
    coreQuery.path.lastSegment ?? ""
  }

  @objc public var path: String {
    coreQuery.path.canonicalString
  }

  @objc public var parent: DocumentReference? {
    guard coreQuery.path.segments.count >= 2 else { return nil }
    return DocumentReference(firestore: firestore, key: DocumentKey(path: coreQuery.path.parent))
  }

  @objc(documentWithAutoID)
  public func document() -> DocumentReference {
    document(Self.generateAutoID())
  }

  public func document(_ documentPath: String) -> DocumentReference {
    let parsed = parseValidatedResourcePath(documentPath, kind: "Document")
    let combined = ResourcePath(coreQuery.path.segments + parsed.segments)
    if combined.segments.count % 2 != 0 {
      throwInvalidArgument(
        "Invalid document reference. Document references must have an even number of segments, but \(combined.canonicalString) has \(combined.segments.count)"
      )
    }
    return DocumentReference(firestore: firestore, key: DocumentKey(path: combined))
  }

  @objc(documentWithPath:)
  public func _objcDocument(_ documentPath: String?) -> DocumentReference {
    guard let documentPath else {
      throwInvalidArgument("Document path cannot be nil.")
    }
    return document(documentPath)
  }

  @discardableResult
  @objc(addDocumentWithData:)
  public func _objcAddDocument(data: [String: Any]) -> DocumentReference {
    addDocument(data: data, completion: nil)
  }

  @discardableResult
  @objc(addDocumentWithData:completion:)
  public func addDocument(
    data: [String: Any],
    completion: ((Error?) -> Void)? = nil
  ) -> DocumentReference {
    let ref = document()
    ref.setData(data, completion: completion)
    return ref
  }

  @discardableResult
  public func addDocument(data: [String: Any]) async throws -> DocumentReference {
    let ref = document()
    try await ref.setData(data)
    return ref
  }

  private static let autoIDAlphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")

  static func generateAutoID() -> String {
    var rng = SystemRandomNumberGenerator()
    var chars: [Character] = []
    chars.reserveCapacity(20)
    for _ in 0..<20 {
      let idx = Int.random(in: 0..<autoIDAlphabet.count, using: &rng)
      chars.append(autoIDAlphabet[idx])
    }
    return String(chars)
  }
}
