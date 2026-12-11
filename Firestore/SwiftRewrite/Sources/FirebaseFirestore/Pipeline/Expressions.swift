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

// MARK: - Core Expression Protocols

/// A protocol representing an expression that can be evaluated within a Firestore pipeline.
public protocol Expression: Sendable {
  func asBoolean() -> BooleanExpression
  func `as`(_ name: String) -> AliasedExpression

  // Mathematical Operations
  func round() -> FunctionExpression
  func sqrt() -> FunctionExpression
  func pow(_ exponent: Sendable) -> FunctionExpression
  func pow(_ exponent: Expression) -> FunctionExpression
  func ln() -> FunctionExpression
  func floor() -> FunctionExpression
  func exp() -> FunctionExpression
  func ceil() -> FunctionExpression
  func abs() -> FunctionExpression
  func trunc() -> FunctionExpression
  func truncToPrecision(_ decimalPlace: Sendable) -> FunctionExpression
  func truncToPrecision(_ decimalPlace: Expression) -> FunctionExpression
  func add(_ value: Expression) -> FunctionExpression
  func add(_ value: Sendable) -> FunctionExpression
  func subtract(_ other: Expression) -> FunctionExpression
  func subtract(_ other: Sendable) -> FunctionExpression
  func multiply(_ value: Expression) -> FunctionExpression
  func multiply(_ value: Sendable) -> FunctionExpression
  func divide(_ other: Expression) -> FunctionExpression
  func divide(_ other: Sendable) -> FunctionExpression
  func mod(_ other: Expression) -> FunctionExpression
  func mod(_ other: Sendable) -> FunctionExpression

  // Array Operations
  func arrayReverse() -> FunctionExpression
  func arrayConcat(_ arrays: [Expression]) -> FunctionExpression
  func arrayConcat(_ arrays: [[Sendable]]) -> FunctionExpression
  func arrayContains(_ element: Expression) -> BooleanExpression
  func arrayContains(_ element: Sendable) -> BooleanExpression
  func arrayContainsAll(_ values: [Expression]) -> BooleanExpression
  func arrayContainsAll(_ values: [Sendable]) -> BooleanExpression
  func arrayContainsAll(_ arrayExpression: Expression) -> BooleanExpression
  func arrayContainsAny(_ values: [Expression]) -> BooleanExpression
  func arrayContainsAny(_ values: [Sendable]) -> BooleanExpression
  func arrayContainsAny(_ arrayExpression: Expression) -> BooleanExpression
  func arrayLength() -> FunctionExpression
  func arrayFilter(alias: String, filter: BooleanExpression) -> FunctionExpression
  func arrayTransform(elementAlias: String, transform: Expression) -> FunctionExpression
  func arrayTransformWithIndex(elementAlias: String,
                               indexAlias: String,
                               transform: Expression) -> FunctionExpression
  func arraySlice(offset: Int) -> FunctionExpression
  func arraySlice(offset: Expression) -> FunctionExpression
  func arraySlice(offset: Int, length: Int) -> FunctionExpression
  func arraySlice(offset: Expression, length: Expression) -> FunctionExpression
  func arraySlice(offset: Int, length: Expression) -> FunctionExpression
  func arraySlice(offset: Expression, length: Int) -> FunctionExpression
  func arrayFirst() -> FunctionExpression
  func arrayFirstN(_ n: Int) -> FunctionExpression
  func arrayFirstN(_ n: Expression) -> FunctionExpression
  func arrayLast() -> FunctionExpression
  func arrayLastN(_ n: Int) -> FunctionExpression
  func arrayLastN(_ n: Expression) -> FunctionExpression
  func arrayGet(_ offset: Int) -> FunctionExpression
  func arrayGet(_ offsetExpression: Expression) -> FunctionExpression
  func arrayIndexOf(_ value: Sendable) -> FunctionExpression
  func arrayIndexOf(_ value: Expression) -> FunctionExpression
  func arrayLastIndexOf(_ value: Sendable) -> FunctionExpression
  func arrayLastIndexOf(_ value: Expression) -> FunctionExpression
  func arrayIndexOfAll(_ value: Sendable) -> FunctionExpression
  func arrayIndexOfAll(_ value: Expression) -> FunctionExpression
  func arrayMaximum() -> FunctionExpression
  func arrayMinimum() -> FunctionExpression
  func arrayMinimumN(_ n: Int) -> FunctionExpression
  func arrayMinimumN(_ n: Expression) -> FunctionExpression
  func arrayMaximumN(_ n: Int) -> FunctionExpression
  func arrayMaximumN(_ n: Expression) -> FunctionExpression

