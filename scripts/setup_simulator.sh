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

# Dynamically creates (and optionally boots) Apple simulator devices using
# installed runtimes.

set -euo pipefail

BOOT_SIM=false

# Returns the simulator runtime ID for a given platform search string,
# preferring the latest installed runtime matching the active Xcode's SDK
# major version (so it aligns with xcodebuild's implicit OS:latest resolution).
# Arguments:
#   $1 - Platform search string for simctl (e.g. "iOS", "watchOS")
get_runtime() {
  local platform_search="$1"

  local sdk_name=""
  case "$platform_search" in
    iOS) sdk_name="iphonesimulator" ;;
    watchOS) sdk_name="watchsimulator" ;;
    tvOS) sdk_name="appletvsimulator" ;;
    *visionOS*|*xrOS*) sdk_name="xrsimulator" ;;
  esac

  local sdk_version=""
  if [[ -n "$sdk_name" ]]; then
    sdk_version=$(xcrun --sdk "$sdk_name" --show-sdk-version 2>/dev/null || true)
  fi

  local available_runtimes
  available_runtimes=$(
    xcrun simctl list runtimes |
      grep -i -E "$platform_search" |
      grep -v 'unavailable' |
      grep -o -E 'com\.apple\.CoreSimulator\.SimRuntime\.[a-zA-Z0-9.-]+' || true
  )

  local runtime=""
  if [[ -n "$sdk_version" && -n "$available_runtimes" ]]; then
    local sdk_major="${sdk_version%%.*}"
    runtime=$(
      echo "$available_runtimes" |
        grep -E -- "-${sdk_major}-" |
        tail -1 || true
    )
  fi

  # Fallback to the latest available runtime if a matching SDK runtime is not found.
  if [[ -z "$runtime" && -n "$available_runtimes" ]]; then
    runtime=$(echo "$available_runtimes" | tail -1 || true)
  fi

  echo "$runtime"
}

# Best-effort pre-boot of a simulator by UDID, waiting for first-boot
# initialization to complete before returning so it does not contend with
# subsequent build steps.
# Arguments:
#   $1 - Simulator device name (for logging)
#   $2 - Simulator device UDID
boot_sim() {
  local sim_name="$1"
  local udid="$2"
  local boot_timeout_seconds="${SIMULATOR_BOOT_TIMEOUT_SECONDS:-360}"

  if [[ -z "$udid" ]]; then
    echo "Warning: Could not determine UDID for '$sim_name'; skipping pre-boot." >&2
    return 0
  fi

  echo "Booting simulator '$sim_name' ($udid) and waiting for boot to complete..."
  local boot_status=0
  python3 -c '
import subprocess, sys
try:
  sys.exit(subprocess.run(sys.argv[2:], timeout=int(sys.argv[1])).returncode)
except subprocess.TimeoutExpired:
  sys.exit(124)
' "$boot_timeout_seconds" xcrun simctl bootstatus "$udid" -b || boot_status=$?

  if [[ "$boot_status" -eq 124 ]]; then
    echo "Warning: Timed out after ${boot_timeout_seconds}s waiting for" \
      "simulator '$sim_name' ($udid) to finish booting; continuing." >&2
  elif [[ "$boot_status" -ne 0 ]]; then
    echo "Warning: Failed to pre-boot simulator '$sim_name' ($udid)" \
      "(exit code ${boot_status}); continuing without pre-boot." >&2
  fi
}

