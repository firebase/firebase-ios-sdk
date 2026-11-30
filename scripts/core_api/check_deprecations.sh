#!/usr/bin/env bash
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

# Verifies FirebaseCore's public and internal deprecation contracts:
# 1. Each deprecated Objective-C public symbol fails under -Werror=deprecated-declarations
#    (across both modular `@import FirebaseCore;` and non-modular `#import` in ObjC & ObjC++).
# 2. The replacements compile cleanly under -Werror=deprecated-declarations.
# 3. Internal `FIR_DEPRECATED_INTERNAL` symbols warn when `FIR_WARN_INTERNAL_OBJC_DEPRECATIONS`
#    is defined and compile cleanly when it is not.
# 4. Objective-C-only deprecated/internal symbols are unavailable from Swift.
#
# Honors DEVELOPER_DIR and CLANG_MODULE_CACHE_PATH.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PUBLIC_DIR="$ROOT/FirebaseCore/Sources/Public"
EXT_DIR="$ROOT/FirebaseCore/Extension"
SHIM_DIR="$ROOT/FirebaseCore/SwiftShim/include"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/firebasecore-deprecations.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

MC="${CLANG_MODULE_CACHE_PATH:-$TMP/mcache}"
SDK="macosx"
TRIPLE="arm64-apple-macos11.0"
SDK_PATH="$(xcrun --sdk "$SDK" --show-sdk-path)"

# Build FirebaseCore.swiftmodule + FirebaseCore-Swift.h + modulemap for clang.
SWIFT_DIR="$TMP/swift"
mkdir -p "$SWIFT_DIR"
SWIFT_FILES=()
while IFS= read -r file; do
  SWIFT_FILES+=("$file")
done < <(find "$ROOT/FirebaseCore/Swift/Sources" -name '*.swift' | sort)

xcrun --sdk "$SDK" swiftc \
  -emit-module \
  -emit-module-path "$SWIFT_DIR/FirebaseCore.swiftmodule" \
  -module-name FirebaseCore \
  -parse-as-library \
  -swift-version 6 \
  -Onone \
  -target "$TRIPLE" \
  -sdk "$SDK_PATH" \
  -module-cache-path "$MC" \
  -I "$PUBLIC_DIR" \
  -emit-objc-header-path "$SWIFT_DIR/FirebaseCore-Swift.h" \
  "${SWIFT_FILES[@]}"

cat > "$SWIFT_DIR/module.modulemap" <<EOF
module FirebaseCore {
  header "FirebaseCore-Swift.h"
  export *
}
EOF

# Build an Extension modulemap for Swift negative tests.
EXT_MM_DIR="$TMP/extmm"
mkdir -p "$EXT_MM_DIR"
cat > "$EXT_MM_DIR/module.modulemap" <<EOF
module FirebaseCoreExtension {
  umbrella header "$EXT_DIR/FirebaseCoreInternal.h"
  export *
}
EOF

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# Compiles Objective-C(++) `code` with -Werror=deprecated-declarations and expects it to fail
# because `symbol` is deprecated, not for any other reason.
expect_objc_deprecated() {
  local label="$1"
  local lang="$2"
  local extra_flags="$3"
  local symbol="$4"
  local code="$5"
  local src="$TMP/dep_${label}.${lang}"
  printf '%s\n' "$code" > "$src"
  local out="$TMP/dep_${label}.out"
  # shellcheck disable=SC2086
  if xcrun --sdk "$SDK" clang -fsyntax-only -target "$TRIPLE" -isysroot "$SDK_PATH" \
      -I "$SWIFT_DIR" -I "$PUBLIC_DIR" -I "$ROOT" \
      -fmodules-cache-path="$MC" -Werror=deprecated-declarations \
      $extra_flags "$src" >"$out" 2>&1; then
    fail "$label unexpectedly compiled without a deprecation error"
  fi
  if ! grep -q -F "'$symbol' is deprecated" "$out"; then
    cat "$out" >&2
    fail "$label failed, but not because '$symbol' is deprecated"
  fi
  echo "OK (deprecated as expected): $label"
}

expect_objc_clean() {
  local label="$1"
  local lang="$2"
  local extra_flags="$3"
  local code="$4"
  local src="$TMP/clean_${label}.${lang}"
  printf '%s\n' "$code" > "$src"
  # shellcheck disable=SC2086
  xcrun --sdk "$SDK" clang -fsyntax-only -target "$TRIPLE" -isysroot "$SDK_PATH" \
    -I "$SWIFT_DIR" -I "$PUBLIC_DIR" -I "$ROOT" \
    -fmodules-cache-path="$MC" -Werror -Werror=deprecated-declarations \
    $extra_flags "$src"
  echo "OK (clean): $label"
}

