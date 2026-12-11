#!/usr/bin/env bash

# Copyright 2018 Google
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

# USAGE: build.sh product [platform] [method]
#
# Builds the given product for the given platform using the given build method

function pod_gen() {
  # Call pod gen with a podspec and additional optional arguments.
  bundle exec pod gen --local-sources=./ --sources=https://github.com/firebase/SpecsDev.git,https://github.com/firebase/SpecsStaging.git,https://cdn.cocoapods.org/ "$@"
}

set -euo pipefail

if [[ $# -lt 1 ]]; then
  cat 1>&2 <<EOF
USAGE: $0 product [platform] [method] [extra_flags...]
product can be one of:
  Firebase
  Firestore
  FirestoreEnterprise
  CombineSwift
  InAppMessaging
  Messaging
  MessagingSample
  SwiftUISample
  RemoteConfig
  RemoteConfigSample
  Sessions
  Storage
  SymbolCollision
  GoogleDataTransport
  Performance
  FirebaseAIIntegration
  HostedTests-<scheme> (see IntegrationTesting/HostedTests/README.md)
  ClientApp
platform can be one of:
  iOS (default)
  iOS-device
  macOS
  tvOS
  watchOS
  catalyst
  visionOS
method can be one of:
  xcodebuild (default)
  cmake
  unit
  integration
  spm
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

echo "Building $product for $platform using $method"
if [[ -n "${SANITIZERS:-}" ]]; then
  echo "Using sanitizers: $SANITIZERS"
fi

scripts_dir=$(dirname "${BASH_SOURCE[0]}")
firestore_emulator="${scripts_dir}/run_firestore_emulator.sh"
database_emulator="${scripts_dir}/run_database_emulator.sh"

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
# shellcheck disable=SC1091
source scripts/check_secrets.sh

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
    "${xcbeautify_cmd[@]}" \
    && { [[ "$has_retry_flag" == "true" ]] || CheckUnexpectedFailures "$log_filename"; } \
    && CheckSanitizerReports "$log_filename" \
    || result=$?

  # Don't retry sanitizer runs: a report that doesn't reproduce on the retry
  # is still a bug.
  if [[ $result == 65 && "$has_retry_flag" == "false" && -z "${SANITIZERS:-}" ]]; then
    ExportLogs "$@" || echo "Warning: ExportLogs failed" 1>&2

    echo "xcodebuild exited with 65, retrying" 1>&2
    sleep 5

    active_log="$retry_log_filename"
    result=0
    NSUnbufferedIO=YES xcodebuild "$@" 2>&1 | tee "$retry_log_filename" | \
      "${xcbeautify_cmd[@]}" && CheckUnexpectedFailures "$retry_log_filename" \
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

# Fails if a sanitizer reported a problem. A report usually ends the test
# process, which fails the run anyway, but not every report does.
function CheckSanitizerReports() {
  local log_file=${1:-}
  if [[ -z "$log_file" || ! -f "$log_file" ]]; then
    return 0
  fi

  if [[ -n "${SANITIZERS:-}" ]] && grep -Eq \
      "(WARNING|ERROR|SUMMARY): (AddressSanitizer|ThreadSanitizer|UndefinedBehaviorSanitizer)" \
      "$log_file"; then
    echo "A sanitizer reported a problem:" 1>&2
    grep -E "SUMMARY: (AddressSanitizer|ThreadSanitizer|UndefinedBehaviorSanitizer)" \
      "$log_file" 1>&2 || true
    return 65
  fi
  return 0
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

if [[ "$xcode_major" -ge 27 ]]; then
  spm_macosx_deployment_target="12.0"
  spm_watchos_deployment_target="9.0"
else
  spm_macosx_deployment_target="11.0"
  spm_watchos_deployment_target="8.0"
fi

# Extra flags for `test` and `test-without-building` runs.
#
# By default, xcodebuild collects verbose simulator diagnostics (`simctl
# diagnose`) after a test run that records a failure or a runtime issue, such
# as a SwiftUI runtime warning. On Xcode 27, that collection can stall until
# its 10 minute timeout even when every test passes, which pushes CI attempts
# past their timeout. The result bundle still has the test logs and failures
# without these diagnostics, so don't collect them.
test_flags=(
  -collect-test-diagnostics never
)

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

if [[ -n "${SANITIZERS:-}" ]]; then
  for sanitizer in $SANITIZERS; do
    case "$sanitizer" in
      asan)
        xcb_flags+=(
          -enableAddressSanitizer YES
        )
        cmake_options+=(
          -DWITH_ASAN=ON
        )
        ;;

      tsan)
        xcb_flags+=(
          -enableThreadSanitizer YES
        )
        cmake_options+=(
          -DWITH_TSAN=ON
        )
        ;;

      ubsan)
        xcb_flags+=(
          -enableUndefinedBehaviorSanitizer YES
        )
        cmake_options+=(
          -DWITH_UBSAN=ON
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

# TODO(b/519178233): Find some way to modernize this or refactor the design for extensibility
case "$product-$platform-$method" in
  FirebasePod-iOS-*)
    RunXcodebuild \
        -workspace 'CoreOnly/Tests/FirebasePodTest/FirebasePodTest.xcworkspace' \
        -scheme "FirebasePodTest" \
        "${xcb_flags[@]}" \
        build
    ;;

  Auth-*-*)
    if check_secrets; then
      RunXcodebuild \
        -project 'FirebaseAuth/Tests/SampleSwift/AuthenticationExample.xcodeproj' \
        -scheme "$method" \
        "${xcb_flags[@]}" \
        test
    fi
    ;;

  CombineSwift-*-xcodebuild)
    pod_gen FirebaseCombineSwift.podspec --platforms=ios
    RunXcodebuild \
      -workspace 'gen/FirebaseCombineSwift/FirebaseCombineSwift.xcworkspace' \
      -scheme "FirebaseCombineSwift-Unit-unit" \
      "${xcb_flags[@]}" \
      build
    ;;

  # TODO(#14760): s/build/test after addressing UI test flakes on CI.
  InAppMessaging-*-xcodebuild)
    RunXcodebuild \
        -workspace 'FirebaseInAppMessaging/Tests/Integration/DefaultUITestApp/InAppMessagingDisplay-Sample.xcworkspace' \
        -scheme 'FiamDisplaySwiftExample' \
        "${xcb_flags[@]}" \
        build
    ;;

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

  # Runs the Objective-C and C++ unit tests (Firestore_Tests_<platform>), which
  # don't need the Firestore emulator or a backend. The sanitizers-xcode job in
  # sdk.firestore.yml runs this with SANITIZERS=asan or tsan, to cover the
  # Objective-C layer and the Apple-specific C++ code with sanitizers.
  Firestore-*-unit)
      RunXcodebuild \
          -workspace 'Firestore/Example/Firestore.xcworkspace' \
          -scheme "Firestore_Tests_$platform" \
          "${xcb_flags[@]}" \
          test
      ;;

  Firestore-macOS-cmake | Firestore-Linux-cmake)
    "${firestore_emulator}" start
    trap '"${firestore_emulator}" stop' ERR EXIT

    (
      test -d build || mkdir build
      cd build

      echo "Preparing cmake build ..."
      cmake -G Ninja "${cmake_options[@]}" ..

      echo "Building cmake build ..."
      ninja -k 10 all
      ctest --verbose
    )
    ;;

  SymbolCollision-*-*)
    RunXcodebuild \
        -workspace 'SymbolCollisionTest/SymbolCollisionTest.xcworkspace' \
        -scheme "SymbolCollisionTest" \
        "${xcb_flags[@]}" \
        build
    ;;

  # TODO(#12205) Restore this test to "test" instead of "build"
  Messaging-*-xcodebuild)
    pod_gen FirebaseMessaging.podspec --platforms=ios

    # Add GoogleService-Info.plist to generated Test Wrapper App.
    ruby ./scripts/update_xcode_target.rb gen/FirebaseMessaging/Pods/Pods.xcodeproj \
      AppHost-FirebaseMessaging-Unit-Tests \
      ../../../FirebaseMessaging/Tests/IntegrationTests/Resources/GoogleService-Info.plist

    if check_secrets; then
      # Integration tests are only run on iOS to minimize flake failures.
      RunXcodebuild \
        -workspace 'gen/FirebaseMessaging/FirebaseMessaging.xcworkspace' \
        -scheme "FirebaseMessaging-Unit-integration" \
        "${ios_flags[@]}" \
        "${xcb_flags[@]}" \
        build
    fi
    ;;

  MessagingSample-*-*)
    if check_secrets; then
      RunXcodebuild \
        -workspace 'FirebaseMessaging/Apps/Sample/Sample.xcworkspace' \
        -scheme "Sample" \
        "${xcb_flags[@]}" \
        build
    fi
    ;;

  SwiftUISample-*-*)
    if check_secrets; then
      RunXcodebuild \
        -workspace 'FirebaseMessaging/Apps/SwiftUISample/SwiftUISample.xcworkspace' \
        -scheme "SwiftUISample" \
        "${xcb_flags[@]}" \
        build
    fi
    ;;

  # TODO: This is actually building for iOS instead of watchOS. Update to use
  # watchOS xcb_flags along with the watchOS sdk option. Also nanopb and promises
  # podspecs need minimum version updates.

  MessagingSampleStandaloneWatchApp-*-*)
    if check_secrets; then
      RunXcodebuild \
        -workspace 'FirebaseMessaging/Apps/SampleStandaloneWatchApp/SampleStandaloneWatchApp.xcworkspace' \
        -scheme "SampleStandaloneWatchApp Watch App" \
        "${xcb_flags[@]}" \
        build
    fi
    ;;

  WatchOSSample-*-*)
    RunXcodebuild \
      -workspace 'Example/watchOSSample/SampleWatchApp.xcworkspace' \
      -scheme "SampleWatchAppWatchKitApp" \
      "${xcb_flags[@]}" \
      build
    ;;

  Database-*-integration)
    "${database_emulator}" start
    trap '"${database_emulator}" stop' ERR EXIT
    pod_gen FirebaseDatabase.podspec --platforms="${gen_platform}"

    RunXcodebuild \
      -workspace 'gen/FirebaseDatabase/FirebaseDatabase.xcworkspace' \
      -scheme "FirebaseDatabase-Unit-integration" \
      "${xcb_flags[@]}" \
      build \
      test
    ;;

  RemoteConfig-*-fakeconsole)
    pod_gen FirebaseRemoteConfig.podspec --platforms="${gen_platform}"

    RunXcodebuild \
      -workspace 'gen/FirebaseRemoteConfig/FirebaseRemoteConfig.xcworkspace' \
      -scheme "FirebaseRemoteConfig-Unit-fake-console-tests" \
      "${xcb_flags[@]}" \
      build \
      test
    ;;

  RemoteConfig-*-integration)
    pod_gen FirebaseRemoteConfig.podspec --platforms="${gen_platform}"

    # Add GoogleService-Info.plist to generated Test Wrapper App.
    ruby ./scripts/update_xcode_target.rb gen/FirebaseRemoteConfig/Pods/Pods.xcodeproj \
      AppHost-FirebaseRemoteConfig-Unit-Tests \
      ../../../FirebaseRemoteConfig/Tests/Swift/SwiftAPI/GoogleService-Info.plist

    # Add AccessToken to generated Test Wrapper App.
    ruby ./scripts/update_xcode_target.rb gen/FirebaseRemoteConfig/Pods/Pods.xcodeproj \
      AppHost-FirebaseRemoteConfig-Unit-Tests \
      ../../../FirebaseRemoteConfig/Tests/Swift/AccessToken.json

    # Integration tests are only run on iOS to minimize flake failures.
    RunXcodebuild \
      -workspace 'gen/FirebaseRemoteConfig/FirebaseRemoteConfig.xcworkspace' \
      -scheme "FirebaseRemoteConfig-Unit-swift-api-tests" \
      "${xcb_flags[@]}" \
      build \
      test
    ;;

  RemoteConfigSample-*-*)
    RunXcodebuild \
      -workspace 'FirebaseRemoteConfig/Tests/Sample/RemoteConfigSampleApp.xcworkspace' \
      -scheme "RemoteConfigSampleApp" \
      "${xcb_flags[@]}" \
      build
    ;;

  FirebaseAIIntegration-*-build)
    RunXcodebuild \
      -project 'FirebaseAI/Tests/TestApp/FirebaseAITestApp.xcodeproj' \
      -scheme "FirebaseAITestApp-SPM" \
      "${xcb_flags[@]}" \
      build
    ;;

  FirebaseAIIntegration-*-build-for-testing)
    RunXcodebuild \
      -project 'FirebaseAI/Tests/TestApp/FirebaseAITestApp.xcodeproj' \
      -scheme "FirebaseAITestApp-SPM" \
      "${xcb_flags[@]}" \
      build-for-testing
    ;;

  FirebaseAIIntegration-*-*)
    # Filter out test-only flags for the build-for-testing phase
    # It's a bit hacky, but xcode doesn't generate a proper dependency graph
    # when it's only targeting a single test file or filtering out files.
    build_flags=()
    skip_next=false
    for arg in "${xcb_flags[@]}"; do
      if [[ "$skip_next" == "true" ]]; then
        skip_next=false
        continue
      fi
      if [[ "$arg" == "-only-testing" || "$arg" == "-skip-testing" ]]; then
        skip_next=true
        continue
      fi
      build_flags+=("$arg")
    done

    # Build
    RunXcodebuild \
      -project 'FirebaseAI/Tests/TestApp/FirebaseAITestApp.xcodeproj' \
      -scheme "FirebaseAITestApp-SPM" \
      "${build_flags[@]}" \
      build-for-testing

    # Run tests
    RunXcodebuild \
      -project 'FirebaseAI/Tests/TestApp/FirebaseAITestApp.xcodeproj' \
      -scheme "FirebaseAITestApp-SPM" \
      "${xcb_flags[@]}" \
      "${test_flags[@]}" \
      -parallel-testing-enabled NO \
      -retry-tests-on-failure \
      -test-iterations 3 \
      test-without-building
    ;;

  # Test suites that need a host app, in IntegrationTesting/HostedTests. The product is
  # "HostedTests-<scheme>", for example `scripts/build.sh HostedTests-HostSmokeTests tvOS`.
  HostedTests-*-build | HostedTests-*-build-for-testing)
    RunXcodebuild \
      -project 'IntegrationTesting/HostedTests/HostedTests.xcodeproj' \
      -scheme "${product#HostedTests-}" \
      "${xcb_flags[@]}" \
      "$method"
    ;;

  HostedTests-*-test-without-building)
    RunXcodebuild \
      -project 'IntegrationTesting/HostedTests/HostedTests.xcodeproj' \
      -scheme "${product#HostedTests-}" \
      "${xcb_flags[@]}" \
      "${spm_test_flags[@]}" \
      test-without-building
    ;;

  HostedTests-*-*)
    RunXcodebuild \
      -project 'IntegrationTesting/HostedTests/HostedTests.xcodeproj' \
      -scheme "${product#HostedTests-}" \
      "${xcb_flags[@]}" \
      "${spm_test_flags[@]}" \
      test
    ;;

  Sessions-*-integration)
    # Perform "pod install" to install the relevant dependencies
    # ./FirebaseSessions/generate_testapp.sh
    pod_gen FirebaseSessions.podspec --platforms=ios --clean
    cd FirebaseSessions/Tests/TestApp; pod install; cd -

    # Run E2E Integration Tests for Prod.
    RunXcodebuild \
      -workspace 'FirebaseSessions/Tests/TestApp/AppQualityDevApp.xcworkspace' \
      -scheme "AppQualityDevApp_iOS" \
      "${ios_flags[@]}" \
      "${xcb_flags[@]}" \
      build \
      test

    # Run E2E Integration Tests for Staging.
    RunXcodebuild \
      -workspace 'FirebaseSessions/Tests/TestApp/AppQualityDevApp.xcworkspace' \
      -scheme "AppQualityDevApp_iOS" \
      FirebaseSessionsRunEnvironment=STAGING \
      "${ios_flags[@]}" \
      "${xcb_flags[@]}" \
      build \
      test

    # Run E2E Integration Tests for Autopush.
    RunXcodebuild \
      -workspace 'FirebaseSessions/Tests/TestApp/AppQualityDevApp.xcworkspace' \
      -scheme "AppQualityDevApp_iOS" \
      FirebaseSessionsRunEnvironment=AUTOPUSH \
      "${ios_flags[@]}" \
      "${xcb_flags[@]}" \
      build \
      test
    ;;

  StorageSwift-*-xcodebuild)
    pod_gen FirebaseStorage.podspec --platforms=ios

    # Add GoogleService-Info.plist to generated Test Wrapper App.
    ruby ./scripts/update_xcode_target.rb gen/FirebaseStorage/Pods/Pods.xcodeproj \
      AppHost-FirebaseStorage-Unit-Tests \
      ../../../FirebaseStorage/Tests/Integration/Resources/GoogleService-Info.plist

    if check_secrets; then
      # Integration tests are only run on iOS to minimize flake failures.
      RunXcodebuild \
        -workspace 'gen/FirebaseStorage/FirebaseStorage.xcworkspace' \
        -scheme "FirebaseStorage-Unit-integration" \
        "${ios_flags[@]}" \
        "${xcb_flags[@]}" \
        test
    fi
    ;;

  StorageObjC-*-xcodebuild)
    pod_gen FirebaseStorage.podspec --platforms=ios

    # Add GoogleService-Info.plist to generated Test Wrapper App.
    ruby ./scripts/update_xcode_target.rb gen/FirebaseStorage/Pods/Pods.xcodeproj \
      AppHost-FirebaseStorage-Unit-Tests \
      ../../../FirebaseStorage/Tests/Integration/Resources/GoogleService-Info.plist

    if check_secrets; then
      # Integration tests are only run on iOS to minimize flake failures.
      RunXcodebuild \
        -workspace 'gen/FirebaseStorage/FirebaseStorage.xcworkspace' \
        -scheme "FirebaseStorage-Unit-ObjCIntegration" \
        "${ios_flags[@]}" \
        "${xcb_flags[@]}" \
        test
      fi
    ;;

  StorageCombine-*-xcodebuild)
    pod_gen FirebaseCombineSwift.podspec --platforms=ios

    # Add GoogleService-Info.plist to generated Test Wrapper App.
    ruby ./scripts/update_xcode_target.rb gen/FirebaseCombineSwift/Pods/Pods.xcodeproj \
      AppHost-FirebaseCombineSwift-Unit-Tests \
      ../../../FirebaseStorage/Tests/Integration/Resources/GoogleService-Info.plist

    if check_secrets; then
      # Integration tests are only run on iOS to minimize flake failures.
      RunXcodebuild \
        -workspace 'gen/FirebaseCombineSwift/FirebaseCombineSwift.xcworkspace' \
        -scheme "FirebaseCombineSwift-Unit-integration" \
        "${ios_flags[@]}" \
        "${xcb_flags[@]}" \
        test
      fi
    ;;

  GoogleDataTransport-watchOS-xcodebuild)
    RunXcodebuild \
      -workspace 'GoogleDataTransport/GDTWatchOSTestApp/GDTWatchOSTestApp.xcworkspace' \
      -scheme "GDTWatchOSTestAppWatchKitApp" \
      "${xcb_flags[@]}" \
      build

    RunXcodebuild \
      -workspace 'GoogleDataTransport/GDTCCTWatchOSTestApp/GDTCCTWatchOSTestApp.xcworkspace' \
      -scheme "GDTCCTWatchOSIndependentTestAppWatchKitApp" \
      "${xcb_flags[@]}" \
      build

    RunXcodebuild \
      -workspace 'GoogleDataTransport/GDTCCTWatchOSTestApp/GDTCCTWatchOSTestApp.xcworkspace' \
      -scheme "GDTCCTWatchOSCompanionTestApp" \
      "${xcb_flags[@]}" \
      build
    ;;

  Performance-*-unit)
    # Run unit tests on prod environment with unswizzle capabilities.
    export FPR_UNSWIZZLE_AVAILABLE="1"
    export FPR_AUTOPUSH_ENV="0"
    pod_gen FirebasePerformance.podspec --platforms="${gen_platform}"
    RunXcodebuild \
      -workspace 'gen/FirebasePerformance/FirebasePerformance.xcworkspace' \
      -scheme "FirebasePerformance-Unit-unit" \
      "${xcb_flags[@]}" \
      build \
      test
    ;;

  Performance-*-proddev)
    # Build the prod dev test app.
    export FPR_UNSWIZZLE_AVAILABLE="0"
    export FPR_AUTOPUSH_ENV="0"
    pod_gen FirebasePerformance.podspec --platforms="${gen_platform}"
    RunXcodebuild \
      -workspace 'gen/FirebasePerformance/FirebasePerformance.xcworkspace' \
      -scheme "FirebasePerformance-TestApp" \
      "${xcb_flags[@]}" \
      build
    ;;

  Performance-*-integration)
    # Generate the workspace for the SDK to generate Protobuf files.
    export FPR_UNSWIZZLE_AVAILABLE="0"
    pod_gen FirebasePerformance.podspec --platforms=ios --clean

    # Perform "pod install" to install the relevant dependencies
    cd FirebasePerformance/Tests/FIRPerfE2E; pod install; cd -

    # Run E2E Integration Tests for Autopush.
    RunXcodebuild \
      -workspace 'FirebasePerformance/Tests/FIRPerfE2E/FIRPerfE2E.xcworkspace' \
      -scheme "FIRPerfE2EAutopush" \
      FPR_AUTOPUSH_ENV=1 \
      "${ios_flags[@]}" \
      "${xcb_flags[@]}" \
      build \
      test

    # Run E2E Integration Tests for Prod.
    RunXcodebuild \
      -workspace 'FirebasePerformance/Tests/FIRPerfE2E/FIRPerfE2E.xcworkspace' \
      -scheme "FIRPerfE2EProd" \
      "${ios_flags[@]}" \
      "${xcb_flags[@]}" \
      build \
      test
    ;;

  FirebaseDataConnect-*-spm)
    RunXcodebuild \
      -scheme "$product" \
      "${xcb_flags[@]}" \
      "${test_flags[@]}" \
      IPHONEOS_DEPLOYMENT_TARGET=15.0 \
      TVOS_DEPLOYMENT_TARGET=15.0 \
      test
    ;;

  *-*-spm)
    RunXcodebuild \
      -scheme "$product" \
      "${xcb_flags[@]}" \
      "${test_flags[@]}" \
      IPHONEOS_DEPLOYMENT_TARGET=15.0 \
      MACOSX_DEPLOYMENT_TARGET="$spm_macosx_deployment_target" \
      TVOS_DEPLOYMENT_TARGET=15.0 \
      WATCHOS_DEPLOYMENT_TARGET="$spm_watchos_deployment_target" \
      test
    ;;

  *-*-spmbuildonly)
    RunXcodebuild \
      -scheme "$product" \
      "${xcb_flags[@]}" \
      build
    ;;

  ClientApp-iOS-xcodebuild | ClientApp-iOS13-iOS-xcodebuild)
    RunXcodebuild \
      -project 'IntegrationTesting/ClientApp/ClientApp.xcodeproj' \
      -scheme "$product" \
      "${xcb_flags[@]}" \
      build
    ;;

  ClientApp-CocoaPods*-iOS-xcodebuild)
    RunXcodebuild \
      -workspace 'IntegrationTesting/ClientApp/ClientApp.xcworkspace' \
      -scheme "$product" \
      "${xcb_flags[@]}" \
      build
    ;;

  *)

    echo "Don't know how to build this product-platform-method combination" 1>&2
    echo "  product=$product" 1>&2
    echo "  platform=$platform" 1>&2
    echo "  method=$method" 1>&2
    exit 1
    ;;

esac
