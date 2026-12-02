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

#import "FirebaseCore/Extension/FirebaseCoreInternal.h"

#import "FirebaseDatabase/Sources/Api/Private/FIRDatabaseQuery_Private.h"
#import "FirebaseDatabase/Tests/Helpers/FTestBase.h"
#import "SharedTestUtilities/FIROptionsMock.h"

@interface FIROptions (Testing)
+ (NSString *)plistFilePathWithName:(NSString *)fileName;
@end

@implementation FTestBase

+ (void)setUp {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    if ([FIROptions plistFilePathWithName:@"GoogleService-Info"] == nil) {
      // Mock options for unit tests and emulator runs.
      // To run the integration tests with a real GoogleService-Info.plist, add the
      // GoogleService-Info.plist file to the FirebaseDatabase-IntegrationTestHost target in the
      // Pods project created by `pod gen`.
      [FIROptionsMock mockFIROptions];
    }
    [FIRApp configure];
  });
}

- (void)setUp {
  [super setUp];

  [FIRDatabase setLoggingEnabled:YES];
  _databaseURL = [FTestHelpers databaseURL];

  // Disabled normally since they slow down the tests and don't actually assert anything (they just
  // NSLog timings).
  runPerfTests = NO;
}

- (void)snapWaiter:(FIRDatabaseReference *)path withBlock:(fbt_void_datasnapshot)fn {
  __block BOOL done = NO;

  [path observeSingleEventOfType:FIRDataEventTypeValue
                       withBlock:^(FIRDataSnapshot *snap) {
                         fn(snap);
                         done = YES;
                       }];

  NSTimeInterval timeTaken = [self
      waitUntil:^BOOL {
        return done;
      }
        timeout:kFirebaseTestWaitUntilTimeout];

  NSLog(@"snapWaiter:withBlock: timeTaken:%f", timeTaken);

  XCTAssertTrue(done, @"Properly finished.");
}

- (void)waitUntilConnected:(FIRDatabaseReference *)ref {
  __block BOOL connected = NO;
  FIRDatabaseHandle handle =
      [[ref.root child:@".info/connected"] observeEventType:FIRDataEventTypeValue
                                                  withBlock:^(FIRDataSnapshot *snapshot) {
                                                    connected = [snapshot.value boolValue];
                                                  }];
  WAIT_FOR(connected);
  [ref.root removeObserverWithHandle:handle];
}

- (void)waitForRoundTrip:(FIRDatabaseReference *)ref {
  // HACK: Do a deep setPriority (which we expect to fail because there's no data there) to do a
  // no-op roundtrip.
  __block BOOL done = NO;
  [[ref.root child:@"ENTOHTNUHOE/ONTEHNUHTOE"]
              setPriority:@"blah"
      withCompletionBlock:^(NSError *error, FIRDatabaseReference *ref) {
        done = YES;
      }];
  WAIT_FOR(done);
}

- (void)waitForQueue:(FIRDatabaseReference *)ref {
  dispatch_sync([FIRDatabaseQuery sharedQueue], ^{
                });
}

- (void)goOffline:(FIRDatabaseReference *)ref {
  FRepo *repo = ref.repo;
  // FRepo isn't thread-safe, so interrupt it on the database queue (as -[FIRDatabase goOffline]
  // does) rather than on the test thread.
  dispatch_sync([FIRDatabaseQuery sharedQueue], ^{
    [repo interrupt];
  });
  // Tests share repos, so don't leave this one offline for the next test if this one fails.
  [self addTeardownBlock:^{
    dispatch_sync([FIRDatabaseQuery sharedQueue], ^{
      [repo resume];
    });
  }];
}

- (void)goOnline:(FIRDatabaseReference *)ref {
  FRepo *repo = ref.repo;
  dispatch_sync([FIRDatabaseQuery sharedQueue], ^{
    [repo resume];
  });
}

- (void)waitForEvents:(FIRDatabaseReference *)ref {
  [self waitForQueue:ref];
  __block BOOL done = NO;
  dispatch_async(dispatch_get_main_queue(), ^{
    done = YES;
  });
  WAIT_FOR(done);
}

- (void)waitForValueOf:(FIRDatabaseQuery *)ref toBe:(id)expected {
  __block id value;
  FIRDatabaseHandle handle = [ref observeEventType:FIRDataEventTypeValue
                                         withBlock:^(FIRDataSnapshot *snapshot) {
                                           value = snapshot.value;
                                         }];

  @try {
    [self waitUntil:^BOOL {
      return [value isEqual:expected];
    }];
  } @catch (NSException *exception) {
    @throw [NSException exceptionWithName:@"DidNotGetValue"
                                   reason:@"Did not get expected value"
                                 userInfo:@{
                                   @"expected" : (!expected ? @"nil" : expected),
                                   @"actual" : (!value ? @"nil" : value)
                                 }];
  } @finally {
    [ref removeObserverWithHandle:handle];
  }
}

