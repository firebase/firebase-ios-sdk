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

"""Renders Swift type models to Swift source using Jinja2 templates."""

from __future__ import annotations

import jinja2
from swift_typegen import docc
from swift_typegen import models


def create_environment(templates_dir: str) -> jinja2.Environment:
  """Creates the Jinja2 environment used to render Swift templates.

  Args:
      templates_dir: Path to directory containing Jinja templates.

  Returns:
      A configured Jinja2 Environment with the `docc` filter registered.
  """
  env = jinja2.Environment(
      loader=jinja2.FileSystemLoader(templates_dir),
      trim_blocks=True,
      lstrip_blocks=True,
      keep_trailing_newline=True,
  )
  env.filters["docc"] = docc.docc_filter
  return env


# Type names that can't be used for a nested type, even when escaped.
RESERVED_NESTED_TYPE_NAMES = frozenset({"Type", "Protocol", "Self"})


def strip_directory_prefix(name: str, directory: str) -> str:
  """Drops a leading directory name from `name` when the remainder is valid.

  For example, `GenerateContentRequest` in `GenerateContent` becomes
  `Request`,
  while `GenerateContent` (empty remainder) or `FooType` in `Foo` (reserved
  nested type name `Type`) are left unchanged.

  Args:
      name: Top-level type or schema component name.
      directory: Enclosing output directory / namespace prefix.

  Returns:
      The stripped name when a valid uppercase suffix remains, otherwise
      `name`.
  """
  if not directory or not name.startswith(directory):
    return name
  stripped = name[len(directory) :]
  if stripped[:1].isupper() and stripped not in RESERVED_NESTED_TYPE_NAMES:
    return stripped
  return name


def output_filename(
    st: models.SwiftType, root_namespace: str, file_prefix: str = ""
) -> str:
  """Returns a type's Swift file name, e.g. 'Candidate+FinishReason.swift'.

  When `file_prefix` is set, a redundant leading copy of `file_prefix` is
  dropped from the first type component (for example, `GenerateContentRequest`
  with prefix `GenerateContent` becomes `GenerateContent+Request.swift`),
  matching the filenames used when types are nested in per-directory
  namespaces.

  Args:
      st: The Swift type to name.
      root_namespace: Root namespace prefix to omit from file names.
      file_prefix: Optional leading file name component, typically the output
        directory name (e.g. 'GenerateContent' yields
        'GenerateContent+Candidate+FinishReason.swift').

  Returns:
      The file name (without directory) for the rendered type.
  """
  parts = [p for p in st.namespace.split(".") if p and p != root_namespace]
  components = parts + [st.name.replace("`", "")]
  if file_prefix and components:
    components[0] = strip_directory_prefix(components[0], file_prefix)
  filename_parts = ([file_prefix] if file_prefix else []) + components
  return "+".join(filename_parts) + ".swift"


class SwiftRenderer:
  """Renders SwiftType models to Swift source code without touching disk."""

  def __init__(
      self,
      templates_dir: str,
      access_level: str,
      root_namespace: str,
      shared_models_target: str = "",
      file_prefix: str = "",
      spi_group: str = "",
      json_value_type: str = "JSONValue",
  ) -> None:
    """Initializes the renderer and loads templates.

    Args:
        templates_dir: Path to directory containing Jinja templates.
        access_level: Swift access control keyword ('public', 'package', etc.).
          Ignored when `spi_group` is set.
        root_namespace: Root namespace prefix to omit from file names.
        shared_models_target: Target module name for shared models.
        file_prefix: Optional leading file name component; see
          `output_filename`.
        spi_group: Optional `@_spi` group. When set, declarations are `public`
          and top-level declarations are marked `@_spi(<spi_group>)`; nested
          declarations inherit it.
        json_value_type: Swift type for arbitrary JSON values.
    """
    env = create_environment(templates_dir)
    self.struct_template = env.get_template("struct.swift.jinja")
    self.enum_template = env.get_template("enum.swift.jinja")
    self.namespace_template = env.get_template("namespace.swift.jinja")
    self.access_level = "public" if spi_group else access_level
    self.top_level_access_level = (
        f"@_spi({spi_group}) public" if spi_group else access_level
    )
    self.root_namespace = root_namespace
    self.shared_models_target = shared_models_target
    self.file_prefix = file_prefix
    self.json_value_type = json_value_type

  def _type_access_level(self, st: models.SwiftType) -> str:
    """Returns the access modifiers for a type's own declaration."""
    return self.access_level if st.namespace else self.top_level_access_level

  def render_namespace(
      self, namespace: str, description: str
  ) -> tuple[str, str]:
    """Renders the caseless enum declaring a namespace.

    Args:
        namespace: The namespace (and file) name, e.g. 'Shared'.
        description: Documentation for the namespace.

    Returns:
        A (filename, source) tuple, e.g. ('Shared.swift', ...).
    """
    rendered = self.namespace_template.render(
        name=namespace,
        description=description,
        access_level=self.top_level_access_level,
    )
    return f"{namespace}.swift", rendered

  def render(self, st: models.SwiftType) -> tuple[str, str] | None:
    """Renders a single Swift type.

    Args:
        st: The Swift type to render.

    Returns:
        A (filename, source) tuple, or None if the type kind is not
        supported.
    """
    all_props = st.properties + st.oneof_properties

    if st.kind == "struct":
      rendered = self.struct_template.render(
          namespace=st.namespace,
          name=st.name,
          description=st.description,
          is_deprecated=st.is_deprecated,
          properties=st.properties,
          has_oneof=st.has_oneof,
          oneof_name=st.oneof_name,
          oneof_property_name=st.oneof_property_name,
          oneof_properties=st.oneof_properties,
          uses_shared_data_models=st.has_oneof
          or any(
              p.is_backend_aliased
              or "JSONValue" in p.swift_type
              or "APIError" in p.swift_type
              for p in all_props
          ),
          shared_models_target=self.shared_models_target,
          access_level=self.access_level,
          type_access_level=self._type_access_level(st),
          json_value_type=self.json_value_type,
      )
    elif st.kind == "enum":
      rendered = self.enum_template.render(
          namespace=st.namespace,
          name=st.name,
          description=st.description,
          is_deprecated=st.is_deprecated,
          cases=st.cases,
          access_level=self.access_level,
          type_access_level=self._type_access_level(st),
      )
    else:
      return None

    return (
        output_filename(st, self.root_namespace, self.file_prefix),
        rendered,
    )
