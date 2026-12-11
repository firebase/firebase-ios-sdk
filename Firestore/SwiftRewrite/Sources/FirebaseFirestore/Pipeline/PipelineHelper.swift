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
internal import FirebaseFirestoreObjCInternal
internal import FirestoreCore
import Foundation

/// Deferred validation or unimplemented-stub error recorded during pipeline construction and
/// surfaced when `Pipeline.execute()` is called.
enum PipelineDeferredError: Sendable, Equatable {
  case invalidArgument(String)
  case unimplemented(String)

  var message: String {
    switch self {
    case let .invalidArgument(msg), let .unimplemented(msg):
      return msg
    }
  }

  var isUnimplemented: Bool {
    if case .unimplemented = self {
      return true
    }
    return false
  }

  func toNSError() -> NSError {
    switch self {
    case let .invalidArgument(msg):
      return FirestoreErrorCode.invalidArgument.makeNSError(description: msg)
    case let .unimplemented(msg):
      return FirestoreErrorCode.unimplemented.makeNSError(description: msg)
    }
  }

  static func combine(_ errors: [PipelineDeferredError],
                      separator: String = "\n") -> PipelineDeferredError? {
    guard !errors.isEmpty else {
      return nil
    }
    let combinedMessage = errors.map(\.message).joined(separator: separator)
    if errors.contains(where: \.isUnimplemented) {
      return .unimplemented(combinedMessage)
    }
    return .invalidArgument(combinedMessage)
  }
}

protocol PipelineExpressionConvertible: Sendable {
  var deferredError: PipelineDeferredError? { get }
  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue
}

extension PipelineExpressionConvertible {
  var deferredError: PipelineDeferredError? { nil }
}

protocol PipelineSelectableConvertible: Sendable {
  var alias: String { get }
  var expr: Expression { get }
  var aliasFieldReference: String { get }
}

protocol PipelineWindowFieldConvertible: Sendable {
  var alias: String { get }
  var deferredError: PipelineDeferredError? { get }
  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue
}

protocol PipelineStageNode: Sendable {
  var name: String { get }
  var deferredError: PipelineDeferredError? { get }
  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage]
}

extension PipelineStageNode {
  var deferredError: PipelineDeferredError? { nil }
}

enum PipelineHelper {
  static func ensureLeadingSlash(_ path: String) -> String {
    if path.hasPrefix("/") {
      return path
    }
    return "/\(path)"
  }

  static func deferredError(for expr: Expression) -> PipelineDeferredError? {
    guard let convertible = expr as? any PipelineExpressionConvertible else {
      return nil
    }
    return convertible.deferredError
  }

