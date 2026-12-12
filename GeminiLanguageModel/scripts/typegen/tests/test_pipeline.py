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

import contextlib
import dataclasses
import io
import os
import tempfile
import unittest
from unittest import mock

from swift_typegen import config as config_lib
from swift_typegen import models
from swift_typegen import pipeline
import yaml

DEVELOPER = config_lib.Backend(
    "GoogleAiGenerativelanguageV1beta", "gl-developer"
)
ENTERPRISE = config_lib.Backend("GoogleCloudAiplatformV1beta1", "ai-enterprise")

TYPEGEN_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TEMPLATES_DIR = os.path.join(TYPEGEN_DIR, "templates")


class TestLoadConfig(unittest.TestCase):

  def test_missing_overrides_file_raises(self):
    with self.assertRaises(FileNotFoundError):
      pipeline.load_config("/nonexistent/overrides.yaml")

  def test_missing_spec_file_raises_with_upgrade_spec_hint(self):
    with self.assertRaisesRegex(FileNotFoundError, "upgrade_spec.py"):
      pipeline.load_spec("/nonexistent/openapi.yaml")

  def test_spec_without_schemas_raises(self):
    for contents in ("", "# only a comment\n", "components: {}\n"):
      with self.subTest(contents=contents):
        with tempfile.TemporaryDirectory() as tmp:
          path = os.path.join(tmp, "openapi.yaml")
          with open(path, "w", encoding="utf-8") as f:
            f.write(contents)
          with self.assertRaisesRegex(ValueError, "No components.schemas"):
            pipeline.load_spec(path)

  def test_loads_existing_file(self):
    with tempfile.TemporaryDirectory() as tmp:
      path = os.path.join(tmp, "overrides.yaml")
      with open(path, "w", encoding="utf-8") as f:
        f.write("generatorConfig:\n  excludedSchemas: [A]\n")
      with contextlib.redirect_stdout(io.StringIO()):
        config = pipeline.load_config(path)
    self.assertEqual(config.excluded_schemas, {"A"})


class TestSelectBackends(unittest.TestCase):

  def setUp(self):
    super().setUp()
    self.config = config_lib.GeneratorConfig(backends=[DEVELOPER, ENTERPRISE])

  def test_none_selects_all_configured_backends(self):
    self.assertEqual(
        pipeline.select_backends(None, self.config), [DEVELOPER, ENTERPRISE]
    )

  def test_none_without_configured_backends_raises(self):
    with self.assertRaisesRegex(ValueError, "--strip-prefix"):
      pipeline.select_backends(None, config_lib.GeneratorConfig())

  def test_empty_list_disables_stripping(self):
    self.assertEqual(pipeline.select_backends([], self.config), [])
    self.assertEqual(
        pipeline.select_backends([], config_lib.GeneratorConfig()), []
    )

  def test_merge_order_is_developer_api_first(self):
    self.assertEqual(
        pipeline.select_backends(
            [ENTERPRISE.prefix, DEVELOPER.prefix], self.config
        ),
        [DEVELOPER, ENTERPRISE],
    )
    reversed_config = config_lib.GeneratorConfig(
        backends=[ENTERPRISE, DEVELOPER]
    )
    self.assertEqual(
        pipeline.select_backends(None, reversed_config),
        [DEVELOPER, ENTERPRISE],
    )

  def test_duplicate_prefixes_are_selected_once(self):
    self.assertEqual(
        pipeline.select_backends(
            [ENTERPRISE.prefix, ENTERPRISE.prefix], self.config
        ),
        [ENTERPRISE],
    )

  def test_unknown_prefix_raises(self):
    with self.assertRaises(ValueError):
      pipeline.select_backends(["Unknown"], self.config)


