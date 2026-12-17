# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

from __future__ import annotations

import contextlib
import io
from typing import Any
import unittest

from swift_typegen import config as config_lib
from swift_typegen import models
from swift_typegen import processor


def process(
    resolved: dict[str, Any],
    namespace: str = "",
    config: config_lib.GeneratorConfig | None = None,
) -> list[models.SwiftType]:
  """Processes schemas with an empty (or given) configuration."""
  return processor.SchemaProcessor(
      config or config_lib.GeneratorConfig()
  ).process(resolved, namespace)


class TestSchemaProcessor(unittest.TestCase):

  def test_schema_processor_isolated_context(self):
    config = config_lib.GeneratorConfig(
        excluded_properties={"Candidate": {"groundingMetadata"}},
        excluded_schemas={"ExcludedType"},
    )
    schemas = {
        "Candidate": {
            "type": "object",
            "properties": {
                "groundingMetadata": {"type": "string"},
                "includedProp": {"type": "string"},
                "badRef": {"$ref": "#/components/schemas/ExcludedType"},
            },
        }
    }
    swift_types = process(schemas, config=config)
    self.assertEqual(len(swift_types), 1)
    prop_names = [p.swift_name for p in swift_types[0].properties]
    self.assertEqual(prop_names, ["includedProp"])

  def test_strip_enum_prefix(self):
    cases = [
        "MEDIA_RESOLUTION_LOW",
        "MEDIA_RESOLUTION_MEDIUM",
        "MEDIA_RESOLUTION_HIGH",
    ]
    prefix, filtered = processor.strip_enum_prefix(cases)
    self.assertEqual(prefix, "MEDIA_RESOLUTION_")
    self.assertEqual(filtered, cases)

    cases = ["low", "medium", "high"]
    prefix, filtered = processor.strip_enum_prefix(cases)
    self.assertEqual(prefix, "")
    self.assertEqual(filtered, cases)

  def test_strip_enum_prefix_ignores_lowercase_sentinels(self):
    prefix, filtered = processor.strip_enum_prefix(
        ["unknown", "mode_fast", "mode_slow"]
    )
    self.assertEqual(prefix, "mode_")
    self.assertEqual(filtered, ["mode_fast", "mode_slow"])

  def test_is_sentinel_case(self):
    for value in (
        "UNSPECIFIED",
        "unknown",
        "MODE_UNSPECIFIED",
        "x_unknown",
    ):
      with self.subTest(value=value):
        self.assertTrue(processor.is_sentinel_case(value))
    for value in ("UNSPECIFIED_MODE", "KNOWN", "FAST"):
      with self.subTest(value=value):
        self.assertFalse(processor.is_sentinel_case(value))

  def test_dotted_namespace_nesting(self):
    schema_data = {
        "type": "object",
        "properties": {"level": {"type": "string"}},
    }
    resolved = {"Part.MediaResolution": schema_data}
    swift_types = process(resolved, "GeminiDataModels")
    self.assertEqual(len(swift_types), 1)
    st = swift_types[0]
    self.assertEqual(st.name, "MediaResolution")
    self.assertEqual(st.namespace, "GeminiDataModels.Part")
    self.assertEqual(st.kind, "struct")

  def test_firebase_flat_namespace_nesting(self):
    schema_data = {
        "type": "object",
        "properties": {"level": {"type": "string"}},
    }
    resolved = {
        "Candidate": {
            "type": "object",
            "properties": {"index": {"type": "integer"}},
        },
        "Part.MediaResolution": schema_data,
    }
    swift_types = process(resolved, "")
    self.assertEqual(len(swift_types), 2)
    top_level = next(t for t in swift_types if t.name == "Candidate")
    self.assertEqual(top_level.namespace, "")

    nested = next(t for t in swift_types if t.name == "MediaResolution")
    self.assertEqual(nested.namespace, "Part")

  def test_auto_exclusion_of_properties(self):
    config = config_lib.GeneratorConfig(
        excluded_schemas={"DynamicRetrievalConfig"}
    )
    schema_data = {
        "type": "object",
        "properties": {
            "dynamicRetrievalConfig": {
                "$ref": "#/components/schemas/DynamicRetrievalConfig"
            },
            "otherProp": {"type": "string"},
        },
    }
    resolved = {"GoogleSearchRetrieval": schema_data}
    swift_types = process(resolved, "GeminiDataModels", config=config)
    self.assertEqual(len(swift_types), 1)
    st = swift_types[0]
    self.assertEqual(len(st.properties), 1)
    self.assertEqual(st.properties[0].swift_name, "otherProp")

  def test_standalone_top_level_enum_generation(self):
    schema_data = {
        "type": "string",
        "enum": ["unspecified", "standard", "flex"],
        "enumDescriptions": ["Default", "Standard", "Flexible"],
    }
    resolved = {"ServiceTier": schema_data}
    swift_types = process(resolved, "GeminiDataModels")
    self.assertEqual(len(swift_types), 1)
    st = swift_types[0]
    self.assertEqual(st.name, "ServiceTier")
    self.assertEqual(st.kind, "enum")
    self.assertEqual(len(st.cases), 2)
    self.assertEqual(st.cases[0].swift_name, "standard")
    self.assertEqual(st.cases[0].description, "Standard")

  def test_nullable_types_parsing(self):
    schema_data = {
        "type": "object",
        "properties": {"foo": {"type": ["string", "null"]}},
    }
    resolved = {"Parent": schema_data}
    swift_types = process(resolved, "GeminiDataModels")
    self.assertEqual(len(swift_types), 1)
    st = swift_types[0]
    self.assertEqual(len(st.properties), 1)
    prop = st.properties[0]
    self.assertEqual(prop.swift_type, "String")
    self.assertFalse(prop.is_required)

  def test_properties_sorted_alphabetically_in_generated_struct(self):
    schema_data = {
        "type": "object",
        "properties": {
            "zebra": {"type": "string"},
            "apple": {"type": "string"},
            "mango": {"type": "string"},
        },
    }
    resolved = {"Fruits": schema_data}
    swift_types = process(resolved, "GeminiDataModels")
    prop_names = [p.swift_name for p in swift_types[0].properties]
    self.assertEqual(prop_names, ["apple", "mango", "zebra"])

  def test_byte_format_mapping(self):
    prop_data = {"type": "string", "format": "byte"}
    self.assertEqual(processor.get_primitive_type(prop_data), "Data")

  def test_google_duration_format_mapping(self):
    prop_data = {"type": "string", "format": "google-duration"}
    self.assertEqual(processor.get_primitive_type(prop_data), "TimeSpan")

  def test_other_string_formats_map_to_string(self):
    for fmt in ("google-datetime", "date-time", "int64", None):
      with self.subTest(fmt=fmt):
        prop_data = {"type": "string", "format": fmt}
        self.assertEqual(processor.get_primitive_type(prop_data), "String")

  def test_property_type_override_replaces_primitive_mapping(self):
    config = config_lib.GeneratorConfig(
        property_type_overrides={"Part.thoughtSignature": "String"}
    )
    byte_prop = {"type": "string", "format": "byte"}
    resolved = {
        "Part": {
            "type": "object",
            "properties": {
                "data": byte_prop,
                "thoughtSignature": byte_prop,
            },
        },
        "Other": {
            "type": "object",
            "properties": {"thoughtSignature": byte_prop},
        },
    }
    swift_types = {t.name: t for t in process(resolved, config=config)}
    part_types = {
        p.swift_name: p.swift_type for p in swift_types["Part"].properties
    }
    self.assertEqual(part_types, {"data": "Data", "thoughtSignature": "String"})
    self.assertEqual(swift_types["Other"].properties[0].swift_type, "Data")

  def test_property_enum_becomes_nested_enum(self):
    resolved = {
        "SafetySetting": {
            "type": "object",
            "properties": {
                "threshold": {
                    "type": "string",
                    "enum": [
                        "HARM_BLOCK_THRESHOLD_UNSPECIFIED",
                        "BLOCK_LOW_AND_ABOVE",
                        "BLOCK_NONE",
                    ],
                    "enumDescriptions": [
                        "Unspecified.",
                        "Optional. Block low and above.",
                        "Block none.",
                    ],
                    "enumDeprecated": [False, False, True],
                }
            },
        }
    }
    swift_types = process(resolved)
    enum_type = next(t for t in swift_types if t.kind == "enum")
    self.assertEqual(enum_type.name, "Threshold")
    self.assertEqual(enum_type.namespace, "SafetySetting")
    # The shared "BLOCK_" prefix (ignoring the UNSPECIFIED sentinel) is
    # stripped from case names.
    self.assertEqual(
        [(c.swift_name, c.raw_value) for c in enum_type.cases],
        [("lowAndAbove", "BLOCK_LOW_AND_ABOVE"), ("none", "BLOCK_NONE")],
    )
    self.assertEqual(enum_type.cases[0].description, "Block low and above.")
    self.assertEqual([c.is_deprecated for c in enum_type.cases], [False, True])
    struct_type = next(t for t in swift_types if t.kind == "struct")
    self.assertEqual(struct_type.properties[0].swift_type, "Threshold")

  def test_array_items_enum_becomes_nested_singular_enum(self):
    resolved = {
        "DocumentMetadata": {
            "type": "object",
            "properties": {
                "contentLayers": {
                    "type": "array",
                    "description": "Optional. Content layers to return.",
                    "items": {
                        "type": "string",
                        "enum": [
                            "CONTENT_LAYER_UNSPECIFIED",
                            "PAGE_IMAGE",
                            "PAGE_TEXT",
                        ],
                        "enumDescriptions": [
                            "Default value.",
                            "Rendered page images.",
                            "Extracted page text.",
                        ],
                        "enumDeprecated": [False, False, True],
                        "x-gl-developer-enum": [
                            "CONTENT_LAYER_UNSPECIFIED",
                            "PAGE_IMAGE",
                            "PAGE_TEXT",
                        ],
                        "x-ai-enterprise-enum": [
                            "CONTENT_LAYER_UNSPECIFIED",
                            "PAGE_IMAGE",
                        ],
                    },
                }
            },
        }
    }
    swift_types = process(resolved, namespace="Shared")
    enum_type = next(t for t in swift_types if t.kind == "enum")
    self.assertEqual(enum_type.name, "ContentLayer")
    self.assertEqual(enum_type.namespace, "Shared.DocumentMetadata")
    self.assertEqual(enum_type.description, "Content layers to return.")
    self.assertEqual(
        [(c.swift_name, c.raw_value) for c in enum_type.cases],
        [("image", "PAGE_IMAGE"), ("text", "PAGE_TEXT")],
    )
    self.assertEqual(enum_type.cases[0].description, "Rendered page images.")
    self.assertEqual(
        enum_type.cases[1].description,
        "Extracted page text.\n\n> Important: This case is not supported in"
        " the Gemini Enterprise Agent Platform.",
    )
    self.assertEqual([c.is_deprecated for c in enum_type.cases], [False, True])
    struct_type = next(t for t in swift_types if t.kind == "struct")
    self.assertEqual(struct_type.properties[0].swift_type, "[ContentLayer]")

  def test_property_type_override_skips_nested_array_enum(self):
    config = config_lib.GeneratorConfig(
        property_type_overrides={"DocumentMetadata.contentLayers": "[String]"}
    )
    resolved = {
        "DocumentMetadata": {
            "type": "object",
            "properties": {
                "contentLayers": {
                    "type": "array",
                    "items": {
                        "type": "string",
                        "enum": ["PAGE_IMAGE", "PAGE_TEXT"],
                    },
                }
            },
        }
    }
    swift_types = process(resolved, config=config)
    self.assertEqual([t.kind for t in swift_types], ["struct"])
    self.assertEqual(swift_types[0].properties[0].swift_type, "[String]")

  def test_single_value_enum_becomes_constant_without_nested_enum(self):
    resolved = {
        "Schema": {
            "type": "object",
            "properties": {
                "kind": {"type": "string", "enum": ["OBJECT"]},
            },
        }
    }
    swift_types = process(resolved)
    self.assertEqual([t.kind for t in swift_types], ["struct"])
    prop = swift_types[0].properties[0]
    self.assertTrue(prop.is_const)
    self.assertEqual(prop.swift_type, "String")
    self.assertEqual(prop.const_value, '"OBJECT"')

  def test_const_property_maps_value_type(self):
    resolved = {
        "Flags": {
            "type": "object",
            "properties": {
                "enabled": {"type": "boolean", "const": True},
                "version": {"type": "integer", "const": 2},
            },
        }
    }
    props = {
        p.swift_name: (p.swift_type, p.const_value)
        for p in process(resolved)[0].properties
    }
    self.assertEqual(
        props, {"enabled": ("Bool", "true"), "version": ("Int", "2")}
    )

  def test_merged_enum_cases_document_backend_availability(self):
    resolved = {
        "HarmCategory": {
            "type": "string",
            "enum": [
                "HARM_CATEGORY_UNSPECIFIED",
                "HARM_CATEGORY_HATE_SPEECH",
                "HARM_CATEGORY_DEROGATORY",
                "HARM_CATEGORY_IMAGE_HATE",
            ],
            "enumDescriptions": ["Unused.", "Hate.", "Derogatory.", ""],
            "x-gl-developer-enum": [
                "HARM_CATEGORY_UNSPECIFIED",
                "HARM_CATEGORY_HATE_SPEECH",
                "HARM_CATEGORY_DEROGATORY",
            ],
            "x-ai-enterprise-enum": [
                "HARM_CATEGORY_UNSPECIFIED",
                "HARM_CATEGORY_HATE_SPEECH",
                "HARM_CATEGORY_IMAGE_HATE",
            ],
        }
    }
    (enum_type,) = process(resolved)
    descriptions = {c.swift_name: c.description for c in enum_type.cases}
    self.assertEqual(descriptions["hateSpeech"], "Hate.")
    self.assertEqual(
        descriptions["derogatory"],
        "Derogatory.\n\n> Important: This case is not supported in the"
        " Gemini Enterprise Agent Platform.",
    )
    self.assertEqual(
        descriptions["imageHate"],
        "> Important: This case is not supported in the Gemini Developer API.",
    )

  def test_single_backend_enum_cases_have_no_availability_callouts(self):
    resolved = {
        "ServiceTier": {
            "type": "string",
            "enum": ["STANDARD", "FLEX"],
            "enumDescriptions": ["Standard.", "Flex."],
            "x-gl-developer-enum": ["STANDARD", "FLEX"],
        }
    }
    (enum_type,) = process(resolved)
    self.assertEqual(
        [c.description for c in enum_type.cases], ["Standard.", "Flex."]
    )

  def test_reference_to_deprecated_schema_marks_property_deprecated(self):
    resolved = {
        "Holder": {
            "type": "object",
            "properties": {
                "single": {"$ref": "#/components/schemas/Old"},
                "many": {
                    "type": "array",
                    "items": {"$ref": "#/components/schemas/Old"},
                },
                "current": {"$ref": "#/components/schemas/New"},
            },
        },
        "Old": {"type": "object", "properties": {}, "deprecated": True},
        "New": {"type": "object", "properties": {}},
    }
    holder = next(t for t in process(resolved) if t.name == "Holder")
    deprecated = {p.swift_name: p.is_deprecated for p in holder.properties}
    self.assertEqual(
        deprecated, {"current": False, "many": True, "single": True}
    )

  def test_excluded_properties(self):
    config = config_lib.GeneratorConfig(
        excluded_properties={"GenerationConfig": {"_responseJsonSchema"}}
    )
    schema_data = {
        "type": "object",
        "properties": {
            "_responseJsonSchema": {"description": "internal detail"},
            "responseJsonSchema": {"description": "actual schema"},
        },
    }
    resolved = {"GenerationConfig": schema_data}
    swift_types = process(resolved, "", config=config)
    self.assertEqual(len(swift_types), 1)
    prop_names = [p.swift_name for p in swift_types[0].properties]
    self.assertEqual(prop_names, ["responseJSONSchema"])

  def test_config_oneofs_defaults_and_custom_names(self):
    config = config_lib.GeneratorConfig(
        oneofs={
            "Part": config_lib.OneOfConfig(properties=("text", "inlineData")),
            "ClientMessage": config_lib.OneOfConfig(
                properties=("setup", "realtimeInput"),
                property="messageType",
            ),
            "Envelope": config_lib.OneOfConfig(
                properties=("body",),
                property="payload",
                enum_name="BodyKind",
            ),
        },
        excluded_properties={"Part": {"inlineData"}},
    )
    resolved = {
        "Part": {
            "type": "object",
            "properties": {
                "thought": {"type": "boolean"},
                "text": {"type": "string"},
                "inlineData": {"type": "string"},
            },
        },
        "ClientMessage": {
            "type": "object",
            "properties": {
                "setup": {"type": "string"},
                "realtimeInput": {"type": "string"},
            },
        },
        "Envelope": {
            "type": "object",
            "properties": {"body": {"type": "string"}},
        },
    }
    by_name = {t.name: t for t in process(resolved, config=config)}

    part = by_name["Part"]
    self.assertTrue(part.has_oneof)
    self.assertEqual(part.oneof_property_name, "data")
    self.assertEqual(part.oneof_name, "PartData")
    self.assertEqual([p.swift_name for p in part.properties], ["thought"])
    self.assertEqual([p.swift_name for p in part.oneof_properties], ["text"])

    client = by_name["ClientMessage"]
    self.assertTrue(client.has_oneof)
    self.assertEqual(client.oneof_property_name, "messageType")
    self.assertEqual(client.oneof_name, "MessageType")
    self.assertEqual(
        [p.swift_name for p in client.oneof_properties],
        ["realtimeInput", "setup"],
    )

    envelope = by_name["Envelope"]
    self.assertTrue(envelope.has_oneof)
    self.assertEqual(envelope.oneof_property_name, "payload")
    self.assertEqual(envelope.oneof_name, "BodyKind")

  def test_config_oneofs_warns_on_unknown_and_skips_empty_oneof(self):
    config = config_lib.GeneratorConfig(
        oneofs={"Part": config_lib.OneOfConfig(properties=("missing",))}
    )
    resolved = {
        "Part": {"type": "object", "properties": {"text": {"type": "string"}}}
    }
    with contextlib.redirect_stdout(io.StringIO()) as out:
      (part,) = process(resolved, config=config)
    self.assertFalse(part.has_oneof)
    self.assertIn("unknown property: ['missing']", out.getvalue())

  def test_config_oneofs_rejects_property_collision_and_reserved_enum_name(
      self,
  ):
    colliding = config_lib.GeneratorConfig(
        oneofs={
            "Msg": config_lib.OneOfConfig(properties=("text",), property="meta")
        }
    )
    resolved = {
        "Msg": {
            "type": "object",
            "properties": {
                "meta": {"type": "string"},
                "text": {"type": "string"},
            },
        }
    }
    with self.assertRaisesRegex(ValueError, "collides with an existing"):
      process(resolved, config=colliding)

    for bad_property in ("type", "_1", "__"):
      with self.subTest(property=bad_property):
        bad_derived = config_lib.GeneratorConfig(
            oneofs={
                "Msg": config_lib.OneOfConfig(
                    properties=("text",), property=bad_property
                )
            }
        )
        with self.assertRaisesRegex(
            ValueError, "invalid or reserved in Swift"
        ):
          process(resolved, config=bad_derived)

    same_name_derived = config_lib.GeneratorConfig(
        oneofs={
            "Msg": config_lib.OneOfConfig(
                properties=("text",), property="Payload"
            )
        }
    )
    with self.assertRaisesRegex(ValueError, "same name as its nested enum"):
      process(resolved, config=same_name_derived)

  def test_config_oneofs_rejects_struct_and_synthesized_type_collisions(self):
    resolved = {
        "Msg": {
            "type": "object",
            "properties": {
                "mode": {"type": "string", "enum": ["A", "B"]},
                "text": {"type": "string"},
            },
        }
    }
    for oneof_cfg, pattern in (
        (
            config_lib.OneOfConfig(properties=("text",), property="msg"),
            "collides with an existing or synthesized Swift declaration",
        ),
        (
            config_lib.OneOfConfig(
                properties=("text",), property="payload", enum_name="Msg"
            ),
            "collides with an existing or synthesized Swift declaration",
        ),
        (
            config_lib.OneOfConfig(properties=("text",), property="codingKeys"),
            "collides with an existing or synthesized Swift declaration",
        ),
        (
            config_lib.OneOfConfig(
                properties=("text",),
                property="payload",
                enum_name="DynamicCodingKey",
            ),
            "collides with an existing or synthesized Swift declaration",
        ),
        (
            config_lib.OneOfConfig(
                properties=("text",), property="payload", enum_name="Mode"
            ),
            "collides with an existing or synthesized Swift declaration",
        ),
        (
            config_lib.OneOfConfig(
                properties=("text",),
                property="CodingKeys",
                enum_name="Payload",
            ),
            "collides with a nested or synthesized Swift type",
        ),
    ):
      with self.subTest(oneof_cfg=oneof_cfg):
        cfg = config_lib.GeneratorConfig(oneofs={"Msg": oneof_cfg})
        with self.assertRaisesRegex(ValueError, pattern):
          process(resolved, config=cfg)

  def test_config_oneofs_rejects_dotted_nested_schema_collisions(self):
    resolved = {
        "Part": {
            "type": "object",
            "properties": {
                "text": {"type": "string"},
                "inlineData": {"type": "string"},
            },
        },
        "Part.MediaResolution": {
            "type": "string",
            "enum": ["LOW", "HIGH"],
        },
        "Part.Nested.Detail": {
            "type": "object",
            "properties": {},
        },
    }
    for ns in ("", "GoogleAI"):
      for oneof_cfg, pattern in (
          (
              config_lib.OneOfConfig(
                  properties=("text",),
                  property="payload",
                  enum_name="MediaResolution",
              ),
              "collides with an existing or synthesized Swift declaration",
          ),
          (
              config_lib.OneOfConfig(
                  properties=("text",), property="mediaResolution"
              ),
              "collides with an existing or synthesized Swift declaration",
          ),
          (
              config_lib.OneOfConfig(
                  properties=("text",),
                  property="MediaResolution",
                  enum_name="Payload",
              ),
              "collides with a nested or synthesized Swift type",
          ),
          (
              config_lib.OneOfConfig(
                  properties=("text",), property="payload", enum_name="Nested"
              ),
              "collides with an existing or synthesized Swift declaration",
          ),
      ):
        with self.subTest(namespace=ns, oneof_cfg=oneof_cfg):
          cfg = config_lib.GeneratorConfig(oneofs={"Part": oneof_cfg})
          with self.assertRaisesRegex(ValueError, pattern):
            process(resolved, namespace=ns, config=cfg)

      with self.subTest(namespace=ns, non_colliding=True):
        ok_cfg = config_lib.GeneratorConfig(
            oneofs={
                "Part": config_lib.OneOfConfig(
                    properties=("text",), property="data", enum_name="PartData"
                )
            }
        )
        types = process(resolved, namespace=ns, config=ok_cfg)
        self.assertTrue(any(t.name == "Part" and t.has_oneof for t in types))

  def test_config_oneofs_rejects_qualified_name_nested_schema_collisions(self):
    resolved = {
        "Part": {
            "type": "object",
            "properties": {"text": {"type": "string"}},
        },
        "ZResolution": {
            "type": "string",
            "enum": ["LOW", "HIGH"],
        },
    }
    qualified = {
        "Part": "Shared.Part",
        "ZResolution": "Shared.Part.MediaResolution",
    }
    for oneof_cfg, pattern in (
        (
            config_lib.OneOfConfig(
                properties=("text",),
                property="payload",
                enum_name="MediaResolution",
            ),
            "collides with an existing or synthesized Swift declaration",
        ),
        (
            config_lib.OneOfConfig(
                properties=("text",),
                property="MediaResolution",
                enum_name="Payload",
            ),
            "collides with a nested or synthesized Swift type",
        ),
    ):
      with self.subTest(oneof_cfg=oneof_cfg):
        cfg = config_lib.GeneratorConfig(oneofs={"Part": oneof_cfg})
        with self.assertRaisesRegex(ValueError, pattern):
          processor.SchemaProcessor(
              cfg, qualified_names=qualified
          ).process(resolved)


