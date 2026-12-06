internal import FirestoreCore
internal import FirestoreTransport
@_exported import Foundation

/// Serial FIFO task chain ensuring callback-based Firestore API initiations enter `FirestoreEngine`
/// in strict call order without holding the queue across slow network round-trips.

extension Firestore {
  // MARK: Batches & Transactions

  @objc public func batch() -> WriteBatch {
    WriteBatch(firestore: self)
  }

  public func runTransaction<T: Sendable>(
    withOptions options: TransactionOptions? = nil,
    _ updateBlock: @escaping @Sendable (Transaction) async throws -> T
  ) async throws -> T {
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

  public func runTransaction(
    withOptions options: TransactionOptions? = nil,
    _ updateBlock: @escaping (Transaction, NSErrorPointer) -> Any?
  ) async throws -> Any? {
    let box = UncheckedSendableBox(value: updateBlock)
    let engine = try ensureEngine()
    let maxAttempts = options?.maxAttempts ?? 5
    do {
      let resultBox: UncheckedSendableBox<Any>? = try await engine.runTransaction(maxAttempts: maxAttempts) { ctx in
        let tx = Transaction(firestore: self, context: ctx)
        let (result, userError): (UncheckedSendableBox<Any>?, NSError?) = await withCheckedContinuation { cont in
          self.transactionWorkerQueue.async {
            var err: NSError? = nil
            let value = box.value(tx, &err)
            cont.resume(returning: (value.map(UncheckedSendableBox.init), err))
          }
        }
        if let userError {
          throw userError
        }
        try await tx.flushPendingOps()
        return result
      }
      return resultBox?.value
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  public func runTransaction(
    _ updateBlock: @escaping (Transaction, NSErrorPointer) -> Any?,
    completion: @escaping (Any?, Error?) -> Void
  ) {
    runTransaction(withOptions: nil, updateBlock, completion: completion)
  }

  public func runTransaction(
    withOptions options: TransactionOptions?,
    _ updateBlock: @escaping (Transaction, NSErrorPointer) -> Any?,
    completion: @escaping (Any?, Error?) -> Void
  ) {
    markStarted()
    let selfRef = self
    let blockBox = UncheckedSendableBox(value: updateBlock)
    let completionBox = UncheckedSendableBox(value: completion)
    Task {
      do {
        let result = try await selfRef.runTransaction(withOptions: options, blockBox.value)
        let resultBox = result.map(UncheckedSendableBox<Any>.init)
        selfRef.dispatchUserCallback {
          completionBox.value(resultBox?.value, nil)
        }
      } catch {
        let mapped = error
        selfRef.dispatchUserCallback {
          completionBox.value(nil, mapped)
        }
      }
    }
  }

  @objc(runTransactionWithBlock:completion:)
  public func _objcRunTransaction(
    _ updateBlock: ((Transaction, NSErrorPointer) -> Any?)?,
    completion: ((Any?, Error?) -> Void)?
  ) {
    _objcRunTransaction(withOptions: nil, updateBlock, completion: completion)
  }

  @objc(runTransactionWithOptions:block:completion:)
  public func _objcRunTransaction(
    withOptions options: TransactionOptions?,
    _ updateBlock: ((Transaction, NSErrorPointer) -> Any?)?,
    completion: ((Any?, Error?) -> Void)?
  ) {
    guard let updateBlock else {
      throwInvalidArgument("Transaction block cannot be nil.")
    }
    guard let completion else {
      throwInvalidArgument("Transaction completion block cannot be nil.")
    }
    runTransaction(withOptions: options, updateBlock, completion: completion)
  }

  // MARK: Bundles

  @discardableResult
  @objc(loadBundle:)
  public func loadBundle(_ bundleData: Data) -> LoadBundleTask {
    loadBundle(bundleData, completion: nil)
  }

  @discardableResult
  @objc(loadBundle:completion:)
  public func loadBundle(
    _ bundleData: Data,
    completion: ((LoadBundleTaskProgress?, Error?) -> Void)?
  ) -> LoadBundleTask {
    let task = LoadBundleTask(firestore: self)
    let selfRef = self
    let completionBox = completion.map(UncheckedSendableBox.init)
    enqueueOperation {
      // Yield one turn so callers attaching observers immediately after `loadBundle(_:)` receive all updates.
      await Task.yield()
      do {
        let progress = try await selfRef.loadBundleDirect(bundleData) { coreProg in
          task.updateProgress(LoadBundleTaskProgress(coreProg))
        }
        task.complete(progress: progress)
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(progress, nil)
          }
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        let errProgress = task.fail()
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(errProgress, mapped)
          }
        }
      }
    }
    return task
  }