- (void)waitForExportValueOf:(FIRDatabaseQuery *)ref toBe:(id)expected {
  __block id value;
  FIRDatabaseHandle handle = [ref observeEventType:FIRDataEventTypeValue
                                         withBlock:^(FIRDataSnapshot *snapshot) {
                                           value = snapshot.valueInExportFormat;
                                         }];

  @try {
    [self waitUntil:^BOOL {
      return [value isEqual:expected];
    }];
  } @catch (NSException *exception) {
    if ([exception.name isEqualToString:@"Timed out"]) {
      @throw [NSException exceptionWithName:@"DidNotGetValue"
                                     reason:@"Did not get expected value"
                                   userInfo:@{
                                     @"expected" : (!expected ? @"nil" : expected),
                                     @"actual" : (!value ? @"nil" : value)
                                   }];
    } else {
      @throw exception;
    }
  } @finally {
    [ref removeObserverWithHandle:handle];
  }
}

- (void)waitForCompletionOf:(FIRDatabaseReference *)ref setValue:(id)value {
  [self waitForCompletionOf:ref setValue:value andPriority:nil];
}

- (void)waitForCompletionOf:(FIRDatabaseReference *)ref
                   setValue:(id)value
                andPriority:(id)priority {
  __block BOOL done = NO;
  [ref setValue:value
              andPriority:priority
      withCompletionBlock:^(NSError *error, FIRDatabaseReference *ref) {
        done = YES;
      }];

  @try {
    WAIT_FOR(done);
  } @catch (NSException *exception) {
    @throw [NSException exceptionWithName:@"DidNotSetValue"
                                   reason:@"Did not complete setting value"
                                 userInfo:@{
                                   @"ref" : [ref description],
                                   @"done" : done ? @"true" : @"false",
                                   @"value" : (!value ? @"nil" : value),
                                   @"priority" : (!priority ? @"nil" : priority)
                                 }];
  }
}

- (void)waitForServerTimestampEventsWithWriterSnapshots:(NSArray<FIRDataSnapshot *> *)writeSnaps
                                        readerSnapshots:(NSArray<FIRDataSnapshot *> *)readSnaps {
  [self waitUntil:^BOOL {
    FIRDataSnapshot *lastWriteSnap = writeSnaps.lastObject;
    FIRDataSnapshot *readSnap = readSnaps.firstObject;
    return lastWriteSnap != nil && readSnap != nil &&
           [lastWriteSnap.value isEqual:readSnap.value] &&
           [lastWriteSnap.priority isEqual:readSnap.priority];
  }];

  FIRDataSnapshot *firstWriteSnap = writeSnaps.firstObject;
  FIRDataSnapshot *readSnap = readSnaps.firstObject;
  if (firstWriteSnap == nil || readSnap == nil) {
    XCTFail(@"Writer received %lu snapshots and reader %lu", (unsigned long)writeSnaps.count,
            (unsigned long)readSnaps.count);
    return;
  }
  XCTAssertEqual(readSnaps.count, 1UL, @"Should have received one snapshot on reader");
  XCTAssertEqualObjects(writeSnaps.lastObject.value, readSnap.value,
                        @"Eventual reader and writer values should be equal");
  XCTAssertEqualObjects(writeSnaps.lastObject.priority, readSnap.priority,
                        @"Eventual reader and writer priorities should be equal");

  // The writer first raises a local event with its estimate of the server's time, then an event
  // with the timestamp the server wrote. If the estimate was exact to the millisecond, the
  // server's write doesn't change the data and there's no second event. That's common when the
  // client and the emulator run on the same machine.
  BOOL estimateWasExact = [firstWriteSnap.value isEqual:readSnap.value];
  XCTAssertEqual(writeSnaps.count, estimateWasExact ? 1UL : 2UL,
                 @"Should have received a local event, then a server event if the values differ");

  // Compare with the writer's estimate of the server's current time, so a skewed device clock
  // doesn't matter, and check both directions so a timestamp in the future fails.
  double now = round([firstWriteSnap.ref.repo serverTime] * 1000);
  XCTAssertLessThan(fabs(now - [firstWriteSnap.value doubleValue]), 3000.0,
                    @"Should have received a local event with a value close to timestamp");
  XCTAssertEqualObjects(firstWriteSnap.priority, firstWriteSnap.value,
                        @"Local event priority should match its value");
  XCTAssertLessThan(fabs(now - [readSnap.value doubleValue]), 3000.0,
                    @"Should have received a server event with a value close to timestamp");
  XCTAssertEqualObjects(readSnap.priority, readSnap.value,
                        @"Server event priority should match its value");
}

- (void)waitForCompletionOf:(FIRDatabaseReference *)ref updateChildValues:(NSDictionary *)values {
  __block BOOL done = NO;
  [ref updateChildValues:values
      withCompletionBlock:^(NSError *error, FIRDatabaseReference *ref) {
        done = YES;
      }];

  @try {
    WAIT_FOR(done);
  } @catch (NSException *exception) {
    @throw [NSException
        exceptionWithName:@"DidNotUpdateChildValues"
                   reason:@"Could not finish updating child values"
                 userInfo:@{@"ref" : [ref description], @"values" : (!values ? @"nil" : values)}];
  }
}

@end
