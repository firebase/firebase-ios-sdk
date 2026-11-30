#!/usr/bin/env python3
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

"""Checks that FirebaseCore's public Objective-C members are `dynamic` (S5).

Other Firebase products' Objective-C tests and customer apps mock `FIRApp`,
`FIROptions`, `FIRConfiguration`, and `FIRTimestamp` with OCMock. Swift calls
into an OCMock proxy crash or silently bypass stubs unless the member uses
Objective-C message dispatch (`@objc dynamic`).

This script reads the `swift-api-digester` dumps that
`scripts/core_api/core_api.py dump` writes, so it sees what the compiler sees:
inferred `@objc`, members declared in extensions, and any way of writing a
declaration. It fails if a public or open method, property, or subscript of
the public classes is `@objc` but not `dynamic`, which includes `@objc let`.
Initializers are skipped: OCMock can't intercept them from Swift anyway.

Usage:
  check_objc_dynamic.py DUMP_DIR    Checks DUMP_DIR/swift/*.json.
  check_objc_dynamic.py --self-test Checks the checker.
"""

import glob
import json
import os
import sys

PUBLIC_CLASSES = ("FirebaseApp", "FirebaseConfiguration", "FirebaseOptions",
                  "Timestamp")
MEMBER_KINDS = ("Func", "Subscript", "Var")


def find_classes(node, found):
  """Collects the public classes in a digester dump, keyed by name."""
  if not isinstance(node, dict):
    return
  if node.get("declKind") == "Class" and node.get("name") in PUBLIC_CLASSES:
    found[node["name"]] = node
  for child in node.get("children", []):
    find_classes(child, found)


def check_class(class_node):
  """Returns (number of @objc members, problems) for one class."""
  checked = 0
  problems = []
  for member in class_node.get("children", []):
    if not isinstance(member, dict):
      continue
    if member.get("declKind") not in MEMBER_KINDS:
      continue
    if member.get("spi_group_names"):
      continue
    attributes = member.get("declAttributes", [])
    if "ObjC" not in attributes:
      continue
    checked += 1
    if "Dynamic" not in attributes:
      problems.append("%s.%s is @objc but not dynamic"
                      % (class_node["name"], member.get("printedName")))
  return checked, problems


def check_dump(root):
  """Returns (number of @objc members, problems) for one dump."""
  classes = {}
  find_classes(root, classes)
  checked = 0
  problems = []
  for name in PUBLIC_CLASSES:
    if name not in classes:
      problems.append("class %s is missing from the dump" % name)
      continue
    count, class_problems = check_class(classes[name])
    checked += count
    problems += class_problems
  return checked, problems


def self_test():
  def member(kind, name, attributes, spi=False):
    node = {"declKind": kind, "printedName": name,
            "declAttributes": attributes}
    if spi:
      node["spi_group_names"] = ["FirebaseCoreInternal"]
    return node

  app = {"declKind": "Class", "name": "FirebaseApp", "children": [
      member("Func", "app()", ["Dynamic", "ObjC"]),
      member("Var", "name", ["ObjC"]),
      member("Func", "delete()", ["NonObjC"]),
      member("Constructor", "init()", ["ObjC", "Override"]),
      member("Func", "internalHook()", ["ObjC"], spi=True),
  ]}
  others = [{"declKind": "Class", "name": name, "children": []}
            for name in PUBLIC_CLASSES if name != "FirebaseApp"]
  root = {"children": [app] + others}
  checked, problems = check_dump(root)
  expected = ["FirebaseApp.name is @objc but not dynamic"]
  if checked != 2 or problems != expected:
    print("self test failed: %d members, %s" % (checked, problems),
          file=sys.stderr)
    return 1
  _, problems = check_dump({"children": [app]})
  if "class Timestamp is missing from the dump" not in problems:
    print("self test failed: missing classes not reported", file=sys.stderr)
    return 1
  print("check_objc_dynamic.py self test OK.")
  return 0


def main():
  if len(sys.argv) != 2:
    print(__doc__, file=sys.stderr)
    return 2
  if sys.argv[1] == "--self-test":
    return self_test()
  paths = sorted(glob.glob(os.path.join(sys.argv[1], "swift", "*.json")))
  if not paths:
    print("error: no digester dumps in %s/swift" % sys.argv[1],
          file=sys.stderr)
    return 1
  failed = False
  for path in paths:
    with open(path, encoding="utf-8") as f:
      root = json.load(f).get("ABIRoot", {})
    checked, problems = check_dump(root)
    platform = os.path.splitext(os.path.basename(path))[0]
    for problem in problems:
      print("error: %s: %s" % (platform, problem), file=sys.stderr)
      failed = True
    if checked == 0:
      print("error: %s: no @objc members found" % platform, file=sys.stderr)
      failed = True
  if failed:
    return 1
  print("S5 @objc dynamic check OK (%d dumps checked)." % len(paths))
  return 0


if __name__ == "__main__":
  sys.exit(main())