  // Comparison & Membership Operations
  func greaterThan(_ other: Expression) -> BooleanExpression
  func greaterThan(_ other: Sendable) -> BooleanExpression
  func greaterThanOrEqual(_ other: Expression) -> BooleanExpression
  func greaterThanOrEqual(_ other: Sendable) -> BooleanExpression
  func lessThan(_ other: Expression) -> BooleanExpression
  func lessThan(_ other: Sendable) -> BooleanExpression
  func lessThanOrEqual(_ other: Expression) -> BooleanExpression
  func lessThanOrEqual(_ other: Sendable) -> BooleanExpression
  func equal(_ other: Expression) -> BooleanExpression
  func equal(_ other: Sendable) -> BooleanExpression
  func notEqual(_ other: Expression) -> BooleanExpression
  func notEqual(_ other: Sendable) -> BooleanExpression
  func equalAny(_ others: [Expression]) -> BooleanExpression
  func equalAny(_ others: [Sendable]) -> BooleanExpression
  func equalAny(_ arrayExpression: Expression) -> BooleanExpression
  func notEqualAny(_ others: [Expression]) -> BooleanExpression
  func notEqualAny(_ others: [Sendable]) -> BooleanExpression
  func notEqualAny(_ arrayExpression: Expression) -> BooleanExpression

  // Existence & Error Checks
  func exists() -> BooleanExpression
  func isError() -> BooleanExpression
  func isAbsent() -> BooleanExpression

  // String & Byte Operations
  func join(delimiter: String) -> FunctionExpression
  func split(delimiter: String) -> FunctionExpression
  func split(delimiter: Expression) -> FunctionExpression
  func length() -> FunctionExpression
  func charLength() -> FunctionExpression
  func like(_ pattern: String) -> BooleanExpression
  func like(_ pattern: Expression) -> BooleanExpression
  func regexContains(_ pattern: String) -> BooleanExpression
  func regexContains(_ pattern: Expression) -> BooleanExpression
  func regexFind(_ pattern: String) -> FunctionExpression
  func regexFind(_ pattern: Expression) -> FunctionExpression
  func regexFindAll(_ pattern: String) -> FunctionExpression
  func regexFindAll(_ pattern: Expression) -> FunctionExpression
  func regexMatch(_ pattern: String) -> BooleanExpression
  func regexMatch(_ pattern: Expression) -> BooleanExpression
  func stringContains(_ substring: String) -> BooleanExpression
  func stringContains(_ expression: Expression) -> BooleanExpression
  func startsWith(_ prefix: String) -> BooleanExpression
  func startsWith(_ prefix: Expression) -> BooleanExpression
  func endsWith(_ suffix: String) -> BooleanExpression
  func endsWith(_ suffix: Expression) -> BooleanExpression
  func toLower() -> FunctionExpression
  func toUpper() -> FunctionExpression
  func trim() -> FunctionExpression
  func trim(_ value: String) -> FunctionExpression
  func trim(_ value: Expression) -> FunctionExpression
  func ltrim() -> FunctionExpression
  func ltrim(_ value: String) -> FunctionExpression
  func ltrim(_ value: Expression) -> FunctionExpression
  func rtrim() -> FunctionExpression
  func rtrim(_ value: String) -> FunctionExpression
  func rtrim(_ value: Expression) -> FunctionExpression
  func stringRepeat(_ count: Int) -> FunctionExpression
  func stringRepeat(_ count: Expression) -> FunctionExpression
  func stringReplaceAll(_ oldValue: String, with newValue: String) -> FunctionExpression
  func stringReplaceAll(_ oldValue: Expression, with newValue: Expression) -> FunctionExpression
  func stringReplaceOne(_ oldValue: String, with newValue: String) -> FunctionExpression
  func stringReplaceOne(_ oldValue: Expression, with newValue: Expression) -> FunctionExpression
  func stringIndexOf(_ substring: String) -> FunctionExpression
  func stringIndexOf(_ substring: Expression) -> FunctionExpression
  func stringConcat(_ strings: [Sendable]) -> FunctionExpression
  func stringConcat(_ strings: [Expression]) -> FunctionExpression
  func reverse() -> FunctionExpression
  func stringReverse() -> FunctionExpression
  func byteLength() -> FunctionExpression
  func substring(position: Int, length: Int?) -> FunctionExpression
  func substring(position: Expression, length: Expression?) -> FunctionExpression

