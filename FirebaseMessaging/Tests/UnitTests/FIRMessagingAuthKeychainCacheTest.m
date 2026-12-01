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

// Unit tests for FIRMessagingAuthKeychain's in-memory cache and thread-safety behavior.
//
// This file is kept separate from FIRMessagingAuthKeychainTest.m because that file exercises real
// Security.framework Keychain calls, which require code signing and entitlements and are therefore
// skipped on Mac Catalyst and Swift Package Manager (`#if !TARGET_OS_MACCATALYST &&
// !SWIFT_PACKAGE`). By stubbing FIRMessagingKeychain in memory, the tests here run unconditionally
// across all platforms, including Catalyst, macOS, and SwiftPM (with Thread Sanitizer).

#import <OCMock/OCMock.h>
#import <XCTest/XCTest.h>

#import "FirebaseMessaging/Sources/Token/FIRMessagingAuthKeychain.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingKeychain.h"

@interface FIRMessagingStubKeychain : FIRMessagingKeychain
@property(nonatomic, copy, nullable) id _Nullable (^onItemWithQuery)(NSDictionary *query);
@property(nonatomic, copy, nullable) void (^onRemoveItem)(NSDictionary *query);
// When YES, removes succeed and call their handler on the main queue, like FIRMessagingKeychain.
@property(nonatomic) BOOL callsRemoveHandler;
@end

@implementation FIRMessagingStubKeychain

- (CFTypeRef)itemWithQuery:(NSDictionary *)keychainQuery {
  if (self.onItemWithQuery) {
    id result = self.onItemWithQuery(keychainQuery);
    return result ? CFBridgingRetain(result) : NULL;
  }
  return NULL;
}

- (void)removeItemWithQuery:(NSDictionary *)keychainQuery
                    handler:(void (^)(NSError *error))handler {
  if (self.onRemoveItem) {
    self.onRemoveItem(keychainQuery);
  }
  if (self.callsRemoveHandler && handler) {
    dispatch_async(dispatch_get_main_queue(), ^{
      handler(nil);
    });
  }
}

- (void)addItemWithQuery:(NSDictionary *)keychainQuery handler:(void (^)(NSError *))handler {
}

@end

@interface FIRMessagingAuthKeychainCacheTest : XCTestCase
@end

@implementation FIRMessagingAuthKeychainCacheTest

+ (id)keychainResultForData:(NSData *)data {
#if TARGET_OS_OSX || TARGET_OS_WATCH
  return data;
#else   // TARGET_OS_OSX || TARGET_OS_WATCH
  return @[ @{(__bridge id)kSecValueData : data} ];
#endif  // TARGET_OS_OSX || TARGET_OS_WATCH
}

- (FIRMessagingStubKeychain *)installStubKeychain {
  FIRMessagingStubKeychain *stubKeychain = [[FIRMessagingStubKeychain alloc] init];
  id mockKeychainClass = OCMClassMock([FIRMessagingKeychain class]);
  OCMStub(ClassMethod([mockKeychainClass sharedInstance])).andReturn(stubKeychain);
  [self addTeardownBlock:^{
    [mockKeychainClass stopMocking];
  }];
  return stubKeychain;
}

- (void)testConcurrentCacheAccessDoesNotCrash {
  [self installStubKeychain];

  FIRMessagingAuthKeychain *authKeychain =
      [[FIRMessagingAuthKeychain alloc] initWithIdentifier:@"com.google.iid-concurrency-test"];
  NSData *payload = [@"token-payload" dataUsingEncoding:NSUTF8StringEncoding];
  dispatch_queue_t queue =
      dispatch_queue_create("com.google.fcm.test.keychainCache", DISPATCH_QUEUE_CONCURRENT);
  dispatch_group_t group = dispatch_group_create();

  for (NSInteger t = 0; t < 8; t++) {
    dispatch_group_async(group, queue, ^{
      for (NSInteger i = 0; i < 500; i++) {
        NSString *service = [NSString stringWithFormat:@"service-%ld", (long)(i % 4)];
        NSString *account = [NSString stringWithFormat:@"account-%ld", (long)(i % 3)];
        switch ((t + i) % 6) {
          case 0:
            [authKeychain setCacheData:payload forService:service account:account];
            break;
          case 1:
            (void)[authKeychain dataForService:service account:account];
            break;
          case 2:
            [authKeychain removeItemsMatchingService:service account:account handler:nil];
            break;
          case 3:
            [authKeychain removeItemsMatchingService:kFIRMessagingKeychainWildcardIdentifier
                                             account:kFIRMessagingKeychainWildcardIdentifier
                                             handler:nil];
            break;
          case 4:
            [authKeychain setData:payload forService:service account:account handler:nil];
            break;
          case 5:
            [authKeychain removeItemsMatchingService:service
                                             account:kFIRMessagingKeychainWildcardIdentifier
                                             handler:nil];
            break;
        }
      }
    });
  }

  XCTAssertEqual(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)),
                 0);
}

