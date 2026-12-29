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

# shellcheck shell=bash

# Setup that scripts/build.sh and scripts/build_firestore.sh share: the
# xcodebuild flags for the platform, and the functions that run xcodebuild.
#
# Source this file from a build script that has set:
#   - product, platform, and method, from its arguments;
#   - scripts_dir, the directory of this file.
#
# Source it without arguments: it appends the build script's arguments after
# `method` to the xcodebuild flags.
#
# The CI of every product that builds with these scripts depends on this
# file. Code that only one build script needs belongs in that script.

echo "Building $product for $platform using $method"
if [[ -n "${SANITIZERS:-}" ]]; then
  echo "Using sanitizers: $SANITIZERS"
fi

system=$(uname -s)
case "$system" in
  Darwin)
    xcode_version=$(xcodebuild -version | grep Xcode)
    xcode_version="${xcode_version/Xcode /}"
    xcode_major="${xcode_version/.*/}"
    ;;
  *)
    xcode_major="0"
    ;;
esac

# Source function to check if CI secrets are available.
# shellcheck source=scripts/check_secrets.sh
source "${scripts_dir}/check_secrets.sh"

# Runs xcodebuild with the given flags, piping output to xcbeautify
# If xcodebuild fails with known error codes, retries once.
function RunXcodebuild() {
  # Print the command in a copy-pasteable format
  echo xcodebuild "$(printf "%q " "$@")"

  if [[ -n "${DRY_RUN:-}" ]]; then
    echo "DRY_RUN is set. Exiting before build."
    return 0
  fi

  local xcodebuild_args=("$@")
  local buildaction="${xcodebuild_args[$# - 1]}" # buildaction is the last arg
  local log_filename="xcodebuild-${buildaction}.log"
  # The retry below writes its own log. An incremental rebuild doesn't recompile
  # up-to-date files, so the first log keeps any compiler warnings, which
  # scripts/check_xcodebuild_warnings.py reads.
  local retry_log_filename="xcodebuild-${buildaction}-retry.log"
  rm -f "$retry_log_filename"
  local active_log="$log_filename"

  local xcbeautify_cmd
  if command -v xcbeautify &> /dev/null; then
    xcbeautify_cmd=(xcbeautify --renderer github-actions --disable-logging)
  else
    echo "xcbeautify not found, using raw xcodebuild output."
    xcbeautify_cmd=(cat)
  fi

  local has_retry_flag=false
  for arg in "$@"; do
    if [[ "$arg" == "-retry-tests-on-failure" ]]; then
      has_retry_flag=true
      break
    fi
  done

  local result=0
  NSUnbufferedIO=YES xcodebuild "$@" 2>&1 | tee "$log_filename" | \
    NSUnbufferedIO=YES "${xcbeautify_cmd[@]}" \
    && { [[ "$has_retry_flag" == "true" ]] || CheckUnexpectedFailures "$log_filename"; } \
    || result=$?

  if [[ $result == 65 && "$has_retry_flag" == "false" ]]; then
    ExportLogs "$@" || echo "Warning: ExportLogs failed" 1>&2

    echo "xcodebuild exited with 65, retrying" 1>&2
    sleep 5

    active_log="$retry_log_filename"
    result=0
    NSUnbufferedIO=YES xcodebuild "$@" 2>&1 | tee "$retry_log_filename" | \
      NSUnbufferedIO=YES "${xcbeautify_cmd[@]}" && CheckUnexpectedFailures "$retry_log_filename" \
      || result=$?
  fi

  if [[ $result != 0 ]]; then
    echo "xcodebuild exited with $result" 1>&2

    ExportLogs "$@" || echo "Warning: ExportLogs failed" 1>&2

    if [[ "${xcbeautify_cmd[0]}" != "cat" && -f "$active_log" ]]; then
      echo "--- Last 50 lines of ${active_log} ---" 1>&2
      tail -n 50 "$active_log" 1>&2 || true
      echo "--- End of ${active_log} ---" 1>&2
    fi

    return $result
  fi
}

