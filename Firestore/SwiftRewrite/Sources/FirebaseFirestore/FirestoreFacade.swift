internal import FirestoreCore
internal import FirestoreTransport
@_exported import Foundation

// SAFETY: All mutable lifecycle and settings state is guarded by `lock` (`NSLock`), engine
// initialization is serialized by `engineInitLock`, and database operations run on `operationQueue`
// and the actor-isolated `FirestoreEngine`.
/// Represents a Cloud Firestore database and is the entry point for all Cloud Firestore operations
/// (`@objc(FIRFirestore)`).
@objc(FIRFirestore)
public final class Firestore: NSObject, @unchecked Sendable {
  private static let loggingLock = NSLock()
  // SAFETY: Protected exclusively by `loggingLock` (`NSLock`).
  private nonisolated(unsafe) static var loggingEnabled = false

  let databaseID: DatabaseID
  let persistenceKey: String
  var _firebaseApp: AnyObject?
  var _onTerminate: (@Sendable (String) -> Void)?
  var _detachExternalObservers: (@Sendable () -> Void)?

  let lock = NSLock()
  private let engineInitLock = NSLock()
  let operationQueue = SerialTaskQueue()
  let transactionWorkerQueue = DispatchQueue(
    label: "com.google.firebase.firestore.transaction.worker",
    qos: .userInitiated,
    attributes: .concurrent
  )
  var _settings: FirestoreSettings
  var _engine: FirestoreEngine?
  var _startTask: Task<Void, Never>?
  var _currentUser: User
  var _started: Bool = false
  var _terminated: Bool = false
  var _terminating: Bool = false
  var _terminationTask: Task<Void, Never>?
  var _clearingPersistence: Bool = false
  var _persistentCacheIndexManager: PersistentCacheIndexManager?
  var _transportOverride: (any FirestoreTransport)?
  var _authProvider: (any FirestoreCore.AuthTokenProvider)?
  var _appCheckProvider: (any FirestoreCore.AppCheckTokenProvider)?
  var _metadataProvider: (any FirestoreCore.FirebaseMetadataProvider)?
  var _resolvedPersistenceFileURL: URL?

  var isTerminated: Bool {
    lock.lock()
    defer { lock.unlock() }
    return _terminated
  }

  func verifyNotTerminated() {
    if isTerminated {
      throwIllegalState("The client has already been terminated.")
    }
  }

  func enqueueOperation(_ operation: @escaping @Sendable () async -> Void) {
    markStarted()
    operationQueue.enqueue(operation)
  }

  var userCallbackQueue: DispatchQueue {
    lock.lock()
    defer { lock.unlock() }
    return _settings.dispatchQueue
  }

  func dispatchUserCallback(_ block: @escaping @Sendable () -> Void) {
    userCallbackQueue.async(execute: block)
  }

  func markStarted() {
    lock.lock()
    _started = true
    lock.unlock()
  }

  func drainPendingOperations() async {
    await operationQueue.drain()
  }

  func existingEngineIfActive() -> FirestoreEngine? {
    lock.lock()
    defer { lock.unlock() }
    guard !_terminated, !_terminating else { return nil }
    return _engine
  }

  /// A `PersistentCacheIndexManager` for configuring persistent cache indexes used for local
  /// query execution, or `nil` if persistent caching is disabled.
  @objc public var persistentCacheIndexManager: PersistentCacheIndexManager? {
    lock.lock()
    defer { lock.unlock() }
    _started = true
    guard _settings.usesPersistentCache else {
      return nil
    }
    if let existing = _persistentCacheIndexManager {
      return existing
    }
    let mgr = PersistentCacheIndexManager(firestore: self)
    _persistentCacheIndexManager = mgr
    return mgr
  }

  /// Custom settings used to configure this `Firestore` instance.
  @objc public var settings: FirestoreSettings {
    get {
      lock.lock()
      defer { lock.unlock() }
      return _settings.defensiveCopy()
    }
    set {
      if newValue.hasMixedCacheSettings {
        throwInvalidArgument(
          "New cache configuration cannot be combined with deprecated cacheSizeBytes or persistenceEnabled settings."
        )
      }
      if !newValue.isSSLEnabled && newValue.isDefaultHost {
        throwIllegalState(
          "You can't set the 'sslEnabled' setting to false unless you also set a non-default 'host'."
        )
      }
      let copied = newValue.defensiveCopy()
      lock.lock()
      let alreadyStarted = (_engine != nil || _started)
      if !alreadyStarted {
        _settings = copied
      }
      lock.unlock()
      if alreadyStarted {
        throwIllegalState(
          "Firestore instance has already been started and its settings can no longer be changed. You can only set settings before calling any other methods on a Firestore instance."
        )
      }
    }
  }