  @discardableResult
  @objc(loadBundleStream:)
  public func loadBundle(_ bundleStream: InputStream) -> LoadBundleTask {
    loadBundle(bundleStream, completion: nil)
  }

  @discardableResult
  @objc(loadBundleStream:completion:)
  public func loadBundle(
    _ bundleStream: InputStream,
    completion: ((LoadBundleTaskProgress?, Error?) -> Void)?
  ) -> LoadBundleTask {
    let task = LoadBundleTask(firestore: self)
    let selfRef = self
    let streamBox = UncheckedSendableBox(value: bundleStream)
    let completionBox = completion.map(UncheckedSendableBox.init)
    enqueueOperation {
      await Task.yield()
      do {
        let data = try Self.readAllBytes(from: streamBox.value)
        let progress = try await selfRef.loadBundleDirect(data) { coreProg in
          task.updateProgress(LoadBundleTaskProgress(coreProg))
        }
        task.complete(progress: progress)
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(progress, nil)
          }
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        let errProgress = task.fail()
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(errProgress, mapped)
          }
        }
      }
    }
    return task
  }

  @discardableResult
  public func loadBundle(_ bundleData: Data) async throws -> LoadBundleTaskProgress {
    await drainPendingOperations()
    return try await loadBundleDirect(bundleData, onProgress: nil)
  }

  private func loadBundleDirect(
    _ bundleData: Data,
    onProgress: (@Sendable (FirestoreCore.LoadBundleTaskProgress) -> Void)?
  ) async throws -> LoadBundleTaskProgress {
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

  private static func readAllBytes(from bundleStream: InputStream) throws -> Data {
    bundleStream.open()
    defer { bundleStream.close() }
    var data = Data()
    let bufferSize = 16 * 1024
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
    defer { buffer.deallocate() }
    while bundleStream.hasBytesAvailable {
      let count = bundleStream.read(buffer, maxLength: bufferSize)
      if count < 0 {
        throw FirestoreErrorCode.unknown.makeNSError(
          description: bundleStream.streamError?.localizedDescription ?? "Failed reading bundle stream."
        )
      }
      if count == 0 { break }
      data.append(buffer, count: count)
    }
    return data
  }

  @discardableResult
  public func loadBundle(_ bundleStream: InputStream) async throws -> LoadBundleTaskProgress {
    let data = try Self.readAllBytes(from: bundleStream)
    return try await loadBundle(data)
  }

  public func getQuery(named name: String) async -> Query? {
    await drainPendingOperations()
    guard let engine = try? ensureEngine(),
      let coreQuery = try? await engine.namedQuery(named: name)
    else {
      return nil
    }
    return Query(firestore: self, coreQuery: coreQuery)
  }

  @objc(getQueryNamed:completion:)
  public func getQuery(named name: String, completion: @escaping (Query?) -> Void) {
    let selfRef = self
    let completionBox = UncheckedSendableBox(value: completion)
    enqueueOperation {
      let query: Query?
      if let engine = try? selfRef.ensureEngine(),
        let coreQuery = try? await engine.namedQuery(named: name)
      {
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

  public func enableNetwork() async throws {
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

  @objc(enableNetworkWithCompletion:)
  public func enableNetwork(completion: ((Error?) -> Void)? = nil) {
    if isTerminated {
      throwIllegalState("The client has already been terminated.")
    }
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
        let mapped = error
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(mapped)
          }
        }
      }
    }
  }

  public func disableNetwork() async throws {
    await drainPendingOperations()
    try await disableNetworkDirect()
  }

  private func disableNetworkDirect() async throws {
    let engine = try ensureEngine()
    do {
      try await engine.disableNetwork()
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  @objc(disableNetworkWithCompletion:)
  public func disableNetwork(completion: ((Error?) -> Void)? = nil) {
    if isTerminated {
      throwIllegalState("The client has already been terminated.")
    }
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
        let mapped = error
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(mapped)
          }
        }
      }
    }
  }

  public func waitForPendingWrites() async throws {
    await drainPendingOperations()
    let engine = try ensureEngine()
    do {
      try await engine.waitForPendingWrites()
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  @objc(waitForPendingWritesWithCompletion:)
  public func waitForPendingWrites(completion: @escaping (Error?) -> Void) {
    if isTerminated {
      throwIllegalState("The client has already been terminated.")
    }
    let selfRef = self
    let completionBox = UncheckedSendableBox(value: completion)
    enqueueOperation {
      do {
        let engine = try selfRef.ensureEngine()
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

  public func terminate() async throws {
    await drainPendingOperations()
    try await terminateDirect()
  }

  private func terminateDirect() async throws {
    let (engineToTerminate, onTerminate, detachObservers): (
      FirestoreEngine?, (@Sendable (String) -> Void)?, (@Sendable () -> Void)?
    ) = {
      lock.lock()
      defer { lock.unlock() }
      _terminated = true
      let e = _engine
      _engine = nil
      let cb = _onTerminate
      _onTerminate = nil
      let detach = _detachExternalObservers
      _detachExternalObservers = nil
      return (e, cb, detach)
    }()
    detachObservers?()
    onTerminate?(databaseID.databaseID)
    if let engineToTerminate {
      await engineToTerminate.terminate()
    }
  }

  @objc(terminateWithCompletion:)
  public func terminate(completion: ((Error?) -> Void)? = nil) {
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
        let mapped = error
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(mapped)
          }
        }
      }
    }
  }

  public func clearPersistence() async throws {
    let fileURL: URL? = {
      lock.lock()
      defer { lock.unlock() }
      if _engine != nil {
        return nil
      }
      if let resolved = _resolvedPersistenceFileURL {
        return resolved
      }
      if _settings.usesPersistentCache {
        return resolvePersistenceFileURLLocked()
      }
      return nil
    }()
    let isRunning: Bool = {
      lock.lock()
      defer { lock.unlock() }
      return _engine != nil
    }()
    if isRunning {
      throw FirestoreErrorCode.failedPrecondition.makeNSError(
        description: "Persistence cannot be cleared while the client is running. Call terminate() first."
      )
    }
    guard let fileURL else { return }
    let fm = FileManager.default
    for suffix in ["", "-wal", "-shm"] {
      let target = URL(fileURLWithPath: fileURL.path + suffix)
      if fm.fileExists(atPath: target.path) {
        try fm.removeItem(at: target)
      }
    }
  }

  @objc(clearPersistenceWithCompletion:)
  public func clearPersistence(completion: ((Error?) -> Void)? = nil) {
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
        let mapped = error
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(mapped)
          }
        }
      }
    }
  }

  @discardableResult
  @objc(addSnapshotsInSyncListener:)
  public func addSnapshotsInSyncListener(_ listener: @escaping @Sendable () -> Void) -> any ListenerRegistration {
    let fs = self
    let box = ListenerTokenBox()
    let task = Task {
      if let engine = try? fs.ensureEngine(),
        let token = try? await engine.addSnapshotsInSyncListener({
          fs.dispatchUserCallback {
            if !box.isRemoved {
              listener()
            }
          }
        })
      {
        if box.setTokenOrAlreadyRemoved(token) {
          try? await engine.removeSnapshotsInSyncListener(token: token)
        }
      }
    }
    return TokenListenerRegistration {
      if let token = box.markRemoved() {
        Task {
          if let engine = try? fs.ensureEngine() {
            try? await engine.removeSnapshotsInSyncListener(token: token)
          }
        }
      } else {
        task.cancel()
      }
    }
  }
}
