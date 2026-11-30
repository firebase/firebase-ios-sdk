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

"""API parity gate for FirebaseCore.

FirebaseCore's public Swift and Objective-C APIs must not change while the
module is reimplemented in Swift. This tool records the API surface and
compares a candidate surface against the committed baselines in
FirebaseCore/Tests/APIBaselines.

  dump   Write the current API surface to a directory.
  check  Compare the current API surface with the committed baselines.
  update Regenerate the committed baselines (only when an API change has been
         reviewed and approved).

Two surfaces are recorded:

  swift/<platform>.json         swift-api-digester dump of the Swift view of
                                the FirebaseCore module, per platform.
  swift/FirebaseCore.swiftinterface
                                Human-readable Swift view (iOS), for review.
  objc/FirebaseCore.symbols.json
                                Normalized `clang -extract-api` symbol graph of
                                the Objective-C public headers.

By default the module is built from the Objective-C public headers. Use
--swift-module-path once FirebaseCore is a Swift module, to point at the
directory containing FirebaseCore.swiftmodule for each platform, and
--objc-header to point at the umbrella header plus generated
FirebaseCore-Swift.h.

The baselines depend on the toolchain. Run with the Xcode recorded in
metadata.json (set DEVELOPER_DIR), which is the Xcode that the api-baselines
job in .github/workflows/sdk.core.yml uses.
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
BASELINE_DIR = os.path.join(REPO_ROOT, "FirebaseCore", "Tests", "APIBaselines")
PUBLIC_DIR = os.path.join(REPO_ROOT, "FirebaseCore", "Sources", "Public")
PUBLIC_HEADERS_DIR = os.path.join(PUBLIC_DIR, "FirebaseCore")
SWIFT_SOURCES_DIR = os.path.join(REPO_ROOT, "FirebaseCore", "Swift", "Sources")
UMBRELLA_HEADER = os.path.join(PUBLIC_HEADERS_DIR, "FirebaseCore.h")
MODULE = "FirebaseCore"
OBJC_SUBMODULE = "FirebaseCoreObjC"
INTERNAL_PUBLIC_HEADERS = {
    "FirebaseCore-SwiftImport.h",
    "FirebaseCore-SwiftSnapshot.h",
}

# name -> (xcrun sdk, target triple)
PLATFORMS = {
    "ios": ("iphonesimulator", "arm64-apple-ios15.0-simulator"),
    "catalyst": ("macosx", "arm64-apple-ios15.0-macabi"),
    "macos": ("macosx", "arm64-apple-macos11.0"),
    "tvos": ("appletvsimulator", "arm64-apple-tvos15.0-simulator"),
    "watchos": ("watchsimulator", "arm64-apple-watchos8.0-simulator"),
}
INTERFACE_PLATFORM = "ios"

# Keys in digester dumps that differ between machines or don't describe API.
VOLATILE_KEYS = {"location", "tool_arguments"}

# Diagnostics from `swift-api-digester -diagnose-sdk` that are noise when one
# side is a Clang module and the other a Swift module.
NOISE_PATTERNS = [
    # Builtin Clang typealiases that appear in dumps of Clang modules only.
    re.compile(r"TypeAlias __\w+ has been removed"),
    # Swift dumps omit implicit ObjC names. Selectors are checked by the
    # Objective-C gate and the runtime ABI test instead.
    re.compile(r"has ObjC name change from \S+ to\s*$"),
    # Clang NS_SWIFT_SENDABLE adds a synthetic Sendable declAttribute in
    # addition to Sendable conformance; Swift expresses it only as a
    # conformance, which swift-api-digester still checks separately.
    re.compile(r"is now without @Sendable$"),
]
SECTION_HEADER = re.compile(r"^/\* .* \*/$")


def log(message):
  print(message, file=sys.stderr)


def run(cmd, **kwargs):
  try:
    return subprocess.run(
        cmd, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        universal_newlines=True, **kwargs
    )
  except subprocess.CalledProcessError as error:
    log("Command failed: " + " ".join(cmd))
    log(error.stdout)
    log(error.stderr)
    raise


def xcrun(*args):
  return run(["xcrun"] + list(args)).stdout.strip()


def toolchain_version():
  return xcrun("swiftc", "--version").splitlines()[0]


def sdk_path(sdk):
  return xcrun("--sdk", sdk, "--show-sdk-path")


def write_json(path, value):
  os.makedirs(os.path.dirname(path), exist_ok=True)
  with open(path, "w", encoding="utf-8") as f:
    json.dump(value, f, indent=2, sort_keys=True)
    f.write("\n")


def read_json(path):
  with open(path, encoding="utf-8") as f:
    return json.load(f)


# ---------------------------------------------------------------------------
# Swift surface


def header_module_dir(work_dir, umbrella):
  """Creates a module map for the Objective-C public headers."""
  module_dir = os.path.join(work_dir, "modulemap")
  os.makedirs(module_dir, exist_ok=True)
  module_map = os.path.join(module_dir, "module.modulemap")
  with open(module_map, "w", encoding="utf-8") as f:
    f.write(
        'module %s {\n  umbrella header "%s"\n  export *\n}\n'
        % (MODULE, umbrella)
    )
  return module_dir


def normalize_digester(node):
  if isinstance(node, dict):
    result = {}
    for key, value in node.items():
      if key in VOLATILE_KEYS:
        continue
      if key == "children" and isinstance(value, list):
        value = [
            child for child in value
            if not (
                isinstance(child, dict)
                and child.get("declKind") == "TypeAlias"
                and child.get("name", "").startswith("__")
            )
        ]
      result[key] = normalize_digester(value)
    return result
  if isinstance(node, list):
    return [normalize_digester(item) for item in node]
  return node


def swift_source_files():
  if not os.path.isdir(SWIFT_SOURCES_DIR):
    return []
  files = []
  for root, _, names in os.walk(SWIFT_SOURCES_DIR):
    for name in names:
      if name.endswith(".swift"):
        files.append(os.path.join(root, name))
  return sorted(files)


def has_objc_submodule():
  modulemap = os.path.join(PUBLIC_DIR, "module.modulemap")
  if not os.path.exists(modulemap):
    return False
  with open(modulemap, encoding="utf-8") as f:
    return ("module " + OBJC_SUBMODULE) in f.read()


def platform_extra_args(platform, sdk_dir):
  if platform != "catalyst":
    return []
  ios_support = os.path.join(sdk_dir, "System", "iOSSupport")
  return [
      "-F", os.path.join(ios_support, "System", "Library", "Frameworks"),
      "-I", os.path.join(ios_support, "usr", "include"),
  ]


def build_swift_module(platform, work_dir):
  """Builds FirebaseCore.swiftmodule and FirebaseCore-Swift.h for a platform."""
  sdk, target = PLATFORMS[platform]
  sdk_dir = sdk_path(sdk)
  out_dir = os.path.join(work_dir, "modules", platform)
  os.makedirs(out_dir, exist_ok=True)
  cmd = [
      "xcrun", "--sdk", sdk, "swiftc",
      "-emit-module",
      "-emit-module-path", os.path.join(out_dir, MODULE + ".swiftmodule"),
      "-module-name", MODULE,
      "-parse-as-library",
      "-swift-version", "6",
      "-Onone",
      "-target", target,
      "-sdk", sdk_dir,
      "-module-cache-path", os.path.join(work_dir, "mcache-" + platform),
      "-I", PUBLIC_DIR,
      "-emit-objc-header-path", os.path.join(out_dir, MODULE + "-Swift.h"),
  ] + platform_extra_args(platform, sdk_dir) + swift_source_files()
  run(cmd)
  return out_dir


def search_args(platform, args, work_dir, built_modules):
  if args.swift_module_path:
    paths = [p.replace("{platform}", platform) for p in args.swift_module_path]
  elif platform in built_modules:
    paths = [built_modules[platform], PUBLIC_DIR]
  else:
    paths = [header_module_dir(work_dir, args.umbrella_header)]
  result = []
  for path in paths:
    result += ["-I", path]
  return result


def dump_swift(out_dir, args, work_dir, built_modules):
  modules = [MODULE]
  if (args.swift_module_path or built_modules) and has_objc_submodule():
    modules.append(OBJC_SUBMODULE)

  for platform, (sdk, target) in sorted(PLATFORMS.items()):
    log("Dumping Swift API for %s" % platform)
    sdk_dir = sdk_path(sdk)
    raw = os.path.join(work_dir, "%s.raw.json" % platform)
    cmd = ["xcrun", "swift-api-digester", "-dump-sdk"]
    for mod in modules:
      cmd += ["-module", mod]
    cmd += [
        "-sdk", sdk_dir, "-target", target,
        "-module-cache-path", os.path.join(work_dir, "mcache-" + platform),
        "-o", raw,
    ] + platform_extra_args(platform, sdk_dir) + search_args(
        platform, args, work_dir, built_modules
    )
    run(cmd)
    write_json(
        os.path.join(out_dir, "swift", platform + ".json"),
        normalize_digester(read_json(raw)),
    )

  sdk, target = PLATFORMS[INTERFACE_PLATFORM]
  sdk_dir = sdk_path(sdk)
  interface = os.path.join(out_dir, "swift", MODULE + ".swiftinterface")
  cmd = [
      "xcrun", "swift-synthesize-interface", "-module-name", MODULE,
      "-sdk", sdk_dir, "-target", target,
      "-module-cache-path",
      os.path.join(work_dir, "mcache-" + INTERFACE_PLATFORM),
      "-o", interface,
  ] + search_args(INTERFACE_PLATFORM, args, work_dir, built_modules)
  run(cmd)


def surface_decls(node, path=()):
  """Yields (declKind, qualified printed name) for every public declaration."""
  if not isinstance(node, dict):
    return
  if node.get("spi_group_names"):
    return
  decl_kind = node.get("declKind")
  if decl_kind and decl_kind != "Import":
    path = path + (node.get("printedName", node.get("name", "")),)
    yield (decl_kind, ".".join(path))
  for child in node.get("children", []):
    if isinstance(child, dict) and child.get("declKind"):
      for item in surface_decls(child, path):
        yield item


def discardable_decls(node, path=()):
  """Yields the qualified printed name of every public declaration that is
  `@discardableResult`."""
  if not isinstance(node, dict):
    return
  if node.get("spi_group_names"):
    return
  decl_kind = node.get("declKind")
  if decl_kind and decl_kind != "Import":
    path = path + (node.get("printedName", node.get("name", "")),)
    if "DiscardableResult" in node.get("declAttributes", []):
      yield ".".join(path)
  for child in node.get("children", []):
    if isinstance(child, dict) and child.get("declKind"):
      for item in discardable_decls(child, path):
        yield item


def check_swift(baseline_dir, current_dir, allow):
  problems = []
  for platform in sorted(PLATFORMS):
    base = os.path.join(baseline_dir, "swift", platform + ".json")
    current = os.path.join(current_dir, "swift", platform + ".json")
    result = subprocess.run(
        [
            "xcrun", "swift-api-digester", "-diagnose-sdk", "-module", MODULE,
            "-input-paths", base, "-input-paths", current,
        ],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        universal_newlines=True,
    )
    for line in result.stdout.splitlines():
      line = line.strip()
      if not line or SECTION_HEADER.match(line):
        continue
      if any(p.search(line) for p in NOISE_PATTERNS):
        continue
      problems.append("swift[%s]: %s" % (platform, line))

    # The digester reports breaking changes only. Additions also change the
    # public API, so report them too.
    base_root = read_json(base)["ABIRoot"]
    current_root = read_json(current)["ABIRoot"]
    base_decls = set(surface_decls(base_root))
    current_decls = set(surface_decls(current_root))
    for kind, name in sorted(current_decls - base_decls):
      problems.append(
          "swift[%s]: %s %s has been added" % (platform, kind, name))

    # The digester doesn't report a declaration losing `@discardableResult`.
    # Swift imports Objective-C methods as `@discardableResult`, so without it
    # callers that ignore the result get new warnings.
    base_discardable = set(discardable_decls(base_root))
    current_discardable = set(discardable_decls(current_root))
    for name in sorted(base_discardable - current_discardable):
      problems.append(
          "swift[%s]: %s is no longer @discardableResult" % (platform, name))
  return [p for p in problems if not allowed(p, allow.get("swift", []))]


# ---------------------------------------------------------------------------
# Objective-C surface

NULLABILITY_TOKENS = {"nullable", "_Nullable", "__nullable", "nonnull",
                      "_Nonnull", "__nonnull", "null_unspecified",
                      "_Null_unspecified", "null_resettable"}
# Property attributes that are defaults, so their presence doesn't change the
# API. `strong` (for objects) and `assign` (for scalars) are also defaults and
# differ between hand-written Objective-C headers and Swift-generated headers.
DEFAULT_PROPERTY_ATTRIBUTES = {"readwrite", "atomic", "strong", "assign"}


def normalize_property_attributes(declaration):
  """Sorts property attributes and drops nullability and default attributes."""
  match = re.match(r"^@property \(([^)]*)\)(.*)$", declaration)
  if not match:
    return declaration
  attributes = [a.strip() for a in match.group(1).split(",")]
  attributes = sorted(
      a for a in attributes
      if a and a not in NULLABILITY_TOKENS
      and a not in DEFAULT_PROPERTY_ATTRIBUTES
  )
  return "@property (%s)%s" % (", ".join(attributes), match.group(2))


def normalize_objc_declaration(declaration):
  """Normalizes Objective-C declarations across Clang and Swift headers."""
  declaration = normalize_property_attributes(declaration)
  # Swift-generated headers write `enum FIRLoggerLevel` and
  # `enum NSComparisonResult` in method signatures where ObjC writes typedefs.
  if not declaration.startswith("enum "):
    declaration = re.sub(r"\benum ((?:FIR|NS)\w+)\b", r"\1", declaration)
  return declaration


def normalize_objc_usr(usr):
  """Strips Swift's external_source_symbol module tag from Objective-C USRs."""
  prefix = "c:@M@%s@" % MODULE
  if not usr.startswith(prefix):
    return usr
  rest = usr[len(prefix):]
  if rest.startswith("objc("):
    return "c:" + rest
  return "c:@" + rest


