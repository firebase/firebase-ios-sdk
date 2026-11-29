// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// Clang module shim for FirebaseCore.
//
// SwiftPM exposes a Swift target's generated `-Swift.h` module map to Clang targets only, so
// Swift targets importing a Clang module whose headers do `@import FirebaseCore;` (such as
// FirebaseCoreExtension) need this shim. Objective-C targets that transitively depend on a Swift
// product using this shim also see this module map first, so it must expose FirebaseCore's
// Objective-C declarations outside `#ifdef __swift__` as well.

@import FirebaseCoreObjC;
