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

@Suite("Schema Tests")
struct SchemaTests {
  private let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return encoder
  }()

  @Test
  func encodeNestedObjectSchema() throws {
    let schema = Shared.Schema {
      $0.type = .object
      $0.properties = [
        "name": Shared.Schema { $0.type = .string },
        "tags": Shared.Schema {
          $0.type = .array
          $0.items = Shared.Schema { $0.type = .string }
          $0.minItems = 1
        },
      ]
      $0.required = ["name"]
      $0.propertyOrdering = ["name", "tags"]
    }

    let json = try #require(String(data: encoder.encode(schema), encoding: .utf8))

    #expect(
      json == """
        {"properties":{"name":{"type":"STRING"},"tags":{"items":{"type":"STRING"},\
        "minItems":1,"type":"ARRAY"}},"propertyOrdering":["name","tags"],\
        "required":["name"],"type":"OBJECT"}
        """
    )
  }

  @Test
  func decodeRecursiveSchema() throws {
    let json = """
      {
        "type": "ARRAY",
        "items": {
          "type": "OBJECT",
          "nullable": true,
          "properties": {
            "score": {"type": "NUMBER", "minimum": 0, "maximum": 1},
            "kind": {"type": "STRING", "format": "enum", "enum": ["A", "B"]}
          },
          "anyOf": [{"type": "STRING"}, {"type": "INTEGER"}]
        }
      }
      """

    let schema = try JSONDecoder().decode(Shared.Schema.self, from: Data(json.utf8))

    #expect(schema.type == .array)
    let items = try #require(schema.items)
    #expect(items.type == .object)
    #expect(items.nullable == true)
    #expect(items.properties?["score"]?.minimum == 0)
    #expect(items.properties?["score"]?.maximum == 1)
    #expect(items.properties?["kind"]?.enum == ["A", "B"])
    #expect(items.anyOf?.map(\.type) == [.string, .integer])
  }

  @Test
  func itemsIsSettableAndClearable() {
    var schema = Shared.Schema { $0.type = .array }

    schema.items = Shared.Schema { $0.type = .boolean }
    #expect(schema.items?.type == .boolean)

    schema.items = nil
    #expect(schema.items == nil)
  }

  @Test
  func allPropertiesEncodeAndDecode() throws {
    let schema = Shared.Schema {
      $0.additionalProperties = .bool(false)
      $0.anyOf = [Shared.Schema { $0.type = .string }]
      $0.default = .string("default")
      $0.defs = ["Pet": Shared.Schema { $0.type = .object }]
      $0.description = "description"
      $0.enum = ["A", "B"]
      $0.example = .number(1)
      $0.format = "enum"
      $0.items = Shared.Schema { $0.type = .integer }
      $0.maxItems = 2
      $0.maxLength = 3
      $0.maxProperties = 4
      $0.maximum = 5.5
      $0.minItems = 6
      $0.minLength = 7
      $0.minProperties = 8
      $0.minimum = 9.5
      $0.nullable = true
      $0.pattern = "^[a-z]+$"
      $0.properties = ["name": Shared.Schema { $0.type = .string }]
      $0.propertyOrdering = ["name"]
      $0.ref = "#/defs/Pet"
      $0.required = ["name"]
      $0.title = "title"
      $0.type = .object
    }
    let storedPropertyCount = Mirror(reflecting: schema).children.count
    let expectedKeys: Set<String> = [
      "additionalProperties", "anyOf", "default", "defs", "description", "enum", "example",
      "format", "items", "maxItems", "maxLength", "maxProperties", "maximum", "minItems",
      "minLength", "minProperties", "minimum", "nullable", "pattern", "properties",
      "propertyOrdering", "ref", "required", "title", "type",
    ]

    let data = try encoder.encode(schema)
    let decoded = try JSONDecoder().decode(Shared.Schema.self, from: data)
    let encodedKeys = Set(try JSONDecoder().decode(Core.JSONObject.self, from: data).keys)

    #expect(decoded == schema)
    #expect(encodedKeys.count == storedPropertyCount)
    #expect(encodedKeys == expectedKeys)
  }

  @Test
  func explicitNullValuesEncodeAndDecode() throws {
    let schema = Shared.Schema {
      $0.additionalProperties = .null
      $0.default = .null
      $0.example = .null
      $0.nullable = true
    }

    let data = try encoder.encode(schema)
    let json = String(decoding: data, as: UTF8.self)
    let decoded = try JSONDecoder().decode(Shared.Schema.self, from: data)
    let absent = try JSONDecoder().decode(
      Shared.Schema.self, from: Data(#"{"nullable":true}"#.utf8)
    )

    #expect(
      json == #"{"additionalProperties":null,"default":null,"example":null,"nullable":true}"#
    )
    #expect(decoded == schema)
    #expect(absent.additionalProperties == nil)
    #expect(absent.default == nil)
    #expect(absent.example == nil)
  }

  @Test
  func decodeUnrecognizedDataType() throws {
    let schema = try JSONDecoder().decode(
      Shared.Schema.self, from: Data(#"{"type":"FUTURE_TYPE"}"#.utf8)
    )

    #expect(schema.type == .unrecognized("FUTURE_TYPE"))
  }
}