class TestQualifiedNames(unittest.TestCase):

  def test_qualified_names_apply_to_declarations_and_references(self):
    config = config_lib.GeneratorConfig(
        property_type_overrides={"BidiSetup.token": "String"},
        excluded_properties={"BidiSetup": {"dropped"}},
    )
    resolved = {
        "BidiSetup": {
            "type": "object",
            "properties": {
                "content": {"$ref": "#/components/schemas/Content"},
                "token": {"type": "string", "format": "byte"},
                "mode": {"type": "string", "enum": ["A", "B"]},
                "dropped": {"type": "string"},
            },
        },
        "Content": {"type": "object", "properties": {}},
    }
    qualified = {"BidiSetup": "Bidi.Setup", "Content": "Shared.Content"}

    swift_types = processor.SchemaProcessor(
        config, qualified_names=qualified
    ).process(resolved)

    by_name = {(t.namespace, t.name): t for t in swift_types}
    self.assertEqual(
        set(by_name),
        {
            ("Bidi", "Setup"),
            ("Bidi.Setup", "Mode"),
            ("Shared", "Content"),
        },
    )
    setup = by_name[("Bidi", "Setup")]
    self.assertEqual(
        {p.swift_name: p.swift_type for p in setup.properties},
        {
            "content": "Shared.Content",
            "mode": "Mode",
            "token": "String",
        },
    )

  def test_type_overrides_take_precedence_over_qualified_names(self):
    config = config_lib.GeneratorConfig(
        type_overrides={"Struct": "Core.JSONObject"}
    )
    resolved = {
        "Holder": {
            "type": "object",
            "properties": {"value": {"$ref": "#/components/schemas/Struct"}},
        }
    }
    swift_types = processor.SchemaProcessor(
        config, qualified_names={"Struct": "Shared.Struct"}
    ).process(resolved)
    self.assertEqual(swift_types[0].properties[0].swift_type, "Core.JSONObject")

  def test_json_value_and_object_types_are_configurable(self):
    config = config_lib.GeneratorConfig(
        json_value_type="Core.JSONValue",
        json_object_type="Core.JSONObject",
    )
    resolved = {
        "Holder": {
            "type": "object",
            "properties": {
                "anything": {},
                "anyType": {"type": "any"},
                "constObj": {"const": {"k": "v"}},
                "map": {"type": "object", "additionalProperties": {}},
                "list": {"type": "array", "items": {}},
            },
        }
    }
    swift_types = process(resolved, config=config)
    self.assertEqual(
        {p.swift_name: p.swift_type for p in swift_types[0].properties},
        {
            "anyType": "Core.JSONValue",
            "anything": "Core.JSONValue",
            "constObj": "Core.JSONValue",
            "map": "Core.JSONObject",
            "list": "[Core.JSONValue]",
        },
    )

  def test_nested_type_renames_applies_to_enum_array_and_object(self):
    config = config_lib.GeneratorConfig(
        nested_type_renames={
            "VoiceActivity.Type": "ActivityType",
            "Holder.Type": "ItemKind",
            "Parent.Child.Type": "Details",
        }
    )
    resolved = {
        "VoiceActivity": {
            "type": "object",
            "properties": {
                "type": {
                    "type": "string",
                    "enum": ["TYPE_UNSPECIFIED", "ACTIVITY_START"],
                }
            },
        },
        "Holder": {
            "type": "object",
            "properties": {
                "types": {
                    "type": "array",
                    "items": {
                        "type": "string",
                        "enum": ["TYPE_UNSPECIFIED", "ONE"],
                    },
                }
            },
        },
        "Parent.Child": {
            "type": "object",
            "properties": {
                "type": {
                    "type": "object",
                    "properties": {"label": {"type": "string"}},
                }
            },
        },
    }
    swift_types = process(resolved, config=config)
    by_key = {(t.namespace, t.name): t for t in swift_types}

    self.assertIn(("VoiceActivity", "ActivityType"), by_key)
    self.assertEqual(
        by_key[("", "VoiceActivity")].properties[0].swift_type, "ActivityType"
    )
    self.assertIn(("Holder", "ItemKind"), by_key)
    self.assertEqual(
        by_key[("", "Holder")].properties[0].swift_type, "[ItemKind]"
    )
    self.assertIn(("Parent.Child", "Details"), by_key)
    self.assertEqual(
        by_key[("Parent", "Child")].properties[0].swift_type, "Details"
    )

  def test_reserved_nested_type_name_without_rename_raises(self):
    cases = (
        (
            "enum",
            {
                "VoiceActivity": {
                    "type": "object",
                    "properties": {
                        "type": {
                            "type": "string",
                            "enum": ["TYPE_UNSPECIFIED", "ACTIVITY_START"],
                        }
                    },
                }
            },
        ),
        (
            "array_enum",
            {
                "Holder": {
                    "type": "object",
                    "properties": {
                        "protocols": {
                            "type": "array",
                            "items": {"type": "string", "enum": ["A", "B"]},
                        }
                    },
                }
            },
        ),
        (
            "nested_object",
            {
                "Holder": {
                    "type": "object",
                    "properties": {
                        "self": {
                            "type": "object",
                            "properties": {"name": {"type": "string"}},
                        }
                    },
                }
            },
        ),
    )
    for label, resolved in cases:
      with self.subTest(label=label):
        with self.assertRaisesRegex(ValueError, "nestedTypeRenames"):
          process(resolved)


