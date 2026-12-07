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
import Foundation

// MARK: - WriteBatch

/// A write batch used to perform multiple writes as a single atomic unit.
// SAFETY: All mutable write accumulation and commit flags are protected by an internal `NSLock`.
@objc(FIRWriteBatch)
public final class WriteBatch: NSObject, @unchecked Sendable {
  let firestore: Firestore
  private let lock = NSLock()
  private var mutations: [Mutation] = []
  private var committed = false

  init(firestore: Firestore) {
    self.firestore = firestore
    super.init()
  }

  func validateDocument(_ document: DocumentReference) {
    if document.firestore !== firestore {
      throwInvalidArgument(
        "Provided document reference is from a different Cloud Firestore instance."
      )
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
    if committed {
      lock.unlock()
      throwIllegalState("A write batch can no longer be used after commit has been called.")
    }
    mutations.append(mutation)
    lock.unlock()
  }

  /// Writes to the document referred to by `document`, overwriting any existing data.
  @discardableResult
  public func setData(_ data: [String: Any],
                      forDocument document: DocumentReference) -> WriteBatch {
    validateDocument(document)
    let dbID = firestore.databaseID
    appendMutation {
      let parsed = try UserDataConverter.parseSetData(data, databaseID: dbID)
      return .set(
        key: document.key,
        data: parsed.data,
        precondition: .none,
        transforms: parsed.transforms
      )
    }
    return self
  }

  /// Objective-C bridge for `setData(_:forDocument:)` validating `rawData`.
  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(setData:forDocument:)
  public func _objcSetData(_ rawData: NSDictionary?,
                           forDocument document: DocumentReference) -> WriteBatch {
    guard let dict = rawData,
          dict.isKind(of: NSDictionary.self),
          let data = dict as? [String: Any]
    else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return setData(data, forDocument: document)
  }

  /// Writes to the document referred to by `document`, optionally merging into existing data.
  @discardableResult
  public func setData(_ data: [String: Any],
                      forDocument document: DocumentReference,
                      merge: Bool) -> WriteBatch {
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

  /// Objective-C bridge for `setData(_:forDocument:merge:)` validating `rawData`.
  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(setData:forDocument:merge:)
  public func _objcSetData(_ rawData: NSDictionary?,
                           forDocument document: DocumentReference,
                           merge: Bool) -> WriteBatch {
    guard let dict = rawData,
          dict.isKind(of: NSDictionary.self),
          let data = dict as? [String: Any]
    else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return setData(data, forDocument: document, merge: merge)
  }

  /// Writes to `document` and replaces only the fields specified in `mergeFields`.
  @discardableResult
  public func setData(_ data: [String: Any],
                      forDocument document: DocumentReference,
                      mergeFields: [Any]) -> WriteBatch {
    validateDocument(document)
    let dbID = firestore.databaseID
    appendMutation {
      let parsed = try UserDataConverter.parseMergeData(
        data,
        mergeFields: mergeFields,
        databaseID: dbID
      )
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

  /// Objective-C bridge for `setData(_:forDocument:mergeFields:)` validating `rawData` and
  /// `rawMergeFields`.
  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(setData:forDocument:mergeFields:)
  public func _objcSetData(_ rawData: NSDictionary?,
                           forDocument document: DocumentReference,
                           mergeFields rawMergeFields: Any?) -> WriteBatch {
    guard let dict = rawData,
          dict.isKind(of: NSDictionary.self),
          let data = dict as? [String: Any]
    else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    guard let rawMergeFields else {
      return setData(data, forDocument: document, merge: true)
    }
    guard let mergeFields = rawMergeFields as? [Any] else {
      throwInvalidArgument("mergeFields must be an NSArray.")
    }
    return setData(data, forDocument: document, mergeFields: mergeFields)
  }

  /// Updates fields in the document referred to by `document`.
  @discardableResult
  public func updateData(_ fields: [AnyHashable: Any],
                         forDocument document: DocumentReference) -> WriteBatch {
    validateDocument(document)
    let dbID = firestore.databaseID
    appendMutation {
      let (obj, mask, transforms) = try UserDataConverter.parseUpdateData(fields, databaseID: dbID)
      return .patch(
        key: document.key,
        data: obj,
        mask: mask,
        precondition: .exists(true),
        transforms: transforms
      )
    }
    return self
  }

  /// Objective-C bridge for `updateData(_:forDocument:)` validating `rawFields`.
  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(updateData:forDocument:)
  public func _objcUpdateData(_ rawFields: NSDictionary?,
                              forDocument document: DocumentReference) -> WriteBatch {
    guard let dict = rawFields,
          dict.isKind(of: NSDictionary.self),
          let fields = dict as? [AnyHashable: Any]
    else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return updateData(fields, forDocument: document)
  }

  /// Deletes the document referred to by `document`.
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

  /// Commits all writes in this write batch as a single atomic unit.
  public func commit() async throws {
    let (batchMutations, wasCommitted): ([Mutation], Bool) = {
      lock.lock()
      defer { lock.unlock() }
      if committed { return ([], true) }
      committed = true
      return (mutations, false)
    }()
    if wasCommitted {
      throwIllegalState("A write batch can no longer be used after commit has been called.")
    }
    await firestore.drainPendingOperations()
    if firestore.isTerminated {
      throw FirestoreErrorCode.failedPrecondition.makeNSError(
        description: "The client has already been terminated."
      )
    }
    do {
      let engine = try firestore.ensureEngine()
      if batchMutations.isEmpty { return }
      try await engine.writeAndWait(batchMutations)
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  /// Commits all writes in this write batch without a completion handler.
  @objc public func commit() {
    commit(completion: nil)
  }

  /// Commits all writes in this write batch and invokes `completion` once committed.
  @objc(commitWithCompletion:)
  public func commit(completion: ((Error?) -> Void)?) {
    firestore.verifyNotTerminated()
    let (batchMutations, wasCommitted): ([Mutation], Bool) = {
      lock.lock()
      defer { lock.unlock() }
      if committed { return ([], true) }
      committed = true
      return (mutations, false)
    }()
    if wasCommitted {
      throwIllegalState("A write batch can no longer be used after commit has been called.")
    }
    let completionBox = completion.map(UncheckedSendableBox.init)
    let fs = firestore
    fs.enqueueOperation {
      do {
        let engine = try fs.ensureEngine()
        if batchMutations.isEmpty {
          if let completionBox {
            fs.dispatchUserCallback {
              completionBox.value(nil)
            }
          }
          return
        }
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
// SAFETY: Mutable `_maxAttempts` storage is synchronized exclusively under `lock` (`NSLock`).
@objc(FIRTransactionOptions)
public final class TransactionOptions: NSObject, NSCopying, @unchecked Sendable {
  private let lock = NSLock()
  private var _maxAttempts: Int = 5

  /// The maximum number of attempts to commit before failing a transaction.
  @objc public var maxAttempts: Int {
    get {
      lock.lock()
      defer { lock.unlock() }
      return _maxAttempts
    }
    set {
      if newValue <= 0 || newValue > Int(Int32.max) {
        throwInvalidArgument("Max attempts must be between 1 and \(Int32.max).")
      }
      lock.lock()
      _maxAttempts = newValue
      lock.unlock()
    }
  }

  /// Creates default `TransactionOptions` with `maxAttempts` set to 5.
  @objc override public init() {
    super.init()
  }

  /// Creates `TransactionOptions` configured with `maxAttempts`.
  public init(maxAttempts: Int) {
    super.init()
    self.maxAttempts = maxAttempts
  }

  /// Creates a copy of this `TransactionOptions` instance.
  public func copy(with zone: NSZone? = nil) -> Any {
    let copy = TransactionOptions()
    copy.maxAttempts = maxAttempts
    return copy
  }

  /// Returns whether `object` is a `TransactionOptions` instance with equal `maxAttempts`.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? TransactionOptions else { return false }
    return maxAttempts == other.maxAttempts
  }

  /// A hash value based on `maxAttempts`.
  override public var hash: Int {
    maxAttempts.hashValue
  }
}

// SAFETY: All reads and writes delegate through the actor-isolated `TransactionContext` and
// synchronized `NSLock`.
/// Provides methods to read and write data within an atomic Firestore transaction.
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
  private var finalized = false

  init(firestore: Firestore, context: TransactionContext) {
    self.firestore = firestore
    self.context = context
    super.init()
  }

  func markFinalized() {
    lock.lock()
    finalized = true
    lock.unlock()
  }

  func validateDocument(_ document: DocumentReference) {
    if document.firestore !== firestore {
      throwInvalidArgument(
        "Provided document reference is from a different Cloud Firestore instance."
      )
    }
  }

  /// Reads the document referenced by `document` asynchronously within this transaction.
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

  /// Synchronous transaction read intended for Objective-C and synchronous Swift
  /// `(Transaction, NSErrorPointer)` blocks executing on Firestore's dedicated non-cooperative
  /// transaction worker queue. Swift `async` transaction closures must call
  /// `try await transaction.getDocument(_:)`.
  @available(*, noasync, message: "Use `try await getDocument(_:)` from async contexts.")
  @objc(getDocument:error:)
  public func getDocument(_ document: DocumentReference) throws -> DocumentSnapshot {
    validateDocument(document)
    // SAFETY: `result` is written once before signaling `sem` and read only after `sem.wait()`,
    // synchronized by `lock`.
    final class LockedResultBox: @unchecked Sendable {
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
        try holder.store(.success(await selfRef.getDocument(document)))
      } catch {
        holder.store(.failure(error))
      }
      sem.signal()
    }
    sem.wait()
    guard let outcome = holder.load() else {
      throw FirestoreErrorCode.internal.makeNSError(
        description: "Transaction getDocument did not produce a result."
      )
    }
    switch outcome {
    case let .success(snap): return snap
    case let .failure(err): throw err
    }
  }

  /// Writes to `document` within this transaction, overwriting any existing data.
  @discardableResult
  public func setData(_ data: [String: Any],
                      forDocument document: DocumentReference) -> Transaction {
    validateDocument(document)
    recordOp {
      let parsed = try UserDataConverter.parseSetData(data, databaseID: firestore.databaseID)
      return .set(document.key, parsed.data, nil, parsed.transforms)
    }
    return self
  }

  /// Objective-C bridge for `setData(_:forDocument:)` validating `rawData`.
  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(setData:forDocument:)
  public func _objcSetData(_ rawData: NSDictionary?,
                           forDocument document: DocumentReference) -> Transaction {
    guard let dict = rawData,
          dict.isKind(of: NSDictionary.self),
          let data = dict as? [String: Any]
    else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return setData(data, forDocument: document)
  }

  /// Writes to `document` within this transaction, optionally merging into existing data.
  @discardableResult
  public func setData(_ data: [String: Any],
                      forDocument document: DocumentReference,
                      merge: Bool) -> Transaction {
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

  /// Objective-C bridge for `setData(_:forDocument:merge:)` validating `rawData`.
  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(setData:forDocument:merge:)
  public func _objcSetData(_ rawData: NSDictionary?,
                           forDocument document: DocumentReference,
                           merge: Bool) -> Transaction {
    guard let dict = rawData,
          dict.isKind(of: NSDictionary.self),
          let data = dict as? [String: Any]
    else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return setData(data, forDocument: document, merge: merge)
  }

  /// Writes to `document` within this transaction, replacing only the fields in `mergeFields`.
  @discardableResult
  public func setData(_ data: [String: Any],
                      forDocument document: DocumentReference,
                      mergeFields: [Any]) -> Transaction {
    validateDocument(document)
    recordOp {
      let parsed = try UserDataConverter.parseMergeData(
        data,
        mergeFields: mergeFields,
        databaseID: firestore.databaseID
      )
      return .set(document.key, parsed.data, parsed.fieldMask ?? [], parsed.transforms)
    }
    return self
  }

  /// Objective-C bridge for `setData(_:forDocument:mergeFields:)` validating `rawData` and
  /// `rawMergeFields`.
  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(setData:forDocument:mergeFields:)
  public func _objcSetData(_ rawData: NSDictionary?,
                           forDocument document: DocumentReference,
                           mergeFields rawMergeFields: Any?) -> Transaction {
    guard let dict = rawData,
          dict.isKind(of: NSDictionary.self),
          let data = dict as? [String: Any]
    else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    guard let rawMergeFields else {
      return setData(data, forDocument: document, merge: true)
    }
    guard let mergeFields = rawMergeFields as? [Any] else {
      throwInvalidArgument("mergeFields must be an NSArray.")
    }
    return setData(data, forDocument: document, mergeFields: mergeFields)
  }

  /// Updates fields in `document` within this transaction.
  @discardableResult
  public func updateData(_ fields: [AnyHashable: Any],
                         forDocument document: DocumentReference) -> Transaction {
    validateDocument(document)
    recordOp {
      let (obj, mask, transforms) = try UserDataConverter.parseUpdateData(
        fields,
        databaseID: firestore.databaseID
      )
      return .update(document.key, obj, mask, transforms)
    }
    return self
  }

  /// Objective-C bridge for `updateData(_:forDocument:)` validating `rawFields`.
  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(updateData:forDocument:)
  public func _objcUpdateData(_ rawFields: NSDictionary?,
                              forDocument document: DocumentReference) -> Transaction {
    guard let dict = rawFields,
          dict.isKind(of: NSDictionary.self),
          let fields = dict as? [AnyHashable: Any]
    else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return updateData(fields, forDocument: document)
  }

  /// Deletes `document` within this transaction.
  @discardableResult
  @objc(deleteDocument:)
  public func deleteDocument(_ document: DocumentReference) -> Transaction {
    validateDocument(document)
    recordOp { .delete(document.key) }
    return self
  }

  func recordSet(key: DocumentKey,
                 data: ObjectValue,
                 mergeMask: Set<FirestoreCore.FieldPath>?,
                 transforms: [FieldTransform]) {
    recordOp { .set(key, data, mergeMask, transforms) }
  }

  private func recordOp(_ build: () throws -> PendingOp) {
    lock.lock()
    let isFinalized = finalized
    lock.unlock()
    if isFinalized {
      throwIllegalState(
        "A transaction object cannot be used after its update callback has been invoked."
      )
    }
    let op: PendingOp
    do {
      op = try build()
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    lock.lock()
    if finalized {
      lock.unlock()
      throwIllegalState(
        "A transaction object cannot be used after its update callback has been invoked."
      )
    }
    pendingOps.append(op)
    lock.unlock()
  }

  func flushPendingOps() async throws {
    let ops: [PendingOp] = {
      lock.lock()
      defer { lock.unlock() }
      let taken = pendingOps
      pendingOps.removeAll()
      return taken
    }()
    for op in ops {
      do {
        switch op {
        case let .set(key, data, mask, transforms):
          try await context.set(key, data: data, mergeMask: mask, transforms: transforms)
        case let .update(key, data, mask, transforms):
          try await context.update(key, data: data, mask: mask, transforms: transforms)
        case let .delete(key):
          try await context.delete(key)
        }
      } catch {
        throw FirestoreErrorMapper.map(error)
      }
    }
  }
}
