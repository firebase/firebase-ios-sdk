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
import Foundation

// MARK: - LocalCacheSettings

/// Marker protocol for Firestore local cache settings (`PersistentCacheSettings` or
/// `MemoryCacheSettings`).
@objc(FIRLocalCacheSettings)
public protocol LocalCacheSettings: NSObjectProtocol {}

/// Marker protocol for memory cache garbage collector settings (`MemoryEagerGCSetting` or
/// `MemoryLRUGCSettings`).
@objc(FIRMemoryGarbageCollectorSettings)
public protocol MemoryGarbageCollectorSettings: NSObjectProtocol {}

// SAFETY: Immutable configuration object (`sizeBytes` is `let`).
/// Configures Firestore to use persistent disk-backed local caching with LRU garbage collection.
@objc(FIRPersistentCacheSettings)
public final class PersistentCacheSettings: NSObject, LocalCacheSettings, NSCopying,
  @unchecked Sendable {
  @objc let sizeBytes: NSNumber

  /// Creates persistent cache settings using the default 100 MB cache size threshold.
  @objc override public init() {
    sizeBytes = NSNumber(value: Int64(100 * 1024 * 1024))
    super.init()
  }

  /// Creates persistent cache settings with the specified cache size threshold in bytes.
  @objc(initWithSizeBytes:)
  public init(sizeBytes: NSNumber) {
    let raw = sizeBytes.int64Value
    if raw != FirestoreCacheSizeUnlimited, raw < 1 * 1024 * 1024 {
      throwInvalidArgument("Cache size must be set to at least 1048576 bytes.")
    }
    self.sizeBytes = sizeBytes
    super.init()
  }

  /// Returns a copy of this `PersistentCacheSettings` instance.
  public func copy(with zone: NSZone? = nil) -> Any {
    PersistentCacheSettings(sizeBytes: sizeBytes)
  }

  /// Returns whether `object` is a `PersistentCacheSettings` with the same `sizeBytes`.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? PersistentCacheSettings else { return false }
    return sizeBytes.int64Value == other.sizeBytes.int64Value
  }

  /// A hash value derived from `sizeBytes`.
  override public var hash: Int {
    sizeBytes.int64Value.hashValue
  }
}

// SAFETY: Stateless immutable `NSObject` configuration marker.
/// Configures memory-only persistence to eagerly garbage-collect unreferenced documents.
@objc(FIRMemoryEagerGCSettings)
public final class MemoryEagerGCSetting: NSObject, MemoryGarbageCollectorSettings, NSCopying,
  @unchecked Sendable {
  /// Creates an eager garbage collector setting for in-memory caching.
  @objc override public init() {
    super.init()
  }

  /// Returns a copy of this `MemoryEagerGCSetting` instance.
  public func copy(with zone: NSZone? = nil) -> Any {
    MemoryEagerGCSetting()
  }

  /// Returns whether `object` is a `MemoryEagerGCSetting`.
  override public func isEqual(_ object: Any?) -> Bool {
    object is MemoryEagerGCSetting
  }

  /// A constant hash value for `MemoryEagerGCSetting`.
  override public var hash: Int { 1 }
}

// SAFETY: Immutable configuration object (`sizeBytes` is `let`).
/// Configures memory-only persistence to garbage-collect documents using an LRU byte threshold.
@objc(FIRMemoryLRUGCSettings)
public final class MemoryLRUGCSettings: NSObject, MemoryGarbageCollectorSettings, NSCopying,
  @unchecked Sendable {
  @objc let sizeBytes: NSNumber

  /// Creates LRU memory garbage collector settings using the default 100 MB threshold.
  @objc override public init() {
    sizeBytes = NSNumber(value: Int64(100 * 1024 * 1024))
    super.init()
  }

  /// Creates LRU memory garbage collector settings with the specified byte threshold.
  @objc(initWithSizeBytes:)
  public init(sizeBytes: NSNumber) {
    self.sizeBytes = sizeBytes
    super.init()
  }

  /// Returns a copy of this `MemoryLRUGCSettings` instance.
  public func copy(with zone: NSZone? = nil) -> Any {
    MemoryLRUGCSettings(sizeBytes: sizeBytes)
  }

  /// Returns whether `object` is a `MemoryLRUGCSettings` with the same `sizeBytes`.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? MemoryLRUGCSettings else { return false }
    return sizeBytes.int64Value == other.sizeBytes.int64Value
  }

  /// A hash value derived from `sizeBytes`.
  override public var hash: Int {
    sizeBytes.int64Value.hashValue
  }
}