  /// Creates a standalone `Firestore` instance for `projectID`, `databaseID`, and `settings`.
  public convenience init(projectID: String,
                          databaseID: String = "(default)",
                          settings: FirestoreSettings = FirestoreSettings()) {
    self.init(
      projectID: projectID,
      databaseID: databaseID,
      persistenceKey: "__DEFAULT__",
      initialUser: .unauthenticated,
      settings: settings,
      transport: nil,
      authProvider: nil,
      appCheckProvider: nil,
      metadataProvider: nil
    )
  }

  init(projectID: String,
       databaseID: String = "(default)",
       persistenceKey: String = "__DEFAULT__",
       initialUser: User = .unauthenticated,
       settings: FirestoreSettings = FirestoreSettings(),
       transport: (any FirestoreTransport)? = nil,
       authProvider: (any FirestoreCore.AuthTokenProvider)? = nil,
       appCheckProvider: (any FirestoreCore.AppCheckTokenProvider)? = nil,
       metadataProvider: (any FirestoreCore.FirebaseMetadataProvider)? = nil) {
    self.databaseID = DatabaseID(projectID: projectID, databaseID: databaseID)
    self.persistenceKey = persistenceKey
    _currentUser = initialUser
    _settings = settings.defensiveCopy()
    _transportOverride = transport
    _authProvider = authProvider
    _appCheckProvider = appCheckProvider
    _metadataProvider = metadataProvider
    super.init()
  }

  deinit {
    _detachExternalObservers?()
  }

  /// Synchronously queues a user switch (called from `FIRAuthStateDidChangeInternalNotification`)
  /// so subsequent cache reads or writes observe the new user immediately without cross-user leaks.
  func handleAuthUserChange(_ user: User) {
    let existingEngine: FirestoreEngine? = {
      lock.lock()
      defer { lock.unlock() }
      _currentUser = user
      guard !_terminated, !_terminating else { return nil }
      return _engine
    }()
    guard let existingEngine else { return }
    operationQueue.enqueue {
      try? await existingEngine.handleUserChange(user)
    }
  }

  /// Detaches observers and engine without retaining `self` in the async termination task,
  /// allowing `FirebaseApp.delete()` to release `Firestore` synchronously while SQLite and sockets
  /// close.
  func detachAndTerminateForAppDeletion() {
    let (terminationTask, ownsTermination, detachObservers, startTask): (
      Task<Void, Never>?, Bool, (@Sendable () -> Void)?, Task<Void, Never>?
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
      let d = _detachExternalObservers
      _detachExternalObservers = nil
      _onTerminate = nil
      return (termTask, owns, d, task)
    }
    startTask?.cancel()
    detachObservers?()
    if let terminationTask, ownsTermination {
      Task { [weak self] in
        await terminationTask.value
        guard let self else { return }
        self.lock.withLock {
          self._terminating = false
          self._terminationTask = nil
        }
      }
    }
  }

  /// Enables or disables debug logging from the Firestore client.
  @objc(enableLogging:)
  public class func enableLogging(_ logging: Bool) {
    loggingLock.lock()
    loggingEnabled = logging
    loggingLock.unlock()
  }

  static var isLoggingEnabled: Bool {
    loggingLock.lock()
    defer { loggingLock.unlock() }
    return loggingEnabled
  }

  private struct EngineStartupSnapshot {
    let settings: FirestoreSettings
    let user: User
    let transportOverride: (any FirestoreTransport)?
    let authProvider: (any FirestoreCore.AuthTokenProvider)?
    let appCheckProvider: (any FirestoreCore.AppCheckTokenProvider)?
    let metadataProvider: (any FirestoreCore.FirebaseMetadataProvider)?
    let persistenceURL: URL?
  }

  private func captureEngineStartupSnapshot() throws -> EngineStartupSnapshot {
    lock.lock()
    defer { lock.unlock() }
    if _terminated || _terminating {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    if _clearingPersistence {
      throw EngineError.failedPrecondition("Persistence is currently being cleared.")
    }
    _started = true
    let fileURL = _settings.usesPersistentCache ? resolvePersistenceFileURLLocked() : nil
    return EngineStartupSnapshot(
      settings: _settings.defensiveCopy(),
      user: _currentUser,
      transportOverride: _transportOverride,
      authProvider: _authProvider,
      appCheckProvider: _appCheckProvider,
      metadataProvider: _metadataProvider,
      persistenceURL: fileURL
    )
  }

  private func buildEngine(from snapshot: EngineStartupSnapshot) throws -> (
    FirestoreEngine, any FirestoreTransport
  ) {
    let transport: any FirestoreTransport
    if let override = snapshot.transportOverride {
      transport = override
    } else {
      let (host, port) = Self.parseHostAndPort(
        snapshot.settings.host,
        defaultPort: snapshot.settings.isSSLEnabled ? 443 : 8080
      )
      transport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: host,
          port: port,
          useTLS: snapshot.settings.isSSLEnabled
        )
      )
    }

    let persistenceMode: PersistenceMode
    if let fileURL = snapshot.persistenceURL {
      try Self.preparePersistenceDirectories(
        for: fileURL,
        customRoot: snapshot.settings.persistenceDirectoryURL
      )
      persistenceMode = .sqlite(fileURL: fileURL)
    } else {
      persistenceMode = .memory(eagerGC: snapshot.settings.usesMemoryEagerGC)
    }

