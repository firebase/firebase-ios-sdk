internal import FirestoreCore
import Foundation

// MARK: - WriteBatch

/// A write batch used to perform multiple writes as a single atomic unit.
// SAFETY: All mutable write accumulation and commit flags are protected by an internal `NSLock`.
@objc(FIRWriteBatch)
public final class WriteBatch: NSObject, @unchecked Sendable {
  private let firestore: Firestore
  private let lock = NSLock()
  private var mutations: [Mutation] = []
  private var committed = false
  private var deferredError: NSError?

  init(firestore: Firestore) {
    self.firestore = firestore
    super.init()
  }

  private func validateDocument(_ document: DocumentReference) {
    if document.firestore !== firestore {
      throwInvalidArgument("Provided document reference is from a different Cloud Firestore instance.")
    }
  }

  private func appendMutation(_ build: () throws -> Mutation) {
    lock.lock()
    let alreadyCommitted = committed
    lock.unlock()
    if alreadyCommitted {
      throwIllegalState("A write batch can no longer be used after commit has been called.")
    }
    let mutation: Mutation
    do {
      mutation = try build()
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    lock.lock()
    defer { lock.unlock() }
    mutations.append(mutation)
  }

  @discardableResult
  public func setData(_ data: [String: Any], forDocument document: DocumentReference) -> WriteBatch {
    validateDocument(document)
    let dbID = firestore.databaseID
    appendMutation {
      let parsed = try UserDataConverter.parseSetData(data, databaseID: dbID)
      return .set(key: document.key, data: parsed.data, precondition: .none, transforms: parsed.transforms)
    }
    return self
  }

  @discardableResult
  @objc(setData:forDocument:)
  public func _objcSetData(_ rawData: Any?, forDocument document: DocumentReference) -> WriteBatch {
    guard let data = rawData as? [String: Any] else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return setData(data, forDocument: document)
  }

  @discardableResult
  public func setData(
    _ data: [String: Any],
    forDocument document: DocumentReference,
    merge: Bool
  ) -> WriteBatch {
    if !merge {
      return setData(data, forDocument: document)
    }
    validateDocument(document)
    let dbID = firestore.databaseID
    appendMutation {
      let parsed = try UserDataConverter.parseMergeData(data, databaseID: dbID)
      return .patch(
        key: document.key,
        data: parsed.data,
        mask: parsed.fieldMask ?? [],
        precondition: .none,
        transforms: parsed.transforms
      )
    }
    return self
  }

  @discardableResult
  @objc(setData:forDocument:merge:)
  public func _objcSetData(
    _ rawData: Any?,
    forDocument document: DocumentReference,
    merge: Bool
  ) -> WriteBatch {
    guard let data = rawData as? [String: Any] else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return setData(data, forDocument: document, merge: merge)
  }

  @discardableResult
  public func setData(
    _ data: [String: Any],
    forDocument document: DocumentReference,
    mergeFields: [Any]
  ) -> WriteBatch {
    validateDocument(document)
    let dbID = firestore.databaseID
    appendMutation {
      let parsed = try UserDataConverter.parseMergeData(data, mergeFields: mergeFields, databaseID: dbID)
      return .patch(
        key: document.key,
        data: parsed.data,
        mask: parsed.fieldMask ?? [],
        precondition: .none,
        transforms: parsed.transforms
      )
    }
    return self
  }

  @discardableResult
  @objc(setData:forDocument:mergeFields:)
  public func _objcSetData(
    _ rawData: Any?,
    forDocument document: DocumentReference,
    mergeFields: [Any]
  ) -> WriteBatch {
    guard let data = rawData as? [String: Any] else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return setData(data, forDocument: document, mergeFields: mergeFields)
  }

  @discardableResult
  public func updateData(_ fields: [AnyHashable: Any], forDocument document: DocumentReference) -> WriteBatch {
    validateDocument(document)
    let dbID = firestore.databaseID
    appendMutation {
      let (obj, mask, transforms) = try UserDataConverter.parseUpdateData(fields, databaseID: dbID)
      return .patch(key: document.key, data: obj, mask: mask, precondition: .exists(true), transforms: transforms)
    }
    return self
  }

  @discardableResult
  @objc(updateData:forDocument:)
  public func _objcUpdateData(_ rawFields: Any?, forDocument document: DocumentReference) -> WriteBatch {
    guard let fields = rawFields as? [AnyHashable: Any] else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return updateData(fields, forDocument: document)
  }

  @discardableResult
  @objc(deleteDocument:)
  public func deleteDocument(_ document: DocumentReference) -> WriteBatch {
    validateDocument(document)
    appendMutation {
      .delete(key: document.key, precondition: .none)
    }
    return self
  }

  func appendParsedMutation(_ mutation: Mutation) {
    appendMutation { mutation }
  }

  public func commit() async throws {
    let (batchMutations, err, wasCommitted): ([Mutation], NSError?, Bool) = {
      lock.lock()
      defer { lock.unlock() }
      if committed { return ([], nil, true) }
      committed = true
      return (mutations, deferredError, false)
    }()
    if wasCommitted {
      throwIllegalState("A write batch can no longer be used after commit has been called.")
    }
    if let err { throw err }
    if batchMutations.isEmpty { return }
    let engine = try firestore.ensureEngine()
    do {
      try await engine.writeAndWait(batchMutations)
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  @objc public func commit() {
    commit(completion: nil)
  }

  @objc(commitWithCompletion:)
  public func commit(completion: ((Error?) -> Void)?) {
    let (batchMutations, err, wasCommitted): ([Mutation], NSError?, Bool) = {
      lock.lock()
      defer { lock.unlock() }
      if committed { return ([], nil, true) }
      committed = true
      return (mutations, deferredError, false)
    }()
    if wasCommitted {
      throwIllegalState("A write batch can no longer be used after commit has been called.")
    }
    let completionBox = completion.map(UncheckedSendableBox.init)
    let fs = firestore
    if let err {
      if let completionBox {
        fs.dispatchUserCallback {
          completionBox.value(err)
        }
      }
      return
    }
    fs.enqueueOperation {
      if batchMutations.isEmpty {
        if let completionBox {
          fs.dispatchUserCallback {
            completionBox.value(nil)
          }
        }
        return
      }
      do {
        let engine = try fs.ensureEngine()
        _ = try await engine.write(batchMutations) { status in
          guard let completionBox else { return }
          let mapped: Error? =
            if let status, status.code != .ok {
              FirestoreErrorMapper.map(status)
            } else {
              nil
            }
          fs.dispatchUserCallback {
            completionBox.value(mapped)
          }
        }
      } catch {
        guard let completionBox else { return }
        let mapped = FirestoreErrorMapper.map(error)
        fs.dispatchUserCallback {
          completionBox.value(mapped)
        }
      }
    }
  }
}

// MARK: - TransactionOptions & Transaction

/// Options to customize transaction execution, such as maximum retry attempts.
// SAFETY: `maxAttempts` is configured before passing options to `runTransaction`, matching ObjC `NSCopying` semantics.
@objc(FIRTransactionOptions)
public final class TransactionOptions: NSObject, NSCopying, @unchecked Sendable {
  private var _maxAttempts: Int = 5

  @objc public var maxAttempts: Int {
    get { _maxAttempts }
    set {
      if newValue <= 0 || newValue > Int(Int32.max) {
        NSException(
          name: NSExceptionName(rawValue: "FIRInvalidArgumentException"),
          reason: "Max attempts must be between 1 and \(Int32.max).",
          userInfo: nil
        ).raise()
        return
      }
      _maxAttempts = newValue
    }
  }

  @objc public override init() {
    super.init()
  }

  public init(maxAttempts: Int) {
    super.init()
    self.maxAttempts = maxAttempts
  }

  public func copy(with zone: NSZone? = nil) -> Any {
    let copy = TransactionOptions()
    copy._maxAttempts = _maxAttempts
    return copy
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? TransactionOptions else { return false }
    return _maxAttempts == other._maxAttempts
  }

  public override var hash: Int {
    _maxAttempts.hashValue
  }
}

/// Provides methods to read and write data within an atomic Firestore transaction.
// SAFETY: All reads and writes delegate through the actor-isolated `TransactionContext` and synchronized `NSLock`.
@objc(FIRTransaction)
public final class Transaction: NSObject, @unchecked Sendable {
  let firestore: Firestore
  let context: TransactionContext

  private enum PendingOp: Sendable {
    case set(DocumentKey, ObjectValue, Set<FirestoreCore.FieldPath>?, [FieldTransform])
    case update(DocumentKey, ObjectValue, Set<FirestoreCore.FieldPath>, [FieldTransform])
    case delete(DocumentKey)
  }

  private let lock = NSLock()
  private var pendingOps: [PendingOp] = []
  private var deferredError: NSError?

  init(firestore: Firestore, context: TransactionContext) {
    self.firestore = firestore
    self.context = context
    super.init()
  }

  private func validateDocument(_ document: DocumentReference) {
    if document.firestore !== firestore {
      throwInvalidArgument("Provided document reference is from a different Cloud Firestore instance.")
    }
  }

  public func getDocument(_ document: DocumentReference) async throws -> DocumentSnapshot {
    validateDocument(document)
    if firestore.isTerminated {
      throw FirestoreErrorCode.failedPrecondition.makeNSError(
        description: "The client has already been terminated."
      )
    }
    try await flushPendingOps()
    do {
      let docs = try await context.lookup([document.key])
      let doc = docs.first
      let found = (doc?.isFoundDocument == true) ? doc : nil
      return DocumentSnapshot(
        firestore: firestore,
        key: document.key,
        document: found,
        metadata: SnapshotMetadata.shared(hasPendingWrites: false, isFromCache: false)
      )
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  /// Synchronous transaction read intended for Objective-C `(Transaction, NSErrorPointer)` blocks
  /// executing on Firestore's dedicated non-cooperative transaction worker queue.
  /// Swift `async` transaction closures should call `try await transaction.getDocument(_:)`.
  @objc(getDocument:error:)
  public func getDocument(_ document: DocumentReference) throws -> DocumentSnapshot {
    validateDocument(document)
    // SAFETY: `value` is written once and read after synchronization under an internal `NSLock`.
    final class LockedResultBox: @unchecked Sendable {
      // SAFETY: All accesses to `result` are serialized by `lock`.
      private let lock = NSLock()
      private var result: Result<DocumentSnapshot, Error>?

      func store(_ value: Result<DocumentSnapshot, Error>) {
        lock.lock()
        result = value
        lock.unlock()
      }

      func load() -> Result<DocumentSnapshot, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return result
      }
    }
    let sem = DispatchSemaphore(value: 0)
    let holder = LockedResultBox()
    let selfRef = self
    Task.detached(priority: .userInitiated) {
      do {
        holder.store(.success(try await selfRef.getDocument(document)))
      } catch {
        holder.store(.failure(error))
      }
      sem.signal()
    }
    sem.wait()
    guard let outcome = holder.load() else {
      throw FirestoreErrorCode.internal.makeNSError(description: "Transaction getDocument did not produce a result.")
    }
    switch outcome {
    case .success(let snap): return snap
    case .failure(let err): throw err
    }
  }

  @discardableResult
  public func setData(_ data: [String: Any], forDocument document: DocumentReference) -> Transaction {
    validateDocument(document)
    recordOp {
      let parsed = try UserDataConverter.parseSetData(data, databaseID: firestore.databaseID)
      return .set(document.key, parsed.data, nil, parsed.transforms)
    }
    return self
  }

  @discardableResult
  @objc(setData:forDocument:)
  public func _objcSetData(_ rawData: Any?, forDocument document: DocumentReference) -> Transaction {
    guard let data = rawData as? [String: Any] else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return setData(data, forDocument: document)
  }

  @discardableResult
  public func setData(
    _ data: [String: Any],
    forDocument document: DocumentReference,
    merge: Bool
  ) -> Transaction {
    if !merge {
      return setData(data, forDocument: document)
    }
    validateDocument(document)
    recordOp {
      let parsed = try UserDataConverter.parseMergeData(data, databaseID: firestore.databaseID)
      return .set(document.key, parsed.data, parsed.fieldMask ?? [], parsed.transforms)
    }
    return self
  }

  @discardableResult
  @objc(setData:forDocument:merge:)
  public func _objcSetData(
    _ rawData: Any?,
    forDocument document: DocumentReference,
    merge: Bool
  ) -> Transaction {
    guard let data = rawData as? [String: Any] else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return setData(data, forDocument: document, merge: merge)
  }

  @discardableResult
  public func setData(
    _ data: [String: Any],
    forDocument document: DocumentReference,
    mergeFields: [Any]
  ) -> Transaction {
    validateDocument(document)
    recordOp {
      let parsed = try UserDataConverter.parseMergeData(data, mergeFields: mergeFields, databaseID: firestore.databaseID)
      return .set(document.key, parsed.data, parsed.fieldMask ?? [], parsed.transforms)
    }
    return self
  }

  @discardableResult
  @objc(setData:forDocument:mergeFields:)
  public func _objcSetData(
    _ rawData: Any?,
    forDocument document: DocumentReference,
    mergeFields: [Any]
  ) -> Transaction {
    guard let data = rawData as? [String: Any] else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return setData(data, forDocument: document, mergeFields: mergeFields)
  }

  @discardableResult
  public func updateData(_ fields: [AnyHashable: Any], forDocument document: DocumentReference) -> Transaction {
    validateDocument(document)
    recordOp {
      let (obj, mask, transforms) = try UserDataConverter.parseUpdateData(fields, databaseID: firestore.databaseID)
      return .update(document.key, obj, mask, transforms)
    }
    return self
  }

  @discardableResult
  @objc(updateData:forDocument:)
  public func _objcUpdateData(_ rawFields: Any?, forDocument document: DocumentReference) -> Transaction {
    guard let fields = rawFields as? [AnyHashable: Any] else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return updateData(fields, forDocument: document)
  }

  @discardableResult
  @objc(deleteDocument:)
  public func deleteDocument(_ document: DocumentReference) -> Transaction {
    validateDocument(document)
    recordOp { .delete(document.key) }
    return self
  }

  func recordSet(key: DocumentKey, data: ObjectValue, mergeMask: Set<FirestoreCore.FieldPath>?, transforms: [FieldTransform]) {
    recordOp { .set(key, data, mergeMask, transforms) }
  }

  private func recordOp(_ build: () throws -> PendingOp) {
    let op: PendingOp
    do {
      op = try build()
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    lock.lock()
    defer { lock.unlock() }
    pendingOps.append(op)
  }

  func flushPendingOps() async throws {
    let (ops, err): ([PendingOp], NSError?) = {
      lock.lock()
      defer { lock.unlock() }
      let taken = pendingOps
      pendingOps.removeAll()
      return (taken, deferredError)
    }()
    if let err { throw err }
    for op in ops {
      do {
        switch op {
        case .set(let key, let data, let mask, let transforms):
          try await context.set(key, data: data, mergeMask: mask, transforms: transforms)
        case .update(let key, let data, let mask, let transforms):
          try await context.update(key, data: data, mask: mask, transforms: transforms)
        case .delete(let key):
          try await context.delete(key)
        }
      } catch {
        throw FirestoreErrorMapper.map(error)
      }
    }
  }
}
