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

"""Generator configuration loaded from the overrides YAML file."""

from __future__ import annotations

import dataclasses
from typing import Any

from swift_typegen import naming
import yaml

# Extension tags used for 'x-<tag>-*' provenance fields on merged schemas.
# The set is closed: merge.py and docc.py read the provenance fields of these
# specific tags, so supporting another backend requires code changes, not just
# configuration.
DEVELOPER_TAG = "gl-developer"
ENTERPRISE_TAG = "ai-enterprise"
BACKEND_TAGS = (DEVELOPER_TAG, ENTERPRISE_TAG)


def provenance_key(tag: str, field_name: str) -> str:
  """Returns the extension key recording a backend's provenance for a field.

  Tags contain hyphens, so keys must be built (or matched against
  BACKEND_TAGS) rather than parsed by splitting on '-'.

  Args:
      tag: A backend tag from BACKEND_TAGS.
      field_name: The provenance field: 'description', 'enum', or
        'original-name'.

  Returns:
      The 'x-<tag>-<field_name>' extension key.
  """
  return f"x-{tag}-{field_name}"


@dataclasses.dataclass(frozen=True)
class Backend:
  """A backend whose schemas share a vendor prefix in the OpenAPI spec.

  Attributes:
      prefix: Schema name prefix to strip (e.g.
        'GoogleAiGenerativelanguageV1beta').
      tag: Provenance extension tag: 'gl-developer' (Gemini Developer API) or
        'ai-enterprise' (Gemini Enterprise Agent Platform).
  """

  prefix: str
  tag: str

  def __post_init__(self) -> None:
    if not self.prefix:
      raise ValueError("Backend prefix must be non-empty.")
    if self.tag not in BACKEND_TAGS:
      raise ValueError(
          f"Backend tag for prefix '{self.prefix}' must be one of"
          f" {BACKEND_TAGS}, got '{self.tag}'."
      )


def _is_swift_identifier(name: Any) -> bool:
  """Returns whether name is a non-keyword Swift identifier."""
  return (
      isinstance(name, str)
      and name != "_"
      and name.isidentifier()
      and name not in naming.SWIFT_KEYWORDS
  )


# Type names that cannot be declared as nested Swift types even when escaped.
RESERVED_NESTED_TYPE_NAMES = frozenset({"Type", "Protocol", "Self"})


def _validate_nested_type_renames(renames: dict[str, str]) -> None:
  """Validates generatorConfig.nestedTypeRenames keys and target type names."""
  for key, target in renames.items():
    if not isinstance(key, str) or "." not in key:
      raise ValueError(
          "generatorConfig.nestedTypeRenames key must be"
          f" '<EnclosingType>.<DefaultName>', got {key!r}."
      )
    enclosing, default_name = key.rsplit(".", 1)
    if (
        not enclosing
        or not default_name
        or any(c.isspace() for c in enclosing)
        or any(c.isspace() for c in default_name)
    ):
      raise ValueError(
          "generatorConfig.nestedTypeRenames key must be"
          f" '<EnclosingType>.<DefaultName>', got {key!r}."
      )
    if not _is_swift_identifier(target) or target in RESERVED_NESTED_TYPE_NAMES:
      raise ValueError(
          f"generatorConfig.nestedTypeRenames['{key}'] must be a valid nested"
          f" Swift type name, got {target!r}."
      )


def _parse_nested_type_renames(raw: Any) -> dict[str, str]:
  """Parses and validates generatorConfig.nestedTypeRenames."""
  if raw is None:
    return {}
  if not isinstance(raw, dict):
    raise ValueError(
        f"generatorConfig.nestedTypeRenames must be a mapping, got {raw!r}."
    )
  _validate_nested_type_renames(raw)
  return dict(raw)


