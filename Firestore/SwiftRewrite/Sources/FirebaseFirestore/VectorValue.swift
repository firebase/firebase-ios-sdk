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

/// Represents a vector type in Firestore documents for vector embeddings and nearest-neighbor
/// search.
// SAFETY: Immutable `let` array of `Double` values.
@objc(FIRVectorValue)
public final class VectorValue: NSObject, NSCopying, @unchecked Sendable {
  let coreVector: FirestoreCore.VectorValue

  /// Creates a `VectorValue` constructed with a copy of the given array of `Double` values.
  public init(_ array: [Double]) {
    coreVector = FirestoreCore.VectorValue(array)
    super.init()
  }

  /// Objective-C initializer accepting an array of `NSNumber` elements.
  @available(swift, obsoleted: 1.0)
  @objc(initWithArray:)
  public init(objcArray array: [NSNumber]) {
    coreVector = FirestoreCore.VectorValue(array.map(\.doubleValue))
    super.init()
  }

  init(core: FirestoreCore.VectorValue) {
    coreVector = core
    super.init()
  }

  /// Returns a copy of the raw `Double` array that represents the vector.
  public var array: [Double] { coreVector.values }

  /// Objective-C accessor returning the vector elements as `[NSNumber]`.
  @available(swift, obsoleted: 1.0)
  @objc(array)
  public var objcArray: [NSNumber] {
    coreVector.values.map(NSNumber.init(value:))
  }

  /// Returns `self` since `VectorValue` is immutable.
  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  /// Returns whether `object` is a `VectorValue` with identical elements.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? VectorValue else { return false }
    return coreVector == other.coreVector
  }

  /// Hash value combining the vector elements.
  override public var hash: Int {
    coreVector.hashValue
  }

  /// Debug description of this `VectorValue`.
  override public var description: String {
    "<FIRVectorValue: \(coreVector.values)>"
  }
}
