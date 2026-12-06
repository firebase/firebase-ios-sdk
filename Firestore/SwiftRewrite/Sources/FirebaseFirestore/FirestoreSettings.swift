internal import FirestoreCore
internal import FirestoreTransport
@_exported import Foundation

/// Serial FIFO task chain ensuring callback-based Firestore API initiations enter `FirestoreEngine`
/// in strict call order without holding the queue across slow network round-trips.
// SAFETY: `tail` task chain pointer is serialized exclusively under `lock` (`NSLock`).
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
// SAFETY: Copied defensively into `Firestore` under `Firestore.lock` when applied; public ObjC mutators follow shipping `FIRFirestoreSettings` copy semantics.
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

  private var _hasExplicitDeprecatedCacheSetting: Bool = false

  @objc(persistenceEnabled) public var isPersistenceEnabled: Bool = true {
    didSet { _hasExplicitDeprecatedCacheSetting = true }
  }
  @objc public var cacheSizeBytes: Int64 = 100 * 1024 * 1024 {
    didSet { _hasExplicitDeprecatedCacheSetting = true }
  }
  @objc public var cacheSettings: (any LocalCacheSettings)? = nil
  public var persistenceDirectoryURL: URL? = nil

  var hasMixedCacheSettings: Bool {
    _hasExplicitDeprecatedCacheSetting && cacheSettings != nil
  }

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
    copy._hasExplicitDeprecatedCacheSetting = _hasExplicitDeprecatedCacheSetting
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

