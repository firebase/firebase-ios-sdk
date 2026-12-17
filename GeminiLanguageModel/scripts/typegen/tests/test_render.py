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

"""Unit tests for swift_typegen.render (no filesystem output)."""

import os
import unittest

from swift_typegen import models
from swift_typegen import render

TEMPLATES_DIR = os.path.abspath(
    os.path.join(os.path.dirname(__file__), "..", "templates")
)


def _render(
    renderer: render.SwiftRenderer, st: models.SwiftType
) -> tuple[str, str]:
  """Renders `st`, failing the test if the renderer skips it."""
  result = renderer.render(st)
  if result is None:
    raise AssertionError(f"{st.name} was not rendered")
  return result


class TestTemplateRendering(unittest.TestCase):
  """Test suite for Jinja2 template rendering."""

  def test_render_struct_with_properties_and_oneof(self):
    st = models.SwiftType(
        name="TestConfig",
        namespace="GoogleAI",
        kind="struct",
        description="Configuration for tests.",
    )
    st.properties = [
        models.SwiftProperty(
            swift_name="temperature",
            json_name="temperature",
            swift_type="Double",
            description="Controls randomness.",
        ),
        models.SwiftProperty(
            swift_name="topK",
            json_name="top_k",
            swift_type="Int",
            description="Top-k sampling threshold.",
        ),
    ]
    st.has_oneof = True
    st.oneof_name = "Data"
    st.oneof_properties = [
        models.SwiftProperty(
            swift_name="text",
            json_name="text",
            swift_type="String",
        ),
    ]

    renderer = render.SwiftRenderer(
        TEMPLATES_DIR,
        access_level="package",
        root_namespace="GoogleAI",
        shared_models_target="InternalSharedDataModels",
    )
    filename, content = _render(renderer, st)

    self.assertEqual(filename, "TestConfig.swift")
    self.assertIn("package import InternalSharedDataModels", content)
    self.assertIn("/// Configuration for tests.", content)
    self.assertIn(
        "package struct TestConfig: Codable, Sendable, Equatable, Hashable,"
        " Buildable",
        content,
    )
    self.assertIn("/// Controls randomness.", content)
    self.assertIn("package var temperature: Double?", content)
    self.assertIn("package enum Data: Sendable, Equatable, Hashable", content)
    self.assertIn("case text(String)", content)
    self.assertIn("case temperature", content)
    self.assertIn('case topK = "top_k"', content)

  def test_render_empty_struct(self):
    st = models.SwiftType(
        name="EmptyStruct",
        namespace="GoogleAI",
        kind="struct",
        description="An empty struct.",
    )
    renderer = render.SwiftRenderer(
        TEMPLATES_DIR, access_level="package", root_namespace="GoogleAI"
    )
    filename, content = _render(renderer, st)

    self.assertEqual(filename, "EmptyStruct.swift")
    self.assertIn(
        "package struct EmptyStruct: Codable, Sendable, Equatable,"
        " Hashable, Buildable",
        content,
    )
    self.assertIn("package init() {}", content)
    self.assertNotIn("enum CodingKeys", content)

  def test_render_struct_with_const_property_defaults_when_missing(self):
    st = models.SwiftType(name="Schema", namespace="GoogleAI", kind="struct")
    st.properties = [
        models.SwiftProperty(
            swift_name="kind",
            json_name="kind",
            swift_type="String",
            is_required=True,
            is_const=True,
            const_value='"OBJECT"',
        ),
        models.SwiftProperty(
            swift_name="title",
            json_name="title",
            swift_type="String",
        ),
    ]
    renderer = render.SwiftRenderer(
        TEMPLATES_DIR, access_level="package", root_namespace="GoogleAI"
    )
    _, content = _render(renderer, st)

    self.assertIn('package var kind: String = "OBJECT"', content)
    self.assertIn("package init(from decoder: any Decoder)", content)
    self.assertIn(
        "self.kind = (try container.decodeIfPresent(String.self,"
        ' forKey: .kind)) ?? "OBJECT"',
        content,
    )
    self.assertIn("try container.encode(self.kind, forKey: .kind)", content)
    self.assertIn(
        "try container.encodeIfPresent(self.title, forKey: .title)", content
    )
    self.assertNotIn("DynamicCodingKey", content)
    self.assertNotIn("unrecognized", content)

  def test_render_enum_with_cases_and_deprecation(self):
    et = models.SwiftType(
        name="TestEnum",
        namespace="GoogleAI",
        kind="enum",
        description="Test enum description.",
    )
    et.cases = [
        models.SwiftEnumCase(
            swift_name="activeCase",
            raw_value="ACTIVE",
            description="Active case.",
        ),
        models.SwiftEnumCase(
            swift_name="deprecatedCase",
            raw_value="DEPRECATED",
            description="Deprecated case.",
            is_deprecated=True,
        ),
    ]
    renderer = render.SwiftRenderer(
        TEMPLATES_DIR, access_level="public", root_namespace="GoogleAI"
    )
    filename, content = _render(renderer, et)

    self.assertEqual(filename, "TestEnum.swift")
    self.assertIn(
        "public enum TestEnum: Codable, Sendable, Equatable, Hashable",
        content,
    )
    self.assertIn("case activeCase", content)
    # Deprecation markers are only emitted for compilers that can
    # suppress them with `@diagnose`.
    self.assertIn(
        "    #if hasAttribute(diagnose)\n"
        "      @available(*, deprecated)\n"
        "    #endif\n"
        "    case deprecatedCase\n",
        content,
    )
    self.assertIn("case unrecognized(_ value: String)", content)
    self.assertIn("extension GoogleAI.TestEnum: RawRepresentable", content)
    self.assertIn('case .activeCase: "ACTIVE"', content)
    self.assertIn('case .deprecatedCase: "DEPRECATED"', content)
    # Deprecated cases decode in the main switch, with deprecation
    # warnings suppressed by `@diagnose` on Swift 6.4+ compilers.
    self.assertIn(
        "  #if hasAttribute(diagnose)\n"
        "    @diagnose(DeprecatedDeclaration, as: ignored)\n"
        "  #endif\n"
        "  public init(rawValue: String) {\n",
        content,
    )
    self.assertIn('case "ACTIVE": self = .activeCase', content)
    self.assertIn('case "DEPRECATED": self = .deprecatedCase', content)
    self.assertIn("default: self = .unrecognized(rawValue)", content)
    self.assertNotIn("DeprecatedCaseDecoding", content)

  def test_render_enum_without_deprecated_cases_omits_diagnose(self):
    et = models.SwiftType(name="Plain", namespace="", kind="enum")
    et.cases = [models.SwiftEnumCase(swift_name="one", raw_value="ONE")]
    renderer = render.SwiftRenderer(
        TEMPLATES_DIR, access_level="package", root_namespace=""
    )
    _, content = _render(renderer, et)
    self.assertIn("default: self = .unrecognized(rawValue)", content)
    self.assertNotIn("@diagnose", content)
    self.assertNotIn("hasAttribute", content)

  def test_render_deprecated_enum_guards_raw_representable_extension(self):
    et = models.SwiftType(
        name="LegacyKind",
        namespace="Shared",
        kind="enum",
        is_deprecated=True,
    )
    et.cases = [models.SwiftEnumCase(swift_name="one", raw_value="ONE")]
    renderer = render.SwiftRenderer(
        TEMPLATES_DIR, access_level="public", root_namespace=""
    )
    _, content = _render(renderer, et)
    self.assertIn(
        "  #if hasAttribute(diagnose)\n"
        "    @available(*, deprecated)\n"
        "  #endif\n"
        "  public enum LegacyKind:",
        content,
    )
    self.assertIn(
        "#if hasAttribute(diagnose)\n"
        "  @diagnose(DeprecatedDeclaration, as: ignored)\n"
        "#endif\n"
        "extension Shared.LegacyKind: RawRepresentable {\n",
        content,
    )

  def test_render_struct_guards_deprecation_markers(self):
    st = models.SwiftType(
        name="Legacy", namespace="", kind="struct", is_deprecated=True
    )
    st.properties = [
        models.SwiftProperty(
            swift_name="oldField",
            json_name="oldField",
            swift_type="String",
            is_deprecated=True,
        )
    ]
    renderer = render.SwiftRenderer(
        TEMPLATES_DIR, access_level="package", root_namespace=""
    )
    _, content = _render(renderer, st)
    self.assertIn(
        "  #if hasAttribute(diagnose)\n"
        "    @available(*, deprecated)\n"
        "  #endif\n"
        "  package struct Legacy:",
        content,
    )
    self.assertIn(
        "    #if hasAttribute(diagnose)\n"
        "      @available(*, deprecated)\n"
        "    #endif\n"
        "    package var oldField: String?\n",
        content,
    )

  def test_render_struct_with_explicit_codable_guards_deprecated_props(self):
    st = models.SwiftType(name="LegacyConst", namespace="", kind="struct")
    st.properties = [
        models.SwiftProperty(
            swift_name="kind",
            json_name="kind",
            swift_type="String",
            is_const=True,
            const_value='"LEGACY"',
        ),
        models.SwiftProperty(
            swift_name="oldField",
            json_name="oldField",
            swift_type="String",
            is_deprecated=True,
        ),
    ]
    renderer = render.SwiftRenderer(
        TEMPLATES_DIR, access_level="package", root_namespace=""
    )
    _, content = _render(renderer, st)
    self.assertIn(
        "    #if hasAttribute(diagnose)\n"
        "      @diagnose(DeprecatedDeclaration, as: ignored)\n"
        "    #endif\n"
        "    package init(from decoder: any Decoder) throws {\n",
        content,
    )
    self.assertIn(
        "    #if hasAttribute(diagnose)\n"
        "      @diagnose(DeprecatedDeclaration, as: ignored)\n"
        "    #endif\n"
        "    package func encode(to encoder: any Encoder) throws {\n",
        content,
    )

  def test_render_unknown_kind_returns_none(self):
    st = models.SwiftType(name="Thing", namespace="", kind="class")
    renderer = render.SwiftRenderer(
        TEMPLATES_DIR, access_level="package", root_namespace=""
    )
    self.assertIsNone(renderer.render(st))

  def test_rendered_files_include_do_not_edit_notice(self):
    renderer = render.SwiftRenderer(
        TEMPLATES_DIR, access_level="package", root_namespace="GoogleAI"
    )
    enum_type = models.SwiftType(name="Kind", namespace="GoogleAI", kind="enum")
    enum_type.cases = [models.SwiftEnumCase(swift_name="a", raw_value="A")]
    for st in (
        models.SwiftType(name="Thing", namespace="GoogleAI", kind="struct"),
        enum_type,
    ):
      with self.subTest(kind=st.kind):
        _, content = _render(renderer, st)
        self.assertIn(
            "// limitations under the License.\n\n// DO NOT EDIT."
            " This file is generated by"
            " GeminiLanguageModel/scripts/typegen;",
            content,
        )

  def test_output_filename_joins_nested_namespaces(self):
    st = models.SwiftType(
        name="`Type`", namespace="GoogleAI.Schema.Items", kind="enum"
    )
    self.assertEqual(
        render.output_filename(st, root_namespace="GoogleAI"),
        "Schema+Items+Type.swift",
    )

  def test_output_filename_prepends_file_prefix(self):
    nested = models.SwiftType(
        name="FinishReason", namespace="Candidate", kind="enum"
    )
    top_level = models.SwiftType(name="Candidate", namespace="", kind="struct")
    self.assertEqual(
        render.output_filename(
            nested, root_namespace="", file_prefix="GenerateContent"
        ),
        "GenerateContent+Candidate+FinishReason.swift",
    )
    self.assertEqual(
        render.output_filename(
            top_level, root_namespace="", file_prefix="Shared"
        ),
        "Shared+Candidate.swift",
    )

  def test_output_filename_strips_redundant_file_prefix(self):
    req = models.SwiftType(
        name="GenerateContentRequest", namespace="", kind="struct"
    )
    nested = models.SwiftType(
        name="Mode", namespace="GenerateContentRequest", kind="enum"
    )
    exact = models.SwiftType(
        name="GenerateContent", namespace="", kind="struct"
    )
    reserved = models.SwiftType(
        name="GenerateContentType", namespace="", kind="enum"
    )
    self.assertEqual(
        render.output_filename(
            req, root_namespace="", file_prefix="GenerateContent"
        ),
        "GenerateContent+Request.swift",
    )
    self.assertEqual(
        render.output_filename(
            nested, root_namespace="", file_prefix="GenerateContent"
        ),
        "GenerateContent+Request+Mode.swift",
    )
    # Exact match or reserved nested type name ('Type') keeps the full name.
    self.assertEqual(
        render.output_filename(
            exact, root_namespace="", file_prefix="GenerateContent"
        ),
        "GenerateContent+GenerateContent.swift",
    )
    self.assertEqual(
        render.output_filename(
            reserved, root_namespace="", file_prefix="GenerateContent"
        ),
        "GenerateContent+GenerateContentType.swift",
    )

  def test_renderer_uses_file_prefix(self):
    renderer = render.SwiftRenderer(
        TEMPLATES_DIR,
        access_level="package",
        root_namespace="",
        file_prefix="Shared",
    )
    filename, _ = _render(
        renderer,
        models.SwiftType(name="Thing", namespace="", kind="struct"),
    )
    self.assertEqual(filename, "Shared+Thing.swift")