@dataclasses.dataclass(frozen=True)
class BackendFieldAlias:
  """Maps backend-specific wire (JSON) property names to one Swift property.

  Attributes:
      developer_json_name: Wire property name in the Gemini Developer API.
      enterprise_json_name: Wire property name in the Gemini Enterprise Agent
        Platform.
  """

  developer_json_name: str
  enterprise_json_name: str

  def __post_init__(self) -> None:
    if (
        not isinstance(self.developer_json_name, str)
        or not self.developer_json_name
    ):
      raise ValueError(
          "BackendFieldAlias.developer_json_name must be a non-empty string,"
          f" got {self.developer_json_name!r}."
      )
    if (
        not isinstance(self.enterprise_json_name, str)
        or not self.enterprise_json_name
    ):
      raise ValueError(
          "BackendFieldAlias.enterprise_json_name must be a non-empty string,"
          f" got {self.enterprise_json_name!r}."
      )
    if self.developer_json_name == self.enterprise_json_name:
      raise ValueError(
          "BackendFieldAlias wire names must differ across backends, got"
          f" {self.developer_json_name!r}."
      )


@dataclasses.dataclass(frozen=True)
class OneOfConfig:
  """Configuration for a polymorphic oneOf union on a schema.

  Attributes:
      properties: Wire (JSON) property names belonging to the union.
      property: Swift property name holding the union value (defaults to
        'data').
      enum_name: Optional Swift nested enum name. When empty, defaults to
        ``<StructName>Data`` when ``property`` is ``'data'``, or UpperCamelCase
        of ``property`` otherwise.
  """

  properties: tuple[str, ...]
  property: str = "data"
  enum_name: str = ""

  def __post_init__(self) -> None:
    if (
        not isinstance(self.properties, tuple)
        or not self.properties
        or not all(isinstance(p, str) and p for p in self.properties)
    ):
      raise ValueError(
          "OneOfConfig.properties must be a non-empty tuple of non-empty"
          f" strings, got {self.properties!r}."
      )
    if not _is_swift_identifier(self.property):
      raise ValueError(
          "OneOfConfig.property must be a Swift identifier, got"
          f" {self.property!r}."
      )
    if self.enum_name and (
        not _is_swift_identifier(self.enum_name)
        or self.enum_name in RESERVED_NESTED_TYPE_NAMES
    ):
      raise ValueError(
          "OneOfConfig.enum_name must be a valid nested Swift type name, got"
          f" {self.enum_name!r}."
      )
    if self.enum_name == self.property:
      raise ValueError(
          "OneOfConfig.enum_name and OneOfConfig.property cannot be the same,"
          f" got {self.enum_name!r}."
      )


def _validate_directory_name(name: Any, field_name: str) -> None:
  """Raises if name is not a usable output directory and filename prefix.

  Args:
      name: The configured name.
      field_name: Config field name used in the error message.

  Raises:
      ValueError: If name is empty, not a string, or contains a path
          separator or the '+' filename component separator.
  """
  if (
      not isinstance(name, str)
      or not name
      or any(c in name for c in ("/", "\\", "+", "."))
  ):
    raise ValueError(
        f"{field_name} must be a non-empty name without '/', '\\', '+',"
        f" or '.', got {name!r}."
    )


@dataclasses.dataclass(frozen=True)
class Surface:
  """An RPC surface whose exclusively reachable schemas share a directory.

  Attributes:
      name: Output subdirectory name, also used as the generated file name
        prefix (e.g. 'GenerateContent' writes
        'GenerateContent/GenerateContent+Candidate.swift').
      roots: Root schema names (after prefix stripping and renaming) whose
        transitive references belong to this surface.
      generate: Whether to emit Swift types for this surface. When False, the
        surface still participates in `shared_directory` placement so enabling
        generation later does not move existing files, but no directory or
        surface-exclusive files are written.
  """

  name: str
  roots: tuple[str, ...]
  generate: bool = True

  def __post_init__(self) -> None:
    _validate_directory_name(self.name, "Surface name")
    if not self.roots:
      raise ValueError(f"Surface '{self.name}' must list at least one root.")
    if not isinstance(self.generate, bool):
      raise ValueError(
          f"Surface '{self.name}' generate must be a boolean, got"
          f" {self.generate!r}."
      )


