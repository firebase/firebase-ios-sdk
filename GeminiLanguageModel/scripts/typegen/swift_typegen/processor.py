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

"""Converts resolved OpenAPI schemas into Swift type models."""

from __future__ import annotations

from collections.abc import Mapping
import os
from typing import Any

from swift_typegen import config as config_lib
from swift_typegen import docc
from swift_typegen import graph
from swift_typegen import models
from swift_typegen import naming

_DEVELOPER_DESCRIPTION = config_lib.provenance_key(
    config_lib.DEVELOPER_TAG, "description"
)
_ENTERPRISE_DESCRIPTION = config_lib.provenance_key(
    config_lib.ENTERPRISE_TAG, "description"
)


def get_primitive_type(prop_data: dict[str, Any]) -> str | None:
  """Maps OpenAPI primitive types and formats to Swift standard types.

  Args:
      prop_data: The property definition dictionary.

  Returns:
      The corresponding Swift type string, or None if not primitive.
  """
  t = prop_data.get("type")
  if isinstance(t, list):
    t_non_null = [item for item in t if item != "null"]
    t = t_non_null[0] if t_non_null else None

  fmt = prop_data.get("format")
  if t == "string":
    if fmt == "byte":
      return "Data"
    if fmt == "google-duration":
      return "TimeSpan"
    # Other formats, including timestamps and int64, stay strings.
    return "String"
  elif t == "integer":
    return "Int"
  elif t == "number":
    return "Double"
  elif t == "boolean":
    return "Bool"
  elif t == "any":
    return "JSONValue"
  return None


def is_sentinel_case(value: str) -> bool:
  """Returns whether an enum value is an UNSPECIFIED/UNKNOWN sentinel.

  Sentinels are matched case-insensitively and are not generated as cases.

  Args:
      value: Raw enum value.
  """
  upper = value.upper()
  return upper in ("UNSPECIFIED", "UNKNOWN") or upper.endswith(
      ("_UNSPECIFIED", "_UNKNOWN")
  )


def strip_enum_prefix(cases: list[str]) -> tuple[str, list[str]]:
  """Identifies and strips shared prefixes from enum cases.

  Args:
      cases: Raw list of enum case strings.

  Returns:
      Tuple of (common prefix string, filtered cases without UNSPECIFIED).
  """
  filtered_cases = [c for c in cases if not is_sentinel_case(c)]
  if not filtered_cases:
    return "", cases

  prefix = os.path.commonprefix(filtered_cases)
  if prefix and "_" in prefix:
    last_underscore = prefix.rfind("_")
    prefix = prefix[: last_underscore + 1]
  else:
    prefix = ""
  return prefix, filtered_cases


def _is_nested_or_const_property(prop_data: dict[str, Any]) -> bool:
  """Returns whether prop_data requires constant or inline nested codegen."""
  if prop_data.get("const") is not None:
    return True
  if "enum" in prop_data:
    return True
  prop_type = prop_data.get("type")
  if isinstance(prop_type, list):
    non_null_types = [item for item in prop_type if item != "null"]
    prop_type = non_null_types[0] if non_null_types else None
  items_data = prop_data.get("items")
  if (
      prop_type == "array"
      and isinstance(items_data, dict)
      and isinstance(items_data.get("enum"), list)
      and items_data["enum"]
  ):
    return True
  return prop_data.get("type") == "object" and "properties" in prop_data


def _validate_and_disambiguate_aliased_keys(
    schema_name: str, st: models.SwiftType
) -> None:
  """Checks for Swift property/CodingKey collisions involving aliased fields."""
  seen_swift_names: set[str] = set()
  for prop in st.properties:
    if prop.swift_name in seen_swift_names:
      raise ValueError(
          f"Property '{prop.swift_name}' on schema '{schema_name}' collides"
          " with an existing property."
      )
    seen_swift_names.add(prop.swift_name)

  used_coding_keys = {
      p.swift_name for p in st.properties if not p.is_backend_aliased
  } | {p.swift_name for p in st.oneof_properties}

  for prop in st.properties:
    if not prop.is_backend_aliased:
      continue
    assert prop.developer_coding_key is not None
    assert prop.enterprise_coding_key is not None
    if (
        prop.developer_coding_key in used_coding_keys
        or prop.enterprise_coding_key in used_coding_keys
    ):
      prop.developer_coding_key = f"{prop.swift_name}Developer"
      prop.enterprise_coding_key = f"{prop.swift_name}Enterprise"
    for key in (prop.developer_coding_key, prop.enterprise_coding_key):
      if key in used_coding_keys:
        raise ValueError(
            f"CodingKey '{key}' for aliased property '{prop.swift_name}'"
            f" on schema '{schema_name}' collides with an existing CodingKey."
        )
      used_coding_keys.add(key)


