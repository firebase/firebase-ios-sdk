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

/// Sentinel values that can be used when writing document fields with `setData()` or
/// `updateData()`.
// SAFETY: Immutable kind; mutable array-transform inputs are copied at init time.
@objc(FIRFieldValue)
public final class FieldValue: NSObject, @unchecked Sendable {
  enum Kind: Sendable {
    case delete
    case serverTimestamp
    case arrayUnion([UncheckedSendableBox<Any>])
    case arrayRemove([UncheckedSendableBox<Any>])
    case doubleIncrement(Double)
    case integerIncrement(Int64)
    case doubleMinimum(Double)
    case integerMinimum(Int64)
    case doubleMaximum(Double)
    case integerMaximum(Int64)
  }

  let kind: Kind

  var methodName: String {
    switch kind {
    case .delete: return "FieldValue.delete()"
    case .serverTimestamp: return "FieldValue.serverTimestamp()"
    case .arrayUnion: return "FieldValue.arrayUnion()"
    case .arrayRemove: return "FieldValue.arrayRemove()"
    case .doubleIncrement, .integerIncrement: return "FieldValue.increment()"
    case .doubleMinimum, .integerMinimum: return "FieldValue.minimum()"
    case .doubleMaximum, .integerMaximum: return "FieldValue.maximum()"
    }
  }

  init(_ kind: Kind) {
    self.kind = kind
    super.init()
  }

  /// Returns a sentinel for use with `updateData()` or `setData(merge: true)` to mark a field for
  /// deletion.
  @objc(fieldValueForDelete)
  public class func delete() -> FieldValue {
    FieldValue(.delete)
  }

  /// Returns a sentinel for use with `setData()` or `updateData()` to include a server-generated
  /// timestamp.
  @objc(fieldValueForServerTimestamp)
  public class func serverTimestamp() -> FieldValue {
    FieldValue(.serverTimestamp)
  }

  /// Returns a sentinel telling the server to union the given elements into an array field.
  @objc(fieldValueForArrayUnion:)
  public class func arrayUnion(_ elements: [Any]) -> FieldValue {
    let copied = elements.map { UncheckedSendableBox(value: FirestoreValueSnapshot.copy($0)) }
    return FieldValue(.arrayUnion(copied))
  }

  /// Returns a sentinel telling the server to remove all instances of the given elements from an
  /// array field.
  @objc(fieldValueForArrayRemove:)
  public class func arrayRemove(_ elements: [Any]) -> FieldValue {
    let copied = elements.map { UncheckedSendableBox(value: FirestoreValueSnapshot.copy($0)) }
    return FieldValue(.arrayRemove(copied))
  }

  /// Returns a sentinel telling the server to increment the field's numeric value by `d`.
  @objc(fieldValueForDoubleIncrement:)
  public class func increment(_ d: Double) -> FieldValue {
    FieldValue(.doubleIncrement(d))
  }

  /// Returns a sentinel telling the server to increment the field's numeric value by `l`.
  @objc(fieldValueForIntegerIncrement:)
  public class func increment(_ l: Int64) -> FieldValue {
    FieldValue(.integerIncrement(l))
  }

  /// Returns a sentinel telling the server to set the field to the minimum of its current value and
  /// `d`.
  @objc(fieldValueForDoubleMinimum:)
  public class func minimum(_ d: Double) -> FieldValue {
    FieldValue(.doubleMinimum(d))
  }

  /// Returns a sentinel telling the server to set the field to the minimum of its current value and
  /// `l`.
  @objc(fieldValueForIntegerMinimum:)
  public class func minimum(_ l: Int64) -> FieldValue {
    FieldValue(.integerMinimum(l))
  }

  /// Returns a sentinel telling the server to set the field to the maximum of its current value and
  /// `d`.
  @objc(fieldValueForDoubleMaximum:)
  public class func maximum(_ d: Double) -> FieldValue {
    FieldValue(.doubleMaximum(d))
  }

