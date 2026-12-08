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

import CoreFoundation
internal import FirestoreCore
import Foundation

/// Configures the behavior of `getDocument` and `getDocuments` calls (`default`, `server`, or
/// `cache`).
@objc(FIRFirestoreSource)
public enum FirestoreSource: UInt, Sendable, Equatable {
  /// Fetches an up-to-date server snapshot, falling back to cache if offline.
  case `default` = 0
  /// Fetches exclusively from the server, failing if offline.
  case server = 1
  /// Returns immediately from local cache without contacting the server.
  case cache = 2

  var coreSource: GetSource {
    switch self {
    case .default: return .default
    case .server: return .server
    case .cache: return .cache
    }
  }
}

/// Controls the return value for server timestamps that have not yet been set to their final value.
@objc(FIRServerTimestampBehavior)
public enum ServerTimestampBehavior: Int, Sendable, Equatable {
  /// Returns `NSNull` for pending server timestamps.
  case none = 0
  /// Returns a local client estimate for pending server timestamps.
  case estimate = 1
  /// Returns the previous field value for pending server timestamps, or `NSNull` if absent.
  case previous = 2
}

/// The type of change that occurred to a document in a query snapshot (`added`, `modified`, or
/// `removed`).
@frozen
@objc(FIRDocumentChangeType)
public enum DocumentChangeType: Int, Sendable, Equatable {
  /// Indicates a new document was added to the set of documents matching the query.
  case added = 0
  /// Indicates a document within the query was modified.
  case modified = 1
  /// Indicates a document within the query was removed.
  case removed = 2
}

/// Configures the data source for `AggregateQuery` execution (`server`).
@objc(FIRAggregateSource)
public enum AggregateSource: UInt, Sendable, Equatable {
  /// Performs the aggregation on the server and downloads the result.
  case server = 0
}

/// The execution state of a `LoadBundleTask` (`error`, `inProgress`, or `success`).
@objc(FIRLoadBundleTaskState)
public enum LoadBundleTaskState: Int, Sendable, Equatable {
  /// Bundle loading failed with an error.
  case error = 0
  /// Bundle loading is currently in progress.
  case inProgress = 1
  /// Bundle loading completed successfully.
  case success = 2
}

/// Metadata about a snapshot, describing the state of the snapshot.
// SAFETY: Immutable `hasPendingWrites` and `isFromCache` booleans.
@objc(FIRSnapshotMetadata)
public final class SnapshotMetadata: NSObject, @unchecked Sendable {
  /// `true` if the snapshot contains the result of local writes not yet committed to the backend.
  @objc public let hasPendingWrites: Bool

  /// `true` if the snapshot was created from cached data rather than guaranteed up-to-date server
  /// data.
  @objc public let isFromCache: Bool

  /// Objective-C getter alias for `hasPendingWrites`.
  @available(swift, obsoleted: 1.0)
  @objc(pendingWrites)
  public var _objcPendingWrites: Bool { hasPendingWrites }

  /// Objective-C getter alias for `isFromCache`.
  @available(swift, obsoleted: 1.0)
  @objc(fromCache)
  public var _objcFromCache: Bool { isFromCache }

  private static let cachedSyncedServer = SnapshotMetadata(
    hasPendingWrites: false,
    isFromCache: false
  )
  private static let cachedPendingServer = SnapshotMetadata(
    hasPendingWrites: true,
    isFromCache: false
  )
  private static let cachedSyncedLocal = SnapshotMetadata(
    hasPendingWrites: false,
    isFromCache: true
  )
  private static let cachedPendingLocal = SnapshotMetadata(
    hasPendingWrites: true,
    isFromCache: true
  )

  static func shared(hasPendingWrites: Bool, isFromCache: Bool) -> SnapshotMetadata {
    switch (hasPendingWrites, isFromCache) {
    case (false, false): return cachedSyncedServer
    case (true, false): return cachedPendingServer
    case (false, true): return cachedSyncedLocal
    case (true, true): return cachedPendingLocal
    }
  }

  init(hasPendingWrites: Bool, isFromCache: Bool) {
    self.hasPendingWrites = hasPendingWrites
    self.isFromCache = isFromCache
    super.init()
  }

  /// Returns whether `object` is a `SnapshotMetadata` with equal `hasPendingWrites` and
  /// `isFromCache`.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? SnapshotMetadata else { return false }
    return hasPendingWrites == other.hasPendingWrites && isFromCache == other.isFromCache
  }

  /// Hash value combining `hasPendingWrites` and `isFromCache`.
  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(hasPendingWrites)
    hasher.combine(isFromCache)
    return hasher.finalize()
  }
}