class SchemaProcessor:
  """Processes resolved OpenAPI schemas into structured Swift type models."""

  def __init__(
      self,
      config: config_lib.GeneratorConfig,
      doc_wrap_width: int = 100,
      qualified_names: Mapping[str, str] | None = None,
  ) -> None:
    """Initializes the processor with configuration and formatting bounds.

    Args:
        config: GeneratorConfig containing overrides and exclusions.
        doc_wrap_width: Column width for DocC text wrapping.
        qualified_names: Optional Swift names for schemas, keyed by schema name
          (e.g. 'GenerateContentRequest' -> 'GenerateContent.Request'). Used for
          the declared type and for references to it. Overrides and exclusions
          remain keyed by schema name.
    """
    self.config = config
    self.qualified_names: Mapping[str, str] = qualified_names or {}
    self.doc_wrap_width = doc_wrap_width
    self.top_wrap_width = max(20, doc_wrap_width - 4)
    self.member_wrap_width = max(20, doc_wrap_width - 6)
    self.swift_types: list[models.SwiftType] = []
    self._oneof_structs: list[tuple[str, models.SwiftType]] = []

  def process(
      self, resolved_schemas: dict[str, Any], namespace: str = ""
  ) -> list[models.SwiftType]:
    """Processes resolved schemas into a list of SwiftType instances.

    Args:
        resolved_schemas: Dictionary mapping schema names to definitions.
        namespace: Root Swift namespace.

    Returns:
        List of generated SwiftType instances.
    """
    self.swift_types = []
    self._oneof_structs = []
    for name in sorted(resolved_schemas.keys()):
      self._process_schema(
          name,
          resolved_schemas[name],
          namespace,
          resolved_schemas,
          swift_name=self.qualified_names.get(name, name),
      )
    self._validate_oneof_collisions()
    return self.swift_types

  def _process_schema(
      self,
      name: str,
      data: dict[str, Any],
      namespace: str,
      resolved_schemas: dict[str, Any],
      swift_name: str | None = None,
  ) -> None:
    """Appends the Swift type(s) generated for a single schema.

    A dotted Swift name (e.g. 'Candidate.FinishReason') is split so that
    its last component becomes the type name and the rest extends
    `namespace`.

    Args:
        name: The schema name, possibly dotted.
        data: The resolved OpenAPI schema.
        namespace: The root namespace, or an empty string for none.
        resolved_schemas: All resolved schemas, keyed by name.
        swift_name: The Swift name of the type, possibly dotted. Defaults to
          `name`.
    """
    swift_name = swift_name or name
    # Overrides are keyed by the schema's own (unqualified) name.
    lookup_name = name.rsplit(".", 1)[-1]
    actual_name = swift_name
    actual_namespace = namespace or ""
    if "." in swift_name:
      name_parts = swift_name.split(".")
      actual_name = name_parts[-1]
      parent_parts = name_parts[:-1]
      if namespace:
        actual_namespace = f"{namespace}." + ".".join(parent_parts)
      else:
        actual_namespace = ".".join(parent_parts)

    if "enum" in data:
      self._process_enum(data, actual_name, actual_namespace)
      return

    self._process_struct(
        name,
        data,
        actual_name,
        actual_namespace,
        resolved_schemas,
        lookup_name=lookup_name,
    )

  def _process_enum(
      self,
      data: dict[str, Any],
      actual_name: str,
      actual_namespace: str,
  ) -> None:
    """Appends a Swift enum for a top-level enum schema.

    Args:
        data: The resolved OpenAPI enum schema.
        actual_name: The Swift type name.
        actual_namespace: The enclosing namespace, or an empty string.
    """
    cases = self._build_enum_cases(data)

    enum_st = models.SwiftType(
        name=actual_name,
        namespace=actual_namespace,
        kind="enum",
        description=docc.format_schema_docc(
            data, wrap_width=self.top_wrap_width
        ),
        is_deprecated=data.get("deprecated", False),
    )
    enum_st.cases = cases
    self.swift_types.append(enum_st)

  def _process_struct(
      self,
      name: str,
      data: dict[str, Any],
      actual_name: str,
      actual_namespace: str,
      resolved_schemas: dict[str, Any],
      lookup_name: str | None = None,
  ) -> None:
    """Appends a Swift struct for an object schema.

    Inline enum and object properties are emitted as nested types and
    appended alongside the struct.

    Args:
        name: The schema name, used to look up excluded properties.
        data: The resolved OpenAPI object schema.
        actual_name: The Swift type name.
        actual_namespace: The enclosing namespace, or an empty string.
        resolved_schemas: All resolved schemas, keyed by name.
        lookup_name: The unqualified schema name used to look up
          `propertyTypeOverrides`. Defaults to `actual_name`.
    """
    lookup_name = lookup_name or actual_name
    st = models.SwiftType(
        name=actual_name,
        namespace=actual_namespace,
        kind="struct",
        description=docc.format_schema_docc(
            data, wrap_width=self.top_wrap_width
        ),
        is_deprecated=data.get("deprecated", False),
    )

    oneof_options = data.get("oneOf", [])
    oneof_keys: set[str] = set()
    if oneof_options:
      for option in oneof_options:
        if "required" in option and isinstance(option["required"], list):
          oneof_keys.update(option["required"])

    properties = data.get("properties", {})
    required_props = data.get("required", [])
    excluded_props = self.config.excluded_properties.get(name, set())

    oneof_config = self.config.oneofs.get(name)
    if oneof_config is not None:
      unknown_oneof_keys = sorted(
          set(oneof_config.properties) - set(properties)
      )
      if unknown_oneof_keys:
        noun = "property" if len(unknown_oneof_keys) == 1 else "properties"
        print(
            f"Warning: generatorConfig.oneOfs.{name} references unknown"
            f" {noun}: {unknown_oneof_keys}"
        )
      oneof_keys.update(oneof_config.properties)

    aliased_json_names: set[str] = set()
    aliases_config = self.config.backend_field_aliases.get(name, {})
    for alias_swift_name, alias in aliases_config.items():
      for json_name in (alias.developer_json_name, alias.enterprise_json_name):
        if json_name in oneof_keys:
          raise ValueError(
              f"backendFieldAliases.{name}.{alias_swift_name} cannot alias"
              f" oneOf property '{json_name}'."
          )
        if json_name in excluded_props:
          raise ValueError(
              f"backendFieldAliases.{name}.{alias_swift_name} cannot alias"
              f" excluded property '{json_name}'."
          )

      dev_prop_data = properties.get(alias.developer_json_name)
      ent_prop_data = properties.get(alias.enterprise_json_name)
      if dev_prop_data is None and ent_prop_data is None:
        print(
            "Warning:"
            f" generatorConfig.backendFieldAliases.{name}.{alias_swift_name}"
            " references unknown properties:"
            f" {[alias.developer_json_name, alias.enterprise_json_name]}"
        )
        continue
      if dev_prop_data is None or ent_prop_data is None:
        missing = (
            alias.developer_json_name
            if dev_prop_data is None
            else alias.enterprise_json_name
        )
        print(
            "Warning:"
            f" generatorConfig.backendFieldAliases.{name}.{alias_swift_name}"
            f" references missing property: '{missing}'"
        )

      present_entries = [
          (json_name, prop_data)
          for json_name, prop_data in (
              (alias.developer_json_name, dev_prop_data),
              (alias.enterprise_json_name, ent_prop_data),
          )
          if prop_data is not None
      ]

      resolved_types: list[str] = []
      for json_name, prop_data in present_entries:
        ref_target = graph.property_ref_target(prop_data)
        if ref_target in self.config.excluded_schemas:
          raise ValueError(
              f"backendFieldAliases.{name}.{alias_swift_name} references"
              f" excluded schema '{ref_target}' on '{json_name}'."
          )
        if _is_nested_or_const_property(prop_data):
          raise ValueError(
              f"backendFieldAliases.{name}.{alias_swift_name} does not support"
              f" const or inline nested types on '{json_name}'."
          )
        override_type = self._property_type_override(
            alias_swift_name, lookup_name
        )
        if override_type is not None:
          resolved_types.append(override_type)
        else:
          resolved_types.append(
              self._resolve_swift_type_string(json_name, prop_data, lookup_name)
          )

      if len(set(resolved_types)) > 1:
        raise ValueError(
            f"backendFieldAliases.{name}.{alias_swift_name} cannot unify"
            f" '{alias.developer_json_name}' ({resolved_types[0]}) and"
            f" '{alias.enterprise_json_name}' ({resolved_types[1]}) with"
            " differing Swift types."
        )
      swift_type_str = resolved_types[0]

      if dev_prop_data is not None and ent_prop_data is not None:
        combined_data = dict(dev_prop_data)
        combined_data[_DEVELOPER_DESCRIPTION] = dev_prop_data.get(
            _DEVELOPER_DESCRIPTION, dev_prop_data.get("description", "")
        )
        combined_data[_ENTERPRISE_DESCRIPTION] = ent_prop_data.get(
            _ENTERPRISE_DESCRIPTION, ent_prop_data.get("description", "")
        )
      else:
        combined_data = present_entries[0][1]

      is_prop_deprecated = all(
          bool(prop_data.get("deprecated", False))
          or (
              (ref := graph.property_ref_target(prop_data)) in resolved_schemas
              and bool(resolved_schemas[ref].get("deprecated", False))
          )
          for _, prop_data in present_entries
      )

      dev_key = naming.to_camel_case(alias.developer_json_name, lower=True)
      ent_key = naming.to_camel_case(alias.enterprise_json_name, lower=True)
      if dev_key == ent_key:
        dev_key = f"{alias_swift_name}Developer"
        ent_key = f"{alias_swift_name}Enterprise"

      aliased_json_names.update(
          (alias.developer_json_name, alias.enterprise_json_name)
      )
      st.properties.append(
          models.SwiftProperty(
              swift_name=alias_swift_name,
              json_name=alias.developer_json_name,
              swift_type=swift_type_str,
              description=docc.format_property_docc(
                  combined_data, wrap_width=self.member_wrap_width
              ),
              init_description=docc.format_init_description(
                  combined_data, alias_swift_name
              ),
              is_deprecated=is_prop_deprecated,
              is_required=all(j in required_props for j, _ in present_entries),
              developer_json_name=alias.developer_json_name,
              enterprise_json_name=alias.enterprise_json_name,
              developer_coding_key=dev_key,
              enterprise_coding_key=ent_key,
          )
      )

    dev_only_by_type: dict[str, list[str]] = {}
    ent_only_by_type: dict[str, list[str]] = {}

    for prop_name, prop_data in properties.items():
      if prop_name in aliased_json_names:
        continue
      if prop_name in excluded_props:
        continue

      ref_target = graph.property_ref_target(prop_data)
      if ref_target in self.config.excluded_schemas:
        continue

      swift_prop_name = naming.to_camel_case(prop_name, lower=True)

      # A single-value enum is treated as a constant, so it is detected
      # before the enum branch to avoid emitting an unused nested enum.
      const_val = prop_data.get("const")
      if (
          const_val is None
          and isinstance(prop_data.get("enum"), list)
          and len(prop_data["enum"]) == 1
      ):
        const_val = prop_data["enum"][0]

      override_type = self._property_type_override(prop_name, lookup_name)
      prop_type = prop_data.get("type")
      if isinstance(prop_type, list):
        non_null_types = [item for item in prop_type if item != "null"]
        prop_type = non_null_types[0] if non_null_types else None
      items_data = prop_data.get("items")

      if const_val is not None:
        swift_type_str = ""  # Set from const_val below.

      elif override_type is not None:
        swift_type_str = override_type

      elif "enum" in prop_data:
        enum_name = self._resolve_nested_type_name(
            naming.to_camel_case(prop_name, lower=False),
            name,
            lookup_name,
        )
        self._append_nested_enum(
            enum_name=enum_name,
            enum_data=prop_data,
            doc_data=prop_data,
            actual_name=actual_name,
            actual_namespace=actual_namespace,
        )
        swift_type_str = enum_name

      elif (
          prop_type == "array"
          and isinstance(items_data, dict)
          and isinstance(items_data.get("enum"), list)
          and items_data["enum"]
      ):
        enum_name = self._resolve_nested_type_name(
            naming.to_camel_case(naming.singularize(prop_name), lower=False),
            name,
            lookup_name,
        )
        self._append_nested_enum(
            enum_name=enum_name,
            enum_data=items_data,
            doc_data=prop_data,
            actual_name=actual_name,
            actual_namespace=actual_namespace,
        )
        swift_type_str = f"[{enum_name}]"

      elif prop_data.get("type") == "object" and "properties" in prop_data:
        nested_name = self._resolve_nested_type_name(
            naming.to_camel_case(prop_name, lower=False),
            name,
            lookup_name,
        )
        nested_namespace = (
            f"{actual_namespace}.{actual_name}"
            if actual_namespace
            else actual_name
        )
        self._process_schema(
            nested_name,
            prop_data,
            nested_namespace,
            resolved_schemas,
        )
        swift_type_str = nested_name

      else:
        swift_type_str = self._resolve_swift_type_string(
            prop_name, prop_data, lookup_name
        )

      is_prop_deprecated = bool(prop_data.get("deprecated", False))
      if not is_prop_deprecated and ref_target in resolved_schemas:
        is_prop_deprecated = bool(
            resolved_schemas[ref_target].get("deprecated", False)
        )

      is_const = False
      const_value: str | None = None
      if const_val is not None:
        is_const = True
        if isinstance(const_val, bool):
          swift_type_str = "Bool"
          const_value = "true" if const_val else "false"
        elif isinstance(const_val, int):
          swift_type_str = "Int"
          const_value = str(const_val)
        elif isinstance(const_val, float):
          swift_type_str = "Double"
          const_value = str(const_val)
        elif isinstance(const_val, str):
          swift_type_str = "String"
          const_value = f'"{const_val}"'
        else:
          swift_type_str = self.config.json_value_type
          const_value = "nil"

      init_desc = docc.format_init_description(prop_data, swift_prop_name)

      prop = models.SwiftProperty(
          swift_name=swift_prop_name,
          json_name=prop_name,
          swift_type=swift_type_str,
          description=docc.format_property_docc(
              prop_data, wrap_width=self.member_wrap_width
          ),
          init_description=init_desc,
          is_deprecated=is_prop_deprecated,
          is_required=True if is_const else (prop_name in required_props),
          is_const=is_const,
          const_value=const_value,
      )

      if prop_name in oneof_keys:
        st.oneof_properties.append(prop)
      else:
        st.properties.append(prop)

      if (
          prop_name not in oneof_keys
          and not is_const
          and not _is_nested_or_const_property(prop_data)
      ):
        has_dev = _DEVELOPER_DESCRIPTION in prop_data
        has_ent = _ENTERPRISE_DESCRIPTION in prop_data
        if has_dev and not has_ent:
          dev_only_by_type.setdefault(prop.swift_type, []).append(prop_name)
        elif has_ent and not has_dev:
          ent_only_by_type.setdefault(prop.swift_type, []).append(prop_name)

    if st.oneof_properties:
      st.has_oneof = True
      if oneof_config is not None:
        st.oneof_property_name = oneof_config.property
        if oneof_config.enum_name:
          st.oneof_name = oneof_config.enum_name
        elif oneof_config.property == "data":
          st.oneof_name = f"{actual_name}Data"
        else:
          derived_name = naming.to_camel_case(
              oneof_config.property, lower=False
          )
          if (
              not derived_name.isidentifier()
              or derived_name == "_"
              or derived_name in naming.SWIFT_KEYWORDS
              or derived_name in config_lib.RESERVED_NESTED_TYPE_NAMES
          ):
            raise ValueError(
                f"Derived oneOf enum name {derived_name!r} for schema"
                f" '{name}' is invalid or reserved in Swift; set"
                f" generatorConfig.oneOfs.{name}.enumName explicitly."
            )
          st.oneof_name = derived_name
      else:
        st.oneof_property_name = "data"
        st.oneof_name = f"{actual_name}Data"

      self._oneof_structs.append((name, st))

    _validate_and_disambiguate_aliased_keys(name, st)

    for swift_type in sorted(set(dev_only_by_type) & set(ent_only_by_type)):
      dev_props = sorted(dev_only_by_type[swift_type])
      ent_props = sorted(ent_only_by_type[swift_type])
      print(
          f"Warning: Schema '{name}' has single-backend properties of the same"
          f" type '{swift_type}' ({config_lib.DEVELOPER_TAG}: {dev_props},"
          f" {config_lib.ENTERPRISE_TAG}: {ent_props}). If they represent the"
          " same concept, unify them in generatorConfig.backendFieldAliases."
      )

    st.properties.sort(key=lambda p: p.swift_name)
    st.oneof_properties.sort(key=lambda p: p.swift_name)
    self.swift_types.append(st)

  def _validate_oneof_collisions(self) -> None:
    """Validates oneOf enum and property names against all generated members.

    Runs after all schemas are processed so dotted and `qualified_names`-nested
    types declared in extensions are included alongside inline nested types.
    """
    nested_types_by_namespace: dict[str, set[str]] = {}
    for swift_type in self.swift_types:
      parts = [p.strip("`") for p in swift_type.namespace.split(".") if p]
      parts.append(swift_type.name.strip("`"))
      for i, part in enumerate(parts):
        parent_ns = ".".join(parts[:i])
        nested_types_by_namespace.setdefault(parent_ns, set()).add(part)

    for schema_name, st in self._oneof_structs:
      if st.oneof_name == st.oneof_property_name:
        raise ValueError(
            f"oneOf property '{st.oneof_property_name}' on schema"
            f" '{schema_name}' cannot have the same name as its nested enum."
        )

      ns_parts = [p.strip("`") for p in st.namespace.split(".") if p]
      ns_parts.append(st.name.strip("`"))
      nested_namespace = ".".join(ns_parts)
      existing_nested_types = nested_types_by_namespace.get(
          nested_namespace, set()
      )
      reserved_member_names = (
          {"CodingKeys", "DynamicCodingKey"} | existing_nested_types
      )
      existing_prop_names = {p.swift_name.strip("`") for p in st.properties}

      if (
          st.oneof_name == st.name.strip("`")
          or st.oneof_name in reserved_member_names
          or st.oneof_name in existing_prop_names
      ):
        raise ValueError(
            f"oneOf enum '{st.oneof_name}' on schema '{schema_name}' collides"
            " with an existing or synthesized Swift declaration."
        )

      if st.oneof_property_name in reserved_member_names:
        raise ValueError(
            f"oneOf property '{st.oneof_property_name}' on schema"
            f" '{schema_name}' collides with a nested or synthesized Swift"
            " type."
        )

      if st.oneof_property_name in existing_prop_names:
        raise ValueError(
            f"oneOf property '{st.oneof_property_name}' on schema"
            f" '{schema_name}' collides with an existing property."
        )

  def _resolve_nested_type_name(
      self,
      default_name: str,
      schema_name: str,
      lookup_name: str,
  ) -> str:
    """Resolves a nested type name, applying nestedTypeRenames if configured."""
    raw_default = default_name.strip("`")
    for prefix in (schema_name, lookup_name):
      key = f"{prefix}.{raw_default}"
      if key in self.config.nested_type_renames:
        return self.config.nested_type_renames[key]
    if (
        default_name.startswith("`")
        or raw_default in config_lib.RESERVED_NESTED_TYPE_NAMES
    ):
      raise ValueError(
          f"Derived nested type name {raw_default!r} on schema"
          f" '{schema_name}' is reserved in Swift; rename it with"
          f" generatorConfig.nestedTypeRenames['{lookup_name}.{raw_default}']."
      )
    return default_name

  def _append_nested_enum(
      self,
      *,
      enum_name: str,
      enum_data: dict[str, Any],
      doc_data: dict[str, Any],
      actual_name: str,
      actual_namespace: str,
  ) -> None:
    """Appends a nested Swift enum for an inline scalar or array-item enum."""
    enum_namespace = (
        f"{actual_namespace}.{actual_name}" if actual_namespace else actual_name
    )
    enum_st = models.SwiftType(
        name=enum_name,
        namespace=enum_namespace,
        kind="enum",
        description=docc.format_property_docc(
            doc_data, wrap_width=self.member_wrap_width
        ),
        is_deprecated=bool(
            doc_data.get("deprecated", False)
            or enum_data.get("deprecated", False)
        ),
    )
    enum_st.cases = self._build_enum_cases(enum_data)
    self.swift_types.append(enum_st)

  def _property_type_override(
      self, prop_name: str, parent_name: str
  ) -> str | None:
    """Returns a configured `propertyTypeOverrides` entry, if any."""
    full_key = f"{parent_name}.{prop_name}" if parent_name else prop_name
    if full_key in self.config.property_type_overrides:
      return self.config.property_type_overrides[full_key]
    if prop_name in self.config.property_type_overrides:
      return self.config.property_type_overrides[prop_name]
    return None

  def _resolve_swift_type_string(
      self,
      prop_name: str,
      prop_data: dict[str, Any],
      parent_name: str,
  ) -> str:
    """Returns the Swift type for a property.

    Resolution order: `propertyTypeOverrides` (keyed by
    'Parent.property', then by property name), primitive types, `$ref`s
    (with `typeOverrides` applied, else qualified), arrays, and maps.
    Anything else is `jsonValueType`.

    Args:
        prop_name: The JSON property name.
        prop_data: The OpenAPI property schema.
        parent_name: The name of the schema declaring the property.
    """
    override = self._property_type_override(prop_name, parent_name)
    if override is not None:
      return override

    prim = get_primitive_type(prop_data)
    if prim == "JSONValue":
      return self.config.json_value_type
    if prim:
      return prim

    if "$ref" in prop_data:
      ref = graph.resolve_ref(prop_data["$ref"])
      return self.config.type_overrides.get(
          ref, self.qualified_names.get(ref, ref)
      )

    if prop_data.get("type") == "array":
      items_data = prop_data.get("items", {})
      item_type = self._resolve_swift_type_string(
          prop_name, items_data, parent_name
      )
      return f"[{item_type}]"

    if prop_data.get("type") == "object":
      add_props = prop_data.get("additionalProperties", {})
      val_type = self._resolve_swift_type_string(
          prop_name, add_props, parent_name
      )
      if val_type == self.config.json_value_type:
        return self.config.json_object_type
      return f"[String: {val_type}]"

    return self.config.json_value_type

  def _build_enum_cases(
      self, data: dict[str, Any]
  ) -> list[models.SwiftEnumCase]:
    """Builds Swift enum cases from an OpenAPI enum definition.

    Skips UNSPECIFIED/UNKNOWN sentinel values and strips the shared
    SCREAMING_CASE prefix from case names.

    Args:
        data: Schema or property definition containing an 'enum' list.

    Returns:
        List of SwiftEnumCase instances in declaration order.
    """
    enum_deprecated_list = data.get(
        "enumDeprecated", data.get("x-google-enum-deprecated", [])
    )
    enum_descriptions = data.get(
        "enumDescriptions", data.get("x-google-enum-descriptions", [])
    )

    cases: list[models.SwiftEnumCase] = []
    prefix, _ = strip_enum_prefix(data["enum"])
    # Per-backend case lists are only meaningful when the enum was merged
    # from both backends; otherwise availability is documented at the
    # type or property level.
    developer_cases = data.get(
        config_lib.provenance_key(config_lib.DEVELOPER_TAG, "enum")
    )
    enterprise_cases = data.get(
        config_lib.provenance_key(config_lib.ENTERPRISE_TAG, "enum")
    )
    track_backends = (
        developer_cases is not None and enterprise_cases is not None
    )

    for idx, raw_val in enumerate(data["enum"]):
      if is_sentinel_case(raw_val):
        continue

      case_swift_name = naming.to_camel_case(raw_val[len(prefix) :], lower=True)
      raw_case_desc = (
          enum_descriptions[idx] if idx < len(enum_descriptions) else None
      )
      case_description = (
          docc.format_enum_case_docc(
              raw_case_desc,
              in_developer=(not track_backends or raw_val in developer_cases),
              in_enterprise=(not track_backends or raw_val in enterprise_cases),
              wrap_width=self.member_wrap_width,
          )
          or None
      )
      case_is_deprecated = (
          enum_deprecated_list[idx]
          if idx < len(enum_deprecated_list)
          else False
      )

      cases.append(
          models.SwiftEnumCase(
              swift_name=case_swift_name,
              raw_value=raw_val,
              description=case_description,
              is_deprecated=case_is_deprecated,
          )
      )
    return cases