    let engine = try FirestoreEngine(
      databaseID: databaseID,
      persistenceMode: persistenceMode,
      initialUser: snapshot.user,
      transport: transport,
      authProvider: snapshot.authProvider,
      appCheckProvider: snapshot.appCheckProvider,
      metadataProvider: snapshot.metadataProvider,
      cacheSizeBytes: snapshot.settings.effectiveCacheSizeBytes
    )
    return (engine, transport)
  }

  func ensureEngine(startOnCreate: Bool = true) throws -> FirestoreEngine {
    lock.lock()
    if _terminated || _terminating {
      lock.unlock()
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    if let existing = _engine {
      lock.unlock()
      return existing
    }
    lock.unlock()

    engineInitLock.lock()
    defer { engineInitLock.unlock() }

    if let existing = existingEngineIfActive() {
      return existing
    }

    let snapshot = try captureEngineStartupSnapshot()
    let (engine, transport) = try buildEngine(from: snapshot)

    let installed: Bool = {
      lock.lock()
      defer { lock.unlock() }
      if _terminated || _terminating {
        return false
      }
      if let fileURL = snapshot.persistenceURL {
        _resolvedPersistenceFileURL = fileURL
      }
      _engine = engine
      if startOnCreate {
        _startTask = Task {
          try? await engine.start()
        }
      }
      return true
    }()

    guard installed else {
      Task {
        await engine.terminate()
      }
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }

    if let nwTransport = transport as? NWConnectionHTTP2Transport {
      let weakHolder = engine
      Task {
        await nwTransport.setReachabilityObserver { [weak engine = weakHolder] isReachable in
          await engine?.handleNetworkReachabilityChange(isReachable: isReachable)
        }
      }
    }
    return engine
  }

  func startEngineIfNeeded(_ engine: FirestoreEngine) {
    lock.lock()
    if !_terminated, !_terminating, _engine === engine, _startTask == nil {
      _startTask = Task {
        try? await engine.start()
      }
    }
    lock.unlock()
  }

  func awaitStartupIfNeeded() async {
    let task: Task<Void, Never>? = {
      lock.lock()
      defer { lock.unlock() }
      return _startTask
    }()
    await task?.value
  }

  // MARK: References & Queries

  /// Gets a `CollectionReference` referring to the collection at the specified slash-separated
  /// path.
  public func collection(_ collectionPath: String) -> CollectionReference {
    markStarted()
    let rp = parseValidatedResourcePath(collectionPath, kind: "Collection")
    if rp.segments.count % 2 != 1 {
      throwInvalidArgument(
        "Invalid collection reference. Collection references must have an odd number of segments, but \(rp.canonicalString) has \(rp.segments.count)"
      )
    }
    return CollectionReference(firestore: self, path: rp)
  }

  @available(swift, obsoleted: 1.0)
  @objc(collectionWithPath:)
  public func _objcCollection(_ collectionPath: String?) -> CollectionReference {
    guard let collectionPath else {
      throwInvalidArgument("Collection path cannot be nil.")
    }
    return collection(collectionPath)
  }

  /// Gets a `DocumentReference` referring to the document at the specified slash-separated path.
  public func document(_ documentPath: String) -> DocumentReference {
    markStarted()
    let rp = parseValidatedResourcePath(documentPath, kind: "Document")
    if rp.segments.count % 2 != 0 {
      throwInvalidArgument(
        "Invalid document reference. Document references must have an even number of segments, but \(rp.canonicalString) has \(rp.segments.count)"
      )
    }
    return DocumentReference(firestore: self, key: DocumentKey(path: rp))
  }

  @available(swift, obsoleted: 1.0)
  @objc(documentWithPath:)
  public func _objcDocument(_ documentPath: String?) -> DocumentReference {
    guard let documentPath else {
      throwInvalidArgument("Document path cannot be nil.")
    }
    return document(documentPath)
  }

  /// Creates and returns a new `Query` that includes all documents in collections with
  /// `collectionID`.
  public func collectionGroup(_ collectionID: String) -> Query {
    markStarted()
    if collectionID.isEmpty {
      throwInvalidArgument("Collection ID cannot be empty.")
    }
    if collectionID.contains("/") {
      throwInvalidArgument(
        "Invalid collection ID (\(collectionID)). Collection IDs must not contain '/'."
      )
    }
    return Query(
      firestore: self,
      coreQuery: FirestoreCore.Query(path: ResourcePath([]), collectionGroup: collectionID)
    )
  }

  @available(swift, obsoleted: 1.0)
  @objc(collectionGroupWithID:)
  public func _objcCollectionGroup(_ collectionID: String?) -> Query {
    guard let collectionID else {
      throwInvalidArgument("Collection ID cannot be nil.")
    }
    return collectionGroup(collectionID)
  }
}
