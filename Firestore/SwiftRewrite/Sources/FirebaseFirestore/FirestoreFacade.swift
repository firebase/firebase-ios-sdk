import FirestoreCore
import FirestoreTransport
import Foundation

/// Serial FIFO task chain ensuring callback-based Firestore API calls enter `FirestoreEngine` in strict call order.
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
  public let databaseID: DatabaseID
  public let workerQueue: WorkerQueue
  weak var _firebaseApp: AnyObject?

  private let lock = NSLock()
  private let operationQueue = SerialTaskQueue()
  private var _settings: FirestoreSettings
  private var _engine: FirestoreEngine?
  private var _started: Bool = false
  private var _terminated: Bool = false
  private var _persistentCacheIndexManager: PersistentCacheIndexManager?
  private var _transportOverride: (any FirestoreTransport)?
  private var _authProvider: (any FirestoreCore.AuthTokenProvider)?
  private var _appCheckProvider: (any FirestoreCore.AppCheckTokenProvider)?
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

  public init(
    projectID: String,
    databaseID: String = "(default)",
    settings: FirestoreSettings = FirestoreSettings(),
    transport: (any FirestoreTransport)? = nil,
    authProvider: (any FirestoreCore.AuthTokenProvider)? = nil,
    appCheckProvider: (any FirestoreCore.AppCheckTokenProvider)? = nil
  ) {
    self.databaseID = DatabaseID(projectID: projectID, databaseID: databaseID)
    self.workerQueue = WorkerQueue()
    self._settings = settings
    self._transportOverride = transport
    self._authProvider = authProvider
    self._appCheckProvider = appCheckProvider
    super.init()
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
      let done = completionBox?.value as? (Error?) -> Void
      do {
        let indexes = try Self.parseIndexConfigurationJSON(json)
        let engine = try selfRef.ensureEngine()
        for idx in indexes {
          try await engine.addCompositeIndex(idx)
        }
        done?(nil)
      } catch {
        done?(FirestoreErrorMapper.map(error))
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
      let baseDir =
        _settings.persistenceDirectoryURL
        ?? FileManager.default.temporaryDirectory
          .appendingPathComponent("firestore-swift-sdk", isDirectory: true)
      try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
      let safeName = "\(databaseID.projectID)_\(databaseID.databaseID)"
        .replacingOccurrences(of: "/", with: "_")
      let fileURL = baseDir.appendingPathComponent("\(safeName).sqlite3")
      _resolvedPersistenceFileURL = fileURL
      persistenceMode = .sqlite(fileURL: fileURL)
    } else {
      persistenceMode = .memory(eagerGC: _settings.usesMemoryEagerGC)
    }
    let engine = try FirestoreEngine(
      databaseID: databaseID,
      persistenceMode: persistenceMode,
      transport: transport,
      authProvider: _authProvider,
      appCheckProvider: _appCheckProvider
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
          DispatchQueue.global(qos: .userInitiated).async {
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
      let done = completionBox.value as! (Any?, Error?) -> Void
      do {
        let result = try await selfRef.runTransaction(withOptions: options, block)
        done(result, nil)
      } catch {
        done(nil, error)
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
      let done = completionBox?.value as? (Error?) -> Void
      do {
        try await selfRef.enableNetworkDirect()
        done?(nil)
      } catch {
        done?(error)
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
      let done = completionBox?.value as? (Error?) -> Void
      do {
        try await selfRef.disableNetworkDirect()
        done?(nil)
      } catch {
        done?(error)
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
      let done = completionBox.value as! (Error?) -> Void
      do {
        try await selfRef.waitForPendingWrites()
        done(nil)
      } catch {
        done(error)
      }
    }
  }

  public func terminate() async throws {
    await drainPendingOperations()
    try await terminateDirect()
  }

  private func terminateDirect() async throws {
    let engineToTerminate: FirestoreEngine? = {
      lock.lock()
      defer { lock.unlock() }
      _terminated = true
      let e = _engine
      _engine = nil
      return e
    }()
    if let engineToTerminate {
      await engineToTerminate.terminate()
    }
  }

  @objc(terminateWithCompletion:)
  public func terminate(completion: ((Error?) -> Void)? = nil) {
    let selfRef = self
    let completionBox = completion.map(AnySendableBox.init)
    enqueueOperation {
      let done = completionBox?.value as? (Error?) -> Void
      do {
        try await selfRef.terminateDirect()
        done?(nil)
      } catch {
        done?(error)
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
      if _settings.isPersistenceEnabled {
        let baseDir =
          _settings.persistenceDirectoryURL
          ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("firestore-swift-sdk", isDirectory: true)
        let safeName = "\(databaseID.projectID)_\(databaseID.databaseID)"
          .replacingOccurrences(of: "/", with: "_")
        return baseDir.appendingPathComponent("\(safeName).sqlite3")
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
      let done = completionBox?.value as? (Error?) -> Void
      do {
        try await selfRef.clearPersistence()
        done?(nil)
      } catch {
        done?(error)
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
        let token = try? await engine.addSnapshotsInSyncListener(listener)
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
