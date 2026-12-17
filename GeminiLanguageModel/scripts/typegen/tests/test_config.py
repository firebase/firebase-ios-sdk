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

import os
import tempfile
import unittest

from swift_typegen import config as config_lib


class TestGeneratorConfig(unittest.TestCase):

  def test_provenance_key_builds_extension_key(self):
    self.assertEqual(
        config_lib.provenance_key(config_lib.DEVELOPER_TAG, "description"),
        "x-gl-developer-description",
    )
    self.assertEqual(
        config_lib.provenance_key(config_lib.ENTERPRISE_TAG, "original-name"),
        "x-ai-enterprise-original-name",
    )

  def test_generator_config_defaults(self):
    config = config_lib.GeneratorConfig()
    self.assertEqual(config.type_overrides, {})
    self.assertEqual(config.excluded_schemas, set())
    self.assertEqual(config.excluded_properties, {})

  def test_from_file_missing_raises(self):
    with self.assertRaises(FileNotFoundError):
      config_lib.GeneratorConfig.from_file("/nonexistent/overrides.yaml")

  def test_from_file_parses_generator_config(self):
    with tempfile.TemporaryDirectory() as tmp:
      path = os.path.join(tmp, "overrides.yaml")
      with open(path, "w", encoding="utf-8") as f:
        f.write(
            "generatorConfig:\n"
            "  excludedSchemas: [A, B]\n"
            "  manualOverrideSchemas: [C]\n"
            "  renameMappings: {Old: New}\n"
            "  typeOverrides: {Struct: JSONObject}\n"
            "  backends:\n"
            "    - {prefix: DeveloperPrefix, tag: gl-developer}\n"
            "    - {prefix: EnterprisePrefix, tag: ai-enterprise}\n"
            "  preservedFiles: [Manual.swift]\n"
        )
      config = config_lib.GeneratorConfig.from_file(path)
    self.assertEqual(config.excluded_schemas, {"A", "B"})
    self.assertEqual(config.manual_override_schemas, {"C"})
    self.assertEqual(config.rename_mappings, {"Old": "New"})
    self.assertEqual(config.type_overrides, {"Struct": "JSONObject"})
    self.assertEqual(
        config.backends,
        [
            config_lib.Backend("DeveloperPrefix", "gl-developer"),
            config_lib.Backend("EnterprisePrefix", "ai-enterprise"),
        ],
    )
    self.assertEqual(config.preserved_files, {"Manual.swift"})

  def test_from_file_parses_spi_and_json_types(self):
    with tempfile.TemporaryDirectory() as tmp:
      path = os.path.join(tmp, "overrides.yaml")
      with open(path, "w", encoding="utf-8") as f:
        f.write(
            "generatorConfig:\n"
            "  spiGroup: WireTypes\n"
            "  jsonValueType: Core.JSONValue\n"
            "  jsonObjectType: Core.JSONObject\n"
        )
      config = config_lib.GeneratorConfig.from_file(path)
    self.assertEqual(config.spi_group, "WireTypes")
    self.assertEqual(config.json_value_type, "Core.JSONValue")
    self.assertEqual(config.json_object_type, "Core.JSONObject")

  def test_spi_and_json_type_defaults(self):
    config = config_lib.GeneratorConfig()
    self.assertEqual(config.spi_group, "")
    self.assertEqual(config.json_value_type, "JSONValue")
    self.assertEqual(config.json_object_type, "JSONObject")

  def test_json_object_type_defaults_from_custom_json_value_type(self):
    config = config_lib.GeneratorConfig(json_value_type="Core.JSONValue")
    self.assertEqual(config.json_object_type, "[String: Core.JSONValue]")

    with tempfile.TemporaryDirectory() as tmp:
      path = os.path.join(tmp, "overrides.yaml")
      with open(path, "w", encoding="utf-8") as f:
        f.write("generatorConfig:\n  jsonValueType: Core.JSONValue\n")
      from_yaml = config_lib.GeneratorConfig.from_file(path)
    self.assertEqual(from_yaml.json_object_type, "[String: Core.JSONValue]")

  def test_rejects_invalid_spi_group(self):
    for group in ("Wire Types", "1Wire", "Wire.Types", "class", 123, True):
      with self.subTest(group=group):
        with self.assertRaisesRegex(ValueError, "spiGroup"):
          config_lib.GeneratorConfig(spi_group=group)  # type: ignore[arg-type]

  def test_from_file_rejects_non_string_spi_and_json_types(self):
    for line, pattern in (
        ("spiGroup: 123", "spiGroup"),
        ("spiGroup: true", "spiGroup"),
        ("spiGroup: false", "spiGroup"),
        ("jsonValueType: 123", "jsonValueType"),
        ('jsonValueType: ""', "jsonValueType"),
        ("jsonObjectType: false", "jsonObjectType"),
        ('jsonObjectType: ""', "jsonObjectType"),
    ):
      with self.subTest(line=line):
        with tempfile.TemporaryDirectory() as tmp:
          path = os.path.join(tmp, "overrides.yaml")
          with open(path, "w", encoding="utf-8") as f:
            f.write(f"generatorConfig:\n  {line}\n")
          with self.assertRaisesRegex(ValueError, pattern):
            config_lib.GeneratorConfig.from_file(path)

  def test_backend_rejects_unknown_tag(self):
    with self.assertRaises(ValueError):
      config_lib.Backend(prefix="Prefix", tag="xx")

  def test_from_file_without_output_has_no_layout(self):
    with tempfile.TemporaryDirectory() as tmp:
      path = os.path.join(tmp, "overrides.yaml")
      with open(path, "w", encoding="utf-8") as f:
        f.write("generatorConfig:\n  excludedSchemas: [A]\n")
      config = config_lib.GeneratorConfig.from_file(path)
    self.assertIsNone(config.output_layout)

  def test_from_file_parses_output_layout(self):
    with tempfile.TemporaryDirectory() as tmp:
      path = os.path.join(tmp, "overrides.yaml")
      with open(path, "w", encoding="utf-8") as f:
        f.write(
            "generatorConfig:\n"
            "  output:\n"
            "    sharedDirectory: Shared\n"
            "    surfaces:\n"
            "      - {name: First, roots: [A, B]}\n"
            "      - {name: Second, roots: [C, A]}\n"
        )
      config = config_lib.GeneratorConfig.from_file(path)
    layout = config.output_layout
    self.assertEqual(
        layout,
        config_lib.OutputLayout(
            shared_directory="Shared",
            surfaces=(
                config_lib.Surface("First", ("A", "B")),
                config_lib.Surface("Second", ("C", "A")),
            ),
        ),
    )
    self.assertEqual(layout.roots, ("A", "B", "C"))
    self.assertEqual(layout.directories, ("Shared", "First", "Second"))

  def test_from_file_parses_output_namespaces(self):
    for value, expected in (("true", True), ("false", False)):
      with self.subTest(value=value):
        with tempfile.TemporaryDirectory() as tmp:
          path = os.path.join(tmp, "overrides.yaml")
          with open(path, "w", encoding="utf-8") as f:
            f.write(
                "generatorConfig:\n"
                "  output:\n"
                "    sharedDirectory: Shared\n"
                f"    namespaces: {value}\n"
                "    surfaces:\n"
                "      - {name: First, roots: [A]}\n"
            )
          config = config_lib.GeneratorConfig.from_file(path)
        self.assertEqual(config.output_layout.namespaces, expected)

  def test_from_file_rejects_non_boolean_output_namespaces(self):
    with tempfile.TemporaryDirectory() as tmp:
      path = os.path.join(tmp, "overrides.yaml")
      with open(path, "w", encoding="utf-8") as f:
        f.write(
            "generatorConfig:\n"
            "  output:\n"
            "    sharedDirectory: Shared\n"
            "    namespaces: sometimes\n"
            "    surfaces:\n"
            "      - {name: First, roots: [A]}\n"
        )
      with self.assertRaisesRegex(ValueError, "namespaces"):
        config_lib.GeneratorConfig.from_file(path)

  def test_from_file_parses_surface_generate_flag(self):
    with tempfile.TemporaryDirectory() as tmp:
      path = os.path.join(tmp, "overrides.yaml")
      with open(path, "w", encoding="utf-8") as f:
        f.write(
            "generatorConfig:\n"
            "  output:\n"
            "    sharedDirectory: Shared\n"
            "    surfaces:\n"
            "      - {name: First, roots: [A]}\n"
            "      - {name: Deferred, roots: [B], generate: false}\n"
        )
      config = config_lib.GeneratorConfig.from_file(path)
    layout = config.output_layout
    self.assertEqual(layout.roots, ("A",))
    self.assertEqual(layout.directories, ("Shared", "First"))
    self.assertEqual([s.name for s in layout.surfaces], ["First", "Deferred"])
    self.assertEqual([s.generate for s in layout.surfaces], [True, False])

  def test_from_file_rejects_malformed_output(self):
    for block in (
        "    surfaces: []\n",
        "    sharedDirectory: Shared\n",
        "    sharedDirectory: Shared\n    surfaces: First\n",
        "    sharedDirectory: Shared\n    surfaces:\n      - {name: First}\n",
        (
            "    sharedDirectory: Shared\n    surfaces:\n"
            "      - {name: First, roots: A}\n"
        ),
        (
            "    sharedDirectory: Shared\n    surfaces:\n"
            "      - {name: First, roots: [A], generate: maybe}\n"
        ),
    ):
      with self.subTest(block=block):
        with tempfile.TemporaryDirectory() as tmp:
          path = os.path.join(tmp, "overrides.yaml")
          with open(path, "w", encoding="utf-8") as f:
            f.write(f"generatorConfig:\n  output:\n{block}")
          with self.assertRaisesRegex(ValueError, "generatorConfig.output"):
            config_lib.GeneratorConfig.from_file(path)

  def test_output_layout_validation(self):
    first = config_lib.Surface("First", ("A",))
    deferred = config_lib.Surface("Deferred", ("B",), generate=False)
    cases = {
        "at least one surface": lambda: config_lib.OutputLayout("Shared", ()),
        "Duplicate": lambda: config_lib.OutputLayout("Shared", (first, first)),
        "must not also be a surface": lambda: config_lib.OutputLayout(
            "First", (first,)
        ),
        "sharedDirectory": lambda: config_lib.OutputLayout("Sha/red", (first,)),
        "enable 'generate'": lambda: config_lib.OutputLayout(
            "Shared", (deferred,)
        ),
        "at least one root": lambda: config_lib.Surface("Empty", ()),
        "Surface name": lambda: config_lib.Surface("Bad+Name", ("A",)),
        "must be a boolean": lambda: config_lib.Surface(
            "BadGen", ("A",), generate="no"  # type: ignore[arg-type]
        ),
        "output.namespaces must be a boolean": lambda: config_lib.OutputLayout(
            "Shared", (first,), namespaces="yes"  # type: ignore[arg-type]
        ),
        "output.sharedDirectory must be a Swift identifier": (
            lambda: config_lib.OutputLayout(
                "my-shared", (first,), namespaces=True
            )
        ),
        "Surface '1First' must be a Swift identifier": (
            lambda: config_lib.OutputLayout(
                "Shared",
                (config_lib.Surface("1First", ("A",)),),
                namespaces=True,
            )
        ),
        "Surface 'class' must be a Swift identifier": (
            lambda: config_lib.OutputLayout(
                "Shared",
                (first, config_lib.Surface("class", ("B",), generate=False)),
                namespaces=True,
            )
        ),
    }
    for message, factory in cases.items():
      with self.subTest(message=message):
        with self.assertRaisesRegex(ValueError, message):
          factory()
    # Non-identifier directory names remain valid when namespaces are disabled.
    layout = config_lib.OutputLayout(
        "my-shared", (config_lib.Surface("my-surface", ("A",)),)
    )
    self.assertFalse(layout.namespaces)

  def test_backend_rejects_empty_prefix(self):
    with self.assertRaises(ValueError):
      config_lib.Backend(prefix="", tag="gl-developer")

  def test_rejects_duplicate_backend_prefixes(self):
    with self.assertRaisesRegex(ValueError, "prefix"):
      config_lib.GeneratorConfig(
          backends=[
              config_lib.Backend("Same", "gl-developer"),
              config_lib.Backend("Same", "ai-enterprise"),
          ]
      )

  def test_rejects_duplicate_backend_tags(self):
    with self.assertRaisesRegex(ValueError, "tag"):
      config_lib.GeneratorConfig(
          backends=[
              config_lib.Backend("One", "gl-developer"),
              config_lib.Backend("Two", "gl-developer"),
          ]
      )

  def test_from_file_rejects_malformed_backend_entries(self):
    for entry in (
        "{prefix: OnlyPrefix}",
        "{tag: gl-developer}",
        "JustAString",
    ):
      with self.subTest(entry=entry):
        with tempfile.TemporaryDirectory() as tmp:
          path = os.path.join(tmp, "overrides.yaml")
          with open(path, "w", encoding="utf-8") as f:
            f.write(f"generatorConfig:\n  backends:\n    - {entry}\n")
          with self.assertRaisesRegex(ValueError, "backends entry"):
            config_lib.GeneratorConfig.from_file(path)

  def test_backend_for_prefix(self):
    config = config_lib.GeneratorConfig(
        backends=[config_lib.Backend("DeveloperPrefix", "gl-developer")]
    )
    self.assertEqual(
        config.backend_for_prefix("DeveloperPrefix").tag, "gl-developer"
    )
    with self.assertRaises(ValueError):
      config.backend_for_prefix("Unknown")

  def test_repo_overrides_file_configures_backends(self):
    typegen_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    config = config_lib.GeneratorConfig.from_file(
        os.path.join(
            typegen_dir,
            "discovery_documents",
            "firebasevertexai-overrides.yaml",
        )
    )
    self.assertEqual(
        [b.tag for b in config.backends], ["gl-developer", "ai-enterprise"]
    )
    # Hand-written sources live in Sources/_GeminiGenerateContentWire/{Core,Manual},
    # outside the generator's output directories, so nothing needs preserving.
    self.assertEqual(config.preserved_files, set())
    self.assertEqual(
        config.output_layout.directories,
        (
            "Shared",
            "GenerateContent",
            "TemplateGenerateContent",
            "BidiGenerateContent",
        ),
    )
    self.assertEqual(
        [s.name for s in config.output_layout.surfaces],
        [
            "GenerateContent",
            "TemplateGenerateContent",
            "BidiGenerateContent",
        ],
    )
    self.assertTrue(all(s.generate for s in config.output_layout.surfaces))
    self.assertNotIn("Core", config.output_layout.directories)
    self.assertNotIn("Manual", config.output_layout.directories)
    self.assertIn("Part", config.oneofs)
    self.assertIn("BidiGenerateContentClientMessage", config.oneofs)
    self.assertIn("BidiGenerateContentServerMessage", config.oneofs)
    self.assertNotIn(
        "voiceActivity",
        config.oneofs["BidiGenerateContentServerMessage"].properties,
    )
    self.assertIn("CitationMetadata", config.backend_field_aliases)
    self.assertEqual(
        config.backend_field_aliases["BidiGenerateContentUsageMetadata"],
        {
            "responseTokenCount": config_lib.BackendFieldAlias(
                developer_json_name="responseTokenCount",
                enterprise_json_name="candidatesTokenCount",
            ),
            "responseTokensDetails": config_lib.BackendFieldAlias(
                developer_json_name="responseTokensDetails",
                enterprise_json_name="candidatesTokensDetails",
            ),
        },
    )
    self.assertIn(
        "BidiGenerateContentSetup", config.type_divergences_resolutions
    )
    self.assertEqual(
        config.nested_type_renames, {"VoiceActivity.Type": "ActivityType"}
    )

  def test_from_file_parses_backend_field_aliases(self):
    with tempfile.TemporaryDirectory() as tmp:
      path = os.path.join(tmp, "overrides.yaml")
      with open(path, "w", encoding="utf-8") as f:
        f.write(
            "generatorConfig:\n"
            "  backendFieldAliases:\n"
            "    CitationMetadata:\n"
            "      citations:\n"
            "        gl-developer: citationSources\n"
            "        ai-enterprise: citations\n"
        )
      config = config_lib.GeneratorConfig.from_file(path)
    self.assertEqual(
        config.backend_field_aliases,
        {
            "CitationMetadata": {
                "citations": config_lib.BackendFieldAlias(
                    developer_json_name="citationSources",
                    enterprise_json_name="citations",
                )
            }
        },
    )

  def test_from_file_rejects_malformed_backend_field_aliases(self):
    for yaml_body, pattern in (
        (
            "  backendFieldAliases: [CitationMetadata]\n",
            "generatorConfig.backendFieldAliases must be a mapping",
        ),
        (
            "  backendFieldAliases:\n    CitationMetadata: {}\n",
            "backendFieldAliases.CitationMetadata must be a non-empty mapping",
        ),
        (
            (
                "  backendFieldAliases:\n"
                "    CitationMetadata:\n"
                "      class:\n"
                "        gl-developer: a\n"
                "        ai-enterprise: b\n"
            ),
            "must be a Swift identifier",
        ),
        (
            (
                "  backendFieldAliases:\n"
                "    CitationMetadata:\n"
                "      citations:\n"
                "        gl-developer: citationSources\n"
            ),
            "exact backend tags",
        ),
        (
            (
                "  backendFieldAliases:\n"
                "    CitationMetadata:\n"
                "      citations:\n"
                "        gl-developer: citationSources\n"
                "        ai-enterprise: citations\n"
                "        extra: other\n"
            ),
            "exact backend tags",
        ),
        (
            (
                "  backendFieldAliases:\n"
                "    CitationMetadata:\n"
                "      citations:\n"
                "        gl-developer: same\n"
                "        ai-enterprise: same\n"
            ),
            "must differ across backends",
        ),
        (
            (
                "  backendFieldAliases:\n"
                "    CitationMetadata:\n"
                "      first:\n"
                "        gl-developer: sharedWire\n"
                "        ai-enterprise: entA\n"
                "      second:\n"
                "        gl-developer: devB\n"
                "        ai-enterprise: sharedWire\n"
            ),
            "claims wire property 'sharedWire' more than once",
        ),
    ):
      with self.subTest(yaml_body=yaml_body):
        with tempfile.TemporaryDirectory() as tmp:
          path = os.path.join(tmp, "overrides.yaml")
          with open(path, "w", encoding="utf-8") as f:
            f.write(f"generatorConfig:\n{yaml_body}")
          with self.assertRaisesRegex(ValueError, pattern):
            config_lib.GeneratorConfig.from_file(path)

  def test_from_file_parses_oneofs(self):
    with tempfile.TemporaryDirectory() as tmp:
      path = os.path.join(tmp, "overrides.yaml")
      with open(path, "w", encoding="utf-8") as f:
        f.write(
            "generatorConfig:\n"
            "  oneOfs:\n"
            "    Part:\n"
            "      properties: [text, inlineData, text]\n"
            "    BidiGenerateContentClientMessage:\n"
            "      property: messageType\n"
            "      properties: [setup, realtimeInput]\n"
            "    CustomMessage:\n"
            "      property: payload\n"
            "      enumName: PayloadKind\n"
            "      properties: [a]\n"
        )
      config = config_lib.GeneratorConfig.from_file(path)
    self.assertEqual(
        config.oneofs,
        {
            "Part": config_lib.OneOfConfig(properties=("text", "inlineData")),
            "BidiGenerateContentClientMessage": config_lib.OneOfConfig(
                properties=("setup", "realtimeInput"),
                property="messageType",
            ),
            "CustomMessage": config_lib.OneOfConfig(
                properties=("a",),
                property="payload",
                enum_name="PayloadKind",
            ),
        },
    )

  def test_from_file_rejects_malformed_oneofs(self):
    for yaml_body, pattern in (
        ("  oneOfs: [Part]\n", "generatorConfig.oneOfs must be a mapping"),
        ("  oneOfs:\n    Part: [text]\n", "oneOfs.Part must be a mapping"),
        ("  oneOfs:\n    Part: {}\n", "oneOfs.Part must be a mapping"),
        (
            "  oneOfs:\n    Part:\n      properties: []\n",
            "oneOfs.Part.properties",
        ),
        (
            "  oneOfs:\n    Part:\n      properties: [text]\n      extra: 1\n",
            "unknown key",
        ),
        (
            (
                "  oneOfs:\n    Part:\n      properties: [text]\n"
                "      123: 1\n      extra: 2\n"
            ),
            "unknown key",
        ),
        (
            (
                "  oneOfs:\n    Part:\n      properties: [text]\n"
                "      property: class\n"
            ),
            "OneOfConfig.property",
        ),
        (
            (
                "  oneOfs:\n    Part:\n      properties: [text]\n"
                "      property: _\n"
            ),
            "OneOfConfig.property",
        ),
        (
            (
                "  oneOfs:\n    Part:\n      properties: [text]\n"
                "      enumName: _\n"
            ),
            "OneOfConfig.enum_name",
        ),
        (
            (
                "  oneOfs:\n    Part:\n      properties: [text]\n"
                "      enumName: Protocol\n"
            ),
            "OneOfConfig.enum_name",
        ),
        (
            (
                "  oneOfs:\n    Part:\n      properties: [text]\n"
                "      enumName: Type\n"
            ),
            "OneOfConfig.enum_name",
        ),
        (
            (
                "  oneOfs:\n    Part:\n      properties: [text]\n"
                "      property: Payload\n      enumName: Payload\n"
            ),
            "cannot be the same",
        ),
    ):
      with self.subTest(yaml_body=yaml_body):
        with tempfile.TemporaryDirectory() as tmp:
          path = os.path.join(tmp, "overrides.yaml")
          with open(path, "w", encoding="utf-8") as f:
            f.write(f"generatorConfig:\n{yaml_body}")
          with self.assertRaisesRegex(ValueError, pattern):
            config_lib.GeneratorConfig.from_file(path)

  def test_oneof_config_rejects_non_tuple_properties(self):
    for props in ("text", ["text"], (), ("",)):
      with self.subTest(props=props):
        with self.assertRaisesRegex(ValueError, "OneOfConfig.properties"):
          config_lib.OneOfConfig(properties=props)  # type: ignore[arg-type]

  def test_from_file_parses_nested_type_renames(self):
    with tempfile.TemporaryDirectory() as tmp:
      path = os.path.join(tmp, "overrides.yaml")
      with open(path, "w", encoding="utf-8") as f:
        f.write(
            "generatorConfig:\n"
            "  nestedTypeRenames:\n"
            "    VoiceActivity.Type: ActivityType\n"
            "    Parent.Child.Protocol: ChildProtocol\n"
        )
      config = config_lib.GeneratorConfig.from_file(path)
    self.assertEqual(
        config.nested_type_renames,
        {
            "VoiceActivity.Type": "ActivityType",
            "Parent.Child.Protocol": "ChildProtocol",
        },
    )

  def test_from_file_rejects_malformed_nested_type_renames(self):
    for yaml_body, pattern in (
        (
            "  nestedTypeRenames: [VoiceActivity.Type]\n",
            "generatorConfig.nestedTypeRenames must be a mapping",
        ),
        (
            "  nestedTypeRenames:\n    VoiceActivity: ActivityType\n",
            "nestedTypeRenames key must be",
        ),
        (
            "  nestedTypeRenames:\n    .Type: ActivityType\n",
            "nestedTypeRenames key must be",
        ),
        (
            "  nestedTypeRenames:\n    VoiceActivity.: ActivityType\n",
            "nestedTypeRenames key must be",
        ),
        (
            "  nestedTypeRenames:\n    'Voice Activity.Type': ActivityType\n",
            "nestedTypeRenames key must be",
        ),
        (
            "  nestedTypeRenames:\n    VoiceActivity.Type: class\n",
            "valid nested Swift type name",
        ),
        (
            "  nestedTypeRenames:\n    VoiceActivity.Type: 1Invalid\n",
            "valid nested Swift type name",
        ),
        (
            "  nestedTypeRenames:\n    VoiceActivity.Type: Protocol\n",
            "valid nested Swift type name",
        ),
        (
            "  nestedTypeRenames:\n    VoiceActivity.Type: Type\n",
            "valid nested Swift type name",
        ),
        (
            "  nestedTypeRenames:\n    VoiceActivity.Type: 123\n",
            "valid nested Swift type name",
        ),
        (
            "  nestedTypeRenames:\n    VoiceActivity.Type: true\n",
            "valid nested Swift type name",
        ),
    ):
      with self.subTest(yaml_body=yaml_body):
        with tempfile.TemporaryDirectory() as tmp:
          path = os.path.join(tmp, "overrides.yaml")
          with open(path, "w", encoding="utf-8") as f:
            f.write(f"generatorConfig:\n{yaml_body}")
          with self.assertRaisesRegex(ValueError, pattern):
            config_lib.GeneratorConfig.from_file(path)

  def test_generator_config_validates_nested_type_renames(self):
    with self.assertRaisesRegex(ValueError, "nestedTypeRenames"):
      config_lib.GeneratorConfig(nested_type_renames={"NoDot": "ValidName"})
    with self.assertRaisesRegex(ValueError, "valid nested Swift type name"):
      config_lib.GeneratorConfig(
          nested_type_renames={"VoiceActivity.Type": "Self"}
      )
