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
@_exported import Foundation
import os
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
  enum LifecycleState {
    case unstarted
    case starting
    case started
    case terminating
    case terminated
  }

  var _settings: FirestoreSettings
  var _engine: FirestoreEngine?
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
      FirestoreEngine?, Task<Void, Never>?, Task<Void, Never>?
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
  func registerTerminationTaskLocked(for engine: FirestoreEngine) -> Task<Void, Never> {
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
    case existing(FirestoreEngine)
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

    let engine: FirestoreEngine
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

    if let nwTransport = transport as? NWConnectionHTTP2Transport {
      let weakHolder = engine
      Task {
        await nwTransport.setReachabilityObserver { [weak engine = weakHolder] isReachable in
          await engine?.handleNetworkReachabilityChange(isReachable: isReachable)
        }
      }
    }
    FirestoreLogger.debug(
      "Initialized FirestoreEngine for \(databaseID.projectID)/\(databaseID.databaseID)."
    )
    return engine
  }

  func startEngineIfNeeded(_ engine: FirestoreEngine) {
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
