#!/bin/bash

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

# Runs an SDK's CocoaPods test specs and its Swift Package Manager test schemes
# on one platform, then checks with scripts/compare_test_results.py that every
# test that ran with CocoaPods also ran with SPM. Use it before removing an
# SDK's CocoaPods CI jobs.
#
# Usage:
#   scripts/reconcile_test_counts.sh POD PLATFORM TEST_SPECS SPM_SCHEMES
#
# POD          Podspec name, for example `FirebaseInstallations`.
# PLATFORM     iOS, tvOS, or macOS.
# TEST_SPECS   Comma-separated CocoaPods test specs, for example `unit`.
# SPM_SCHEMES  Comma-separated schemes from scripts/spm_test_schemes, for
#              example `InstallationsUnit`.
#
# Known, accepted differences go in scripts/test_count_allowlists/POD.txt, or
# POD-PLATFORM.txt for one platform.
#
# Environment:
#   DESTINATION  Overrides the xcodebuild destination. By default, iOS and tvOS
#                use the simulators that scripts/setup_simulator.sh creates.
#   OUTPUT_DIR   Where result bundles and logs go. Defaults to a directory under
#                $TMPDIR. It must be outside the repository: files that appear
#                in the package directory while SPM tests run can make
#                xcodebuild crash.
#   GITHUB_STEP_SUMMARY  If set, a Markdown report is appended to it.

set -euo pipefail

if [[ $# -ne 4 ]]; then
  echo "Usage: $0 POD PLATFORM TEST_SPECS SPM_SCHEMES" 1>&2
  exit 2
fi

pod="$1"
platform="$2"
IFS=',' read -r -a test_specs <<< "$3"
IFS=',' read -r -a spm_schemes <<< "$4"

scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

case "$platform" in
  iOS)
    gen_platform=ios
    default_destination='platform=iOS Simulator,name=Firebase-iPhone-15-Pro'
    ;;
  tvOS)
    gen_platform=tvos
    default_destination='platform=tvOS Simulator,name=Firebase-Apple-TV-4K-Gen-2'
    ;;
  macOS)
    gen_platform=macos
    default_destination='platform=macOS'
    ;;
  *)
    echo "Unsupported platform '$platform'. CocoaPods test specs run on iOS, tvOS, and macOS." 1>&2
    exit 2
    ;;
esac

if [[ -z "${DESTINATION:-}" && "$platform" != "macOS" ]]; then
  "${scripts_dir}/setup_simulator.sh" "$platform"
fi
destination="${DESTINATION:-$default_destination}"

# Match the deployment targets that scripts/build.sh uses for SPM.
xcode_major=$(xcodebuild -version | sed -nE 's/^Xcode ([0-9]+).*/\1/p')
if [[ -z "$xcode_major" ]]; then
  echo "Couldn't determine the Xcode version from 'xcodebuild -version'." 1>&2
  exit 1
fi
if [[ "$xcode_major" -ge 27 ]]; then
  macosx_deployment_target="12.0"
else
  macosx_deployment_target="11.0"
fi

common_flags=(
  -destination "$destination"
  IPHONEOS_DEPLOYMENT_TARGET=15.0
  TVOS_DEPLOYMENT_TARGET=15.0
  MACOSX_DEPLOYMENT_TARGET="$macosx_deployment_target"
  CODE_SIGN_IDENTITY=-
  CODE_SIGNING_REQUIRED=NO
  -collect-test-diagnostics never
)

output_dir="${OUTPUT_DIR:-${TMPDIR:-/tmp}/reconcile-test-counts}"
mkdir -p "$output_dir"
echo "Writing result bundles and logs to $output_dir"
timestamp=$(date +%s)
cocoapods_results=()
spm_results=()

# Runs xcodebuild test into a result bundle. Test failures don't stop the
# script: the comparison still needs the results of the tests that did run.
function RunTests() {
  local name="$1"
  shift
  local result_bundle="${output_dir}/${name}-${platform}-${timestamp}.xcresult"
  local log_file="${output_dir}/${name}-${platform}-${timestamp}.log"
  echo "Running $name tests for $platform"
  local status=0
  xcodebuild test "$@" "${common_flags[@]}" -resultBundlePath "$result_bundle" \
    > "$log_file" 2>&1 || status=$?
  if [[ ! -f "${result_bundle}/Info.plist" ]]; then
    tail -n 50 "$log_file"
    echo "xcodebuild exited with $status and wrote no complete result bundle for $name." 1>&2
    exit 1
  fi
  if [[ $status -ne 0 ]]; then
    echo "warning: xcodebuild exited with $status for $name; comparing the tests that ran."
  fi
  RESULT_BUNDLE="$result_bundle"
}

# CocoaPods: generate a workspace with the test specs, then run each one.
bundle exec pod gen --local-sources=./ \
  --sources=https://github.com/firebase/SpecsDev.git,https://github.com/firebase/SpecsStaging.git,https://cdn.cocoapods.org/ \
  "${pod}.podspec" --platforms="$gen_platform" --clean
for spec in "${test_specs[@]}"; do
  RunTests "cocoapods-${pod}-${spec}" \
    -workspace "gen/${pod}/${pod}.xcworkspace" -scheme "${pod}-Unit-${spec}"
  cocoapods_results+=("$RESULT_BUNDLE")
done

# SPM: make the checked-in test schemes available, then run each one.
# Remove the schemes this script added when it exits, so a local run leaves
# .swiftpm as it was. CI runs scripts/setup_spm_tests.sh first, so it adds none.
mkdir -p .swiftpm/xcode/xcshareddata/xcschemes
copied_schemes=()
for scheme_path in "${scripts_dir}"/spm_test_schemes/*; do
  dest_path=".swiftpm/xcode/xcshareddata/xcschemes/$(basename "$scheme_path")"
  if [[ ! -f "$dest_path" ]]; then
    copied_schemes+=("$dest_path")
  fi
  cp "$scheme_path" "$dest_path"
done
if [[ ${#copied_schemes[@]} -gt 0 ]]; then
  trap 'rm -f "${copied_schemes[@]}"' EXIT
fi
for scheme in "${spm_schemes[@]}"; do
  RunTests "spm-${scheme}" -scheme "$scheme"
  spm_results+=("$RESULT_BUNDLE")
done

compare_args=(--cocoapods "${cocoapods_results[@]}" --spm "${spm_results[@]}")
for allowlist in "${scripts_dir}/test_count_allowlists/${pod}.txt" \
                 "${scripts_dir}/test_count_allowlists/${pod}-${platform}.txt"; do
  if [[ -f "$allowlist" ]]; then
    compare_args+=(--allowlist "$allowlist")
  fi
done
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  compare_args+=(--markdown "$GITHUB_STEP_SUMMARY")
fi
python3 "${scripts_dir}/compare_test_results.py" "${compare_args[@]}"