- (void)testSetDataOverwriteDoesNotExposeTransientEmptyCache {
  NSData *oldData = [@"old-token" dataUsingEncoding:NSUTF8StringEncoding];
  NSData *newData = [@"new-token" dataUsingEncoding:NSUTF8StringEncoding];
  FIRMessagingAuthKeychain *authKeychain =
      [[FIRMessagingAuthKeychain alloc] initWithIdentifier:@"com.google.iid-overwrite-test"];
  [authKeychain setCacheData:oldData forService:@"service" account:@"account"];

  FIRMessagingStubKeychain *stubKeychain = [self installStubKeychain];

  dispatch_semaphore_t readerStarted = dispatch_semaphore_create(0);
  dispatch_semaphore_t readerDone = dispatch_semaphore_create(0);
  __block intptr_t readerStartedResult = -1;
  __block NSData *observedData = nil;
  stubKeychain.onRemoveItem = ^(NSDictionary *query) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      dispatch_semaphore_signal(readerStarted);
      observedData = [authKeychain dataForService:@"service" account:@"account"];
      dispatch_semaphore_signal(readerDone);
    });
    // Wait briefly so the reader contends on the cache lock while setData: is mid-overwrite.
    readerStartedResult =
        dispatch_semaphore_wait(readerStarted, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    usleep(10000);
  };

  [authKeychain setData:newData forService:@"service" account:@"account" handler:nil];

  XCTAssertEqual(readerStartedResult, 0);
  XCTAssertEqual(
      dispatch_semaphore_wait(readerDone, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
  XCTAssertEqualObjects(observedData, newData);
}

- (void)testWildcardRemoveOrdersDeleteBeforeSubsequentCacheMiss {
  FIRMessagingStubKeychain *stubKeychain = [self installStubKeychain];

  NSData *storedData = [@"stored-token" dataUsingEncoding:NSUTF8StringEncoding];
  dispatch_queue_t fakeKeychainQueue =
      dispatch_queue_create("com.google.fcm.test.fakeKeychainQueue", DISPATCH_QUEUE_SERIAL);
  __block NSData *backingData = storedData;

  dispatch_semaphore_t readerStarted = dispatch_semaphore_create(0);
  dispatch_semaphore_t readerDone = dispatch_semaphore_create(0);
  __block intptr_t readerStartedResult = -1;
  __block NSData *observedData = nil;

  FIRMessagingAuthKeychain *authKeychain =
      [[FIRMessagingAuthKeychain alloc] initWithIdentifier:@"com.google.iid-remove-order-test"];
  [authKeychain setCacheData:storedData forService:@"service" account:@"account"];

  stubKeychain.onItemWithQuery = ^id(NSDictionary *query) {
    __block NSData *snapshot = nil;
    dispatch_sync(fakeKeychainQueue, ^{
      snapshot = backingData;
    });
    return snapshot ? [[self class] keychainResultForData:snapshot] : nil;
  };
  stubKeychain.onRemoveItem = ^(NSDictionary *query) {
    // Launch a concurrent reader before enqueuing the delete on the serial queue: because the
    // remove still holds `_cacheLock`, the reader must wait until the delete has been enqueued.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      dispatch_semaphore_signal(readerStarted);
      observedData = [authKeychain dataForService:@"service" account:@"account"];
      dispatch_semaphore_signal(readerDone);
    });
    readerStartedResult =
        dispatch_semaphore_wait(readerStarted, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    usleep(10000);
    dispatch_async(fakeKeychainQueue, ^{
      backingData = nil;
    });
  };

  [authKeychain removeItemsMatchingService:kFIRMessagingKeychainWildcardIdentifier
                                   account:kFIRMessagingKeychainWildcardIdentifier
                                   handler:nil];

  XCTAssertEqual(readerStartedResult, 0);
  XCTAssertEqual(
      dispatch_semaphore_wait(readerDone, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
  XCTAssertNil(observedData);
  XCTAssertNil([authKeychain dataForService:@"service" account:@"account"]);
}

- (void)testWildcardQueryBypassesCache {
  FIRMessagingStubKeychain *stubKeychain = [self installStubKeychain];

  NSData *firstData = [@"first-token" dataUsingEncoding:NSUTF8StringEncoding];
  NSData *secondData = [@"second-token" dataUsingEncoding:NSUTF8StringEncoding];
  __block NSInteger queryCount = 0;
  stubKeychain.onItemWithQuery = ^id(NSDictionary *query) {
    queryCount++;
    NSData *value = (queryCount == 1) ? firstData : secondData;
    return [[self class] keychainResultForData:value];
  };

  FIRMessagingAuthKeychain *authKeychain =
      [[FIRMessagingAuthKeychain alloc] initWithIdentifier:@"com.google.iid-wildcard-test"];

  NSArray<NSData *> *firstResults =
      [authKeychain itemsMatchingService:kFIRMessagingKeychainWildcardIdentifier
                                 account:@"account"];
  NSArray<NSData *> *secondResults =
      [authKeychain itemsMatchingService:kFIRMessagingKeychainWildcardIdentifier
                                 account:@"account"];

  XCTAssertEqual(queryCount, 2);
  XCTAssertEqualObjects(firstResults, @[ firstData ]);
  XCTAssertEqualObjects(secondResults, @[ secondData ]);
}

- (void)testSetDataWithNilOrEmptyDataClearsCachedValue {
  FIRMessagingStubKeychain *stubKeychain = [self installStubKeychain];
  __block NSInteger queryCount = 0;
  stubKeychain.onItemWithQuery = ^id(NSDictionary *query) {
    queryCount++;
    return nil;
  };

  FIRMessagingAuthKeychain *authKeychain =
      [[FIRMessagingAuthKeychain alloc] initWithIdentifier:@"com.google.iid-nil-data-test"];
  NSData *existingData = [@"existing-token" dataUsingEncoding:NSUTF8StringEncoding];

  [authKeychain setCacheData:existingData forService:@"service" account:@"account"];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
  [authKeychain setData:nil forService:@"service" account:@"account" handler:nil];
#pragma clang diagnostic pop
  XCTAssertNil([authKeychain dataForService:@"service" account:@"account"]);

  [authKeychain setCacheData:existingData forService:@"service" account:@"account"];
  [authKeychain setData:[NSData data] forService:@"service" account:@"account" handler:nil];
  XCTAssertNil([authKeychain dataForService:@"service" account:@"account"]);

  // The entry is cached as empty, so reads must not fall through to the keychain.
  XCTAssertEqual(queryCount, 0);
}

- (void)testSetDataWithNilOrEmptyDataCallsHandler {
  FIRMessagingStubKeychain *stubKeychain = [self installStubKeychain];
  stubKeychain.callsRemoveHandler = YES;
  FIRMessagingAuthKeychain *authKeychain =
      [[FIRMessagingAuthKeychain alloc] initWithIdentifier:@"com.google.iid-nil-data-handler-test"];

  XCTestExpectation *nilDataHandlerCalled = [self expectationWithDescription:@"nil data handler"];
  XCTestExpectation *emptyDataHandlerCalled =
      [self expectationWithDescription:@"empty data handler"];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
  [authKeychain setData:nil
             forService:@"service"
                account:@"account"
                handler:^(NSError *error) {
                  XCTAssertNil(error);
                  [nilDataHandlerCalled fulfill];
                }];
#pragma clang diagnostic pop
  [authKeychain setData:[NSData data]
             forService:@"service"
                account:@"account"
                handler:^(NSError *error) {
                  XCTAssertNil(error);
                  [emptyDataHandlerCalled fulfill];
                }];

  [self waitForExpectations:@[ nilDataHandlerCalled, emptyDataHandlerCalled ] timeout:5];
}

- (void)testSetCacheDataWithNilOrEmptyDataKeepsCachedValue {
  FIRMessagingStubKeychain *stubKeychain = [self installStubKeychain];
  __block NSInteger queryCount = 0;
  stubKeychain.onItemWithQuery = ^id(NSDictionary *query) {
    queryCount++;
    return nil;
  };

  FIRMessagingAuthKeychain *authKeychain =
      [[FIRMessagingAuthKeychain alloc] initWithIdentifier:@"com.google.iid-nil-cache-data-test"];
  NSData *existingData = [@"existing-token" dataUsingEncoding:NSUTF8StringEncoding];

  [authKeychain setCacheData:existingData forService:@"service" account:@"account"];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
  [authKeychain setCacheData:nil forService:@"service" account:@"account"];
#pragma clang diagnostic pop
  [authKeychain setCacheData:[NSData data] forService:@"service" account:@"account"];

  XCTAssertEqualObjects([authKeychain dataForService:@"service" account:@"account"], existingData);
  XCTAssertEqual(queryCount, 0);
}

@end