def normalize_objc_symbol(symbol):
  # `clang -extract-api` drops nullability from method signatures, so
  # nullability is not compared here. It's covered by the Swift gate: the
  # Swift view of a header shows nullability as optionality, and a Swift
  # module's generated header derives its nullability from Swift types.
  tokens = []
  for fragment in symbol.get("declarationFragments", []):
    text = fragment.get("spelling", "")
    if text.strip() in NULLABILITY_TOKENS:
      continue
    tokens.append(text)
  declaration = re.sub(r"\s+", " ", "".join(tokens)).strip()
  declaration = re.sub(r"\s*\*\s*", " *", declaration)
  declaration = normalize_objc_declaration(declaration)
  deprecated = any(
      item.get("isUnconditionallyDeprecated") or "deprecated" in item
      for item in symbol.get("availability", [])
  )
  return {
      "kind": symbol["kind"]["identifier"],
      "path": ".".join(symbol.get("pathComponents", [])),
      "declaration": declaration,
      "deprecated": deprecated,
  }


def dump_objc(out_dir, args, work_dir, built_modules):
  log("Extracting Objective-C API")
  sdk, target = PLATFORMS[INTERFACE_PLATFORM]
  raw = os.path.join(work_dir, "objc.raw.json")
  swift_header = None
  if INTERFACE_PLATFORM in built_modules:
    swift_header = os.path.join(
        built_modules[INTERFACE_PLATFORM], MODULE + "-Swift.h"
    )
  if args.objc_header:
    headers = list(args.objc_header)
  else:
    headers = sorted(
        os.path.join(PUBLIC_HEADERS_DIR, name)
        for name in os.listdir(PUBLIC_HEADERS_DIR)
        if name.endswith(".h") and name not in INTERNAL_PUBLIC_HEADERS
    )
    if swift_header and os.path.exists(swift_header):
      headers.append(swift_header)
  cmd = [
      "xcrun", "clang", "-extract-api", "--product-name=" + MODULE,
      "-x", "objective-c-header", "-isysroot", sdk_path(sdk), "-target", target,
      "-I", PUBLIC_DIR,
      "-o", raw,
  ]
  if swift_header and os.path.exists(swift_header):
    cmd += ["-I", os.path.dirname(swift_header)]
  else:
    cmd += [
        "-fmodules",
        "-fmodules-cache-path=" + os.path.join(work_dir, "mcache-objc"),
    ]
  for include in args.objc_include or []:
    cmd += ["-I", include]
  run(cmd + headers)
  graph = read_json(raw)
  symbols = {}
  swift_preamble_prefix = "c:%s-Swift.h@" % MODULE
  for symbol in graph.get("symbols", []):
    usr = symbol["identifier"]["precise"]
    if usr.startswith(swift_preamble_prefix):
      continue
    symbols[normalize_objc_usr(usr)] = normalize_objc_symbol(symbol)
  write_json(os.path.join(out_dir, "objc", MODULE + ".symbols.json"), symbols)