@dataclasses.dataclass(frozen=True)
class OutputLayout:
  """Partitions generated types into per-surface and shared directories.

  A schema reachable from exactly one surface's roots is written to that
  surface's directory; a schema reachable from more than one surface is
  written to `shared_directory`. Each directory name is also the generated
  file name prefix.

  Attributes:
      shared_directory: Directory for schemas used by multiple surfaces.
      surfaces: Surfaces in configuration order.
      namespaces: Whether each directory is also a Swift namespace (a caseless
        enum of the same name). Generated types are then nested in their
        directory's namespace, with a redundant leading directory name dropped
        from type names (e.g. 'GenerateContentRequest' becomes
        'GenerateContent.Request').
  """

  shared_directory: str
  surfaces: tuple[Surface, ...]
  namespaces: bool = False

  def __post_init__(self) -> None:
    _validate_directory_name(self.shared_directory, "output.sharedDirectory")
    if not isinstance(self.namespaces, bool):
      raise ValueError(
          f"output.namespaces must be a boolean, got {self.namespaces!r}."
      )
    if not self.surfaces:
      raise ValueError("output.surfaces must list at least one surface.")
    names = [s.name for s in self.surfaces]
    duplicates = sorted({n for n in names if names.count(n) > 1})
    if duplicates:
      raise ValueError(f"Duplicate output surface name(s): {duplicates}.")
    if self.shared_directory in names:
      raise ValueError(
          f"output.sharedDirectory '{self.shared_directory}' must not"
          " also be a surface name."
      )
    if not any(s.generate for s in self.surfaces):
      raise ValueError(
          "output.surfaces must enable 'generate' on at least one surface."
      )
    if self.namespaces:
      for field_name, directory in (
          ("output.sharedDirectory", self.shared_directory),
          *((f"Surface '{s.name}'", s.name) for s in self.surfaces),
      ):
        if not _is_swift_identifier(directory):
          raise ValueError(
              f"{field_name} must be a Swift identifier when"
              f" output.namespaces is true, got {directory!r}."
          )

  @property
  def roots(self) -> tuple[str, ...]:
    """Returns generated surfaces' roots, de-duplicated in config order."""
    return tuple(
        dict.fromkeys(r for s in self.surfaces if s.generate for r in s.roots)
    )

  @property
  def directories(self) -> tuple[str, ...]:
    """Returns generator-owned directories, shared directory first."""
    return (
        self.shared_directory,
        *(s.name for s in self.surfaces if s.generate),
    )