  // Map Operations
  func getField(_ key: String) -> FunctionExpression
  func getField(_ expression: Expression) -> FunctionExpression
  func mapGet(_ subfield: String) -> FunctionExpression
  func mapRemove(_ key: String) -> FunctionExpression
  func mapRemove(_ keyExpression: Expression) -> FunctionExpression
  func mapMerge(_ maps: [[String: Sendable]]) -> FunctionExpression
  func mapMerge(_ maps: [Expression]) -> FunctionExpression
  func mapSet(_ key: Expression,
              _ value: Expression,
              _ moreKeyValues: Expression...) -> FunctionExpression
  func mapSet(_ key: String,
              _ value: Sendable,
              _ moreKeyValues: Sendable...) -> FunctionExpression
  func mapKeys() -> FunctionExpression
  func mapValues() -> FunctionExpression
  func mapEntries() -> FunctionExpression

  // Aggregate Operations
  func countDistinct() -> AggregateFunction
  func count() -> AggregateFunction
  func sum() -> AggregateFunction
  func average() -> AggregateFunction
  func minimum() -> AggregateFunction
  func maximum() -> AggregateFunction
  func first() -> AggregateFunction
  func last() -> AggregateFunction
  func arrayAgg() -> AggregateFunction
  func arrayAggDistinct() -> AggregateFunction

  // Logical Min/Max Operations
  func logicalMaximum(_ expressions: [Expression]) -> FunctionExpression
  func logicalMaximum(_ values: [Sendable]) -> FunctionExpression
  func logicalMinimum(_ expressions: [Expression]) -> FunctionExpression
  func logicalMinimum(_ values: [Sendable]) -> FunctionExpression

  // Vector Operations
  func vectorLength() -> FunctionExpression
  func cosineDistance(_ expression: Expression) -> FunctionExpression
  func cosineDistance(_ vector: VectorValue) -> FunctionExpression
  func cosineDistance(_ vector: [Double]) -> FunctionExpression
  func dotProduct(_ expression: Expression) -> FunctionExpression
  func dotProduct(_ vector: VectorValue) -> FunctionExpression
  func dotProduct(_ vector: [Double]) -> FunctionExpression
  func euclideanDistance(_ expression: Expression) -> FunctionExpression
  func euclideanDistance(_ vector: VectorValue) -> FunctionExpression
  func euclideanDistance(_ vector: [Double]) -> FunctionExpression

  // Timestamp Operations
  func unixMicrosToTimestamp() -> FunctionExpression
  func timestampToUnixMicros() -> FunctionExpression
  func unixMillisToTimestamp() -> FunctionExpression
  func timestampToUnixMillis() -> FunctionExpression
  func unixSecondsToTimestamp() -> FunctionExpression
  func timestampToUnixSeconds() -> FunctionExpression
  func timestampTruncate(granularity: TimeGranularity) -> FunctionExpression
  func timestampTruncate(granularity: Sendable) -> FunctionExpression
  func timestampTruncate(granularity: TimeGranularity, timezone: Sendable) -> FunctionExpression
  func timestampTruncate(granularity: Sendable, timezone: Sendable) -> FunctionExpression
  func timestampDiff(_ start: Expression, _ unit: TimeUnit) -> FunctionExpression
  func timestampDiff(_ start: Expression, _ unit: Sendable) -> FunctionExpression
  func timestampExtract(part: TimePart) -> FunctionExpression
  func timestampExtract(part: Sendable) -> FunctionExpression
  func timestampExtract(part: TimePart, timezone: Sendable) -> FunctionExpression
  func timestampExtract(part: Sendable, timezone: Sendable) -> FunctionExpression
  func timestampAdd(_ amount: Int, _ unit: TimeUnit) -> FunctionExpression
  func timestampAdd(amount: Expression, unit: Sendable) -> FunctionExpression
  func timestampSubtract(_ amount: Int, _ unit: TimeUnit) -> FunctionExpression
  func timestampSubtract(amount: Expression, unit: Sendable) -> FunctionExpression

