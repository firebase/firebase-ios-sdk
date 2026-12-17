#!/usr/bin/env bash

# Copyright 2018 Google LLC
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

# Within Travis, installs prerequisites for a build.

# Examines the following configured environment variables that should be
# specified in an env: block
#   - PROJECT - the product, for example FirebasePod
#   - METHOD - the build method; default is xcodebuild

set -euo pipefail

function install_xcpretty() {
  gem install xcpretty
}

# Default values, if not supplied on the command line or environment
platform="iOS"
method="xcodebuild"

if [[ $# -eq 0 ]]; then
  # Take arguments from the environment
  project=$PROJECT
  platform=${PLATFORM:-${platform}}
  method=${METHOD:-${method}}

else
  project="$1"

  if [[ $# -gt 1 ]]; then
    platform="$2"
  fi

  if [[ $# -gt 2 ]]; then
    method="$3"
  fi
fi

# Firestore's prerequisites are in scripts/install_prereqs_firestore.sh, so
# that a change to another product's case here doesn't run Firestore's CI
# jobs.
case "$project-$method" in
  Firestore-xcodebuild | Firestore-fuzz | Firestore-cmake)
    echo "Use scripts/install_prereqs_firestore.sh, with the same arguments, for $project." 1>&2
    exit 1
    ;;
esac

echo "Installing prerequisites for $project for $platform using $method"

if [[ "$method" != "cmake" ]]; then
  scripts/setup_bundler.sh
fi

case "$project-$platform-$method" in

  FirebasePod-iOS-*)
    install_xcpretty
    bundle exec pod install --project-directory=CoreOnly/Tests/FirebasePodTest --repo-update
    ;;

  Crashlytics-*)
    ;;

  CombineSwift-*)
    ;;

  Database-*)
    ;;

  Functions-*)
    # Start server for Functions integration tests.
    ./FirebaseFunctions/Backend/start.sh synchronous
    ;;

  Storage-*)
    ;;

  InAppMessaging-*-xcodebuild)
    install_xcpretty
    bundle exec pod install --project-directory=FirebaseInAppMessaging/Tests/Integration/DefaultUITestApp --no-repo-update
    ;;

  SymbolCollision-*-*)
    install_xcpretty
    bundle exec pod install --project-directory=SymbolCollisionTest --repo-update
    ;;

  MessagingSample-*)
    install_xcpretty
    bundle exec pod install --project-directory=FirebaseMessaging/Apps/Sample --repo-update
    ;;

  SwiftUISample-*)
    install_xcpretty
    bundle exec pod install --project-directory=FirebaseMessaging/Apps/SwiftUISample --repo-update
    ;;

  MessagingSampleStandaloneWatchApp-*)
    install_xcpretty
    bundle exec pod install --project-directory=FirebaseMessaging/Apps/SampleStandaloneWatchApp --repo-update
    ;;

  RemoteConfigSample-*)
    install_xcpretty
    bundle exec pod install --project-directory=FirebaseRemoteConfig/Tests/Sample --repo-update
    ;;

  WatchOSSample-*)
    install_xcpretty
    bundle exec pod install --project-directory=Example/watchOSSample --repo-update
    ;;

  GoogleDataTransport-watchOS-xcodebuild)
    install_xcpretty
    bundle exec pod install --project-directory=GoogleDataTransport/GDTWatchOSTestApp/ --repo-update
    bundle exec pod install --project-directory=GoogleDataTransport/GDTCCTWatchOSTestApp/
    ;;

  ClientApp-iOS-xcodebuild)
    install_xcpretty
    bundle exec pod install --project-directory=IntegrationTesting/ClientApp/ --repo-update
    ;;

  *-pod-lib-lint)
    ;;

  *)
    echo "Unknown project-platform-method combo" 1>&2
    echo "  PROJECT=$project" 1>&2
    echo "  PLATFORM=$platform" 1>&2
    echo "  METHOD=$method" 1>&2
    exit 1
    ;;
esac
