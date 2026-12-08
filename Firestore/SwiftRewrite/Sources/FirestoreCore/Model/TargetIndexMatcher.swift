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
//   C++:     Firestore/core/src/core/target_index_matcher.{h,cc}
//   Android: firebase-firestore/.../model/TargetIndexMatcher.java
//   Web:     packages/firestore/src/model/target_index_matcher.ts

import Foundation

/// Checks whether a `FieldIndex` satisfies a `Target` (mirrors `model/TargetIndexMatcher.java`
/// and `core/target_index_matcher.cc`).
enum TargetIndexMatcher {
  private static func containsOr(_ filter: Filter) -> Bool {
    switch filter {
    case .field:
      return false
    case .or:
      return true
    case let .and(sub):
      return sub.contains(where: containsOr)
    }
  }

  static func matches(target: Target, index: FieldIndex) -> Bool {
    indexType(target: target, index: index) != .none
  }

  private struct ExtractedTargetFilters {
    let eqFields: Set<FieldPath>
    let ineqField: FieldPath?
    let arrayContainsField: FieldPath?
  }

  private static func extractTargetFilters(from target: Target) -> ExtractedTargetFilters? {
    let flat = target.filters.flatMap { $0.flattenedFieldFilters() }
    var eqFields: Set<FieldPath> = []
    var ineqField: FieldPath?
    var arrayContainsField: FieldPath?
    for (fp, op, _) in flat {
      switch op {
      case .equal:
        eqFields.insert(fp)
      case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
        if ineqField == nil { ineqField = fp } else if ineqField != fp { return nil }
      case .arrayContains:
        if arrayContainsField == nil { arrayContainsField = fp }
        else if arrayContainsField != fp { return nil }
      case .arrayContainsAny, .in, .notIn, .notEqual:
        return nil
      }
    }
    return ExtractedTargetFilters(
      eqFields: eqFields,
      ineqField: ineqField,
      arrayContainsField: arrayContainsField
    )
  }

  private static func classifyCoverage(target: Target,
                                       filters: ExtractedTargetFilters,
                                       containsSegment: FieldIndexSegment?,
                                       matchedEqFields: Set<FieldPath>,
                                       matchedIneq: Bool,
                                       nextOrderIdx: Int) -> IndexType {
    let arrayCovered = filters.arrayContainsField == nil
      || containsSegment?.fieldPath == filters.arrayContainsField
    let eqCovered = filters.eqFields.allSatisfy { matchedEqFields.contains($0) }
    let ineqCovered = filters.ineqField == nil
      || matchedIneq
      || filters.ineqField.map { matchedEqFields.contains($0) } == true
    var orderCovered = true
    if nextOrderIdx < target.orderBy.count {
      for idx in nextOrderIdx ..< target.orderBy.count {
        let field = target.orderBy[idx].field
        if !field.isKeyFieldPath && !matchedEqFields.contains(field) {
          orderCovered = false
          break
        }
      }
    }
    return (arrayCovered && eqCovered && ineqCovered && orderCovered) ? .full : .partial
  }

