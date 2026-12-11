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

/// Represents an aggregate function in a pipeline.
///
/// An `AggregateFunction` computes a single value from a set of input values and is typically used
/// in the `aggregate` or `addWindowFields` stages of a pipeline.
public class AggregateFunction: @unchecked Sendable {
  let functionName: String
  let args: [Expression]

  var deferredError: PipelineDeferredError? {
    let errors = args.compactMap { PipelineHelper.deferredError(for: $0) }
    return PipelineDeferredError.combine(errors)
  }

  /// Creates a new `AggregateFunction`.
  ///
  /// - Parameters:
  ///   - functionName: The name of the aggregate function.
  ///   - args: The arguments to the aggregate function.
  public init(functionName: String, args: [Expression]) {
    self.functionName = functionName
    self.args = args
  }

  /// Evaluates this aggregate function over the given window frame. Can only
  /// be used when the enclosing `addWindowFields` stage does not specify a window frame.
  ///
  /// - Parameter window: The window specification containing the `documents` or `range` frame to
  ///   evaluate this aggregate over.
  /// - Returns: A new `WindowFunction` with the given window framing.
  public func over(_ window: WindowSpec) -> WindowFunction {
    WindowFunction(functionName: functionName, args: args, window: window)
  }

  /// Creates an `AliasedAggregate` from this aggregate function.
  ///
  /// - Parameter name: The alias for the aggregate function.
  /// - Returns: An `AliasedAggregate` with the given alias.
  public func `as`(_ name: String) -> AliasedAggregate {
    AliasedAggregate(aggregate: self, alias: name)
  }

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    let resolvedArgs = try args.map {
      try PipelineHelper.toPipelineValue($0, databaseID: databaseID)
    }
    return .function(name: functionName, args: resolvedArgs)
  }
}

/// An `AggregateFunction` that has been given an alias.
public struct AliasedAggregate: WindowField, PipelineWindowFieldConvertible, Sendable {
  let aggregate: AggregateFunction
  let alias: String

  var deferredError: PipelineDeferredError? {
    aggregate.deferredError
  }

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    try aggregate.toPipelineValue(databaseID: databaseID)
  }
}

/// Represents an aggregation that counts all documents in the input set.
public class CountAll: AggregateFunction, @unchecked Sendable {
  /// Initializes a new `CountAll` aggregation.
  public init() {
    super.init(functionName: "count", args: [])
  }
}

/// A function that is evaluated over a window of documents in an `addWindowFields` stage.
///
/// Create a `WindowFunction` with a dedicated window function such as `Rank()`, or by calling
/// `over(_:)` on an `AggregateFunction`.
public class WindowFunction: @unchecked Sendable {
  let functionName: String
  let args: [Expression]
  let window: WindowSpec?

  var deferredError: PipelineDeferredError? {
    var errors = args.compactMap { PipelineHelper.deferredError(for: $0) }
    if let windowErr = window?.deferredError {
      errors.append(windowErr)
    }
    return PipelineDeferredError.combine(errors)
  }

  init(functionName: String, args: [Expression], window: WindowSpec? = nil) {
    self.functionName = functionName
    self.args = args
    self.window = window
  }

  /// Creates an `AliasedWindowFunction` from this window function.
  ///
  /// - Parameter name: The name of the output field that will contain the result.
  /// - Returns: An `AliasedWindowFunction` with the given alias.
  public func `as`(_ name: String) -> AliasedWindowFunction {
    AliasedWindowFunction(windowFunction: self, alias: name)
  }

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    let resolvedArgs = try args.map {
      try PipelineHelper.toPipelineValue($0, databaseID: databaseID)
    }
    let fnValue = PipelineValue.function(name: functionName, args: resolvedArgs)
    guard let window else {
      return fnValue
    }
    let windowValue = try window.toPipelineValue(databaseID: databaseID)
    return .function(name: "over", args: [fnValue, windowValue])
  }
}

/// A `WindowFunction` that has been given an alias.
public struct AliasedWindowFunction: WindowField, PipelineWindowFieldConvertible, Sendable {
  let windowFunction: WindowFunction
  let alias: String

  var deferredError: PipelineDeferredError? {
    windowFunction.deferredError
  }

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    try windowFunction.toPipelineValue(databaseID: databaseID)
  }
}

/// Returns the rank of each document within its partition according to the window's sort order.
public class Rank: WindowFunction, @unchecked Sendable {
  /// Initializes a new `Rank` window function.
  public init() {
    super.init(functionName: "rank", args: [])
  }
}
