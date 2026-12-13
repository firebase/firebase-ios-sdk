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
internal import FirestoreTransport
import Foundation
internal import FirebaseFirestoreObjCInternal

@_exported import Foundation
import os
#if canImport(FirebaseCore)
  import FirebaseCore
#endif
#if canImport(FirebaseCoreExtension)
  internal import FirebaseCoreExtension
#endif

/// Internal diagnostic logger bridging `Firestore.enableLogging(_:)` to `os.Logger` and
/// `FirebaseLogger` when `FirebaseCoreExtension` is available.
enum FirestoreLogger {
  private static let osLogger = Logger(
    subsystem: "com.google.firebase.firestore",
    category: "Firestore"
  )

  static func setDebugLoggingEnabled(_ enabled: Bool) {
    FirestoreCoreLogger.logLevel = enabled ? .debug : .warning
    FirestoreCoreLogger.setHandler { level, tag, text in
      switch level {
      case .debug:
        FirestoreLogger.debug("[\(tag)] \(text)")
      case .warning:
        FirestoreLogger.warning("[\(tag)] \(text)")
      case .none:
        break
      }
    }
    #if canImport(FirebaseCoreExtension)
      if enabled {
        FIRSetLoggerLevelDebug()
      } else {
        FIRSetLoggerLevelNotice()
      }
    #endif
    if enabled {
      osLogger.debug("Firestore debug logging enabled.")
    }
  }

  static func debug(_ message: @autoclosure () -> String) {
    guard Firestore.isLoggingEnabled else { return }
    let text = message()
    #if canImport(FirebaseCoreExtension)
      FirebaseLogger.log(
        level: .debug,
        service: "[FirebaseFirestore]",
        code: "I-FST000001",
        message: text
      )
    #endif
    osLogger.debug("\(text, privacy: .public)")
  }

  static func warning(_ message: @autoclosure () -> String) {
    let text = message()
    #if canImport(FirebaseCoreExtension)
      FirebaseLogger.log(
        level: .warning,
        service: "[FirebaseFirestore]",
        code: "I-FST000001",
        message: text
      )
    #endif
    if Firestore.isLoggingEnabled {
      osLogger.warning("\(text, privacy: .public)")
    }
  }
}

