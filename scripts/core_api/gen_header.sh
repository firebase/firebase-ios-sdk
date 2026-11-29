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

# Generates FirebaseCore-Swift.h directly with swiftc (without a SwiftPM build) for one platform.
# Usage: scripts/core_api/gen_header.sh <macosx|iphoneos|iphonesimulator|appletvos|watchos|xros> <out.h>
# Honors DEVELOPER_DIR.

set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "Usage: $0 <sdk> <output-header-path>" >&2
  exit 2
fi

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SDK="$1"
OUT="$2"

case "$SDK" in
  macosx) TRIPLE="arm64-apple-macosx11.0" ;;
  iphoneos) TRIPLE="arm64-apple-ios15.0" ;;
  iphonesimulator) TRIPLE="arm64-apple-ios15.0-simulator" ;;
  appletvos) TRIPLE="arm64-apple-tvos15.0" ;;
  watchos) TRIPLE="arm64_32-apple-watchos8.0" ;;
  xros) TRIPLE="arm64-apple-xros1.0" ;;
  *)
    echo "Unknown sdk: $SDK" >&2
    exit 2
    ;;
esac

CORE="$ROOT/FirebaseCore"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/firebasecore-gen-header.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

MC="${CLANG_MODULE_CACHE_PATH:-$TMP/mcache}"
SDK_PATH="$(xcrun --sdk "$SDK" --show-sdk-path)"

SWIFT_FILES=()
while IFS= read -r file; do
  SWIFT_FILES+=("$file")
done < <(find "$CORE/Swift/Sources" -name '*.swift' | sort)

xcrun --sdk "$SDK" swiftc \
  -emit-module \
  -emit-module-path "$TMP/FirebaseCore.swiftmodule" \
  -module-name FirebaseCore \
  -parse-as-library \
  -swift-version 6 \
  -Onone \
  -target "$TRIPLE" \
  -sdk "$SDK_PATH" \
  -module-cache-path "$MC" \
  -I "$CORE/Sources/Public" \
  -emit-objc-header-path "$OUT" \
  "${SWIFT_FILES[@]}"
