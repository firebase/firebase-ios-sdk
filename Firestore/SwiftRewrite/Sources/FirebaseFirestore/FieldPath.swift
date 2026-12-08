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

/// A `FieldPath` refers to a field in a document, supporting fields containing special characters.
// SAFETY: Immutable `corePath` value type.
@objc(FIRFieldPath)
public final class FieldPath: NSObject, NSCopying, @unchecked Sendable {
  let corePath: FirestoreCore.FieldPath

  /// Creates a `FieldPath` from an array of non-empty field name segments.
  @objc(initWithFields:)
  public init(_ fieldNames: [String]) {
    if fieldNames.isEmpty {
      throwInvalidArgument("Invalid field path. Provided names must not be empty.")
    }
    for (idx, name) in fieldNames.enumerated() where name.isEmpty {
      throwInvalidArgument("Invalid field name at index \(idx). Field names must not be empty.")
    }
    corePath = FirestoreCore.FieldPath(fieldNames)
    super.init()
  }

  init(core: FirestoreCore.FieldPath) {
    corePath = core
    super.init()
  }

  /// Returns a special sentinel `FieldPath` to refer to the ID of a document.
  @objc(documentID)
  public class func documentID() -> FieldPath {
    FieldPath(core: .keyFieldPath)
  }

  /// Returns `self` since `FieldPath` is immutable.
  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  /// Returns whether `object` is a `FieldPath` with identical raw UTF-8 segments.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? FieldPath else { return false }
    return corePath == other.corePath
  }

  /// Hash value combining the field path segments.
  override public var hash: Int {
    corePath.hashValue
  }

  /// Server-formatted string representation of this `FieldPath`.
  override public var description: String {
    corePath.serverFormatString
  }
}

// MARK: - Public Enums & Metadata