  // Document & Path Operations
  func documentId() -> FunctionExpression
  func collectionId() -> FunctionExpression
  func parent() -> FunctionExpression

  // Error, Absent, Null & Coalesce Operations
  func ifError(_ catchExpression: Expression) -> FunctionExpression
  func ifError(_ catchValue: Sendable) -> FunctionExpression
  func ifAbsent(_ defaultValue: Sendable) -> FunctionExpression
  func ifNull(_ defaultValue: Sendable) -> FunctionExpression
  func ifNull(_ defaultExpression: Expression) -> FunctionExpression
  func coalesce(_ values: [Expression]) -> FunctionExpression

  // Ordering
  func ascending() -> Ordering
  func descending() -> Ordering

  // General Sequence & Type Operations
  func concat(_ values: [Sendable]) -> FunctionExpression
  func type() -> FunctionExpression
  func isType(_ type: String) -> BooleanExpression
}

/// A `BooleanExpression` is an `Expression` that evaluates to a boolean value.
public protocol BooleanExpression: Expression {}

// MARK: - Concrete Expression Types

/// A `Field` is an `Expression` that represents a field in a Firestore document.
public struct Field: Expression, Selectable, PipelineExpressionConvertible,
  PipelineSelectableConvertible, @unchecked Sendable {
  let corePath: FirestoreCore.FieldPath

  /// The canonical name of the field.
  public let fieldName: String

  var alias: String { fieldName }
  var expr: Expression { self }
  var aliasFieldReference: String { fieldName }

  /// Creates a new `Field` expression from a dot-separated field name.
  ///
  /// - Parameter name: The name of the field.
  public init(_ name: String) {
    do {
      corePath = try UserDataConverter.parseDottedFieldPath(name)
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    fieldName = corePath.serverFormatString
  }

  /// Creates a new `Field` expression from a `FieldPath`.
  ///
  /// - Parameter path: The `FieldPath` of the field.
  public init(_ path: FieldPath) {
    corePath = path.corePath
    fieldName = corePath.serverFormatString
  }

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    _ = databaseID
    return .fieldReference(fieldName)
  }
}

/// A `Constant` is an `Expression` that represents a fixed, literal value within a Firestore
/// pipeline.
public struct Constant: Expression, PipelineExpressionConvertible, @unchecked Sendable {
  let value: Any?

  init(_ value: Any?) {
    self.value = value
  }

  /// Creates a new `Constant` expression from an integer literal.
  public init(_ value: Int) {
    self.init(value as Any)
  }

  /// Creates a new `Constant` expression from a double-precision floating-point literal.
  public init(_ value: Double) {
    self.init(value as Any)
  }

  /// Creates a new `Constant` expression from a string literal.
  public init(_ value: String) {
    self.init(value as Any)
  }

  /// Creates a new `Constant` expression from a boolean literal.
  public init(_ value: Bool) {
    self.init(value as Any)
  }

  /// Creates a new `Constant` expression from a `Data` (bytes) literal.
  public init(_ value: Data) {
    self.init(value as Any)
  }

  /// Creates a new `Constant` expression from a `GeoPoint` literal.
  public init(_ value: GeoPoint) {
    self.init(value as Any)
  }

  /// Creates a new `Constant` expression from a `Timestamp` literal.
  public init(_ value: Timestamp) {
    self.init(value as Any)
  }

  /// Creates a new `Constant` expression from a `Date` literal.
  public init(_ value: Date) {
    self.init(value as Any)
  }

  /// Creates a new `Constant` expression from a `DocumentReference` literal.
  public init(_ value: DocumentReference) {
    self.init(value as Any)
  }

  /// Creates a new `Constant` expression from a `VectorValue` literal.
  public init(_ value: VectorValue) {
    self.init(value as Any)
  }

  /// A `Constant` representing a `nil` value.
  public static let `nil` = Constant(nil)

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    guard let value else {
      return .value(.null)
    }
    let parsed = try UserDataConverter.parseQueryValue(value, databaseID: databaseID)
    return .value(parsed)
  }
}