# Type-checks Swift `code` and returns swiftc's exit status. Writes its output to `$out`.
typecheck_swift() {
  local src="$1"
  local out="$2"
  xcrun --sdk "$SDK" swiftc -typecheck -target "$TRIPLE" -sdk "$SDK_PATH" \
    -swift-version 6 -module-cache-path "$MC" \
    -I "$SWIFT_DIR" -I "$PUBLIC_DIR" -I "$SHIM_DIR" -I "$EXT_MM_DIR" -I "$ROOT" \
    "$src" >"$out" 2>&1
}

# Expects Swift `code` to type-check, so that the checks below fail only because of the symbol
# they use, not because the modules can't be imported.
expect_swift_ok() {
  local label="$1"
  local code="$2"
  local src="$TMP/swiftok_${label}.swift"
  printf '%s\n' "$code" > "$src"
  local out="$TMP/swiftok_${label}.out"
  if ! typecheck_swift "$src" "$out"; then
    cat "$out" >&2
    fail "Swift control $label didn't compile"
  fi
  echo "OK (compiles in Swift): $label"
}

# Expects Swift `code` to fail because `symbol` isn't available in Swift.
expect_swift_unavailable() {
  local label="$1"
  local symbol="$2"
  local code="$3"
  local src="$TMP/swift_${label}.swift"
  printf '%s\n' "$code" > "$src"
  local out="$TMP/swift_${label}.out"
  if typecheck_swift "$src" "$out"; then
    fail "Swift $label unexpectedly compiled"
  fi
  if ! grep -E "error: .*(is unavailable|cannot find|has no member)" "$out" |
      grep -q -E "'${symbol}('|\()"; then
    cat "$out" >&2
    fail "Swift $label failed, but not because '$symbol' is unavailable"
  fi
  echo "OK (unavailable in Swift): $label"
}

# 1. Public deprecations under modular ObjC (`@import FirebaseCore;`).
expect_objc_deprecated "mod_logger_min" "m" "-fmodules" "_FIRLoggerLevelMinDeprecated" \
  '@import FirebaseCore; FIRLoggerLevel f(void) { return FIRLoggerLevelMin; }'
expect_objc_deprecated "mod_logger_max" "m" "-fmodules" "_FIRLoggerLevelMaxDeprecated" \
  '@import FirebaseCore; FIRLoggerLevel f(void) { return FIRLoggerLevelMax; }'
expect_objc_deprecated "mod_version_fn" "m" "-fmodules" "FIRFirebaseVersion" \
  '@import FirebaseCore; NSString *f(void) { return FIRFirebaseVersion(); }'
expect_objc_deprecated "mod_callback_typedef" "m" "-fmodules" "FIRAppVoidBoolCallback" \
  '@import FirebaseCore; void f(FIRAppVoidBoolCallback cb) { (void)cb; }'

# 2. Public deprecations under non-modular ObjC++ (`#import <FirebaseCore/FirebaseCore.h>`).
expect_objc_deprecated "objcpp_logger_min" "mm" "" "_FIRLoggerLevelMinDeprecated" \
  '#import <FirebaseCore/FirebaseCore.h>
FIRLoggerLevel f(void) { return FIRLoggerLevelMin; }'
expect_objc_deprecated "objcpp_logger_max" "mm" "" "_FIRLoggerLevelMaxDeprecated" \
  '#import <FirebaseCore/FirebaseCore.h>
FIRLoggerLevel f(void) { return FIRLoggerLevelMax; }'
expect_objc_deprecated "objcpp_version_fn" "mm" "" "FIRFirebaseVersion" \
  '#import <FirebaseCore/FirebaseCore.h>
NSString *f(void) { return FIRFirebaseVersion(); }'
expect_objc_deprecated "objcpp_callback_typedef" "mm" "" "FIRAppVoidBoolCallback" \
  '#import <FirebaseCore/FirebaseCore.h>
void f(FIRAppVoidBoolCallback cb) { (void)cb; }'

# 3. Replacements compile cleanly without warnings, and deprecated symbols work under pragma.
expect_objc_clean "replacements_objc" "m" "-fmodules" \
  '@import FirebaseCore;
