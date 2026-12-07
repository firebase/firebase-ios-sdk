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

internal import FirebaseFirestoreObjCInternal
internal import FirestoreCore
internal import FirestoreTransport
import Foundation

// SAFETY: Removal flag and teardown closure are guarded by `lock` (`NSLock`), while in-flight
// callback completion synchronization waits on `box.waitForInFlightCallback()` (`NSRecursiveLock`).
final class TokenListenerRegistration: NSObject, ListenerRegistration, @unchecked Sendable {
  private let lock = NSLock()
  private let box: ListenerTokenBox?
  private var removed = false
  private var removeAction: (@Sendable () -> Void)?

  init(box: ListenerTokenBox? = nil, onRemove: @escaping @Sendable () -> Void) {
    self.box = box
    removeAction = onRemove
    super.init()
  }

  /// Removes the listener being tracked by this `ListenerRegistration`.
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
    if let action {
      action()
    } else {
      box?.waitForInFlightCallback()
    }
  }
}

// MARK: - DocumentReference

/// A `DocumentReference` refers to a document location in a Firestore database and can be used to
/// write, read, or listen to the location.
// SAFETY: All stored properties (`firestore`, `key`) are immutable `let` constants.
@objc(FIRDocumentReference)
public final class DocumentReference: NSObject, @unchecked Sendable {
  /// The `Firestore` for the Firestore database containing this document.
  @objc public let firestore: Firestore
  let key: DocumentKey

  init(firestore: Firestore, key: DocumentKey) {
    self.firestore = firestore
    self.key = key
    super.init()
  }

  /// The ID of the document referred to.
  @objc public var documentID: String { key.documentID }
  /// A string representing the slash-separated path of the referenced document.
  @objc public var path: String { key.canonicalString }

  /// A reference to the `CollectionReference` to which this `DocumentReference` belongs.
  @objc public var parent: CollectionReference {
    CollectionReference(firestore: firestore, path: key.collectionPath)
  }

  /// Gets a `CollectionReference` referring to the subcollection at `collectionPath`.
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

  /// Objective-C bridge for `collection(_:)` validating non-nil `collectionPath`.
  @available(swift, obsoleted: 1.0)
  @objc(collectionWithPath:)
  public func _objcCollection(_ collectionPath: String?) -> CollectionReference {
    guard let collectionPath else {
      throwInvalidArgument("Collection path cannot be nil.")
    }
    return collection(collectionPath)
  }

  // MARK: Writes

