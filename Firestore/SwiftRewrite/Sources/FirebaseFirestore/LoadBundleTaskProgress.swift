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

/// Represents the progress of a `LoadBundleTask`.
// SAFETY: All stored properties are immutable `let` value types.
@objc(FIRLoadBundleTaskProgress)
public final class LoadBundleTaskProgress: NSObject, @unchecked Sendable {
  /// Number of documents loaded so far.
  @objc public let documentsLoaded: Int
  /// Total number of documents in the bundle, or 0 if the bundle failed to parse.
  @objc public let totalDocuments: Int
  /// Number of bytes loaded so far.
  @objc public let bytesLoaded: Int
  /// Total number of bytes in the bundle, or 0 if the bundle failed to parse.
  @objc public let totalBytes: Int
  /// Current execution state of the bundle load task.
  @objc public let state: LoadBundleTaskState

  init(_ core: FirestoreCore.LoadBundleTaskProgress) {
    documentsLoaded = Int(core.documentsLoaded)
    totalDocuments = Int(core.totalDocuments)
    bytesLoaded = Int(core.bytesLoaded)
    totalBytes = Int(core.totalBytes)
    switch core.state {
    case .error: state = .error
    case .inProgress: state = .inProgress
    case .success: state = .success
    }
    super.init()
  }

  init(documentsLoaded: Int,
       totalDocuments: Int,
       bytesLoaded: Int,
       totalBytes: Int,
       state: LoadBundleTaskState) {
    self.documentsLoaded = documentsLoaded
    self.totalDocuments = totalDocuments
    self.bytesLoaded = bytesLoaded
    self.totalBytes = totalBytes
    self.state = state
    super.init()
  }

  /// Returns whether `object` is a `LoadBundleTaskProgress` with identical counts and state.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? LoadBundleTaskProgress else { return false }
    return documentsLoaded == other.documentsLoaded
      && totalDocuments == other.totalDocuments
      && bytesLoaded == other.bytesLoaded
      && totalBytes == other.totalBytes
      && state == other.state
  }

  /// A hash value combining all progress counters and state.
  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(documentsLoaded)
    hasher.combine(totalDocuments)
    hasher.combine(bytesLoaded)
    hasher.combine(totalBytes)
    hasher.combine(state.rawValue)
    return hasher.finalize()
  }
}
