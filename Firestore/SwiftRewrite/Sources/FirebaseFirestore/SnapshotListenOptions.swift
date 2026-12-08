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