@dataclasses.dataclass
class GeneratorConfig:
  """Configuration options and overrides for Swift type generation.

  Attributes:
      type_overrides: Schema reference to Swift type string overrides.
      property_type_overrides: Property-specific type overrides.
      excluded_schemas: Set of schema names to exclude from generation.
      manual_override_schemas: Schema names manually implemented elsewhere.
      type_divergences_resolutions: Resolutions for diverging property types.
      rename_mappings: Schema and reference renaming mappings.
      nested_type_renames: Renames for inline nested Swift types, keyed by
        '<EnclosingType>.<DefaultName>'.
      excluded_properties: Mapping of schema name to set of property names to
        exclude.
      oneofs: Mapping of schema name to polymorphic oneOf union configuration.
      backend_field_aliases: Mapping of schema name to unified Swift property
        names and their per-backend JSON property names.
      backends: Backends to strip and merge. Prefixes and tags must be unique.
        List order is not significant: backends are always merged in
        BACKEND_TAGS order (Developer API first).
      preserved_files: Hand-written file names in the output directory that must
        never be pruned as stale.
      output_layout: Optional multi-directory output layout. When None, all
        types are written to a single output directory without file name
        prefixes.
      spi_group: Optional `@_spi` group name. When set, generated declarations
        are `public` and top-level declarations (namespace enums, or types
        without a namespace) are marked `@_spi(<spi_group>)`, overriding the
        access level option.
      json_value_type: Swift type for arbitrary JSON values.
      json_object_type: Swift type for JSON objects (maps of `json_value_type`).
        Defaults to 'JSONObject' when `json_value_type` is 'JSONValue', or
        '[String: <json_value_type>]' otherwise.
  """

  type_overrides: dict[str, str] = dataclasses.field(default_factory=dict)
  property_type_overrides: dict[str, Any] = dataclasses.field(
      default_factory=dict
  )
  excluded_schemas: set[str] = dataclasses.field(default_factory=set)
  manual_override_schemas: set[str] = dataclasses.field(default_factory=set)
  type_divergences_resolutions: dict[str, Any] = dataclasses.field(
      default_factory=dict
  )
  rename_mappings: dict[str, str] = dataclasses.field(default_factory=dict)
  nested_type_renames: dict[str, str] = dataclasses.field(default_factory=dict)
  excluded_properties: dict[str, set[str]] = dataclasses.field(
      default_factory=dict
  )
  oneofs: dict[str, OneOfConfig] = dataclasses.field(default_factory=dict)
  backend_field_aliases: dict[str, dict[str, BackendFieldAlias]] = (
      dataclasses.field(default_factory=dict)
  )
  backends: list[Backend] = dataclasses.field(default_factory=list)
  preserved_files: set[str] = dataclasses.field(default_factory=set)
  output_layout: OutputLayout | None = None
  spi_group: str = ""
  json_value_type: str = "JSONValue"
  json_object_type: str = ""

  def __post_init__(self) -> None:
    if not isinstance(self.spi_group, str) or (
        self.spi_group and not _is_swift_identifier(self.spi_group)
    ):
      raise ValueError(
          "generatorConfig.spiGroup must be a Swift identifier, got"
          f" {self.spi_group!r}."
      )
    if (
        not isinstance(self.json_value_type, str)
        or not self.json_value_type.strip()
    ):
      raise ValueError(
          "generatorConfig.jsonValueType must be a non-empty string, got"
          f" {self.json_value_type!r}."
      )
    if not isinstance(self.json_object_type, str) or (
        self.json_object_type and not self.json_object_type.strip()
    ):
      raise ValueError(
          "generatorConfig.jsonObjectType must be a non-empty string, got"
          f" {self.json_object_type!r}."
      )
    if not self.json_object_type:
      self.json_object_type = (
          "JSONObject"
          if self.json_value_type == "JSONValue"
          else f"[String: {self.json_value_type}]"
      )
    for attr in ("prefix", "tag"):
      values = [getattr(b, attr) for b in self.backends]
      duplicates = sorted({v for v in values if values.count(v) > 1})
      if duplicates:
        raise ValueError(
            f"Duplicate backend {attr}(s) in"
            f" generatorConfig.backends: {duplicates}."
        )
    _validate_nested_type_renames(self.nested_type_renames)

  def backend_for_prefix(self, prefix: str) -> Backend:
    """Returns the configured backend for a schema prefix.

    Args:
        prefix: Schema name prefix.

    Returns:
        The matching Backend.

    Raises:
        ValueError: If no backend is configured for the prefix.
    """
    for backend in self.backends:
      if backend.prefix == prefix:
        return backend
    raise ValueError(
        f"No backend configured for prefix '{prefix}'. Add it to"
        " generatorConfig.backends in the overrides file."
    )

  @classmethod
  def from_file(cls, path: str) -> GeneratorConfig:
    """Loads generator configuration from a YAML overrides file.

    Args:
        path: Path to the YAML overrides file.

    Returns:
        A GeneratorConfig instance initialized from the file contents.

    Raises:
        FileNotFoundError: If the overrides file does not exist.
        ValueError: If generatorConfig.backends or generatorConfig.output
            is malformed.
    """
    with open(path, "r", encoding="utf-8") as f:
      overrides = yaml.safe_load(f) or {}
    gen_config = overrides.get("generatorConfig") or {}
    output_config = gen_config.get("output")
    spi_group = gen_config.get("spiGroup")
    json_value_type = gen_config.get("jsonValueType")
    json_object_type = gen_config.get("jsonObjectType")
    if json_object_type == "":
      raise ValueError(
          "generatorConfig.jsonObjectType must be a non-empty string, got"
          f" {json_object_type!r}."
      )
    oneofs_raw = gen_config.get("oneOfs")
    if oneofs_raw is not None and not isinstance(oneofs_raw, dict):
      raise ValueError(
          f"generatorConfig.oneOfs must be a mapping, got {oneofs_raw!r}."
      )
    aliases_raw = gen_config.get("backendFieldAliases")
    if aliases_raw is not None and not isinstance(aliases_raw, dict):
      raise ValueError(
          "generatorConfig.backendFieldAliases must be a mapping, got"
          f" {aliases_raw!r}."
      )
    return cls(
        type_overrides=gen_config.get("typeOverrides") or {},
        property_type_overrides=(gen_config.get("propertyTypeOverrides") or {}),
        excluded_schemas=set(gen_config.get("excludedSchemas") or []),
        manual_override_schemas=set(
            gen_config.get("manualOverrideSchemas") or []
        ),
        type_divergences_resolutions=(
            gen_config.get("typeDivergencesResolutions") or {}
        ),
        rename_mappings=gen_config.get("renameMappings") or {},
        nested_type_renames=_parse_nested_type_renames(
            gen_config.get("nestedTypeRenames")
        ),
        excluded_properties={
            k: set(v or [])
            for k, v in (gen_config.get("excludedProperties") or {}).items()
        },
        oneofs={
            schema_name: _parse_oneof(schema_name, entry)
            for schema_name, entry in (oneofs_raw or {}).items()
        },
        backend_field_aliases={
            schema_name: _parse_backend_field_aliases(schema_name, entry)
            for schema_name, entry in (aliases_raw or {}).items()
        },
        backends=[
            _parse_backend(entry) for entry in gen_config.get("backends") or []
        ],
        preserved_files=set(gen_config.get("preservedFiles") or []),
        output_layout=(
            None
            if output_config is None
            else _parse_output_layout(output_config)
        ),
        spi_group="" if spi_group is None else spi_group,
        json_value_type=(
            "JSONValue" if json_value_type is None else json_value_type
        ),
        json_object_type="" if json_object_type is None else json_object_type,
    )


