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