def check_objc(baseline_dir, current_dir, allow):
  name = os.path.join("objc", MODULE + ".symbols.json")
  base = read_json(os.path.join(baseline_dir, name))
  current = read_json(os.path.join(current_dir, name))
  problems = []
  for usr in sorted(set(base) - set(current)):
    problems.append("objc: %s has been removed" % usr)
  for usr in sorted(set(current) - set(base)):
    problems.append("objc: %s has been added" % usr)
  for usr in sorted(set(base) & set(current)):
    for key in ("kind", "declaration", "deprecated"):
      base_val = base[usr][key]
      curr_val = current[usr][key]
      if key == "declaration":
        base_val = normalize_objc_declaration(base_val)
        curr_val = normalize_objc_declaration(curr_val)
      if base_val != curr_val:
        problems.append(
            "objc: %s %s changed from %r to %r"
            % (usr, key, base_val, curr_val)
        )
  return [p for p in problems if not allowed(p, allow.get("objc", []))]


# ---------------------------------------------------------------------------
# Commands


def allowed(problem, entries):
  for entry in entries:
    if re.search(entry["pattern"], problem):
      return True
  return False


def load_allowlist():
  path = os.path.join(BASELINE_DIR, "allowlist.json")
  if not os.path.exists(path):
    return {}
  return read_json(path)