// SAFETY: Immutable `garbageCollectorSettings` reference.
/// Configures Firestore to store cached data exclusively in memory.
@objc(FIRMemoryCacheSettings)
public final class MemoryCacheSettings: NSObject, LocalCacheSettings, NSCopying,
  @unchecked Sendable {
  let garbageCollectorSettings: any MemoryGarbageCollectorSettings

  /// Creates memory cache settings using default `MemoryLRUGCSettings`.
  @objc override public init() {
    garbageCollectorSettings = MemoryLRUGCSettings()
    super.init()
  }

  /// Creates memory cache settings with the specified garbage collector policy.
  @objc(initWithGarbageCollectorSettings:)
  public init(garbageCollectorSettings: any MemoryGarbageCollectorSettings) {
    self.garbageCollectorSettings = garbageCollectorSettings
    super.init()
  }

  /// Returns a copy of this `MemoryCacheSettings` instance.
  public func copy(with zone: NSZone? = nil) -> Any {
    MemoryCacheSettings(garbageCollectorSettings: garbageCollectorSettings)
  }

  /// Returns whether `object` is a `MemoryCacheSettings` with equal garbage collector settings.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? MemoryCacheSettings else { return false }
    return garbageCollectorSettings.isEqual(other.garbageCollectorSettings)
  }

  /// A hash value derived from `garbageCollectorSettings`.
  override public var hash: Int {
    garbageCollectorSettings.hash
  }
}

// MARK: - PersistentCacheIndexManager

/// Manages local persistent cache composite indexes for accelerating offline queries.
// SAFETY: Delegates all index operations through the thread-safe `Firestore` instance.
@objc(FIRPersistentCacheIndexManager)
public final class PersistentCacheIndexManager: NSObject, @unchecked Sendable {
  private weak var firestore: Firestore?

  init(firestore: Firestore) {
    self.firestore = firestore
    super.init()
  }

  private func requireActiveClient() -> Firestore {
    guard let fs = firestore, !fs.isTerminated else {
      throwIllegalState("The client has already been terminated.")
    }
    return fs
  }

  /// Enables local index auto-creation for queries executed against persistent cache.
  @objc public func enableIndexAutoCreation() {
    let fs = requireActiveClient()
    fs.enqueueOperation {
      if let engine = try? fs.ensureEngine() {
        try? await engine.setIndexAutoCreationEnabled(true)
      }
    }
  }

  /// Disables local index auto-creation for queries executed against persistent cache.
  @objc public func disableIndexAutoCreation() {
    let fs = requireActiveClient()
    fs.enqueueOperation {
      if let engine = try? fs.ensureEngine() {
        try? await engine.setIndexAutoCreationEnabled(false)
      }
    }
  }

  /// Deletes all persistent cache composite indexes and their stored index entries.
  @objc public func deleteAllIndexes() {
    let fs = requireActiveClient()
    fs.enqueueOperation {
      if let engine = try? fs.ensureEngine() {
        try? await engine.deleteAllCompositeIndexes()
      }
    }
  }
}

// MARK: - SnapshotListenOptions & ListenSource

/// Configures the data source for snapshot listeners (`default` or `cache`).
@objc(FIRListenSource)
public enum ListenSource: UInt, Sendable, Equatable {
  /// Synchronizes snapshot events with both the Firestore server and local cache.
  case `default` = 0
  /// Delivers snapshot events exclusively from the local cache without opening a server stream.
  case cache = 1

  var coreSource: FirestoreCore.ListenSource {
    switch self {
    case .default: return .default
    case .cache: return .cache
    }
  }
}

// SAFETY: Immutable builder-style value object (`includeMetadataChanges` and `source` are `let`).
/// Options that configure snapshot listener behavior, including metadata changes and listen source.
@objc(FIRSnapshotListenOptions)
public final class SnapshotListenOptions: NSObject, @unchecked Sendable {
  /// Whether metadata-only changes should trigger listener events.
  @objc public let includeMetadataChanges: Bool
  /// The data source (`default` or `cache`) from which the listener receives snapshots.
  @objc public let source: ListenSource

  /// Creates default listen options (`includeMetadataChanges = false`, `source = .default`).
  @objc override public init() {
    includeMetadataChanges = false
    source = .default
    super.init()
  }

  init(includeMetadataChanges: Bool, source: ListenSource) {
    self.includeMetadataChanges = includeMetadataChanges
    self.source = source
    super.init()
  }

  /// Returns a new `SnapshotListenOptions` instance with `includeMetadataChanges` set.
  @objc(optionsWithIncludeMetadataChanges:)
  public func withIncludeMetadataChanges(_ includeMetadataChanges: Bool) -> SnapshotListenOptions {
    SnapshotListenOptions(includeMetadataChanges: includeMetadataChanges, source: source)
  }

  /// Returns a new `SnapshotListenOptions` instance with `source` set.
  @objc(optionsWithSource:)
  public func withSource(_ source: ListenSource) -> SnapshotListenOptions {
    SnapshotListenOptions(includeMetadataChanges: includeMetadataChanges, source: source)
  }

  /// Returns whether `object` is a `SnapshotListenOptions` with equal flags and source.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? SnapshotListenOptions else { return false }
    return includeMetadataChanges == other.includeMetadataChanges && source == other.source
  }

  /// A hash value combining `includeMetadataChanges` and `source`.
  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(includeMetadataChanges)
    hasher.combine(source)
    return hasher.finalize()
  }
}
