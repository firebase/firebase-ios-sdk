internal import FirestoreCore
internal import FirestoreTransport
@_exported import Foundation

public extension Firestore {
  // MARK: Batches & Transactions

  /// Creates a write batch used for performing multiple writes as a single atomic operation.
  @objc func batch() -> WriteBatch {
    markStarted()
    return WriteBatch(firestore: self)
  }

  /// Executes `updateBlock` and attempts to commit the changes applied within an atomic
  /// transaction.
  func runTransaction<T: Sendable>(withOptions options: TransactionOptions? = nil,
                                   _ updateBlock: @escaping @Sendable (Transaction) async throws
                                     -> T) async throws -> T {
    await drainPendingOperations()
    let engine = try ensureEngine()
    let maxAttempts = options?.maxAttempts ?? 5
    do {
      return try await engine.runTransaction(maxAttempts: maxAttempts) { ctx in
        let tx = Transaction(firestore: self, context: ctx)
        let result = try await updateBlock(tx)
        try await tx.flushPendingOps()
        return result
      }
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  /// Executes `updateBlock` and attempts to commit the changes applied within an atomic
  /// transaction.
  func runTransaction(withOptions options: TransactionOptions? = nil,
                      _ updateBlock: @escaping (Transaction, NSErrorPointer)
                        -> sending Any?) async throws -> sending Any? {
    await drainPendingOperations()
    let box = UncheckedSendableBox(value: updateBlock)
    let engine = try ensureEngine()
    let maxAttempts = options?.maxAttempts ?? 5
    do {
      let resultBox: UncheckedSendableBox<Any>? = try await engine.runTransaction(
        maxAttempts: maxAttempts
      ) { ctx in
        let tx = Transaction(firestore: self, context: ctx)
        let (result, userError): (UncheckedSendableBox<Any>?, NSError?) =
          await withCheckedContinuation { cont in
            self.transactionWorkerQueue.async {
              var err: NSError?
              var value: Any?
              var caughtException: NSException?
              let succeeded = _FSTInvokeCatchingObjCException({
                value = box.value(tx, &err)
              }, &caughtException)
              if !succeeded {
                let reason =
                  caughtException?.reason
                    ?? caughtException?.name.rawValue
                    ?? "Objective-C exception raised inside transaction update block."
                let excError = FirestoreErrorCode.invalidArgument.makeNSError(description: reason)
                cont.resume(returning: (nil, excError))
              } else {
                cont.resume(returning: (value.map(UncheckedSendableBox.init), err))
              }
            }
          }
        if let userError {
          throw userError
        }
        try await tx.flushPendingOps()
        return result
      }
      return Self.transferTransactionResult(resultBox)
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  private static func transferTransactionResult(_ box: UncheckedSendableBox<Any>?) -> sending Any? {
    // SAFETY: Each transaction result is freshly returned from `updateBlock` and uniquely owned
    // when transferred back to the caller of `runTransaction`.
    nonisolated(unsafe) let transferred: Any? = box?.value
    return transferred
  }

  /// Executes `updateBlock` and attempts to commit the changes applied within an atomic
  /// transaction.
  func runTransaction(_ updateBlock: @escaping (Transaction, NSErrorPointer) -> Any?,
                      completion: @escaping (Any?, Error?) -> Void) {
    runTransaction(withOptions: nil, block: updateBlock, completion: completion)
  }

  /// Executes `updateBlock` with custom `TransactionOptions` and invokes `completion` with the
  /// result.
  func runTransaction(withOptions options: TransactionOptions?,
                      block updateBlock: @escaping (Transaction, NSErrorPointer) -> Any?,
                      completion: @escaping (Any?, Error?) -> Void) {
    verifyNotTerminated()
    markStarted()
    let selfRef = self
    let blockBox = UncheckedSendableBox(value: updateBlock)
    let completionBox = UncheckedSendableBox(value: completion)
    let maxAttempts = options?.maxAttempts ?? 5
    Task {
      do {
        await selfRef.drainPendingOperations()
        let engine = try selfRef.ensureEngine()
        let resultBox: UncheckedSendableBox<Any>? = try await engine.runTransaction(
          maxAttempts: maxAttempts
        ) { ctx in
          let tx = Transaction(firestore: selfRef, context: ctx)
          let (result, userError): (UncheckedSendableBox<Any>?, NSError?) =
            await withCheckedContinuation { cont in
              selfRef.transactionWorkerQueue.async {
                var err: NSError?
                var value: Any?
                var caughtException: NSException?
                let succeeded = _FSTInvokeCatchingObjCException({
                  value = blockBox.value(tx, &err)
                }, &caughtException)
                if !succeeded {
                  let reason =
                    caughtException?.reason
                      ?? caughtException?.name.rawValue
                      ?? "Objective-C exception raised inside transaction update block."
                  let excError = FirestoreErrorCode.invalidArgument.makeNSError(description: reason)
                  cont.resume(returning: (nil, excError))
                } else {
                  cont.resume(returning: (value.map(UncheckedSendableBox.init), err))
                }
              }
            }
          if let userError {
            throw userError
          }
          try await tx.flushPendingOps()
          return result
        }
        selfRef.dispatchUserCallback {
          completionBox.value(resultBox?.value, nil)
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        selfRef.dispatchUserCallback {
          completionBox.value(nil, mapped)
        }
      }
    }
  }

  @available(swift, obsoleted: 1.0)
  @objc(runTransactionWithBlock:completion:)
  func _objcRunTransaction(_ updateBlock: ((Transaction, NSErrorPointer) -> Any?)?,
                           completion: ((Any?, Error?) -> Void)?) {
    guard let updateBlock else {
      throwInvalidArgument("Transaction block cannot be nil.")
    }
    guard let completion else {
      throwInvalidArgument("Transaction completion block cannot be nil.")
    }
    runTransaction(withOptions: nil, block: updateBlock, completion: completion)
  }

  @available(swift, obsoleted: 1.0)
  @objc(runTransactionWithOptions:block:completion:)
  func _objcRunTransaction(withOptions options: TransactionOptions?,
                           _ updateBlock: ((Transaction, NSErrorPointer) -> Any?)?,
                           completion: ((Any?, Error?) -> Void)?) {
    guard let updateBlock else {
      throwInvalidArgument("Transaction block cannot be nil.")
    }
    guard let completion else {
      throwInvalidArgument("Transaction completion block cannot be nil.")
    }
    runTransaction(withOptions: options, block: updateBlock, completion: completion)
  }

  // MARK: Bundles

  /// Loads a Firestore bundle into the local cache.
  @discardableResult
  func loadBundle(_ bundleData: Data) -> LoadBundleTask {
    loadBundle(bundleData, completion: nil)
  }

  /// Loads a Firestore bundle into the local cache and invokes `completion` when finished.
  @discardableResult
  func loadBundle(_ bundleData: Data,
                  completion: ((LoadBundleTaskProgress?, Error?) -> Void)?) -> LoadBundleTask {
    verifyNotTerminated()
    let task = LoadBundleTask(firestore: self, completion: completion)
    let selfRef = self
    enqueueOperation {
      do {
        let progress = try await selfRef.loadBundleDirect(bundleData) { coreProg in
          task.updateProgress(LoadBundleTaskProgress(coreProg))
        }
        task.complete(progress: progress)
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        task.fail(error: mapped)
      }
    }
    return task
  }

  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(loadBundle:)
  func _objcLoadBundle(_ bundleData: Data?) -> LoadBundleTask {
    guard let bundleData else {
      throwInvalidArgument("Bundle data cannot be nil.")
    }
    return loadBundle(bundleData, completion: nil)
  }

  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(loadBundle:completion:)
  func _objcLoadBundle(_ bundleData: Data?,
                       completion: ((LoadBundleTaskProgress?, Error?) -> Void)?) -> LoadBundleTask {
    guard let bundleData else {
      throwInvalidArgument("Bundle data cannot be nil.")
    }
    return loadBundle(bundleData, completion: completion)
  }

  /// Loads a Firestore bundle from an input stream into the local cache.
  @discardableResult
  func loadBundle(_ bundleStream: InputStream) -> LoadBundleTask {
    loadBundle(bundleStream, completion: nil)
  }

  /// Loads a Firestore bundle from an input stream into the local cache and invokes `completion`.
  @discardableResult
  func loadBundle(_ bundleStream: InputStream,
                  completion: ((LoadBundleTaskProgress?, Error?) -> Void)?) -> LoadBundleTask {
    verifyNotTerminated()
    markStarted()
    let task = LoadBundleTask(firestore: self, completion: completion)
    let selfRef = self
    let streamBox = UncheckedSendableBox(value: bundleStream)
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let data = try Self.readAllStreamBytes(from: streamBox.value)
        selfRef.enqueueOperation {
          do {
            let progress = try await selfRef.loadBundleDirect(data) { coreProg in
              task.updateProgress(LoadBundleTaskProgress(coreProg))
            }
            task.complete(progress: progress)
          } catch {
            let mapped = FirestoreErrorMapper.map(error)
            task.fail(error: mapped)
          }
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        task.fail(error: mapped)
      }
    }
    return task
  }

  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(loadBundleStream:)
  func _objcLoadBundle(_ bundleStream: InputStream?) -> LoadBundleTask {
    guard let bundleStream else {
      throwInvalidArgument("Bundle stream cannot be nil.")
    }
    return loadBundle(bundleStream, completion: nil)
  }

  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(loadBundleStream:completion:)
  func _objcLoadBundle(_ bundleStream: InputStream?,
                       completion: ((LoadBundleTaskProgress?, Error?) -> Void)?) -> LoadBundleTask {
    guard let bundleStream else {
      throwInvalidArgument("Bundle stream cannot be nil.")
    }
    return loadBundle(bundleStream, completion: completion)
  }

  /// Loads a Firestore bundle into the local cache asynchronously.
  @discardableResult
  func loadBundle(_ bundleData: Data) async throws -> LoadBundleTaskProgress {
    await drainPendingOperations()
    return try await loadBundleDirect(bundleData, onProgress: nil)
  }

  private func loadBundleDirect(_ bundleData: Data,
                                onProgress: (
                                  @Sendable (FirestoreCore.LoadBundleTaskProgress) -> Void
                                )?) async throws -> LoadBundleTaskProgress {
    if bundleData.isEmpty {
      throw FirestoreErrorCode.unknown.makeNSError(description: "Bundle data cannot be empty.")
    }
    let engine = try ensureEngine()
    do {
      let progress = try await engine.loadBundle(bundleData, onProgress: onProgress)
      return LoadBundleTaskProgress(progress)
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  internal static func readAllStreamBytes(from stream: InputStream) throws -> Data {
    if stream.streamStatus == .notOpen {
      stream.open()
    }
    defer { stream.close() }
    var data = Data()
    let bufferSize = 16 * 1024
    var buffer = [UInt8](repeating: 0, count: bufferSize)
    while true {
      let status = stream.streamStatus
      if status == .atEnd || status == .closed {
        break
      }
      if status == .error {
        throw FirestoreErrorCode.unknown.makeNSError(
          description: stream.streamError?.localizedDescription ?? "Failed reading input stream."
        )
      }
      let count = stream.read(&buffer, maxLength: bufferSize)
      if count > 0 {
        data.append(buffer, count: count)
      } else if count == 0 {
        break
      } else {
        if stream.streamStatus == .atEnd {
          break
        }
        throw FirestoreErrorCode.unknown.makeNSError(
          description: stream.streamError?.localizedDescription ?? "Failed reading input stream."
        )
      }
    }
    return data
  }

  internal static func readAllStreamBytesAsync(from stream: InputStream) async throws -> Data {
    let streamBox = UncheckedSendableBox(value: stream)
    return try await withCheckedThrowingContinuation { cont in
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let data = try Self.readAllStreamBytes(from: streamBox.value)
          cont.resume(returning: data)
        } catch {
          cont.resume(throwing: error)
        }
      }
    }
  }

  /// Loads a Firestore bundle from an input stream into the local cache asynchronously.
  @discardableResult
  func loadBundle(_ bundleStream: InputStream) async throws -> LoadBundleTaskProgress {
    let data = try await Self.readAllStreamBytesAsync(from: bundleStream)
    return try await loadBundle(data)
  }

  /// Reads a named `Query` from local bundle storage, returning `nil` if not found.
  func getQuery(named name: String) async -> Query? {
    await drainPendingOperations()
    guard let engine = try? ensureEngine(),
          let coreQuery = try? await engine.namedQuery(named: name)
    else {
      return nil
    }
    return Query(firestore: self, coreQuery: coreQuery)
  }

  /// Reads a named `Query` from local bundle storage and passes it to `completion`.
  @objc(getQueryNamed:completion:)
  func getQuery(named name: String, completion: @escaping (Query?) -> Void) {
    verifyNotTerminated()
    let selfRef = self
    let completionBox = UncheckedSendableBox(value: completion)
    enqueueOperation {
      let query: Query?
      if let engine = try? selfRef.ensureEngine(),
         let coreQuery = try? await engine.namedQuery(named: name) {
        query = Query(firestore: selfRef, coreQuery: coreQuery)
      } else {
        query = nil
      }
      selfRef.dispatchUserCallback {
        completionBox.value(query)
      }
    }
  }

  // MARK: Network, Lifecycle & Persistence

  /// Re-enables network usage for this `Firestore` instance.
  func enableNetwork() async throws {
    await drainPendingOperations()
    try await enableNetworkDirect()
  }

  private func enableNetworkDirect() async throws {
    let engine = try ensureEngine()
    do {
      try await engine.enableNetwork()
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  /// Re-enables network usage for this `Firestore` instance and invokes `completion`.
  @objc(enableNetworkWithCompletion:)
  func enableNetwork(completion: ((Error?) -> Void)? = nil) {
    verifyNotTerminated()
    let selfRef = self
    let completionBox = completion.map(UncheckedSendableBox.init)
    enqueueOperation {
      do {
        try await selfRef.enableNetworkDirect()
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(nil)
          }
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(mapped)
          }
        }
      }
    }
  }

  /// Disables network usage for this `Firestore` instance.
  func disableNetwork() async throws {
    await drainPendingOperations()
    try await disableNetworkDirect()
  }

  private func disableNetworkDirect() async throws {
    let engine = try ensureEngine(startOnCreate: false)
    do {
      try await engine.disableNetwork()
      startEngineIfNeeded(engine)
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  /// Disables network usage for this `Firestore` instance and invokes `completion`.
  @objc(disableNetworkWithCompletion:)
  func disableNetwork(completion: ((Error?) -> Void)? = nil) {
    verifyNotTerminated()
    let selfRef = self
    let completionBox = completion.map(UncheckedSendableBox.init)
    enqueueOperation {
      do {
        try await selfRef.disableNetworkDirect()
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(nil)
          }
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(mapped)
          }
        }
      }
    }
  }

  /// Waits until all currently pending writes for the active user have been acknowledged.
  func waitForPendingWrites() async throws {
    await drainPendingOperations()
    let engine = try ensureEngine()
    await awaitStartupIfNeeded()
    do {
      try await engine.waitForPendingWrites()
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  /// Waits until all currently pending writes for the active user have been acknowledged.
  @objc(waitForPendingWritesWithCompletion:)
  func waitForPendingWrites(completion: @escaping (Error?) -> Void) {
    verifyNotTerminated()
    let selfRef = self
    let completionBox = UncheckedSendableBox(value: completion)
    enqueueOperation {
      do {
        let engine = try selfRef.ensureEngine()
        await selfRef.awaitStartupIfNeeded()
        try await engine.registerPendingWritesWaiter { status in
          let mapped: Error? =
            if let status, status.code != .ok {
              FirestoreErrorMapper.map(status)
            } else {
              nil
            }
          selfRef.dispatchUserCallback {
            completionBox.value(mapped)
          }
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        selfRef.dispatchUserCallback {
          completionBox.value(mapped)
        }
      }
    }
  }

  /// Terminates this `Firestore` instance and releases its local persistence and network resources.
  func terminate() async throws {
    await drainPendingOperations()
    try await terminateDirect()
  }

  private func terminateDirect() async throws {
    let (terminationTask, ownsTermination, onTerminate, detachObservers, startTask): (
      Task<Void, Never>?, Bool, (@Sendable (String) -> Void)?, (@Sendable () -> Void)?,
      Task<Void, Never>?
    ) = lock.withLock {
      _terminated = true
      let e = _engine
      _engine = nil
      let termTask: Task<Void, Never>?
      let owns: Bool
      if let e {
        _terminating = true
        let newTask = Task {
          await e.terminate()
        }
        _terminationTask = newTask
        termTask = newTask
        owns = true
      } else {
        termTask = _terminationTask
        owns = false
      }
      let task = _startTask
      _startTask = nil
      let cb = _onTerminate
      _onTerminate = nil
      let detach = _detachExternalObservers
      _detachExternalObservers = nil
      return (termTask, owns, cb, detach, task)
    }
    defer {
      if ownsTermination {
        lock.withLock {
          _terminating = false
          _terminationTask = nil
        }
      }
    }
    startTask?.cancel()
    detachObservers?()
    onTerminate?(databaseID.databaseID)
    if let terminationTask {
      await terminationTask.value
    }
  }

  /// Terminates this `Firestore` instance and invokes `completion` when finished.
  @objc(terminateWithCompletion:)
  func terminate(completion: ((Error?) -> Void)? = nil) {
    let selfRef = self
    let completionBox = completion.map(UncheckedSendableBox.init)
    enqueueOperation {
      do {
        try await selfRef.terminateDirect()
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(nil)
          }
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(mapped)
          }
        }
      }
    }
  }

  /// Clears persistent storage for this `Firestore` instance. Must only be called before start or
  /// after `terminate()` completes.
  func clearPersistence() async throws {
    await drainPendingOperations()
    let fileURL: URL? = try lock.withLock {
      if _engine != nil || _terminating {
        throw FirestoreErrorCode.failedPrecondition.makeNSError(
          description:
          "Persistence cannot be cleared while the client is running. Call terminate() first."
        )
      }
      _clearingPersistence = true
      if let resolved = _resolvedPersistenceFileURL {
        return resolved
      }
      if _settings.usesPersistentCache {
        return resolvePersistenceFileURLLocked()
      }
      return nil
    }
    defer {
      lock.withLock {
        _clearingPersistence = false
      }
    }
    guard let fileURL else { return }
    let fm = FileManager.default
    do {
      for suffix in ["", "-wal", "-shm"] {
        let target = URL(fileURLWithPath: fileURL.path + suffix)
        if fm.fileExists(atPath: target.path) {
          try fm.removeItem(at: target)
        }
      }
    } catch {
      throw FirestoreErrorMapper.mapFilesystemError(error)
    }
  }

  /// Clears persistent storage for this `Firestore` instance and invokes `completion`.
  @objc(clearPersistenceWithCompletion:)
  func clearPersistence(completion: ((Error?) -> Void)? = nil) {
    let selfRef = self
    let completionBox = completion.map(UncheckedSendableBox.init)
    Task {
      do {
        try await selfRef.clearPersistence()
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(nil)
          }
        }
      } catch {
        let mapped = FirestoreErrorMapper.mapFilesystemError(error)
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(mapped)
          }
        }
      }
    }
  }

  /// Attaches a listener for snapshots-in-sync events across all active snapshot listeners.
  @discardableResult
  @objc(addSnapshotsInSyncListener:)
  func addSnapshotsInSyncListener(_ listener: @escaping @Sendable () -> Void)
    -> any ListenerRegistration {
    verifyNotTerminated()
    let fs = self
    let box = ListenerTokenBox()
    fs.enqueueOperation {
      if box.isRemoved { return }
      if let engine = try? fs.ensureEngine(),
         let token = try? await engine.addSnapshotsInSyncListener({
           fs.dispatchUserCallback {
             box.invokeIfActive {
               listener()
             }
           }
         }) {
        if box.setTokenOrAlreadyRemoved(token) {
          try? await engine.removeSnapshotsInSyncListener(token: token)
        }
      }
    }
    return TokenListenerRegistration {
      if let token = box.markRemoved() {
        fs.enqueueOperation {
          if let engine = fs.existingEngineIfActive() {
            try? await engine.removeSnapshotsInSyncListener(token: token)
          }
        }
      }
    }
  }
}