def dump(out_dir, args):
  work_dir = tempfile.mkdtemp(prefix="core_api_")
  try:
    built_modules = {}
    if not args.swift_module_path and swift_source_files():
      for platform in sorted(PLATFORMS):
        log("Building Swift module for %s" % platform)
        built_modules[platform] = build_swift_module(platform, work_dir)
    dump_swift(out_dir, args, work_dir, built_modules)
    dump_objc(out_dir, args, work_dir, built_modules)
  finally:
    shutil.rmtree(work_dir, ignore_errors=True)
  write_json(
      os.path.join(out_dir, "metadata.json"),
      {"toolchain": toolchain_version()},
  )


def cmd_dump(args):
  dump(args.out, args)


def cmd_update(args):
  dump(BASELINE_DIR, args)
  log("Updated baselines in %s" % BASELINE_DIR)


def cmd_check(args):
  metadata = read_json(os.path.join(BASELINE_DIR, "metadata.json"))
  current_toolchain = toolchain_version()
  if metadata["toolchain"] != current_toolchain:
    log(
        "warning: baselines were generated with '%s' but the current toolchain "
        "is '%s'. Set DEVELOPER_DIR to the baseline Xcode."
        % (metadata["toolchain"], current_toolchain)
    )
  current_dir = args.current
  temp_dir = None
  try:
    if not current_dir:
      temp_dir = tempfile.mkdtemp(prefix="core_api_current_")
      current_dir = temp_dir
      dump(current_dir, args)
    allow = load_allowlist()
    problems = check_swift(BASELINE_DIR, current_dir, allow)
    problems += check_objc(BASELINE_DIR, current_dir, allow)
  finally:
    if temp_dir:
      shutil.rmtree(temp_dir, ignore_errors=True)
  if problems:
    log("FirebaseCore public API changed:")
    for problem in problems:
      log("  " + problem)
    log(
        "If the change is intended and approved, add an entry to "
        "FirebaseCore/Tests/APIBaselines/allowlist.json, or regenerate the "
        "baselines with `scripts/core_api/core_api.py update`."
    )
    return 1
  log("FirebaseCore public API matches the baselines.")
  return 0


