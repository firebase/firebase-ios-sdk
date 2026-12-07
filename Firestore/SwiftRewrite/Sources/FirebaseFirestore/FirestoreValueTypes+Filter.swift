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

// MARK: - Public Composite & Field Filters

/// A `Filter` represents a restriction on one or more field values for use in a Firestore `Query`.
// SAFETY: Immutable storage; mutable filter inputs are copied at init time.
@objc(FIRFilter)
public final class Filter: NSObject, @unchecked Sendable {
  enum Storage: Sendable {
    case field(FirestoreCore.FieldPath, FilterOperator, UncheckedSendableBox<Any>)
    case and([Filter])
    case or([Filter])
  }

  let storage: Storage

  init(_ storage: Storage) {
    self.storage = storage
    super.init()
  }

  private static func parseDottedFieldPath(_ field: String) -> FirestoreCore.FieldPath {
    do {
      return try UserDataConverter.parseDottedFieldPath(field)
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  private static func boxed(_ value: Any) -> UncheckedSendableBox<Any> {
    UncheckedSendableBox(value: FirestoreValueSnapshot.copy(value))
  }

  // MARK: String Field Overloads

  /// Creates a new filter requiring the specified field to be equal to `value`.
  @objc(filterWhereField:isEqualTo:)
  public class func whereField(_ field: String, isEqualTo value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .equal, boxed(value)))
  }