class TestPreprocessBackend(unittest.TestCase):

  def test_strips_prefix_and_resolves_from_roots(self):
    base_schemas = {
        f"{ENTERPRISE.prefix}Root": {
            "type": "object",
            "properties": {
                "child": {
                    "$ref": f"#/components/schemas/{ENTERPRISE.prefix}Child"
                }
            },
        },
        f"{ENTERPRISE.prefix}Child": {"type": "object", "properties": {}},
        f"{ENTERPRISE.prefix}Unreachable": {
            "type": "object",
            "properties": {},
        },
    }
    with contextlib.redirect_stdout(io.StringIO()):
      resolved = pipeline.preprocess_backend(
          base_schemas, ENTERPRISE, ["Root"], config_lib.GeneratorConfig()
      )
    self.assertEqual(set(resolved), {"Root", "Child"})
    self.assertEqual(
        resolved["Root"]["x-ai-enterprise-original-name"],
        f"{ENTERPRISE.prefix}Root",
    )
    # The input is deep-copied, not mutated.
    self.assertNotIn(
        "x-ai-enterprise-original-name",
        base_schemas[f"{ENTERPRISE.prefix}Root"],
    )

  def test_no_backend_leaves_names_unchanged(self):
    base_schemas = {"Root": {"type": "object", "properties": {}}}
    with contextlib.redirect_stdout(io.StringIO()):
      resolved = pipeline.preprocess_backend(
          base_schemas, None, ["Root"], config_lib.GeneratorConfig()
      )
    self.assertEqual(list(resolved), ["Root"])
    self.assertNotIn("x-gl-developer-original-name", resolved["Root"])


@mock.patch("swift_typegen.output.run_swift_format")
class TestRunPipeline(unittest.TestCase):
  """End-to-end tests of run() and write_types() against a temp directory."""

  def setUp(self):
    super().setUp()
    self.temp_dir = tempfile.TemporaryDirectory()
    tmp = self.temp_dir.name
    self.out = os.path.join(tmp, "out")
    os.makedirs(self.out)
    for name in ("Manual.swift", "Stale.swift"):
      with open(os.path.join(self.out, name), "w", encoding="utf-8") as f:
        f.write("// existing\n")

    root = {
        "type": "object",
        "description": "Root.",
        "properties": {"name": {"type": "string", "description": "Name."}},
    }
    enterprise_root = copy_with_property(
        root, "extra", {"type": "integer", "description": "Extra."}
    )
    self.spec = os.path.join(tmp, "spec.yaml")
    write_yaml(
        self.spec,
        {
            "components": {
                "schemas": {
                    f"{DEVELOPER.prefix}Root": root,
                    f"{ENTERPRISE.prefix}Root": enterprise_root,
                }
            }
        },
    )
    self.overrides = os.path.join(tmp, "overrides.yaml")
    write_yaml(
        self.overrides,
        {
            "generatorConfig": {
                "backends": [
                    {"prefix": DEVELOPER.prefix, "tag": "gl-developer"},
                    {"prefix": ENTERPRISE.prefix, "tag": "ai-enterprise"},
                ],
                "preservedFiles": ["Manual.swift"],
            }
        },
    )
    self.options = pipeline.PipelineOptions(
        openapi_spec=self.spec,
        templates_dir=TEMPLATES_DIR,
        output_dir=self.out,
        roots=("Root",),
        access_level="package",
        strip_prefixes=None,
        namespace="",
        shared_models_target="",
        overrides_file=self.overrides,
        doc_wrap_width=100,
    )

  def tearDown(self):
    self.temp_dir.cleanup()
    super().tearDown()

  def test_run_merges_backends_and_prunes_stale_files(self, mock_format):
    with contextlib.redirect_stdout(io.StringIO()):
      pipeline.run(self.options)
    self.assertEqual(set(os.listdir(self.out)), {"Root.swift", "Manual.swift"})
    with open(os.path.join(self.out, "Root.swift"), encoding="utf-8") as f:
      source = f.read()
    self.assertIn("name", source)
    self.assertIn("extra", source)
    self.assertIn("not supported in the Gemini Developer API", source)
    mock_format.assert_called_once()

  def test_run_without_configured_backends_leaves_output_untouched(
      self, mock_format
  ):
    write_yaml(self.overrides, {"generatorConfig": {"preservedFiles": []}})
    before = sorted(os.listdir(self.out))
    with contextlib.redirect_stdout(io.StringIO()):
      with self.assertRaises(ValueError):
        pipeline.run(self.options)
    self.assertEqual(sorted(os.listdir(self.out)), before)
    mock_format.assert_not_called()

  def test_run_with_missing_overrides_leaves_output_untouched(
      self, mock_format
  ):
    options = dataclasses.replace(
        self.options, overrides_file=self.overrides + ".missing"
    )
    before = sorted(os.listdir(self.out))
    with contextlib.redirect_stdout(io.StringIO()):
      with self.assertRaises(FileNotFoundError):
        pipeline.run(options)
    self.assertEqual(sorted(os.listdir(self.out)), before)
    mock_format.assert_not_called()

  def test_write_types_preserves_configured_and_namespace_files(
      self, mock_format
  ):
    with open(os.path.join(self.out, "NS.swift"), "w", encoding="utf-8") as f:
      f.write("// namespace\n")
    options = dataclasses.replace(self.options, namespace="NS")
    swift_types = [
        models.SwiftType(name="Thing", namespace="NS", kind="struct")
    ]

    written = pipeline.write_types(
        swift_types,
        options,
        config_lib.GeneratorConfig(preserved_files={"Manual.swift"}),
    )

    self.assertEqual(len(written), 1)
    self.assertEqual(
        set(os.listdir(self.out)),
        {os.path.basename(written[0]), "Manual.swift", "NS.swift"},
    )
    mock_format.assert_called_once_with(written, verbose=False)

  def test_write_types_forwards_spi_and_json_value_type(self, mock_format):
    st = models.SwiftType(name="Envelope", namespace="", kind="struct")
    st.has_oneof = True
    st.oneof_name = "EnvelopeData"
    st.oneof_properties = [
        models.SwiftProperty(
            swift_name="text", json_name="text", swift_type="String"
        )
    ]
    written = pipeline.write_types(
        [st],
        self.options,
        config_lib.GeneratorConfig(
            spi_group="WireTypes", json_value_type="Core.JSONValue"
        ),
    )
    self.assertEqual(len(written), 1)
    with open(written[0], encoding="utf-8") as f:
      content = f.read()
    self.assertIn("@_spi(WireTypes) public struct Envelope:", content)
    self.assertIn("case unrecognized([String: Core.JSONValue])", content)
    self.assertIn(
        "dynamicContainer.decode(Core.JSONValue.self, forKey: key)", content
    )
    mock_format.assert_called_once_with(written, verbose=False)