class TestBackendFieldAliases(unittest.TestCase):

  def test_unifies_single_backend_properties_and_silences_warning(self):
    config = config_lib.GeneratorConfig(
        backend_field_aliases={
            "CitationMetadata": {
                "citations": config_lib.BackendFieldAlias(
                    developer_json_name="citationSources",
                    enterprise_json_name="citations",
                )
            }
        }
    )
    resolved = {
        "CitationMetadata": {
            "type": "object",
            "properties": {
                "citationSources": {
                    "type": "array",
                    "items": {"$ref": "#/components/schemas/Citation"},
                    "x-gl-developer-description": "Citations to sources.",
                },
                "citations": {
                    "type": "array",
                    "items": {"$ref": "#/components/schemas/Citation"},
                    "x-ai-enterprise-description": "A list of citations.",
                },
            },
        },
        "Citation": {"type": "object", "properties": {}},
    }
    with contextlib.redirect_stdout(io.StringIO()) as out:
      types = process(resolved, config=config)
    self.assertEqual(out.getvalue(), "")
    meta = next(t for t in types if t.name == "CitationMetadata")
    self.assertEqual(len(meta.properties), 1)
    prop = meta.properties[0]
    self.assertTrue(prop.is_backend_aliased)
    self.assertEqual(prop.swift_name, "citations")
    self.assertEqual(prop.swift_type, "[Citation]")
    self.assertEqual(prop.developer_json_name, "citationSources")
    self.assertEqual(prop.enterprise_json_name, "citations")
    self.assertEqual(prop.developer_coding_key, "citationSources")
    self.assertEqual(prop.enterprise_coding_key, "citations")
    self.assertNotIn("not supported", prop.description or "")
    self.assertEqual(prop.description, "A list of citations.")

  def test_disambiguates_colliding_coding_keys(self):
    config = config_lib.GeneratorConfig(
        backend_field_aliases={
            "Item": {
                "value": config_lib.BackendFieldAlias(
                    developer_json_name="foo_bar",
                    enterprise_json_name="fooBar",
                )
            }
        }
    )
    resolved = {
        "Item": {
            "type": "object",
            "properties": {
                "foo_bar": {
                    "type": "string",
                    "x-gl-developer-description": "Dev.",
                },
                "fooBar": {
                    "type": "string",
                    "x-ai-enterprise-description": "Ent.",
                },
            },
        }
    }
    (item,) = process(resolved, config=config)
    (prop,) = item.properties
    self.assertEqual(prop.developer_coding_key, "valueDeveloper")
    self.assertEqual(prop.enterprise_coding_key, "valueEnterprise")
    self.assertTrue(prop.needs_explicit_developer_coding_key)
    self.assertTrue(prop.needs_explicit_enterprise_coding_key)

  def test_warns_on_missing_or_unknown_alias_properties(self):
    config = config_lib.GeneratorConfig(
        backend_field_aliases={
            "Item": {
                "partial": config_lib.BackendFieldAlias("devOnly", "missing"),
                "unknown": config_lib.BackendFieldAlias("nope1", "nope2"),
            }
        }
    )
    resolved = {
        "Item": {
            "type": "object",
            "properties": {
                "devOnly": {
                    "type": "string",
                    "x-gl-developer-description": "Dev only.",
                }
            },
        }
    }
    with contextlib.redirect_stdout(io.StringIO()) as out:
      (item,) = process(resolved, config=config)
    self.assertIn("references missing property: 'missing'", out.getvalue())
    self.assertIn(
        "references unknown properties: ['nope1', 'nope2']", out.getvalue()
    )
    self.assertEqual([p.swift_name for p in item.properties], ["partial"])

  def test_rejects_invalid_alias_configurations(self):
    cases = (
        (
            "differing Swift types",
            config_lib.GeneratorConfig(
                backend_field_aliases={
                    "Item": {
                        "field": config_lib.BackendFieldAlias("dev", "ent")
                    }
                }
            ),
            {
                "Item": {
                    "type": "object",
                    "properties": {
                        "dev": {"type": "string"},
                        "ent": {"type": "integer"},
                    },
                }
            },
        ),
        (
            "cannot alias\n oneOf property|cannot alias oneOf property",
            config_lib.GeneratorConfig(
                oneofs={"Item": config_lib.OneOfConfig(properties=("dev",))},
                backend_field_aliases={
                    "Item": {
                        "field": config_lib.BackendFieldAlias("dev", "ent")
                    }
                },
            ),
            {
                "Item": {
                    "type": "object",
                    "properties": {
                        "dev": {"type": "string"},
                        "ent": {"type": "string"},
                    },
                }
            },
        ),
        (
            "collides with an existing property",
            config_lib.GeneratorConfig(
                backend_field_aliases={
                    "Item": {
                        "other": config_lib.BackendFieldAlias("dev", "ent")
                    }
                }
            ),
            {
                "Item": {
                    "type": "object",
                    "properties": {
                        "dev": {"type": "string"},
                        "ent": {"type": "string"},
                        "other": {"type": "string"},
                    },
                }
            },
        ),
        (
            "const or inline nested types",
            config_lib.GeneratorConfig(
                backend_field_aliases={
                    "Item": {"kind": config_lib.BackendFieldAlias("dev", "ent")}
                }
            ),
            {
                "Item": {
                    "type": "object",
                    "properties": {
                        "dev": {"type": "string", "enum": ["A", "B"]},
                        "ent": {"type": "string", "enum": ["A", "B"]},
                    },
                }
            },
        ),
    )
    for pattern, config, resolved in cases:
      with self.subTest(pattern=pattern):
        with self.assertRaisesRegex(ValueError, pattern):
          process(resolved, config=config)

  def test_warns_when_single_backend_properties_share_swift_type(self):
    resolved = {
        "Candidate": {
            "type": "object",
            "properties": {
                "devFlag": {
                    "type": "boolean",
                    "x-gl-developer-description": "Dev.",
                },
                "entFlag": {
                    "type": "boolean",
                    "x-ai-enterprise-description": "Ent.",
                },
                "devText": {
                    "type": "string",
                    "x-gl-developer-description": "Dev text.",
                },
                "entCount": {
                    "type": "integer",
                    "x-ai-enterprise-description": "Ent count.",
                },
            },
        }
    }
    with contextlib.redirect_stdout(io.StringIO()) as out:
      process(resolved)
    warning = out.getvalue()
    self.assertIn("Schema 'Candidate'", warning)
    self.assertIn("same type 'Bool'", warning)
    self.assertIn("gl-developer: ['devFlag']", warning)
    self.assertIn("ai-enterprise: ['entFlag']", warning)
    self.assertNotIn("devText", warning)
    self.assertNotIn("entCount", warning)

  def test_single_backend_warning_skips_non_aliasable_properties(self):
    cfg = config_lib.GeneratorConfig(
        oneofs={
            "Item": config_lib.OneOfConfig(properties=("devOneof", "entOneof"))
        },
        property_type_overrides={
            "Item.devEnum": "SharedMode",
            "Item.entEnum": "SharedMode",
            "Item.devObj": "SharedObj",
            "Item.entObj": "SharedObj",
        },
    )
    resolved = {
        "Item": {
            "type": "object",
            "properties": {
                "devOneof": {
                    "type": "string",
                    "x-gl-developer-description": "Dev.",
                },
                "entOneof": {
                    "type": "string",
                    "x-ai-enterprise-description": "Ent.",
                },
                "devConst": {
                    "const": "a",
                    "x-gl-developer-description": "Dev.",
                },
                "entConst": {
                    "const": "b",
                    "x-ai-enterprise-description": "Ent.",
                },
                "devSingle": {
                    "type": "string",
                    "enum": ["A"],
                    "x-gl-developer-description": "Dev.",
                },
                "entSingle": {
                    "type": "string",
                    "enum": ["B"],
                    "x-ai-enterprise-description": "Ent.",
                },
                "devEnum": {
                    "type": "string",
                    "enum": ["A", "B"],
                    "x-gl-developer-description": "Dev.",
                },
                "entEnum": {
                    "type": "string",
                    "enum": ["A", "B"],
                    "x-ai-enterprise-description": "Ent.",
                },
                "devObj": {
                    "type": "object",
                    "properties": {"x": {"type": "string"}},
                    "x-gl-developer-description": "Dev.",
                },
                "entObj": {
                    "type": "object",
                    "properties": {"y": {"type": "string"}},
                    "x-ai-enterprise-description": "Ent.",
                },
            },
        }
    }
    with contextlib.redirect_stdout(io.StringIO()) as out:
      process(resolved, config=cfg)
    self.assertNotIn("Warning:", out.getvalue())
