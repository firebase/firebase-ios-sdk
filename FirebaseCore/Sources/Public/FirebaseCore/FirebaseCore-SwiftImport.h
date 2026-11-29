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

// Shared by every forwarding header: brings in the Objective-C interface of the Swift FirebaseCore
// module. (Not part of any Clang module; see module.modulemap.)

// Declarations from module FirebaseCoreObjC. Must come BEFORE the Swift header: when included
// textually (without modules, e.g. ObjC++ in SwiftPM), the generated header's own
// `@import FirebaseCoreObjC;` is compiled out.
#import "FirebaseCoreObjC.h"
#if !__has_feature(modules)
// Transitional: FirebaseCore-Swift.h / FirebaseCore-SwiftSnapshot.h declares a category on FIRApp
// for FIRCoreObjCAnchor, so standalone non-modular ObjC++ includes (such as FIRTimestamp.h without
// FIRApp.h) need FIRApp's interface first.
#import "FIRApp.h"
#endif

#if __has_feature(modules)
// Objective-C (both build systems), ObjC++ with -fcxx-modules, and Swift importers (which resolve
// this to the FirebaseCoreSwiftShim `framework module FirebaseCore`).
@import FirebaseCore;
#elif __has_include(<FirebaseCore/FirebaseCore-Swift.h>)
// CocoaPods / framework layout without modules.
#import <FirebaseCore/FirebaseCore-Swift.h>
#elif __has_include("FirebaseCore-Swift.h")
// Native SwiftPM ObjC++: <scratch>/FirebaseCore.build/include is on the include path.
#import "FirebaseCore-Swift.h"
#else
// Swift Build puts FirebaseCore-Swift.h on no include path, and ObjC++ there is compiled with
// -fmodules -fno-cxx-modules, so `@import` is unusable. Fall back to the checked-in snapshot.
// CI (scripts/core_api/check_snapshot.sh) keeps it in sync with the generated header.
#import "FirebaseCore-SwiftSnapshot.h"
#endif
