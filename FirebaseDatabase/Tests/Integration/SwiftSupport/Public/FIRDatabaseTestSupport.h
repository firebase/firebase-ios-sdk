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

#import <Foundation/Foundation.h>

@class FIRDatabaseReference;

NS_ASSUME_NONNULL_BEGIN

/// Hooks into Realtime Database internals for the Swift integration tests, for the things that
/// Swift can't do or that the public API doesn't expose. Prefer the public API in tests; add a hook
/// here only when a test checks behavior that the public API can't observe.
NS_SWIFT_NAME(DatabaseTestSupport)
@interface FIRDatabaseTestSupport : NSObject

/// Runs `block` and returns the Objective-C exception that it raises, or nil if it doesn't raise
/// one. Swift can't catch Objective-C exceptions, which the SDK raises for invalid arguments.
+ (nullable NSException *)exceptionFromBlock:(NS_NOESCAPE void (^)(void))block
    NS_SWIFT_NAME(exception(from:));

/// The serial queue on which the SDK does its work. Work dispatched synchronously to it runs after
/// all the work the SDK has already queued.
+ (dispatch_queue_t)workQueue;

/// The number of data updates from the server that the reference's repo has processed.
+ (long)dataUpdateCountForReference:(FIRDatabaseReference *)reference
    NS_SWIFT_NAME(dataUpdateCount(for:));

/// The number of range merge updates from the server that the reference's repo has processed.
+ (long)rangeMergeUpdateCountForReference:(FIRDatabaseReference *)reference
    NS_SWIFT_NAME(rangeMergeUpdateCount(for:));

/// The reference's repo's estimate of the server's current time, in seconds since 1970.
+ (NSTimeInterval)serverTimeForReference:(FIRDatabaseReference *)reference
    NS_SWIFT_NAME(serverTime(for:));

/// Makes the reference's repo send a wrong hash with transactions, so the server rejects them as
/// stale and the SDK reruns them.
+ (void)setHijackHash:(BOOL)hijackHash
         forReference:(FIRDatabaseReference *)reference NS_SWIFT_NAME(setHijackHash(_:for:));

@end

NS_ASSUME_NONNULL_END
