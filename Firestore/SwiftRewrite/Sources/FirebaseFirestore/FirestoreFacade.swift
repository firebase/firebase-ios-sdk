internal import FirestoreCore
internal import FirestoreTransport
@_exported import Foundation

/// Serial FIFO task chain ensuring callback-based Firestore API initiations enter `FirestoreEngine`
/// in strict call order without holding the queue across slow network round-trips.

/// Option A backwards-compatible public API facade (`@objc(FIRFirestore)`).
/// Keeps Objective-C / React Native / FlutterFire / Swift callers source-compatible while
/// delegating all core logic to pure-Swift `FirestoreCore` on `FirestoreEngine`.
// SAFETY: All mutable lifecycle and settings state is guarded by `lock` (`NSLock`), and all database operations run on `operationQueue` and the actor-isolated `FirestoreEngine`.
@objc(FIRFirestore)
public final class Firestore: NSObject, @unchecked Sendable {
  let databaseID: DatabaseID
  let workerQueue: WorkerQueue
  let persistenceKey: String
  weak var _firebaseApp: AnyObject?
  var _onTerminate: (@Sendable (String) -> Void)?
  var _detachExternalObservers: (@Sendable () -> Void)?

  let lock = NSLock()
  let operationQueue = SerialTaskQueue()
  let transactionWorkerQueue = DispatchQueue(
    label: "com.google.firebase.firestore.transaction.worker",
    qos: .userInitiated,
    attributes: .concurrent
  )
  var _settings: FirestoreSettings
  var _engine: FirestoreEngine?
  var _currentUser: User
  var _started: Bool = false
  var _terminated: Bool = false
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

  func enqueueOperation(_ operation: @escaping @Sendable () async -> Void) {
    markStarted()
    operationQueue.enqueue(operation)
  }

  func enqueueAfterPendingInitiations(_ operation: @escaping @Sendable () async -> Void) {
    markStarted()
    operationQueue.enqueueAfterPending(operation)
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

  @objc public var persistentCacheIndexManager: PersistentCacheIndexManager? {
    lock.lock()
    defer { lock.unlock() }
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

  @objc public var settings: FirestoreSettings {
    get {
      lock.lock()
      defer { lock.unlock() }
      return _settings
    }
    set {
      if newValue.hasMixedCacheSettings {
        throwInvalidArgument(
          "New cache configuration cannot be combined with deprecated cacheSizeBytes or persistenceEnabled settings."
        )
      }
      lock.lock()
      let alreadyStarted = (_engine != nil || _started)
      if !alreadyStarted {
        _settings = newValue
      }
      lock.unlock()
      if alreadyStarted {
        throwIllegalState(
          "Firestore instance has already been started and its settings can no longer be changed. You can only set settings before calling any other methods on a Firestore instance."
        )
      }
    }
  }

  public convenience init(
    projectID: String,
    databaseID: String = "(default)",
    settings: FirestoreSettings = FirestoreSettings()
  ) {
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

  init(
    projectID: String,
    databaseID: String = "(default)",
    persistenceKey: String = "__DEFAULT__",
    initialUser: User = .unauthenticated,
    settings: FirestoreSettings = FirestoreSettings(),
    transport: (any FirestoreTransport)? = nil,
    authProvider: (any FirestoreCore.AuthTokenProvider)? = nil,
    appCheckProvider: (any FirestoreCore.AppCheckTokenProvider)? = nil,
    metadataProvider: (any FirestoreCore.FirebaseMetadataProvider)? = nil
  ) {
    self.databaseID = DatabaseID(projectID: projectID, databaseID: databaseID)
    self.workerQueue = WorkerQueue()
    self.persistenceKey = persistenceKey
    self._currentUser = initialUser
    self._settings = settings
    self._transportOverride = transport
    self._authProvider = authProvider
    self._appCheckProvider = appCheckProvider
    self._metadataProvider = metadataProvider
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
      return _engine
    }()
    guard let existingEngine else { return }
    let authProv = _authProvider
    operationQueue.enqueue {
      await authProv?.invalidateToken()
      try? await existingEngine.handleUserChange(user)
    }
  }

  /// Detaches observers and engine without retaining `self` in the async termination task,
  /// allowing `FirebaseApp.delete()` to release `Firestore` synchronously while SQLite and sockets close.
  func detachAndTerminateForAppDeletion() {
    let (engineToTerminate, detachObservers): (FirestoreEngine?, (@Sendable () -> Void)?) = {
      lock.lock()
      defer { lock.unlock() }
      _terminated = true
      let e = _engine
      _engine = nil
      let d = _detachExternalObservers
      _detachExternalObservers = nil
      _onTerminate = nil
      return (e, d)
    }()
    detachObservers?()
    if let engineToTerminate {
      Task {
        await engineToTerminate.terminate()
      }
    }
  }

  @objc(enableLogging:)
  public class func enableLogging(_ logging: Bool) {
    // Logging toggle hook for Objective-C / Swift API parity.
  }

  @objc(setIndexConfigurationFromJSON:completion:)
  public func setIndexConfiguration(
    _ json: String,
    completion: ((Error?) -> Void)? = nil
  ) {
    let selfRef = self
    let completionBox = completion.map(UncheckedSendableBox.init)
    enqueueOperation {
      do {
        let indexes = try Self.parseIndexConfigurationJSON(json)
        let engine = try selfRef.ensureEngine()
        for idx in indexes {
          try await engine.addCompositeIndex(idx)
        }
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

  @objc(setIndexConfigurationFromStream:completion:)
  public func setIndexConfiguration(
    _ stream: InputStream,
    completion: ((Error?) -> Void)? = nil
  ) {
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
      let read = stream.read(&buffer, maxLength: buffer.count)
      if read > 0 {
        data.append(buffer, count: read)
      } else {
        break
      }
    }
    let json = String(data: data, encoding: .utf8) ?? ""
    setIndexConfiguration(json, completion: completion)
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
    guard let root = parsedAny as? [String: Any],
      let rawIndexes = root["indexes"] as? [[String: Any]]
    else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid index configuration JSON: missing 'indexes' array."
      )
    }
    var result: [FieldIndex] = []
    for entry in rawIndexes {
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
      for field in rawFields {
        guard let pathStr = field["fieldPath"] as? String, !pathStr.isEmpty else {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Invalid index field entry: missing 'fieldPath'."
          )
        }
        let fp = try UserDataConverter.parseDottedFieldPath(pathStr)
        if let order = field["order"] as? String {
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
        } else if let arrCfg = field["arrayConfig"] as? String, arrCfg == "CONTAINS" {
          segments.append(FieldIndexSegment(fieldPath: fp, kind: .contains))
        } else {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Index field must specify 'order' or 'arrayConfig'."
          )
        }
      }
      result.append(FieldIndex(collectionGroup: collectionGroup, segments: segments))
    }
    return result
  }