  /// Returns a sentinel telling the server to set the field to the maximum of its current value and
  /// `l`.
  @objc(fieldValueForIntegerMaximum:)
  public class func maximum(_ l: Int64) -> FieldValue {
    FieldValue(.integerMaximum(l))
  }

  /// Creates a new `VectorValue` constructed with a copy of the given array of `Double` values.
  public class func vector(_ array: [Double]) -> VectorValue {
    VectorValue(array)
  }

  /// Creates a new `VectorValue` constructed with a copy of the given array of `Float` values.
  public class func vector(_ array: [Float]) -> VectorValue {
    VectorValue(array.map(Double.init))
  }

  /// Objective-C bridge for `vector(_:)` accepting an array of `NSNumber` values.
  @available(swift, obsoleted: 1.0)
  @objc(vectorWithArray:)
  public class func _objcVector(_ array: [NSNumber]) -> VectorValue {
    VectorValue(array.map(\.doubleValue))
  }

  /// Returns whether `object` is a `FieldValue` representing the same operation and payload.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? FieldValue else { return false }
    if self === other { return true }
    switch (kind, other.kind) {
    case (.delete, .delete), (.serverTimestamp, .serverTimestamp):
      return true
    case let (.doubleIncrement(a), .doubleIncrement(b)):
      return FirestoreCompare.doubleBitwiseEqual(a, b)
    case let (.integerIncrement(a), .integerIncrement(b)):
      return a == b
    case let (.doubleMinimum(a), .doubleMinimum(b)):
      return FirestoreCompare.doubleBitwiseEqual(a, b)
    case let (.integerMinimum(a), .integerMinimum(b)):
      return a == b
    case let (.doubleMaximum(a), .doubleMaximum(b)):
      return FirestoreCompare.doubleBitwiseEqual(a, b)
    case let (.integerMaximum(a), .integerMaximum(b)):
      return a == b
    case let (.arrayUnion(a), .arrayUnion(b)), let (.arrayRemove(a), .arrayRemove(b)):
      guard a.count == b.count else { return false }
      for i in 0 ..< a.count
        where !FirestoreValueEquality.valuesEqual(a[i].value, b[i].value) {
        return false
      }
      return true
    default:
      return false
    }
  }

  /// Hash value consistent with `isEqual(_:)`.
  override public var hash: Int {
    var hasher = Hasher()
    switch kind {
    case .delete: hasher.combine(0)
    case .serverTimestamp: hasher.combine(1)
    case let .doubleIncrement(d):
      hasher.combine(2)
      FirestoreCompare.hashDoubleBitwise(d, into: &hasher)
    case let .integerIncrement(i):
      hasher.combine(3)
      hasher.combine(i)
    case let .doubleMinimum(d):
      hasher.combine(6)
      FirestoreCompare.hashDoubleBitwise(d, into: &hasher)
    case let .integerMinimum(i):
      hasher.combine(7)
      hasher.combine(i)
    case let .doubleMaximum(d):
      hasher.combine(8)
      FirestoreCompare.hashDoubleBitwise(d, into: &hasher)
    case let .integerMaximum(i):
      hasher.combine(9)
      hasher.combine(i)
    case let .arrayUnion(elems):
      hasher.combine(4)
      hasher.combine(elems.count)
      for elem in elems {
        FirestoreValueEquality.hashValue(elem.value, into: &hasher)
      }
    case let .arrayRemove(elems):
      hasher.combine(5)
      hasher.combine(elems.count)
      for elem in elems {
        FirestoreValueEquality.hashValue(elem.value, into: &hasher)
      }
    }
    return hasher.finalize()
  }
}

/// Typed sendable wrapper used to pass non-`Sendable` values across concurrency boundaries where
/// safety is enforced by Firestore's execution invariants.
// SAFETY: Callers fall into three categories: (1) callback closures invoked only on
// `FirestoreSettings.dispatchQueue` or the dedicated transaction worker queue, (2) snapshotted user
// values copied via `FirestoreValueSnapshot.copy(_:)` for `FieldValue` and `Filter`, and (3)
// thread-safe `any ListenerRegistration` handles or single-owner `InputStream`/`Error` values
// transferred across async handoffs.
