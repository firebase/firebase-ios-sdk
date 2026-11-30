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

#if defined(__swift__)
// Mirrors of the Swift-defined @objc types referenced by FirebaseCoreExtension headers and
// Objective-C SDK headers. `external_source_symbol(defined_in="FirebaseCore")` instructs the
// Swift ClangImporter to resolve these to the native Swift declarations in FirebaseCore.
#define FIR_SWIFT_DEFINED(SWIFT_NAME)                                                    \
  __attribute__((external_source_symbol(language = "Swift", defined_in = "FirebaseCore", \
                                        generated_declaration)))                         \
  __attribute__((swift_name(SWIFT_NAME)))

FIR_SWIFT_DEFINED("FirebaseApp")
@interface FIRApp : NSObject
@end

FIR_SWIFT_DEFINED("FirebaseOptions")
@interface FIROptions : NSObject
@end

FIR_SWIFT_DEFINED("FirebaseConfiguration")
@interface FIRConfiguration : NSObject
@end

FIR_SWIFT_DEFINED("Timestamp")
@interface FIRTimestamp : NSObject
@end

typedef enum FIRLoggerLevel : NSInteger FIRLoggerLevel FIR_SWIFT_DEFINED("FirebaseLoggerLevel");
enum __attribute__((enum_extensibility(open))) FIR_SWIFT_DEFINED("FirebaseLoggerLevel")
    FIRLoggerLevel : NSInteger{
        FIRLoggerLevelError = 3, FIRLoggerLevelWarning = 4, FIRLoggerLevelNotice = 5,
        FIRLoggerLevelInfo = 6,  FIRLoggerLevelDebug = 7,
    };

#undef FIR_SWIFT_DEFINED
#else
#import "FirebaseCore-SwiftSnapshot.h"
#endif
