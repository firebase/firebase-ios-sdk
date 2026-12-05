internal import FirestoreCore
internal import FirestoreTransport
@_exported import Foundation

/// Serial FIFO task chain ensuring callback-based Firestore API initiations enter `FirestoreEngine`
/// in strict call order without holding the queue across slow network round-trips.
final class SerialTaskQueue: @unchecked Sendable {
  private let lock = NSLock()
  private var tail: Task<Void, Never>?

  func enqueue(_ operation: @escaping @Sendable () async -> Void) {
    lock.lock()
    let previous = tail
    let next = Task {
      await previous?.value
      await operation()
    }
    tail = next
    lock.unlock()
  }

  /// Launches `operation` after all previously enqueued initiations finish, without adding
  /// `operation` to `tail`. Used for network-bound reads so a stalled RPC never blocks
  /// subsequent `.cache` reads, writes, or snapshot listeners.
  func enqueueAfterPending(_ operation: @escaping @Sendable () async -> Void) {
    let previous: Task<Void, Never>? = {
      lock.lock()
      defer { lock.unlock() }
      return tail
    }()
    Task {
      await previous?.value
      await operation()
    }
  }

  func drain() async {
    let currentTail: Task<Void, Never>? = {
      lock.lock()
      defer { lock.unlock() }
      return tail
    }()
    await currentTail?.value
  }
}

/// Option A backwards-compatible public API facade (`@objc(FIRFirestoreSettings)`).
@objc(FIRFirestoreSettings)
public final class FirestoreSettings: NSObject, NSCopying, @unchecked Sendable {
  private var _host: String = "firestore.googleapis.com"
  private var _dispatchQueue: DispatchQueue = .main

  public var host: String {
    get { _host }
    set { _host = newValue }
  }

  @objc(host)
  public var _objcHost: String? {
    get { _host }
    set {
      guard let newValue else {
        throwInvalidArgument(
          "Host setting may not be nil. You should generally just use the default value (which is firestore.googleapis.com)"
        )
      }
      _host = newValue
    }
  }

  @objc(sslEnabled) public var isSSLEnabled: Bool = true

  public var dispatchQueue: DispatchQueue {
    get { _dispatchQueue }
    set { _dispatchQueue = newValue }
  }

  @objc(dispatchQueue)
  public var _objcDispatchQueue: DispatchQueue? {
    get { _dispatchQueue }
    set {
      guard let newValue else {
        throwInvalidArgument(
          "Dispatch queue setting may not be nil. Create a new dispatch queue with dispatch_queue_create(\"com.example.MyQueue\", NULL) or just use the default (which is the main queue, returned from dispatch_get_main_queue())"
        )
      }
      _dispatchQueue = newValue
    }
  }

  @objc(persistenceEnabled) public var isPersistenceEnabled: Bool = true
  @objc public var cacheSizeBytes: Int64 = 100 * 1024 * 1024
  @objc public var cacheSettings: (any LocalCacheSettings)? = nil
  public var persistenceDirectoryURL: URL? = nil

  @objc public override init() {
    super.init()
  }

  @objc(isSSLEnabled) public func _objcIsSSLEnabled() -> Bool { isSSLEnabled }
  @objc(isPersistenceEnabled) public func _objcIsPersistenceEnabled() -> Bool { isPersistenceEnabled }

  public func copy(with zone: NSZone? = nil) -> Any {
    let copy = FirestoreSettings()
    copy.host = host
    copy.isSSLEnabled = isSSLEnabled
    copy.dispatchQueue = dispatchQueue
    copy.isPersistenceEnabled = isPersistenceEnabled
    copy.cacheSizeBytes = cacheSizeBytes
    copy.cacheSettings = cacheSettings
    copy.persistenceDirectoryURL = persistenceDirectoryURL
    return copy
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? FirestoreSettings else { return false }
    return host == other.host
      && isSSLEnabled == other.isSSLEnabled
      && isPersistenceEnabled == other.isPersistenceEnabled
      && cacheSizeBytes == other.cacheSizeBytes
      && (cacheSettings?.isEqual(other.cacheSettings) ?? (other.cacheSettings == nil))
  }

  public override var hash: Int {
    var hasher = Hasher()
    hasher.combine(host)
    hasher.combine(isSSLEnabled)
    hasher.combine(isPersistenceEnabled)
    hasher.combine(cacheSizeBytes)
    return hasher.finalize()
  }

