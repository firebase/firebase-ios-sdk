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

internal import FirebaseFirestoreObjCInternal
internal import FirestoreCore
internal import FirestoreTransport
import Foundation

/// Serial FIFO task chain ensuring callback-based Firestore API initiations enter `FirestoreClient`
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

// SAFETY: All mutable configuration properties are synchronized by `lock` (`NSLock`), and
// `Firestore` also copies settings defensively on `get` and `set`.
/// Settings used to configure a `Firestore` instance (`@objc(FIRFirestoreSettings)`).
@objc(FIRFirestoreSettings)
public final class FirestoreSettings: NSObject, NSCopying, @unchecked Sendable {
  private static let installObjCNilGuards: Void = {
    _FSTInstallSettingsNilGuards(FirestoreSettings.self)
  }()

  private static let defaultHost = "firestore.googleapis.com"
  private static let minimumCacheSizeBytes: Int64 = 1 * 1024 * 1024
  private static let defaultCacheSizeBytes: Int64 = 100 * 1024 * 1024

  private let lock = NSLock()
  private var _host: String = defaultHost
  private var _isSSLEnabled: Bool = true
  private var _dispatchQueue: DispatchQueue = .main
  private var _isPersistenceEnabled: Bool = true
  private var _cacheSizeBytes: Int64 = defaultCacheSizeBytes
  private var _hasExplicitDeprecatedCacheSetting: Bool = false
  private var _explicitCacheSettings: (any LocalCacheSettings)?
  private var _persistenceDirectoryURL: URL?

  private struct Snapshot {
    let host: String
    let isSSLEnabled: Bool
    let dispatchQueue: DispatchQueue
    let isPersistenceEnabled: Bool
    let cacheSizeBytes: Int64
    let hasExplicitDeprecatedCacheSetting: Bool
    let explicitCacheSettings: (any LocalCacheSettings)?
    let effectiveCacheSettings: any LocalCacheSettings
    let persistenceDirectoryURL: URL?
  }

  /// The hostname to connect to.
  @objc(host)
  public var host: String {
    get {
      lock.lock()
      defer { lock.unlock() }
      return _host
    }
    set {
      lock.lock()
      _host = newValue
      lock.unlock()
    }
  }

  /// Whether to use SSL when connecting.
  @objc(sslEnabled)
  public var isSSLEnabled: Bool {
    get {
      lock.lock()
      defer { lock.unlock() }
      return _isSSLEnabled
    }
    set {
      lock.lock()
      _isSSLEnabled = newValue
      lock.unlock()
    }
  }

  /// A dispatch queue used to execute all completion handlers and event handlers.
  @objc(dispatchQueue)
  public var dispatchQueue: DispatchQueue {
    get {
      lock.lock()
      defer { lock.unlock() }
      return _dispatchQueue
    }
    set {
      lock.lock()
      _dispatchQueue = newValue
      lock.unlock()
    }
  }

  /// Set to `false` to disable local persistent storage.
  @available(*, deprecated, message: "This field is deprecated. Use `cacheSettings` instead.")
  @objc(persistenceEnabled)
  public var isPersistenceEnabled: Bool {
    get {
      lock.lock()
      defer { lock.unlock() }
      return _isPersistenceEnabled
    }
    set {
      lock.lock()
      _isPersistenceEnabled = newValue
      _hasExplicitDeprecatedCacheSetting = true
      lock.unlock()
    }
  }

  /// Sets the cache size threshold above which the SDK attempts to collect least-recently-used
  /// documents. Set to `FirestoreCacheSizeUnlimited` to disable garbage collection.
  @available(*, deprecated, message: "This field is deprecated. Use `cacheSettings` instead.")
  @objc public var cacheSizeBytes: Int64 {
    get {
      lock.lock()
      defer { lock.unlock() }
      return _cacheSizeBytes
    }
    set {
      if newValue != FirestoreCacheSizeUnlimited && newValue < Self.minimumCacheSizeBytes {
        throwInvalidArgument("Cache size must be set to at least 1048576 bytes.")
      }
      lock.lock()
      _cacheSizeBytes = newValue
      _hasExplicitDeprecatedCacheSetting = true
      lock.unlock()
    }
  }

  /// Specifies the cache used by the SDK (`PersistentCacheSettings` or `MemoryCacheSettings`).
  @objc public var cacheSettings: any LocalCacheSettings {
    get {
      lock.lock()
      defer { lock.unlock() }
      return cacheSettingsLocked()
    }
    set {
      let copied =
        (newValue as? NSCopying)?.copy(with: nil) as? (any LocalCacheSettings) ?? newValue
      lock.lock()
      _explicitCacheSettings = copied
      lock.unlock()
    }
  }

  /// Optional directory override for local SQLite persistence files used in tests.
  var persistenceDirectoryURL: URL? {
    get {
      lock.lock()
      defer { lock.unlock() }
      return _persistenceDirectoryURL
    }
    set {
      lock.lock()
      _persistenceDirectoryURL = newValue
      lock.unlock()
    }
  }

