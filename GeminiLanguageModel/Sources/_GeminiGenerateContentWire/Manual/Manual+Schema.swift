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

// This file is hand-written because `Schema` is self-recursive (`items`, `properties`, `anyOf` and
// `defs`), which GeminiLanguageModel/scripts/typegen rejects for value types. It is listed in
// `manualOverrideSchemas` in the typegen overrides; keep its properties in sync with the `Schema`
// definitions in the API specification.
//
// Deviation from the generated mapping:
// - The `int64` bounds (`minItems`, `maxLength`, ...) are `Int` rather than `String`, and are
//   encoded and decoded as JSON numbers rather than proto3 `int64` strings; the backend accepts
//   both and numbers are less surprising for a schema definition (`Schema` is request-only).

import Foundation

extension Shared {
  /// The `Schema` object allows the definition of input and output data types. These types can be
  /// objects, but also primitives and arrays. Represents a select subset of an [OpenAPI 3.0 schema
  /// object](https://spec.openapis.org/oas/v3.0.3#schema).
  public struct Schema: Codable, Sendable, Equatable, Hashable, Buildable {
    /// Can either be a boolean or an object; controls the presence of additional properties.
    ///
    /// > Important: This property is not supported in the Gemini Developer API.
    public var additionalProperties: Core.JSONValue?

    /// The value should be validated against any (one or more) of the subschemas in the list.
    public var anyOf: [Schema]?

    /// Default value of the data.
    public var `default`: Core.JSONValue?

    /// A map of definitions for use by `ref`. Only allowed at the root of the schema.
    ///
    /// > Important: This property is not supported in the Gemini Developer API.
    public var defs: [String: Schema]?

    /// A brief description of the parameter. This could contain examples of use. Parameter
    /// description may be formatted as Markdown.
    public var description: String?

    /// Possible values of the element of primitive type with enum format. Examples: 1. We can
    /// define direction as : `{type:STRING, format:enum, enum:["EAST", "NORTH", "SOUTH", "WEST"]}`
    /// 2. We can define apartment number as :
    /// `{type:INTEGER, format:enum, enum:["101", "201", "301"]}`
    public var `enum`: [String]?

    /// Example of the object. Will only be populated when the object is the root.
    public var example: Core.JSONValue?

    /// The format of the data. Supported formats: for NUMBER type: "float", "double" for INTEGER
    /// type: "int32", "int64" for STRING type: "email", "byte", etc
    public var format: String?

    /// Schema of the elements of `Type.ARRAY`.
    public var items: Schema? {
      get { itemsStorage?.first }
      set { itemsStorage = newValue.map { [$0] } }
    }

    /// Maximum number of the elements for `Type.ARRAY`.
    public var maxItems: Int?

    /// Maximum length of the `Type.STRING`.
    public var maxLength: Int?

    /// Maximum number of the properties for `Type.OBJECT`.
    public var maxProperties: Int?

    /// Maximum value of the `Type.INTEGER` and `Type.NUMBER`.
    public var maximum: Double?

    /// Minimum number of the elements for `Type.ARRAY`.
    public var minItems: Int?

    /// Minimum length of the `Type.STRING`.
    public var minLength: Int?

    /// Minimum number of the properties for `Type.OBJECT`.
    public var minProperties: Int?

    /// Minimum value of the `Type.INTEGER` and `Type.NUMBER`.
    public var minimum: Double?

    /// Indicates if the value may be null.
    public var nullable: Bool?

    /// Pattern of the `Type.STRING` to restrict a string to a regular expression.
    public var pattern: String?

    /// Properties of `Type.OBJECT`.
    public var properties: [String: Schema]?

    /// The order of the properties. Not a standard field in open api spec. Only used to support the
    /// order of the properties.
    public var propertyOrdering: [String]?

    /// Allows indirect references between schema nodes. The value should be a valid reference to a
    /// child of the root `defs`. For example, the following schema defines a reference to a schema
    /// node named "Pet":
    /// `{type: object, properties: {pet: {ref: "#/defs/Pet"}}, defs: {Pet: {type: object, properties: {name: {type: string}}}}}`.
    /// The value of the "pet" property is a reference to the schema node named "Pet". See details
    /// in https://json-schema.org/understanding-json-schema/structuring
    ///
    /// > Important: This property is not supported in the Gemini Developer API.
    public var ref: String?

    /// Required properties of `Type.OBJECT`.
    public var required: [String]?

    /// The title of the Schema.
    public var title: String?

    /// The type of the data.
    public var type: Shared.DataType?

    /// Backing storage for `items`; an array provides the indirection a self-referential value type
    /// requires.
    private var itemsStorage: [Schema]?