  static func toPipelineValue(_ expr: Expression,
                              databaseID: DatabaseID) throws -> PipelineValue {
    guard let convertible = expr as? any PipelineExpressionConvertible else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Unsupported expression type: \(Swift.type(of: expr))."
      )
    }
    if let err = convertible.deferredError {
      throw err.toNSError()
    }
    return try convertible.toPipelineValue(databaseID: databaseID)
  }

  static func unwrapOptional(_ value: Any?) -> Any? {
    guard let value else {
      return nil
    }
    if let opt = value as? any _OptionalMarker {
      return unwrapOptional(opt._unwrappedOptional)
    }
    return value
  }

  static func validateLiteralsValue(_ value: Any?, fieldPath: String) -> [String] {
    guard let unwrapped = unwrapOptional(value) else {
      return []
    }
    if let fieldValue = unwrapped as? FieldValue {
      return [
        "Function literals() called with invalid data. \(fieldValue.methodName) can only be used with update() and set() (found in field \(fieldPath))",
      ]
    } else if let dict = unwrapped as? [String: Any] {
      var errors: [String] = []
      for (key, nestedVal) in dict.sorted(by: { $0.key < $1.key }) {
        let nestedPath = fieldPath.isEmpty ? key : "\(fieldPath).\(key)"
        errors.append(contentsOf: validateLiteralsValue(nestedVal, fieldPath: nestedPath))
      }
      return errors
    } else if let arr = unwrapped as? [Any] {
      var errors: [String] = []
      for nestedVal in arr {
        errors.append(contentsOf: validateLiteralsValue(nestedVal, fieldPath: fieldPath))
      }
      return errors
    }
    return []
  }

  static func sendableToExpr(_ value: Any?) -> Expression {
    guard let unwrapped = unwrapOptional(value) else {
      return Constant.nil
    }
    switch unwrapped {
    case let exprValue as Expression:
      return exprValue
    case let dictionaryValue as [String: Any]:
      return map(dictionaryValue)
    case let arrayValue as [Any]:
      return array(arrayValue)
    case let timeUnitValue as TimeUnit:
      return Constant(timeUnitValue.rawValue)
    case let timeGranularityValue as TimeGranularity:
      return Constant(timeGranularityValue.rawValue)
    case let timePartValue as TimePart:
      return Constant(timePartValue.rawValue)
    default:
      return Constant(unwrapped)
    }
  }

  static func selectablesToMap(_ selectables: [Selectable])
    -> ([String: Expression], PipelineDeferredError?) {
    var exprMap: [String: Expression] = [:]
    var errors: [PipelineDeferredError] = []
    for selectable in selectables {
      guard let value = selectable as? any PipelineSelectableConvertible else {
        errors.append(
          .invalidArgument(
            "Unsupported Selectable type: \(Swift.type(of: selectable))."
          )
        )
        continue
      }
      let alias = value.alias
      if let err = deferredError(for: value.expr) {
        errors.append(err)
      }
      if exprMap[alias] != nil {
        errors.append(.invalidArgument("Duplicate alias '\(alias)' found in selectables."))
      }
      exprMap[alias] = value.expr
    }
    if let combined = PipelineDeferredError.combine(errors) {
      return ([:], combined)
    }
    return (exprMap, nil)
  }

  static func windowFieldsToMap(_ fields: [WindowField])
    -> ([String: any PipelineWindowFieldConvertible], PipelineDeferredError?) {
    var fieldMap: [String: any PipelineWindowFieldConvertible] = [:]
    var errors: [PipelineDeferredError] = []
    for field in fields {
      guard let value = field as? any PipelineWindowFieldConvertible else {
        errors.append(
          .invalidArgument(
            "Unsupported WindowField type: \(Swift.type(of: field))."
          )
        )
        continue
      }
      let alias = value.alias
      if let err = value.deferredError {
        errors.append(err)
      }
      if fieldMap[alias] != nil {
        errors.append(.invalidArgument("Duplicate alias '\(alias)' found in fields."))
      }
      fieldMap[alias] = value
    }
    if let combined = PipelineDeferredError.combine(errors) {
      return ([:], combined)
    }
    return (fieldMap, nil)
  }

  static func map(_ elements: [String: Any]) -> FunctionExpression {
    var result: [Expression] = []
    result.reserveCapacity(elements.count * 2)
    for key in elements.keys.sorted() {
      result.append(Constant(key))
      result.append(sendableToExpr(elements[key]))
    }
    return FunctionExpression(functionName: "map", args: result)
  }

  static func array(_ elements: [Any]) -> FunctionExpression {
    let transformedElements = elements.map { sendableToExpr($0) }
    return FunctionExpression(functionName: "array", args: transformedElements)
  }

  static func orderingToPipelineValue(_ ordering: Ordering,
                                      databaseID: DatabaseID) throws -> PipelineValue {
    let exprValue = try toPipelineValue(ordering.expression, databaseID: databaseID)
    return .map([
      RawUTF8Key("direction"): .value(.string(ordering.direction.rawValue)),
      RawUTF8Key("expression"): exprValue,
    ])
  }

  static func rawStageParamError(_ value: Any?) -> PipelineDeferredError? {
    guard let unwrapped = unwrapOptional(value) else {
      return nil
    }
    switch unwrapped {
    case let exprValue as Expression:
      return deferredError(for: exprValue)
    case let agg as AggregateFunction:
      return agg.deferredError
    case let wf as WindowFunction:
      return wf.deferredError
    case let dict as [String: Any]:
      var errors: [PipelineDeferredError] = []
      for key in dict.keys.sorted() {
        if let err = rawStageParamError(dict[key]) {
          errors.append(err)
        }
      }
      return PipelineDeferredError.combine(errors)
    case let arr as [Any]:
      let errors = arr.compactMap { rawStageParamError($0) }
      return PipelineDeferredError.combine(errors)
    default:
      return nil
    }
  }

  static func rawStageParamToPipelineValue(_ value: Any?,
                                           databaseID: DatabaseID) throws -> PipelineValue {
    guard let unwrapped = unwrapOptional(value), !(unwrapped is NSNull) else {
      return .value(.null)
    }
    switch unwrapped {
    case let exprValue as Expression:
      return try toPipelineValue(exprValue, databaseID: databaseID)
    case let agg as AggregateFunction:
      return try agg.toPipelineValue(databaseID: databaseID)
    case let wf as WindowFunction:
      return try wf.toPipelineValue(databaseID: databaseID)
    case let dict as [String: Any]:
      var entries: [RawUTF8Key: PipelineValue] = [:]
      entries.reserveCapacity(dict.count)
      for (key, rawVal) in dict {
        if let agg = unwrapOptional(rawVal) as? AggregateFunction {
          entries[RawUTF8Key(key)] = try agg.toPipelineValue(databaseID: databaseID)
        } else if let wf = unwrapOptional(rawVal) as? WindowFunction {
          entries[RawUTF8Key(key)] = try wf.toPipelineValue(databaseID: databaseID)
        } else {
          entries[RawUTF8Key(key)] = try toPipelineValue(
            sendableToExpr(rawVal),
            databaseID: databaseID
          )
        }
      }
      return .map(entries)
    default:
      return try toPipelineValue(Constant(unwrapped), databaseID: databaseID)
    }
  }

  static func convertNullToNil(_ value: Sendable) -> Sendable? {
    value is NSNull ? nil : value
  }

  /// Converts a `FirestoreValue` to a Swift `Sendable` value suitable for `PipelineResult.data`
  /// and `PipelineResult.get(_:)`.
  ///
  /// Homogeneous primitive arrays and dictionaries are returned as typed `Hashable & Sendable`
  /// collections (`[Bool]`, `[NSNumber]`, `[String]`, `[Data]`, and matching string-keyed maps),
  /// while nested, heterogeneous, and BSON/Timestamp collections are wrapped in immutable
  /// `@unchecked Sendable` `NSArray`/`NSDictionary` subclasses so both `as? [T]` and
  /// `as! [String: AnyHashable?]` casts succeed under Swift 6.
  static func convertToSendable(_ value: FirestoreValue,
                                firestore: Firestore?,
                                serverTimestampBehavior: ServerTimestampBehavior = .none,
                                depth: Int = 0) -> Sendable {
    guard depth <= UserDataConverter.maxNestingDepth else {
      return NSNull()
    }
    switch value {
    case .null:
      return NSNull()
    case let .boolean(b):
      return b
    case let .integer(i):
      return NSNumber(value: i)
    case let .double(d):
      return NSNumber(value: d)
    case let .timestamp(ts):
      return toPublicTimestamp(ts)
    case let .serverTimestamp(localWriteTime, previousValue):
      switch serverTimestampBehavior {
      case .none:
        return NSNull()
      case .estimate:
        return toPublicTimestamp(localWriteTime)
      case .previous:
        if let prev = previousValue {
          return convertToSendable(
            prev,
            firestore: firestore,
            serverTimestampBehavior: .previous,
            depth: depth + 1
          )
        }
        return NSNull()
      }
    case let .string(s):
      return s
    case let .bytes(data):
      return data
    case let .reference(ref):
      if let firestore {
        return DocumentReference(firestore: firestore, key: ref.key)
      }
      return ref.key.canonicalString
    case let .geoPoint(gp):
      return GeoPoint(core: gp)
    case let .vector(vec):
      return VectorValue(core: vec)
    case let .array(arr):
      return convertArrayToSendable(
        arr,
        firestore: firestore,
        serverTimestampBehavior: serverTimestampBehavior,
        depth: depth + 1
      )
    case let .map(map):
      return convertMapToSendable(
        value: value,
        map: map,
        firestore: firestore,
        serverTimestampBehavior: serverTimestampBehavior,
        depth: depth + 1
      )
    }
  }

  private static func isStrictBool(_ value: Sendable) -> Bool {
    if type(of: value) == Bool.self {
      return true
    }
    if let num = value as? NSNumber {
      return CFGetTypeID(num) == CFBooleanGetTypeID()
    }
    return false
  }

  private static func isNumericNSNumber(_ value: Sendable) -> Bool {
    guard type(of: value) != Bool.self, let num = value as? NSNumber else {
      return false
    }
    return CFGetTypeID(num) != CFBooleanGetTypeID()
  }

  private static func convertArrayToSendable(_ arr: [FirestoreValue],
                                             firestore: Firestore?,
                                             serverTimestampBehavior: ServerTimestampBehavior,
                                             depth: Int) -> Sendable {
    if arr.isEmpty {
      return [NSNumber]()
    }
    let converted = arr.map {
      convertToSendable(
        $0,
        firestore: firestore,
        serverTimestampBehavior: serverTimestampBehavior,
        depth: depth
      )
    }
    if converted.allSatisfy(isStrictBool) {
      return converted.compactMap { $0 as? Bool }
    }
    if converted.allSatisfy(isNumericNSNumber) {
      return converted.compactMap { $0 as? NSNumber }
    }
    if converted.allSatisfy({ $0 is String }) {
      return converted.compactMap { $0 as? String }
    }
    if converted.allSatisfy({ $0 is Data }) {
      return converted.compactMap { $0 as? Data }
    }
    return _FSTMakeSendableArray(converted)
  }

  private static func convertMapToSendable(value: FirestoreValue,
                                           map: [RawUTF8Key: FirestoreValue],
                                           firestore: Firestore?,
                                           serverTimestampBehavior: ServerTimestampBehavior,
                                           depth: Int) -> Sendable {
    switch value.mapType {
    case .minKey:
      return MinKey.shared
    case .maxKey:
      return MaxKey.shared
    case .int32:
      return Int32Value(value.int32Value ?? 0)
    case .decimal128:
      return Decimal128Value(value.decimal128String ?? "")
    case .bsonObjectId:
      return BSONObjectId(value.bsonObjectIdValue ?? "")
    case .bsonTimestamp:
      let ts = value.bsonTimestampValue ?? (0, 0)
      return BSONTimestamp(seconds: ts.seconds, increment: ts.increment)
    case .regex:
      let rx = value.regexValue ?? ("", "")
      return RegexValue(pattern: rx.pattern, options: rx.options)
    case .bsonBinary:
      let bin = value.bsonBinaryValue ?? (0, Data())
      return Blob(bsonBinary: bin.payload, subtype: bin.subtype)
    case .vector:
      if case let .array(elems) = map[RawUTF8Key("value")] {
        let doubles = elems.compactMap { elem -> Double? in
          switch elem {
          case let .double(d): return d
          case let .integer(i): return Double(i)
          default: return nil
          }
        }
        return VectorValue(doubles)
      }
      return VectorValue([])
    case .serverTimestamp:
      if case let .timestamp(localTime) = map[RawUTF8Key("__local_write_time__")] {
        return convertToSendable(
          .serverTimestamp(
            localWriteTime: localTime,
            previousValue: map[RawUTF8Key("__previous_value__")]
          ),
          firestore: firestore,
          serverTimestampBehavior: serverTimestampBehavior,
          depth: depth
        )
      }
      return NSNull()
    case .normal, .internalMax:
      if map.isEmpty {
        return [String: NSNumber]()
      }
      var converted: [String: Sendable] = [:]
      converted.reserveCapacity(map.count)
      for (k, v) in map {
        converted[k.rawValue] = convertToSendable(
          v,
          firestore: firestore,
          serverTimestampBehavior: serverTimestampBehavior,
          depth: depth
        )
      }
      if converted.values.allSatisfy(isStrictBool) {
        return converted.compactMapValues { $0 as? Bool }
      }
      if converted.values.allSatisfy(isNumericNSNumber) {
        return converted.compactMapValues { $0 as? NSNumber }
      }
      if converted.values.allSatisfy({ $0 is String }) {
        return converted.compactMapValues { $0 as? String }
      }
      if converted.values.allSatisfy({ $0 is Data }) {
        return converted.compactMapValues { $0 as? Data }
      }
      return _FSTMakeSendableDictionary(converted)
    }
  }
}