  var usesPersistentCache: Bool {
    if let cacheSettings {
      return cacheSettings is PersistentCacheSettings
    }
    return isPersistenceEnabled
  }

  var usesMemoryEagerGC: Bool {
    if let mem = cacheSettings as? MemoryCacheSettings {
      return mem.garbageCollectorSettings is MemoryEagerGCSetting
    }
    return false
  }
}

/// Option A backwards-compatible public API facade (`@objc(FIRFirestore)`).
/// Keeps Objective-C / React Native / FlutterFire / Swift callers source-compatible while
/// delegating all core logic to pure-Swift `FirestoreCore` on `FirestoreEngine`.
@objc(FIRFirestore)
public final class Firestore: NSObject, @unchecked Sendable {
  let databaseID: DatabaseID
  let workerQueue: WorkerQueue
  let persistenceKey: String
  weak var _firebaseApp: AnyObject?
  var _onTerminate: (@Sendable (String) -> Void)?
  var _detachExternalObservers: (@Sendable () -> Void)?

  private let lock = NSLock()
  private let operationQueue = SerialTaskQueue()
  private let transactionWorkerQueue = DispatchQueue(
    label: "com.google.firebase.firestore.transaction.worker",
    qos: .userInitiated,
    attributes: .concurrent
  )
  private var _settings: FirestoreSettings
  private var _engine: FirestoreEngine?
  private var _currentUser: User
  private var _started: Bool = false
  private var _terminated: Bool = false
  private var _persistentCacheIndexManager: PersistentCacheIndexManager?
  private var _transportOverride: (any FirestoreTransport)?
  private var _authProvider: (any FirestoreCore.AuthTokenProvider)?
  private var _appCheckProvider: (any FirestoreCore.AppCheckTokenProvider)?
  private var _metadataProvider: (any FirestoreCore.FirebaseMetadataProvider)?
  private var _resolvedPersistenceFileURL: URL?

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
    let completionBox = completion.map(AnySendableBox.init)
    enqueueOperation {
      do {
        let indexes = try Self.parseIndexConfigurationJSON(json)
        let engine = try selfRef.ensureEngine()
        for idx in indexes {
          try await engine.addCompositeIndex(idx)
        }
        if let completionBox {
          selfRef.dispatchUserCallback {
            let done = completionBox.value as? (Error?) -> Void
            done?(nil)
          }
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        if let completionBox {
          selfRef.dispatchUserCallback {
            let done = completionBox.value as? (Error?) -> Void
            done?(mapped)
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

  private static func sanitizePathComponent(_ raw: String) -> String {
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
  private func resolvePersistenceFileURLLocked() -> URL {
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

  private static func parseHostAndPort(_ rawHost: String, defaultPort: UInt16) -> (String, UInt16) {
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
    let box = AnySendableBox(value: updateBlock)
    let engine = try ensureEngine()
    let maxAttempts = options?.maxAttempts ?? 5
    do {
      let resultBox: AnySendableBox? = try await engine.runTransaction(maxAttempts: maxAttempts) { ctx in
        let tx = Transaction(firestore: self, context: ctx)
        let (result, userError): (AnySendableBox?, NSError?) = await withCheckedContinuation { cont in
          self.transactionWorkerQueue.async {
            let block = box.value as! (Transaction, NSErrorPointer) -> Any?
            var err: NSError? = nil
            let value = block(tx, &err)
            cont.resume(returning: (value.map(AnySendableBox.init), err))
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
    let blockBox = AnySendableBox(value: updateBlock)
    let completionBox = AnySendableBox(value: completion)
    Task {
      let block = blockBox.value as! (Transaction, NSErrorPointer) -> Any?
      do {
        let result = try await selfRef.runTransaction(withOptions: options, block)
        let resultBox = result.map(AnySendableBox.init)
        selfRef.dispatchUserCallback {
          let done = completionBox.value as! (Any?, Error?) -> Void
          done(resultBox?.value, nil)
        }
      } catch {
        let mapped = error
        selfRef.dispatchUserCallback {
          let done = completionBox.value as! (Any?, Error?) -> Void
          done(nil, mapped)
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
    let completionBox = completion.map(AnySendableBox.init)
    Task {
      do {
        let progress = try await selfRef.loadBundle(bundleData)
        task.complete(progress: progress)
        if let completionBox {
          selfRef.dispatchUserCallback {
            let done = completionBox.value as? (LoadBundleTaskProgress?, Error?) -> Void
            done?(progress, nil)
          }
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        task.fail()
        if let completionBox {
          selfRef.dispatchUserCallback {
            let done = completionBox.value as? (LoadBundleTaskProgress?, Error?) -> Void
            done?(nil, mapped)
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
    let streamBox = AnySendableBox(value: bundleStream)
    let completionBox = completion.map(AnySendableBox.init)
    Task {
      do {
        let stream = streamBox.value as! InputStream
        let progress = try await selfRef.loadBundle(stream)
        task.complete(progress: progress)
        if let completionBox {
          selfRef.dispatchUserCallback {
            let done = completionBox.value as? (LoadBundleTaskProgress?, Error?) -> Void
            done?(progress, nil)
          }
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        task.fail()
        if let completionBox {
          selfRef.dispatchUserCallback {
            let done = completionBox.value as? (LoadBundleTaskProgress?, Error?) -> Void
            done?(nil, mapped)
          }
        }
      }
    }
    return task
  }

  @discardableResult
  public func loadBundle(_ bundleData: Data) async throws -> LoadBundleTaskProgress {
    if bundleData.isEmpty {
      throw FirestoreErrorCode.unknown.makeNSError(description: "Bundle data cannot be empty.")
    }
    let engine = try ensureEngine()
    do {
      let progress = try await engine.loadBundle(bundleData)
      return LoadBundleTaskProgress(progress)
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  @discardableResult
  public func loadBundle(_ bundleStream: InputStream) async throws -> LoadBundleTaskProgress {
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
    return try await loadBundle(data)
  }

  public func getQuery(named name: String) async -> Query? {
    guard let engine = try? ensureEngine(),
      let coreQuery = try? await engine.namedQuery(named: name)
    else {
      return nil
    }
    return Query(firestore: self, coreQuery: coreQuery)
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
    let selfRef = self
    let completionBox = completion.map(AnySendableBox.init)
    enqueueOperation {
      do {
        try await selfRef.enableNetworkDirect()
        if let completionBox {
          selfRef.dispatchUserCallback {
            let done = completionBox.value as? (Error?) -> Void
            done?(nil)
          }
        }
      } catch {
        let mapped = error
        if let completionBox {
          selfRef.dispatchUserCallback {
            let done = completionBox.value as? (Error?) -> Void
            done?(mapped)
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
    let selfRef = self
    let completionBox = completion.map(AnySendableBox.init)
    enqueueOperation {
      do {
        try await selfRef.disableNetworkDirect()
        if let completionBox {
          selfRef.dispatchUserCallback {
            let done = completionBox.value as? (Error?) -> Void
            done?(nil)
          }
        }
      } catch {
        let mapped = error
        if let completionBox {
          selfRef.dispatchUserCallback {
            let done = completionBox.value as? (Error?) -> Void
            done?(mapped)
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
    let selfRef = self
    let completionBox = AnySendableBox(value: completion)
    Task {
      do {
        try await selfRef.waitForPendingWrites()
        selfRef.dispatchUserCallback {
          let done = completionBox.value as! (Error?) -> Void
          done(nil)
        }
      } catch {
        let mapped = error
        selfRef.dispatchUserCallback {
          let done = completionBox.value as! (Error?) -> Void
          done(mapped)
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
    let completionBox = completion.map(AnySendableBox.init)
    enqueueOperation {
      do {
        try await selfRef.terminateDirect()
        if let completionBox {
          selfRef.dispatchUserCallback {
            let done = completionBox.value as? (Error?) -> Void
            done?(nil)
          }
        }
      } catch {
        let mapped = error
        if let completionBox {
          selfRef.dispatchUserCallback {
            let done = completionBox.value as? (Error?) -> Void
            done?(mapped)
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
    let completionBox = completion.map(AnySendableBox.init)
    Task {
      do {
        try await selfRef.clearPersistence()
        if let completionBox {
          selfRef.dispatchUserCallback {
            let done = completionBox.value as? (Error?) -> Void
            done?(nil)
          }
        }
      } catch {
        let mapped = error
        if let completionBox {
          selfRef.dispatchUserCallback {
            let done = completionBox.value as? (Error?) -> Void
            done?(mapped)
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
