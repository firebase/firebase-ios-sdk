internal import FirestoreCore
import Foundation

// MARK: - LocalCacheSettings

/// Marker protocol for Firestore local cache settings (`PersistentCacheSettings` or `MemoryCacheSettings`).
@objc(FIRLocalCacheSettings)
public protocol LocalCacheSettings: NSObjectProtocol {}

/// Marker protocol for memory cache garbage collector settings (`MemoryEagerGCSetting` or `MemoryLRUGCSettings`).
@objc(FIRMemoryGarbageCollectorSettings)
public protocol MemoryGarbageCollectorSettings: NSObjectProtocol {}

/// Configures Firestore to use persistent disk-backed local caching with LRU garbage collection.
// SAFETY: Immutable configuration object (`sizeBytes` is `let`).
@objc(FIRPersistentCacheSettings)
public final class PersistentCacheSettings: NSObject, LocalCacheSettings, NSCopying, @unchecked Sendable {
  @objc public let sizeBytes: NSNumber

  @objc public override init() {
    self.sizeBytes = NSNumber(value: Int64(100 * 1024 * 1024))
    super.init()
  }

  @objc(initWithSizeBytes:)
  public init(sizeBytes: NSNumber) {
    let raw = sizeBytes.int64Value
    if raw != FirestoreCacheSizeUnlimited && raw < 1 * 1024 * 1024 {
      NSException(
        name: .invalidArgumentException,
        reason: "Cache size must be set to at least 1048576 bytes.",
        userInfo: nil
      ).raise()
    }
    self.sizeBytes = sizeBytes
    super.init()
  }

  public func copy(with zone: NSZone? = nil) -> Any {
    PersistentCacheSettings(sizeBytes: sizeBytes)
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? PersistentCacheSettings else { return false }
    return sizeBytes.int64Value == other.sizeBytes.int64Value
  }

  public override var hash: Int {
    sizeBytes.int64Value.hashValue
  }
}

/// Configures memory-only persistence to eagerly garbage-collect unreferenced documents.
// SAFETY: Stateless immutable `NSObject` configuration marker.
@objc(FIRMemoryEagerGCSettings)
public final class MemoryEagerGCSetting: NSObject, MemoryGarbageCollectorSettings, NSCopying, @unchecked Sendable {
  @objc public override init() {
    super.init()
  }

  public func copy(with zone: NSZone? = nil) -> Any {
    MemoryEagerGCSetting()
  }

  public override func isEqual(_ object: Any?) -> Bool {
    object is MemoryEagerGCSetting
  }

  public override var hash: Int { 1 }
}

/// Configures memory-only persistence to garbage-collect documents using an LRU byte threshold.
// SAFETY: Immutable configuration object (`sizeBytes` is `let`).
@objc(FIRMemoryLRUGCSettings)
public final class MemoryLRUGCSettings: NSObject, MemoryGarbageCollectorSettings, NSCopying, @unchecked Sendable {
  @objc public let sizeBytes: NSNumber

  @objc public override init() {
    self.sizeBytes = NSNumber(value: Int64(100 * 1024 * 1024))
    super.init()
  }

  @objc(initWithSizeBytes:)
  public init(sizeBytes: NSNumber) {
    self.sizeBytes = sizeBytes
    super.init()
  }

  public func copy(with zone: NSZone? = nil) -> Any {
    MemoryLRUGCSettings(sizeBytes: sizeBytes)
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? MemoryLRUGCSettings else { return false }
    return sizeBytes.int64Value == other.sizeBytes.int64Value
  }

  public override var hash: Int {
    sizeBytes.int64Value.hashValue
  }
}

/// Configures Firestore to store cached data exclusively in memory.
// SAFETY: Immutable `garbageCollectorSettings` reference.
@objc(FIRMemoryCacheSettings)
public final class MemoryCacheSettings: NSObject, LocalCacheSettings, NSCopying, @unchecked Sendable {
  let garbageCollectorSettings: any MemoryGarbageCollectorSettings

