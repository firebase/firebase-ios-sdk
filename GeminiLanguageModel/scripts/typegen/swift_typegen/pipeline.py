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

"""End-to-end generation pipeline: load, preprocess, merge, process, write."""

from __future__ import annotations

from collections.abc import Iterable, Sequence
import copy
import dataclasses
import os
from typing import Any

import yaml

from swift_typegen import config as config_lib
from swift_typegen import graph
from swift_typegen import merge
from swift_typegen import models
from swift_typegen import output
from swift_typegen import processor
from swift_typegen import render

# Roots resolved when neither --roots nor generatorConfig.output is configured.
DEFAULT_ROOTS: tuple[str, ...] = (
    "GenerateContentRequest",
    "GenerateContentResponse",
    "TemplateGenerateContentRequest",
    "CountTokensRequest",
    "CountTokensResponse",
)


@dataclasses.dataclass(frozen=True)
class PipelineOptions:
  """Options controlling a generation run (mirrors the CLI flags).

  Attributes:
      openapi_spec: Path to the OpenAPI specification YAML file.
      templates_dir: Directory containing the Jinja templates.
      output_dir: Target output directory for the Swift source files. With
        generatorConfig.output configured, this is the root containing the
        shared and per-surface subdirectories.
      roots: Root schema names to resolve transitively, or None to use
        generatorConfig.output surface roots (or DEFAULT_ROOTS when no output
        layout is configured).
      access_level: Access level keyword for generated types.
      strip_prefixes: Backend prefixes to strip and merge, each of which
          must be configured in generatorConfig.backends. None uses every
          configured backend; an empty tuple disables prefix stripping.
      namespace: Root Swift namespace.
      shared_models_target: Target name for shared models.
      overrides_file: Path to the overrides YAML file.
      doc_wrap_width: Maximum column width for wrapping DocC comments.
      verbose: Whether to print detailed generation progress.
  """

  openapi_spec: str
  templates_dir: str
  output_dir: str
  roots: tuple[str, ...] | None
  access_level: str
  strip_prefixes: tuple[str, ...] | None
  namespace: str
  shared_models_target: str
  overrides_file: str
  doc_wrap_width: int
  verbose: bool = False


def load_config(overrides_file: str) -> config_lib.GeneratorConfig:
  """Loads the generator configuration from the overrides YAML file.

  Args:
      overrides_file: Path to the overrides YAML file.

  Returns:
      The loaded GeneratorConfig.

  Raises:
      FileNotFoundError: If the overrides file does not exist. Running
          without it would generate a different, much smaller type set
          and prune the existing output.
  """
  config = config_lib.GeneratorConfig.from_file(overrides_file)
  print(f"Loaded generator configuration from {overrides_file}")
  return config


def select_backends(
    strip_prefixes: Sequence[str] | None, config: config_lib.GeneratorConfig
) -> list[config_lib.Backend]:
  """Selects the backends to strip and merge, in merge order.

  Merge order is always BACKEND_TAGS order (Developer API first),
  regardless of the requested or configured order, because merged
  provenance and descriptions assume the Developer API comes first.

  Args:
      strip_prefixes: Prefixes requested on the command line, or None to use
          every configured backend.
      config: Generator configuration.

  Returns:
      The selected backends. An empty list means no prefix stripping.

  Raises:
      ValueError: If a requested prefix is not a configured backend, or if
          strip_prefixes is None and no backends are configured.
  """
  if strip_prefixes is None:
    if not config.backends:
      raise ValueError(
          "No generatorConfig.backends configured in the overrides"
          " file. Configure backends, or pass --strip-prefix with no"
          " values to explicitly disable prefix stripping."
      )
    selected = set(config.backends)
  else:
    selected = {config.backend_for_prefix(p) for p in strip_prefixes}
  return sorted(selected, key=lambda b: config_lib.BACKEND_TAGS.index(b.tag))


