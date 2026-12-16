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

import unittest

from swift_typegen import graph


class TestGraph(unittest.TestCase):

  def test_dead_reference_pruning_in_resolver(self):
    schemas = {
        "Candidate": {
            "type": "object",
            "properties": {
                "groundingAttributions": {
                    "type": "array",
                    "items": {
                        "$ref": "#/components/schemas/GroundingAttribution"
                    },
                },
                "text": {"type": "string"},
            },
        },
        "GroundingAttribution": {
            "type": "object",
            "properties": {"content": {"type": "string"}},
        },
    }
    resolved = graph.resolve_all_types(
        schemas,
        ["Candidate"],
        excluded_schemas=set(),
        excluded_properties={"Candidate": {"groundingAttributions"}},
    )
    self.assertIn("Candidate", resolved)
    self.assertNotIn("GroundingAttribution", resolved)

  def test_resolver_skips_excluded_schemas(self):
    schemas = {
        "Root": {
            "type": "object",
            "properties": {
                "kept": {"$ref": "#/components/schemas/Kept"},
                "dropped": {"$ref": "#/components/schemas/Dropped"},
            },
        },
        "Kept": {"type": "object", "properties": {}},
        "Dropped": {"type": "object", "properties": {}},
    }
    resolved = graph.resolve_all_types(
        schemas,
        ["Root"],
        excluded_schemas={"Dropped"},
        excluded_properties={},
    )
    self.assertEqual(set(resolved), {"Root", "Kept"})

  def test_property_ref_target(self):
    self.assertEqual(
        graph.property_ref_target({"$ref": "#/components/schemas/A"}), "A"
    )
    self.assertEqual(
        graph.property_ref_target(
            {"type": "array", "items": {"$ref": "#/components/schemas/B"}}
        ),
        "B",
    )
    self.assertIsNone(graph.property_ref_target({"type": "string"}))
    self.assertIsNone(
        graph.property_ref_target(
            {"type": "array", "items": {"type": "string"}}
        )
    )

  def test_find_cycle_nodes_detects_self_referential_types(self):
    dependency_graph = {
        "Schema": {"Schema", "DataType"},
        "DataType": set(),
        "NonCyclic": set(),
    }
    self.assertEqual(graph.find_cycle_nodes(dependency_graph), {"Schema"})

    indirect_graph = {
        "A": {"B"},
        "B": {"C"},
        "C": {"A"},
        "D": {"A"},
    }
    self.assertEqual(graph.find_cycle_nodes(indirect_graph), {"A", "B", "C"})

  def test_direct_dependency_graph_ignores_array_indirection(self):
    resolved = {
        "Node": {
            "type": "object",
            "properties": {
                "children": {
                    "type": "array",
                    "items": {"$ref": "#/components/schemas/Node"},
                },
                "leaf": {"$ref": "#/components/schemas/Leaf"},
            },
        },
        "Leaf": {"type": "object", "properties": {}},
    }
    dependency_graph = graph.build_direct_dependency_graph(
        resolved, excluded_properties={}
    )
    self.assertEqual(dependency_graph, {"Node": {"Leaf"}, "Leaf": set()})
    self.assertEqual(graph.find_cycle_nodes(dependency_graph), set())


def _ref(name):
  return {"$ref": f"#/components/schemas/{name}"}


def _object(**properties):
  return {"type": "object", "properties": properties}


class TestPartitionSchemas(unittest.TestCase):

  def setUp(self):
    super().setUp()
    self.schemas = {
        "RequestA": _object(
            common=_ref("Common"),
            onlyA=_ref("OnlyA"),
            dropped=_ref("Dropped"),
        ),
        "RequestB": _object(common=_ref("Common"), onlyB=_ref("OnlyB")),
        "Common": _object(leaf=_ref("Leaf")),
        "Leaf": _object(),
        "OnlyA": _object(),
        "OnlyB": _object(),
        "Dropped": _object(),
        # Dotted schemas follow their top-level parent when present.
        "OnlyA.Nested": _object(),
        # A dotted schema without its parent is partitioned on its own.
        "Orphan.Nested": _object(),
        "Unreached": _object(),
    }
    self.schemas["RequestB"]["properties"]["orphan"] = _ref("Orphan.Nested")

  def _partition(self, **kwargs):
    defaults = dict(
        surfaces=[("A", ["RequestA"]), ("B", ["RequestB"])],
        shared_directory="Shared",
        excluded_schemas=set(),
        excluded_properties={},
    )
    defaults.update(kwargs)
    return graph.partition_schemas(self.schemas, **defaults)

  def test_assigns_exclusive_and_shared_schemas(self):
    self.assertEqual(
        self._partition(),
        {
            "RequestA": "A",
            "RequestB": "B",
            "Common": "Shared",
            "Leaf": "Shared",
            "OnlyA": "A",
            "OnlyB": "B",
            "Dropped": "A",
            "OnlyA.Nested": "A",
            "Orphan.Nested": "B",
            "Unreached": "Shared",
        },
    )

  def test_root_reachable_from_another_surface_is_shared(self):
    assignments = self._partition(
        surfaces=[("A", ["RequestA"]), ("B", ["RequestB", "OnlyA"])]
    )
    self.assertEqual(assignments["OnlyA"], "Shared")
    self.assertEqual(assignments["OnlyA.Nested"], "Shared")
    self.assertEqual(assignments["RequestA"], "A")

  def test_honors_exclusions(self):
    assignments = self._partition(
        excluded_properties={"RequestB": {"common"}},
        excluded_schemas={"Dropped"},
    )
    self.assertEqual(assignments["Common"], "A")
    self.assertEqual(assignments["Leaf"], "A")
    # Excluded schemas are unreachable, so they fall back to shared.
    self.assertEqual(assignments["Dropped"], "Shared")

  def test_partitions_across_multiple_backend_graphs_without_merging(self):
    backend_a = {
        "RequestA": _object(shared=_ref("SharedType")),
        "RequestB": _object(shared=_ref("SharedType")),
        "SharedType": _object(),
    }
    backend_b = {
        "RequestA": _object(onlyBBackend=_ref("Extra")),
        "RequestB": _object(divergent=_ref("VertexOnly")),
        "Extra": _object(),
        "VertexOnly": _object(),
    }
    assignments = graph.partition_schemas(
        [backend_a, backend_b],
        surfaces=[("A", ["RequestA"]), ("B", ["RequestB"])],
        shared_directory="Shared",
    )
    self.assertEqual(assignments["SharedType"], "Shared")
    self.assertEqual(assignments["Extra"], "A")
    self.assertEqual(assignments["VertexOnly"], "B")

  def test_rejects_unknown_surface_root(self):
    with self.assertRaisesRegex(ValueError, r"Surface 'B'.*MissingRoot"):
      self._partition(surfaces=[("A", ["RequestA"]), ("B", ["MissingRoot"])])

  def test_accepts_surface_root_present_in_only_one_backend(self):
    backend_a = {
        "RequestA": _object(shared=_ref("Common")),
        "Common": _object(),
    }
    backend_b = {
        "RequestB": _object(shared=_ref("Common")),
        "Common": _object(),
    }
    assignments = graph.partition_schemas(
        [backend_a, backend_b],
        surfaces=[("A", ["RequestA"]), ("B", ["RequestB"])],
        shared_directory="Shared",
    )
    self.assertEqual(assignments["RequestA"], "A")
    self.assertEqual(assignments["RequestB"], "B")
    self.assertEqual(assignments["Common"], "Shared")