    /// Initializes a new `Schema`.
    public init() {}

    enum CodingKeys: String, CodingKey {
      case additionalProperties
      case anyOf
      case `default`
      case defs
      case description
      case `enum`
      case example
      case format
      case items
      case maxItems
      case maxLength
      case maxProperties
      case maximum
      case minItems
      case minLength
      case minProperties
      case minimum
      case nullable
      case pattern
      case properties
      case propertyOrdering
      case ref
      case required
      case title
      case type
    }

    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      additionalProperties = try Self.decodeJSONValueIfPresent(
        from: container, forKey: .additionalProperties
      )
      anyOf = try container.decodeIfPresent([Schema].self, forKey: .anyOf)
      `default` = try Self.decodeJSONValueIfPresent(from: container, forKey: .default)
      defs = try container.decodeIfPresent([String: Schema].self, forKey: .defs)
      description = try container.decodeIfPresent(String.self, forKey: .description)
      `enum` = try container.decodeIfPresent([String].self, forKey: .enum)
      example = try Self.decodeJSONValueIfPresent(from: container, forKey: .example)
      format = try container.decodeIfPresent(String.self, forKey: .format)
      itemsStorage = try container.decodeIfPresent(Schema.self, forKey: .items).map { [$0] }
      maxItems = try container.decodeIfPresent(Int.self, forKey: .maxItems)
      maxLength = try container.decodeIfPresent(Int.self, forKey: .maxLength)
      maxProperties = try container.decodeIfPresent(Int.self, forKey: .maxProperties)
      maximum = try container.decodeIfPresent(Double.self, forKey: .maximum)
      minItems = try container.decodeIfPresent(Int.self, forKey: .minItems)
      minLength = try container.decodeIfPresent(Int.self, forKey: .minLength)
      minProperties = try container.decodeIfPresent(Int.self, forKey: .minProperties)
      minimum = try container.decodeIfPresent(Double.self, forKey: .minimum)
      nullable = try container.decodeIfPresent(Bool.self, forKey: .nullable)
      pattern = try container.decodeIfPresent(String.self, forKey: .pattern)
      properties = try container.decodeIfPresent([String: Schema].self, forKey: .properties)
      propertyOrdering = try container.decodeIfPresent([String].self, forKey: .propertyOrdering)
      ref = try container.decodeIfPresent(String.self, forKey: .ref)
      required = try container.decodeIfPresent([String].self, forKey: .required)
      title = try container.decodeIfPresent(String.self, forKey: .title)
      type = try container.decodeIfPresent(Shared.DataType.self, forKey: .type)
    }

    public func encode(to encoder: any Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encodeIfPresent(additionalProperties, forKey: .additionalProperties)
      try container.encodeIfPresent(anyOf, forKey: .anyOf)
      try container.encodeIfPresent(`default`, forKey: .default)
      try container.encodeIfPresent(defs, forKey: .defs)
      try container.encodeIfPresent(description, forKey: .description)
      try container.encodeIfPresent(`enum`, forKey: .enum)
      try container.encodeIfPresent(example, forKey: .example)
      try container.encodeIfPresent(format, forKey: .format)
      try container.encodeIfPresent(items, forKey: .items)
      try container.encodeIfPresent(maxItems, forKey: .maxItems)
      try container.encodeIfPresent(maxLength, forKey: .maxLength)
      try container.encodeIfPresent(maxProperties, forKey: .maxProperties)
      try container.encodeIfPresent(maximum, forKey: .maximum)
      try container.encodeIfPresent(minItems, forKey: .minItems)
      try container.encodeIfPresent(minLength, forKey: .minLength)
      try container.encodeIfPresent(minProperties, forKey: .minProperties)
      try container.encodeIfPresent(minimum, forKey: .minimum)
      try container.encodeIfPresent(nullable, forKey: .nullable)
      try container.encodeIfPresent(pattern, forKey: .pattern)
      try container.encodeIfPresent(properties, forKey: .properties)
      try container.encodeIfPresent(propertyOrdering, forKey: .propertyOrdering)
      try container.encodeIfPresent(ref, forKey: .ref)
      try container.encodeIfPresent(required, forKey: .required)
      try container.encodeIfPresent(title, forKey: .title)
      try container.encodeIfPresent(type, forKey: .type)
    }

    private static func decodeJSONValueIfPresent(
      from container: KeyedDecodingContainer<CodingKeys>,
      forKey key: CodingKeys
    ) throws -> Core.JSONValue? {
      guard container.contains(key) else { return nil }
      if try container.decodeNil(forKey: key) {
        return .null
      }
      return try container.decode(Core.JSONValue.self, forKey: key)
    }
  }
}