# Exports any logs output captured in the xcresult
function ExportLogs() {
  python "${scripts_dir}/xcresult_logs.py" "$@"
}

function CheckUnexpectedFailures() {
  local log_file=$1

  if grep -Eq "[1-9]\d* failures \([1-9]\d* unexpected\)" "$log_file"; then
    echo "xcodebuild failed with unexpected failures." 1>&2
    return 65
  fi
}

"${scripts_dir}/setup_simulator.sh" "$platform"

if [[ "$xcode_major" -lt 16 && "$method" != "cmake" ]]; then
  echo "Unsupported Xcode major version being used: $xcode_major"
  exit 1
else
  ios_flags=(
    -destination 'platform=iOS Simulator,name=Firebase-iPhone-15-Pro'
  )
  watchos_flags=(
    -destination 'platform=watchOS Simulator,name=Firebase-Apple-Watch-Ultra-2'
  )
fi

ios_device_flags=(
  -destination 'generic/platform=iOS'
)

ipad_flags=(
  -destination 'platform=iOS Simulator,name=Firebase-iPad-Pro-11-inch'
)

macos_flags=(
  -destination 'platform=OS X,arch=x86_64'
)
tvos_flags=(
  -destination 'platform=tvOS Simulator,name=Firebase-Apple-TV-4K-Gen-2'
)
visionos_flags=(
  -destination 'platform=visionOS Simulator,name=Firebase-Apple-Vision-Pro'
)
catalyst_flags=(
  ARCHS=x86_64 VALID_ARCHS=x86_64 SUPPORTS_MACCATALYST=YES
  -destination platform="macOS,variant=Mac Catalyst,arch=x86_64" TARGETED_DEVICE_FAMILY=2
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO
)

# Compute standard flags for all platforms
case "$platform" in
  iOS)
    xcb_flags=("${ios_flags[@]}")
    gen_platform=ios
    ;;

  iOS-device)
    xcb_flags=("${ios_device_flags[@]}")
    gen_platform=ios
    ;;

  iPad)
    xcb_flags=("${ipad_flags[@]}")
    gen_platform=ios
    ;;

  macOS)
    xcb_flags=("${macos_flags[@]}")
    gen_platform=macos
    ;;

  tvOS)
    xcb_flags=("${tvos_flags[@]}")
    gen_platform=tvos
    ;;

  watchOS)
    xcb_flags=("${watchos_flags[@]}")
    ;;

  visionOS)
    xcb_flags=("${visionos_flags[@]}")
    ;;

  catalyst)
    xcb_flags=("${catalyst_flags[@]}")
    ;;

  all)
    xcb_flags=()
    ;;

  Linux)
    xcb_flags=()
    ;;

  *)
    echo "Unknown platform '$platform'" 1>&2
    exit 1
    ;;
esac

xcb_flags+=(
  ONLY_ACTIVE_ARCH=YES
  CODE_SIGNING_REQUIRED=NO
  CODE_SIGNING_ALLOWED=YES
  COMPILER_INDEX_STORE_ENABLE=NO
)

# If running in Gemini CLI, pass -quiet to xcodebuild.
# This reduces chance of exceeding the request token count.
if [[ -n "${GEMINI_CLI:-}" ]]; then
  echo "Running in Gemini CLI, adding -quiet to xcodebuild invocation."
  xcb_flags+=(-quiet)
fi

if [[ -n "${SANITIZERS:-}" ]]; then
  for sanitizer in $SANITIZERS; do
    case "$sanitizer" in
      asan)
        xcb_flags+=(
          -enableAddressSanitizer YES
        )
        ;;

      tsan)
        xcb_flags+=(
          -enableThreadSanitizer YES
        )
        ;;

      ubsan)
        xcb_flags+=(
          -enableUndefinedBehaviorSanitizer YES
        )
        ;;

      *)
        echo "Unknown sanitizer '$sanitizer'" 1>&2
        exit 1
        ;;
    esac
  done
fi

# Append any trailing arguments as extra xcodebuild flags (the extra_flags argument)
if [[ $# -gt 3 ]]; then
  xcb_flags+=("${@:4}")
fi