// SAFETY: All mutable lifecycle and settings state is guarded by `lock` (`NSLock`), engine
// initialization is serialized by `engineInitLock`, and database operations run on `operationQueue`
// and the actor-isolated `FirestoreClient`.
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
  enum LifecycleState {
    case unstarted
    case starting
    case started
    case terminating
    case terminated
  }

  var _settings: FirestoreSettings
  var _engine: FirestoreClient?
  var _startTask: Task<Void, Never>?
  var _userSyncTask: Task<Void, Never>?
  var _currentUser: User
  var _lifecycleState: LifecycleState = .unstarted
  var _started: Bool = false
  var _terminated: Bool = false
  var _terminating: Bool = false
  var _initializingEngine: Bool = false
  var _initWaiters: [CheckedContinuation<Void, Never>] = []
  var _nextTerminationTaskID: UInt64 = 0
  var _pendingTerminationTasks: [UInt64: Task<Void, Never>] = [:]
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

  func existingEngineIfActive() -> FirestoreClient? {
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
      let copied = newValue.defensiveCopy()
      if copied.hasMixedCacheSettings {
        throwInvalidArgument(
          "New cache configuration cannot be combined with deprecated cacheSizeBytes or persistenceEnabled settings."
        )
      }
      if !copied.isSSLEnabled && copied.isDefaultHost {
        throwIllegalState(
          "You can't set the 'sslEnabled' setting to false unless you also set a non-default 'host'."
        )
      }
      let rejectionReason: String? = lock.withLock {
        if _terminated || _terminating {
          return "The client has already been terminated."
        }
        let alreadyStarted = (_engine != nil || _started || _initializingEngine)
        if alreadyStarted {
          if copied.isEqual(_settings) {
            return nil
          }
          return "Firestore instance has already been started and its settings can no longer be changed. You can only set settings before calling any other methods on a Firestore instance."
        }
        _settings = copied
        return nil
      }
      if let rejectionReason {
        throwIllegalState(rejectionReason)
      }
    }
  }

  /// Creates a standalone `Firestore` instance for `projectID`, `databaseID`, and `settings`.
  public convenience init(projectID: String,
                          databaseID: String = "(default)",
                          settings: FirestoreSettings = FirestoreSettings()) {
    if projectID.isEmpty {
      throwInvalidArgument("Project ID cannot be empty.")
    }
    if databaseID.isEmpty {
      throwInvalidArgument("Database ID cannot be empty.")
    }
    let copied = settings.defensiveCopy()
    if copied.hasMixedCacheSettings {
      throwInvalidArgument(
        "New cache configuration cannot be combined with deprecated cacheSizeBytes or persistenceEnabled settings."
      )
    }
    if !copied.isSSLEnabled, copied.isDefaultHost {
      throwIllegalState(
        "You can't set the 'sslEnabled' setting to false unless you also set a non-default 'host'."
      )
    }
    self.init(
      projectID: projectID,
      databaseID: databaseID,
      persistenceKey: "__DEFAULT__",
      initialUser: .unauthenticated,
      settings: copied,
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
    #if canImport(FirebaseCore)
      RemoteSerializer.setSDKVersion(FirebaseVersion())
    #endif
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
    let (existingEngine, startTask, userSyncTask): (
      FirestoreClient?, Task<Void, Never>?, Task<Void, Never>?
    ) = lock.withLock {
      _currentUser = user
      guard !_terminated, !_terminating else { return (nil, nil, nil) }
      return (_engine, _startTask, _userSyncTask)
    }
    FirestoreLogger.debug(
      "Auth user changed to \(user.uid ?? "<unauthenticated>") for \(databaseID.projectID)."
    )
    guard let existingEngine else { return }
    operationQueue.enqueue {
      await userSyncTask?.value
      await startTask?.value
      try? await existingEngine.handleUserChange(user)
    }
  }

  /// Registers an async termination task for `engine` while `lock` is held. The task clears
  /// `_terminating` before resolving so any caller awaiting it observes the settled state.
  func registerTerminationTaskLocked(for engine: FirestoreClient) -> Task<Void, Never> {
    let taskID = _nextTerminationTaskID
    _nextTerminationTaskID &+= 1
    _terminating = true
    _lifecycleState = .terminating
    let task = Task { [weak self] in
      await engine.terminate()
      self?.markTerminationTaskComplete(id: taskID)
    }
    _pendingTerminationTasks[taskID] = task
    _terminationTask = task
    return task
  }

  private func markTerminationTaskComplete(id: UInt64) {
    lock.withLock {
      _pendingTerminationTasks.removeValue(forKey: id)
      if _pendingTerminationTasks.isEmpty, !_initializingEngine {
        _terminating = false
        _terminationTask = nil
        _lifecycleState = .terminated
      }
    }
  }

  func waitForInFlightInitializationIfNeeded() async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      let shouldResumeNow: Bool = lock.withLock {
        if !_initializingEngine {
          return true
        }
        _initWaiters.append(cont)
        return false
      }
      if shouldResumeNow {
        cont.resume()
      }
    }
  }

  /// Detaches observers and engine without retaining `self` in the async termination task,
  /// allowing `FirebaseApp.delete()` to release `Firestore` synchronously while SQLite and sockets
  /// close.
  func detachAndTerminateForAppDeletion() {
    let (detachObservers, startTask, userSyncTask): (
      (@Sendable () -> Void)?, Task<Void, Never>?, Task<Void, Never>?
    ) = lock.withLock {
      _started = true
      _terminated = true
      let e = _engine
      _engine = nil
      if let e {
        _ = registerTerminationTaskLocked(for: e)
      } else if _initializingEngine || !_pendingTerminationTasks.isEmpty {
        _terminating = true
        _lifecycleState = .terminating
      } else {
        _terminating = false
        _terminationTask = nil
        _lifecycleState = .terminated
      }
      let task = _startTask
      _startTask = nil
      let syncTask = _userSyncTask
      _userSyncTask = nil
      let d = _detachExternalObservers
      _detachExternalObservers = nil
      _onTerminate = nil
      return (d, task, syncTask)
    }
    startTask?.cancel()
    userSyncTask?.cancel()
    detachObservers?()
    FirestoreLogger.debug("Detached Firestore for app deletion (\(databaseID.projectID)).")
  }

  /// Enables or disables debug logging from the Firestore client.
  @objc(enableLogging:)
  public class func enableLogging(_ logging: Bool) {
    loggingLock.lock()
    loggingEnabled = logging
    loggingLock.unlock()
    FirestoreLogger.setDebugLoggingEnabled(logging)
  }

  /// Sets the client language token sent in `x-goog-api-client` telemetry headers (used by
  /// wrapper SDKs such as FlutterFire, Unity, and C++).
  @objc(setClientLanguage:)
  public class func setClientLanguage(_ languageToken: String) {
    RemoteSerializer.setClientLanguage(languageToken)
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

  private enum EnsureEngineAcquisition {
    case existing(FirestoreClient)
    case build(EngineStartupSnapshot)
  }

  private func beginEngineInitialization() throws -> EnsureEngineAcquisition {
    lock.lock()
    defer { lock.unlock() }
    if _terminated || _terminating {
      throw FirestoreErrorMapper.map(
        EngineError.failedPrecondition("The client has already been terminated.")
      )
    }
    if let existing = _engine {
      return .existing(existing)
    }
    if _clearingPersistence {
      throw FirestoreErrorMapper.map(
        EngineError.failedPrecondition("Persistence is currently being cleared.")
      )
    }
    _started = true
    _initializingEngine = true
    _lifecycleState = .starting
    let fileURL = _settings.usesPersistentCache ? resolvePersistenceFileURLLocked() : nil
    let snapshot = EngineStartupSnapshot(
      settings: _settings.defensiveCopy(),
      user: _currentUser,
      transportOverride: _transportOverride,
      authProvider: _authProvider,
      appCheckProvider: _appCheckProvider,
      metadataProvider: _metadataProvider,
      persistenceURL: fileURL
    )
    return .build(snapshot)
  }

  private func buildEngine(from snapshot: EngineStartupSnapshot) throws -> (
    FirestoreClient, any FirestoreTransport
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

    let engine = try FirestoreClient(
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

  func ensureEngine(startOnCreate: Bool = true) throws -> FirestoreClient {
    lock.lock()
    if _terminated || _terminating {
      lock.unlock()
      throw FirestoreErrorMapper.map(
        EngineError.failedPrecondition("The client has already been terminated.")
      )
    }
    if let existing = _engine {
      lock.unlock()
      return existing
    }
    lock.unlock()

    engineInitLock.lock()
    defer { engineInitLock.unlock() }

    let snapshot: EngineStartupSnapshot
    switch try beginEngineInitialization() {
    case let .existing(existing):
      return existing
    case let .build(captured):
      snapshot = captured
    }

    let engine: FirestoreClient
    let transport: any FirestoreTransport
    do {
      (engine, transport) = try buildEngine(from: snapshot)
    } catch {
      let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
        _initializingEngine = false
        if _terminated || _terminating {
          if _pendingTerminationTasks.isEmpty {
            _terminating = false
            _terminationTask = nil
            _lifecycleState = .terminated
          }
        } else {
          _lifecycleState = .unstarted
        }
        let pending = _initWaiters
        _initWaiters.removeAll()
        return pending
      }
      for waiter in waiters {
        waiter.resume()
      }
      throw FirestoreErrorMapper.map(error)
    }

    let (installed, waiters): (Bool, [CheckedContinuation<Void, Never>]) = lock.withLock {
      _initializingEngine = false
      let pendingWaiters = _initWaiters
      _initWaiters.removeAll()
      if _terminated || _terminating {
        _ = registerTerminationTaskLocked(for: engine)
        return (false, pendingWaiters)
      }
      if let fileURL = snapshot.persistenceURL {
        _resolvedPersistenceFileURL = fileURL
      }
      _engine = engine
      _lifecycleState = .started
      let latestUser = _currentUser
      let userChanged = (latestUser != snapshot.user)
      if startOnCreate {
        _startTask = Task {
          if userChanged {
            try? await engine.handleUserChange(latestUser)
          }
          try? await engine.start()
        }
      } else if userChanged {
        _userSyncTask = Task {
          try? await engine.handleUserChange(latestUser)
        }
      }
      return (true, pendingWaiters)
    }
    for waiter in waiters {
      waiter.resume()
    }

    guard installed else {
      throw FirestoreErrorMapper.map(
        EngineError.failedPrecondition("The client has already been terminated.")
      )
    }

    let weakHolder = engine
    Task {
      await transport.setReachabilityObserver { [weak engine = weakHolder] isReachable in
        await engine?.handleNetworkReachabilityChange(isReachable: isReachable)
      }
    }
    FirestoreLogger.debug(
      "Initialized FirestoreClient for \(databaseID.projectID)/\(databaseID.databaseID)."
    )
    return engine
  }

  func startEngineIfNeeded(_ engine: FirestoreClient) {
    lock.lock()
    if !_terminated, !_terminating, _engine === engine, _startTask == nil {
      let pendingUserSync = _userSyncTask
      _startTask = Task {
        await pendingUserSync?.value
        try? await engine.start()
      }
    }
    lock.unlock()
  }

  func awaitStartupIfNeeded() async {
    let (userSyncTask, startTask): (Task<Void, Never>?, Task<Void, Never>?) = lock.withLock {
      (_userSyncTask, _startTask)
    }
    await userSyncTask?.value
    await startTask?.value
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

  /// Objective-C bridge for `collection(_:)` that validates non-nil `collectionPath`.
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

  /// Objective-C bridge for `document(_:)` that validates non-nil `documentPath`.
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

  /// Objective-C bridge for `collectionGroup(_:)` that validates non-nil `collectionID`.
  @available(swift, obsoleted: 1.0)
  @objc(collectionGroupWithID:)
  public func _objcCollectionGroup(_ collectionID: String?) -> Query {
    guard let collectionID else {
      throwInvalidArgument("Collection ID cannot be nil.")
    }
    return collectionGroup(collectionID)
  }
}

// MARK: - Index Configuration, Emulator, Host Parsing & Persistence Paths

public extension Firestore {
  /// Configures indexing for local query execution from a JSON string. Any previous index
  /// configuration is overridden.
  @available(
    *, deprecated,
    message:
    "Instead of creating cache indexes manually, consider using `PersistentCacheIndexManager.enableIndexAutoCreation()` to let the SDK decide whether to create cache indexes for queries running locally."
  )
  @objc(setIndexConfigurationFromJSON:completion:)
  func setIndexConfiguration(_ json: String,
                             completion: ((Error?) -> Void)? = nil) {
    verifyNotTerminated()
    let selfRef = self
    let completionBox = completion.map(UncheckedSendableBox.init)
    enqueueOperation {
      do {
        try await selfRef.applyIndexConfigurationJSON(json)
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

  /// Configures indexing for local query execution from a JSON string. Any previous index
  /// configuration is overridden.
  @available(
    *, deprecated,
    message:
    "Instead of creating cache indexes manually, consider using `PersistentCacheIndexManager.enableIndexAutoCreation()` to let the SDK decide whether to create cache indexes for queries running locally."
  )
  func setIndexConfiguration(_ json: String) async throws {
    await drainPendingOperations()
    do {
      try await applyIndexConfigurationJSON(json)
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  /// Configures indexing for local query execution from an input stream. Any previous index
  /// configuration is overridden.
  @available(
    *, deprecated,
    message:
    "Instead of creating cache indexes manually, consider using `PersistentCacheIndexManager.enableIndexAutoCreation()` to let the SDK decide whether to create cache indexes for queries running locally."
  )
  @objc(setIndexConfigurationFromStream:completion:)
  func setIndexConfiguration(_ stream: InputStream,
                             completion: ((Error?) -> Void)? = nil) {
    verifyNotTerminated()
    let selfRef = self
    let streamBox = UncheckedSendableBox(value: stream)
    let completionBox = completion.map(UncheckedSendableBox.init)
    enqueueOperation {
      do {
        let data = try await Self.readAllStreamBytesAsync(from: streamBox.value)
        guard let json = String(data: data, encoding: .utf8) else {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Failed to decode index configuration stream as UTF-8."
          )
        }
        try await selfRef.applyIndexConfigurationJSON(json)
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

  /// Configures indexing for local query execution from an input stream. Any previous index
  /// configuration is overridden.
  @available(
    *, deprecated,
    message:
    "Instead of creating cache indexes manually, consider using `PersistentCacheIndexManager.enableIndexAutoCreation()` to let the SDK decide whether to create cache indexes for queries running locally."
  )
  func setIndexConfiguration(_ stream: InputStream) async throws {
    markStarted()
    await drainPendingOperations()
    let data = try await Self.readAllStreamBytesAsync(from: stream)
    guard let json = String(data: data, encoding: .utf8) else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Failed to decode index configuration stream as UTF-8."
      )
    }
    do {
      try await applyIndexConfigurationJSON(json)
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  private func applyIndexConfigurationJSON(_ json: String) async throws {
    let usesPersistent: Bool = {
      lock.lock()
      defer { lock.unlock() }
      return _settings.usesPersistentCache
    }()
    let engine = try ensureEngine()
    guard usesPersistent else {
      return
    }
    let indexes = try Self.parseIndexConfigurationJSON(json)
    try await engine.configureCompositeIndexes(indexes)
  }

  private static func parseIndexConfigurationJSON(_ json: String) throws -> [FieldIndex] {
    guard let data = json.data(using: .utf8) else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Failed to parse index configuration JSON as UTF-8."
      )
    }
    let parsedAny: Any
    do {
      parsedAny = try JSONSerialization.jsonObject(with: data, options: [])
    } catch {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Failed to parse index configuration JSON: \(error.localizedDescription)"
      )
    }
    guard let root = parsedAny as? [String: Any] else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid index configuration JSON: expected a JSON object."
      )
    }
    guard let rawIndexesValue = root["indexes"] else {
      return []
    }
    guard let rawIndexes = rawIndexesValue as? [[String: Any]] else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid index configuration JSON: 'indexes' must be an array of objects."
      )
    }
    return try rawIndexes.map(Self.parseIndexEntry)
  }

  private static func parseIndexEntry(_ entry: [String: Any]) throws -> FieldIndex {
    guard let collectionGroup = entry["collectionGroup"] as? String,
          !collectionGroup.isEmpty,
          let rawFields = entry["fields"] as? [[String: Any]],
          !rawFields.isEmpty
    else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid index entry in index configuration JSON."
      )
    }
    var segments: [FieldIndexSegment] = []
    segments.reserveCapacity(rawFields.count)
    for field in rawFields {
      guard let pathStr = field["fieldPath"] as? String, !pathStr.isEmpty else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "Invalid index field entry: missing 'fieldPath'."
        )
      }
      let fp = try FirestoreCore.FieldPath.parseServerFormat(pathStr)
      if let arrCfg = field["arrayConfig"] as? String {
        guard arrCfg == "CONTAINS" else {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Unsupported index arrayConfig '\(arrCfg)'."
          )
        }
        segments.append(FieldIndexSegment(fieldPath: fp, kind: .contains))
      } else if let order = field["order"] as? String {
        switch order {
        case "ASCENDING":
          segments.append(FieldIndexSegment(fieldPath: fp, kind: .ascending))
        case "DESCENDING":
          segments.append(FieldIndexSegment(fieldPath: fp, kind: .descending))
        default:
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Unsupported index field order '\(order)'."
          )
        }
      } else {
        segments.append(FieldIndexSegment(fieldPath: fp, kind: .descending))
      }
    }
    return FieldIndex(collectionGroup: collectionGroup, segments: segments)
  }

  /// Configures Firestore to connect to a local emulator host and port instead of the default
  /// backend.
  func useEmulator(withHost host: String, port: Int) {
    if host.isEmpty {
      throwInvalidArgument("Host cannot be nil or empty.")
    }
    if port <= 0 || port > Int(UInt16.max) {
      throwInvalidArgument("Port must be between 1 and \(UInt16.max).")
    }
    let formattedHost =
      (host.contains(":") && !host.hasPrefix("[")) ? "[\(host)]:\(port)" : "\(host):\(port)"
    lock.lock()
    let alreadyStarted =
      (_engine != nil || _started || _initializingEngine || _terminated || _terminating)
    if !alreadyStarted {
      _settings.host = formattedHost
      _settings.isSSLEnabled = false
    }
    lock.unlock()
    if alreadyStarted {
      throwIllegalState(
        "Cannot call useEmulator(withHost:port:) after Firestore has already been started."
      )
    }
  }

  /// Objective-C bridge for `useEmulator(withHost:port:)` validating non-nil `host`.
  @available(swift, obsoleted: 1.0)
  @objc(useEmulatorWithHost:port:)
  func _objcUseEmulator(withHost host: String?, port: Int) {
    guard let host else {
      throwInvalidArgument("Host cannot be nil or empty.")
    }
    useEmulator(withHost: host, port: port)
  }

  internal static func preparePersistenceDirectories(for fileURL: URL, customRoot: URL?) throws {
    var parentDir = fileURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
    var resourceValues = URLResourceValues()
    resourceValues.isExcludedFromBackup = true
    try? parentDir.setResourceValues(resourceValues)
    if customRoot == nil {
      // Also exclude the `firestore` root directory from iCloud backup.
      var firestoreRoot = parentDir
      for _ in 0 ..< 4 {
        firestoreRoot = firestoreRoot.deletingLastPathComponent()
      }
      if firestoreRoot.lastPathComponent == "firestore" {
        try? firestoreRoot.setResourceValues(resourceValues)
      }
    }
  }

  internal static func sanitizePathComponent(_ raw: String) -> String {
    if raw.isEmpty {
      return "%00"
    }
    if raw == "." {
      return "%2E"
    }
    if raw == ".." {
      return "%2E%2E"
    }
    let hexDigits = Array("0123456789ABCDEF")
    var out = ""
    out.reserveCapacity(raw.utf8.count)
    for byte in raw.utf8 {
      let isAlphaNum =
        (byte >= 0x30 && byte <= 0x39)
          || (byte >= 0x41 && byte <= 0x5A)
          || (byte >= 0x61 && byte <= 0x7A)
      let isSafePunct =
        byte == 0x2D || byte == 0x5F || byte == 0x2E || byte == 0x28 || byte == 0x29
      if isAlphaNum || isSafePunct {
        out.append(Character(UnicodeScalar(byte)))
      } else {
        out.append("%")
        out.append(hexDigits[Int(byte >> 4)])
        out.append(hexDigits[Int(byte & 0x0F)])
      }
    }
    return out
  }

  /// Isolated SQLite persistence path:
  /// `Library/Application
  /// Support/firestore/<sanitizedAppName>/<projectID>/<databaseID>/sqlite_beta/main.sqlite3`
  /// (or `Library/Caches/...` on tvOS). Leaves any shipping `13.3.0` LevelDB `main/` directory
  /// untouched for safe downgrade.
  internal func resolvePersistenceFileURLLocked() -> URL {
    if let customDir = _settings.persistenceDirectoryURL {
      let safeName =
        "\(Self.sanitizePathComponent(persistenceKey))@\(Self.sanitizePathComponent(databaseID.projectID))@\(Self.sanitizePathComponent(databaseID.databaseID))"
      return customDir.appendingPathComponent("\(safeName).sqlite3")
    }
    #if os(tvOS)
      let baseDir =
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
          ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
          .appendingPathComponent("Library/Caches", isDirectory: true)
    #else
      let baseDir =
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
          ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
          .appendingPathComponent("Library/Application Support", isDirectory: true)
    #endif
    return baseDir
      .appendingPathComponent("firestore", isDirectory: true)
      .appendingPathComponent(Self.sanitizePathComponent(persistenceKey), isDirectory: true)
      .appendingPathComponent(Self.sanitizePathComponent(databaseID.projectID), isDirectory: true)
      .appendingPathComponent(Self.sanitizePathComponent(databaseID.databaseID), isDirectory: true)
      .appendingPathComponent("sqlite_beta", isDirectory: true)
      .appendingPathComponent("main.sqlite3")
  }

  internal static func parseHostAndPort(_ rawHost: String,
                                        defaultPort: UInt16) -> (String, UInt16) {
    if rawHost.hasPrefix("[") {
      guard let closeBracket = rawHost.firstIndex(of: "]") else {
        return (rawHost, 0)
      }
      let hostStart = rawHost.index(after: rawHost.startIndex)
      let host = String(rawHost[hostStart ..< closeBracket])
      let afterBracket = rawHost.index(after: closeBracket)
      if afterBracket == rawHost.endIndex {
        return (host, defaultPort)
      }
      guard rawHost[afterBracket] == ":" else {
        return (rawHost, 0)
      }
      let portStart = rawHost.index(after: afterBracket)
      let portSlice = rawHost[portStart...]
      guard !portSlice.isEmpty,
            portSlice.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
            let port = UInt16(portSlice),
            port > 0
      else {
        return (host, 0)
      }
      return (host, port)
    }
    if rawHost.contains("[") || rawHost.contains("]") {
      return (rawHost, 0)
    }
    if let firstColon = rawHost.firstIndex(of: ":"), let lastColon = rawHost.lastIndex(of: ":") {
      if firstColon != lastColon {
        return (rawHost, defaultPort)
      }
      let host = String(rawHost[..<lastColon])
      let portSlice = rawHost[rawHost.index(after: lastColon)...]
      guard !portSlice.isEmpty,
            portSlice.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
            let port = UInt16(portSlice),
            port > 0
      else {
        return (host, 0)
      }
      return (host, port)
    }
    return (rawHost, defaultPort)
  }
}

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
    let maxAttempts = options?.maxAttempts ?? 5
    await drainPendingOperations()
    do {
      let engine = try ensureEngine()
      return try await engine.runTransaction(maxAttempts: maxAttempts) { ctx in
        let tx = Transaction(firestore: self, context: ctx)
        defer { tx.markFinalized() }
        let result = try await updateBlock(tx)
        tx.markFinalized()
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
    let maxAttempts = options?.maxAttempts ?? 5
    await drainPendingOperations()
    let box = UncheckedSendableBox(value: updateBlock)
    do {
      let engine = try ensureEngine()
      let resultBox: UncheckedSendableBox<Any>? = try await engine.runTransaction(
        maxAttempts: maxAttempts
      ) { ctx in
        let tx = Transaction(firestore: self, context: ctx)
        defer { tx.markFinalized() }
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
        tx.markFinalized()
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
          defer { tx.markFinalized() }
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
          tx.markFinalized()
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

  /// Objective-C bridge for `runTransaction(_:completion:)` validating non-nil callbacks.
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

  /// Objective-C bridge for `runTransaction(withOptions:block:completion:)` validating callbacks.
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

  /// Objective-C bridge for `loadBundle(_:)` validating non-nil `bundleData`.
  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(loadBundle:)
  func _objcLoadBundle(_ bundleData: Data?) -> LoadBundleTask {
    guard let bundleData else {
      throwInvalidArgument("Bundle data cannot be nil.")
    }
    return loadBundle(bundleData, completion: nil)
  }

  /// Objective-C bridge for `loadBundle(_:completion:)` validating non-nil `bundleData`.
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
    let task = LoadBundleTask(firestore: self, completion: completion)
    let selfRef = self
    let streamBox = UncheckedSendableBox(value: bundleStream)
    enqueueOperation {
      do {
        let data = try await Self.readAllStreamBytesAsync(from: streamBox.value)
        let progress = try await selfRef.loadBundleDirect(data) { coreProg in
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

  /// Objective-C bridge for `loadBundle(_:)` validating non-nil `bundleStream`.
  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(loadBundleStream:)
  func _objcLoadBundle(_ bundleStream: InputStream?) -> LoadBundleTask {
    guard let bundleStream else {
      throwInvalidArgument("Bundle stream cannot be nil.")
    }
    return loadBundle(bundleStream, completion: nil)
  }

  /// Objective-C bridge for `loadBundle(_:completion:)` validating non-nil `bundleStream`.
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
    do {
      let engine = try ensureEngine()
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
    verifyNotTerminated()
    await drainPendingOperations()
    verifyNotTerminated()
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
    do {
      let engine = try ensureEngine()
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
    do {
      let engine = try ensureEngine(startOnCreate: false)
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
    do {
      let engine = try ensureEngine()
      await awaitStartupIfNeeded()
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
    let (onTerminate, detachObservers, startTask, userSyncTask): (
      (@Sendable (String) -> Void)?,
      (@Sendable () -> Void)?,
      Task<Void, Never>?,
      Task<Void, Never>?
    ) = lock.withLock {
      _started = true
      _terminated = true
      let e = _engine
      _engine = nil
      if let e {
        _ = registerTerminationTaskLocked(for: e)
      } else if _initializingEngine || !_pendingTerminationTasks.isEmpty {
        _terminating = true
        _lifecycleState = .terminating
      } else {
        _terminating = false
        _terminationTask = nil
        _lifecycleState = .terminated
      }
      let task = _startTask
      _startTask = nil
      let syncTask = _userSyncTask
      _userSyncTask = nil
      let cb = _onTerminate
      _onTerminate = nil
      let detach = _detachExternalObservers
      _detachExternalObservers = nil
      return (cb, detach, task, syncTask)
    }
    startTask?.cancel()
    userSyncTask?.cancel()
    detachObservers?()
    onTerminate?(databaseID.databaseID)

    while true {
      await waitForInFlightInitializationIfNeeded()
      let pendingTasks: [Task<Void, Never>] = lock.withLock {
        Array(_pendingTerminationTasks.values)
      }
      if pendingTasks.isEmpty {
        let stillBusy: Bool = lock.withLock {
          if _initializingEngine || !_pendingTerminationTasks.isEmpty {
            return true
          }
          _terminating = false
          _terminationTask = nil
          _lifecycleState = .terminated
          return false
        }
        if !stillBusy {
          break
        }
      } else {
        for task in pendingTasks {
          await task.value
        }
      }
    }
    FirestoreLogger
      .debug("Terminated Firestore for \(databaseID.projectID)/\(databaseID.databaseID).")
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
      if _engine != nil
        || _terminating
        || _initializingEngine
        || _clearingPersistence
        || !_pendingTerminationTasks.isEmpty
        || (_started && !_terminated) {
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
  func addSnapshotsInSyncListener(_ listener: @escaping () -> Void) -> any ListenerRegistration {
    verifyNotTerminated()
    let fs = self
    let box = ListenerTokenBox()
    let listenerBox = UncheckedSendableBox(value: listener)
    fs.enqueueOperation {
      if box.isRemoved || fs.isTerminated { return }
      if let engine = try? fs.ensureEngine(),
         let token = try? await engine.addSnapshotsInSyncListener({
           if fs.isTerminated { return }
           fs.dispatchUserCallback {
             if fs.isTerminated { return }
             box.invokeIfActive {
               listenerBox.value()
             }
           }
         }) {
        if box.setTokenOrAlreadyRemoved(token) {
          try? await engine.removeSnapshotsInSyncListener(token: token)
        }
      }
    }
    return TokenListenerRegistration(box: box) {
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