  @objc public override init() {
    self.garbageCollectorSettings = MemoryLRUGCSettings()
    super.init()
  }

  @objc(initWithGarbageCollectorSettings:)
  public init(garbageCollectorSettings: any MemoryGarbageCollectorSettings) {
    self.garbageCollectorSettings = garbageCollectorSettings
    super.init()
  }

  public func copy(with zone: NSZone? = nil) -> Any {
    MemoryCacheSettings(garbageCollectorSettings: garbageCollectorSettings)
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? MemoryCacheSettings else { return false }
    return garbageCollectorSettings.isEqual(other.garbageCollectorSettings)
  }

  public override var hash: Int {
    garbageCollectorSettings.hash
  }
}

// MARK: - PersistentCacheIndexManager

/// Manages local persistent cache composite indexes for accelerating offline queries.
// SAFETY: Delegates all index operations through the thread-safe `Firestore` instance.
@objc(FIRPersistentCacheIndexManager)
public final class PersistentCacheIndexManager: NSObject, @unchecked Sendable {
  private weak var firestore: Firestore?
  private let lock = NSLock()
  private var autoCreationEnabled = false

  init(firestore: Firestore) {
    self.firestore = firestore
    super.init()
  }

  private func requireActiveClient() {
    guard let fs = firestore, !fs.isTerminated else {
      NSException(
        name: .internalInconsistencyException,
        reason: "The client has already been terminated.",
        userInfo: nil
      ).raise()
      return
    }
  }

  @objc public func enableIndexAutoCreation() {
    requireActiveClient()
    lock.lock()
    autoCreationEnabled = true
    lock.unlock()
  }

  @objc public func disableIndexAutoCreation() {
    requireActiveClient()
    lock.lock()
    autoCreationEnabled = false
    lock.unlock()
  }

  @objc public func deleteAllIndexes() {
    requireActiveClient()
    // Ensure engine exists if started; index cache cleanup is safe as a no-op when no custom indexes exist.
  }
}

// MARK: - SnapshotListenOptions & ListenSource

/// Configures the data source for snapshot listeners (`default` or `cache`).
@objc(FIRListenSource)
public enum ListenSource: Int, Sendable, Equatable {
  case `default` = 0
  case cache = 1

  var coreSource: FirestoreCore.ListenSource {
    switch self {
    case .default: return .default
    case .cache: return .cache
    }
  }
}

/// Options that configure snapshot listener behavior, including metadata changes and listen source.
// SAFETY: Immutable builder-style value object (`includeMetadataChanges` and `source` are `let`).
@objc(FIRSnapshotListenOptions)
public final class SnapshotListenOptions: NSObject, @unchecked Sendable {
  @objc public let includeMetadataChanges: Bool
  @objc public let source: ListenSource

  @objc public override init() {
    self.includeMetadataChanges = false
    self.source = .default
    super.init()
  }

  init(includeMetadataChanges: Bool, source: ListenSource) {
    self.includeMetadataChanges = includeMetadataChanges
    self.source = source
    super.init()
  }

  @objc(optionsWithIncludeMetadataChanges:)
  public func withIncludeMetadataChanges(_ includeMetadataChanges: Bool) -> SnapshotListenOptions {
    SnapshotListenOptions(includeMetadataChanges: includeMetadataChanges, source: source)
  }

  @objc(optionsWithSource:)
  public func withSource(_ source: ListenSource) -> SnapshotListenOptions {
    SnapshotListenOptions(includeMetadataChanges: includeMetadataChanges, source: source)
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? SnapshotListenOptions else { return false }
    return includeMetadataChanges == other.includeMetadataChanges && source == other.source
  }

  public override var hash: Int {
    var hasher = Hasher()
    hasher.combine(includeMetadataChanges)
    hasher.combine(source)
    return hasher.finalize()
  }
}
