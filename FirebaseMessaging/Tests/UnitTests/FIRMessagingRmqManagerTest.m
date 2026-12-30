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

#import <OCMock/OCMock.h>

#import "FirebaseMessaging/Tests/UnitTests/FIRTestsAssertionHandler.h"
#import "FirebaseMessaging/Tests/UnitTests/XCTestCase+FIRMessagingRmqManagerTests.h"

#import "FirebaseMessaging/Sources/FIRMessagingPersistentSyncMessage.h"
#import "FirebaseMessaging/Sources/FIRMessagingRmqManager.h"
#import "FirebaseMessaging/Sources/FIRMessagingUtilities.h"
#import "FirebaseMessaging/Sources/Public/FirebaseMessaging/FIRMessaging.h"

static NSString *const kRmqDatabaseName = @"rmq-test-db";

@interface FIRMessaging (ExposedForRmqTest)

@property(nonatomic, readwrite, strong) FIRMessagingRmqManager *rmq2Manager;
- (instancetype)initWithAnalytics:(nullable id)analytics
                     userDefaults:(nullable id)defaults
                  heartbeatLogger:(nullable id)heartbeatLogger;
- (void)setupFileManagerSubDirectory;
- (void)setupRmqManager;

@end

@interface FIRMessagingRmqManager (ExposedForTest)

- (void)removeDatabase;
- (dispatch_queue_t)databaseOperationQueue;

@end

@interface FIRMessagingRmqManagerTest : XCTestCase

@property(nonatomic, readwrite, strong) FIRMessagingRmqManager *rmqManager;
@property(nonatomic, strong) id assertionHandlerMock;
@property(nonatomic, strong) FIRTestsAssertionHandler *testAssertionHandler;

@end

@implementation FIRMessagingRmqManagerTest

- (void)setUp {
  [super setUp];

  self.testAssertionHandler = [[FIRTestsAssertionHandler alloc] init];
  self.assertionHandlerMock = OCMClassMock([NSAssertionHandler class]);
  OCMStub([self.assertionHandlerMock currentHandler]).andReturn(self.testAssertionHandler);

  // Make sure we start off with a clean state each time
  _rmqManager = [[FIRMessagingRmqManager alloc] initWithDatabaseName:kRmqDatabaseName];
}

- (void)tearDown {
  [self.rmqManager removeDatabase];
  [self waitForDrainDatabaseQueueForRmqManager:self.rmqManager];

  [self.assertionHandlerMock stopMocking];
  self.assertionHandlerMock = nil;
  self.testAssertionHandler = nil;

  [super tearDown];
}

/**
 *  Test saving a sync message to SYNC_RMQ.
 */
- (void)testSavingSyncMessage {
  NSString *rmqID = @"fake-rmq-id-1";
  int64_t expirationTime = FIRMessagingCurrentTimestampInSeconds() + 1;
  [self.rmqManager saveSyncMessageWithRmqID:rmqID expirationTime:expirationTime];

  FIRMessagingPersistentSyncMessage *persistentMessage =
      [self.rmqManager querySyncMessageWithRmqID:rmqID];
  XCTAssertEqual(persistentMessage.expirationTime, expirationTime);
  XCTAssertTrue(persistentMessage.apnsReceived);
  XCTAssertFalse(persistentMessage.mcsReceived);
}

- (void)testQuerySyncMessageWithRmqID {
  // This is to make sure there is no sql injection vulnerability.
  // Otherwise, this would generate an SQL like this:
  // SELECT ... FROM ... WHERE rmq_id = '' --';
  // Which is a valid SQL and matches empty rmq_id.
  NSString *rmqID = @"' --";
  int64_t expirationTime = FIRMessagingCurrentTimestampInSeconds() + 1;
  [self.rmqManager saveSyncMessageWithRmqID:rmqID expirationTime:expirationTime];

  FIRMessagingPersistentSyncMessage *persistentMessage =
      [self.rmqManager querySyncMessageWithRmqID:rmqID];
  XCTAssertEqual(persistentMessage.expirationTime, expirationTime);
  XCTAssertEqualObjects(persistentMessage.rmqID, rmqID);
}