def _parse_output_layout(entry: Any) -> OutputLayout:
  """Parses the generatorConfig.output block.

  Args:
      entry: A mapping with 'sharedDirectory' and 'surfaces' keys (and an
        optional boolean 'namespaces' key), where each surface is a mapping with
        'name' and 'roots' keys.

  Returns:
      The parsed OutputLayout.

  Raises:
      ValueError: If the block is malformed.
  """
  if (
      not isinstance(entry, dict)
      or not {"sharedDirectory", "surfaces"} <= entry.keys()
  ):
    raise ValueError(
        "generatorConfig.output must be a mapping with 'sharedDirectory'"
        f" and 'surfaces' keys, got {entry!r}."
    )
  surfaces = entry["surfaces"]
  if not isinstance(surfaces, list):
    raise ValueError(
        f"generatorConfig.output.surfaces must be a list, got {surfaces!r}."
    )
  parsed: list[Surface] = []
  for surface in surfaces:
    if (
        not isinstance(surface, dict)
        or not {"name", "roots"} <= surface.keys()
        or not isinstance(surface["roots"], list)
    ):
      raise ValueError(
          "Each generatorConfig.output.surfaces entry must be a mapping"
          f" with 'name' and a 'roots' list, got {surface!r}."
      )
    generate = surface.get("generate", True)
    if not isinstance(generate, bool):
      raise ValueError(
          "generatorConfig.output.surfaces[].generate must be a boolean,"
          f" got {generate!r}."
      )
    parsed.append(
        Surface(
            name=surface["name"],
            roots=tuple(surface["roots"]),
            generate=generate,
        )
    )
  namespaces = entry.get("namespaces", False)
  if not isinstance(namespaces, bool):
    raise ValueError(
        "generatorConfig.output.namespaces must be a boolean, got"
        f" {namespaces!r}."
    )
  return OutputLayout(
      shared_directory=entry["sharedDirectory"],
      surfaces=tuple(parsed),
      namespaces=namespaces,
  )


def _parse_backend(entry: Any) -> Backend:
  """Parses one generatorConfig.backends entry.

  Args:
      entry: A mapping with 'prefix' and 'tag' keys.

  Returns:
      The parsed Backend.

  Raises:
      ValueError: If the entry is not a mapping with 'prefix' and 'tag'.
  """
  if not isinstance(entry, dict) or not {"prefix", "tag"} <= entry.keys():
    raise ValueError(
        "Each generatorConfig.backends entry must be a mapping with"
        f" 'prefix' and 'tag' keys, got {entry!r}."
    )
  return Backend(prefix=entry["prefix"], tag=entry["tag"])