def add_surface_args(parser):
  parser.add_argument(
      "--umbrella-header", default=UMBRELLA_HEADER,
      help="Umbrella header used to build the module from Objective-C headers.",
  )
  parser.add_argument(
      "--swift-module-path", action="append",
      help="Directory containing FirebaseCore.swiftmodule. May contain "
      "'{platform}'. Repeat for dependencies. Replaces the header-based "
      "module.",
  )
  parser.add_argument(
      "--objc-header", action="append",
      help="Header to extract the Objective-C API from. Repeatable. Defaults "
      "to every public header.",
  )
  parser.add_argument(
      "--objc-include", action="append",
      help="Extra include directory for Objective-C extraction. Repeatable.",
  )


def main():
  parser = argparse.ArgumentParser(
      description=__doc__, formatter_class=argparse.RawTextHelpFormatter)
  subparsers = parser.add_subparsers(dest="command")
  subparsers.required = True

  dump_parser = subparsers.add_parser("dump", help="Write the current API.")
  dump_parser.add_argument("--out", required=True)
  add_surface_args(dump_parser)
  dump_parser.set_defaults(func=cmd_dump)

  update_parser = subparsers.add_parser("update", help="Regenerate baselines.")
  add_surface_args(update_parser)
  update_parser.set_defaults(func=cmd_update)

  check_parser = subparsers.add_parser("check", help="Compare with baselines.")
  check_parser.add_argument(
      "--current", help="Directory from a previous `dump`. Dumps if omitted."
  )
  add_surface_args(check_parser)
  check_parser.set_defaults(func=cmd_check)

  args = parser.parse_args()
  sys.exit(args.func(args) or 0)


if __name__ == "__main__":
  main()