/**
 *  A message ID from the push payload can contain non-ASCII characters, which take more than
 *  one byte in UTF-8. The stored ID must survive the round trip intact, and an ID that only
 *  shares a prefix with it must not match.
 */
- (void)testSyncMessageWithNonASCIIRmqIDIsMatchedExactly {
  NSString *rmqID = @"rmq-\u00e9-id-1";
  NSString *otherRmqID = @"rmq-\u00e9-id-2";
  int64_t expirationTime = FIRMessagingCurrentTimestampInSeconds() + 1;
  [self.rmqManager saveSyncMessageWithRmqID:rmqID expirationTime:expirationTime];

  FIRMessagingPersistentSyncMessage *persistentMessage =
      [self.rmqManager querySyncMessageWithRmqID:rmqID];
  XCTAssertEqualObjects(persistentMessage.rmqID, rmqID);
  XCTAssertEqual(persistentMessage.expirationTime, expirationTime);

  XCTAssertNil([self.rmqManager querySyncMessageWithRmqID:otherRmqID]);
}

/**
 *  Test updating a sync message initially received via MCS, now being received via APNS.
 */
- (void)testUpdateMessageReceivedViaAPNS {
  NSString *rmqID = @"fake-rmq-id-1";
  int64_t expirationTime = FIRMessagingCurrentTimestampInSeconds() + 1;
  [self.rmqManager saveSyncMessageWithRmqID:rmqID expirationTime:expirationTime];

  // Message was now received via APNS
  [self.rmqManager updateSyncMessageViaAPNSWithRmqID:rmqID];

  FIRMessagingPersistentSyncMessage *persistentMessage =
      [self.rmqManager querySyncMessageWithRmqID:rmqID];
  XCTAssertTrue(persistentMessage.apnsReceived);
  XCTAssertFalse(persistentMessage.mcsReceived);
}

- (void)testInitWhenDatabaseIsBrokenThenDatabaseIsDeleted {
  NSString *databaseName = @"invalid-database-file";
  NSString *databasePath = [self createBrokenDatabaseWithName:databaseName];
  XCTAssert([[NSFileManager defaultManager] fileExistsAtPath:databasePath]);

  __block BOOL didAssert = NO;
  [self.testAssertionHandler
      setMethodFailureHandlerForClass:[FIRMessagingRmqManager class]
                              handler:^(id object, NSString *fileName, NSInteger lineNumber) {
                                didAssert = YES;
                              }];

  // Create `FIRMessagingRmqManager` instance with a broken database.
  FIRMessagingRmqManager *manager =
      [[FIRMessagingRmqManager alloc] initWithDatabaseName:databaseName];

  [self waitForDrainDatabaseQueueForRmqManager:manager];

  // The failing CREATE TABLE is logged, not asserted. Assertions stay enabled in release builds of
  // Swift Package Manager targets, where an assertion here would crash the app.
  XCTAssertFalse(didAssert);

  // Check that the file was deleted.
  XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:databasePath]);

  // After the broken database is removed, operations are skipped instead of failing.
  [manager saveSyncMessageWithRmqID:@"unavailable-db" expirationTime:0];
  [manager updateSyncMessageViaAPNSWithRmqID:@"unavailable-db"];
  [manager deleteExpiredOrFinishedSyncMessages];
  XCTAssertNil([manager querySyncMessageWithRmqID:@"unavailable-db"]);
}

