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
# FIRESTORE_INCLUDE_OBJC used to build the Objective-C layer. It's no longer an
# option: builds that set it to OFF, such as firebase-cpp-sdk's, keep working,
# and ON is an error, because the Objective-C layer needs FirebaseCore.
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
