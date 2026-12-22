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

import FirebaseSQL
import Foundation

/// A JSON value, to compare a response with literals, such as
/// `["name": "A", "tags": ["x"], "description": nil]`, and to send a JSON tree as a body.
enum JSONValue: Equatable, Sendable {
  case null
  case bool(Bool)
  case integer(Int64)
  case number(Double)
  case string(String)
  case array([JSONValue])
  case object([String: JSONValue])

  init(_ value: Int64) {
    self = .integer(value)
  }
}

extension JSONValue: Codable {
  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Int64.self) {
      self = .integer(value)
    } else if let value = try? container.decode(Double.self) {
      self = .number(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([JSONValue].self) {
      self = .array(value)
    } else {
      self = try .object(container.decode([String: JSONValue].self))
    }
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null: try container.encodeNil()
    case let .bool(value): try container.encode(value)
    case let .integer(value): try container.encode(value)
    case let .number(value): try container.encode(value)
    case let .string(value): try container.encode(value)
    case let .array(value): try container.encode(value)
    case let .object(value): try container.encode(value)
    }
  }
}

extension JSONValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral,
  ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByStringLiteral,
  ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
  init(nilLiteral: ()) {
    self = .null
  }

  init(booleanLiteral value: Bool) {
    self = .bool(value)
  }

  init(integerLiteral value: Int64) {
    self = .integer(value)
  }

  init(floatLiteral value: Double) {
    self = .number(value)
  }

  init(stringLiteral value: String) {
    self = .string(value)
  }

  init(arrayLiteral elements: JSONValue...) {
    self = .array(elements)
  }

  init(dictionaryLiteral elements: (String, JSONValue)...) {
    self = .object(Dictionary(uniqueKeysWithValues: elements))
  }
}

extension JSONValue: CustomStringConvertible, CustomDebugStringConvertible {
  var description: String {
    switch self {
    case .null: "null"
    case let .bool(value): "\(value)"
    case let .integer(value): "\(value)"
    case let .number(value): "\(value)"
    case let .string(value): "\"\(value)\""
    case let .array(values): "[\(values.map(\.description).joined(separator: ", "))]"
    case let .object(values): "{\(Self.members(of: values).joined(separator: ", "))}"
    }
  }

  var debugDescription: String {
    description
  }

  /// The members of an object, sorted by key, as `"key": value`.
  private static func members(of object: [String: JSONValue]) -> [String] {
    object.sorted { $0.key < $1.key }.map { "\"\($0.key)\": \($0.value)" }
  }
}

/// The error of a response whose body is not the JSON that a helper expects.
struct UnexpectedBody: Error, CustomStringConvertible {
  let description: String
}

/// Returns the rows of `result` as JSON objects, to compare them with dictionary literals: one
/// dictionary per row of a JSON array, and one for the object of `single()` or `maybeSingle()`. A
/// body that is empty or the JSON `null` gives no row.
func rows<T>(of result: OperationResult<T>) throws -> [[String: JSONValue]] {
  if result.data.isEmpty {
    return []
  }
  switch try JSONDecoder().decode(JSONValue.self, from: result.data) {
  case let .array(values):
    return try values.map { value in
      guard case let .object(row) = value else {
        throw UnexpectedBody(description: "A row is not a JSON object: \(value)")
      }
      return row
    }
  case let .object(row):
    return [row]
  default:
    return []
  }
}

/// Returns the `name` of each row of `result`, in order.
func names<T>(of result: OperationResult<T>) throws -> [JSONValue] {
  try rows(of: result).map { $0["name"] ?? .null }
}

/// Returns the `id` of each row of `result`, in order.
func ids<T>(of result: OperationResult<T>) throws -> [Int64] {
  try rows(of: result).map { row in
    guard case let .integer(id) = row["id"] else {
      throw UnexpectedBody(description: "A row has no integer id: \(JSONValue.object(row))")
    }
    return id
  }
}