- (void)testInitWhenDatabaseCannotBeCreatedThenOperationsAreSkipped {
  // The slash in the name puts the database in a directory that doesn't exist, so SQLite can't
  // create the database file.
  NSString *databaseName = @"missing-directory/rmq-test-db";
  NSString *databasePath = [FIRMessagingRmqManager pathForDatabaseWithName:databaseName];
  [[NSFileManager defaultManager] removeItemAtPath:[databasePath stringByDeletingLastPathComponent]
                                             error:nil];

  __block BOOL didAssert = NO;
  [self.testAssertionHandler
      setMethodFailureHandlerForClass:[FIRMessagingRmqManager class]
                              handler:^(id object, NSString *fileName, NSInteger lineNumber) {
                                didAssert = YES;
                              }];

  FIRMessagingRmqManager *manager =
      [[FIRMessagingRmqManager alloc] initWithDatabaseName:databaseName];

  [self waitForDrainDatabaseQueueForRmqManager:manager];

  // The open failure is logged, not asserted.
  XCTAssertFalse(didAssert);
  XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:databasePath]);

  // Without a database, operations are skipped instead of failing.
  [manager saveSyncMessageWithRmqID:@"unavailable-db" expirationTime:0];
  [manager updateSyncMessageViaAPNSWithRmqID:@"unavailable-db"];
  [manager deleteExpiredOrFinishedSyncMessages];
  XCTAssertNil([manager querySyncMessageWithRmqID:@"unavailable-db"]);
}

- (void)testInitWhenDatabaseCannotBeOpenedOrRecoveredThenOperationsAreSkipped {
  // A directory at the database path can't be opened as a database. Its parent directory is
  // read-only, so the recovery attempt can't delete it and the second open fails too.
  NSFileManager *fileManager = [NSFileManager defaultManager];
  NSString *databaseName = @"read-only-directory/rmq-test-db";
  NSString *databasePath = [FIRMessagingRmqManager pathForDatabaseWithName:databaseName];
  NSString *directoryPath = [databasePath stringByDeletingLastPathComponent];
  NSDictionary<NSFileAttributeKey, id> *writable = @{NSFilePosixPermissions : @0755};
  NSDictionary<NSFileAttributeKey, id> *readOnly = @{NSFilePosixPermissions : @0555};

  // Remove what an earlier run that didn't finish may have left behind.
  [fileManager setAttributes:writable ofItemAtPath:directoryPath error:nil];
  [fileManager removeItemAtPath:directoryPath error:nil];

  XCTAssertTrue([fileManager createDirectoryAtPath:databasePath
                       withIntermediateDirectories:YES
                                        attributes:nil
                                             error:nil]);
  XCTAssertTrue([fileManager setAttributes:readOnly ofItemAtPath:directoryPath error:nil]);
  [self addTeardownBlock:^{
    [fileManager setAttributes:writable ofItemAtPath:directoryPath error:nil];
    [fileManager removeItemAtPath:directoryPath error:nil];
  }];

  __block BOOL didAssert = NO;
  [self.testAssertionHandler
      setMethodFailureHandlerForClass:[FIRMessagingRmqManager class]
                              handler:^(id object, NSString *fileName, NSInteger lineNumber) {
                                didAssert = YES;
                              }];

  FIRMessagingRmqManager *manager =
      [[FIRMessagingRmqManager alloc] initWithDatabaseName:databaseName];

  [self waitForDrainDatabaseQueueForRmqManager:manager];

  // The open failure is logged, not asserted.
  XCTAssertFalse(didAssert);

  // Without a database, operations are skipped instead of failing.
  [manager saveSyncMessageWithRmqID:@"unavailable-db" expirationTime:0];
  [manager updateSyncMessageViaAPNSWithRmqID:@"unavailable-db"];
  [manager deleteExpiredOrFinishedSyncMessages];
  XCTAssertNil([manager querySyncMessageWithRmqID:@"unavailable-db"]);
}

#pragma mark - Private Helpers

