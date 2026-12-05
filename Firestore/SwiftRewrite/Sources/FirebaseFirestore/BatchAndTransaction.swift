import FirestoreCore
import Foundation

// MARK: - WriteBatch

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

  private func appendMutation(_ build: () throws -> Mutation) {
    lock.lock()
    defer { lock.unlock() }
    precondition(!committed, "A write batch can no longer be used after commit has been called.")
    if deferredError != nil { return }
    do {
      mutations.append(try build())
    } catch {
      deferredError = FirestoreErrorMapper.map(error)
    }
  }

  @discardableResult
  @objc(setData:forDocument:)
  public func setData(_ data: [String: Any], forDocument document: DocumentReference) -> WriteBatch {
    let dbID = firestore.databaseID
    appendMutation {
      let parsed = try UserDataConverter.parseSetData(data, databaseID: dbID)
      return .set(key: document.key, data: parsed.data, precondition: .none, transforms: parsed.transforms)
    }
    return self
  }

  @discardableResult
  @objc(setData:forDocument:merge:)
  public func setData(
    _ data: [String: Any],
    forDocument document: DocumentReference,
    merge: Bool
  ) -> WriteBatch {
    if !merge {
      return setData(data, forDocument: document)
    }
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
  @objc(setData:forDocument:mergeFields:)
  public func setData(
    _ data: [String: Any],
    forDocument document: DocumentReference,
    mergeFields: [Any]
  ) -> WriteBatch {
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
  @objc(updateData:forDocument:)
  public func updateData(_ fields: [AnyHashable: Any], forDocument document: DocumentReference) -> WriteBatch {
    let dbID = firestore.databaseID
    appendMutation {
      let (obj, mask, transforms) = try UserDataConverter.parseUpdateData(fields, databaseID: dbID)
      return .patch(key: document.key, data: obj, mask: mask, precondition: .exists(true), transforms: transforms)
    }
    return self
  }

  @discardableResult
  @objc(deleteDocument:)
  public func deleteDocument(_ document: DocumentReference) -> WriteBatch {
    appendMutation {
      .delete(key: document.key, precondition: .none)
    }
    return self
  }

  func appendParsedMutation(_ mutation: Mutation) {
    appendMutation { mutation }
  }

  public func commit() async throws {
    let (batchMutations, err): ([Mutation], NSError?) = {
      lock.lock()
      defer { lock.unlock() }
      precondition(!committed, "A write batch can no longer be used after commit has been called.")
      committed = true
      return (mutations, deferredError)
    }()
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
    let selfRef = self
    let completionBox = completion.map(AnySendableBox.init)
    Task {
      let done = completionBox?.value as? (Error?) -> Void
      do {
        try await selfRef.commit()
        done?(nil)
      } catch {
        done?(error)
      }
    }
  }
}

// MARK: - TransactionOptions & Transaction

@objc(FIRTransactionOptions)
public final class TransactionOptions: NSObject, @unchecked Sendable {
  @objc public var maxAttempts: Int = 5

  public override init() {
    super.init()
  }

  public init(maxAttempts: Int) {
    self.maxAttempts = maxAttempts
    super.init()
  }
}

@objc(FIRTransaction)
public final class Transaction: NSObject, @unchecked Sendable {
  let firestore: Firestore
  let context: TransactionContext

  private enum PendingOp: Sendable {
    case set(DocumentKey, ObjectValue, Set<FieldPath>?, [FieldTransform])
    case update(DocumentKey, ObjectValue, Set<FieldPath>, [FieldTransform])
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

  public func getDocument(_ document: DocumentReference) async throws -> DocumentSnapshot {
    try await flushPendingOps()
    do {
      let docs = try await context.lookup([document.key])
      let doc = docs.first
      let found = (doc?.isFoundDocument == true) ? doc : nil
      return DocumentSnapshot(
        firestore: firestore,
        key: document.key,
        document: found,
        metadata: SnapshotMetadata(hasPendingWrites: false, isFromCache: false)
      )
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  @objc(getDocument:error:)
  public func getDocument(_ document: DocumentReference) throws -> DocumentSnapshot {
    final class ResultHolder: @unchecked Sendable {
      var result: Result<DocumentSnapshot, Error>?
    }
    let sem = DispatchSemaphore(value: 0)
    let holder = ResultHolder()
    let selfRef = self
    Task.detached {
      do {
        holder.result = .success(try await selfRef.getDocument(document))
      } catch {
        holder.result = .failure(error)
      }
      sem.signal()
    }
    sem.wait()
    switch holder.result! {
    case .success(let snap): return snap
    case .failure(let err): throw err
    }
  }

  @discardableResult
  @objc(setData:forDocument:)
  public func setData(_ data: [String: Any], forDocument document: DocumentReference) -> Transaction {
    recordOp {
      let parsed = try UserDataConverter.parseSetData(data, databaseID: firestore.databaseID)
      return .set(document.key, parsed.data, nil, parsed.transforms)
    }
    return self
  }

  @discardableResult
  @objc(setData:forDocument:merge:)
  public func setData(
    _ data: [String: Any],
    forDocument document: DocumentReference,
    merge: Bool
  ) -> Transaction {
    if !merge {
      return setData(data, forDocument: document)
    }
    recordOp {
      let parsed = try UserDataConverter.parseMergeData(data, databaseID: firestore.databaseID)
      return .set(document.key, parsed.data, parsed.fieldMask ?? [], parsed.transforms)
    }
    return self
  }

  @discardableResult
  @objc(setData:forDocument:mergeFields:)
  public func setData(
    _ data: [String: Any],
    forDocument document: DocumentReference,
    mergeFields: [Any]
  ) -> Transaction {
    recordOp {
      let parsed = try UserDataConverter.parseMergeData(data, mergeFields: mergeFields, databaseID: firestore.databaseID)
      return .set(document.key, parsed.data, parsed.fieldMask ?? [], parsed.transforms)
    }
    return self
  }

  @discardableResult
  @objc(updateData:forDocument:)
  public func updateData(_ fields: [AnyHashable: Any], forDocument document: DocumentReference) -> Transaction {
    recordOp {
      let (obj, mask, transforms) = try UserDataConverter.parseUpdateData(fields, databaseID: firestore.databaseID)
      return .update(document.key, obj, mask, transforms)
    }
    return self
  }

  @discardableResult
  @objc(deleteDocument:)
  public func deleteDocument(_ document: DocumentReference) -> Transaction {
    recordOp { .delete(document.key) }
    return self
  }

  func recordSet(key: DocumentKey, data: ObjectValue, mergeMask: Set<FieldPath>?, transforms: [FieldTransform]) {
    recordOp { .set(key, data, mergeMask, transforms) }
  }

  private func recordOp(_ build: () throws -> PendingOp) {
    lock.lock()
    defer { lock.unlock() }
    if deferredError != nil { return }
    do {
      pendingOps.append(try build())
    } catch {
      deferredError = FirestoreErrorMapper.map(error)
    }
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