  @objc(useEmulatorWithHost:port:)
  public func useEmulator(withHost host: String, port: Int) {
    lock.lock()
    let alreadyStarted = (_engine != nil || _started)
    if !alreadyStarted {
      _settings.host = "\(host):\(port)"
      _settings.isSSLEnabled = false
    }
    lock.unlock()
    if alreadyStarted {
      throwIllegalState("Cannot call useEmulator(withHost:port:) after Firestore has already been started.")
    }
  }

  func ensureEngine() throws -> FirestoreEngine {
    lock.lock()
    defer { lock.unlock() }
    if let existing = _engine {
      return existing
    }
    let transport: any FirestoreTransport
    if let override = _transportOverride {
      transport = override
    } else {
      let (host, port) = Self.parseHostAndPort(_settings.host, defaultPort: _settings.isSSLEnabled ? 443 : 8080)
      transport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: host,
          port: port,
          useTLS: _settings.isSSLEnabled
        )
      )
    }
    let persistenceMode: PersistenceMode
    if _settings.usesPersistentCache {
      let fileURL = resolvePersistenceFileURLLocked()
      var parentDir = fileURL.deletingLastPathComponent()
      try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
      var resourceValues = URLResourceValues()
      resourceValues.isExcludedFromBackup = true
      try? parentDir.setResourceValues(resourceValues)
      _resolvedPersistenceFileURL = fileURL
      persistenceMode = .sqlite(fileURL: fileURL)
    } else {
      persistenceMode = .memory(eagerGC: _settings.usesMemoryEagerGC)
    }
    let engine = try FirestoreEngine(
      databaseID: databaseID,
      persistenceMode: persistenceMode,
      initialUser: _currentUser,
      transport: transport,
      authProvider: _authProvider,
      appCheckProvider: _appCheckProvider,
      metadataProvider: _metadataProvider
    )
    if let nwTransport = transport as? NWConnectionHTTP2Transport {
      let weakHolder = engine
      Task {
        await nwTransport.setReachabilityObserver { [weak engine = weakHolder] isReachable in
          await engine?.handleNetworkReachabilityChange(isReachable: isReachable)
        }
      }
    }
    _engine = engine
    return engine
  }

  static func sanitizePathComponent(_ raw: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.()"))
    var out = ""
    out.reserveCapacity(raw.count)
    for scalar in raw.unicodeScalars {
      if allowed.contains(scalar) {
        out.unicodeScalars.append(scalar)
      } else {
        out.append("_")
      }
    }
    return out.isEmpty ? "_default_" : out
  }

  /// Path 3A beta persistence isolation:
  /// `Library/Application Support/firestore/<sanitizedAppName>/<projectID>/<databaseID>/sqlite_beta/main.sqlite3`
  /// Leaves any shipping `13.3.0` LevelDB `main/` directory untouched for safe downgrade.
  func resolvePersistenceFileURLLocked() -> URL {
    if let customDir = _settings.persistenceDirectoryURL {
      let safeName =
        "\(Self.sanitizePathComponent(persistenceKey))_\(Self.sanitizePathComponent(databaseID.projectID))_\(Self.sanitizePathComponent(databaseID.databaseID))"
      return customDir.appendingPathComponent("\(safeName).sqlite3")
    }
    let appSupport =
      FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        .appendingPathComponent("Library/Application Support", isDirectory: true)
    return appSupport
      .appendingPathComponent("firestore", isDirectory: true)
      .appendingPathComponent(Self.sanitizePathComponent(persistenceKey), isDirectory: true)
      .appendingPathComponent(Self.sanitizePathComponent(databaseID.projectID), isDirectory: true)
      .appendingPathComponent(Self.sanitizePathComponent(databaseID.databaseID), isDirectory: true)
      .appendingPathComponent("sqlite_beta", isDirectory: true)
      .appendingPathComponent("main.sqlite3")
  }

  static func parseHostAndPort(_ rawHost: String, defaultPort: UInt16) -> (String, UInt16) {
    if let colon = rawHost.lastIndex(of: ":"),
      let port = UInt16(rawHost[rawHost.index(after: colon)...])
    {
      return (String(rawHost[..<colon]), port)
    }
    return (rawHost, defaultPort)
  }

  // MARK: References & Queries

  public func collection(_ collectionPath: String) -> CollectionReference {
    let rp = parseValidatedResourcePath(collectionPath, kind: "Collection")
    if rp.segments.count % 2 != 1 {
      throwInvalidArgument(
        "Invalid collection reference. Collection references must have an odd number of segments, but \(rp.canonicalString) has \(rp.segments.count)"
      )
    }
    return CollectionReference(firestore: self, path: rp)
  }

  @objc(collectionWithPath:)
  public func _objcCollection(_ collectionPath: String?) -> CollectionReference {
    guard let collectionPath else {
      throwInvalidArgument("Collection path cannot be nil.")
    }
    return collection(collectionPath)
  }

  public func document(_ documentPath: String) -> DocumentReference {
    let rp = parseValidatedResourcePath(documentPath, kind: "Document")
    if rp.segments.count % 2 != 0 {
      throwInvalidArgument(
        "Invalid document reference. Document references must have an even number of segments, but \(rp.canonicalString) has \(rp.segments.count)"
      )
    }
    return DocumentReference(firestore: self, key: DocumentKey(path: rp))
  }

  @objc(documentWithPath:)
  public func _objcDocument(_ documentPath: String?) -> DocumentReference {
    guard let documentPath else {
      throwInvalidArgument("Document path cannot be nil.")
    }
    return document(documentPath)
  }

  public func collectionGroup(_ collectionID: String) -> Query {
    if collectionID.isEmpty {
      throwInvalidArgument("Collection ID cannot be empty.")
    }
    if collectionID.contains("/") {
      throwInvalidArgument("Invalid collection ID (\(collectionID)). Collection IDs must not contain '/'.")
    }
    return Query(firestore: self, coreQuery: FirestoreCore.Query(path: ResourcePath([]), collectionGroup: collectionID))
  }

  @objc(collectionGroupWithID:)
  public func _objcCollectionGroup(_ collectionID: String?) -> Query {
    guard let collectionID else {
      throwInvalidArgument("Collection ID cannot be nil.")
    }
    return collectionGroup(collectionID)
  }

}