  static func indexType(target: Target, index: FieldIndex) -> IndexType {
    let targetGroup = target.collectionGroup ?? target.path.lastSegment ?? ""
    guard FirestoreCompare.utf8Equal(targetGroup, index.collectionGroup) else { return .none }
    // Reject any query containing an OR node anywhere in its filter tree until DNF sub-target
    // index unioning is supported.
    if target.filters.contains(where: containsOr) {
      return .none
    }
    guard let filters = extractTargetFilters(from: target) else { return .none }

    let containsSegments = index.segments.filter { $0.kind == .contains }
    if containsSegments.count > 1 { return .none }
    if let containsSeg = containsSegments.first {
      guard filters.arrayContainsField == containsSeg.fieldPath else { return .none }
    }

    let nonContainsSegments = index.segments.filter { $0.kind != .contains }
    if nonContainsSegments.isEmpty {
      guard !containsSegments.isEmpty else { return .none }
      return classifyCoverage(
        target: target,
        filters: filters,
        containsSegment: containsSegments.first,
        matchedEqFields: [],
        matchedIneq: false,
        nextOrderIdx: 0
      )
    }

    // Reject malformed indexes that repeat the same field path across directional segments.
    var seenSegFields: Set<FieldPath> = []
    for seg in nonContainsSegments {
      guard seenSegFields.insert(seg.fieldPath).inserted else { return .none }
    }

    var matchedEqFields: Set<FieldPath> = []
    var segIdx = 0
    while segIdx < nonContainsSegments.count {
      let field = nonContainsSegments[segIdx].fieldPath
      if filters.eqFields.contains(field) && !matchedEqFields.contains(field) {
        matchedEqFields.insert(field)
        segIdx += 1
      } else {
        break
      }
    }
    // Partial equality prefix indexes are valid once all directional segments match distinct
    // equality filters, matching `TargetIndexMatcher::ServedByIndex`
    // (`target_index_matcher.cc:88`).
    if segIdx == nonContainsSegments.count {
      return classifyCoverage(
        target: target,
        filters: filters,
        containsSegment: containsSegments.first,
        matchedEqFields: matchedEqFields,
        matchedIneq: false,
        nextOrderIdx: 0
      )
    }

    var orderIdx = 0
    while orderIdx < target.orderBy.count,
          matchedEqFields.contains(target.orderBy[orderIdx].field) {
      orderIdx += 1
    }

    var matchedIneq = false
    if let ineqField = filters.ineqField, !matchedEqFields.contains(ineqField) {
      let seg = nonContainsSegments[segIdx]
      guard seg.fieldPath == ineqField,
            orderIdx < target.orderBy.count,
            target.orderBy[orderIdx].field == ineqField
      else {
        return .none
      }
      let expectedKind: FieldIndexSegment.Kind =
        (target.orderBy[orderIdx].direction == .descending) ? .descending : .ascending
      guard seg.kind == expectedKind else { return .none }
      matchedIneq = true
      orderIdx += 1
      segIdx += 1
    }

    while segIdx < nonContainsSegments.count {
      while orderIdx < target.orderBy.count,
            matchedEqFields.contains(target.orderBy[orderIdx].field) {
        orderIdx += 1
      }
      guard orderIdx < target.orderBy.count else { return .none }
      let ob = target.orderBy[orderIdx]
      if ob.field.isKeyFieldPath { return .none }
      let seg = nonContainsSegments[segIdx]
      guard seg.fieldPath == ob.field else { return .none }
      let expectedKind: FieldIndexSegment.Kind =
        (ob.direction == .descending) ? .descending : .ascending
      guard seg.kind == expectedKind else { return .none }
      segIdx += 1
      orderIdx += 1
    }
    return classifyCoverage(
      target: target,
      filters: filters,
      containsSegment: containsSegments.first,
      matchedEqFields: matchedEqFields,
      matchedIneq: matchedIneq,
      nextOrderIdx: orderIdx
    )
  }

  /// Builds a full composite `FieldIndex` definition for `target` when index auto-creation
  /// decides a full collection scan is expensive (mirrors `TargetIndexMatcher::BuildTargetIndex`).
  static func buildTargetIndex(for target: Target) -> FieldIndex? {
    let targetGroup = target.collectionGroup ?? target.path.lastSegment ?? ""
    guard !targetGroup.isEmpty else { return nil }
    if target.filters.contains(where: containsOr) {
      return nil
    }

    let flat = target.filters.flatMap { $0.flattenedFieldFilters() }
    var uniqueFields: Set<FieldPath> = []
    var ineqField: FieldPath?
    var hasArrayContains = false
    var segments: [FieldIndexSegment] = []

    for (fp, op, _) in flat {
      switch op {
      case .equal:
        if !fp.isKeyFieldPath, uniqueFields.insert(fp).inserted {
          segments.append(FieldIndexSegment(fieldPath: fp, kind: .ascending))
        }
      case .arrayContains:
        guard !hasArrayContains else { return nil }
        if !fp.isKeyFieldPath {
          hasArrayContains = true
          segments.append(FieldIndexSegment(fieldPath: fp, kind: .contains))
        }
      case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
        if ineqField == nil { ineqField = fp } else if ineqField != fp { return nil }
      case .arrayContainsAny, .in, .notIn, .notEqual:
        return nil
      }
    }

    for ob in target.orderBy {
      if ob.field.isKeyFieldPath { continue }
      if uniqueFields.insert(ob.field).inserted {
        let kind: FieldIndexSegment.Kind = (ob.direction == .descending) ? .descending : .ascending
        segments.append(FieldIndexSegment(fieldPath: ob.field, kind: kind))
      }
    }

    guard !segments.isEmpty else { return nil }
    return FieldIndex(collectionGroup: targetGroup, segments: segments)
  }
}
