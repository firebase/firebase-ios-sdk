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

NS_ASSUME_NONNULL_BEGIN

/// The key of a listen's path, relative to the reference, in `listens(under:)`'s dictionaries.
FOUNDATION_EXPORT NSString *const FIRDatabaseTestSupportListenPathKey NS_SWIFT_NAME(DatabaseTestSupport.listenPathKey);

/// The key of a listen's query parameters, in the wire protocol format, in `listens(under:)`'s
/// dictionaries.
FOUNDATION_EXPORT NSString *const FIRDatabaseTestSupportListenParamsKey NS_SWIFT_NAME(DatabaseTestSupport.listenParamsKey);

/// Hooks for the Swift port of the listen deduplication tests in `FIRDatabaseQueryTests.m`.
@interface FIRDatabaseTestSupport (Listens)

/// The listens that the reference's repo has sent, or will send, to the server at or under the
/// reference's location, after the work already queued. Each listen is a dictionary with its path
/// relative to the reference (`/` for the reference itself) and its query parameters in the wire
/// protocol format (empty for the default query). Call it from the main thread.
+ (NSArray<NSDictionary<NSString *, id> *> *)listensUnderReference:(FIRDatabaseReference *)reference
    NS_SWIFT_NAME(listens(under:));

@end

NS_ASSUME_NONNULL_END
