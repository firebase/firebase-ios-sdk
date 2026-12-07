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

// Cross-SDK provenance:
//   C++:     Firestore/core/src/core/filter.{h,cc}, field_filter.{h,cc}, composite_filter.{h,cc}
//   Android: firebase-firestore/.../core/Filter.java, FieldFilter.java, CompositeFilter.java
//   Web:     packages/firestore/src/core/filter.ts
// Swift divergence: algebraic `indirect enum Filter` rather than polymorphic filter subclasses.

import Foundation

public enum FilterOperator: String, Sendable, Equatable {
  case lessThan = "<"
  case lessThanOrEqual = "<="
  case equal = "=="
  case notEqual = "!="
  case greaterThan = ">"
  case greaterThanOrEqual = ">="
  case arrayContains = "array-contains"
  case `in`
  case arrayContainsAny = "array-contains-any"
  case notIn = "not-in"

  public var canonicalName: String {
    switch self {
    case .arrayContains: return "array_contains"
    default: return rawValue
    }
  }

  public var isInequality: Bool {
    switch self {
    case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual, .notEqual, .notIn:
      return true
    case .equal, .arrayContains, .in, .arrayContainsAny:
      return false
    }
  }
}

public indirect enum Filter: Sendable, Equatable {
  case field(FieldPath, FilterOperator, FirestoreValue)
  case and([Filter])
  case or([Filter])

  public func flattenedFieldFilters() -> [(FieldPath, FilterOperator, FirestoreValue)] {
    switch self {
    case let .field(fp, op, val):
      return [(fp, op, val)]
    case let .and(sub), let .or(sub):
      return sub.flatMap { $0.flattenedFieldFilters() }
    }
  }

  /// Returns `true` when this filter is an `AND` composite whose direct children are all field
  /// filters (rejecting nested `.and` or `.or` composites), matching
  /// `CompositeFilter::IsFlatConjunction` (`composite_filter.cc:97-115`).
  public var isFlatConjunction: Bool {
    guard case let .and(sub) = self else { return false }
    return sub.allSatisfy {
      if case .field = $0 { return true }
      return false
    }
  }

  public var canonicalID: String {
    switch self {
    case let .field(fp, op, val):
      return "\(fp.serverFormatString)\(op.canonicalName)\(val.canonicalDescription)"
    case let .and(sub):
      if isFlatConjunction {
        return sub.map(\.canonicalID).joined()
      }
      return "and(\(sub.map(\.canonicalID).joined(separator: ",")))"
    case let .or(sub):
      return "or(\(sub.map(\.canonicalID).joined(separator: ",")))"
    }
  }

  public func matches(_ doc: MutableDocument) -> Bool {
    switch self {
    case let .and(sub):
      return sub.allSatisfy { $0.matches(doc) }
    case let .or(sub):
      return sub.contains { $0.matches(doc) }
    case let .field(fieldPath, op, rhs):
      return Self.matchesFieldFilter(doc: doc, fieldPath: fieldPath, op: op, rhs: rhs)
    }
  }

  private static func matchesFieldFilter(doc: MutableDocument,
                                         fieldPath: FieldPath,
                                         op: FilterOperator,
                                         rhs: FirestoreValue) -> Bool {
    let fieldValue: FirestoreValue
    if fieldPath.isKeyFieldPath {
      return matchesKeyFilter(key: doc.key, op: op, rhs: rhs)
    } else {
      guard let v = doc.data.value(for: fieldPath) else {
        return false
      }
      fieldValue = v
    }

    return matchesFieldValue(fieldValue, op: op, rhs: rhs)
  }

  static func matchesFieldValue(_ fieldValue: FirestoreValue,
                                op: FilterOperator,
                                rhs: FirestoreValue) -> Bool {
    switch op {
    case .equal:
      return FirestoreValue.compare(fieldValue, rhs) == .same
    case .notEqual:
      // In Firestore, `!=` never matches `null` against any value (matching C++
      // `FieldFilter::Matches`).
      if case .null = fieldValue {
        return false
      }
      return FirestoreValue.compare(fieldValue, rhs) != .same
    case .lessThan:
      return sameTypeOrderCompare(fieldValue, rhs) == .ascending
    case .lessThanOrEqual:
      let c = sameTypeOrderCompare(fieldValue, rhs)
      return c == .ascending || c == .same
    case .greaterThan:
      return sameTypeOrderCompare(fieldValue, rhs) == .descending
    case .greaterThanOrEqual:
      let c = sameTypeOrderCompare(fieldValue, rhs)
      return c == .descending || c == .same
    case .arrayContains:
      guard case let .array(arr) = fieldValue else { return false }
      return arr.contains { FirestoreValue.compare($0, rhs) == .same }
    case .in:
      guard case let .array(arr) = rhs else { return false }
      return arr.contains { FirestoreValue.compare(fieldValue, $0) == .same }
    case .notIn:
      guard case let .array(arr) = rhs else { return false }
      // Mirrors `not_in_filter.cc:61-63`: `not-in` with `null` in the array never matches any
      // document.
      if arr.contains(where: { if case .null = $0 { return true }; return false }) { return false }
      if case .null = fieldValue { return false }
      return !arr.contains { FirestoreValue.compare(fieldValue, $0) == .same }
    case .arrayContainsAny:
      guard case let .array(arr) = fieldValue, case let .array(targets) = rhs else { return false }
      return arr.contains { elem in targets.contains { FirestoreValue.compare(elem, $0) == .same } }
    }
  }

  private static func sameTypeOrderCompare(_ lhs: FirestoreValue,
                                           _ rhs: FirestoreValue) -> FirestoreCompare.Result? {
    guard lhs.typeOrder == rhs.typeOrder else { return nil }
    return FirestoreValue.compare(lhs, rhs)
  }

  private static func matchesKeyFilter(key: DocumentKey,
                                       op: FilterOperator,
                                       rhs: FirestoreValue) -> Bool {
    switch op {
    case .in:
      guard case let .array(arr) = rhs else { return false }
      return arr.contains { elem in
        if case let .reference(ref) = elem { return ref.key == key }
        return false
      }
    case .notIn:
      guard case let .array(arr) = rhs else { return false }
      return !arr.contains { elem in
        if case let .reference(ref) = elem { return ref.key == key }
        return false
      }
    default:
      guard case let .reference(ref) = rhs else { return false }
      let cmp = ResourcePath.compare(key.path, ref.key.path)
      switch op {
      case .equal: return cmp == .same
      case .notEqual: return cmp != .same
      case .lessThan: return cmp == .ascending
      case .lessThanOrEqual: return cmp == .ascending || cmp == .same
      case .greaterThan: return cmp == .descending
      case .greaterThanOrEqual: return cmp == .descending || cmp == .same
      default: return false
      }
    }
  }
}
