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

/// Namespace for internal `@objc(FIR...)` compatibility classes whose Objective-C headers live in
/// `FirebaseCore/Extension/*.h` and `FirebaseCore/Sources/*.h`.
///
/// Nesting internal `@objc` classes inside a non-`@objc` `enum` preserves their exported
/// `_OBJC_CLASS_$_FIR...` symbols (including in Release builds) while preventing `swiftc`'s
/// Objective-C header generator from emitting duplicate `@interface` definitions into
/// `FirebaseCore-Swift.h` when consumers build with `APPLICATION_EXTENSION_API_ONLY=YES`
/// (`-application-extension`).
@usableFromInline
enum _FirebaseCoreObjCImpl {}
