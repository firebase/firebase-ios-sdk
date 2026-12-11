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

public extension Expression {
  func asBoolean() -> BooleanExpression {
    if let boolExpr = self as? BooleanExpression {
      return boolExpr
    }
    if let funcExpr = self as? FunctionExpression {
      return BooleanFunctionExpression(funcExpr)
    }
    return BooleanExpressionWrapper(self)
  }

  func `as`(_ name: String) -> AliasedExpression {
    AliasedExpression(self, name)
  }

  // MARK: - Arithmetic Operators

  func abs() -> FunctionExpression {
    FunctionExpression(functionName: "abs", args: [self])
  }

  func trunc() -> FunctionExpression {
    FunctionExpression(functionName: "trunc", args: [self])
  }

  func truncToPrecision(_ decimalPlace: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "trunc",
      args: [self, PipelineHelper.sendableToExpr(decimalPlace)]
    )
  }

  func truncToPrecision(_ decimalPlace: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "trunc", args: [self, decimalPlace])
  }

  func ceil() -> FunctionExpression {
    FunctionExpression(functionName: "ceil", args: [self])
  }

  func floor() -> FunctionExpression {
    FunctionExpression(functionName: "floor", args: [self])
  }

  func ln() -> FunctionExpression {
    FunctionExpression(functionName: "ln", args: [self])
  }

  func pow(_ exponent: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "pow",
      args: [self, PipelineHelper.sendableToExpr(exponent)]
    )
  }

  func pow(_ exponent: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "pow", args: [self, exponent])
  }

  func round() -> FunctionExpression {
    FunctionExpression(functionName: "round", args: [self])
  }

  func sqrt() -> FunctionExpression {
    FunctionExpression(functionName: "sqrt", args: [self])
  }

  func exp() -> FunctionExpression {
    FunctionExpression(functionName: "exp", args: [self])
  }

  func add(_ value: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "add", args: [self, value])
  }

  func add(_ value: Sendable) -> FunctionExpression {
    FunctionExpression(functionName: "add", args: [self, PipelineHelper.sendableToExpr(value)])
  }

  func subtract(_ other: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "subtract", args: [self, other])
  }

  func subtract(_ other: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "subtract",
      args: [self, PipelineHelper.sendableToExpr(other)]
    )
  }

  func multiply(_ value: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "multiply", args: [self, value])
  }

  func multiply(_ value: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "multiply",
      args: [self, PipelineHelper.sendableToExpr(value)]
    )
  }

  func divide(_ other: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "divide", args: [self, other])
  }

  func divide(_ other: Sendable) -> FunctionExpression {
    FunctionExpression(functionName: "divide", args: [self, PipelineHelper.sendableToExpr(other)])
  }

  func mod(_ other: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "mod", args: [self, other])
  }

  func mod(_ other: Sendable) -> FunctionExpression {
    FunctionExpression(functionName: "mod", args: [self, PipelineHelper.sendableToExpr(other)])
  }

  // MARK: - Array Operations

  func arrayReverse() -> FunctionExpression {
    FunctionExpression(functionName: "array_reverse", args: [self])
  }

  func arrayConcat(_ arrays: [Expression]) -> FunctionExpression {
    FunctionExpression(functionName: "array_concat", args: [self] + arrays)
  }

  func arrayConcat(_ arrays: [[Sendable]]) -> FunctionExpression {
    let exprs = [self] + arrays.map { PipelineHelper.sendableToExpr($0) }
    return FunctionExpression(functionName: "array_concat", args: exprs)
  }

  func arrayContains(_ element: Expression) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "array_contains", args: [self, element])
  }

  func arrayContains(_ element: Sendable) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "array_contains",
      args: [self, PipelineHelper.sendableToExpr(element)]
    )
  }

  func arrayContainsAll(_ values: [Expression]) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "array_contains_all",
      args: [self, PipelineHelper.array(values)]
    )
  }

  func arrayContainsAll(_ values: [Sendable]) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "array_contains_all",
      args: [self, PipelineHelper.array(values)]
    )
  }

  func arrayContainsAll(_ arrayExpression: Expression) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "array_contains_all",
      args: [self, arrayExpression]
    )
  }

  func arrayContainsAny(_ values: [Expression]) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "array_contains_any",
      args: [self, PipelineHelper.array(values)]
    )
  }

  func arrayContainsAny(_ values: [Sendable]) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "array_contains_any",
      args: [self, PipelineHelper.array(values)]
    )
  }

  func arrayContainsAny(_ arrayExpression: Expression) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "array_contains_any",
      args: [self, arrayExpression]
    )
  }

  func arrayLength() -> FunctionExpression {
    FunctionExpression(functionName: "array_length", args: [self])
  }

  func arrayFilter(alias: String, filter: BooleanExpression) -> FunctionExpression {
    FunctionExpression(
      functionName: "array_filter",
      args: [self, Constant(alias), filter]
    )
  }

  func arrayTransform(elementAlias: String, transform: Expression) -> FunctionExpression {
    FunctionExpression(
      functionName: "array_transform",
      args: [self, Constant(elementAlias), transform]
    )
  }

  func arrayTransformWithIndex(elementAlias: String,
                               indexAlias: String,
                               transform: Expression) -> FunctionExpression {
    FunctionExpression(
      functionName: "array_transform",
      args: [self, Constant(elementAlias), Constant(indexAlias), transform]
    )
  }

  func arraySlice(offset: Int) -> FunctionExpression {
    FunctionExpression(
      functionName: "array_slice",
      args: [self, PipelineHelper.sendableToExpr(offset)]
    )
  }

  func arraySlice(offset: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "array_slice", args: [self, offset])
  }

  func arraySlice(offset: Int, length: Int) -> FunctionExpression {
    FunctionExpression(
      functionName: "array_slice",
      args: [self, PipelineHelper.sendableToExpr(offset), PipelineHelper.sendableToExpr(length)]
    )
  }

  func arraySlice(offset: Expression, length: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "array_slice", args: [self, offset, length])
  }

  func arraySlice(offset: Int, length: Expression) -> FunctionExpression {
    FunctionExpression(
      functionName: "array_slice",
      args: [self, PipelineHelper.sendableToExpr(offset), length]
    )
  }

  func arraySlice(offset: Expression, length: Int) -> FunctionExpression {
    FunctionExpression(
      functionName: "array_slice",
      args: [self, offset, PipelineHelper.sendableToExpr(length)]
    )
  }

  func arrayFirst() -> FunctionExpression {
    FunctionExpression(functionName: "array_first", args: [self])
  }

  func arrayFirstN(_ n: Int) -> FunctionExpression {
    FunctionExpression(
      functionName: "array_first_n",
      args: [self, PipelineHelper.sendableToExpr(n)]
    )
  }

  func arrayFirstN(_ n: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "array_first_n", args: [self, n])
  }

  func arrayLast() -> FunctionExpression {
    FunctionExpression(functionName: "array_last", args: [self])
  }

  func arrayLastN(_ n: Int) -> FunctionExpression {
    FunctionExpression(
      functionName: "array_last_n",
      args: [self, PipelineHelper.sendableToExpr(n)]
    )
  }

  func arrayLastN(_ n: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "array_last_n", args: [self, n])
  }

  func arrayGet(_ offset: Int) -> FunctionExpression {
    FunctionExpression(
      functionName: "array_get",
      args: [self, PipelineHelper.sendableToExpr(offset)]
    )
  }

  func arrayGet(_ offsetExpression: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "array_get", args: [self, offsetExpression])
  }

  func arrayIndexOf(_ value: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "array_index_of",
      args: [self, PipelineHelper.sendableToExpr(value), Constant("first")]
    )
  }

  func arrayIndexOf(_ value: Expression) -> FunctionExpression {
    FunctionExpression(
      functionName: "array_index_of",
      args: [self, value, Constant("first")]
    )
  }

  func arrayLastIndexOf(_ value: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "array_index_of",
      args: [self, PipelineHelper.sendableToExpr(value), Constant("last")]
    )
  }

  func arrayLastIndexOf(_ value: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "array_index_of", args: [self, value, Constant("last")])
  }

  func arrayIndexOfAll(_ value: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "array_index_of_all",
      args: [self, PipelineHelper.sendableToExpr(value)]
    )
  }

  func arrayIndexOfAll(_ value: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "array_index_of_all", args: [self, value])
  }

  func arrayMaximum() -> FunctionExpression {
    FunctionExpression(functionName: "maximum", args: [self])
  }

  func arrayMinimum() -> FunctionExpression {
    FunctionExpression(functionName: "minimum", args: [self])
  }

  func arrayMaximumN(_ n: Int) -> FunctionExpression {
    FunctionExpression(
      functionName: "maximum_n",
      args: [self, PipelineHelper.sendableToExpr(n)]
    )
  }

  func arrayMaximumN(_ n: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "maximum_n", args: [self, n])
  }

  func arrayMinimumN(_ n: Int) -> FunctionExpression {
    FunctionExpression(
      functionName: "minimum_n",
      args: [self, PipelineHelper.sendableToExpr(n)]
    )
  }

  func arrayMinimumN(_ n: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "minimum_n", args: [self, n])
  }

  // MARK: - Comparison & Membership Operations

  func greaterThan(_ other: Expression) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "greater_than", args: [self, other])
  }

  func greaterThan(_ other: Sendable) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "greater_than",
      args: [self, PipelineHelper.sendableToExpr(other)]
    )
  }

  func greaterThanOrEqual(_ other: Expression) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "greater_than_or_equal", args: [self, other])
  }

  func greaterThanOrEqual(_ other: Sendable) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "greater_than_or_equal",
      args: [self, PipelineHelper.sendableToExpr(other)]
    )
  }

  func lessThan(_ other: Expression) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "less_than", args: [self, other])
  }

  func lessThan(_ other: Sendable) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "less_than",
      args: [self, PipelineHelper.sendableToExpr(other)]
    )
  }

  func lessThanOrEqual(_ other: Expression) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "less_than_or_equal", args: [self, other])
  }

  func lessThanOrEqual(_ other: Sendable) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "less_than_or_equal",
      args: [self, PipelineHelper.sendableToExpr(other)]
    )
  }

  func equal(_ other: Expression) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "equal", args: [self, other])
  }

  func equal(_ other: Sendable) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "equal",
      args: [self, PipelineHelper.sendableToExpr(other)]
    )
  }

  func notEqual(_ other: Expression) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "not_equal", args: [self, other])
  }

  func notEqual(_ other: Sendable) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "not_equal",
      args: [self, PipelineHelper.sendableToExpr(other)]
    )
  }

  func equalAny(_ others: [Expression]) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "equal_any", args: [self, PipelineHelper.array(others)])
  }

  func equalAny(_ others: [Sendable]) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "equal_any", args: [self, PipelineHelper.array(others)])
  }

  func equalAny(_ arrayExpression: Expression) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "equal_any", args: [self, arrayExpression])
  }

  func notEqualAny(_ others: [Expression]) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "not_equal_any",
      args: [self, PipelineHelper.array(others)]
    )
  }

  func notEqualAny(_ others: [Sendable]) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "not_equal_any",
      args: [self, PipelineHelper.array(others)]
    )
  }

  func notEqualAny(_ arrayExpression: Expression) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "not_equal_any", args: [self, arrayExpression])
  }

  // MARK: - Checks

  func exists() -> BooleanExpression {
    BooleanFunctionExpression(functionName: "exists", args: [self])
  }

  func isError() -> BooleanExpression {
    BooleanFunctionExpression(functionName: "is_error", args: [self])
  }

  func isAbsent() -> BooleanExpression {
    BooleanFunctionExpression(functionName: "is_absent", args: [self])
  }

  // MARK: - String & Byte Operations

  func join(delimiter: String) -> FunctionExpression {
    FunctionExpression(functionName: "join", args: [self, Constant(delimiter)])
  }

  func split(delimiter: String) -> FunctionExpression {
    FunctionExpression(functionName: "split", args: [self, Constant(delimiter)])
  }

  func split(delimiter: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "split", args: [self, delimiter])
  }

  func length() -> FunctionExpression {
    FunctionExpression(functionName: "length", args: [self])
  }

  func charLength() -> FunctionExpression {
    FunctionExpression(functionName: "char_length", args: [self])
  }

  func like(_ pattern: String) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "like",
      args: [self, PipelineHelper.sendableToExpr(pattern)]
    )
  }

  func like(_ pattern: Expression) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "like", args: [self, pattern])
  }

  func regexContains(_ pattern: String) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "regex_contains",
      args: [self, PipelineHelper.sendableToExpr(pattern)]
    )
  }

  func regexContains(_ pattern: Expression) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "regex_contains", args: [self, pattern])
  }

  func regexFind(_ pattern: String) -> FunctionExpression {
    FunctionExpression(
      functionName: "regex_find",
      args: [self, PipelineHelper.sendableToExpr(pattern)]
    )
  }

  func regexFind(_ pattern: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "regex_find", args: [self, pattern])
  }

  func regexFindAll(_ pattern: String) -> FunctionExpression {
    FunctionExpression(
      functionName: "regex_find_all",
      args: [self, PipelineHelper.sendableToExpr(pattern)]
    )
  }

  func regexFindAll(_ pattern: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "regex_find_all", args: [self, pattern])
  }

  func regexMatch(_ pattern: String) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "regex_match",
      args: [self, PipelineHelper.sendableToExpr(pattern)]
    )
  }

  func regexMatch(_ pattern: Expression) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "regex_match", args: [self, pattern])
  }

  func stringContains(_ substring: String) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "string_contains",
      args: [self, PipelineHelper.sendableToExpr(substring)]
    )
  }

  func stringContains(_ expression: Expression) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "string_contains", args: [self, expression])
  }

  func startsWith(_ prefix: String) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "starts_with",
      args: [self, PipelineHelper.sendableToExpr(prefix)]
    )
  }

  func startsWith(_ prefix: Expression) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "starts_with", args: [self, prefix])
  }

  func endsWith(_ suffix: String) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "ends_with",
      args: [self, PipelineHelper.sendableToExpr(suffix)]
    )
  }

  func endsWith(_ suffix: Expression) -> BooleanExpression {
    BooleanFunctionExpression(functionName: "ends_with", args: [self, suffix])
  }

  func toLower() -> FunctionExpression {
    FunctionExpression(functionName: "to_lower", args: [self])
  }

  func toUpper() -> FunctionExpression {
    FunctionExpression(functionName: "to_upper", args: [self])
  }

  func trim(_ value: String) -> FunctionExpression {
    FunctionExpression(
      functionName: "trim",
      args: [self, PipelineHelper.sendableToExpr(value)]
    )
  }

  func trim(_ value: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "trim", args: [self, value])
  }

  func trim() -> FunctionExpression {
    FunctionExpression(functionName: "trim", args: [self])
  }

  func ltrim() -> FunctionExpression {
    FunctionExpression(functionName: "ltrim", args: [self])
  }

  func ltrim(_ characters: String) -> FunctionExpression {
    FunctionExpression(
      functionName: "ltrim",
      args: [self, PipelineHelper.sendableToExpr(characters)]
    )
  }

  func ltrim(_ characters: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "ltrim", args: [self, characters])
  }

  func rtrim() -> FunctionExpression {
    FunctionExpression(functionName: "rtrim", args: [self])
  }

  func rtrim(_ characters: String) -> FunctionExpression {
    FunctionExpression(
      functionName: "rtrim",
      args: [self, PipelineHelper.sendableToExpr(characters)]
    )
  }

  func rtrim(_ characters: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "rtrim", args: [self, characters])
  }

  func stringRepeat(_ count: Int) -> FunctionExpression {
    FunctionExpression(
      functionName: "string_repeat",
      args: [self, PipelineHelper.sendableToExpr(count)]
    )
  }

  func stringRepeat(_ count: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "string_repeat", args: [self, count])
  }

  func stringReplaceAll(_ oldValue: String, with newValue: String) -> FunctionExpression {
    FunctionExpression(
      functionName: "string_replace_all",
      args: [
        self,
        PipelineHelper.sendableToExpr(oldValue),
        PipelineHelper.sendableToExpr(newValue),
      ]
    )
  }

  func stringReplaceAll(_ oldValue: Expression, with newValue: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "string_replace_all", args: [self, oldValue, newValue])
  }

  func stringReplaceOne(_ oldValue: String, with newValue: String) -> FunctionExpression {
    FunctionExpression(
      functionName: "string_replace_one",
      args: [
        self,
        PipelineHelper.sendableToExpr(oldValue),
        PipelineHelper.sendableToExpr(newValue),
      ]
    )
  }

  func stringReplaceOne(_ oldValue: Expression, with newValue: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "string_replace_one", args: [self, oldValue, newValue])
  }

  func stringIndexOf(_ substring: String) -> FunctionExpression {
    FunctionExpression(
      functionName: "string_index_of",
      args: [self, PipelineHelper.sendableToExpr(substring)]
    )
  }

  func stringIndexOf(_ substring: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "string_index_of", args: [self, substring])
  }

  func stringConcat(_ strings: [Expression]) -> FunctionExpression {
    FunctionExpression(functionName: "string_concat", args: [self] + strings)
  }

  func stringConcat(_ strings: [Sendable]) -> FunctionExpression {
    let exprs = [self] + strings.map { PipelineHelper.sendableToExpr($0) }
    return FunctionExpression(functionName: "string_concat", args: exprs)
  }

  func reverse() -> FunctionExpression {
    FunctionExpression(functionName: "reverse", args: [self])
  }

  func stringReverse() -> FunctionExpression {
    FunctionExpression(functionName: "string_reverse", args: [self])
  }

  func byteLength() -> FunctionExpression {
    FunctionExpression(functionName: "byte_length", args: [self])
  }

  func substring(position: Int, length: Int? = nil) -> FunctionExpression {
    let positionExpr = PipelineHelper.sendableToExpr(position)
    if let length {
      return FunctionExpression(
        functionName: "substring",
        args: [self, positionExpr, PipelineHelper.sendableToExpr(length)]
      )
    }
    return FunctionExpression(functionName: "substring", args: [self, positionExpr])
  }

  func substring(position: Expression, length: Expression? = nil) -> FunctionExpression {
    if let length {
      return FunctionExpression(functionName: "substring", args: [self, position, length])
    }
    return FunctionExpression(functionName: "substring", args: [self, position])
  }

  // MARK: - Map Operations

  func getField(_ key: String) -> FunctionExpression {
    FunctionExpression(functionName: "get_field", args: [self, Constant(key)])
  }

  func getField(_ expression: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "get_field", args: [self, expression])
  }

  func mapGet(_ subfield: String) -> FunctionExpression {
    FunctionExpression(functionName: "map_get", args: [self, Constant(subfield)])
  }

  func mapRemove(_ key: String) -> FunctionExpression {
    FunctionExpression(
      functionName: "map_remove",
      args: [self, PipelineHelper.sendableToExpr(key)]
    )
  }

  func mapRemove(_ keyExpression: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "map_remove", args: [self, keyExpression])
  }

  func mapMerge(_ maps: [[String: Sendable]]) -> FunctionExpression {
    let mapExprs = maps.map { PipelineHelper.sendableToExpr($0) }
    return FunctionExpression(functionName: "map_merge", args: [self] + mapExprs)
  }

  func mapMerge(_ maps: [Expression]) -> FunctionExpression {
    FunctionExpression(functionName: "map_merge", args: [self] + maps)
  }

  func mapSet(_ key: Expression,
              _ value: Expression,
              _ moreKeyValues: Expression...) -> FunctionExpression {
    var args: [Expression] = [self, key, value]
    args.append(contentsOf: moreKeyValues)
    return FunctionExpression(functionName: "map_set", args: args)
  }

  func mapSet(_ key: String,
              _ value: Sendable,
              _ moreKeyValues: Sendable...) -> FunctionExpression {
    var args: [Expression] = [
      self,
      PipelineHelper.sendableToExpr(key),
      PipelineHelper.sendableToExpr(value),
    ]
    args.append(contentsOf: moreKeyValues.map { PipelineHelper.sendableToExpr($0) })
    return FunctionExpression(functionName: "map_set", args: args)
  }

  func mapKeys() -> FunctionExpression {
    FunctionExpression(functionName: "map_keys", args: [self])
  }

  func mapValues() -> FunctionExpression {
    FunctionExpression(functionName: "map_values", args: [self])
  }

  func mapEntries() -> FunctionExpression {
    FunctionExpression(functionName: "map_entries", args: [self])
  }

  // MARK: - Aggregate Operations

  func countDistinct() -> AggregateFunction {
    AggregateFunction(functionName: "count_distinct", args: [self])
  }

  func count() -> AggregateFunction {
    AggregateFunction(functionName: "count", args: [self])
  }

  func sum() -> AggregateFunction {
    AggregateFunction(functionName: "sum", args: [self])
  }

  func average() -> AggregateFunction {
    AggregateFunction(functionName: "average", args: [self])
  }

  func minimum() -> AggregateFunction {
    AggregateFunction(functionName: "minimum", args: [self])
  }

  func maximum() -> AggregateFunction {
    AggregateFunction(functionName: "maximum", args: [self])
  }

  func first() -> AggregateFunction {
    AggregateFunction(functionName: "first", args: [self])
  }

  func last() -> AggregateFunction {
    AggregateFunction(functionName: "last", args: [self])
  }

  func arrayAgg() -> AggregateFunction {
    AggregateFunction(functionName: "array_agg", args: [self])
  }

  func arrayAggDistinct() -> AggregateFunction {
    AggregateFunction(functionName: "array_agg_distinct", args: [self])
  }

  // MARK: - Logical Min/Max

  func logicalMaximum(_ expressions: [Expression]) -> FunctionExpression {
    FunctionExpression(functionName: "maximum", args: [self] + expressions)
  }

  func logicalMaximum(_ values: [Sendable]) -> FunctionExpression {
    let exprs = [self] + values.map { PipelineHelper.sendableToExpr($0) }
    return FunctionExpression(functionName: "maximum", args: exprs)
  }

  func logicalMinimum(_ expressions: [Expression]) -> FunctionExpression {
    FunctionExpression(functionName: "minimum", args: [self] + expressions)
  }

  func logicalMinimum(_ values: [Sendable]) -> FunctionExpression {
    let exprs = [self] + values.map { PipelineHelper.sendableToExpr($0) }
    return FunctionExpression(functionName: "minimum", args: exprs)
  }

  // MARK: - Vector Operations

  func vectorLength() -> FunctionExpression {
    FunctionExpression(functionName: "vector_length", args: [self])
  }

  func cosineDistance(_ expression: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "cosine_distance", args: [self, expression])
  }

  func cosineDistance(_ vector: VectorValue) -> FunctionExpression {
    FunctionExpression(functionName: "cosine_distance", args: [self, Constant(vector)])
  }

  func cosineDistance(_ vector: [Double]) -> FunctionExpression {
    FunctionExpression(
      functionName: "cosine_distance",
      args: [self, Constant(VectorValue(vector))]
    )
  }

  func dotProduct(_ expression: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "dot_product", args: [self, expression])
  }

  func dotProduct(_ vector: VectorValue) -> FunctionExpression {
    FunctionExpression(functionName: "dot_product", args: [self, Constant(vector)])
  }

  func dotProduct(_ vector: [Double]) -> FunctionExpression {
    FunctionExpression(functionName: "dot_product", args: [self, Constant(VectorValue(vector))])
  }

  func euclideanDistance(_ expression: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "euclidean_distance", args: [self, expression])
  }

  func euclideanDistance(_ vector: VectorValue) -> FunctionExpression {
    FunctionExpression(functionName: "euclidean_distance", args: [self, Constant(vector)])
  }

  func euclideanDistance(_ vector: [Double]) -> FunctionExpression {
    FunctionExpression(
      functionName: "euclidean_distance",
      args: [self, Constant(VectorValue(vector))]
    )
  }

  // MARK: - Timestamp Operations

  func unixMicrosToTimestamp() -> FunctionExpression {
    FunctionExpression(functionName: "unix_micros_to_timestamp", args: [self])
  }

  func timestampToUnixMicros() -> FunctionExpression {
    FunctionExpression(functionName: "timestamp_to_unix_micros", args: [self])
  }

  func unixMillisToTimestamp() -> FunctionExpression {
    FunctionExpression(functionName: "unix_millis_to_timestamp", args: [self])
  }

  func timestampToUnixMillis() -> FunctionExpression {
    FunctionExpression(functionName: "timestamp_to_unix_millis", args: [self])
  }

  func unixSecondsToTimestamp() -> FunctionExpression {
    FunctionExpression(functionName: "unix_seconds_to_timestamp", args: [self])
  }

  func timestampToUnixSeconds() -> FunctionExpression {
    FunctionExpression(functionName: "timestamp_to_unix_seconds", args: [self])
  }

  func timestampTruncate(granularity: TimeGranularity) -> FunctionExpression {
    FunctionExpression(
      functionName: "timestamp_trunc",
      args: [self, PipelineHelper.sendableToExpr(granularity.rawValue)]
    )
  }

  func timestampTruncate(granularity: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "timestamp_trunc",
      args: [self, PipelineHelper.sendableToExpr(granularity)]
    )
  }

  func timestampTruncate(granularity: TimeGranularity, timezone: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "timestamp_trunc",
      args: [
        self,
        PipelineHelper.sendableToExpr(granularity.rawValue),
        PipelineHelper.sendableToExpr(timezone),
      ]
    )
  }

  func timestampTruncate(granularity: Sendable, timezone: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "timestamp_trunc",
      args: [
        self,
        PipelineHelper.sendableToExpr(granularity),
        PipelineHelper.sendableToExpr(timezone),
      ]
    )
  }

  func timestampDiff(_ start: Expression, _ unit: TimeUnit) -> FunctionExpression {
    FunctionExpression(
      functionName: "timestamp_diff",
      args: [self, start, PipelineHelper.sendableToExpr(unit)]
    )
  }

  func timestampDiff(_ start: Expression, _ unit: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "timestamp_diff",
      args: [self, start, PipelineHelper.sendableToExpr(unit)]
    )
  }

  func timestampExtract(part: TimePart) -> FunctionExpression {
    FunctionExpression(
      functionName: "timestamp_extract",
      args: [self, PipelineHelper.sendableToExpr(part.rawValue)]
    )
  }

  func timestampExtract(part: TimePart, timezone: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "timestamp_extract",
      args: [
        self,
        PipelineHelper.sendableToExpr(part.rawValue),
        PipelineHelper.sendableToExpr(timezone),
      ]
    )
  }

  func timestampExtract(part: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "timestamp_extract",
      args: [self, PipelineHelper.sendableToExpr(part)]
    )
  }

  func timestampExtract(part: Sendable, timezone: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "timestamp_extract",
      args: [
        self,
        PipelineHelper.sendableToExpr(part),
        PipelineHelper.sendableToExpr(timezone),
      ]
    )
  }

  func timestampAdd(_ amount: Int, _ unit: TimeUnit) -> FunctionExpression {
    FunctionExpression(
      functionName: "timestamp_add",
      args: [self, PipelineHelper.sendableToExpr(unit), PipelineHelper.sendableToExpr(amount)]
    )
  }

  func timestampAdd(amount: Expression, unit: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "timestamp_add",
      args: [self, PipelineHelper.sendableToExpr(unit), amount]
    )
  }

  func timestampSubtract(_ amount: Int, _ unit: TimeUnit) -> FunctionExpression {
    FunctionExpression(
      functionName: "timestamp_subtract",
      args: [self, PipelineHelper.sendableToExpr(unit), PipelineHelper.sendableToExpr(amount)]
    )
  }

  func timestampSubtract(amount: Expression, unit: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "timestamp_subtract",
      args: [self, PipelineHelper.sendableToExpr(unit), amount]
    )
  }

  // MARK: - Document & Path Operations

  func documentId() -> FunctionExpression {
    FunctionExpression(functionName: "document_id", args: [self])
  }

  func collectionId() -> FunctionExpression {
    FunctionExpression(functionName: "collection_id", args: [self])
  }

  func parent() -> FunctionExpression {
    FunctionExpression(functionName: "parent", args: [self])
  }

  // MARK: - Error, Absent, Null & Coalesce Operations

  func ifError(_ catchExpression: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "if_error", args: [self, catchExpression])
  }

  func ifError(_ catchValue: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "if_error",
      args: [self, PipelineHelper.sendableToExpr(catchValue)]
    )
  }

  func ifAbsent(_ defaultValue: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "if_absent",
      args: [self, PipelineHelper.sendableToExpr(defaultValue)]
    )
  }

  func ifNull(_ value: Sendable) -> FunctionExpression {
    FunctionExpression(
      functionName: "if_null",
      args: [self, PipelineHelper.sendableToExpr(value)]
    )
  }

  func ifNull(_ value: Expression) -> FunctionExpression {
    FunctionExpression(functionName: "if_null", args: [self, value])
  }

  func coalesce(_ values: [Expression]) -> FunctionExpression {
    FunctionExpression(functionName: "coalesce", args: [self] + values)
  }

  // MARK: - Sorting

  func ascending() -> Ordering {
    Ordering(expression: self, direction: .ascending)
  }

  func descending() -> Ordering {
    Ordering(expression: self, direction: .descending)
  }

  // MARK: - General Sequence & Type Operations

  func concat(_ values: [Sendable]) -> FunctionExpression {
    let exprs = [self] + values.map { PipelineHelper.sendableToExpr($0) }
    return FunctionExpression(functionName: "concat", args: exprs)
  }

  func type() -> FunctionExpression {
    FunctionExpression(functionName: "type", args: [self])
  }

  func isType(_ type: String) -> BooleanExpression {
    BooleanFunctionExpression(
      functionName: "is_type",
      args: [self, PipelineHelper.sendableToExpr(type)]
    )
  }

  // MARK: - Range Operations

  func between(_ lowerBound: Sendable, _ upperBound: Sendable) -> BooleanExpression {
    between(PipelineHelper.sendableToExpr(lowerBound), PipelineHelper.sendableToExpr(upperBound))
  }

  func between(_ lowerBound: Expression, _ upperBound: Expression) -> BooleanExpression {
    greaterThanOrEqual(lowerBound) && lessThanOrEqual(upperBound)
  }
}