def load_spec(openapi_spec: str) -> dict[str, Any]:
  """Loads `components.schemas` from an OpenAPI specification file.

  Args:
      openapi_spec: Path to the OpenAPI specification YAML file.

  Returns:
      Dictionary of schema names to schema definitions.

  Raises:
      FileNotFoundError: If the specification file does not exist.
      ValueError: If the specification has no `components.schemas`, e.g.
          because the file is empty.
  """
  if not os.path.exists(openapi_spec):
    raise FileNotFoundError(
        f"Specification file not found at {openapi_spec}. Run"
        " `python upgrade_spec.py` first to fetch the Discovery Document"
        " and generate the OpenAPI 3.1.0 specification."
    )

  with open(openapi_spec, "r", encoding="utf-8") as f:
    doc = yaml.safe_load(f)

  components = doc.get("components") if isinstance(doc, dict) else None
  base_schemas = (
      components.get("schemas") if isinstance(components, dict) else None
  )
  if not isinstance(base_schemas, dict) or not base_schemas:
    # Continuing with no schemas would write no files and then prune
    # every previously generated file.
    raise ValueError(
        f"No components.schemas found in {openapi_spec}. Run"
        " `python upgrade_spec.py` to regenerate the OpenAPI 3.1.0"
        " specification."
    )
  print(
      f"Loaded specification {openapi_spec} with {len(base_schemas)} schemas."
  )
  return base_schemas


def prepare_backend_schemas(
    base_schemas: dict[str, Any],
    backend: config_lib.Backend | None,
    config: config_lib.GeneratorConfig,
) -> dict[str, Any]:
  """Strips a backend's prefix and applies rename mappings without pruning.

  Args:
      base_schemas: All schemas from the specification (not mutated).
      backend: Backend whose prefix to strip, or None for no stripping.
      config: Generator configuration.

  Returns:
      Unpruned dictionary of renamed schemas for this backend.
  """
  doc_schemas = copy.deepcopy(base_schemas)
  prefix = backend.prefix if backend is not None else ""
  if backend is not None:
    doc_schemas = merge.strip_prefix_from_schemas(
        doc_schemas,
        backend,
        divergences=config.type_divergences_resolutions,
    )
    print(
        f"Stripped prefix '{prefix}'. Remaining schema count:"
        f" {len(doc_schemas)}"
    )

  return merge.rename_schemas_and_refs(doc_schemas, config.rename_mappings)


def preprocess_backend(
    base_schemas: dict[str, Any],
    backend: config_lib.Backend | None,
    roots: Sequence[str],
    config: config_lib.GeneratorConfig,
) -> dict[str, Any]:
  """Produces the resolved schema set for a single backend.

  Strips the backend prefix, applies renames, and resolves the schemas
  reachable from the roots.

  Args:
      base_schemas: All schemas from the specification (not mutated).
      backend: Backend whose prefix to strip, or None for no stripping.
      roots: Root schema names to resolve transitively.
      config: Generator configuration.

  Returns:
      Dictionary of resolved schemas for this backend.
  """
  roots = list(roots)
  prefix = backend.prefix if backend is not None else ""
  doc_schemas = prepare_backend_schemas(base_schemas, backend, config)
  doc_resolved = graph.resolve_all_types(
      doc_schemas,
      roots,
      excluded_schemas=config.excluded_schemas,
      excluded_properties=config.excluded_properties,
  )
  print(
      f"Resolved {len(doc_resolved)} schemas for prefix '{prefix}'"
      f" from roots {roots}."
  )
  return doc_resolved


def merge_backends(
    resolved_by_doc: list[dict[str, Any]],
    config: config_lib.GeneratorConfig,
) -> dict[str, Any]:
  """Merges per-backend schema sets and drops manually implemented schemas.

  Args:
      resolved_by_doc: Resolved schemas for each backend, in order.
      config: Generator configuration.

  Returns:
      Dictionary of merged schemas.
  """
  resolved: dict[str, Any] = {}
  for doc_resolved in resolved_by_doc:
    for name, data in doc_resolved.items():
      if name in resolved:
        resolved[name] = merge.merge_schemas(
            name,
            resolved[name],
            data,
            divergences=config.type_divergences_resolutions,
        )
      else:
        resolved[name] = data

  for name in list(resolved):
    if name in config.manual_override_schemas:
      del resolved[name]

  return resolved


