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

/// Hooks for the transaction tests.
@interface FIRDatabaseTestSupport (Transactions)

/// Like `setHijackHash(_:for:)`, but for code that already runs on the SDK's work queue, such as a
/// transaction block, where `setHijackHash(_:for:)` would deadlock. The change applies to the
/// transaction that the block is computing.
+ (void)setHijackHashOnWorkQueue:(BOOL)hijackHash
                    forReference:(FIRDatabaseReference *)reference
    NS_SWIFT_NAME(setHijackHashOnWorkQueue(_:for:));

/// Makes `database` connect with an auth token that the server rejects, then with no token once
/// the server has rejected it. The rejected token makes the connection disconnect before it
/// restores its state. Call it before anything uses the database, for example in the `configure`
/// block of `makeDatabase`.
+ (void)useOneBadAuthTokenForDatabase:(FIRDatabase *)database
    NS_SWIFT_NAME(useOneBadAuthToken(for:));

/// Whether the server has rejected the bad auth token of a database set up with
/// `useOneBadAuthToken(for:)`.
+ (BOOL)badAuthTokenWasRejectedForDatabase:(FIRDatabase *)database
    NS_SWIFT_NAME(badAuthTokenWasRejected(for:));

@end

NS_ASSUME_NONNULL_END
