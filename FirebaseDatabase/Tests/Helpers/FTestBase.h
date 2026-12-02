/*
 * Copyright 2017 Google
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

#import <XCTest/XCTest.h>
#import "FirebaseDatabase/Tests/Helpers/FTestHelpers.h"
#import "FirebaseDatabase/Tests/Helpers/SenTest+FWaiter.h"

@interface FTestBase : XCTestCase {
  BOOL runPerfTests;
}

- (void)snapWaiter:(FIRDatabaseReference *)path withBlock:(fbt_void_datasnapshot)fn;
- (void)waitUntilConnected:(FIRDatabaseReference *)ref;
- (void)waitForQueue:(FIRDatabaseReference *)ref;
// Interrupts or resumes the connection of ref's repo on the database queue, after any work the
// test has already queued. goOffline: also resumes the connection when the test ends, since tests
// share repos.
- (void)goOffline:(FIRDatabaseReference *)ref;
- (void)goOnline:(FIRDatabaseReference *)ref;
- (void)waitForEvents:(FIRDatabaseReference *)ref;
- (void)waitForRoundTrip:(FIRDatabaseReference *)ref;
- (void)waitForValueOf:(FIRDatabaseQuery *)ref toBe:(id)expected;
- (void)waitForExportValueOf:(FIRDatabaseQuery *)ref toBe:(id)expected;
- (void)waitForCompletionOf:(FIRDatabaseReference *)ref setValue:(id)value;
- (void)waitForCompletionOf:(FIRDatabaseReference *)ref setValue:(id)value andPriority:(id)priority;
- (void)waitForCompletionOf:(FIRDatabaseReference *)ref updateChildValues:(NSDictionary *)values;
// For a value and priority set to FIRServerValue.timestamp by a writer and observed by a reader,
// waits until the writer's latest snapshot matches the reader's, then checks the writer's events.
// writeSnaps and readSnaps hold the non-null snapshots that each one received.
- (void)waitForServerTimestampEventsWithWriterSnapshots:(NSArray<FIRDataSnapshot *> *)writeSnaps
                                        readerSnapshots:(NSArray<FIRDataSnapshot *> *)readSnaps;

@property(nonatomic, readonly) NSString *databaseURL;

@end
