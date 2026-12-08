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
