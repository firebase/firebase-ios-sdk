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
import Testing
@_spi(GeminiWireTypes) import _GeminiGenerateContentWire

@Suite("JSONValue Tests")
struct JSONValueTests {
  @Test
  func allValueTypesEncodeAndDecode() throws {
    let value: Core.JSONValue = .object([
      "null": .null,
      "true": .bool(true),
      "false": .bool(false),
      "string": .string("hello"),
      "number": .number(42),
      "array": .array([.null, .bool(true), .number(1), .string("item")]),
      "nested": .object(["key": .string("value")]),
    ])

    let data = try JSONEncoder().encode(value)
    let decoded = try JSONDecoder().decode(Core.JSONValue.self, from: data)

    #expect(decoded == value)
  }

  @Test(arguments: [
    ("true", Core.JSONValue.bool(true)),
    ("false", Core.JSONValue.bool(false)),
    ("1", Core.JSONValue.number(1)),
    ("0", Core.JSONValue.number(0)),
    ("null", Core.JSONValue.null),
  ])
  func booleansNumbersAndNullDecodeDistinctly(json: String, expected: Core.JSONValue) throws {
    let decoded = try JSONDecoder().decode(Core.JSONValue.self, from: Data(json.utf8))

    #expect(decoded == expected)
  }

  @Test
  func finiteNumbersEncodeAndDecode() throws {
    let value: Core.JSONValue = .object([
      "int": .number(42),
      "float": .number(3.14159),
      "negative": .number(-0.5),
      "zero": .number(0),
    ])

    let data = try JSONEncoder().encode(value)
    let decoded = try JSONDecoder().decode(Core.JSONValue.self, from: data)

    #expect(decoded == value)
  }

  @Test(arguments: [
    (1e-7, "0.0000001"),
    (1e21, "1000000000000000000000"),
    (13.846, "13.846"),
    (42, "42"),
  ])
  func numbersEncodeAsPlainDecimalText(number: Double, expected: String) throws {
    let data = try JSONEncoder().encode(Core.JSONValue.number(number))

    #expect(String(decoding: data, as: UTF8.self) == expected)
  }

  @Test(arguments: [
    3.133, 13.846, 123456.789, 1e150, -1e150, 1e200, -1e200, 1e-110, -1e-110,
    1.2345678901234567e-113, 1e-200, Double.greatestFiniteMagnitude,
    -Double.greatestFiniteMagnitude, Double.leastNormalMagnitude, Double.leastNonzeroMagnitude,
  ])
  func decimalAndExtremeFiniteNumbersEncodeAndDecode(number: Double) throws {
    let value = Core.JSONValue.number(number)

    let data = try JSONEncoder().encode(value)
    let decoded = try JSONDecoder().decode(Core.JSONValue.self, from: data)

    #expect(decoded == value)
  }

  @Test(arguments: [Double.nan, Double.infinity, -Double.infinity])
  func nonFiniteNumbersThrowEncodingError(nonFinite: Double) {
    let value = Core.JSONValue.number(nonFinite)

    let error = #expect(throws: EncodingError.self) {
      try JSONEncoder().encode(value)
    }

    guard case .invalidValue(_, let context) = error else {
      Issue.record("Expected EncodingError.invalidValue, got \(String(describing: error))")
      return
    }
    #expect(context.codingPath.isEmpty)
  }

  @Test
  func nestedNonFiniteNumberThrowsEncodingError() {
    let value: Core.JSONValue = .object(["values": .array([.number(1), .number(.nan)])])

    let error = #expect(throws: EncodingError.self) {
      try JSONEncoder().encode(value)
    }

    guard case .invalidValue(_, let context) = error else {
      Issue.record("Expected EncodingError.invalidValue, got \(String(describing: error))")
      return
    }
    #expect(context.codingPath.count == 2)
    #expect(context.codingPath.first?.stringValue == "values")
    #expect(context.codingPath.last?.intValue == 1)
  }
}