- (NSString *)createBrokenDatabaseWithName:(NSString *)name {
  NSString *databasePath = [FIRMessagingRmqManager pathForDatabaseWithName:name];
  NSMutableArray *pathComponents = [[databasePath pathComponents] mutableCopy];
  [pathComponents removeLastObject];
  NSString *directoryPath = [NSString pathWithComponents:pathComponents];

  // Create directory if doesn't exist.
  [[NSFileManager defaultManager] createDirectoryAtPath:directoryPath
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
  // Remove the file if exists.
  [[NSFileManager defaultManager] removeItemAtPath:databasePath error:NULL];

  NSData *brokenDBFileContent = [@"not a valid DB" dataUsingEncoding:NSUTF8StringEncoding];
  [brokenDBFileContent writeToFile:databasePath atomically:YES];

  XCTAssertEqualObjects([NSData dataWithContentsOfFile:databasePath], brokenDBFileContent);
  return databasePath;
}

- (void)testSetupRmqManagerDoesNotBlockOnDatabaseQueue {
  // Ensure setUp's rmqManager has finished opening its database before stubbing the class method.
  [self waitForDrainDatabaseQueueForRmqManager:self.rmqManager];

  FIRMessaging *messaging = [[FIRMessaging alloc] initWithAnalytics:nil
                                                       userDefaults:nil
                                                    heartbeatLogger:nil];
  [messaging setupFileManagerSubDirectory];

  // Redirect the "rmq2" database to a test-only file so the test doesn't touch the real database.
  NSString *testDatabasePath = [FIRMessagingRmqManager pathForDatabaseWithName:@"rmq2-setup-test"];
  [[NSFileManager defaultManager] removeItemAtPath:testDatabasePath error:nil];

  dispatch_semaphore_t databaseBlockedSemaphore = dispatch_semaphore_create(0);
  dispatch_semaphore_t databaseEnteredSemaphore = dispatch_semaphore_create(0);
  __block BOOL setupReturnedBeforeDatabaseOpened = NO;
  __block BOOL didObserveSetupReturned = NO;

  id rmqClassMock = OCMClassMock([FIRMessagingRmqManager class]);
  OCMStub([rmqClassMock pathForDatabaseWithName:@"rmq2"])
      .andDo(^(NSInvocation *invocation) {
        dispatch_semaphore_signal(databaseEnteredSemaphore);
        dispatch_semaphore_wait(databaseBlockedSemaphore,
                                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)));
        didObserveSetupReturned = setupReturnedBeforeDatabaseOpened;
      })
      .andReturn(testDatabasePath);

  [messaging setupRmqManager];
  FIRMessagingRmqManager *manager = messaging.rmq2Manager;
  XCTAssertNotNil(manager);

  // Wait until openDatabase has started on _databaseOperationQueue, then unblock it after
  // confirming setupRmqManager returned without blocking the calling thread.
  intptr_t waitResult = dispatch_semaphore_wait(
      databaseEnteredSemaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)));
  XCTAssertEqual(waitResult, 0,
                 @"Timed out waiting for database queue to start opening the database");
  setupReturnedBeforeDatabaseOpened = YES;
  dispatch_semaphore_signal(databaseBlockedSemaphore);

  // Wait for openDatabase to complete before removing the test database. Remove the file directly
  // because -removeDatabase would resolve the real "rmq2" path once mocking stops.
  [self waitForDrainDatabaseQueueForRmqManager:manager];
  [rmqClassMock stopMocking];
  [[NSFileManager defaultManager] removeItemAtPath:testDatabasePath error:nil];

  XCTAssertTrue(didObserveSetupReturned);
}

