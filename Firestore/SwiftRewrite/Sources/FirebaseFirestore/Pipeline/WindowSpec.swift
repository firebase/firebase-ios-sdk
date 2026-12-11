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

/// Represents a boundary in a window frame specification: an integer or
/// floating-point offset, an `Expression`, `.unbounded`, or `.current`.
///
/// Integer and floating-point literals can be used directly wherever a `WindowBound` is expected,
/// e.g. `.documents(preceding: 2, following: .current)` or
/// `.range(preceding: 1.5, following: 1.5)`. To pass a variable, use `WindowBound(_:)`.
public struct WindowBound: ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, Sendable {
  /// The underlying value of a window frame boundary.
  public enum Value: Sendable {
    /// An unbounded frame boundary extending to the start or end of the partition.
    case unbounded
    /// The current document boundary. See `WindowBound.current`.
    case current
    /// An integer offset.
    case integer(Int)
    /// A floating-point offset. Only valid for `range` frames; must be a whole number when a
    /// `unit` is specified.
    case double(Double)
    /// An offset computed from an expression.
    case expression(Expression)
  }

  public let rawValue: Value

  /// An unbounded frame boundary extending to the start or end of the partition.
  public static let unbounded = WindowBound(.unbounded)

  /// The current document boundary.
  public static let current = WindowBound(.current)

  public init(_ value: Value) {
    rawValue = value
  }

  /// Creates a boundary from an expression that evaluates to an offset.
  public init(_ expression: Expression) {
    rawValue = .expression(expression)
  }

  /// Creates an integer offset boundary.
  public init(_ int: Int) {
    rawValue = .integer(int)
  }

  /// Creates a floating-point offset boundary. Only valid for `range` frames; must be a whole
  /// number when a `unit` is specified.
  public init(_ double: Double) {
    rawValue = .double(double)
  }

  public init(integerLiteral value: Int) {
    rawValue = .integer(value)
  }

  public init(floatLiteral value: Double) {
    rawValue = .double(value)
  }

  var deferredError: PipelineDeferredError? {
    if case let .expression(expr) = rawValue {
      return PipelineHelper.deferredError(for: expr)
    }
    return nil
  }

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    switch rawValue {
    case .unbounded:
      return .value(.string("unbounded"))
    case .current:
      return .value(.string("current"))
    case let .integer(int):
      return .value(.integer(Int64(int)))
    case let .double(double):
      return .value(.double(double))
    case let .expression(expr):
      return try PipelineHelper.toPipelineValue(expr, databaseID: databaseID)
    }
  }
}

/// Window specification for window functions.
///
/// Defines how documents are partitioned, sorted, and framed when evaluating window functions in
/// an `addWindowFields` stage.
public struct WindowSpec: Sendable {
  let groups: [Expression]
  let sort: [Ordering]?
  let preceding: WindowBound?
  let following: WindowBound?
  let type: String?
  let unit: Sendable?

  /// Creates an empty window specification representing a single global partition covering the
  /// entire result set, with no sort and no explicit frame.
  public init() {
    self.init(groups: [], sort: nil, preceding: nil, following: nil, type: nil, unit: nil)
  }

  init(groups: [Expression] = [],
       sort: [Ordering]? = nil,
       preceding: WindowBound? = nil,
       following: WindowBound? = nil,
       type: String? = nil,
       unit: Sendable? = nil) {
    self.groups = groups
    self.sort = sort
    self.preceding = preceding
    self.following = following
    self.type = type
    self.unit = unit
  }

  /// Specify group/partition configuration on top of this spec.
  public func partition(_ groups: [Expression]) -> WindowSpec {
    WindowSpec(
      groups: groups,
      sort: sort,
      preceding: preceding,
      following: following,
      type: type,
      unit: unit
    )
  }

  /// Specify group/partition configuration using field names.
  public func partition(_ groups: [String]) -> WindowSpec {
    partition(groups.map { Field($0) })
  }

  /// Specifies the sort order of documents within each partition.
  public func sort(_ sort: Ordering) -> WindowSpec {
    WindowSpec(
      groups: groups,
      sort: [sort],
      preceding: preceding,
      following: following,
      type: type,
      unit: unit
    )
  }

  /// Specifies the sort order of documents within each partition.
  public func sort(_ sort: [Ordering]) -> WindowSpec {
    WindowSpec(
      groups: groups,
      sort: sort,
      preceding: preceding,
      following: following,
      type: type,
      unit: unit
    )
  }

  /// Specifies a document-count based window frame (row-based frame).
  public func documents(preceding: WindowBound, following: WindowBound) -> WindowSpec {
    WindowSpec(
      groups: groups,
      sort: sort,
      preceding: preceding,
      following: following,
      type: "documents",
      unit: nil
    )
  }

  public func documents(preceding: Expression, following: Expression) -> WindowSpec {
    documents(preceding: WindowBound(preceding), following: WindowBound(following))
  }

  public func documents(preceding: Expression, following: WindowBound) -> WindowSpec {
    documents(preceding: WindowBound(preceding), following: following)
  }

  public func documents(preceding: WindowBound, following: Expression) -> WindowSpec {
    documents(preceding: preceding, following: WindowBound(following))
  }

  /// Specifies a range-value based window frame (value-based frame).
  public func range(preceding: WindowBound,
                    following: WindowBound,
                    unit: Sendable? = nil) -> WindowSpec {
    WindowSpec(
      groups: groups,
      sort: sort,
      preceding: preceding,
      following: following,
      type: "range",
      unit: unit
    )
  }