/// A `Variable` is an `Expression` that retrieves the value of a variable bound via
/// `Pipeline.define`.
public struct Variable: Expression, PipelineExpressionConvertible {
  let name: String

  /// Creates a new `Variable` expression from a variable name.
  ///
  /// - Parameter name: The name of the variable.
  public init(_ name: String) {
    self.name = name
  }

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    _ = databaseID
    return .variableReference(name)
  }
}

/// An expression that represents the current document being processed.
public struct CurrentDocument: Expression, PipelineExpressionConvertible {
  /// Creates a new `CurrentDocument` expression.
  public init() {}

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    _ = databaseID
    return .function(name: "current_document", args: [])
  }
}

/// Internal `Expression` wrapper allowing a `Pipeline` to be embedded as a subquery expression.
struct PipelineExpression: Expression, PipelineExpressionConvertible, @unchecked Sendable {
  let pipeline: Pipeline
  let deferredError: PipelineDeferredError?

  init(_ pipeline: Pipeline) {
    self.pipeline = pipeline
    deferredError = pipeline.deferredError
  }

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    if let deferredError {
      throw deferredError.toNSError()
    }
    let coreStages = try pipeline.buildCoreStages(databaseID: databaseID)
    return .pipeline(coreStages)
  }
}

// MARK: - Function Expressions

/// Represents a function call in a pipeline.
public class FunctionExpression: Expression, PipelineExpressionConvertible, @unchecked Sendable {
  let functionName: String
  let args: [Expression]
  let options: [String: Sendable]?
  private let stubDeferredError: PipelineDeferredError?

  var deferredError: PipelineDeferredError? {
    var errors: [PipelineDeferredError] = []
    if let stubDeferredError {
      errors.append(stubDeferredError)
    }
    for arg in args {
      if let err = PipelineHelper.deferredError(for: arg) {
        errors.append(err)
      }
    }
    if let options {
      for key in options.keys.sorted() {
        let optExpr = PipelineHelper.sendableToExpr(options[key])
        if let err = PipelineHelper.deferredError(for: optExpr) {
          errors.append(err)
        }
      }
    }
    return PipelineDeferredError.combine(errors)
  }

  /// Creates a new `FunctionExpression`.
  ///
  /// - Parameters:
  ///   - functionName: The name of the function.
  ///   - args: The arguments to the function.
  ///   - options: The options for the function call.
  public init(functionName: String,
              args: [Expression],
              options: [String: Sendable]? = nil) {
    self.functionName = functionName
    self.args = args
    self.options = options
    stubDeferredError = nil
  }

  /// Internal initializer for deferred unimplemented stubs that must not emit wire function names.
  init(deferredStubMessage: String) {
    functionName = ""
    args = []
    options = nil
    stubDeferredError = .unimplemented(deferredStubMessage)
  }

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    if let err = deferredError {
      throw err.toNSError()
    }
    let resolvedArgs = try args.map {
      try PipelineHelper.toPipelineValue($0, databaseID: databaseID)
    }
    var resolvedOptions: [String: PipelineValue] = [:]
    if let options {
      resolvedOptions.reserveCapacity(options.count)
      for (key, val) in options {
        resolvedOptions[key] = try PipelineHelper.toPipelineValue(
          PipelineHelper.sendableToExpr(val),
          databaseID: databaseID
        )
      }
    }
    return .function(name: functionName, args: resolvedArgs, options: resolvedOptions)
  }
}

/// An expression that represents an array of values.
public class ArrayExpression: FunctionExpression, @unchecked Sendable {
  public init(_ elements: [Sendable]) {
    let transformed = elements.map { PipelineHelper.sendableToExpr($0) }
    super.init(functionName: "array", args: transformed)
  }
}

/// An expression that represents a map (or dictionary) of key-value pairs.
public class MapExpression: FunctionExpression, @unchecked Sendable {
  public init(_ elements: [String: Sendable]) {
    var result: [Expression] = []
    result.reserveCapacity(elements.count * 2)
    for key in elements.keys.sorted() {
      result.append(Constant(key))
      result.append(PipelineHelper.sendableToExpr(elements[key]))
    }
    super.init(functionName: "map", args: result)
  }
}

