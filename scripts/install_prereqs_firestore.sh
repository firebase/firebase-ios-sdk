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

# USAGE: install_prereqs_firestore.sh project [platform] [method]
#
# Installs the prerequisites of a scripts/build_firestore.sh build for the
# given platform and method. The project is "Firestore", also for
# FirestoreEnterprise builds.
#
# Firestore's cases are here instead of in scripts/install_prereqs.sh so that
# a change to another product's case doesn't run Firestore's CI jobs.

set -euo pipefail

# apt_install program package
#
# Installs the given package if the given command is missing
function apt_install() {
  local program="$1"
  local package="$2"
  command -v "$program" > /dev/null 2>&1 || sudo apt-get install "$package"
}

function install_xcpretty() {
  gem install xcpretty
}

if [[ $# -lt 1 ]]; then
  cat 1>&2 <<EOF
USAGE: $0 project [platform] [method]
project is:
  Firestore
platform can be one of:
  iOS (default)
  macOS
  tvOS
  Linux (with cmake)
method can be one of:
  xcodebuild (default)
  cmake
EOF
  exit 1
fi

project="$1"

platform="iOS"
if [[ $# -gt 1 ]]; then
  platform="$2"
fi

method="xcodebuild"
if [[ $# -gt 2 ]]; then
  method="$3"
fi

echo "Installing prerequisites for $project for $platform using $method"

if [[ "$method" != "cmake" ]]; then
  scripts/setup_bundler.sh
fi

case "$project-$platform-$method" in

  Firestore-*-xcodebuild | Firestore-*-fuzz)
    install_xcpretty

    # The Firestore Podfile is multi-platform by default, but this doesn't work
    # with command-line builds using xcodebuild. The PLATFORM environment
    # variable forces the project to be set for just that single platform.
    export PLATFORM="$platform"
    bundle exec pod install --project-directory=Firestore/Example --repo-update
    ;;

  Firestore-iOS-cmake | Firestore-tvOS-cmake | Firestore-macOS-cmake)
    # Only skip upgrade when explicitly ask for
    if [[ "${USE_LATEST_CMAKE:-true}" == "true" ]]; then
      echo "Use latest CMake because USE_LATEST_CMAKE=true"
      brew outdated cmake || brew upgrade cmake
    else
      echo "Skipping CMake upgrade"
    fi
    brew outdated go || brew upgrade go # Somehow the build for Abseil requires this.
    brew install ccache
    brew install ninja

    # Install python packages required to generate proto sources
    pip install six
    ;;

  Firestore-Linux-cmake)
    apt_install ccache ccache
    apt_install cmake cmake
    apt_install go golang-go
    apt_install ninja ninja-build

    # Install python packages required to generate proto sources
    pip install six
    ;;

  *)
    echo "Unknown project-platform-method combo" 1>&2
    echo "  PROJECT=$project" 1>&2
    echo "  PLATFORM=$platform" 1>&2
    echo "  METHOD=$method" 1>&2
    exit 1
    ;;
esac