  /// Creates a new filter requiring the specified field to not be equal to `value`.
  @objc(filterWhereField:isNotEqualTo:)
  public class func whereField(_ field: String, isNotEqualTo value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .notEqual, boxed(value)))
  }

  /// Creates a new filter requiring the specified field to be less than `value`.
  @objc(filterWhereField:isLessThan:)
  public class func whereField(_ field: String, isLessThan value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .lessThan, boxed(value)))
  }

  /// Creates a new filter requiring the specified field to be less than or equal to `value`.
  @objc(filterWhereField:isLessThanOrEqualTo:)
  public class func whereField(_ field: String, isLessThanOrEqualTo value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .lessThanOrEqual, boxed(value)))
  }

  /// Creates a new filter requiring the specified field to be greater than `value`.
  @objc(filterWhereField:isGreaterThan:)
  public class func whereField(_ field: String, isGreaterThan value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .greaterThan, boxed(value)))
  }

  /// Creates a new filter requiring the specified field to be greater than or equal to `value`.
  @objc(filterWhereField:isGreaterThanOrEqualTo:)
  public class func whereField(_ field: String, isGreaterOrEqualTo value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .greaterThanOrEqual, boxed(value)))
  }

  /// Creates a new filter requiring the specified field to be greater than or equal to `value`.
  public class func whereField(_ field: String, isGreaterThanOrEqualTo value: Any) -> Filter {
    whereField(field, isGreaterOrEqualTo: value)
  }

  /// Creates a new filter requiring the specified array field to contain `value`.
  @objc(filterWhereField:arrayContains:)
  public class func whereField(_ field: String, arrayContains value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .arrayContains, boxed(value)))
  }

  /// Creates a new filter requiring the specified array field to contain any element of `values`.
  @objc(filterWhereField:arrayContainsAny:)
  public class func whereField(_ field: String, arrayContainsAny values: [Any]) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .arrayContainsAny, boxed(values)))
  }

  /// Creates a new filter requiring the specified field to match any element of `values`.
  @objc(filterWhereField:in:)
  public class func whereField(_ field: String, in values: [Any]) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .in, boxed(values)))
  }

  /// Creates a new filter requiring the specified field to not match any element of `values`.
  @objc(filterWhereField:notIn:)
  public class func whereField(_ field: String, notIn values: [Any]) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .notIn, boxed(values)))
  }

  // MARK: FieldPath Overloads

  /// Creates a new filter requiring the specified field path to be equal to `value`.
  @objc(filterWhereFieldPath:isEqualTo:)
  public class func whereField(_ path: FieldPath, isEqualTo value: Any) -> Filter {
    Filter(.field(path.corePath, .equal, boxed(value)))
  }

  /// Creates a new filter requiring the specified field path to not be equal to `value`.
  @objc(filterWhereFieldPath:isNotEqualTo:)
  public class func whereField(_ path: FieldPath, isNotEqualTo value: Any) -> Filter {
    Filter(.field(path.corePath, .notEqual, boxed(value)))
  }

  /// Creates a new filter requiring the specified field path to be less than `value`.
  @objc(filterWhereFieldPath:isLessThan:)
  public class func whereField(_ path: FieldPath, isLessThan value: Any) -> Filter {
    Filter(.field(path.corePath, .lessThan, boxed(value)))
  }

  /// Creates a new filter requiring the specified field path to be less than or equal to `value`.
  @objc(filterWhereFieldPath:isLessThanOrEqualTo:)
  public class func whereField(_ path: FieldPath, isLessThanOrEqualTo value: Any) -> Filter {
    Filter(.field(path.corePath, .lessThanOrEqual, boxed(value)))
  }

  /// Creates a new filter requiring the specified field path to be greater than `value`.
  @objc(filterWhereFieldPath:isGreaterThan:)
  public class func whereField(_ path: FieldPath, isGreaterThan value: Any) -> Filter {
    Filter(.field(path.corePath, .greaterThan, boxed(value)))
  }

  /// Creates a new filter requiring the specified field path to be greater than or equal to
  /// `value`.
  @objc(filterWhereFieldPath:isGreaterThanOrEqualTo:)
  public class func whereField(_ path: FieldPath, isGreaterOrEqualTo value: Any) -> Filter {
    Filter(.field(path.corePath, .greaterThanOrEqual, boxed(value)))
  }

  /// Creates a new filter requiring the specified field path to be greater than or equal to
  /// `value`.
  public class func whereField(_ path: FieldPath, isGreaterThanOrEqualTo value: Any) -> Filter {
    whereField(path, isGreaterOrEqualTo: value)
  }

  /// Creates a new filter requiring the specified array field path to contain `value`.
  @objc(filterWhereFieldPath:arrayContains:)
  public class func whereField(_ path: FieldPath, arrayContains value: Any) -> Filter {
    Filter(.field(path.corePath, .arrayContains, boxed(value)))
  }

  /// Creates a new filter requiring the specified array field path to contain any element of
  /// `values`.
  @objc(filterWhereFieldPath:arrayContainsAny:)
  public class func whereField(_ path: FieldPath, arrayContainsAny values: [Any]) -> Filter {
    Filter(.field(path.corePath, .arrayContainsAny, boxed(values)))
  }

  /// Creates a new filter requiring the specified field path to match any element of `values`.
  @objc(filterWhereFieldPath:in:)
  public class func whereField(_ path: FieldPath, in values: [Any]) -> Filter {
    Filter(.field(path.corePath, .in, boxed(values)))
  }

  /// Creates a new filter requiring the specified field path to not match any element of `values`.
  @objc(filterWhereFieldPath:notIn:)
  public class func whereField(_ path: FieldPath, notIn values: [Any]) -> Filter {
    Filter(.field(path.corePath, .notIn, boxed(values)))
  }

  // MARK: Composite Filters

  /// Creates a new composite filter that is a logical conjunction (`AND`) of all given filters.
  @objc(andFilterWithFilters:)
  public class func andFilter(_ filters: [Filter]) -> Filter {
    Filter(.and(filters))
  }

  /// Creates a new composite filter that is a logical disjunction (`OR`) of all given filters.
  @objc(orFilterWithFilters:)
  public class func orFilter(_ filters: [Filter]) -> Filter {
    Filter(.or(filters))
  }

  // MARK: Equality & Hashing

  /// Returns whether `object` is a `Filter` with equal operator, field path, and filter values.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? Filter else { return false }
    if self === other { return true }
    switch (storage, other.storage) {
    case let (.and(lhs), .and(rhs)):
      return lhs == rhs
    case let (.or(lhs), .or(rhs)):
      return lhs == rhs
    case let (.field(fpL, opL, valL), .field(fpR, opR, valR)):
      return fpL == fpR && opL == opR
        && FirestoreValueEquality.valuesEqual(valL.value, valR.value)
    default:
      return false
    }
  }

  /// Hash value consistent with value-based `isEqual(_:)`.
  override public var hash: Int {
    var hasher = Hasher()
    switch storage {
    case let .and(filters):
      hasher.combine(0)
      for f in filters {
        hasher.combine(f.hash)
      }
    case let .or(filters):
      hasher.combine(1)
      for f in filters {
        hasher.combine(f.hash)
      }
    case let .field(fp, op, boxed):
      hasher.combine(2)
      hasher.combine(fp)
      hasher.combine(op.rawValue)
      FirestoreValueEquality.hashValue(boxed.value, into: &hasher)
    }
    return hasher.finalize()
  }

  // MARK: Core Conversion

  /// Converts this public `Filter` into a core `FirestoreCore.Filter`, stripping empty composite
  /// filters recursively and returning `nil` when the entire filter is empty.
  func toOptionalCoreFilter(databaseID: DatabaseID,
                            collectionPath: ResourcePath,
                            isCollectionGroup: Bool) throws -> FirestoreCore.Filter? {
    switch storage {
    case let .and(sub):
      let mapped = try sub.compactMap {
        try $0.toOptionalCoreFilter(
          databaseID: databaseID,
          collectionPath: collectionPath,
          isCollectionGroup: isCollectionGroup
        )
      }
      if mapped.isEmpty { return nil }
      return mapped.count == 1 ? mapped[0] : .and(mapped)
    case let .or(sub):
      let mapped = try sub.compactMap {
        try $0.toOptionalCoreFilter(
          databaseID: databaseID,
          collectionPath: collectionPath,
          isCollectionGroup: isCollectionGroup
        )
      }
      if mapped.isEmpty { return nil }
      return mapped.count == 1 ? mapped[0] : .or(mapped)
    case let .field(fp, op, boxed):
      let coreVal: FirestoreValue
      if fp.isKeyFieldPath {
        coreVal = try UserDataConverter.parseDocumentKeyFilterValue(
          boxed.value,
          op: op,
          databaseID: databaseID,
          collectionPath: collectionPath,
          isCollectionGroup: isCollectionGroup
        )
      } else if op == .in || op == .notIn || op == .arrayContainsAny {
        let opLabel: String
        switch op {
        case .in: opLabel = "in"
        case .notIn: opLabel = "notIn"
        case .arrayContainsAny: opLabel = "arrayContainsAny"
        default: opLabel = op.rawValue
        }
        guard let arr = boxed.value as? [Any], !arr.isEmpty else {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Invalid Query. A non-empty array is required for '\(opLabel)' filters."
          )
        }
        let allowArrays = (op == .in || op == .notIn)
        let elems = try arr.map {
          try UserDataConverter.parseQueryValue(
            $0,
            databaseID: databaseID,
            allowArrays: allowArrays
          )
        }
        coreVal = .array(elems)
      } else {
        coreVal = try UserDataConverter.parseQueryValue(boxed.value, databaseID: databaseID)
      }
      return .field(fp, op, coreVal)
    }
  }
}

