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

#ifndef FIREBASECORE_FIREBASECOREOBJC_H
#define FIREBASECORE_FIREBASECOREOBJC_H

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifndef __swift__
/// Deprecated enumerators backing `FIRLoggerLevelMin` and `FIRLoggerLevelMax` so Clang emits
/// deprecation warnings even across modular imports (unlike `#pragma clang deprecated`).
enum {
  _FIRLoggerLevelMinDeprecated DEPRECATED_MSG_ATTRIBUTE("Use FIRLoggerLevelError instead.") = 3,
  _FIRLoggerLevelMaxDeprecated DEPRECATED_MSG_ATTRIBUTE("Use FIRLoggerLevelDebug instead.") = 7,
};

/** Minimum log level. */
#define FIRLoggerLevelMin ((FIRLoggerLevel)_FIRLoggerLevelMinDeprecated)
/** Maximum log level. */
#define FIRLoggerLevelMax ((FIRLoggerLevel)_FIRLoggerLevelMaxDeprecated)
#endif  // __swift__

/** A block that takes a BOOL and has no return value. */
typedef void (^FIRAppVoidBoolCallback)(BOOL success)
    NS_SWIFT_UNAVAILABLE("Use Swift's closure syntax instead.")
        DEPRECATED_MSG_ATTRIBUTE("Use void (^)(BOOL success) instead.");

/**
 * Empty anchor protocol. `FirebaseApp` conforms to it in Swift, which forces the generated
 * `FirebaseCore-Swift.h` to `@import FirebaseCoreObjC;`, so a plain `@import FirebaseCore;`
 * exposes the declarations in `FirebaseCoreObjC`.
 */
NS_SWIFT_NAME(_FirebaseCoreObjCAnchor)
@protocol FIRCoreObjCAnchor <NSObject>
@end

/**
 * Internal to FirebaseCore, not part of its public API.
 *
 * Calls `block`, then `cleanup`, also when `block` raises an Objective-C exception, which then
 * keeps propagating. FirebaseCore's Swift code uses it to release locks that it holds while calling
 * code it doesn't control: unlike `@synchronized`, Swift frames don't release locks when an
 * exception unwinds through them.
 */
NS_SWIFT_NAME(_firebaseCoreCallWithCleanup(_:_:))
NS_INLINE void FIRCoreCallWithCleanup(void(NS_NOESCAPE ^ block)(void),
                                      void(NS_NOESCAPE ^ cleanup)(void)) {
  @try {
    block();
  } @finally {
    cleanup();
  }
}

NS_ASSUME_NONNULL_END

#endif  // FIREBASECORE_FIREBASECOREOBJC_H