# Creates a simulator with the target runtime for a given platform, trying each
# candidate device type in order until creation succeeds.
# Arguments:
#   $1 - Platform search string for simctl (e.g. "iOS", "watchOS")
#   $2 - Desired simulator device name (e.g. "Firebase-iPhone-15-Pro")
#   $3... - One or more candidate simulator device type IDs to try in order
#           (e.g. "com.apple.CoreSimulator.SimDeviceType.iPhone-15-Pro")
create_sim() {
  local platform_search="$1"
  local sim_name="$2"
  shift 2
  local device_types=("$@")

  local runtime
  runtime=$(get_runtime "$platform_search")

  if [[ -z "$runtime" ]]; then
    echo "Error: Could not find runtime for platform '$platform_search'." >&2
    exit 1
  fi

  local uuid_regex='[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
  local existing_line
  existing_line=$(xcrun simctl list devices available | grep -F "${sim_name} (" | head -1 || true)
  if [[ -n "$existing_line" ]]; then
    echo "Simulator '$sim_name' already exists and is available."
    if [[ "$BOOT_SIM" == "true" ]]; then
      local existing_udid
      existing_udid=$(echo "$existing_line" | grep -oE "$uuid_regex" | head -1 || true)
      boot_sim "$sim_name" "$existing_udid"
    fi
    return 0
  fi

  # Clean up any existing (but unavailable) simulators with the same name to avoid duplicates.
  if [[ -n "${sim_name:-}" ]]; then
    xcrun simctl list devices | grep -F "${sim_name} (" | grep -oE "$uuid_regex" | while read -r uuid; do
      echo "Removing existing/unavailable simulator $uuid..."
      xcrun simctl delete "$uuid" || true
    done || true
  fi

  local device_type
  local udid=""
  for device_type in "${device_types[@]}"; do
    echo "Creating simulator '$sim_name' ($device_type) with runtime '$runtime'..."
    if udid=$(xcrun simctl create "$sim_name" "$device_type" "$runtime"); then
      udid=$(echo "$udid" | tr -d '[:space:]')
      if [[ "$BOOT_SIM" == "true" ]]; then
        boot_sim "$sim_name" "$udid"
      fi
      return 0
    fi
    echo "Warning: Failed to create '$sim_name' with device type" \
      "'$device_type' and runtime '$runtime'; trying next fallback if" \
      "available..." >&2
  done

  echo "Error: Could not create simulator '$sim_name' with runtime '$runtime'" \
    "using any candidate device type: ${device_types[*]}" >&2
  exit 1
}

# Returns Vision Pro device type for the target visionOS runtime.
# Arguments:
#   $1 - Device type prefix string
get_vision_device() {
  local device_prefix="$1"
  local vision_runtime
  vision_runtime=$(get_runtime "visionOS|xrOS")
  if [[ "$vision_runtime" =~ (xrOS|visionOS)-[12]- ]]; then
    echo "${device_prefix}.Apple-Vision-Pro"
  else
    echo "${device_prefix}.Apple-Vision-Pro-4K"
  fi
}

main() {
  local platform=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --boot)
        BOOT_SIM=true
        ;;
      -*)
        echo "Error: Unknown option '$1'." >&2
        exit 1
        ;;
      *)
        if [[ -n "$platform" ]]; then
          echo "Error: Unexpected argument '$1'." >&2
          exit 1
        fi
        platform="$1"
        ;;
    esac
    shift
  done
  platform="${platform:-iOS}"

  local platform_clean
  platform_clean=$(
    echo "$platform" | awk '{print $1}' | tr '[:upper:]' '[:lower:]'
  )

  local device_prefix="com.apple.CoreSimulator.SimDeviceType"
  local ios_devices=(
    "${device_prefix}.iPhone-15-Pro"
    "${device_prefix}.iPhone-Duo"
  )
  local ipad_device="${device_prefix}.iPad-Pro--11-inch---2nd-generation-"
  local watch_device="${device_prefix}.Apple-Watch-Ultra-2-49mm"
  local tv_device="${device_prefix}.Apple-TV-4K-2nd-generation-1080p"
  local vision_device

  case "$platform_clean" in
    ios)
      create_sim "iOS" "Firebase-iPhone-15-Pro" "${ios_devices[@]}"
      ;;
    ipad)
      create_sim "iOS" "Firebase-iPad-Pro-11-inch" "$ipad_device"
      ;;
    watchos)
      create_sim "watchOS" "Firebase-Apple-Watch-Ultra-2" "$watch_device"
      ;;
    tvos)
      create_sim "tvOS" "Firebase-Apple-TV-4K-Gen-2" "$tv_device"
      ;;
    visionos|xros)
      vision_device=$(get_vision_device "$device_prefix")
      create_sim "visionOS|xrOS" "Firebase-Apple-Vision-Pro" "$vision_device"
      ;;
    all)
      if [[ "$BOOT_SIM" == "true" ]]; then
        echo "Error: --boot is not supported with platform 'all'." >&2
        exit 1
      fi
      vision_device=$(get_vision_device "$device_prefix")
      create_sim "iOS" "Firebase-iPhone-15-Pro" "${ios_devices[@]}"
      create_sim "iOS" "Firebase-iPad-Pro-11-inch" "$ipad_device"
      create_sim "watchOS" "Firebase-Apple-Watch-Ultra-2" "$watch_device"
      create_sim "tvOS" "Firebase-Apple-TV-4K-Gen-2" "$tv_device"
      create_sim "visionOS|xrOS" "Firebase-Apple-Vision-Pro" "$vision_device"
      ;;
    macos|catalyst|linux|ios-device)
      # No simulator creation needed
      ;;
    *)
      create_sim "iOS" "Firebase-iPhone-15-Pro" "${ios_devices[@]}"
      ;;
  esac
}

main "$@"