  public func range(preceding: Expression,
                    following: Expression,
                    unit: Sendable? = nil) -> WindowSpec {
    range(
      preceding: WindowBound(preceding),
      following: WindowBound(following),
      unit: unit
    )
  }

  public func range(preceding: Expression,
                    following: WindowBound,
                    unit: Sendable? = nil) -> WindowSpec {
    range(
      preceding: WindowBound(preceding),
      following: following,
      unit: unit
    )
  }

  public func range(preceding: WindowBound,
                    following: Expression,
                    unit: Sendable? = nil) -> WindowSpec {
    range(
      preceding: preceding,
      following: WindowBound(following),
      unit: unit
    )
  }

  var deferredError: PipelineDeferredError? {
    var errors: [PipelineDeferredError] = []
    for group in groups {
      if let err = PipelineHelper.deferredError(for: group) {
        errors.append(err)
      }
    }
    if let sort {
      for ordering in sort {
        if let err = PipelineHelper.deferredError(for: ordering.expression) {
          errors.append(err)
        }
      }
    }
    if let err = preceding?.deferredError {
      errors.append(err)
    }
    if let err = following?.deferredError {
      errors.append(err)
    }
    if let exprUnit = PipelineHelper.unwrapOptional(unit) as? Expression,
       let err = PipelineHelper.deferredError(for: exprUnit) {
      errors.append(err)
    }
    return PipelineDeferredError.combine(errors)
  }

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    var mapFields: [RawUTF8Key: PipelineValue] = [:]

    if !groups.isEmpty {
      let groupVals = try groups.map {
        try PipelineHelper.toPipelineValue($0, databaseID: databaseID)
      }
      mapFields[RawUTF8Key("partition")] = .array(groupVals)
    }

    if let sort, !sort.isEmpty {
      let sortVals = try sort.map {
        try PipelineHelper.orderingToPipelineValue($0, databaseID: databaseID)
      }
      mapFields[RawUTF8Key("sort")] = .array(sortVals)
    }

    if let type {
      var frameMap: [RawUTF8Key: PipelineValue] = [:]
      if let preceding {
        frameMap[RawUTF8Key("preceding")] = try preceding.toPipelineValue(databaseID: databaseID)
      } else {
        frameMap[RawUTF8Key("preceding")] = .value(.null)
      }
      if let following {
        frameMap[RawUTF8Key("following")] = try following.toPipelineValue(databaseID: databaseID)
      } else {
        frameMap[RawUTF8Key("following")] = .value(.null)
      }
      if let unwrappedUnit = PipelineHelper.unwrapOptional(unit) {
        if let granularity = unwrappedUnit as? TimeGranularity {
          frameMap[RawUTF8Key("unit")] = .value(.string(granularity.rawValue))
        } else if let timeUnit = unwrappedUnit as? TimeUnit {
          frameMap[RawUTF8Key("unit")] = .value(.string(timeUnit.rawValue))
        } else if let exprUnit = unwrappedUnit as? Expression {
          frameMap[RawUTF8Key("unit")] = try PipelineHelper.toPipelineValue(
            exprUnit,
            databaseID: databaseID
          )
        } else if let strUnit = unwrappedUnit as? String {
          frameMap[RawUTF8Key("unit")] = .value(.string(strUnit))
        } else {
          frameMap[RawUTF8Key("unit")] = .value(.null)
        }
      }
      mapFields[RawUTF8Key(type)] = .map(frameMap)
    }

    return .map(mapFields)
  }

  // MARK: - Factory Methods

  /// Creates a partition/group specification.
  public static func partition(_ groups: [Expression]) -> WindowSpec {
    WindowSpec(groups: groups)
  }

  public static func partition(_ groups: [String]) -> WindowSpec {
    WindowSpec(groups: groups.map { Field($0) })
  }

  /// Creates a window specification with the given sort order for documents within each partition.
  public static func sort(_ sort: Ordering) -> WindowSpec {
    WindowSpec(sort: [sort])
  }

  /// Creates a window specification with the given sort order for documents within each partition.
  public static func sort(_ sort: [Ordering]) -> WindowSpec {
    WindowSpec(sort: sort)
  }

  /// Creates a document-count based window specification (row-based frame).
  public static func documents(preceding: WindowBound, following: WindowBound) -> WindowSpec {
    WindowSpec(preceding: preceding, following: following, type: "documents")
  }

  public static func documents(preceding: Expression, following: Expression) -> WindowSpec {
    documents(preceding: WindowBound(preceding), following: WindowBound(following))
  }

  public static func documents(preceding: Expression, following: WindowBound) -> WindowSpec {
    documents(preceding: WindowBound(preceding), following: following)
  }

  public static func documents(preceding: WindowBound, following: Expression) -> WindowSpec {
    documents(preceding: preceding, following: WindowBound(following))
  }

  /// Creates a range-value based window specification (value-based frame).
  public static func range(preceding: WindowBound,
                           following: WindowBound,
                           unit: Sendable? = nil) -> WindowSpec {
    WindowSpec(preceding: preceding, following: following, type: "range", unit: unit)
  }

  public static func range(preceding: Expression,
                           following: Expression,
                           unit: Sendable? = nil) -> WindowSpec {
    range(preceding: WindowBound(preceding), following: WindowBound(following), unit: unit)
  }

  public static func range(preceding: Expression,
                           following: WindowBound,
                           unit: Sendable? = nil) -> WindowSpec {
    range(preceding: WindowBound(preceding), following: following, unit: unit)
  }

  public static func range(preceding: WindowBound,
                           following: Expression,
                           unit: Sendable? = nil) -> WindowSpec {
    range(preceding: preceding, following: WindowBound(following), unit: unit)
  }
}