def check_cycles(
    resolved: dict[str, Any], config: config_lib.GeneratorConfig
) -> None:
  """Raises if any schemas contain each other by value.

  Args:
      resolved: Merged schemas.
      config: Generator configuration.

  Raises:
      RuntimeError: If recursive schema cycles are detected.
  """
  dependency_graph = graph.build_direct_dependency_graph(
      resolved, excluded_properties=config.excluded_properties
  )
  cycle_nodes = graph.find_cycle_nodes(dependency_graph)
  if cycle_nodes:
    raise RuntimeError(
        f"Detected recursive schema cycles in: {sorted(list(cycle_nodes))}."
        " Swift value types cannot have infinite size. Exclude these"
        " schemas in overrides.yaml or configure property overrides."
    )


def write_types(
    swift_types: list[models.SwiftType],
    options: PipelineOptions,
    preserved_files: Iterable[str],
) -> list[str]:
  """Renders, writes, formats, and prunes generated Swift sources.

  Args:
      swift_types: Swift types to render.
      options: Pipeline options.
      preserved_files: Hand-written file names that must not be pruned.

  Returns:
      List of paths to newly written Swift files.
  """
  renderer = render.SwiftRenderer(
      options.templates_dir,
      options.access_level,
      options.namespace,
      shared_models_target=options.shared_models_target,
  )
  rendered = [r for r in map(renderer.render, swift_types) if r is not None]
  written_files = output.write_files(
      rendered, options.output_dir, verbose=options.verbose
  )
  output.run_swift_format(written_files, verbose=options.verbose)

  preserved = set(preserved_files)
  if options.namespace:
    preserved.add(f"{options.namespace}.swift")
  output.prune_stale_files(
      options.output_dir, written_files, preserved, verbose=options.verbose
  )
  return written_files


def assign_directories(
    swift_types: list[models.SwiftType],
    assignments: dict[str, str],
    layout: config_lib.OutputLayout,
    root_namespace: str,
) -> dict[str, list[models.SwiftType]]:
  """Groups Swift types by output directory.

  Nested types (e.g. 'Candidate.FinishReason') follow the outermost
  enclosing type that has an assignment, so they stay next to their parent.
  Types without any assignment go to the shared directory.

  Args:
      swift_types: Swift types to group.
      assignments: Schema name to directory, from graph.partition_schemas.
      layout: Output layout.
      root_namespace: Root Swift namespace, ignored when naming types.

  Returns:
      Mapping of every layout directory (in layout order) to its types.
  """
  grouped: dict[str, list[models.SwiftType]] = {
      d: [] for d in layout.directories
  }
  for st in swift_types:
    components = [
        p for p in st.namespace.split(".") if p and p != root_namespace
    ] + [st.name.replace("`", "")]
    candidates = (
        ".".join(components[:i]) for i in range(1, len(components) + 1)
    )
    directory = next(
        (assignments[c] for c in candidates if c in assignments),
        layout.shared_directory,
    )
    if directory not in grouped:
      directory = layout.shared_directory
    grouped[directory].append(st)
  return grouped


