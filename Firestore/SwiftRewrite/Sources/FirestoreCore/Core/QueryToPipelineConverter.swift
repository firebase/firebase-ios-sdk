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

import Foundation

/// Converts a classic `FirestoreCore.Query` into an ordered list of Enterprise
/// `PipelineStage` values matching shipping Firestore `ToPipelineStages` semantics.
public enum QueryToPipelineConverter {
  /// Converts `query` into its equivalent Enterprise Pipeline stages.
  ///
  /// - Throws: `EngineError.invalidArgument` if the query is invalid for Pipeline conversion
  ///   (for example, `limit(toLast:)` without an explicit `orderBy`, empty composite filters,
  ///   non-array `in`/`not-in`/`array-contains-any` operands, or cursors wider than orderings).
  public static func convert(_ query: Query, databaseID: DatabaseID? = nil) throws
    -> [PipelineStage] {
    var stages: [PipelineStage] = []

    // 1. Source stage
    if let collectionGroup = query.collectionGroup {
      stages.append(
        PipelineStage(
          name: "collection_group",
          args: [.referencePath(""), .value(.string(collectionGroup))]
        )
      )
    } else if query.isDocumentQuery {
      stages.append(
        PipelineStage(
          name: "documents",
          args: [.referencePath(ensureLeadingSlash(query.path.canonicalString))]
        )
      )
    } else {
      stages.append(
        PipelineStage(
          name: "collection",
          args: [.referencePath(ensureLeadingSlash(query.path.canonicalString))]
        )
      )
    }

    // 2. Filter stages
    for filter in query.filters {
      let expr = try toPipelineBooleanExpr(filter, databaseID: databaseID)
      stages.append(PipelineStage(name: "where", args: [expr]))
    }

    // 3. Explicit orderBy existence checks (never deduplicated against filters, because
    // `notEqual` / `notIn` filters intentionally omit `exists`).
    if !query.orderBy.isEmpty {
      let existsExprs = query.orderBy.map { orderBy in
        PipelineValue.function(
          name: "exists",
          args: [.fieldReference(orderBy.field.serverFormatString)]
        )
      }
      let combinedExists: PipelineValue = existsExprs.count == 1
        ? existsExprs[0]
        : .function(name: "and", args: existsExprs)
      stages.append(PipelineStage(name: "where", args: [combinedExists]))
    }

    // 4. Normalized orderings
    let normalizedOrderBys = query.normalizedOrderBys()

    // 5. Cursor where stages (`startAt`, `endAt`)
    if let startAt = query.startAt, !startAt.position.isEmpty {
      let startExpr = try whereConditionsFromCursor(
        bound: startAt,
        orderings: normalizedOrderBys,
        isEnd: false,
        databaseID: databaseID
      )
      stages.append(PipelineStage(name: "where", args: [startExpr]))
    }

    if let endAt = query.endAt, !endAt.position.isEmpty {
      let endExpr = try whereConditionsFromCursor(
        bound: endAt,
        orderings: normalizedOrderBys,
        isEnd: true,
        databaseID: databaseID
      )
      stages.append(PipelineStage(name: "where", args: [endExpr]))
    }

    // 6. Sort & limit stages
    let sortArgs = normalizedOrderBys.map(encodeOrdering)
    if let limit = query.limit {
      switch query.limitType {
      case .first:
        stages.append(PipelineStage(name: "sort", args: sortArgs))
        stages.append(PipelineStage(name: "limit", args: [.value(.integer(Int64(limit)))]))
      case .last:
        guard !query.orderBy.isEmpty else {
          throw EngineError.invalidArgument(
            "limit(toLast:) queries require specifying at least one OrderBy() clause."
          )
        }
        let reversedSortArgs = normalizedOrderBys.map { orderBy in
          encodeOrdering(
            OrderBy(
              field: orderBy.field,
              direction: orderBy.direction == .ascending ? .descending : .ascending
            )
          )
        }
        stages.append(PipelineStage(name: "sort", args: reversedSortArgs))
        stages.append(PipelineStage(name: "limit", args: [.value(.integer(Int64(limit)))]))
        stages.append(PipelineStage(name: "sort", args: sortArgs))
      }
    } else {
      stages.append(PipelineStage(name: "sort", args: sortArgs))
    }

    return stages
  }

  private static func ensureLeadingSlash(_ path: String) -> String {
    if path.hasPrefix("/") {
      return path
    }
    return "/\(path)"
  }

  private static func normalizeBoundOrFilterValue(_ value: FirestoreValue,
                                                  for field: FieldPath,
                                                  databaseID: DatabaseID?) -> FirestoreValue {
    guard field.isKeyFieldPath, let databaseID else {
      return value
    }
    if case let .string(rawPath) = value {
      let rp = ResourcePath(canonical: rawPath)
      if DocumentKey.isDocumentKey(rp) {
        return .reference(
          DocumentReferenceValue(databaseID: databaseID, key: DocumentKey(path: rp))
        )
      }
    }
    return value
  }