def _parse_oneof(schema_name: str, entry: Any) -> OneOfConfig:
  """Parses one generatorConfig.oneOfs entry.

  Args:
      schema_name: Schema name the oneOf applies to.
      entry: Mapping with a required 'properties' list and optional 'property'
        and 'enumName' strings.

  Returns:
      The parsed OneOfConfig.

  Raises:
      ValueError: If the entry is malformed or contains unknown keys.
  """
  if not isinstance(entry, dict) or "properties" not in entry:
    raise ValueError(
        f"generatorConfig.oneOfs.{schema_name} must be a mapping with a"
        f" 'properties' list, got {entry!r}."
    )
  allowed_keys = {"properties", "property", "enumName"}
  unknown = sorted(str(k) for k in entry if k not in allowed_keys)
  if unknown:
    raise ValueError(
        f"generatorConfig.oneOfs.{schema_name} has unknown key(s): {unknown}."
    )
  props = entry["properties"]
  if (
      not isinstance(props, list)
      or not props
      or not all(isinstance(p, str) and p for p in props)
  ):
    raise ValueError(
        f"generatorConfig.oneOfs.{schema_name}.properties must be a non-empty"
        f" list of non-empty strings, got {props!r}."
    )
  prop_name = entry.get("property", "data")
  if not isinstance(prop_name, str):
    raise ValueError(
        f"generatorConfig.oneOfs.{schema_name}.property must be a string, got"
        f" {prop_name!r}."
    )
  enum_name = entry.get("enumName", "")
  if not isinstance(enum_name, str):
    raise ValueError(
        f"generatorConfig.oneOfs.{schema_name}.enumName must be a string, got"
        f" {enum_name!r}."
    )
  return OneOfConfig(
      properties=tuple(dict.fromkeys(props)),
      property=prop_name,
      enum_name=enum_name,
  )


def _parse_backend_field_aliases(
    schema_name: str, entry: Any
) -> dict[str, BackendFieldAlias]:
  """Parses one generatorConfig.backendFieldAliases schema entry.

  Args:
      schema_name: Schema name the aliases apply to.
      entry: Mapping from unified Swift property name to per-backend JSON
        property names keyed by BACKEND_TAGS.

  Returns:
      Mapping from Swift property name to BackendFieldAlias.

  Raises:
      ValueError: If the entry is malformed or maps duplicate wire names.
  """
  if not isinstance(schema_name, str) or not schema_name:
    raise ValueError(
        "generatorConfig.backendFieldAliases schema name must be a non-empty"
        f" string, got {schema_name!r}."
    )
  if not isinstance(entry, dict) or not entry:
    raise ValueError(
        f"generatorConfig.backendFieldAliases.{schema_name} must be a"
        f" non-empty mapping, got {entry!r}."
    )
  expected_tags = set(BACKEND_TAGS)
  aliases: dict[str, BackendFieldAlias] = {}
  seen_json_names: set[str] = set()
  for prop_name, mapping in entry.items():
    if not _is_swift_identifier(prop_name):
      raise ValueError(
          f"generatorConfig.backendFieldAliases.{schema_name} property name"
          f" must be a Swift identifier, got {prop_name!r}."
      )
    if not isinstance(mapping, dict) or set(mapping) != expected_tags:
      raise ValueError(
          f"generatorConfig.backendFieldAliases.{schema_name}.{prop_name} must"
          f" map exact backend tags {sorted(expected_tags)}, got {mapping!r}."
      )
    alias = BackendFieldAlias(
        developer_json_name=mapping[DEVELOPER_TAG],
        enterprise_json_name=mapping[ENTERPRISE_TAG],
    )
    for json_name in (alias.developer_json_name, alias.enterprise_json_name):
      if json_name in seen_json_names:
        raise ValueError(
            f"generatorConfig.backendFieldAliases.{schema_name} claims wire"
            f" property '{json_name}' more than once."
        )
      seen_json_names.add(json_name)
    aliases[prop_name] = alias
  return aliases
