import FirestoreCore
import FirestoreTransport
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

  @objc(collectionWithPath:)
  public func collection(_ collectionPath: String) -> CollectionReference {
    let parsed = (try? ResourcePath.parse(collectionPath)) ?? ResourcePath(canonical: collectionPath)
    let combined = ResourcePath(key.path.segments + parsed.segments)
    precondition(
      combined.segments.count % 2 == 1,
      "Invalid collection reference. Collection references must have an odd number of segments, but \(combined.canonicalString) has \(combined.segments.count)."
    )
    return CollectionReference(firestore: firestore, path: combined)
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

  @objc(setData:completion:)
  public func setData(
    _ documentData: [String: Any],
    completion: ((Error?) -> Void)? = nil
  ) {
    do {
      let parsed = try UserDataConverter.parseSetData(documentData, databaseID: firestore.databaseID)
      enqueueMutation(
        .set(key: key, data: parsed.data, precondition: .none, transforms: parsed.transforms),
        completion: completion
      )
    } catch {
      completion?(FirestoreErrorMapper.map(error))
    }
  }

  @objc(setData:merge:completion:)
  public func setData(
    _ documentData: [String: Any],
    merge: Bool,
    completion: ((Error?) -> Void)? = nil
  ) {
    if !merge {
      setData(documentData, completion: completion)
      return
    }
    do {
      let parsed = try UserDataConverter.parseMergeData(documentData, databaseID: firestore.databaseID)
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
    } catch {
      completion?(FirestoreErrorMapper.map(error))
    }
  }

  @objc(setData:mergeFields:completion:)
  public func setData(
    _ documentData: [String: Any],
    mergeFields: [Any],
    completion: ((Error?) -> Void)? = nil
  ) {
    do {
      let parsed = try UserDataConverter.parseMergeData(
        documentData,
        mergeFields: mergeFields,
        databaseID: firestore.databaseID
      )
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
    } catch {
      completion?(FirestoreErrorMapper.map(error))
    }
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

  @objc(updateData:completion:)
  public func updateData(
    _ fields: [AnyHashable: Any],
    completion: ((Error?) -> Void)? = nil
  ) {
    do {
      let (data, mask, transforms) = try UserDataConverter.parseUpdateData(fields, databaseID: firestore.databaseID)
      enqueueMutation(
        .patch(key: key, data: data, mask: mask, precondition: .exists(true), transforms: transforms),
        completion: completion
      )
    } catch {
      completion?(FirestoreErrorMapper.map(error))
    }
  }

  public func delete() async throws {
    let engine = try firestore.ensureEngine()
    do {
      try await engine.writeAndWait([.delete(key: key, precondition: .none)])
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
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
          let done = completionBox?.value as? (Error?) -> Void
          if let status, status.code != .ok {
            done?(FirestoreErrorMapper.map(status))
          } else {
            done?(nil)
          }
        }
      } catch {
        let done = completionBox?.value as? (Error?) -> Void
        done?(FirestoreErrorMapper.map(error))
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
      let (doc, isFromCache) = try await engine.getDocument(key: key, source: source.coreSource)
      let meta = SnapshotMetadata(
        hasPendingWrites: doc.isFoundDocument && (doc.hasLocalMutations || doc.hasCommittedMutations),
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

  @objc(getDocumentWithSource:completion:)
  public func getDocument(
    source: FirestoreSource = .default,
    completion: @escaping (DocumentSnapshot?, Error?) -> Void
  ) {
    let selfRef = self
    let completionBox = AnySendableBox(value: completion)
    firestore.enqueueOperation {
      let done = completionBox.value as! (DocumentSnapshot?, Error?) -> Void
      do {
        let snap = try await selfRef.getDocumentDirect(source: source)
        done(snap, nil)
      } catch {
        done(nil, error)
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
          let cb = listenerBox.value as! (DocumentSnapshot?, Error?) -> Void
          switch result {
          case .failure(let status):
            cb(nil, FirestoreErrorMapper.map(status))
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
            cb(snap, nil)
          }
        }
        if box.setTokenOrAlreadyRemoved(token) {
          try? await engine.unlisten(token: token)
        }
      } catch {
        let cb = listenerBox.value as! (DocumentSnapshot?, Error?) -> Void
        cb(nil, FirestoreErrorMapper.map(error))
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

  @objc(queryWhereFilter:)
  public func whereFilter(_ filter: Filter) -> Query {
    do {
      let coreFilter = try filter.toCoreFilter(
        databaseID: firestore.databaseID,
        collectionPath: coreQuery.path,
        isCollectionGroup: coreQuery.collectionGroup != nil
      )
      return derived(filters: coreQuery.filters + [coreFilter])
    } catch {
      return derived(error: FirestoreErrorMapper.map(error))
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

  public func whereField(_ path: FieldPath, isEqualTo value: Any) -> Query {
    whereFilter(.whereField(path, isEqualTo: value))
  }

  public func whereField(_ path: FieldPath, isNotEqualTo value: Any) -> Query {
    whereFilter(.whereField(path, isNotEqualTo: value))
  }

  public func whereField(_ path: FieldPath, isLessThan value: Any) -> Query {
    whereFilter(.whereField(path, isLessThan: value))
  }

  public func whereField(_ path: FieldPath, isLessThanOrEqualTo value: Any) -> Query {
    whereFilter(.whereField(path, isLessThanOrEqualTo: value))
  }

  public func whereField(_ path: FieldPath, isGreaterThan value: Any) -> Query {
    whereFilter(.whereField(path, isGreaterThan: value))
  }

  public func whereField(_ path: FieldPath, isGreaterThanOrEqualTo value: Any) -> Query {
    whereFilter(.whereField(path, isGreaterThanOrEqualTo: value))
  }

  public func whereField(_ path: FieldPath, arrayContains value: Any) -> Query {
    whereFilter(.whereField(path, arrayContains: value))
  }

  public func whereField(_ path: FieldPath, arrayContainsAny values: [Any]) -> Query {
    whereFilter(.whereField(path, arrayContainsAny: values))
  }

  public func whereField(_ path: FieldPath, in values: [Any]) -> Query {
    whereFilter(.whereField(path, in: values))
  }

  public func whereField(_ path: FieldPath, notIn values: [Any]) -> Query {
    whereFilter(.whereField(path, notIn: values))
  }

  // MARK: Ordering & Limits

  @objc(queryOrderedByField:descending:)
  public func order(by field: String, descending: Bool = false) -> Query {
    do {
      let fp = try UserDataConverter.parseDottedFieldPath(field)
      return order(by: fp, descending: descending)
    } catch {
      return derived(error: FirestoreErrorMapper.map(error))
    }
  }

  public func order(by path: FieldPath, descending: Bool = false) -> Query {
    let ob = OrderBy(field: path, direction: descending ? .descending : .ascending)
    return derived(orderBy: coreQuery.orderBy + [ob])
  }

  @objc(queryLimitedTo:)
  public func limit(to limit: Int) -> Query {
    precondition(limit > 0, "Invalid Query. Query limit (\(limit)) is invalid. Limit must be positive.")
    return derived(limit: .some(limit), limitType: .first)
  }

  @objc(queryLimitedToLast:)
  public func limit(toLast limit: Int) -> Query {
    precondition(limit > 0, "Invalid Query. Query limit (\(limit)) is invalid. Limit must be positive.")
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
            description: "Invalid query. You are trying to start or end a query using a document for which the field '\(ob.field.serverFormatString)' is not set."
          )
        }
        values.append(v)
      }
    }
    return Bound(position: values, inclusive: inclusive)
  }

  private func boundFromFieldValues(_ fieldValues: [Any], inclusive: Bool) throws -> Bound {
    let orders = coreQuery.normalizedOrderBys()
    guard fieldValues.count <= orders.count else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Too many arguments provided to startAt/startAfter/endAt/endBefore."
      )
    }
    var values: [FirestoreValue] = []
    values.reserveCapacity(fieldValues.count)
    for (idx, raw) in fieldValues.enumerated() {
      let ob = orders[idx]
      if ob.field.isKeyFieldPath {
        values.append(
          try UserDataConverter.parseSingleDocumentKeyValue(
            raw,
            databaseID: firestore.databaseID,
            collectionPath: coreQuery.path,
            isCollectionGroup: coreQuery.collectionGroup != nil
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
      return derived(error: FirestoreErrorMapper.map(error))
    }
  }

  @objc(queryStartingAfterDocument:)
  public func start(afterDocument document: DocumentSnapshot) -> Query {
    do {
      return derived(startAt: .some(try boundFromSnapshot(document, inclusive: false)))
    } catch {
      return derived(error: FirestoreErrorMapper.map(error))
    }
  }

  @objc(queryEndingAtDocument:)
  public func end(atDocument document: DocumentSnapshot) -> Query {
    do {
      return derived(endAt: .some(try boundFromSnapshot(document, inclusive: true)))
    } catch {
      return derived(error: FirestoreErrorMapper.map(error))
    }
  }

  @objc(queryEndingBeforeDocument:)
  public func end(beforeDocument document: DocumentSnapshot) -> Query {
    do {
      return derived(endAt: .some(try boundFromSnapshot(document, inclusive: false)))
    } catch {
      return derived(error: FirestoreErrorMapper.map(error))
    }
  }

  @objc(queryStartingAtValues:)
  public func start(at fieldValues: [Any]) -> Query {
    do {
      return derived(startAt: .some(try boundFromFieldValues(fieldValues, inclusive: true)))
    } catch {
      return derived(error: FirestoreErrorMapper.map(error))
    }
  }

  @objc(queryStartingAfterValues:)
  public func start(after fieldValues: [Any]) -> Query {
    do {
      return derived(startAt: .some(try boundFromFieldValues(fieldValues, inclusive: false)))
    } catch {
      return derived(error: FirestoreErrorMapper.map(error))
    }
  }

  @objc(queryEndingAtValues:)
  public func end(at fieldValues: [Any]) -> Query {
    do {
      return derived(endAt: .some(try boundFromFieldValues(fieldValues, inclusive: true)))
    } catch {
      return derived(error: FirestoreErrorMapper.map(error))
    }
  }

  @objc(queryEndingBeforeValues:)
  public func end(before fieldValues: [Any]) -> Query {
    do {
      return derived(endAt: .some(try boundFromFieldValues(fieldValues, inclusive: false)))
    } catch {
      return derived(error: FirestoreErrorMapper.map(error))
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

  @objc(getDocumentsWithSource:completion:)
  public func getDocuments(
    source: FirestoreSource = .default,
    completion: @escaping (QuerySnapshot?, Error?) -> Void
  ) {
    let selfRef = self
    let completionBox = AnySendableBox(value: completion)
    firestore.enqueueOperation {
      let done = completionBox.value as! (QuerySnapshot?, Error?) -> Void
      do {
        let snap = try await selfRef.getDocumentsDirect(source: source)
        done(snap, nil)
      } catch {
        done(nil, error)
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
    if let validationError {
      listener(nil, validationError)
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
          let cb = listenerBox.value as! (QuerySnapshot?, Error?) -> Void
          switch result {
          case .failure(let status):
            cb(nil, FirestoreErrorMapper.map(status))
          case .success(let viewSnap):
            cb(QuerySnapshot(firestore: fs, query: q, snapshot: viewSnap), nil)
          }
        }
        if box.setTokenOrAlreadyRemoved(token) {
          try? await engine.unlisten(token: token)
        }
      } catch {
        let cb = listenerBox.value as! (QuerySnapshot?, Error?) -> Void
        cb(nil, FirestoreErrorMapper.map(error))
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

  @objc(documentWithPath:)
  public func document(_ documentPath: String) -> DocumentReference {
    let parsed = (try? ResourcePath.parse(documentPath)) ?? ResourcePath(canonical: documentPath)
    let combined = ResourcePath(coreQuery.path.segments + parsed.segments)
    precondition(
      combined.segments.count % 2 == 0 && !combined.segments.isEmpty,
      "Invalid document reference. Document references must have an even number of segments, but \(combined.canonicalString) has \(combined.segments.count)."
    )
    return DocumentReference(firestore: firestore, key: DocumentKey(path: combined))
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