  private static func toPipelineBooleanExpr(_ filter: Filter,
                                            databaseID: DatabaseID?) throws -> PipelineValue {
    switch filter {
    case let .field(fieldPath, op, rawValue):
      let fieldExpr = PipelineValue.fieldReference(fieldPath.serverFormatString)
      let value = normalizeBoundOrFilterValue(rawValue, for: fieldPath, databaseID: databaseID)
      let constExpr = PipelineValue.value(value)

      let funcName: String
      switch op {
      case .lessThan:
        funcName = "less_than"
      case .lessThanOrEqual:
        funcName = "less_than_or_equal"
      case .greaterThan:
        funcName = "greater_than"
      case .greaterThanOrEqual:
        funcName = "greater_than_or_equal"
      case .equal:
        funcName = "equal"
      case .notEqual:
        funcName = "not_equal"
      case .arrayContains:
        funcName = "array_contains"
      case .in:
        guard case .array = value else {
          throw EngineError.invalidArgument("Value for IN filter must be an array.")
        }
        funcName = "equal_any"
      case .notIn:
        guard case .array = value else {
          throw EngineError.invalidArgument("Value for NOT_IN filter must be an array.")
        }
        funcName = "not_equal_any"
      case .arrayContainsAny:
        guard case .array = value else {
          throw EngineError.invalidArgument("Value for ARRAY_CONTAINS_ANY filter must be an array.")
        }
        funcName = "array_contains_any"
      }

      let comparisonExpr = PipelineValue.function(name: funcName, args: [fieldExpr, constExpr])
      if op == .notEqual || op == .notIn {
        return comparisonExpr
      }
      let existsExpr = PipelineValue.function(name: "exists", args: [fieldExpr])
      return .function(name: "and", args: [existsExpr, comparisonExpr])

    case let .and(subFilters):
      guard !subFilters.isEmpty else {
        throw EngineError.invalidArgument("Composite filter must have sub-filters.")
      }
      let subExprs = try subFilters.map { try toPipelineBooleanExpr($0, databaseID: databaseID) }
      if subExprs.count == 1 {
        return subExprs[0]
      }
      return .function(name: "and", args: subExprs)

    case let .or(subFilters):
      guard !subFilters.isEmpty else {
        throw EngineError.invalidArgument("Composite filter must have sub-filters.")
      }
      let subExprs = try subFilters.map { try toPipelineBooleanExpr($0, databaseID: databaseID) }
      if subExprs.count == 1 {
        return subExprs[0]
      }
      return .function(name: "or", args: subExprs)
    }
  }

  private static func whereConditionsFromCursor(bound: Bound,
                                                orderings: [OrderBy],
                                                isEnd: Bool,
                                                databaseID: DatabaseID?) throws -> PipelineValue {
    let cursors = bound.position
    guard cursors.count <= orderings.count else {
      throw EngineError.invalidArgument(
        "Bound has more components (\(cursors.count)) than the provided orderings (\(orderings.count))."
      )
    }

    var orConditions: [PipelineValue] = []
    orConditions.reserveCapacity(cursors.count)

    for subEnd in 1 ... cursors.count {
      var andConditions: [PipelineValue] = []
      andConditions.reserveCapacity(subEnd)

      for index in 0 ..< subEnd {
        let ordering = orderings[index]
        let fieldExpr = PipelineValue.fieldReference(ordering.field.serverFormatString)
        let cursorVal = normalizeBoundOrFilterValue(
          cursors[index],
          for: ordering.field,
          databaseID: databaseID
        )
        let cursorExpr = PipelineValue.value(cursorVal)

        if index < subEnd - 1 {
          andConditions.append(.function(name: "equal", args: [fieldExpr, cursorExpr]))
        } else {
          // 4-way cursor inequality truth table across (startAt/endAt) x (ascending/descending):
          //   startAt + asc  -> > / >=
          //   startAt + desc -> < / <=
          //   endAt   + asc  -> < / <=
          //   endAt   + desc -> > / >=
          let useLessThan = isEnd != (ordering.direction == .descending)
          let isInclusiveLeaf = bound.inclusive && subEnd == cursors.count
          let funcName: String
          if useLessThan {
            funcName = isInclusiveLeaf ? "less_than_or_equal" : "less_than"
          } else {
            funcName = isInclusiveLeaf ? "greater_than_or_equal" : "greater_than"
          }
          andConditions.append(.function(name: funcName, args: [fieldExpr, cursorExpr]))
        }
      }

      if andConditions.count == 1 {
        orConditions.append(andConditions[0])
      } else {
        orConditions.append(.function(name: "and", args: andConditions))
      }
    }

    if orConditions.count == 1 {
      return orConditions[0]
    }
    return .function(name: "or", args: orConditions)
  }

  private static func encodeOrdering(_ orderBy: OrderBy) -> PipelineValue {
    let dirString = orderBy.direction == .ascending ? "ascending" : "descending"
    return .map([
      RawUTF8Key("direction"): .value(.string(dirString)),
      RawUTF8Key("expression"): .fieldReference(orderBy.field.serverFormatString),
    ])
  }
}