/// A `FunctionExpression` that evaluates to one of two expressions based on a boolean condition.
public class ConditionalExpression: FunctionExpression, @unchecked Sendable {
  /// Creates a new `ConditionalExpression`.
  public init(_ expression: BooleanExpression,
              then thenExpression: Expression,
              else elseExpression: Expression) {
    super.init(functionName: "conditional", args: [expression, thenExpression, elseExpression])
  }
}

/// Evaluates alternating condition/result pairs and returns the result corresponding to the first
/// `true` condition.
public func switchOn(_ condition: BooleanExpression,
                     _ result: Expression,
                     _ others: Expression...) -> Expression {
  var args: [Expression] = [condition, result]
  args.append(contentsOf: others)
  return FunctionExpression(functionName: "switch_on", args: args)
}

/// An expression that represents a server-side timestamp.
public class CurrentTimestamp: FunctionExpression, @unchecked Sendable {
  public init() {
    super.init(functionName: "current_timestamp", args: [])
  }
}

/// A `FunctionExpression` that generates a random floating-point number in `[0.0, 1.0)`.
public class RandomExpression: FunctionExpression, @unchecked Sendable {
  /// Creates a new `RandomExpression` that generates a random number.
  public init() {
    super.init(functionName: "rand", args: [])
  }
}

/// Creates an expression that generates a random number between 0.0 and 1.0 (exclusive).
public func rand() -> RandomExpression {
  RandomExpression()
}

// MARK: - Boolean Expressions & Operators

struct BooleanFunctionExpression: BooleanExpression, PipelineExpressionConvertible {
  let expr: FunctionExpression

  var deferredError: PipelineDeferredError? {
    expr.deferredError
  }

  init(_ expr: FunctionExpression) {
    self.expr = expr
  }

  init(functionName: String, args: [Expression]) {
    expr = FunctionExpression(functionName: functionName, args: args)
  }

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    try expr.toPipelineValue(databaseID: databaseID)
  }
}

struct BooleanExpressionWrapper: BooleanExpression, PipelineExpressionConvertible {
  private let wrapped: Expression

  var deferredError: PipelineDeferredError? {
    PipelineHelper.deferredError(for: wrapped)
  }

  init(_ wrapped: Expression) {
    self.wrapped = wrapped
  }

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    try PipelineHelper.toPipelineValue(wrapped, databaseID: databaseID)
  }
}

/// Combines two boolean expressions with a logical AND (`&&`).
public func && (lhs: BooleanExpression,
                rhs: @autoclosure () throws -> BooleanExpression) rethrows -> BooleanExpression {
  try BooleanFunctionExpression(functionName: "and", args: [lhs, rhs()])
}

/// Combines two boolean expressions with a logical OR (`||`).
public func || (lhs: BooleanExpression,
                rhs: @autoclosure () throws -> BooleanExpression) rethrows -> BooleanExpression {
  try BooleanFunctionExpression(functionName: "or", args: [lhs, rhs()])
}

/// Combines two boolean expressions with a logical XOR (`^`).
public func ^ (lhs: BooleanExpression,
               rhs: @autoclosure () throws -> BooleanExpression) rethrows -> BooleanExpression {
  try BooleanFunctionExpression(functionName: "xor", args: [lhs, rhs()])
}

/// Negates a boolean expression with a logical NOT (`!`).
public prefix func ! (lhs: BooleanExpression) -> BooleanExpression {
  BooleanFunctionExpression(functionName: "not", args: [lhs])
}

/// Combines given boolean expressions with a logical NOR (`nor`).
public func nor(_ condition: BooleanExpression,
                _ conditions: BooleanExpression...) -> BooleanExpression {
  var args = [condition]
  args.append(contentsOf: conditions)
  return BooleanFunctionExpression(functionName: "nor", args: args)
}

/// Combines given boolean expressions with a logical NOR (`nor`).
public func nor(_ conditions: [BooleanExpression]) -> BooleanExpression {
  BooleanFunctionExpression(functionName: "nor", args: conditions)
}

public extension BooleanExpression {
  /// Creates an aggregation that counts the number of documents for which this boolean expression
  /// evaluates to `true`.
  func countIf() -> AggregateFunction {
    AggregateFunction(functionName: "count_if", args: [self])
  }
}