  /// Writes to the document referred to by this `DocumentReference`, overwriting existing data.
  public func setData(_ documentData: [String: Any]) async throws {
    let parsed = try UserDataConverter.parseSetData(documentData, databaseID: firestore.databaseID)
    await firestore.drainPendingOperations()
    do {
      let engine = try firestore.ensureEngine()
      try await engine.writeAndWait([
        .set(key: key, data: parsed.data, precondition: .none, transforms: parsed.transforms),
      ])
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  /// Writes to the document referred to by this `DocumentReference`, optionally merging fields.
  public func setData(_ documentData: [String: Any], merge: Bool) async throws {
    if !merge {
      try await setData(documentData)
      return
    }
    let parsed = try UserDataConverter.parseMergeData(
      documentData,
      databaseID: firestore.databaseID
    )
    await firestore.drainPendingOperations()
    do {
      let engine = try firestore.ensureEngine()
      try await engine.writeAndWait([
        .patch(
          key: key,
          data: parsed.data,
          mask: parsed.fieldMask ?? [],
          precondition: .none,
          transforms: parsed.transforms
        ),
      ])
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  /// Writes to the document referred to by this `DocumentReference`, replacing only `mergeFields`.
  public func setData(_ documentData: [String: Any], mergeFields: [Any]) async throws {
    let parsed = try UserDataConverter.parseMergeData(
      documentData,
      mergeFields: mergeFields,
      databaseID: firestore.databaseID
    )
    await firestore.drainPendingOperations()
    do {
      let engine = try firestore.ensureEngine()
      try await engine.writeAndWait([
        .patch(
          key: key,
          data: parsed.data,
          mask: parsed.fieldMask ?? [],
          precondition: .none,
          transforms: parsed.transforms
        ),
      ])
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  private static func validateObjCDictionary(_ rawData: NSDictionary?) -> [String: Any] {
    guard let dict = rawData,
          dict.isKind(of: NSDictionary.self),
          let documentData = dict as? [String: Any]
    else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    return documentData
  }

  /// Objective-C bridge for `setData(_:)` validating `rawData`.
  @available(swift, obsoleted: 1.0)
  @objc(setData:)
  public func _objcSetData(_ rawData: NSDictionary?) {
    setData(Self.validateObjCDictionary(rawData), completion: nil)
  }

  /// Objective-C bridge for `setData(_:merge:)` validating `rawData`.
  @available(swift, obsoleted: 1.0)
  @objc(setData:merge:)
  public func _objcSetData(_ rawData: NSDictionary?, merge: Bool) {
    setData(Self.validateObjCDictionary(rawData), merge: merge, completion: nil)
  }

  /// Objective-C bridge for `setData(_:mergeFields:)` validating `rawData` and `rawMergeFields`.
  @available(swift, obsoleted: 1.0)
  @objc(setData:mergeFields:)
  public func _objcSetData(_ rawData: NSDictionary?, mergeFields rawMergeFields: Any?) {
    let documentData = Self.validateObjCDictionary(rawData)
    guard let rawMergeFields else {
      setData(documentData, merge: true, completion: nil)
      return
    }
    guard let mergeFields = rawMergeFields as? [Any] else {
      throwInvalidArgument("mergeFields must be an NSArray.")
    }
    setData(documentData, mergeFields: mergeFields, completion: nil)
  }

  /// Objective-C bridge for `setData(_:completion:)` validating `rawData`.
  @available(swift, obsoleted: 1.0)
  @objc(setData:completion:)
  public func _objcSetData(_ rawData: NSDictionary?,
                           completion: ((Error?) -> Void)?) {
    setData(Self.validateObjCDictionary(rawData), completion: completion)
  }

  /// Objective-C bridge for `setData(_:merge:completion:)` validating `rawData`.
  @available(swift, obsoleted: 1.0)
  @objc(setData:merge:completion:)
  public func _objcSetData(_ rawData: NSDictionary?,
                           merge: Bool,
                           completion: ((Error?) -> Void)?) {
    setData(Self.validateObjCDictionary(rawData), merge: merge, completion: completion)
  }

  /// Objective-C bridge for `setData(_:mergeFields:completion:)` validating `rawData` and
  /// `rawMergeFields`.
  @available(swift, obsoleted: 1.0)
  @objc(setData:mergeFields:completion:)
  public func _objcSetData(_ rawData: NSDictionary?,
                           mergeFields rawMergeFields: Any?,
                           completion: ((Error?) -> Void)?) {
    let documentData = Self.validateObjCDictionary(rawData)
    guard let rawMergeFields else {
      setData(documentData, merge: true, completion: completion)
      return
    }
    guard let mergeFields = rawMergeFields as? [Any] else {
      throwInvalidArgument("mergeFields must be an NSArray.")
    }
    setData(documentData, mergeFields: mergeFields, completion: completion)
  }

  /// Writes `documentData` to the document referred to by this `DocumentReference`.
  public func setData(_ documentData: [String: Any],
                      completion: ((Error?) -> Void)? = nil) {
    firestore.verifyNotTerminated()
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

  /// Writes `documentData` to the document referred to by this `DocumentReference`, optionally
  /// merging into existing data.
  public func setData(_ documentData: [String: Any],
                      merge: Bool,
                      completion: ((Error?) -> Void)? = nil) {
    if !merge {
      setData(documentData, completion: completion)
      return
    }
    firestore.verifyNotTerminated()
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

  /// Writes `documentData` to the document referred to by this `DocumentReference`, replacing only
  /// the fields specified in `mergeFields`.
  public func setData(_ documentData: [String: Any],
                      mergeFields: [Any],
                      completion: ((Error?) -> Void)? = nil) {
    firestore.verifyNotTerminated()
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

  /// Updates fields in the document referred to by this `DocumentReference`.
  public func updateData(_ fields: [AnyHashable: Any]) async throws {
    let (data, mask, transforms) = try UserDataConverter.parseUpdateData(
      fields,
      databaseID: firestore.databaseID
    )
    await firestore.drainPendingOperations()
    do {
      let engine = try firestore.ensureEngine()
      try await engine.writeAndWait([
        .patch(
          key: key,
          data: data,
          mask: mask,
          precondition: .exists(true),
          transforms: transforms
        ),
      ])
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  /// Objective-C bridge for `updateData(_:)` validating `rawFields`.
  @available(swift, obsoleted: 1.0)
  @objc(updateData:)
  public func _objcUpdateData(_ rawFields: NSDictionary?) {
    guard let dict = rawFields,
          dict.isKind(of: NSDictionary.self),
          let fields = dict as? [AnyHashable: Any]
    else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    updateData(fields, completion: nil)
  }

  /// Objective-C bridge for `updateData(_:completion:)` validating `rawFields`.
  @available(swift, obsoleted: 1.0)
  @objc(updateData:completion:)
  public func _objcUpdateData(_ rawFields: NSDictionary?,
                              completion: ((Error?) -> Void)?) {
    guard let dict = rawFields,
          dict.isKind(of: NSDictionary.self),
          let fields = dict as? [AnyHashable: Any]
    else {
      throwInvalidArgument("Data to be written must be an NSDictionary.")
    }
    updateData(fields, completion: completion)
  }

  /// Updates fields in the document referred to by this `DocumentReference` and invokes
  /// `completion`.
  public func updateData(_ fields: [AnyHashable: Any],
                         completion: ((Error?) -> Void)? = nil) {
    firestore.verifyNotTerminated()
    let parsed: (
      data: ObjectValue,
      mask: Set<FirestoreCore.FieldPath>,
      transforms: [FieldTransform]
    )
    do {
      parsed = try UserDataConverter.parseUpdateData(fields, databaseID: firestore.databaseID)
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    enqueueMutation(
      .patch(
        key: key,
        data: parsed.data,
        mask: parsed.mask,
        precondition: .exists(true),
        transforms: parsed.transforms
      ),
      completion: completion
    )
  }

  /// Deletes the document referred to by this `DocumentReference`.
  public func delete() async throws {
    await firestore.drainPendingOperations()
    do {
      let engine = try firestore.ensureEngine()
      try await engine.writeAndWait([.delete(key: key, precondition: .none)])
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  /// Objective-C bridge for `delete()` without a completion handler.
  @available(swift, obsoleted: 1.0)
  @objc(deleteDocument)
  public func _objcDeleteDocument() {
    delete(completion: nil)
  }

  /// Deletes the document referred to by this `DocumentReference` and invokes `completion`.
  @objc(deleteDocumentWithCompletion:)
  public func delete(completion: ((Error?) -> Void)? = nil) {
    firestore.verifyNotTerminated()
    enqueueMutation(.delete(key: key, precondition: .none), completion: completion)
  }

  func enqueueMutation(_ mutation: Mutation, completion: ((Error?) -> Void)?) {
    firestore.verifyNotTerminated()
    let fs = firestore
    let completionBox = completion.map(UncheckedSendableBox.init)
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

  // MARK: Reads & Listeners

  /// Reads the document referenced by this `DocumentReference` from `source`.
  public func getDocument(source: FirestoreSource = .default) async throws -> DocumentSnapshot {
    await firestore.drainPendingOperations()
    return try await getDocumentDirect(source: source)
  }

  private func getDocumentDirect(source: FirestoreSource) async throws -> DocumentSnapshot {
    do {
      let engine = try firestore.ensureEngine()
      let (doc, isFromCache, hasPendingWrites) = try await engine.getDocument(
        key: key,
        source: source.coreSource
      )
      let meta = SnapshotMetadata.shared(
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

  /// Objective-C bridge for `getDocument(completion:)` using the default source.
  @available(swift, obsoleted: 1.0)
  @objc(getDocumentWithCompletion:)
  public func _objcGetDocument(completion: @escaping (DocumentSnapshot?, Error?) -> Void) {
    getDocument(source: .default, completion: completion)
  }

  /// Reads the document referenced by this `DocumentReference` and passes it to `completion`.
  @objc(getDocumentWithSource:completion:)
  public func getDocument(source: FirestoreSource = .default,
                          completion: @escaping (DocumentSnapshot?, Error?) -> Void) {
    firestore.verifyNotTerminated()
    let selfRef = self
    let fs = firestore
    let completionBox = UncheckedSendableBox(value: completion)
    fs.enqueueOperation {
      if fs.isTerminated { return }
      do {
        let engine = try fs.ensureEngine()
        await engine.startGetDocument(key: selfRef.key, source: source.coreSource) { result in
          if fs.isTerminated { return }
          switch result {
          case .success(let (doc, isFromCache, hasPendingWrites)):
            let meta = SnapshotMetadata.shared(
              hasPendingWrites: hasPendingWrites,
              isFromCache: isFromCache
            )
            let snap = DocumentSnapshot(
              firestore: fs,
              key: selfRef.key,
              document: doc.isFoundDocument ? doc : nil,
              metadata: meta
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

  /// Attaches a listener for `DocumentSnapshot` events.
  @discardableResult
  @objc(addSnapshotListener:)
  public dynamic func addSnapshotListener(_ listener: @escaping (DocumentSnapshot?, Error?)
    -> Void) -> any ListenerRegistration {
    addSnapshotListener(includeMetadataChanges: false, listener: listener)
  }

  /// Attaches a listener for `DocumentSnapshot` events, optionally including metadata-only changes.
  @discardableResult
  @objc(addSnapshotListenerWithIncludeMetadataChanges:listener:)
  public dynamic func addSnapshotListener(includeMetadataChanges: Bool,
                                          listener: @escaping (DocumentSnapshot?, Error?) -> Void)
    -> any ListenerRegistration {
    addSnapshotListener(
      options: SnapshotListenOptions(
        includeMetadataChanges: includeMetadataChanges,
        source: .default
      ),
      listener: listener
    )
  }

  /// Attaches a listener for `DocumentSnapshot` events configured with `options`.
  @discardableResult
  @objc(addSnapshotListenerWithOptions:listener:)
  public dynamic func addSnapshotListener(options: SnapshotListenOptions,
                                          listener: @escaping (DocumentSnapshot?, Error?) -> Void)
    -> any ListenerRegistration {
    firestore.verifyNotTerminated()
    let fs = firestore
    let docKey = key
    let box = ListenerTokenBox()
    let listenerBox = UncheckedSendableBox(value: listener)
    let includeMetadataChanges = options.includeMetadataChanges
    let listenSource = options.source.coreSource
    fs.enqueueOperation {
      if box.isRemoved || fs.isTerminated { return }
      do {
        let engine = try fs.ensureEngine()
        let token = try await engine.listen(
          to: FirestoreCore.Query(path: docKey.path),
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
            let found = viewSnap.documents.first(where: { $0.key == docKey })
            let meta = SnapshotMetadata.shared(
              hasPendingWrites: viewSnap.hasPendingWrites,
              isFromCache: viewSnap.isFromCache
            )
            let snap = DocumentSnapshot(
              firestore: fs,
              key: docKey,
              document: found,
              metadata: meta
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

  /// An asynchronous sequence of document snapshots that attaches a listener lazily upon iteration.
  // TODO: Lower this availability floor to iOS 15 / macOS 11 once alignment with the legacy
  // C++/Swift SDK availability constraint is revisited separately.
  @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
  public var snapshots: DocumentSnapshotsSequence {
    snapshots(includeMetadataChanges: false)
  }

  /// Returns an asynchronous sequence of document snapshots that attaches a listener lazily upon
  /// iteration.
  // TODO: Lower this availability floor to iOS 15 / macOS 11 once alignment with the legacy
  // C++/Swift SDK availability constraint is revisited separately.
  @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
  public func snapshots(includeMetadataChanges: Bool) -> DocumentSnapshotsSequence {
    DocumentSnapshotsSequence(self, includeMetadataChanges: includeMetadataChanges)
  }

  /// An `AsyncSequence` that emits `DocumentSnapshot` values whenever the document changes.
  @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
  public struct DocumentSnapshotsSequence: AsyncSequence, Sendable {
    /// The snapshot element type produced by this sequence.
    public typealias Element = DocumentSnapshot
    /// The iterator type produced by this sequence.
    public typealias AsyncIterator = Iterator

    let documentReference: DocumentReference
    let includeMetadataChanges: Bool

    /// Creates a lazy sequence for monitoring snapshots of `documentReference`.
    public init(_ documentReference: DocumentReference, includeMetadataChanges: Bool) {
      self.documentReference = documentReference
      self.includeMetadataChanges = includeMetadataChanges
    }

    /// Creates and returns an iterator that attaches the underlying snapshot listener.
    public func makeAsyncIterator() -> Iterator {
      Iterator(
        documentReference: documentReference,
        includeMetadataChanges: includeMetadataChanges
      )
    }

    /// The asynchronous iterator for `DocumentSnapshotsSequence`.
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    public struct Iterator: AsyncIteratorProtocol {
      /// The snapshot element type produced by this iterator.
      public typealias Element = DocumentSnapshot
      let stream: AsyncThrowingStream<DocumentSnapshot, Error>
      var streamIterator: AsyncThrowingStream<DocumentSnapshot, Error>.Iterator

      init(documentReference: DocumentReference, includeMetadataChanges: Bool) {
        stream = AsyncThrowingStream { continuation in
          let listener = documentReference.addSnapshotListener(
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

      /// Produces the next `DocumentSnapshot` in the sequence, or `nil` when terminated.
      public mutating func next() async throws -> Element? {
        try await streamIterator.next()
      }
    }
  }

  /// Returns whether `object` is a `DocumentReference` with the same `Firestore` instance and path.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? DocumentReference else { return false }
    return firestore === other.firestore && key == other.key
  }

  /// A hash value derived from the referenced document key.
  override public var hash: Int {
    key.hashValue
  }
}

@available(*, unavailable)
extension DocumentReference.DocumentSnapshotsSequence.Iterator: Sendable {}

// SAFETY: Listener token and early-removal flag are synchronized by an internal `NSLock`, and
// active callback synchronization uses `NSRecursiveLock` released via Objective-C `@try/@finally`.
final class ListenerTokenBox: @unchecked Sendable {
  private let lock = NSLock()
  private let callbackLock = NSRecursiveLock()
  private var token: Int32?
  private var removed = false

  var isRemoved: Bool {
    lock.lock()
    defer { lock.unlock() }
    return removed
  }

  func invokeIfActive(_ body: () -> Void) {
    callbackLock.lock()
    _FSTInvokeWithObjCFinally(
      {
        guard !self.isRemoved else { return }
        body()
      },
      {
        self.callbackLock.unlock()
      }
    )
  }

  /// Returns `true` if already removed before the token arrived.
  func setTokenOrAlreadyRemoved(_ token: Int32) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if removed { return true }
    self.token = token
    return false
  }

  func waitForInFlightCallback() {
    callbackLock.lock()
    callbackLock.unlock()
  }

  func markRemoved() -> Int32? {
    let existing: Int32? = {
      lock.lock()
      defer { lock.unlock() }
      removed = true
      let t = token
      token = nil
      return t
    }()
    // Wait for any in-flight callback on another thread/queue to finish; `NSRecursiveLock`
    // permits re-entrant `remove()` from inside the callback itself without deadlocking.
    waitForInFlightCallback()
    return existing
  }
}
