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

extension Core {
  /// A collection of name-value pairs representing a JSON object.
  ///
  /// This may be decoded from, or encoded to, a `google.protobuf.Struct`
  /// (https://protobuf.dev/reference/protobuf/google.protobuf/#struct).
  public typealias JSONObject = [String: JSONValue]

  /// Represents a value in one of JSON's data types.
  ///
  /// This may be decoded from, or encoded to, a `google.protobuf.Value`
  /// (https://protobuf.dev/reference/protobuf/google.protobuf/#value).
  public enum JSONValue: Sendable, Hashable {
    /// A `null` value.
    case null

    /// A numeric value.
    case number(Double)

    /// A string value.
    case string(String)

    /// A boolean value.
    case bool(Bool)

    /// A JSON object.
    case object(JSONObject)

    /// An array of `JSONValue`s.
    case array([JSONValue])
  }
}

// MARK: - Codable Conformances

extension Core.JSONValue: Decodable {
  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    // Try `Bool` before `Double` to guard against `NSNumber`-backed decoders that coerce
    // booleans to numbers (standard `JSONDecoder` distinguishes them regardless of order).
    if container.decodeNil() {
      self = .null
    } else if let boolValue = try? container.decode(Bool.self) {
      self = .bool(boolValue)
    } else if let numberValue = try? container.decode(Double.self) {
      self = .number(numberValue)
    } else if let stringValue = try? container.decode(String.self) {
      self = .string(stringValue)
    } else if let objectValue = try? container.decode(Core.JSONObject.self) {
      self = .object(objectValue)
    } else if let arrayValue = try? container.decode([Core.JSONValue].self) {
      self = .array(arrayValue)
    } else {
      throw DecodingError.dataCorruptedError(
        in: container,
        debugDescription: "Failed to decode JSON value."
      )
    }
  }
}

extension Core.JSONValue: Encodable {
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null:
      try container.encodeNil()
    case .number(let numberValue):
      // JSON has no representation for NaN or infinity, so fail instead of converting them to
      // `Decimal` below.
      guard numberValue.isFinite else {
        throw EncodingError.invalidValue(
          numberValue,
          EncodingError.Context(
            codingPath: container.codingPath,
            debugDescription: "Unable to encode non-finite floating-point value \(numberValue)."
          )
        )
      }
      // Encode the shortest decimal representation that round-trips (`Double.description`) as a
      // `Decimal` for consistent floating-point serialization across platforms. `Decimal(_:)` is
      // not used because its binary-to-decimal loop is inexact (e.g., `13.846` becomes
      // `13.846000000000002048`, which decodes to a different `Double`). Fall back to `Double`
      // when `Decimal` overflows, underflows, or loses precision (e.g., gradual underflow past
      // `10^-128`).
      if let decimal = Decimal(string: "\(numberValue)"),
        Double(decimal.description) == numberValue
      {
        try container.encode(decimal)
      } else {
        try container.encode(numberValue)
      }
    case .string(let stringValue):
      try container.encode(stringValue)
    case .bool(let boolValue):
      try container.encode(boolValue)
    case .object(let objectValue):
      try container.encode(objectValue)
    case .array(let arrayValue):
      try container.encode(arrayValue)
    }
  }
}