@mock.patch("swift_typegen.output.run_swift_format")
class TestRunPipelineWithOutputLayout(unittest.TestCase):
  """End-to-end tests of run() with a generatorConfig.output layout."""

  def setUp(self):
    super().setUp()
    self.temp_dir = tempfile.TemporaryDirectory()
    tmp = self.temp_dir.name
    self.out = os.path.join(tmp, "out")
    existing = {
        # Hand-written sources outside the layout are never touched.
        "Core/Core+Hand.swift",
        # Stale output in a layout directory is pruned.
        "A/A+Stale.swift",
        # A type that moved to another directory is pruned from here.
        "A/A+Common.swift",
        # Preserved files survive in any layout directory.
        "B/Keep.swift",
    }
    for relative in existing:
      path = os.path.join(self.out, relative)
      os.makedirs(os.path.dirname(path), exist_ok=True)
      with open(path, "w", encoding="utf-8") as f:
        f.write("// existing\n")

    def ref(name):
      return {"$ref": f"#/components/schemas/{DEVELOPER.prefix}{name}"}

    def obj(**properties):
      return {"type": "object", "properties": properties}

    schemas = {
        "RequestA": obj(
            common=ref("Common"), onlyA=ref("OnlyA"), manual=ref("Manual")
        ),
        "RequestB": obj(common=ref("Common")),
        "Common": obj(name={"type": "string"}),
        "OnlyA": obj(
            kind={"type": "string", "enum": ["KIND_UNSPECIFIED", "ONE"]}
        ),
        # Manually implemented, but its references still determine where
        # generated types used only by it are written.
        "Manual": obj(child=ref("ManualChild")),
        "ManualChild": obj(),
    }
    self.spec = os.path.join(tmp, "spec.yaml")
    write_yaml(
        self.spec,
        {
            "components": {
                "schemas": {
                    f"{DEVELOPER.prefix}{name}": schema
                    for name, schema in schemas.items()
                }
            }
        },
    )
    self.overrides = os.path.join(tmp, "overrides.yaml")
    write_yaml(
        self.overrides,
        {
            "generatorConfig": {
                "backends": [
                    {"prefix": DEVELOPER.prefix, "tag": "gl-developer"}
                ],
                "manualOverrideSchemas": ["Manual"],
                "preservedFiles": ["Keep.swift"],
                "output": {
                    "sharedDirectory": "Shared",
                    "surfaces": [
                        {"name": "A", "roots": ["RequestA"]},
                        {"name": "B", "roots": ["RequestB"]},
                    ],
                },
            }
        },
    )
    self.options = pipeline.PipelineOptions(
        openapi_spec=self.spec,
        templates_dir=TEMPLATES_DIR,
        output_dir=self.out,
        roots=None,
        access_level="package",
        strip_prefixes=None,
        namespace="",
        shared_models_target="",
        overrides_file=self.overrides,
        doc_wrap_width=100,
    )

  def tearDown(self):
    self.temp_dir.cleanup()
    super().tearDown()

  def _listing(self):
    return {
        directory: set(os.listdir(os.path.join(self.out, directory)))
        for directory in os.listdir(self.out)
    }

  def test_run_partitions_types_into_directories(self, mock_format):
    with contextlib.redirect_stdout(io.StringIO()):
      pipeline.run(self.options)
    self.assertEqual(
        self._listing(),
        {
            "Core": {"Core+Hand.swift"},
            "Shared": {"Shared+Common.swift"},
            "A": {
                "A+RequestA.swift",
                "A+OnlyA.swift",
                "A+OnlyA+Kind.swift",
                "A+ManualChild.swift",
            },
            "B": {"B+RequestB.swift", "Keep.swift"},
        },
    )
    mock_format.assert_called_once()
    formatted = mock_format.call_args.args[0]
    self.assertEqual(len(formatted), 6)
    self.assertTrue(all(path.startswith(self.out) for path in formatted))

  def test_run_rejects_roots_with_output_layout(self, mock_format):
    options = dataclasses.replace(self.options, roots=("RequestA",))
    before = self._listing()
    with contextlib.redirect_stdout(io.StringIO()):
      with self.assertRaisesRegex(ValueError, "--roots"):
        pipeline.run(options)
    self.assertEqual(self._listing(), before)
    mock_format.assert_not_called()

  def test_run_defers_generate_false_surface_while_keeping_shared_placement(
      self, mock_format
  ):
    write_yaml(
        self.overrides,
        {
            "generatorConfig": {
                "backends": [
                    {"prefix": DEVELOPER.prefix, "tag": "gl-developer"}
                ],
                "manualOverrideSchemas": ["Manual"],
                "preservedFiles": ["Keep.swift"],
                "output": {
                    "sharedDirectory": "Shared",
                    "surfaces": [
                        {"name": "A", "roots": ["RequestA"]},
                        {
                            "name": "B",
                            "roots": ["RequestB"],
                            "generate": False,
                        },
                    ],
                },
            }
        },
    )
    with contextlib.redirect_stdout(io.StringIO()):
      pipeline.run(self.options)
    # `Common` stays in Shared/ because deferred surface B reaches it, while
    # `RequestB` is not emitted and `B/` is untouched.
    self.assertEqual(
        self._listing(),
        {
            "Core": {"Core+Hand.swift"},
            "Shared": {"Shared+Common.swift"},
            "A": {
                "A+RequestA.swift",
                "A+OnlyA.swift",
                "A+OnlyA+Kind.swift",
                "A+ManualChild.swift",
            },
            "B": {"Keep.swift"},
        },
    )
    mock_format.assert_called_once()

  def test_run_placement_ignores_excluded_properties(self, mock_format):
    # Excluding `RequestB.common` omits the property from `RequestB`, but
    # `Common` still stays in `Shared/` because placement uses the unpruned
    # spec graph.
    write_yaml(
        self.overrides,
        {
            "generatorConfig": {
                "backends": [
                    {"prefix": DEVELOPER.prefix, "tag": "gl-developer"}
                ],
                "manualOverrideSchemas": ["Manual"],
                "excludedProperties": {"RequestB": ["common"]},
                "preservedFiles": ["Keep.swift"],
                "output": {
                    "sharedDirectory": "Shared",
                    "surfaces": [
                        {"name": "A", "roots": ["RequestA"]},
                        {"name": "B", "roots": ["RequestB"]},
                    ],
                },
            }
        },
    )
    with contextlib.redirect_stdout(io.StringIO()):
      pipeline.run(self.options)
    self.assertIn("Shared+Common.swift", self._listing()["Shared"])
    self.assertNotIn("A+Common.swift", self._listing()["A"])

  def test_write_layout_types_rejects_filename_collisions(self, mock_format):
    types_by_directory = {
        "Shared": [
            models.SwiftType(name="Common", namespace="", kind="struct"),
        ],
        "GenerateContent": [
            models.SwiftType(
                name="GenerateContentRequest", namespace="", kind="struct"
            ),
            models.SwiftType(name="Request", namespace="", kind="struct"),
        ],
    }
    before = self._listing()
    with self.assertRaisesRegex(ValueError, "collides"):
      pipeline.write_layout_types(
          types_by_directory, self.options, config_lib.GeneratorConfig()
      )
    self.assertEqual(self._listing(), before)
    mock_format.assert_not_called()

  def test_run_rejects_unknown_root_on_deferred_surface(self, mock_format):
    write_yaml(
        self.overrides,
        {
            "generatorConfig": {
                "backends": [
                    {"prefix": DEVELOPER.prefix, "tag": "gl-developer"}
                ],
                "output": {
                    "sharedDirectory": "Shared",
                    "surfaces": [
                        {"name": "A", "roots": ["RequestA"]},
                        {
                            "name": "B",
                            "roots": ["MissingRequestB"],
                            "generate": False,
                        },
                    ],
                },
            }
        },
    )
    before = self._listing()
    with contextlib.redirect_stdout(io.StringIO()):
      with self.assertRaisesRegex(ValueError, r"Surface 'B'.*MissingRequestB"):
        pipeline.run(self.options)
    self.assertEqual(self._listing(), before)
    mock_format.assert_not_called()

  def _enable_namespaces(self, **generator_config):
    with open(self.overrides, encoding="utf-8") as f:
      overrides = yaml.safe_load(f)
    overrides["generatorConfig"]["output"]["namespaces"] = True
    overrides["generatorConfig"].update(generator_config)
    write_yaml(self.overrides, overrides)

  def test_run_with_namespaces_nests_types_in_directories(self, mock_format):
    self._enable_namespaces(spiGroup="WireTypes")
    with contextlib.redirect_stdout(io.StringIO()):
      pipeline.run(self.options)
    self.assertEqual(
        self._listing(),
        {
            "Core": {"Core+Hand.swift"},
            "Shared": {"Shared.swift", "Shared+Common.swift"},
            "A": {
                "A.swift",
                "A+RequestA.swift",
                "A+OnlyA.swift",
                "A+OnlyA+Kind.swift",
                "A+ManualChild.swift",
            },
            "B": {"B.swift", "B+RequestB.swift", "Keep.swift"},
        },
    )
    a_namespace = os.path.join(self.out, "A", "A.swift")
    with open(a_namespace, encoding="utf-8") as f:
      self.assertIn("@_spi(WireTypes) public enum A {}", f.read())
    with open(
        os.path.join(self.out, "A", "A+RequestA.swift"), encoding="utf-8"
    ) as f:
      request = f.read()
    self.assertIn("extension A {", request)
    self.assertIn("  public struct RequestA:", request)
    self.assertIn("public var common: Shared.Common?", request)
    self.assertIn("public var onlyA: A.OnlyA?", request)
    # Manual overrides keep their configured (unqualified) names.
    self.assertIn("public var manual: Manual?", request)
    formatted = mock_format.call_args.args[0]
    self.assertEqual(len(formatted), 9)

  def test_run_with_namespaces_and_generate_false_surface(self, mock_format):
    with open(self.overrides, encoding="utf-8") as f:
      overrides = yaml.safe_load(f)
    overrides["generatorConfig"]["output"]["namespaces"] = True
    overrides["generatorConfig"]["output"]["surfaces"][1]["generate"] = False
    write_yaml(self.overrides, overrides)
    with contextlib.redirect_stdout(io.StringIO()):
      pipeline.run(self.options)
    self.assertEqual(
        self._listing(),
        {
            "Core": {"Core+Hand.swift"},
            "Shared": {"Shared.swift", "Shared+Common.swift"},
            "A": {
                "A.swift",
                "A+RequestA.swift",
                "A+OnlyA.swift",
                "A+OnlyA+Kind.swift",
                "A+ManualChild.swift",
            },
            "B": {"Keep.swift"},
        },
    )
    mock_format.assert_called_once()

  def test_run_forwards_json_types_in_namespaced_layout(self, mock_format):
    with open(self.spec, encoding="utf-8") as f:
      spec = yaml.safe_load(f)
    spec["components"]["schemas"][f"{DEVELOPER.prefix}Common"] = {
        "type": "object",
        "properties": {
            "anything": {},
            "metadata": {"type": "object", "additionalProperties": {}},
            "text": {"type": "string"},
        },
        "oneOf": [{"required": ["text"]}],
    }
    write_yaml(self.spec, spec)
    self._enable_namespaces(
        jsonValueType="Core.JSONValue",
        jsonObjectType="Core.JSONObject",
    )
    with contextlib.redirect_stdout(io.StringIO()):
      pipeline.run(self.options)
    with open(
        os.path.join(self.out, "Shared", "Shared+Common.swift"),
        encoding="utf-8",
    ) as f:
      common = f.read()
    self.assertIn("package var anything: Core.JSONValue?", common)
    self.assertIn("package var metadata: Core.JSONObject?", common)
    self.assertIn("case unrecognized([String: Core.JSONValue])", common)
    self.assertIn(
        "dynamicContainer.decode(Core.JSONValue.self, forKey: key)", common
    )
    mock_format.assert_called_once()

  def test_run_unifies_backend_field_aliases_end_to_end(self, mock_format):
    with open(self.spec, encoding="utf-8") as f:
      spec = yaml.safe_load(f)
    spec["components"]["schemas"][f"{DEVELOPER.prefix}RequestA"] = {
        "type": "object",
        "properties": {
            "citationSources": {
                "type": "array",
                "items": {"type": "string"},
                "description": "Developer citations.",
            }
        },
    }
    spec["components"]["schemas"][f"{ENTERPRISE.prefix}RequestA"] = {
        "type": "object",
        "properties": {
            "citations": {
                "type": "array",
                "items": {"type": "string"},
                "description": "Enterprise citations.",
            }
        },
    }
    write_yaml(self.spec, spec)
    self._enable_namespaces(
        backends=[
            {"prefix": DEVELOPER.prefix, "tag": DEVELOPER.tag},
            {"prefix": ENTERPRISE.prefix, "tag": ENTERPRISE.tag},
        ],
        backendFieldAliases={
            "RequestA": {
                "citations": {
                    DEVELOPER.tag: "citationSources",
                    ENTERPRISE.tag: "citations",
                }
            }
        },
    )
    with contextlib.redirect_stdout(io.StringIO()) as out:
      pipeline.run(self.options)
    self.assertNotIn("Warning:", out.getvalue())
    with open(
        os.path.join(self.out, "A", "A+RequestA.swift"), encoding="utf-8"
    ) as f:
      request = f.read()
    self.assertIn("package var citations: [String]?", request)
    self.assertNotIn("package var citationSources:", request)
    self.assertNotIn("not supported", request)
    self.assertIn("case citationSources", request)
    self.assertIn("case citations", request)
    self.assertIn(".geminiWireBackend", request)
    mock_format.assert_called_once()

  def test_run_rejects_namespace_option_with_namespaced_layout(
      self, mock_format
  ):
    self._enable_namespaces()
    options = dataclasses.replace(self.options, namespace="NS")
    before = self._listing()
    with contextlib.redirect_stdout(io.StringIO()):
      with self.assertRaisesRegex(ValueError, "--namespace"):
        pipeline.run(options)
    self.assertEqual(self._listing(), before)
    mock_format.assert_not_called()