- (void)testConcurrentInitOnSameDatabaseDoesNotLockOrAssert {
  NSString *databaseName = @"rmq-concurrent-init-test";
  NSString *databasePath = [FIRMessagingRmqManager pathForDatabaseWithName:databaseName];
  [[NSFileManager defaultManager] removeItemAtPath:databasePath error:nil];

  __block BOOL didAssert = NO;
#ifndef FIR_MESSAGING_ASSERTIONS_BLOCKED
  [self.testAssertionHandler
      setMethodFailureHandlerForClass:[FIRMessagingRmqManager class]
                              handler:^(id object, NSString *fileName, NSInteger lineNumber) {
                                didAssert = YES;
                              }];
#endif  // FIR_MESSAGING_ASSERTIONS_BLOCKED

  // Simulate deleting and reconfiguring FirebaseApp rapidly, which creates multiple
  // FIRMessagingRmqManager instances pointing at the same SQLite database before earlier
  // asynchronous openDatabase calls have finished.
  // Wrap in @autoreleasepool so all managers (including autoreleased references like lastObject)
  // deterministically deallocate and enqueue their serialized close before unlinking the file.
  @autoreleasepool {
    NSMutableArray<FIRMessagingRmqManager *> *managers = [NSMutableArray array];
    for (NSInteger i = 0; i < 6; i++) {
      FIRMessagingRmqManager *manager =
          [[FIRMessagingRmqManager alloc] initWithDatabaseName:databaseName];
      [managers addObject:manager];
    }

    for (FIRMessagingRmqManager *manager in managers) {
      [self waitForDrainDatabaseQueueForRmqManager:manager];
    }

    XCTAssertFalse(
        didAssert,
        @"Concurrent FIRMessagingRmqManager init on the same database should not assert.");
    // A failed CREATE TABLE is logged instead of asserted, and unlinks the file via
    // -removeDatabaseOnOperationQueue. The file still being there shows that none failed.
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:databasePath]);

    FIRMessagingRmqManager *lastManager = managers.lastObject;
    NSString *rmqID = @"concurrent-sync-msg";
    int64_t expirationTime = FIRMessagingCurrentTimestampInSeconds() + 60;
    [lastManager saveSyncMessageWithRmqID:rmqID expirationTime:expirationTime];
    FIRMessagingPersistentSyncMessage *saved = [lastManager querySyncMessageWithRmqID:rmqID];
    XCTAssertEqualObjects(saved.rmqID, rmqID);
  }

  // Drain the shared queue so serialized dealloc closes complete before unlinking the file.
  [self waitForDrainDatabaseQueueForRmqManager:self.rmqManager];
  [[NSFileManager defaultManager] removeItemAtPath:databasePath error:nil];
}

- (void)testBrokenDatabaseRemovalDoesNotDeleteSubsequentInstanceDatabase {
  NSString *databaseName = @"broken-then-reopened-db";
  NSString *databasePath = [self createBrokenDatabaseWithName:databaseName];
  XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:databasePath]);

  __block BOOL didAssert = NO;
  [self.testAssertionHandler
      setMethodFailureHandlerForClass:[FIRMessagingRmqManager class]
                              handler:^(id object, NSString *fileName, NSInteger lineNumber) {
                                didAssert = YES;
                              }];

  @autoreleasepool {
    // First manager hits the broken DB and removes it synchronously on the shared queue;
    // second manager is queued immediately behind it and must recreate a valid DB that survives.
    FIRMessagingRmqManager *firstManager =
        [[FIRMessagingRmqManager alloc] initWithDatabaseName:databaseName];
    FIRMessagingRmqManager *secondManager =
        [[FIRMessagingRmqManager alloc] initWithDatabaseName:databaseName];

    [self waitForDrainDatabaseQueueForRmqManager:secondManager];

    // The failing CREATE TABLE is logged, not asserted.
    XCTAssertFalse(didAssert);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:databasePath]);

    // First manager's handle was closed, while second manager's recreated DB works cleanly.
    XCTAssertNil([firstManager querySyncMessageWithRmqID:@"recovered-msg"]);
    int64_t expirationTime = FIRMessagingCurrentTimestampInSeconds() + 60;
    [secondManager saveSyncMessageWithRmqID:@"recovered-msg" expirationTime:expirationTime];
    FIRMessagingPersistentSyncMessage *saved =
        [secondManager querySyncMessageWithRmqID:@"recovered-msg"];
    XCTAssertEqualObjects(saved.rmqID, @"recovered-msg");
  }

  [self waitForDrainDatabaseQueueForRmqManager:self.rmqManager];
  [[NSFileManager defaultManager] removeItemAtPath:databasePath error:nil];
}

@end