/// Shared value equality and hashing helpers for `FieldValue` and `Filter` that distinguish
/// booleans from numeric `NSNumber`s, treat floating-point `NaN` values as equal, and recurse
/// through nested arrays and dictionaries.
enum FirestoreValueEquality {
  static func isBoolValue(_ value: Any) -> Bool? {
    if type(of: value) == Bool.self, let b = value as? Bool {
      return b
    }
    if let num = value as? NSNumber {
      if CFGetTypeID(num) == CFBooleanGetTypeID() {
        return num.boolValue
      }
      if num.objCType.pointee == CChar(UInt8(ascii: "B")) {
        return num.boolValue
      }
    }
    return nil
  }

  static func isFloatingPointNaN(_ value: Any) -> Bool {
    if let d = value as? Double, d.isNaN {
      return true
    }
    if let f = value as? Float, f.isNaN {
      return true
    }
    if let num = value as? NSNumber {
      let t = num.objCType.pointee
      if t == CChar(UInt8(ascii: "d")) || t == CChar(UInt8(ascii: "f")),
         num.doubleValue.isNaN {
        return true
      }
    }
    return false
  }

  static func valuesEqual(_ lhs: Any, _ rhs: Any) -> Bool {
    if lhs is NSNull && rhs is NSNull { return true }
    if lhs is NSNull || rhs is NSNull { return false }
    if let lb = isBoolValue(lhs) {
      return isBoolValue(rhs) == lb
    }
    if isBoolValue(rhs) != nil { return false }
    if isFloatingPointNaN(lhs) || isFloatingPointNaN(rhs) {
      return isFloatingPointNaN(lhs) && isFloatingPointNaN(rhs)
    }
    if let lts = lhs as? Timestamp, let rts = rhs as? Timestamp {
      return lts == rts
    }
    if let lArr = lhs as? [Any], let rArr = rhs as? [Any] {
      guard lArr.count == rArr.count else { return false }
      for i in 0 ..< lArr.count where !valuesEqual(lArr[i], rArr[i]) {
        return false
      }
      return true
    }
    if let lDict = lhs as? NSDictionary, let rDict = rhs as? NSDictionary {
      guard lDict.count == rDict.count else { return false }
      for (k, lv) in lDict {
        guard let rv = rDict.object(forKey: k), valuesEqual(lv, rv) else { return false }
      }
      return true
    }
    if let lDict = lhs as? [AnyHashable: Any], let rDict = rhs as? [AnyHashable: Any] {
      guard lDict.count == rDict.count else { return false }
      for (k, lv) in lDict {
        guard let rv = rDict[k], valuesEqual(lv, rv) else { return false }
      }
      return true
    }
    if let lObj = lhs as? NSObject, let rObj = rhs as? NSObject {
      return lObj.isEqual(rObj)
    }
    return (lhs as AnyObject).isEqual(rhs as AnyObject)
  }

  static func hashValue(_ value: Any, into hasher: inout Hasher) {
    if value is NSNull {
      hasher.combine(0)
      return
    }
    if let b = isBoolValue(value) {
      hasher.combine(1)
      hasher.combine(b)
      return
    }
    if isFloatingPointNaN(value) {
      hasher.combine(7)
      hasher.combine(Double.nan.bitPattern)
      return
    }
    if let ts = value as? Timestamp {
      hasher.combine(5)
      hasher.combine(ts.seconds)
      hasher.combine(ts.nanoseconds)
      return
    }
    if let arr = value as? [Any] {
      hasher.combine(2)
      hasher.combine(arr.count)
      for elem in arr {
        hashValue(elem, into: &hasher)
      }
      return
    }
    if let dict = value as? NSDictionary {
      hasher.combine(6)
      hasher.combine(dict.count)
      return
    }
    if let dict = value as? [AnyHashable: Any] {
      hasher.combine(6)
      hasher.combine(dict.count)
      return
    }
    if let obj = value as? NSObject {
      hasher.combine(3)
      hasher.combine(obj.hash)
      return
    }
    hasher.combine(4)
  }
}