def write_layout_types(
    types_by_directory: dict[str, list[models.SwiftType]],
    options: PipelineOptions,
    preserved_files: Iterable[str],
) -> list[str]:
  """Renders, writes, formats, and prunes sources across layout directories.

  Each directory name is also the file name prefix. Only the given
  directories are written to and pruned; sibling directories under
  `options.output_dir` (such as hand-written sources) are never touched.

  Args:
      types_by_directory: Swift types grouped by directory name.
      options: Pipeline options; `output_dir` is the layout root.
      preserved_files: Hand-written file names that must not be pruned.

  Returns:
      List of paths to newly written Swift files.

  Raises:
      ValueError: If two types in the same directory render to the same file
        name (case-insensitively).
  """
  rendered_by_directory: dict[str, list[tuple[str, str]]] = {}
  for directory, swift_types in types_by_directory.items():
    renderer = render.SwiftRenderer(
        options.templates_dir,
        options.access_level,
        options.namespace,
        shared_models_target=options.shared_models_target,
        file_prefix=directory,
    )
    rendered = [r for r in map(renderer.render, swift_types) if r is not None]
    seen_filenames: dict[str, str] = {}
    for filename, _ in rendered:
      key = filename.lower()
      if key in seen_filenames:
        raise ValueError(
            f"Multiple types in '{directory}' would be written to"
            f" '{filename}' (collides with '{seen_filenames[key]}')."
        )
      seen_filenames[key] = filename
    rendered_by_directory[directory] = rendered

  written_by_directory: dict[str, list[str]] = {
      directory: (
          output.write_files(
              rendered,
              os.path.join(options.output_dir, directory),
              verbose=options.verbose,
          )
          if rendered
          else []
      )
      for directory, rendered in rendered_by_directory.items()
  }

  written_files = [
      path for paths in written_by_directory.values() for path in paths
  ]
  output.run_swift_format(written_files, verbose=options.verbose)

  preserved = set(preserved_files)
  if options.namespace:
    preserved.add(f"{options.namespace}.swift")
  for directory, written in written_by_directory.items():
    directory_path = os.path.join(options.output_dir, directory)
    if os.path.isdir(directory_path):
      output.prune_stale_files(
          directory_path, written, preserved, verbose=options.verbose
      )
  return written_files


def run(options: PipelineOptions) -> None:
  """Runs the full generation pipeline.

  Args:
      options: Pipeline options.

  Raises:
      ValueError: If `options.roots` is combined with
          generatorConfig.output, whose surfaces define the roots.
  """
  config = load_config(options.overrides_file)
  layout = config.output_layout
  if layout is not None and options.roots is not None:
    raise ValueError(
        "--roots cannot be combined with generatorConfig.output; roots"
        " are configured per surface in the overrides file."
    )
  base_schemas = load_spec(options.openapi_spec)

  if layout is not None:
    roots = list(layout.roots)
  elif options.roots is not None:
    roots = list(options.roots)
  else:
    roots = list(DEFAULT_ROOTS)
  backends = select_backends(options.strip_prefixes, config)
  backend_list: list[config_lib.Backend | None] = (
      list(backends) if backends else [None]
  )
  prepared_by_doc = [
      prepare_backend_schemas(base_schemas, backend, config)
      for backend in backend_list
  ]
  resolved_by_doc: list[dict[str, Any]] = []
  for backend, doc_schemas in zip(backend_list, prepared_by_doc):
    prefix = backend.prefix if backend is not None else ""
    doc_resolved = graph.resolve_all_types(
        doc_schemas,
        roots,
        excluded_schemas=config.excluded_schemas,
        excluded_properties=config.excluded_properties,
    )
    print(
        f"Resolved {len(doc_resolved)} schemas for prefix '{prefix}'"
        f" from roots {roots}."
    )
    resolved_by_doc.append(doc_resolved)

  resolved = merge_backends(resolved_by_doc, config)
  print(
      f"Total merged and resolved schemas: {len(resolved)} from roots {roots}."
  )

  check_cycles(resolved, config)

  schema_processor = processor.SchemaProcessor(
      config=config, doc_wrap_width=options.doc_wrap_width
  )
  swift_types = schema_processor.process(resolved, options.namespace)
  print(
      f"Processing generated {len(swift_types)} distinct types"
      " (including nested enums/structs)."
  )

  if layout is None:
    write_types(swift_types, options, config.preserved_files)
  else:
    # Partition on the unpruned per-backend schema graphs across all configured
    # surfaces (including `generate: false` surfaces) so pruning unused
    # types/fields or enabling deferred surfaces never moves surviving files.
    assignments = graph.partition_schemas(
        prepared_by_doc,
        [(s.name, s.roots) for s in layout.surfaces],
        layout.shared_directory,
    )
    types_by_directory = assign_directories(
        swift_types, assignments, layout, options.namespace
    )
    for directory, directory_types in types_by_directory.items():
      print(f"Writing {len(directory_types)} types to {directory}/.")
    write_layout_types(types_by_directory, options, config.preserved_files)
  print("Code generation completed successfully.")
