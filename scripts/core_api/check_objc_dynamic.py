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

"""Lint check (S5): verify public @objc members on Core classes are dynamic.

Other Firebase products' Objective-C tests and customer apps mock `FIRApp`,
`FIROptions`, `FIRConfiguration`, and `FIRTimestamp` with OCMock. Swift calls
into an OCMock proxy crash or silently bypass stubs unless the member uses
Objective-C message dispatch (`@objc dynamic`).

This script parses the Swift sources of the four public classes and fails if
any `public` or `open` `@objc` property or method (including `override`s that
inherit `@objc` from `NSObject`) is missing the `dynamic` modifier.
"""

import os
import re
import sys

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
PUBLIC_CLASS_FILES = [
    "FirebaseCore/Swift/Sources/FirebaseApp.swift",
    "FirebaseCore/Swift/Sources/FirebaseOptions.swift",
    "FirebaseCore/Swift/Sources/FirebaseConfiguration.swift",
    "FirebaseCore/Swift/Sources/Timestamp.swift",
]

# Match public/open declarations of func or var (excluding init, which OCMock
# cannot intercept from Swift per spike S5).
MEMBER_DECL = re.compile(
    r"^\s*(?:override\s+)?(?:public|open)\b.*?\b(?:func|var)\s+(\w+)"
)


def strip_comment(line):
  idx = line.find("//")
  return line[:idx] if idx != -1 else line


def check_file(rel_path):
  full_path = os.path.join(REPO_ROOT, rel_path)
  with open(full_path, encoding="utf-8") as f:
    lines = f.readlines()

  problems = []
  # Track pending attributes attached to the next declaration.
  pending_nonobjc = False
  pending_objc = False
  in_block_comment = False

  for lineno, raw_line in enumerate(lines, start=1):
    line = raw_line
    if in_block_comment:
      if "*/" in line:
        in_block_comment = False
        line = line.split("*/", 1)[1]
      else:
        continue
    if "/*" in line:
      before, after = line.split("/*", 1)
      if "*/" not in after:
        in_block_comment = True
      line = before

    code = strip_comment(line).strip()
    if not code:
      continue

    if "@nonobjc" in code:
      pending_nonobjc = True
    if "@objc" in code:
      pending_objc = True

    if code.startswith("#"):
      continue

    match = MEMBER_DECL.match(code)
    if match:
      member_name = match.group(1)
      is_override = bool(re.search(r"\boverride\b", code))
      is_dynamic = bool(re.search(r"\bdynamic\b", code))
      is_objc_member = (pending_objc or is_override) and not pending_nonobjc
      if is_objc_member and not is_dynamic:
        problems.append(
            "%s:%d: public/open @objc member '%s' is missing 'dynamic'"
            % (rel_path, lineno, member_name)
        )
      pending_nonobjc = False
      pending_objc = False
    elif not code.startswith("@") and not re.match(
        r"^(?:public|open|internal|private|fileprivate)\s+(?:final\s+)?class\b",
        code,
    ):
      # Reset attribute tracking on other statements/initializers.
      if any(
          tok in code
          for tok in (
              "init(", "init?(", "deinit", "return ", "let ", "private ",
              "internal ",
          )
      ):
        pending_nonobjc = False
        pending_objc = False

  return problems


def main():
  all_problems = []
  for rel_path in PUBLIC_CLASS_FILES:
    all_problems.extend(check_file(rel_path))
  if all_problems:
    for problem in all_problems:
      print("error:", problem, file=sys.stderr)
    sys.exit(1)
  print(
      "S5 @objc dynamic check OK (%d files checked)." % len(PUBLIC_CLASS_FILES)
  )


if __name__ == "__main__":
  main()