class TestNamespacedSchemaNames(unittest.TestCase):

  def test_strips_redundant_directory_prefix(self):
    assignments = {
        "BidiGenerateContentSetup": "BidiGenerateContent",
        "BidiGenerateContentServerContent.TurnReason": "BidiGenerateContent",
        "GoAway": "BidiGenerateContent",
        "Part.MediaResolution": "Shared",
        # Not followed by an uppercase letter, so not a prefix.
        "Sharedness": "Shared",
        # Would leave a reserved nested type name.
        "SharedType": "Shared",
        # Nothing would remain.
        "Shared": "Shared",
    }
    self.assertEqual(
        pipeline.namespaced_schema_names(assignments, assignments),
        {
            "BidiGenerateContentSetup": "BidiGenerateContent.Setup",
            "BidiGenerateContentServerContent.TurnReason": (
                "BidiGenerateContent.ServerContent.TurnReason"
            ),
            "GoAway": "BidiGenerateContent.GoAway",
            "Part.MediaResolution": "Shared.Part.MediaResolution",
            "Sharedness": "Shared.Sharedness",
            "SharedType": "Shared.SharedType",
            "Shared": "Shared.Shared",
        },
    )

  def test_only_qualifies_requested_schemas(self):
    assignments = {"A": "Shared", "Manual": "Shared"}
    self.assertEqual(
        pipeline.namespaced_schema_names(assignments, ["A"]),
        {"A": "Shared.A"},
    )

  def test_rejects_colliding_names(self):
    assignments = {"BidiUsage": "Bidi", "Usage": "Bidi"}
    with self.assertRaisesRegex(ValueError, "Bidi.Usage"):
      pipeline.namespaced_schema_names(assignments, assignments)


