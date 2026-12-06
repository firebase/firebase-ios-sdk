internal import FirestoreCore
internal import FirestoreTransport
import Foundation

// SAFETY: Removal flag and callback invocation are guarded by an internal `NSLock`.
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

/// A `DocumentReference` refers to a document location in a Firestore database and can be used to write, read, or listen to the location.
// SAFETY: All stored properties (`firestore`, `key`) are immutable `let` constants.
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
    let listenerBox = UncheckedSendableBox(value: listener)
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
              box.invokeIfActive {
                listenerBox.value(nil, mapped)
              }
            }
          case .success(let viewSnap):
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
      let regBox = UncheckedSendableBox<any ListenerRegistration>(value: reg)
      continuation.onTermination = { _ in
        regBox.value.remove()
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

// SAFETY: Listener token and early-removal flag are synchronized by an internal `NSLock`.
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
    defer { callbackLock.unlock() }
    guard !isRemoved else { return }
    body()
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
    callbackLock.lock()
    callbackLock.unlock()
    return existing
  }
}

