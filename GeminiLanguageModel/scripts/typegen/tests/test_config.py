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
    }
    for message, factory in cases.items():
      with self.subTest(message=message):
        with self.assertRaisesRegex(ValueError, message):
          factory()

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
    self.assertFalse(config.output_layout.surfaces[-1].generate)
    self.assertNotIn("Core", config.output_layout.directories)
    self.assertNotIn("Manual", config.output_layout.directories)
    self.assertNotIn("BidiGenerateContent", config.output_layout.directories)