class TestSPIRendering(unittest.TestCase):
  """Tests for `@_spi` access and namespace declarations."""

  def setUp(self):
    super().setUp()
    self.renderer = render.SwiftRenderer(
        TEMPLATES_DIR,
        access_level="package",
        root_namespace="",
        spi_group="WireTypes",
        json_value_type="Core.JSONValue",
    )

  def test_top_level_types_are_spi(self):
    st = models.SwiftType(name="Thing", namespace="", kind="struct")
    st.properties = [
        models.SwiftProperty(
            swift_name="name", json_name="name", swift_type="String"
        )
    ]
    _, content = _render(self.renderer, st)
    self.assertIn(
        "@_spi(WireTypes) public struct Thing: Codable, Sendable,", content
    )
    self.assertIn("  public var name: String?", content)
    self.assertNotIn("package", content)

  def test_top_level_enum_is_spi(self):
    st = models.SwiftType(name="Kind", namespace="", kind="enum")
    st.cases = [models.SwiftEnumCase(swift_name="one", raw_value="ONE")]
    _, content = _render(self.renderer, st)
    self.assertIn(
        "@_spi(WireTypes) public enum Kind: Codable, Sendable, Equatable,"
        " Hashable {",
        content,
    )
    self.assertIn("extension Kind: RawRepresentable {", content)
    self.assertIn("  public var rawValue: String {", content)
    self.assertIn("  public init(rawValue: String) {", content)
    self.assertEqual(content.count("@_spi"), 1)
    self.assertNotIn("package", content)

  def test_namespaced_types_inherit_spi(self):
    st = models.SwiftType(name="Kind", namespace="Shared", kind="enum")
    st.cases = [models.SwiftEnumCase(swift_name="one", raw_value="ONE")]
    filename, content = _render(self.renderer, st)
    self.assertEqual(filename, "Shared+Kind.swift")
    self.assertIn("extension Shared {", content)
    self.assertIn(
        "  public enum Kind: Codable, Sendable, Equatable, Hashable {",
        content,
    )
    self.assertNotIn("@_spi", content)
    self.assertIn("extension Shared.Kind: RawRepresentable {", content)
    self.assertIn("  public var rawValue: String {", content)

  def test_oneof_unrecognized_uses_json_value_type(self):
    st = models.SwiftType(name="Message", namespace="Bidi", kind="struct")
    st.has_oneof = True
    st.oneof_name = "MessageData"
    st.oneof_properties = [
        models.SwiftProperty(
            swift_name="setup", json_name="setup", swift_type="Bidi.Setup"
        )
    ]
    _, content = _render(self.renderer, st)
    self.assertIn("case setup(Bidi.Setup)", content)
    self.assertIn("case unrecognized([String: Core.JSONValue])", content)
    self.assertIn(
        "dynamicContainer.decode(Core.JSONValue.self, forKey: key)",
        content,
    )
    self.assertNotIn(" JSONValue", content)

  def test_oneof_uses_custom_property_and_enum_names(self):
    st = models.SwiftType(
        name="ClientMessage", namespace="BidiGenerateContent", kind="struct"
    )
    st.has_oneof = True
    st.oneof_name = "MessageType"
    st.oneof_property_name = "messageType"
    st.oneof_properties = [
        models.SwiftProperty(
            swift_name="setup", json_name="setup", swift_type="Setup"
        )
    ]
    _, content = _render(self.renderer, st)
    self.assertIn(
        "public enum MessageType: Sendable, Equatable, Hashable {", content
    )
    self.assertIn("public var messageType: MessageType?", content)
    self.assertIn("self.messageType = .setup(setup)", content)
    self.assertIn(
        "self.messageType = unrecognizedFields.isEmpty ? nil :"
        " .unrecognized(unrecognizedFields)",
        content,
    )
    self.assertIn("switch self.messageType {", content)
    self.assertNotIn("var data:", content)
    self.assertNotIn("self.data", content)
    self.assertNotIn("switch data", content)

  def test_render_namespace(self):
    filename, content = self.renderer.render_namespace(
        "Shared", "Types used by more than one surface."
    )
    self.assertEqual(filename, "Shared.swift")
    self.assertIn(
        "/// Types used by more than one surface.\n"
        "@_spi(WireTypes) public enum Shared {}\n",
        content,
    )

  def test_render_namespace_without_spi_uses_access_level(self):
    renderer = render.SwiftRenderer(
        TEMPLATES_DIR, access_level="package", root_namespace=""
    )
    _, content = renderer.render_namespace("Shared", "Shared types.")
    self.assertIn("package enum Shared {}", content)

  def test_render_struct_with_backend_aliased_property(self):
    st = models.SwiftType(
        name="CitationMetadata",
        namespace="GenerateContent",
        kind="struct",
    )
    st.properties = [
        models.SwiftProperty(
            swift_name="citations",
            json_name="citationSources",
            swift_type="[GenerateContent.Citation]",
            developer_json_name="citationSources",
            enterprise_json_name="citations",
            developer_coding_key="citationSources",
            enterprise_coding_key="citations",
        ),
        models.SwiftProperty(
            swift_name="extra",
            json_name="extra",
            swift_type="String",
        ),
        models.SwiftProperty(
            swift_name="backend",
            json_name="backend",
            swift_type="String",
        ),
    ]
    _, content = _render(self.renderer, st)
    self.assertIn("public var citations: [GenerateContent.Citation]?", content)
    self.assertIn("public var extra: String?", content)
    self.assertIn("public var backend: String?", content)
    self.assertIn("case citationSources\n", content)
    self.assertIn("case citations\n", content)
    self.assertIn(
        "let backend = decoder.userInfo[.geminiWireBackend] as?"
        " Core.WireBackend",
        content,
    )
    self.assertIn("case .enterpriseAPI:", content)
    self.assertIn(
        "try container.decodeIfPresent([GenerateContent.Citation].self,"
        " forKey: .citations)",
        content,
    )
    self.assertIn(
        "?? container.decodeIfPresent([GenerateContent.Citation].self,"
        " forKey: .citationSources)",
        content,
    )
    self.assertIn(
        "let backend = encoder.userInfo[.geminiWireBackend] as?"
        " Core.WireBackend ?? .developerAPI",
        content,
    )
    self.assertIn(
        "try container.encodeIfPresent(self.citations, forKey:"
        " .citationSources)",
        content,
    )
    self.assertIn(
        "try container.encodeIfPresent(self.citations, forKey: .citations)",
        content,
    )
    self.assertIn(
        "try container.encodeIfPresent(self.backend, forKey: .backend)",
        content,
    )

  def test_render_struct_with_explicit_aliased_coding_keys(self):
    st = models.SwiftType(name="Item", namespace="Shared", kind="struct")
    st.properties = [
        models.SwiftProperty(
            swift_name="value",
            json_name="foo_bar",
            swift_type="String",
            developer_json_name="foo_bar",
            enterprise_json_name="fooBar",
            developer_coding_key="valueDeveloper",
            enterprise_coding_key="valueEnterprise",
        )
    ]
    _, content = _render(self.renderer, st)
    self.assertIn('case valueDeveloper = "foo_bar"', content)
    self.assertIn('case valueEnterprise = "fooBar"', content)
