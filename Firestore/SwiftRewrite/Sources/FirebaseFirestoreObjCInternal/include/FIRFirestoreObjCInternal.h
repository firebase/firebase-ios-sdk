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

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/**
 * Internal Objective-C exception trampoline that always executes `finallyBlock`, even when `body`
 * unwinds via an Objective-C `NSException` (which bypasses Swift `defer`).
 */
FOUNDATION_EXPORT void _FSTInvokeWithObjCFinally(void (^NS_NOESCAPE body)(void),
                                                 void (^NS_NOESCAPE finallyBlock)(void));

/**
 * Internal Objective-C exception trampoline that catches any `NSException` thrown by `body` and
 * returns `NO` with the caught exception stored in `outException`.
 */
FOUNDATION_EXPORT BOOL _FSTInvokeCatchingObjCException(
    void (^NS_NOESCAPE body)(void), NSException *_Nullable *_Nullable outException);

/**
 * Internal helper that wraps `setHost:` and `setDispatchQueue:` on `FIRFirestoreSettings` once so
 * Objective-C callers passing `nil` raise `FIRInvalidArgumentException` while preserving
 * `nonnull` header annotations.
 */
FOUNDATION_EXPORT void _FSTInstallSettingsNilGuards(Class settingsClass);

/**
 * Internal `NS_SWIFT_SENDABLE` marker protocol backed by immutable Foundation collections for
 * `PipelineResult` bridging under Swift 6 strict concurrency (including Release WMO).
 */
NS_SWIFT_SENDABLE
@protocol _FSTSendableCollection <NSObject>
@end

/**
 * Wraps an array of immutable `Sendable` values in an immutable `NSArray` conforming to
 * `_FSTSendableCollection`, preserving Foundation `AnyHashable` and dynamic cast bridging.
 */
FOUNDATION_EXPORT id<_FSTSendableCollection> _FSTMakeSendableArray(NSArray *array);

/**
 * Wraps a dictionary of immutable `Sendable` values in an immutable `NSDictionary` conforming to
 * `_FSTSendableCollection`, preserving Foundation `AnyHashable` and dynamic cast bridging.
 */
FOUNDATION_EXPORT id<_FSTSendableCollection> _FSTMakeSendableDictionary(NSDictionary *dictionary);

NS_ASSUME_NONNULL_END
