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

  func drain() async {
    let currentTail: Task<Void, Never>? = {
      lock.lock()
      defer { lock.unlock() }
      return tail
    }()
    await currentTail?.value
  }
}

// SAFETY: Settings instances are copied defensively when applied to or read from `Firestore`,
// following shipping `FIRFirestoreSettings` copy semantics.
/// Settings used to configure a `Firestore` instance (`@objc(FIRFirestoreSettings)`).
@objc(FIRFirestoreSettings)
public final class FirestoreSettings: NSObject, NSCopying, @unchecked Sendable {
  private static let installObjCNilGuards: Void = {
    _FSTInstallSettingsNilGuards(FirestoreSettings.self)
  }()

  private static let defaultHost = "firestore.googleapis.com"
  private static let minimumCacheSizeBytes: Int64 = 1 * 1024 * 1024
  private static let defaultCacheSizeBytes: Int64 = 100 * 1024 * 1024

  private var _host: String = defaultHost
  private var _dispatchQueue: DispatchQueue = .main
  private var _isPersistenceEnabled: Bool = true
  private var _cacheSizeBytes: Int64 = defaultCacheSizeBytes
  private var _hasExplicitDeprecatedCacheSetting: Bool = false
  private var _explicitCacheSettings: (any LocalCacheSettings)?

  /// The hostname to connect to.
  @objc(host)
  public var host: String {
    get { _host }
    set { _host = newValue }
  }

  /// Whether to use SSL when connecting.
  @objc(sslEnabled)
  public var isSSLEnabled: Bool = true

  /// A dispatch queue used to execute all completion handlers and event handlers.
  @objc(dispatchQueue)
  public var dispatchQueue: DispatchQueue {
    get { _dispatchQueue }
    set { _dispatchQueue = newValue }
  }

  /// Set to `false` to disable local persistent storage.
  @available(*, deprecated, message: "This field is deprecated. Use `cacheSettings` instead.")
  @objc(persistenceEnabled)
  public var isPersistenceEnabled: Bool {
    get { _isPersistenceEnabled }
    set {
      _isPersistenceEnabled = newValue
      _hasExplicitDeprecatedCacheSetting = true
    }
  }

  /// Sets the cache size threshold above which the SDK attempts to collect least-recently-used
  /// documents. Set to `FirestoreCacheSizeUnlimited` to disable garbage collection.
  @available(*, deprecated, message: "This field is deprecated. Use `cacheSettings` instead.")
  @objc public var cacheSizeBytes: Int64 {
    get { _cacheSizeBytes }
    set {
      if newValue != FirestoreCacheSizeUnlimited && newValue < Self.minimumCacheSizeBytes {
        throwInvalidArgument("Cache size must be set to at least 1048576 bytes.")
      }
      _cacheSizeBytes = newValue
      _hasExplicitDeprecatedCacheSetting = true
    }
  }

  /// Specifies the cache used by the SDK (`PersistentCacheSettings` or `MemoryCacheSettings`).
  @objc public var cacheSettings: any LocalCacheSettings {
    get {
      if let explicit = _explicitCacheSettings {
        return explicit
      }
      if !_isPersistenceEnabled {
        return MemoryCacheSettings(
          garbageCollectorSettings: MemoryLRUGCSettings(sizeBytes: NSNumber(value: _cacheSizeBytes))
        )
      }
      return PersistentCacheSettings(sizeBytes: NSNumber(value: _cacheSizeBytes))
    }
    set {
      _explicitCacheSettings =
        (newValue as? NSCopying)?.copy(with: nil) as? (any LocalCacheSettings) ?? newValue
    }
  }

  /// Optional directory override for local SQLite persistence files.
  public var persistenceDirectoryURL: URL?

  var hasMixedCacheSettings: Bool {
    _hasExplicitDeprecatedCacheSetting && _explicitCacheSettings != nil
  }

  var isDefaultHost: Bool {
    _host == Self.defaultHost
  }

  /// Creates and returns a `FirestoreSettings` instance with default configuration values.
  @objc override public init() {
    _ = Self.installObjCNilGuards
    super.init()
  }

  @available(swift, obsoleted: 1.0)
  @objc(isSSLEnabled)
  public func _objcIsSSLEnabled() -> Bool {
    isSSLEnabled
  }

  @available(swift, obsoleted: 1.0)
  @objc(isPersistenceEnabled)
  public func _objcIsPersistenceEnabled() -> Bool {
    _isPersistenceEnabled
  }

  func defensiveCopy() -> FirestoreSettings {
    let copy = FirestoreSettings()
    copy._host = _host
    copy.isSSLEnabled = isSSLEnabled
    copy._dispatchQueue = _dispatchQueue
    copy._isPersistenceEnabled = _isPersistenceEnabled
    copy._cacheSizeBytes = _cacheSizeBytes
    copy._hasExplicitDeprecatedCacheSetting = _hasExplicitDeprecatedCacheSetting
    copy._explicitCacheSettings =
      (_explicitCacheSettings as? NSCopying)?.copy(with: nil) as? (any LocalCacheSettings)
        ?? _explicitCacheSettings
    copy.persistenceDirectoryURL = persistenceDirectoryURL
    return copy
  }

  /// Creates a copy of this `FirestoreSettings` instance.
  public func copy(with zone: NSZone? = nil) -> Any {
    defensiveCopy()
  }

  /// Returns whether `object` is a `FirestoreSettings` instance with identical configuration.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? FirestoreSettings else { return false }
    return _host == other._host
      && isSSLEnabled == other.isSSLEnabled
      && _dispatchQueue === other._dispatchQueue
      && _isPersistenceEnabled == other._isPersistenceEnabled
      && _cacheSizeBytes == other._cacheSizeBytes
      && persistenceDirectoryURL == other.persistenceDirectoryURL
      && cacheSettings.isEqual(other.cacheSettings)
  }

  /// A hash value combining all configuration fields of this `FirestoreSettings` instance.
  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(_host)
    hasher.combine(isSSLEnabled)
    hasher.combine(ObjectIdentifier(_dispatchQueue))
    hasher.combine(_isPersistenceEnabled)
    hasher.combine(_cacheSizeBytes)
    hasher.combine(persistenceDirectoryURL)
    hasher.combine(cacheSettings.hash)
    return hasher.finalize()
  }

  var usesPersistentCache: Bool {
    if let explicit = _explicitCacheSettings {
      return explicit is PersistentCacheSettings
    }
    return _isPersistenceEnabled
  }

  var usesMemoryEagerGC: Bool {
    if let mem = _explicitCacheSettings as? MemoryCacheSettings {
      return mem.garbageCollectorSettings is MemoryEagerGCSetting
    }
    return false
  }

  var effectiveCacheSizeBytes: Int64 {
    if let explicit = _explicitCacheSettings {
      if let persistent = explicit as? PersistentCacheSettings {
        return persistent.sizeBytes.int64Value
      }
      if let mem = explicit as? MemoryCacheSettings,
         let lru = mem.garbageCollectorSettings as? MemoryLRUGCSettings {
        return lru.sizeBytes.int64Value
      }
      return FirestoreClient.cacheSizeUnlimited
    }
    return _cacheSizeBytes
  }
}
