# Copyright 2017 Google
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

# The CMake build doesn't build FirebaseCore. On Apple platforms, Firestore uses
# the same portable implementations as on Linux: log_stdio, the empty
# credentials providers and the no-op Firebase metadata provider. The code that
# needs FirebaseCore (the Objective-C layer, log_apple.mm, and the Auth, App
# Check and Firebase metadata providers for Apple platforms) is built and tested
# by the Xcode and Swift Package Manager builds. See CMAKE.md.
#
# These two options remain so that existing builds that set them to OFF, such as
# firebase-cpp-sdk's, keep working. ON isn't supported.
option(
  FIRESTORE_USE_FIREBASE_CORE
  "Build the parts of Firestore that need FirebaseCore (not supported)"
  OFF
)
if(FIRESTORE_USE_FIREBASE_CORE)
  message(
    FATAL_ERROR
    "FIRESTORE_USE_FIREBASE_CORE isn't supported: the CMake build doesn't "
    "build FirebaseCore. Use the Xcode or Swift Package Manager builds for the "
    "parts of Firestore that need FirebaseCore."
  )
endif()

option(
  FIRESTORE_INCLUDE_OBJC
  "Build the Firestore Objective-C layer (not supported)"
  OFF
)
if(FIRESTORE_INCLUDE_OBJC)
  message(
    FATAL_ERROR
    "FIRESTORE_INCLUDE_OBJC isn't supported: the Objective-C layer needs "
    "FirebaseCore, which the CMake build doesn't build. Use the Xcode or Swift "
    "Package Manager builds for the Objective-C layer."
  )
endif()

add_subdirectory(Protos)
add_subdirectory(core)
add_subdirectory(fuzzing)
