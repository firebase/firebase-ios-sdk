/*
 * Copyright 2026 Google LLC
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#import "FIRDatabaseTestSupport.h"

@class FIRDatabase;

NS_ASSUME_NONNULL_BEGIN

/// Hooks for `AuthTests`.
@interface FIRDatabaseTestSupport (Database)

/// Makes `database` get its credentials from a fake Auth with no signed-in user and a fake App
/// Check, like the Objective-C tests' `FIRAuthInteropFake` and `FIRAppCheckFake`: Auth reports no
/// token right away, and App Check reports a fake token later, on the main queue. Without them, a
/// database on an app without Auth and App Check doesn't fetch credentials at all. Call this before
/// the database is first used.
+ (void)useFakeAuthAndAppCheckForDatabase:(FIRDatabase *)database
    NS_SWIFT_NAME(useFakeAuthAndAppCheck(for:));

@end

NS_ASSUME_NONNULL_END