  var hasMixedCacheSettings: Bool {
    lock.lock()
    defer { lock.unlock() }
    return _hasExplicitDeprecatedCacheSetting && _explicitCacheSettings != nil
  }

  var isDefaultHost: Bool {
    lock.lock()
    defer { lock.unlock() }
    return _host == Self.defaultHost
  }

  /// Creates and returns a `FirestoreSettings` instance with default configuration values.
  @objc override public init() {
    _ = Self.installObjCNilGuards
    super.init()
  }

  /// Objective-C getter alias for `isSSLEnabled`.
  @available(swift, obsoleted: 1.0)
  @objc(isSSLEnabled)
  public func _objcIsSSLEnabled() -> Bool {
    isSSLEnabled
  }

  /// Objective-C getter alias for `isPersistenceEnabled`.
  @available(swift, obsoleted: 1.0)
  @objc(isPersistenceEnabled)
  public func _objcIsPersistenceEnabled() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return _isPersistenceEnabled
  }

  private func cacheSettingsLocked() -> any LocalCacheSettings {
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

  private func captureSnapshot() -> Snapshot {
    lock.lock()
    defer { lock.unlock() }
    let copiedExplicit =
      (_explicitCacheSettings as? NSCopying)?.copy(with: nil) as? (any LocalCacheSettings)
        ?? _explicitCacheSettings
    return Snapshot(
      host: _host,
      isSSLEnabled: _isSSLEnabled,
      dispatchQueue: _dispatchQueue,
      isPersistenceEnabled: _isPersistenceEnabled,
      cacheSizeBytes: _cacheSizeBytes,
      hasExplicitDeprecatedCacheSetting: _hasExplicitDeprecatedCacheSetting,
      explicitCacheSettings: copiedExplicit,
      effectiveCacheSettings: cacheSettingsLocked(),
      persistenceDirectoryURL: _persistenceDirectoryURL
    )
  }

  func defensiveCopy() -> FirestoreSettings {
    let snap = captureSnapshot()
    let copy = FirestoreSettings()
    copy._host = snap.host
    copy._isSSLEnabled = snap.isSSLEnabled
    copy._dispatchQueue = snap.dispatchQueue
    copy._isPersistenceEnabled = snap.isPersistenceEnabled
    copy._cacheSizeBytes = snap.cacheSizeBytes
    copy._hasExplicitDeprecatedCacheSetting = snap.hasExplicitDeprecatedCacheSetting
    copy._explicitCacheSettings = snap.explicitCacheSettings
    copy._persistenceDirectoryURL = snap.persistenceDirectoryURL
    return copy
  }

  /// Creates a copy of this `FirestoreSettings` instance.
  public func copy(with zone: NSZone? = nil) -> Any {
    defensiveCopy()
  }

  /// Returns whether `object` is a `FirestoreSettings` instance with identical configuration.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? FirestoreSettings else { return false }
    if self === other { return true }
    let lhs = captureSnapshot()
    let rhs = other.captureSnapshot()
    return lhs.host == rhs.host
      && lhs.isSSLEnabled == rhs.isSSLEnabled
      && lhs.dispatchQueue === rhs.dispatchQueue
      && lhs.isPersistenceEnabled == rhs.isPersistenceEnabled
      && lhs.cacheSizeBytes == rhs.cacheSizeBytes
      && lhs.persistenceDirectoryURL == rhs.persistenceDirectoryURL
      && lhs.effectiveCacheSettings.isEqual(rhs.effectiveCacheSettings)
  }

  /// A hash value combining all configuration fields of this `FirestoreSettings` instance.
  override public var hash: Int {
    let snap = captureSnapshot()
    var hasher = Hasher()
    hasher.combine(snap.host)
    hasher.combine(snap.isSSLEnabled)
    hasher.combine(ObjectIdentifier(snap.dispatchQueue))
    hasher.combine(snap.isPersistenceEnabled)
    hasher.combine(snap.cacheSizeBytes)
    hasher.combine(snap.persistenceDirectoryURL)
    hasher.combine(snap.effectiveCacheSettings.hash)
    return hasher.finalize()
  }

  var usesPersistentCache: Bool {
    lock.lock()
    defer { lock.unlock() }
    if let explicit = _explicitCacheSettings {
      return explicit is PersistentCacheSettings
    }
    return _isPersistenceEnabled
  }

  var usesMemoryEagerGC: Bool {
    lock.lock()
    defer { lock.unlock() }
    if let mem = _explicitCacheSettings as? MemoryCacheSettings {
      return mem.garbageCollectorSettings is MemoryEagerGCSetting
    }
    return false
  }

  var effectiveCacheSizeBytes: Int64 {
    lock.lock()
    defer { lock.unlock() }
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