class TestGroupByNamespace(unittest.TestCase):

  def setUp(self):
    super().setUp()
    self.layout = config_lib.OutputLayout(
        "Shared", (config_lib.Surface("A", ("RequestA",)),)
    )

  def test_groups_by_outermost_namespace(self):
    types = [
        models.SwiftType(name="Request", namespace="A", kind="struct"),
        models.SwiftType(name="Kind", namespace="A.Request", kind="enum"),
        models.SwiftType(name="Content", namespace="Shared", kind="struct"),
    ]
    grouped = pipeline.group_by_namespace(types, self.layout)
    self.assertEqual(
        {d: [t.name for t in ts] for d, ts in grouped.items()},
        {"Shared": ["Content"], "A": ["Request", "Kind"]},
    )

  def test_rejects_types_outside_layout_namespaces(self):
    types = [models.SwiftType(name="Stray", namespace="", kind="struct")]
    with self.assertRaisesRegex(ValueError, "Stray"):
      pipeline.group_by_namespace(types, self.layout)


class TestAssignDirectories(unittest.TestCase):

  def test_nested_types_follow_outermost_assigned_type(self):
    layout = config_lib.OutputLayout(
        "Shared",
        (
            config_lib.Surface("A", ("RequestA",)),
            config_lib.Surface("B", ("RequestB",)),
        ),
    )
    assignments = {"Candidate": "A", "Orphan.Nested": "B"}
    types = {
        name: models.SwiftType(name=name, namespace=namespace, kind="enum")
        for name, namespace in (
            ("Candidate", ""),
            ("FinishReason", "NS.Candidate"),
            ("Level", "NS.Orphan.Nested"),
            ("Unknown", ""),
        )
    }

    grouped = pipeline.assign_directories(
        list(types.values()), assignments, layout, root_namespace="NS"
    )

    self.assertEqual(
        {d: [t.name for t in ts] for d, ts in grouped.items()},
        {
            "Shared": ["Unknown"],
            "A": ["Candidate", "FinishReason"],
            "B": ["Level"],
        },
    )


def copy_with_property(schema, name, prop):
  """Returns a deep copy of schema with an extra property added."""
  result = yaml.safe_load(yaml.safe_dump(schema))
  result["properties"][name] = prop
  return result


def write_yaml(path, data):
  with open(path, "w", encoding="utf-8") as f:
    yaml.safe_dump(data, f)