void f(FIRApp *app) {
  FIRLoggerLevel lo = FIRLoggerLevelError;
  FIRLoggerLevel hi = FIRLoggerLevelDebug;
  NSString *v = FIRApp.firebaseVersion;
  [app deleteApp:^(BOOL success) { (void)success; }];
  (void)lo; (void)hi; (void)v;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  FIRLoggerLevel oldLo = FIRLoggerLevelMin;
  FIRLoggerLevel oldHi = FIRLoggerLevelMax;
  NSString *oldV = FIRFirebaseVersion();
  FIRAppVoidBoolCallback cb = ^(BOOL ok) { (void)ok; };
  (void)oldLo; (void)oldHi; (void)oldV; (void)cb;
#pragma clang diagnostic pop
}'

expect_objc_clean "replacements_objcpp" "mm" "" \
  '#import <FirebaseCore/FirebaseCore.h>
void f(FIRApp *app) {
  FIRLoggerLevel lo = FIRLoggerLevelError;
  FIRLoggerLevel hi = FIRLoggerLevelDebug;
  NSString *v = FIRApp.firebaseVersion;
  [app deleteApp:^(BOOL success) { (void)success; }];
  (void)lo; (void)hi; (void)v;
}'

# 4. Internal opt-in deprecations (`FIR_DEPRECATED_INTERNAL`). The Extension headers themselves
# compile cleanly with the opt-in, so the opt-in checks fail only because of the symbols they use.
expect_objc_clean "internal_default_off" "m" "-fmodules" \
  '#import "FirebaseCore/Extension/FirebaseCoreInternal.h"
NSString *f(void) { (void)FIRGetLoggerLevel(); return kFIRDefaultAppName; }'

expect_objc_clean "internal_opt_in_unused" "m" "-fmodules -DFIR_WARN_INTERNAL_OBJC_DEPRECATIONS" \
  '#import "FirebaseCore/Extension/FirebaseCoreInternal.h"
void f(void) {}'

expect_objc_deprecated "internal_opt_in_constant" "m" \
  "-fmodules -DFIR_WARN_INTERNAL_OBJC_DEPRECATIONS" "kFIRDefaultAppName" \
  '#import "FirebaseCore/Extension/FirebaseCoreInternal.h"
NSString *f(void) { return kFIRDefaultAppName; }'

expect_objc_deprecated "internal_opt_in_logger" "m" \
  "-fmodules -DFIR_WARN_INTERNAL_OBJC_DEPRECATIONS" "FIRGetLoggerLevel" \
  '#import "FirebaseCore/Extension/FirebaseCoreInternal.h"
FIRLoggerLevel f(void) { return FIRGetLoggerLevel(); }'

# 5. Swift must not see Objective-C-only deprecated or internal duplicates. The controls show that
# the modules import, so each check below fails only because of its symbol.
expect_swift_ok "core" \
  'import FirebaseCore
let _ = FirebaseVersion()'
expect_swift_ok "core_and_extension" \
  'import FirebaseCore
import FirebaseCoreExtension
let _ = FirebaseApp.isDefaultAppConfigured()'

expect_swift_unavailable "FIRFirebaseVersion" "FIRFirebaseVersion" \
  'import FirebaseCore
let _ = FIRFirebaseVersion()'
expect_swift_unavailable "FIRLoggerLevelMin" "FIRLoggerLevelMin" \
  'import FirebaseCore
let _ = FIRLoggerLevelMin'
expect_swift_unavailable "FIRLoggerLevelMax" "FIRLoggerLevelMax" \
  'import FirebaseCore
let _ = FIRLoggerLevelMax'
expect_swift_unavailable "FIRAppVoidBoolCallback" "FIRAppVoidBoolCallback" \
  'import FirebaseCore
let _: FIRAppVoidBoolCallback? = nil'
expect_swift_unavailable "FIRApp_firebaseVersion" "firebaseVersion" \
  'import FirebaseCore
let _ = FirebaseApp.firebaseVersion'
expect_swift_unavailable "kFIRDefaultAppName" "kFIRDefaultAppName" \
  'import FirebaseCore
import FirebaseCoreExtension
let _ = kFIRDefaultAppName'
expect_swift_unavailable "FIRLogBasic" "FIRLogBasic" \
  'import FirebaseCore
import FirebaseCoreExtension
let _ = FIRLogBasic'
expect_swift_unavailable "FIRGetLoggerLevel" "FIRGetLoggerLevel" \
  'import FirebaseCore
import FirebaseCoreExtension
let _ = FIRGetLoggerLevel()'

echo "All deprecation checks passed."
