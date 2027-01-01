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

# USAGE: build_firestore.sh product [platform] [method]
#
# Builds or tests Firestore for the given platform using the given method.
#
# Firestore's builds are here instead of in scripts/build.sh so that a change
# to another product's build doesn't run Firestore's CMake and CocoaPods CI
# jobs. Code that other products also use is in scripts/build_common.sh.
# scripts/install_prereqs_firestore.sh installs what these builds need.

set -euo pipefail

if [[ $# -lt 1 ]]; then
  cat 1>&2 <<EOF
USAGE: $0 product [platform] [method] [extra_flags...]
product can be one of:
  Firestore
  FirestoreEnterprise
platform can be one of:
  iOS (default)
  macOS
  tvOS
  Linux (with cmake)
method can be one of:
  xcodebuild (default)
  xcodetest
  cmake
Optionally, reads the environment variable SANITIZERS. If set, it is expected to
be a string containing a space-separated list with some of the following
elements:
  asan
  tsan
  ubsan

Optionally, any trailing arguments after 'method' are also appended as extra xcodebuild flags.
EOF
  exit 1
fi

product="$1"

platform="iOS"
if [[ $# -gt 1 ]]; then
  platform="$2"
fi

method="xcodebuild"
if [[ $# -gt 2 ]]; then
  method="$3"
fi

scripts_dir=$(dirname "${BASH_SOURCE[0]}")
firestore_emulator="${scripts_dir}/run_firestore_emulator.sh"

# Sets the xcodebuild flags for the platform (`xcb_flags`) and defines
# RunXcodebuild.
# shellcheck source=scripts/build_common.sh
source "${scripts_dir}/build_common.sh"

# TODO(varconst): Add --warn-unused-vars and --warn-uninitialized.
# Right now, it makes the log overflow on Travis because many of our
# dependencies don't build cleanly this way.
cmake_options=(
  -Wdeprecated
  -DCMAKE_BUILD_TYPE=Debug
)

if [[ "$method" == "cmake" && "$system" == "Darwin" && -z "${OPENSSL_ROOT_DIR:-}" ]]; then
  # Pin macOS CMake builds to Homebrew's openssl@3 because the gRPC version
  # pinned in cmake/external/grpc.cmake (1.69.0) fails to compile against
  # OpenSSL 4.x, which Homebrew now uses as the default unversioned openssl.
  # TODO: Unpin openssl@3 once the gRPC dependency in cmake/external/grpc.cmake
  # is upgraded to a version that supports OpenSSL 4.x.
  if openssl_prefix="$(brew --prefix openssl@3 2>/dev/null)" && [[ -d "$openssl_prefix" ]]; then
    echo "Using OpenSSL from ${openssl_prefix} for CMake build"
    cmake_options+=(
      "-DOPENSSL_ROOT_DIR=${openssl_prefix}"
    )
  fi
fi

# scripts/build_common.sh has already rejected unknown sanitizers.
if [[ -n "${SANITIZERS:-}" ]]; then
  for sanitizer in $SANITIZERS; do
    case "$sanitizer" in
      asan)
        cmake_options+=(
          -DWITH_ASAN=ON
        )
        ;;

      tsan)
        cmake_options+=(
          -DWITH_TSAN=ON
        )
        ;;

      ubsan)
        cmake_options+=(
          -DWITH_UBSAN=ON
        )
        ;;
    esac
  done
fi

if [[ "$method" == "cmake" && "$system" == "Linux" && -n "${SANITIZERS:-}" ]]; then
  # Linking multiple Debug + sanitizer test binaries concurrently can exhaust
  # memory on ubuntu-24.04 CI runners (exit code 143 / SIGTERM). Cap parallel
  # Ninja link jobs while keeping compilation fully parallel.
  cmake_options+=(
    -DCMAKE_JOB_POOLS:STRING=link=2
    -DCMAKE_JOB_POOL_LINK:STRING=link
  )
fi

case "$product-$platform-$method" in
  Firestore-*-xcodebuild | FirestoreEnterprise-*-xcodebuild)
      if [[ "$product" == "FirestoreEnterprise" ]]; then
        scheme="Firestore_IntegrationTests_Enterprise_$platform"
      else
        scheme="Firestore_IntegrationTests_$platform"
      fi

      if compgen -G "Firestore/Example/DerivedData/Build/Products/${scheme}_*.xctestrun" > /dev/null; then
        echo "Prebuilt xctestrun for $scheme already exists in DerivedData; skipping rebuild."
      else
        # Memory intensive, so we limit jobs.
        # Build both Standard and Enterprise xctestrun files against the same DerivedData
        # so the binary is compiled only once per platform.
        RunXcodebuild \
            -workspace 'Firestore/Example/Firestore.xcworkspace' \
            -scheme "Firestore_IntegrationTests_$platform" \
            -derivedDataPath 'Firestore/Example/DerivedData' \
            "${xcb_flags[@]}" \
            -jobs 8 \
            build-for-testing

        RunXcodebuild \
            -workspace 'Firestore/Example/Firestore.xcworkspace' \
            -scheme "Firestore_IntegrationTests_Enterprise_$platform" \
            -derivedDataPath 'Firestore/Example/DerivedData' \
            "${xcb_flags[@]}" \
            -jobs 8 \
            build-for-testing
      fi
      ;;

  Firestore-*-xcodetest | FirestoreEnterprise-*-xcodetest)
      if [[ "$product" == "FirestoreEnterprise" ]]; then
        scheme="Firestore_IntegrationTests_Enterprise_$platform"
      else
        scheme="Firestore_IntegrationTests_$platform"
      fi

      if [[ "${USE_FIRESTORE_EMULATOR:-true}" == "true" ]]; then
        "${firestore_emulator}" start
        trap '"${firestore_emulator}" stop' ERR EXIT
      fi

      xctestrun_files=("Firestore/Example/DerivedData/Build/Products/${scheme}_"*.xctestrun)
      if [[ -f "${xctestrun_files[0]}" ]]; then
        # Update GoogleService-Info.plist inside the prebuilt app bundle (for prod/nightly secrets)
        for app_bundle in Firestore/Example/DerivedData/Build/Products/*/Firestore_Example_*.app; do
          if [[ -d "$app_bundle/Contents/Resources" ]]; then
            cp Firestore/Example/App/GoogleService-Info.plist "$app_bundle/Contents/Resources/GoogleService-Info.plist"
          elif [[ -d "$app_bundle" ]]; then
            cp Firestore/Example/App/GoogleService-Info.plist "$app_bundle/GoogleService-Info.plist"
          fi
          codesign --force --sign - "$app_bundle" 2>/dev/null || true
        done

        result_bundle="${PWD}/Firestore/Example/DerivedData/Logs/Test/Test-${scheme}.xcresult"
        rm -rf "$result_bundle"
        mkdir -p "$(dirname "$result_bundle")"

        RunXcodebuild \
            -xctestrun "${xctestrun_files[0]}" \
            -resultBundlePath "$result_bundle" \
            -enableCodeCoverage YES \
            -retry-tests-on-failure \
            -test-iterations 3 \
            "${xcb_flags[@]}" \
            test-without-building
      else
        RunXcodebuild \
            -workspace 'Firestore/Example/Firestore.xcworkspace' \
            -scheme "$scheme" \
            -enableCodeCoverage YES \
            -retry-tests-on-failure \
            -test-iterations 3 \
            "${xcb_flags[@]}" \
            test-without-building
      fi
      ;;

  Firestore-macOS-cmake | Firestore-Linux-cmake)
    (
      mkdir -p build
      cd build

      echo "Preparing cmake build ..."
      cmake -G Ninja "${cmake_options[@]}" ..

      echo "Building cmake build ..."
      ninja -k 10 all
    )

    # Start the emulator after building so its JVM does not consume memory
    # during parallel C++ compilation and linking.
    "${firestore_emulator}" start
    trap '"${firestore_emulator}" stop' ERR EXIT

    (
      cd build
      ctest --verbose
    )
    ;;

  *)

    echo "Don't know how to build this product-platform-method combination" 1>&2
    echo "  product=$product" 1>&2
    echo "  platform=$platform" 1>&2
    echo "  method=$method" 1>&2
    exit 1
    ;;

esac
