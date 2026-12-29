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

#import <OCMock/OCMock.h>
#import <XCTest/XCTest.h>

#import <GoogleUtilities/GULUserDefaults.h>
#import "FirebaseCore/Extension/FirebaseCoreInternal.h"
#import "FirebaseInstallations/Source/Library/Private/FirebaseInstallationsInternal.h"
#import "FirebaseMessaging/Sources/FIRMessagingConstants.h"
#import "FirebaseMessaging/Sources/FIRMessagingPubSub.h"
#import "FirebaseMessaging/Sources/FIRMessagingTopicOperation.h"
#import "FirebaseMessaging/Sources/FIRMessagingUtilities.h"
#import "FirebaseMessaging/Sources/FIRMessaging_Private.h"
#import "FirebaseMessaging/Sources/NSError+FIRMessaging.h"
#import "FirebaseMessaging/Sources/Public/FirebaseMessaging/FIRMessaging.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingAPNSInfo.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingAuthService.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingCheckinPreferences.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingCheckinStore.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingFIDRegisterOperation.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingFIDUnregisterOperation.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingTokenInfo.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingTokenManager.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingTokenStore.h"
#import "FirebaseMessaging/Tests/UnitTests/FIRMessagingTestUtilities.h"
#import "Interop/Analytics/Public/FIRAnalyticsInterop.h"
#import "SharedTestUtilities/URLSession/FIRURLSessionOCMockStub.h"

@interface FIRMessagingFIDRegisterOperation (ExposedForTest)
+ (void)resetSharedSession;
@end

@interface FIRMessagingFIDUnregisterOperation (ExposedForTest)
+ (void)resetSharedSession;
@end

@interface FIRInstallationsAuthTokenResult (Tests)
- (instancetype)initWithToken:(NSString *)token expirationDate:(NSDate *)expirationDate;
@end

@interface FIRMessagingTokenManager (ExposedForTest)
@property(nonatomic, readonly, strong) NSOperationQueue *tokenOperations;
@property(nonatomic, readonly) BOOL hasPendingDefaultTokenRequest;
@property(nonatomic, readwrite, strong) FIRMessagingAPNSInfo *currentAPNSInfo;
- (void)deleteAllTokensLocallyWithHandler:(void (^)(NSError *error))handler;
- (void)didDeleteFCMScopedTokensForCheckin:(FIRMessagingCheckinPreferences *)checkin;
- (void)resetCredentialsIfNeeded;
@end

@interface FIRMessagingAuthService (ExposedForMessagingTest)
@property(nonatomic, readwrite, strong) FIRMessagingCheckinStore *checkinStore;
@end

extern NSString *const kFIRMessagingFCMTokenFetchAPNSOption;

@interface FIRMessaging ()

@property(nonatomic, readwrite, strong) NSString *defaultFcmToken;
@property(nonatomic, readwrite, strong) NSData *apnsTokenData;
@property(nonatomic, readwrite, strong) FIRInstallations *installations;
@property(nonatomic, readwrite, strong) FIRMessagingTokenManager *tokenManager;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
- (instancetype)initWithAnalytics:(nullable id<FIRAnalyticsInterop>)analytics
                     userDefaults:(GULUserDefaults *)defaults
                  heartbeatLogger:(nullable FIRHeartbeatLogger *)heartbeatLogger;
#pragma clang diagnostic pop

// Expose autoInitEnabled static method for IID.
+ (BOOL)isAutoInitEnabledWithUserDefaults:(NSUserDefaults *)userDefaults;

// Direct Channel Methods
- (void)updateAutomaticClientConnection;
- (BOOL)shouldBeConnectedAutomatically;
- (void)configureMessagingWithOptions:(FIROptions *)options;

- (void)retrieveTokenOrFidForSenderID:(nonnull NSString *)senderID
                           completion:(nullable void (^)(NSString *_Nullable token,
                                                         NSError *_Nullable error))completion;
- (void)handleInstallationIDDidChangeNotification:(NSNotification *)notification;
@end

@interface FIRMessagingTest : XCTestCase

@property(nonatomic, readonly, strong) FIRMessaging *messaging;
@property(nonatomic, readwrite, strong) id mockMessaging;
@property(nonatomic, readwrite, strong) id mockInstanceID;
@property(nonatomic, readwrite, strong) id mockFirebaseApp;
@property(nonatomic, readwrite, strong) id mockTokenManager;
@property(nonatomic, strong) FIRMessagingTestUtilities *testUtil;
@property(nonatomic, readwrite, strong) id urlSessionMock;
@property(nonatomic, readwrite, strong) id bundleMock;

@end

@implementation FIRMessagingTest

- (void)clearPendingTopicSubscriptions {
  [[GULUserDefaults standardUserDefaults]
      removeObjectForKey:@"com.firebase.messaging.pending-subscriptions"];
}

- (void)setUp {
  [super setUp];
  [self clearPendingTopicSubscriptions];
  [FIRMessagingFIDRegisterOperation resetSharedSession];
  [FIRMessagingFIDUnregisterOperation resetSharedSession];

  // Create the messaging instance with all the necessary dependencies.
  NSUserDefaults *defaults =
      [[NSUserDefaults alloc] initWithSuiteName:kFIRMessagingDefaultsTestDomain];
  _testUtil = [[FIRMessagingTestUtilities alloc] initWithUserDefaults:defaults withRMQManager:NO];
  _mockMessaging = _testUtil.mockMessaging;
  _messaging = _testUtil.messaging;
  _mockTokenManager = _testUtil.mockTokenManager;

  _mockFirebaseApp = OCMClassMock([FIRApp class]);
  OCMStub([_mockFirebaseApp defaultApp]).andReturn(_mockFirebaseApp);
  [[NSUserDefaults standardUserDefaults]
      removePersistentDomainForName:[NSBundle mainBundle].bundleIdentifier];
}

- (void)tearDown {
  [_testUtil cleanupAfterTest:self];
  [_mockFirebaseApp stopMocking];
  [self.urlSessionMock stopMocking];
  self.urlSessionMock = nil;
  [self.bundleMock stopMocking];
  self.bundleMock = nil;
  _messaging = nil;
  [self clearPendingTopicSubscriptions];
  [[[NSUserDefaults alloc] initWithSuiteName:kFIRMessagingDefaultsTestDomain]
      removePersistentDomainForName:kFIRMessagingDefaultsTestDomain];
  [FIRMessagingFIDRegisterOperation resetSharedSession];
  [FIRMessagingFIDUnregisterOperation resetSharedSession];
  [super tearDown];
}

- (void)testAutoInitEnableFlag {
  // Should read from Info.plist
  XCTAssertFalse(_messaging.isAutoInitEnabled);

  // Now set the flag should overwrite Info.plist value.
  _messaging.autoInitEnabled = YES;
  XCTAssertTrue(_messaging.isAutoInitEnabled);
}

- (void)testAutoInitEnableFlagOverrideGlobalTrue {
  OCMStub([_mockFirebaseApp isDataCollectionDefaultEnabled]).andReturn(YES);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(nil);
  XCTAssertTrue(self.messaging.isAutoInitEnabled);

  self.messaging.autoInitEnabled = NO;
  XCTAssertFalse(self.messaging.isAutoInitEnabled);
}

- (void)testAutoInitEnableFlagOverrideGlobalFalse {
  OCMStub([_mockFirebaseApp isDataCollectionDefaultEnabled]).andReturn(YES);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(nil);
  XCTAssertTrue(self.messaging.isAutoInitEnabled);

  self.messaging.autoInitEnabled = NO;
  XCTAssertFalse(self.messaging.isAutoInitEnabled);
}

- (void)testAutoInitEnableGlobalDefaultTrue {
  OCMStub([_mockFirebaseApp isDataCollectionDefaultEnabled]).andReturn(YES);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(nil);

  XCTAssertTrue(self.messaging.isAutoInitEnabled);
}

- (void)testAutoInitEnableGlobalDefaultFalse {
  OCMStub([_mockFirebaseApp isDataCollectionDefaultEnabled]).andReturn(NO);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(nil);

  XCTAssertFalse(self.messaging.isAutoInitEnabled);
}

- (void)testAutoInitEnabledMatchesStaticMethod {
  // Flag is set to YES in user defaults.
  NSUserDefaults *defaults = self.messaging.messagingUserDefaults;
  [defaults setObject:@YES forKey:kFIRMessagingUserDefaultsKeyAutoInitEnabled];

  XCTAssertTrue(self.messaging.isAutoInitEnabled);
  XCTAssertEqual(self.messaging.isAutoInitEnabled,
                 [FIRMessaging isAutoInitEnabledWithUserDefaults:defaults]);
}

- (void)testAutoInitDisabledMatchesStaticMethod {
  // Flag is set to NO in user defaults.
  NSUserDefaults *defaults = self.messaging.messagingUserDefaults;
  [defaults setObject:@NO forKey:kFIRMessagingUserDefaultsKeyAutoInitEnabled];

  XCTAssertFalse(self.messaging.isAutoInitEnabled);
  XCTAssertEqual(self.messaging.isAutoInitEnabled,
                 [FIRMessaging isAutoInitEnabledWithUserDefaults:defaults]);
}

#pragma mark - FCM Token Fetching and Deleting
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

- (void)setFakeAPNSToken {
  NSData *apnsToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  self.messaging.apnsTokenData = apnsToken;
  self.messaging.tokenManager.currentAPNSInfo =
      [[FIRMessagingAPNSInfo alloc] initWithDeviceToken:apnsToken isSandbox:YES];
  XCTAssertNotNil(self.messaging.tokenManager.currentAPNSInfo.deviceToken);
}

- (void)cacheDefaultV4Token:(NSString *)token {
  FIRMessagingTokenInfo *cachedTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:token
                                                   appVersion:@"1.0"
                                                firebaseAppID:@"app-id"
                                                    tokenType:@"V4"];
  FIRMessagingTokenStore *tokenStore = [self.messaging.tokenManager valueForKey:@"_tokenStore"];
  [tokenStore saveTokenInfo:cachedTokenInfo handler:nil];
}

- (void)assertFCMTokenReturnsNilWithoutRegistering {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);
  XCTAssertFalse(self.messaging.isAutoInitEnabled);

  [self setFakeAPNSToken];
  [self.messaging.tokenManager deleteAllTokensLocallyWithHandler:nil];
  [self.messaging.tokenManager setValue:nil forKey:@"defaultFCMToken"];

  id mockAuthService = OCMPartialMock(self.messaging.tokenManager.authService);
  [self addTeardownBlock:^{
    [mockAuthService stopMocking];
  }];

  OCMReject([mockAuthService fetchCheckinInfoWithHandler:OCMOCK_ANY]);
  OCMReject([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:OCMOCK_ANY]);
  OCMReject([self.mockTokenManager tokenWithAuthorizedEntity:OCMOCK_ANY
                                                       scope:OCMOCK_ANY
                                                     options:OCMOCK_ANY
                                                     handler:OCMOCK_ANY]);
  OCMReject([self.mockTokenManager fetchNewTokenWithAuthorizedEntity:OCMOCK_ANY
                                                               scope:OCMOCK_ANY
                                                          instanceID:OCMOCK_ANY
                                                             options:OCMOCK_ANY
                                                             handler:OCMOCK_ANY]);

  XCTAssertNil(self.messaging.FCMToken);
  XCTAssertEqual(self.messaging.tokenManager.tokenOperations.operationCount, 0);
  OCMVerifyAll(mockAuthService);
  OCMVerifyAll(self.testUtil.mockInstallations);
  OCMVerifyAll(self.mockTokenManager);
}

- (void)testFCMTokenReturnsNilWithoutRegisteringWhenAutoInitDisabled {
  self.messaging.autoInitEnabled = NO;
  [self assertFCMTokenReturnsNilWithoutRegistering];
}

- (void)testFCMTokenReturnsNilWithoutRegisteringWhenAutoInitDisabledViaInfoPlist {
  [self.messaging.messagingUserDefaults
      removeObjectForKey:kFIRMessagingUserDefaultsKeyAutoInitEnabled];
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(@NO);
  [self assertFCMTokenReturnsNilWithoutRegistering];
}

- (void)testFCMTokenReturnsNilWithoutRegisteringWhenDataCollectionDisabled {
  [self.messaging.messagingUserDefaults
      removeObjectForKey:kFIRMessagingUserDefaultsKeyAutoInitEnabled];
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(nil);
  OCMStub([self.mockFirebaseApp isDataCollectionDefaultEnabled]).andReturn(NO);
  [self assertFCMTokenReturnsNilWithoutRegistering];
}

- (void)testFCMTokenReturnsNilWithoutRegisteringAfterDeleteDataWhenAutoInitDisabled {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);
  self.messaging.autoInitEnabled = NO;
  [self setFakeAPNSToken];
  [self cacheDefaultV4Token:@"cached-v4-token"];
  [self.messaging.tokenManager setValue:@"cached-v4-token" forKey:@"defaultFCMToken"];
  XCTAssertEqualObjects(self.messaging.FCMToken, @"cached-v4-token");

  id mockAuthService = OCMPartialMock(self.messaging.tokenManager.authService);
  [self addTeardownBlock:^{
    [mockAuthService stopMocking];
  }];
  OCMStub([mockAuthService checkinPreferences]).andReturn(nil);
  OCMStub([mockAuthService resetCheckinWithHandler:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained void (^resetHandler)(NSError *error) = nil;
    [invocation getArgument:&resetHandler atIndex:2];
    if (resetHandler) {
      resetHandler(nil);
    }
  });

  __block NSInteger installationIDCallCount = 0;
  OCMStub(
      [(FIRInstallations *)self.testUtil.mockInstallations installationIDWithCompletion:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        installationIDCallCount += 1;
        __unsafe_unretained FIRInstallationsIDHandler handler = nil;
        [invocation getArgument:&handler atIndex:2];
        if (handler) {
          handler(@"fake-fid", nil);
        }
      });

  XCTestExpectation *deleteExpectation =
      [self expectationWithDescription:@"deleteDataWithCompletion finished"];
  [self.messaging deleteDataWithCompletion:^(NSError *_Nullable error) {
    XCTAssertNil(error);
    [deleteExpectation fulfill];
  }];
  [self waitForExpectations:@[ deleteExpectation ] timeout:5.0];

  NSInteger callsDuringDelete = installationIDCallCount;
  OCMReject([mockAuthService fetchCheckinInfoWithHandler:OCMOCK_ANY]);
  OCMReject([self.mockTokenManager tokenWithAuthorizedEntity:OCMOCK_ANY
                                                       scope:OCMOCK_ANY
                                                     options:OCMOCK_ANY
                                                     handler:OCMOCK_ANY]);
  OCMReject([self.mockTokenManager fetchNewTokenWithAuthorizedEntity:OCMOCK_ANY
                                                               scope:OCMOCK_ANY
                                                          instanceID:OCMOCK_ANY
                                                             options:OCMOCK_ANY
                                                             handler:OCMOCK_ANY]);

  XCTAssertNil(self.messaging.FCMToken);
  XCTAssertEqual(installationIDCallCount, callsDuringDelete);
  XCTAssertEqual(self.messaging.tokenManager.tokenOperations.operationCount, 0);
  OCMVerifyAll(mockAuthService);
  OCMVerifyAll(self.mockTokenManager);
}

- (void)testFCMTokenReturnsCachedTokenWithoutNetworkRefreshWhenAutoInitDisabled {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);
  self.messaging.autoInitEnabled = NO;
  [self setFakeAPNSToken];
  [self cacheDefaultV4Token:@"cached-v4-token"];
  [self.messaging.tokenManager setValue:nil forKey:@"defaultFCMToken"];

  id mockAuthService = OCMPartialMock(self.messaging.tokenManager.authService);
  [self addTeardownBlock:^{
    [mockAuthService stopMocking];
  }];

  OCMReject([mockAuthService fetchCheckinInfoWithHandler:OCMOCK_ANY]);
  OCMReject([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:OCMOCK_ANY]);
  OCMReject([self.mockTokenManager tokenWithAuthorizedEntity:OCMOCK_ANY
                                                       scope:OCMOCK_ANY
                                                     options:OCMOCK_ANY
                                                     handler:OCMOCK_ANY]);
  OCMReject([self.mockTokenManager fetchNewTokenWithAuthorizedEntity:OCMOCK_ANY
                                                               scope:OCMOCK_ANY
                                                          instanceID:OCMOCK_ANY
                                                             options:OCMOCK_ANY
                                                             handler:OCMOCK_ANY]);

  XCTAssertEqualObjects(self.messaging.FCMToken, @"cached-v4-token");

  [self.messaging.tokenManager setValue:@"cached-memory-token" forKey:@"defaultFCMToken"];
  XCTAssertEqualObjects(self.messaging.FCMToken, @"cached-memory-token");

  XCTAssertEqual(self.messaging.tokenManager.tokenOperations.operationCount, 0);
  OCMVerifyAll(mockAuthService);
  OCMVerifyAll(self.testUtil.mockInstallations);
  OCMVerifyAll(self.mockTokenManager);
}

- (void)testFCMTokenRequestsNewTokenWhenAutoInitEnabled {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);
  [self.messaging.messagingUserDefaults setObject:@YES
                                           forKey:kFIRMessagingUserDefaultsKeyAutoInitEnabled];
  XCTAssertTrue(self.messaging.isAutoInitEnabled);

  [self setFakeAPNSToken];
  [self.messaging.tokenManager deleteAllTokensLocallyWithHandler:nil];
  [self.messaging.tokenManager setValue:nil forKey:@"defaultFCMToken"];

  OCMExpect([self.mockTokenManager tokenWithAuthorizedEntity:@"123456789123"
                                                       scope:kFIRMessagingDefaultTokenScope
                                                     options:OCMOCK_ANY
                                                     handler:OCMOCK_ANY])
      .andDo(nil);

  XCTAssertNil(self.messaging.FCMToken);
  OCMVerifyAll(self.mockTokenManager);
}

- (void)testFCMTokenReturnsCachedTokenWithoutRequestingWhenAutoInitEnabled {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);
  [self.messaging.messagingUserDefaults setObject:@YES
                                           forKey:kFIRMessagingUserDefaultsKeyAutoInitEnabled];
  [self cacheDefaultV4Token:@"cached-v4-token"];
  [self.messaging.tokenManager setValue:nil forKey:@"defaultFCMToken"];

  OCMReject([self.mockTokenManager tokenWithAuthorizedEntity:OCMOCK_ANY
                                                       scope:OCMOCK_ANY
                                                     options:OCMOCK_ANY
                                                     handler:OCMOCK_ANY]);

  XCTAssertEqualObjects(self.messaging.FCMToken, @"cached-v4-token");
  OCMVerifyAll(self.mockTokenManager);
}

// TODO(chliang) mock tokenManager
- (void)x_testAPNSTokenIncludedInOptionsIfAvailableDuringTokenFetch {
  self.messaging.apnsTokenData =
      [@"PRETENDING_TO_BE_A_DEVICE_TOKEN" dataUsingEncoding:NSUTF8StringEncoding];
  XCTestExpectation *expectation =
      [self expectationWithDescription:@"Included APNS Token data in options dict."];
  // Inspect the 'options' dictionary to tell whether our expectation was fulfilled
  [[[self.mockInstanceID stub] andDo:^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *options;
    [invocation getArgument:&options atIndex:4];
    if (options[@"apns_token"] != nil) {
      [expectation fulfill];
    }
  }] tokenWithAuthorizedEntity:OCMOCK_ANY scope:OCMOCK_ANY options:OCMOCK_ANY handler:OCMOCK_ANY];
  [self.messaging
      retrieveFCMTokenForSenderID:@"123456"
                       completion:^(NSString *_Nullable FCMToken, NSError *_Nullable error){
                       }];
  [self waitForExpectationsWithTimeout:0.1 handler:nil];
}

- (void)x_testAPNSTokenNotIncludedIfUnavailableDuringTokenFetch {
  XCTestExpectation *expectation =
      [self expectationWithDescription:@"Included APNS Token data not included in options dict."];
  // Inspect the 'options' dictionary to tell whether our expectation was fulfilled
  [[[self.mockInstanceID stub] andDo:^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *options;
    [invocation getArgument:&options atIndex:4];
    if (options[@"apns_token"] == nil) {
      [expectation fulfill];
    }
  }] tokenWithAuthorizedEntity:OCMOCK_ANY scope:OCMOCK_ANY options:OCMOCK_ANY handler:OCMOCK_ANY];
  [self.messaging
      retrieveFCMTokenForSenderID:@"123456"
                       completion:^(NSString *_Nullable FCMToken, NSError *_Nullable error){
                       }];
  [self waitForExpectationsWithTimeout:0.1 handler:nil];
}

- (void)testReturnsErrorWhenFetchingTokenWithoutSenderID {
  XCTestExpectation *expectation =
      [self expectationWithDescription:@"Returned an error fetching token without Sender ID"];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
  [self.messaging
      retrieveFCMTokenForSenderID:nil
                       completion:^(NSString *_Nullable FCMToken, NSError *_Nullable error) {
                         if (error != nil) {
                           [expectation fulfill];
                         }
                       }];
#pragma clang diagnostic pop
  [self waitForExpectationsWithTimeout:0.1 handler:nil];
}

- (void)testReturnsErrorWhenFetchingTokenWithoutAPNSToken {
  XCTestExpectation *expectation =
      [self expectationWithDescription:@"Returned an error fetching token without APNS Token"];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
  [self.messaging
      retrieveFCMTokenForSenderID:@"12345"
                       completion:^(NSString *_Nullable FCMToken, NSError *_Nullable error) {
                         if (error != nil) {
                           [expectation fulfill];
                         }
                       }];
#pragma clang diagnostic pop
  [self waitForExpectationsWithTimeout:0.1 handler:nil];
}

- (void)testReturnsErrorWhenFetchingTokenWithEmptySenderID {
  XCTestExpectation *expectation =
      [self expectationWithDescription:@"Returned an error fetching token with empty Sender ID"];
  [self.messaging
      retrieveFCMTokenForSenderID:@""
                       completion:^(NSString *_Nullable FCMToken, NSError *_Nullable error) {
                         if (error != nil) {
                           [expectation fulfill];
                         }
                       }];
  [self waitForExpectationsWithTimeout:0.1 handler:nil];
}

- (void)testReturnsErrorWhenDeletingTokenWithoutSenderID {
  XCTestExpectation *expectation =
      [self expectationWithDescription:@"Returned an error deleting token without Sender ID"];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
  [self.messaging deleteFCMTokenForSenderID:nil
                                 completion:^(NSError *_Nullable error) {
                                   if (error != nil) {
                                     [expectation fulfill];
                                   }
                                 }];
#pragma clang diagnostic pop
  [self waitForExpectationsWithTimeout:0.1 handler:nil];
}

- (void)testReturnsErrorWhenDeletingTokenWithEmptySenderID {
  XCTestExpectation *expectation =
      [self expectationWithDescription:@"Returned an error deleting token with empty Sender ID"];
  [self.messaging deleteFCMTokenForSenderID:@""
                                 completion:^(NSError *_Nullable error) {
                                   if (error != nil) {
                                     [expectation fulfill];
                                   }
                                 }];
  [self waitForExpectationsWithTimeout:0.1 handler:nil];
}

- (void)testDeleteFCMTokenWithNilCompletionOnInstallationIDError {
  NSError *installationsError = [NSError errorWithDomain:@"com.firebase.test" code:1 userInfo:nil];
  id installationIDArg = [OCMArg invokeBlockWithArgs:[NSNull null], installationsError, nil];
  OCMStub([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:installationIDArg]);

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
  [self.messaging deleteFCMTokenForSenderID:@"123456789123" completion:nil];
#pragma clang diagnostic pop
}

- (void)testDeleteFCMTokenWhenMessagingDeallocatedReportsInternalError {
  __block FIRInstallationsIDHandler installationIDHandler = nil;
  OCMStub([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:[OCMArg checkWithBlock:^BOOL(id handler) {
        installationIDHandler = [handler copy];
        return YES;
      }]]);

  XCTestExpectation *expectation =
      [self expectationWithDescription:@"Completion called with internal error"];
  __block NSError *receivedError = nil;
  __weak FIRMessaging *weakMessaging = nil;
  @autoreleasepool {
    GULUserDefaults *defaults =
        [[GULUserDefaults alloc] initWithSuiteName:kFIRMessagingDefaultsTestDomain];
    FIRMessaging *messaging = [[FIRMessaging alloc] initWithAnalytics:nil
                                                         userDefaults:defaults
                                                      heartbeatLogger:nil];
    messaging.installations = self.testUtil.mockInstallations;
    weakMessaging = messaging;
    [messaging deleteFCMTokenForSenderID:@"123456789123"
                              completion:^(NSError *_Nullable error) {
                                receivedError = error;
                                [expectation fulfill];
                              }];
    messaging = nil;
  }

  XCTAssertNil(weakMessaging);
  XCTAssertNotNil(installationIDHandler);
  installationIDHandler(@"fake-fid", nil);

  [self waitForExpectations:@[ expectation ] timeout:5.0];
  XCTAssertEqualObjects(receivedError.domain, FIRMessagingErrorDomain);
  XCTAssertEqual(receivedError.code, kFIRMessagingErrorCodeInternal);
}
#pragma clang diagnostic pop

- (void)setupV1RegistrationHttpCallWithMethod:(NSString *)httpMethod
                                 responseBody:(NSData *)responseBody
                       requestValidationBlock:(BOOL (^)(NSURLRequest *))requestValidationBlock {
  // Setup installation ID.
  id installationIDArg = [OCMArg invokeBlockWithArgs:@"fake-fid", [NSNull null], nil];
  OCMStub([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:installationIDArg]);

  // Setup FIS auth token.
  FIRInstallationsAuthTokenResult *mockAuthTokenResult =
      [[FIRInstallationsAuthTokenResult alloc] initWithToken:@"fis-auth-token"
                                              expirationDate:[NSDate distantFuture]];
  id authTokenArg = [OCMArg invokeBlockWithArgs:mockAuthTokenResult, [NSNull null], nil];
  OCMStub(
      [(FIRInstallations *)self.testUtil.mockInstallations authTokenWithCompletion:authTokenArg]);

  self.urlSessionMock = OCMClassMock([NSURLSession class]);
  OCMStub(ClassMethod([self.urlSessionMock sessionWithConfiguration:[OCMArg any]]))
      .andReturn(self.urlSessionMock);

  // Setup the HTTP response.
  NSHTTPURLResponse *response =
      [[NSHTTPURLResponse alloc] initWithURL:[NSURL URLWithString:@"https://example.com"]
                                  statusCode:200
                                 HTTPVersion:@"HTTP/1.1"
                                headerFields:nil];

  id mockDataTask =
      [FIRURLSessionOCMockStub stubURLSessionDataTaskWithResponse:response
                                                             body:responseBody
                                                            error:nil
                                                   URLSessionMock:self.urlSessionMock
                                           requestValidationBlock:requestValidationBlock];
  OCMStub([mockDataTask setTaskDescription:OCMOCK_ANY]);
}

- (void)testRegisterNotifiesDelegateWhenInstallationIdEnabled {
  // FirebaseMessaging.isInstallationIdEnabled should return YES.
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions projectID]).andReturn(@"test-project-id");
  OCMStub([mockOptions APIKey]).andReturn(@"test-api-key");
  OCMStub([mockOptions bundleID]).andReturn(@"com.google.FirebaseMessagingTest");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  [self.messaging.tokenManager setValue:@"123456789123" forKey:@"fcmSenderID"];
  [self.messaging.tokenManager deleteAllTokensLocallyWithHandler:nil];
  [self.messaging.tokenManager setValue:nil forKey:@"defaultFCMToken"];

  // Setup APNs token.
  self.messaging.apnsTokenData = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  FIRMessagingAPNSInfo *mockAPNSInfo =
      [[FIRMessagingAPNSInfo alloc] initWithDeviceToken:self.messaging.apnsTokenData isSandbox:YES];
  [self.messaging.tokenManager setValue:mockAPNSInfo forKey:@"currentAPNSInfo"];

  NSData *responseBody = [@"{\"name\":\"projects/test-project-id/registrations/fake-fid\"}"
      dataUsingEncoding:NSUTF8StringEncoding];
  [self
      setupV1RegistrationHttpCallWithMethod:@"POST"
                               responseBody:responseBody
                     requestValidationBlock:^BOOL(NSURLRequest *_Nonnull sentRequest) {
                       // Assert the HTTP request is correct.
                       XCTAssertEqualObjects(sentRequest.URL.absoluteString,
                                             @"https://fcmregistrations.googleapis.com/v1/projects/"
                                             @"test-project-id/registrations");
                       XCTAssertEqualObjects(sentRequest.HTTPMethod, @"POST");
                       XCTAssertEqualObjects(sentRequest.allHTTPHeaderFields[@"X-Goog-Api-Key"],
                                             @"test-api-key");
                       XCTAssertEqualObjects(
                           sentRequest.allHTTPHeaderFields[@"X-Goog-Firebase-Installations-Auth"],
                           @"fis-auth-token");
                       NSDictionary *body =
                           [NSJSONSerialization JSONObjectWithData:sentRequest.HTTPBody
                                                           options:0
                                                             error:nil];
                       XCTAssertNotNil(body[@"ios"]);
                       XCTAssertEqualObjects(
                           body[@"ios"][@"apns_token"],
                           FIRMessagingStringForAPNSDeviceToken(self.messaging.apnsTokenData));
                       return YES;
                     }];

  // Setup message delegate.
  id mockDelegate = OCMProtocolMock(@protocol(FIRMessagingDelegate));
  self.messaging.delegate = mockDelegate;

  XCTestExpectation *delegateExpectation =
      [self expectationWithDescription:@"Delegate received registration notification."];
  OCMStub([mockDelegate messaging:OCMOCK_ANY didReceiveRegistration:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        __unsafe_unretained NSString *installationId;
        [invocation getArgument:&installationId atIndex:3];
        XCTAssertEqualObjects(installationId, @"fake-fid");
        [delegateExpectation fulfill];
      });

  XCTestExpectation *completionExpectation =
      [self expectationWithDescription:@"Register completion called."];
  [self.messaging registerWithCompletion:^(NSError *error) {
    XCTAssertNil(error);
    [completionExpectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:30.0 handler:nil];
}

- (void)testRegisterNotifiesDelegateWhenCachedFidExists {
  // FirebaseMessaging.isInstallationIdEnabled should return YES.
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  [self.messaging.tokenManager setValue:@"123456789123" forKey:@"fcmSenderID"];
  FIRMessagingTokenInfo *cachedTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"fake-cached-fid"
                                                   appVersion:@"1.0"
                                                firebaseAppID:@"app-id"
                                                    tokenType:@"FID"];
  OCMStub([self.mockTokenManager
              cachedTokenInfoWithAuthorizedEntity:@"123456789123"
                                            scope:kFIRMessagingDefaultTokenScope])
      .andReturn(cachedTokenInfo);
  OCMStub([self.mockTokenManager defaultFCMToken]).andReturn(@"fake-cached-fid");

  // Setup message delegate.
  id mockDelegate = OCMProtocolMock(@protocol(FIRMessagingDelegate));
  self.messaging.delegate = mockDelegate;

  XCTestExpectation *delegateExpectation =
      [self expectationWithDescription:@"Delegate received registration notification."];
  OCMStub([mockDelegate messaging:OCMOCK_ANY didReceiveRegistration:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        __unsafe_unretained NSString *installationId;
        [invocation getArgument:&installationId atIndex:3];
        XCTAssertEqualObjects(installationId, @"fake-cached-fid");
        [delegateExpectation fulfill];
      });

  XCTestExpectation *completionExpectation =
      [self expectationWithDescription:@"Register completion called."];
  [self.messaging registerWithCompletion:^(NSError *error) {
    XCTAssertNil(error);
    [completionExpectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:30.0 handler:nil];
}

- (void)testRegisterCallsRetrieveTokenOrFidWhenCachedTokenIsNotFid {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  [self.messaging.tokenManager setValue:@"123456789123" forKey:@"fcmSenderID"];

  FIRMessagingTokenInfo *cachedTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"old-v4-token"
                                                   appVersion:@"1.0"
                                                firebaseAppID:@"app-id"
                                                    tokenType:@"V4"];
  OCMStub([self.mockTokenManager
              cachedTokenInfoWithAuthorizedEntity:@"123456789123"
                                            scope:kFIRMessagingDefaultTokenScope])
      .andReturn(cachedTokenInfo);

  // retrieveTokenOrFidForSenderID should be called because the cached token is not "FID".
  XCTestExpectation *retrieveExpectation =
      [self expectationWithDescription:@"retrieveTokenOrFidForSenderID should be called"];
  [[[self.mockMessaging expect] andDo:^(NSInvocation *invocation) {
    [retrieveExpectation fulfill];
  }] retrieveTokenOrFidForSenderID:@"123456789123" completion:OCMOCK_ANY];

  [self.messaging registerWithCompletion:^(NSError *error){
  }];

  [self waitForExpectationsWithTimeout:30.0 handler:nil];
}

- (void)testRegisterWithCompletionFailsWhenInstallationIdDisabled {
  // FirebaseMessaging.isInstallationIdEnabled should return NO.
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);

  XCTestExpectation *completionExpectation =
      [self expectationWithDescription:@"Register completion called."];
  [self.messaging registerWithCompletion:^(NSError *error) {
    XCTAssertNotNil(error);
    XCTAssertEqual(error.code, kFIRMessagingErrorCodeInvalidRequest);
    [completionExpectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:30.0 handler:nil];
}

- (void)testRegisterWithCompletionFailsWhenSenderIDMissing {
  // FirebaseMessaging.isInstallationIdEnabled should return YES.
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(nil);
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  XCTestExpectation *completionExpectation =
      [self expectationWithDescription:@"Register completion called."];
  [self.messaging registerWithCompletion:^(NSError *error) {
    XCTAssertNotNil(error);
    XCTAssertEqual(error.code, kFIRMessagingErrorCodeMissingAuthorizedEntity);
    [completionExpectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:30.0 handler:nil];
}

- (void)testUnregisterNotifiesDelegateWhenInstallationIdEnabled {
  // FirebaseMessaging.isInstallationIdEnabled should return YES.
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions projectID]).andReturn(@"test-project-id");
  OCMStub([mockOptions APIKey]).andReturn(@"test-api-key");
  OCMStub([mockOptions bundleID]).andReturn(@"com.google.FirebaseMessagingTest");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  [self
      setupV1RegistrationHttpCallWithMethod:@"DELETE"
                               responseBody:nil
                     requestValidationBlock:^BOOL(NSURLRequest *_Nonnull sentRequest) {
                       // Assert the HTTP request is correct.
                       XCTAssertEqualObjects(sentRequest.URL.absoluteString,
                                             @"https://fcmregistrations.googleapis.com/v1/projects/"
                                             @"test-project-id/registrations/fake-fid");
                       XCTAssertEqualObjects(sentRequest.HTTPMethod, @"DELETE");
                       XCTAssertEqualObjects(sentRequest.allHTTPHeaderFields[@"X-Goog-Api-Key"],
                                             @"test-api-key");
                       XCTAssertEqualObjects(
                           sentRequest.allHTTPHeaderFields[@"X-Goog-Firebase-Installations-Auth"],
                           @"fis-auth-token");
                       return YES;
                     }];

  // Setup message delegate.
  id mockDelegate = OCMProtocolMock(@protocol(FIRMessagingDelegate));
  self.messaging.delegate = mockDelegate;

  XCTestExpectation *delegateExpectation =
      [self expectationWithDescription:@"Delegate received unregister notification."];
  OCMStub([mockDelegate messaging:OCMOCK_ANY didUnregister:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        __unsafe_unretained NSString *installationId;
        [invocation getArgument:&installationId atIndex:3];
        XCTAssertEqualObjects(installationId, @"fake-fid");
        [delegateExpectation fulfill];
      });

  XCTestExpectation *completionExpectation =
      [self expectationWithDescription:@"Unregister completion called."];
  [self.messaging unregisterWithCompletion:^(NSError *error) {
    XCTAssertNil(error);
    [completionExpectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:30.0 handler:nil];
}

- (void)testUnregisterWithCompletionFailsWhenInstallationIdDisabled {
  // FirebaseMessaging.isInstallationIdEnabled should return NO.
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);

  XCTestExpectation *completionExpectation =
      [self expectationWithDescription:@"Unregister completion called."];
  [self.messaging unregisterWithCompletion:^(NSError *error) {
    XCTAssertNotNil(error);
    XCTAssertEqual(error.code, kFIRMessagingErrorCodeInvalidRequest);
    [completionExpectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:30.0 handler:nil];
}

- (void)testUnregisterWithCompletionFailsWhenSenderIDMissing {
  // FirebaseMessaging.isInstallationIdEnabled should return YES.
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(nil);
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  XCTestExpectation *completionExpectation =
      [self expectationWithDescription:@"Unregister completion called."];
  [self.messaging unregisterWithCompletion:^(NSError *error) {
    XCTAssertNotNil(error);
    XCTAssertEqual(error.code, kFIRMessagingErrorCodeMissingAuthorizedEntity);
    [completionExpectation fulfill];
  }];

  [self waitForExpectationsWithTimeout:30.0 handler:nil];
}

- (void)testAppStartNotifiesDelegateWhenBothAutoInitAndInstallationIdEnabled {
  // Both isInstallationIdEnabled and autoInitEnabled are YES.
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);
  OCMStub([self.mockMessaging isAutoInitEnabled]).andReturn(YES);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions projectID]).andReturn(@"test-project-id");
  OCMStub([mockOptions APIKey]).andReturn(@"test-api-key");
  OCMStub([mockOptions bundleID]).andReturn(@"com.google.FirebaseMessagingTest");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  NSData *responseBody = [@"{\"name\":\"projects/test-project-id/registrations/fake-fid\"}"
      dataUsingEncoding:NSUTF8StringEncoding];
  [self setupV1RegistrationHttpCallWithMethod:@"POST"
                                 responseBody:responseBody
                       requestValidationBlock:^BOOL(NSURLRequest *_Nonnull sentRequest) {
                         return YES;
                       }];

  // Setup message delegate.
  id mockDelegate = OCMProtocolMock(@protocol(FIRMessagingDelegate));
  self.messaging.delegate = mockDelegate;

  XCTestExpectation *expectation = [self
      expectationWithDescription:@"Delegate received registration notification on app start."];
  OCMStub([mockDelegate messaging:OCMOCK_ANY didReceiveRegistration:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        __unsafe_unretained NSString *installationId;
        [invocation getArgument:&installationId atIndex:3];
        XCTAssertEqualObjects(installationId, @"fake-fid");
        [expectation fulfill];
      });

  // Configure messaging and set APNs token to simulate app start.
  [self.messaging configureMessagingWithOptions:mockOptions];
  self.messaging.APNSToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];

  [self waitForExpectationsWithTimeout:30.0 handler:nil];
}

- (void)testRegisterBeforeAPNSTokenRegistersWhenAPNSTokenArrivesWithAutoInitDisabled {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);
  OCMStub([self.mockMessaging isAutoInitEnabled]).andReturn(NO);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);
  [self.messaging configureMessagingWithOptions:mockOptions];

  // The app registers before the APNs token is available, so the request fails.
  XCTestExpectation *registerCompleted = [self expectationWithDescription:@"Register completed"];
  [self.messaging registerWithCompletion:^(NSError *error) {
    XCTAssertEqual(error.code, kFIRMessagingErrorCodeMissingDeviceToken);
    [registerCompleted fulfill];
  }];
  [self waitForExpectations:@[ registerCompleted ] timeout:5.0];

  // Once the APNs token arrives, the registration is retried even though auto-init is disabled.
  NSData *APNSToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  id installationIDArg = [OCMArg invokeBlockWithArgs:@"fake-fid", [NSNull null], nil];
  OCMStub([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:installationIDArg]);
  OCMExpect([self.mockTokenManager
                tokenWithAuthorizedEntity:@"123456789123"
                                    scope:kFIRMessagingDefaultTokenScope
                                  options:[OCMArg checkWithBlock:^BOOL(NSDictionary *options) {
                                    return [options[kFIRMessagingTokenOptionsAPNSKey]
                                        isEqual:APNSToken];
                                  }]
                                  handler:OCMOCK_ANY])
      .andDo(nil);

  self.messaging.APNSToken = APNSToken;

  OCMVerifyAll(self.mockTokenManager);
}

- (void)testAppStartNotifiesDelegateWhenCachedV4TokenExists {
  // FirebaseMessaging.isInstallationIdEnabled should return NO.
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);
  OCMStub([self.mockMessaging isAutoInitEnabled]).andReturn(YES);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  FIRMessagingTokenInfo *cachedTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"fake-cached-v4-token"
                                                   appVersion:@"1.0"
                                                firebaseAppID:@"app-id"
                                                    tokenType:@"V4"];
  OCMStub([self.mockTokenManager
              cachedTokenInfoWithAuthorizedEntity:@"123456789123"
                                            scope:kFIRMessagingDefaultTokenScope])
      .andReturn(cachedTokenInfo);

  // Setup installations ID.
  id installationIDArg = [OCMArg invokeBlockWithArgs:@"fake-iid", [NSNull null], nil];
  OCMStub([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:installationIDArg]);

  // Setup message delegate.
  id mockDelegate = OCMProtocolMock(@protocol(FIRMessagingDelegate));
  self.messaging.delegate = mockDelegate;

  XCTestExpectation *expectation =
      [self expectationWithDescription:@"Delegate received registration token on app start."];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  OCMStub([mockDelegate messaging:OCMOCK_ANY didReceiveRegistrationToken:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        __unsafe_unretained NSString *token;
        [invocation getArgument:&token atIndex:3];
        XCTAssertEqualObjects(token, @"fake-cached-v4-token");
        [expectation fulfill];
      });
#pragma clang diagnostic pop

  // Configure messaging to simulate app start with cached token.
  [self.messaging configureMessagingWithOptions:mockOptions];

  [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

- (void)testAppStartNotifiesDelegateWhenCachedFidExists {
  // FirebaseMessaging.isInstallationIdEnabled should return YES.
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);
  OCMStub([self.mockMessaging isAutoInitEnabled]).andReturn(YES);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  FIRMessagingTokenInfo *cachedTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"fake-cached-fid"
                                                   appVersion:@"1.0"
                                                firebaseAppID:@"app-id"
                                                    tokenType:@"FID"];
  OCMStub([self.mockTokenManager
              cachedTokenInfoWithAuthorizedEntity:@"123456789123"
                                            scope:kFIRMessagingDefaultTokenScope])
      .andReturn(cachedTokenInfo);

  // Setup installations ID.
  id installationIDArg = [OCMArg invokeBlockWithArgs:@"fake-fid", [NSNull null], nil];
  OCMStub([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:installationIDArg]);

  // Setup message delegate.
  id mockDelegate = OCMProtocolMock(@protocol(FIRMessagingDelegate));
  self.messaging.delegate = mockDelegate;

  XCTestExpectation *expectation =
      [self expectationWithDescription:@"Delegate received registration on app start."];
  OCMStub([mockDelegate messaging:OCMOCK_ANY didReceiveRegistration:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        __unsafe_unretained NSString *installationId;
        [invocation getArgument:&installationId atIndex:3];
        XCTAssertEqualObjects(installationId, @"fake-cached-fid");
        [expectation fulfill];
      });

  // Configure messaging to simulate app start with cached FID token.
  [self.messaging configureMessagingWithOptions:mockOptions];

  [self waitForExpectationsWithTimeout:5.0 handler:nil];
}

- (void)testSubscribeToTopicWhenInstallationIdEnabled {
  // FirebaseMessaging.isInstallationIdEnabled should return YES.
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions projectID]).andReturn(@"test-project-id");
  OCMStub([mockOptions APIKey]).andReturn(@"test-api-key");
  OCMStub([mockOptions bundleID]).andReturn(@"com.google.FirebaseMessagingTest");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  [self.messaging.tokenManager setValue:@"123456789123" forKey:@"fcmSenderID"];
  [self.messaging.tokenManager deleteAllTokensLocallyWithHandler:nil];
  [self.messaging.tokenManager setValue:nil forKey:@"defaultFCMToken"];

  // Configure messaging and set APNs token.
  [self.messaging configureMessagingWithOptions:mockOptions];
  self.messaging.APNSToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];

  // Setup installations ID & auth token.
  id installationIDArg = [OCMArg invokeBlockWithArgs:@"fake-fid", [NSNull null], nil];
  OCMStub([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:installationIDArg]);

  FIRInstallationsAuthTokenResult *mockAuthTokenResult =
      [[FIRInstallationsAuthTokenResult alloc] initWithToken:@"fis-auth-token"
                                              expirationDate:[NSDate distantFuture]];
  id authTokenArg = [OCMArg invokeBlockWithArgs:mockAuthTokenResult, [NSNull null], nil];
  OCMStub(
      [(FIRInstallations *)self.testUtil.mockInstallations authTokenWithCompletion:authTokenArg]);

  id registrationURLSessionMock = OCMClassMock([NSURLSession class]);
  id registrationOperationMock = OCMClassMock([FIRMessagingFIDRegisterOperation class]);
  OCMStub(ClassMethod([registrationOperationMock sharedSession]))
      .andReturn(registrationURLSessionMock);

  id topicURLSessionMock = OCMClassMock([NSURLSession class]);
  id topicOperationMock = OCMClassMock([FIRMessagingTopicOperation class]);
  OCMStub(ClassMethod([topicOperationMock sharedSession])).andReturn(topicURLSessionMock);

  // Setup the registration HTTP response.
  NSHTTPURLResponse *registrationResponse =
      [[NSHTTPURLResponse alloc] initWithURL:[NSURL URLWithString:@"https://example.com"]
                                  statusCode:200
                                 HTTPVersion:@"HTTP/1.1"
                                headerFields:nil];
  NSData *registrationResponseBody =
      [@"{\"name\":\"projects/test-project-id/registrations/fake-fid\"}"
          dataUsingEncoding:NSUTF8StringEncoding];

  __block NSInteger callOrder = 0;
  __block NSInteger registrationCallIndex = -1;
  __block NSInteger subscriptionCallIndex = -1;

  id mockRegistrationDataTask = [FIRURLSessionOCMockStub
      stubURLSessionDataTaskWithResponse:registrationResponse
                                    body:registrationResponseBody
                                   error:nil
                          URLSessionMock:registrationURLSessionMock
                  requestValidationBlock:^BOOL(NSURLRequest *_Nonnull sentRequest) {
                    registrationCallIndex = ++callOrder;
                    XCTAssertEqualObjects(sentRequest.URL.absoluteString,
                                          @"https://fcmregistrations.googleapis.com/v1/projects/"
                                          @"test-project-id/registrations");
                    XCTAssertEqualObjects(sentRequest.HTTPMethod, @"POST");
                    XCTAssertEqualObjects(sentRequest.allHTTPHeaderFields[@"X-Goog-Api-Key"],
                                          @"test-api-key");
                    XCTAssertEqualObjects(
                        sentRequest.allHTTPHeaderFields[@"X-Goog-Firebase-Installations-Auth"],
                        @"fis-auth-token");
                    return YES;
                  }];
  OCMStub([mockRegistrationDataTask setTaskDescription:OCMOCK_ANY]);

  // Setup the topic subscription HTTP response.
  NSHTTPURLResponse *response =
      [[NSHTTPURLResponse alloc] initWithURL:[NSURL URLWithString:@"https://example.com"]
                                  statusCode:200
                                 HTTPVersion:@"HTTP/1.1"
                                headerFields:nil];
  NSData *responseBody = [@"{\"topicName\":\"foobar\"}" dataUsingEncoding:NSUTF8StringEncoding];

  XCTestExpectation *expectation =
      [self expectationWithDescription:@"Topic subscription HTTP request validated and completed."];

  id mockDataTask = [FIRURLSessionOCMockStub
      stubURLSessionDataTaskWithResponse:response
                                    body:responseBody
                                   error:nil
                          URLSessionMock:topicURLSessionMock
                  requestValidationBlock:^BOOL(NSURLRequest *_Nonnull sentRequest) {
                    subscriptionCallIndex = ++callOrder;
                    XCTAssertEqualObjects(sentRequest.URL.absoluteString,
                                          @"https://fcmregistrations.googleapis.com/v1/projects/"
                                          @"test-project-id/registrations/fake-fid/"
                                          @"topicSubscriptions/foobar:subscribe");
                    XCTAssertEqualObjects(sentRequest.HTTPMethod, @"POST");
                    XCTAssertEqualObjects(sentRequest.allHTTPHeaderFields[@"X-Goog-Api-Key"],
                                          @"test-api-key");
                    XCTAssertEqualObjects(
                        sentRequest.allHTTPHeaderFields[@"X-Goog-Firebase-Installations-Auth"],
                        @"fis-auth-token");
                    XCTAssertEqualObjects(sentRequest.allHTTPHeaderFields[@"Accept"],
                                          @"application/json");
                    XCTAssertNil(sentRequest.HTTPBody);
                    return YES;
                  }];
  OCMStub([mockDataTask setTaskDescription:OCMOCK_ANY]);

  [self.messaging subscribeToTopic:@"foobar"
                        completion:^(NSError *_Nullable error) {
                          XCTAssertNil(error);
                          [expectation fulfill];
                        }];

  [self waitForExpectationsWithTimeout:30.0 handler:nil];
  // Registration should be called first, then the topic subscription.
  XCTAssertEqual(registrationCallIndex, 1);
  XCTAssertEqual(subscriptionCallIndex, 2);
  [topicOperationMock stopMocking];
  [registrationOperationMock stopMocking];
  [topicURLSessionMock stopMocking];
  [registrationURLSessionMock stopMocking];
}

- (void)testUnsubscribeFromTopicWhenInstallationIdEnabled {
  // FirebaseMessaging.isInstallationIdEnabled should return YES.
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions projectID]).andReturn(@"test-project-id");
  OCMStub([mockOptions APIKey]).andReturn(@"test-api-key");
  OCMStub([mockOptions bundleID]).andReturn(@"com.google.FirebaseMessagingTest");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  [self.messaging.tokenManager setValue:@"123456789123" forKey:@"fcmSenderID"];
  [self.messaging.tokenManager deleteAllTokensLocallyWithHandler:nil];
  [self.messaging.tokenManager setValue:nil forKey:@"defaultFCMToken"];

  // Setup installations ID & auth token.
  id installationIDArg = [OCMArg invokeBlockWithArgs:@"fake-fid", [NSNull null], nil];
  OCMStub([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:installationIDArg]);

  FIRInstallationsAuthTokenResult *mockAuthTokenResult =
      [[FIRInstallationsAuthTokenResult alloc] initWithToken:@"fis-auth-token"
                                              expirationDate:[NSDate distantFuture]];
  id authTokenArg = [OCMArg invokeBlockWithArgs:mockAuthTokenResult, [NSNull null], nil];
  OCMStub(
      [(FIRInstallations *)self.testUtil.mockInstallations authTokenWithCompletion:authTokenArg]);

  id URLSessionMock = OCMClassMock([NSURLSession class]);

  id topicOperationMock = OCMClassMock([FIRMessagingTopicOperation class]);
  OCMStub(ClassMethod([topicOperationMock sharedSession])).andReturn(URLSessionMock);

  // Setup the HTTP response.
  NSHTTPURLResponse *response =
      [[NSHTTPURLResponse alloc] initWithURL:[NSURL URLWithString:@"https://example.com"]
                                  statusCode:200
                                 HTTPVersion:@"HTTP/1.1"
                                headerFields:nil];
  NSData *responseBody = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];

  XCTestExpectation *expectation = [self
      expectationWithDescription:@"Topic unsubscription HTTP request validated and completed."];

  id mockDataTask = [FIRURLSessionOCMockStub
      stubURLSessionDataTaskWithResponse:response
                                    body:responseBody
                                   error:nil
                          URLSessionMock:URLSessionMock
                  requestValidationBlock:^BOOL(NSURLRequest *_Nonnull sentRequest) {
                    XCTAssertEqualObjects(sentRequest.URL.absoluteString,
                                          @"https://fcmregistrations.googleapis.com/v1/projects/"
                                          @"test-project-id/registrations/fake-fid/"
                                          @"topicSubscriptions/foobar:unsubscribe");
                    XCTAssertEqualObjects(sentRequest.HTTPMethod, @"POST");
                    XCTAssertEqualObjects(sentRequest.allHTTPHeaderFields[@"X-Goog-Api-Key"],
                                          @"test-api-key");
                    XCTAssertEqualObjects(
                        sentRequest.allHTTPHeaderFields[@"X-Goog-Firebase-Installations-Auth"],
                        @"fis-auth-token");
                    XCTAssertEqualObjects(sentRequest.allHTTPHeaderFields[@"Accept"],
                                          @"application/json");
                    XCTAssertNil(sentRequest.HTTPBody);
                    return YES;
                  }];
  OCMStub([mockDataTask setTaskDescription:OCMOCK_ANY]);

  [self.messaging unsubscribeFromTopic:@"foobar"
                            completion:^(NSError *_Nullable error) {
                              XCTAssertNil(error);
                              [expectation fulfill];
                            }];

  [self waitForExpectationsWithTimeout:30.0 handler:nil];
  [topicOperationMock stopMocking];
  [URLSessionMock stopMocking];
}

- (void)testFIDChangeNotificationWhenDefaultFCMTokenIsNil {
  OCMStub([self.mockMessaging isAutoInitEnabled]).andReturn(YES);
  OCMStub([self.mockTokenManager defaultFCMToken]).andReturn(nil);

  id installationIDArg = [OCMArg invokeBlockWithArgs:@"fake-fid", [NSNull null], nil];
  OCMStub([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:installationIDArg]);

  // `defaultFCMToken` is nil, meaning the app hasn't registered with FCM yet.
  // Expect `retrieveTokenOrFidForSenderID` NOT to be called.
  [[self.mockMessaging reject] retrieveTokenOrFidForSenderID:OCMOCK_ANY completion:OCMOCK_ANY];

  [self.messaging handleInstallationIDDidChangeNotification:
                      [NSNotification notificationWithName:FIRInstallationIDDidChangeNotification
                                                    object:nil]];
  XCTestExpectation *expectation = [self expectationWithDescription:@"Wait for main queue"];
  dispatch_async(dispatch_get_main_queue(), ^{
    [expectation fulfill];
  });
  [self waitForExpectationsWithTimeout:30 handler:nil];
}

- (void)testFIDChangeNotificationWhenDefaultFCMTokenIsNotNil {
  OCMStub([self.mockMessaging isAutoInitEnabled]).andReturn(YES);
  OCMStub([self.mockTokenManager defaultFCMToken]).andReturn(@"old-fake-fid");

  id installationIDArg = [OCMArg invokeBlockWithArgs:@"new-fake-fid", [NSNull null], nil];
  OCMStub([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:installationIDArg]);

  // `defaultFCMToken` is not nil, meaning the app has already registered with FCM.
  // Expect `retrieveTokenOrFidForSenderID` to be called to retrieve the new FID.
  XCTestExpectation *retrieveTokenExpectation =
      [self expectationWithDescription:@"retrieveTokenOrFidForSenderID should be called"];
  [[[self.mockMessaging expect] andDo:^(NSInvocation *invocation) {
    [retrieveTokenExpectation fulfill];
  }] retrieveTokenOrFidForSenderID:OCMOCK_ANY completion:OCMOCK_ANY];

  [self.messaging handleInstallationIDDidChangeNotification:
                      [NSNotification notificationWithName:FIRInstallationIDDidChangeNotification
                                                    object:nil]];

  [self waitForExpectationsWithTimeout:30 handler:nil];
}

- (void)testFIDChangeNotificationWhenAutoInitDisabledDoesNotCallInstallationsOrRegister {
  self.messaging.autoInitEnabled = NO;
  XCTAssertFalse(self.messaging.isAutoInitEnabled);
  OCMStub([self.mockTokenManager defaultFCMToken]).andReturn(@"old-fake-fid");

  OCMReject([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:OCMOCK_ANY]);
  OCMReject([self.mockMessaging retrieveTokenOrFidForSenderID:OCMOCK_ANY completion:OCMOCK_ANY]);

  [self.messaging handleInstallationIDDidChangeNotification:
                      [NSNotification notificationWithName:FIRInstallationIDDidChangeNotification
                                                    object:nil]];

  OCMVerifyAll(self.testUtil.mockInstallations);
  OCMVerifyAll(self.mockMessaging);
}

- (void)testFIDChangeNotificationSkipsRegistrationIfAutoInitDisabledBeforeInstallationIDCompletes {
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(@YES);
  XCTAssertTrue(self.messaging.isAutoInitEnabled);
  OCMStub([self.mockTokenManager defaultFCMToken]).andReturn(@"old-fake-fid");

  __block FIRInstallationsIDHandler installationIDHandler = nil;
  OCMStub([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:[OCMArg checkWithBlock:^BOOL(id handler) {
        installationIDHandler = [handler copy];
        return YES;
      }]]);
  OCMReject([self.mockMessaging retrieveTokenOrFidForSenderID:OCMOCK_ANY completion:OCMOCK_ANY]);

  [self.messaging handleInstallationIDDidChangeNotification:
                      [NSNotification notificationWithName:FIRInstallationIDDidChangeNotification
                                                    object:nil]];
  XCTAssertNotNil(installationIDHandler);

  // Disable auto-init before FIS completes.
  self.messaging.autoInitEnabled = NO;
  installationIDHandler(@"new-fake-fid", nil);

  XCTestExpectation *mainQueueDrained = [self expectationWithDescription:@"Main queue drained"];
  dispatch_async(dispatch_get_main_queue(), ^{
    [mainQueueDrained fulfill];
  });
  [self waitForExpectations:@[ mainQueueDrained ] timeout:5.0];
  OCMVerifyAll(self.mockMessaging);
}

#pragma mark - Auto-Init Gating

- (void)testDidCompleteConfigureWithStaleCachedV4TokenAndAutoInitDisabledDoesNotRefresh {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(@NO);
  XCTAssertFalse(self.messaging.isAutoInitEnabled);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  // Stale cached token (cacheTime is nil / expired).
  FIRMessagingTokenInfo *staleTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"stale-cached-v4-token"
                                                   appVersion:@"0.1"
                                                firebaseAppID:@"test-app-id"
                                                    tokenType:@"V4"];
  OCMStub([self.mockTokenManager
              cachedTokenInfoWithAuthorizedEntity:@"123456789123"
                                            scope:kFIRMessagingDefaultTokenScope])
      .andReturn(staleTokenInfo);
  self.messaging.apnsTokenData = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];

  id mockDelegate = OCMProtocolMock(@protocol(FIRMessagingDelegate));
  self.messaging.delegate = mockDelegate;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  OCMReject([mockDelegate messaging:OCMOCK_ANY didReceiveRegistrationToken:OCMOCK_ANY]);
#pragma clang diagnostic pop

  OCMReject([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:OCMOCK_ANY]);
  OCMReject([self.mockMessaging retrieveTokenOrFidForSenderID:OCMOCK_ANY completion:OCMOCK_ANY]);
  OCMReject([self.mockTokenManager tokenAndRequestIfNotExist]);
  OCMReject([self.mockTokenManager checkTokenRefreshPolicyWithIID:OCMOCK_ANY]);

  [self.messaging configureMessagingWithOptions:mockOptions];

  XCTAssertNil(self.messaging.tokenManager.defaultFCMToken);
  XCTAssertEqualObjects([self.messaging.tokenManager cachedDefaultFCMToken],
                        @"stale-cached-v4-token");
  OCMVerifyAll(mockDelegate);
  OCMVerifyAll(self.testUtil.mockInstallations);
  OCMVerifyAll(self.mockMessaging);
  OCMVerifyAll(self.mockTokenManager);
}

- (void)testDidCompleteConfigureWithStaleCachedFIDTokenAndAutoInitDisabledDoesNotRefresh {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);
  OCMStub([self.mockFirebaseApp isDataCollectionDefaultEnabled]).andReturn(NO);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(nil);
  XCTAssertFalse(self.messaging.isAutoInitEnabled);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  FIRMessagingTokenInfo *staleTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"stale-cached-fid"
                                                   appVersion:@"0.1"
                                                firebaseAppID:@"test-app-id"
                                                    tokenType:@"FID"];
  OCMStub([self.mockTokenManager
              cachedTokenInfoWithAuthorizedEntity:@"123456789123"
                                            scope:kFIRMessagingDefaultTokenScope])
      .andReturn(staleTokenInfo);
  self.messaging.apnsTokenData = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];

  id mockDelegate = OCMProtocolMock(@protocol(FIRMessagingDelegate));
  self.messaging.delegate = mockDelegate;
  OCMReject([mockDelegate messaging:OCMOCK_ANY didReceiveRegistration:OCMOCK_ANY]);

  OCMReject([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:OCMOCK_ANY]);
  OCMReject([self.mockMessaging retrieveTokenOrFidForSenderID:OCMOCK_ANY completion:OCMOCK_ANY]);
  OCMReject([self.mockTokenManager tokenAndRequestIfNotExist]);
  OCMReject([self.mockTokenManager checkTokenRefreshPolicyWithIID:OCMOCK_ANY]);

  [self.messaging configureMessagingWithOptions:mockOptions];

  XCTAssertNil(self.messaging.tokenManager.defaultFCMToken);
  XCTAssertEqualObjects([self.messaging.tokenManager cachedDefaultFCMToken], @"stale-cached-fid");
  OCMVerifyAll(mockDelegate);
  OCMVerifyAll(self.testUtil.mockInstallations);
  OCMVerifyAll(self.mockMessaging);
  OCMVerifyAll(self.mockTokenManager);
}

- (void)testDidCompleteConfigureWithMismatchedCachedTokenTypeAndAutoInitDisabledDoesNotRefresh {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);
  self.messaging.autoInitEnabled = NO;
  XCTAssertFalse(self.messaging.isAutoInitEnabled);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  FIRMessagingTokenInfo *legacyTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"legacy-v4-token"
                                                   appVersion:@"1.0"
                                                firebaseAppID:@"test-app-id"
                                                    tokenType:@"V4"];
  OCMStub([self.mockTokenManager
              cachedTokenInfoWithAuthorizedEntity:@"123456789123"
                                            scope:kFIRMessagingDefaultTokenScope])
      .andReturn(legacyTokenInfo);

  OCMReject([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:OCMOCK_ANY]);
  OCMReject([self.mockMessaging retrieveTokenOrFidForSenderID:OCMOCK_ANY completion:OCMOCK_ANY]);
  OCMReject([self.mockTokenManager tokenAndRequestIfNotExist]);

  [self.messaging configureMessagingWithOptions:mockOptions];

  XCTAssertNil(self.messaging.tokenManager.defaultFCMToken);
  OCMVerifyAll(self.testUtil.mockInstallations);
  OCMVerifyAll(self.mockMessaging);
  OCMVerifyAll(self.mockTokenManager);
}

- (void)testSetAPNSTokenWhenDataCollectionDefaultDisabledTriggersNoNetwork {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);
  OCMStub([self.mockFirebaseApp isDataCollectionDefaultEnabled]).andReturn(NO);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(nil);
  XCTAssertFalse(self.messaging.isAutoInitEnabled);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  OCMReject([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:OCMOCK_ANY]);
  OCMReject([self.mockTokenManager tokenWithAuthorizedEntity:OCMOCK_ANY
                                                       scope:OCMOCK_ANY
                                                     options:OCMOCK_ANY
                                                     handler:OCMOCK_ANY]);

  [self.messaging configureMessagingWithOptions:mockOptions];
  NSData *apnsToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  [self.messaging setAPNSToken:apnsToken type:FIRMessagingAPNSTokenTypeSandbox];

  XCTAssertEqualObjects(self.messaging.APNSToken, apnsToken);
  XCTAssertEqualObjects(self.messaging.tokenManager.currentAPNSInfo.deviceToken, apnsToken);
  XCTAssertTrue(self.messaging.tokenManager.currentAPNSInfo.isSandbox);
  OCMVerifyAll(self.testUtil.mockInstallations);
  OCMVerifyAll(self.mockTokenManager);
}

- (void)testLateOptInAfterSetAPNSTokenTriggersRegistrationInLegacyMode {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(@NO);
  XCTAssertFalse(self.messaging.isAutoInitEnabled);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  [self.messaging configureMessagingWithOptions:mockOptions];

  NSData *apnsToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  [self.messaging setAPNSToken:apnsToken type:FIRMessagingAPNSTokenTypeSandbox];

  // APNs token is cached in memory with zero FIS calls while auto-init is disabled.
  XCTAssertEqualObjects(self.messaging.tokenManager.currentAPNSInfo.deviceToken, apnsToken);
  OCMVerify(never(), [(FIRInstallations *)self.testUtil.mockInstallations
                         installationIDWithCompletion:OCMOCK_ANY]);

  // Enabling auto-init at runtime triggers registration using the cached APNs token.
  OCMExpect([self.mockTokenManager
                tokenWithAuthorizedEntity:@"123456789123"
                                    scope:kFIRMessagingDefaultTokenScope
                                  options:[OCMArg checkWithBlock:^BOOL(NSDictionary *options) {
                                    return [options[kFIRMessagingTokenOptionsAPNSKey]
                                               isEqual:apnsToken] &&
                                           [options[kFIRMessagingTokenOptionsAPNSIsSandboxKey]
                                               isEqual:@YES];
                                  }]
                                  handler:OCMOCK_ANY])
      .andDo(nil);

  self.messaging.autoInitEnabled = YES;

  XCTAssertTrue(self.messaging.isAutoInitEnabled);
  OCMVerifyAll(self.mockTokenManager);
}

- (void)testLateOptInAfterSetAPNSTokenTriggersRegistrationInFIDMode {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(@NO);
  XCTAssertFalse(self.messaging.isAutoInitEnabled);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions projectID]).andReturn(@"test-project-id");
  OCMStub([mockOptions APIKey]).andReturn(@"test-api-key");
  OCMStub([mockOptions bundleID]).andReturn(@"com.google.FirebaseMessagingTest");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  [self.messaging configureMessagingWithOptions:mockOptions];

  NSData *apnsToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  [self.messaging setAPNSToken:apnsToken type:FIRMessagingAPNSTokenTypeSandbox];

  // Zero FIS or network calls while auto-init is disabled.
  XCTAssertEqualObjects(self.messaging.tokenManager.currentAPNSInfo.deviceToken, apnsToken);
  OCMVerify(never(), [(FIRInstallations *)self.testUtil.mockInstallations
                         installationIDWithCompletion:OCMOCK_ANY]);
  OCMVerify(never(), [(FIRInstallations *)self.testUtil.mockInstallations
                         authTokenWithCompletion:OCMOCK_ANY]);

  // Now stub the V1 FID registration network call and opt in at runtime.
  NSData *responseBody = [@"{\"name\":\"projects/test-project-id/registrations/fake-fid\"}"
      dataUsingEncoding:NSUTF8StringEncoding];
  [self setupV1RegistrationHttpCallWithMethod:@"POST"
                                 responseBody:responseBody
                       requestValidationBlock:^BOOL(NSURLRequest *_Nonnull sentRequest) {
                         NSDictionary *body =
                             [NSJSONSerialization JSONObjectWithData:sentRequest.HTTPBody
                                                             options:0
                                                               error:nil];
                         XCTAssertEqualObjects(body[@"ios"][@"apns_token"],
                                               FIRMessagingStringForAPNSDeviceToken(apnsToken));
                         XCTAssertEqualObjects(body[@"ios"][@"apns_environment"], @"SANDBOX");
                         return YES;
                       }];

  id mockDelegate = OCMProtocolMock(@protocol(FIRMessagingDelegate));
  self.messaging.delegate = mockDelegate;

  XCTestExpectation *expectation =
      [self expectationWithDescription:@"Delegate received registration after late opt-in."];
  OCMStub([mockDelegate messaging:OCMOCK_ANY didReceiveRegistration:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        __unsafe_unretained NSString *installationId;
        [invocation getArgument:&installationId atIndex:3];
        XCTAssertEqualObjects(installationId, @"fake-fid");
        [expectation fulfill];
      });

  self.messaging.autoInitEnabled = YES;

  [self waitForExpectationsWithTimeout:10.0 handler:nil];
}

- (void)testLateOptInTriggersDeferredReinstallResetBeforeRegistration {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);
  OCMStub([self.mockFirebaseApp isDataCollectionDefaultEnabled]).andReturn(NO);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(nil);
  XCTAssertFalse(self.messaging.isAutoInitEnabled);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  FIRMessagingCheckinPreferences *oldCheckin =
      [[FIRMessagingCheckinPreferences alloc] initWithDeviceID:@"old-device-id"
                                                   secretToken:@"old-secret"];
  id mockAuthService = OCMPartialMock(self.messaging.tokenManager.authService);
  id mockCheckinStore = OCMPartialMock(self.messaging.tokenManager.authService.checkinStore);
  [self addTeardownBlock:^{
    [mockCheckinStore stopMocking];
    [mockAuthService stopMocking];
  }];
  OCMStub([mockAuthService checkinPreferences]).andReturn(oldCheckin);
  OCMStub([mockCheckinStore hasCheckinPlist]).andReturn(NO);

  // Startup reinstall reset is deferred while auto-init is disabled.
  [self.messaging.tokenManager resetCredentialsIfNeeded];
  [self.messaging configureMessagingWithOptions:mockOptions];

  NSData *apnsToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  [self.messaging setAPNSToken:apnsToken type:FIRMessagingAPNSTokenTypeSandbox];
  OCMVerify(never(), [mockCheckinStore removeCheckinPreferencesWithHandler:OCMOCK_ANY]);
  OCMVerify(never(), [(FIRInstallations *)self.testUtil.mockInstallations
                         installationIDWithCompletion:OCMOCK_ANY]);

  __block NSInteger step = 0;
  __block NSInteger resetStep = 0;
  __block NSInteger deleteOpStep = 0;
  __block NSInteger registerStep = 0;

  OCMExpect([mockCheckinStore removeCheckinPreferencesWithHandler:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        resetStep = ++step;
        __unsafe_unretained void (^handler)(NSError *error) = nil;
        [invocation getArgument:&handler atIndex:2];
        handler(nil);
      });
  OCMExpect([self.mockTokenManager didDeleteFCMScopedTokensForCheckin:[OCMArg isEqual:oldCheckin]])
      .andDo(^(NSInvocation *invocation) {
        deleteOpStep = ++step;
      });
  OCMExpect([self.mockTokenManager
                tokenWithAuthorizedEntity:@"123456789123"
                                    scope:kFIRMessagingDefaultTokenScope
                                  options:[OCMArg checkWithBlock:^BOOL(NSDictionary *options) {
                                    return [options[kFIRMessagingTokenOptionsAPNSKey]
                                        isEqual:apnsToken];
                                  }]
                                  handler:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        registerStep = ++step;
      });

  self.messaging.autoInitEnabled = YES;

  OCMVerifyAll(mockCheckinStore);
  OCMVerifyAll(self.mockTokenManager);
  XCTAssertEqual(resetStep, 1);
  XCTAssertEqual(deleteOpStep, 2);
  XCTAssertEqual(registerStep, 3);
}

- (void)testLateOptInWithStaleCachedTokenTriggersRefresh {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(@NO);
  XCTAssertFalse(self.messaging.isAutoInitEnabled);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  NSData *apnsToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  FIRMessagingTokenInfo *staleTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"stale-cached-v4-token"
                                                   appVersion:@"0.1"
                                                firebaseAppID:@"test-app-id"
                                                    tokenType:@"V4"];
  staleTokenInfo.APNSInfo = [[FIRMessagingAPNSInfo alloc] initWithDeviceToken:apnsToken
                                                                    isSandbox:YES];
  OCMStub([self.mockTokenManager
              cachedTokenInfoWithAuthorizedEntity:@"123456789123"
                                            scope:kFIRMessagingDefaultTokenScope])
      .andReturn(staleTokenInfo);

  [self.messaging configureMessagingWithOptions:mockOptions];
  [self.messaging setAPNSToken:apnsToken type:FIRMessagingAPNSTokenTypeSandbox];
  OCMVerify(never(), [(FIRInstallations *)self.testUtil.mockInstallations
                         installationIDWithCompletion:OCMOCK_ANY]);

  id installationIDArg = [OCMArg invokeBlockWithArgs:@"fake-iid", [NSNull null], nil];
  OCMStub([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:installationIDArg]);
  OCMStub([self.mockTokenManager checkTokenRefreshPolicyWithIID:@"fake-iid"]).andReturn(YES);

  OCMExpect([self.mockMessaging retrieveTokenOrFidForSenderID:@"123456789123" completion:nil])
      .andDo(nil);

  self.messaging.autoInitEnabled = YES;

  OCMVerifyAll(self.mockMessaging);
}

- (void)testAutoInitToggleYesThenNoBeforeAPNSTokenDoesNotRegister {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(@NO);
  XCTAssertFalse(self.messaging.isAutoInitEnabled);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  [self.messaging configureMessagingWithOptions:mockOptions];
  XCTAssertNil(self.messaging.APNSToken);

  // Toggling auto-init YES then NO before APNs arrives must not mark a pending explicit request.
  self.messaging.autoInitEnabled = YES;
  XCTAssertFalse(self.messaging.tokenManager.hasPendingDefaultTokenRequest);
  self.messaging.autoInitEnabled = NO;

  OCMReject([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:OCMOCK_ANY]);
  OCMReject([self.mockTokenManager tokenWithAuthorizedEntity:OCMOCK_ANY
                                                       scope:OCMOCK_ANY
                                                     options:OCMOCK_ANY
                                                     handler:OCMOCK_ANY]);

  NSData *apnsToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  [self.messaging setAPNSToken:apnsToken type:FIRMessagingAPNSTokenTypeSandbox];

  XCTAssertFalse(self.messaging.tokenManager.hasPendingDefaultTokenRequest);
  OCMVerifyAll(self.testUtil.mockInstallations);
  OCMVerifyAll(self.mockTokenManager);
}

- (void)testAutoInitDisabledDuringDeferredResetSkipsRegistration {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(@NO);
  XCTAssertFalse(self.messaging.isAutoInitEnabled);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  FIRMessagingCheckinPreferences *oldCheckin =
      [[FIRMessagingCheckinPreferences alloc] initWithDeviceID:@"old-device-id"
                                                   secretToken:@"old-secret"];
  id mockAuthService = OCMPartialMock(self.messaging.tokenManager.authService);
  id mockCheckinStore = OCMPartialMock(self.messaging.tokenManager.authService.checkinStore);
  [self addTeardownBlock:^{
    [mockCheckinStore stopMocking];
    [mockAuthService stopMocking];
  }];
  OCMStub([mockAuthService checkinPreferences]).andReturn(oldCheckin);
  OCMStub([mockCheckinStore hasCheckinPlist]).andReturn(NO);

  [self.messaging.tokenManager resetCredentialsIfNeeded];
  [self.messaging configureMessagingWithOptions:mockOptions];
  NSData *apnsToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  [self.messaging setAPNSToken:apnsToken type:FIRMessagingAPNSTokenTypeSandbox];

  __block void (^removeCheckinHandler)(NSError *error) = nil;
  OCMExpect([mockCheckinStore removeCheckinPreferencesWithHandler:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        __unsafe_unretained void (^handler)(NSError *error) = nil;
        [invocation getArgument:&handler atIndex:2];
        removeCheckinHandler = [handler copy];
      });
  OCMStub([self.mockTokenManager didDeleteFCMScopedTokensForCheckin:[OCMArg isEqual:oldCheckin]])
      .andDo(nil);
  OCMReject([self.mockTokenManager tokenAndRequestIfNotExist]);

  self.messaging.autoInitEnabled = YES;
  XCTAssertNotNil(removeCheckinHandler);

  // Disable auto-init again before the deferred reset completes.
  self.messaging.autoInitEnabled = NO;
  removeCheckinHandler(nil);

  OCMVerifyAll(mockCheckinStore);
  OCMVerifyAll(self.mockTokenManager);
}

- (void)testUnregisterBeforeAPNSTokenCancelsPendingRequestEvenIfInstallationIDFails {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(@NO);
  XCTAssertFalse(self.messaging.isAutoInitEnabled);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  [self.messaging configureMessagingWithOptions:mockOptions];

  XCTestExpectation *registerExpectation =
      [self expectationWithDescription:@"Register declined without APNs token"];
  [self.messaging registerWithCompletion:^(NSError *_Nullable error) {
    XCTAssertEqual(error.code, kFIRMessagingErrorCodeMissingDeviceToken);
    [registerExpectation fulfill];
  }];
  XCTAssertTrue(self.messaging.tokenManager.hasPendingDefaultTokenRequest);

  __block NSInteger installationIDCalls = 0;
  OCMStub(
      [(FIRInstallations *)self.testUtil.mockInstallations installationIDWithCompletion:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        installationIDCalls++;
        __unsafe_unretained FIRInstallationsIDHandler handler = nil;
        [invocation getArgument:&handler atIndex:2];
        NSError *fisError = [NSError errorWithDomain:@"FIRInstallationsErrorDomain"
                                                code:1
                                            userInfo:nil];
        handler(nil, fisError);
      });

  XCTestExpectation *unregisterExpectation =
      [self expectationWithDescription:@"Unregister completed with FIS error"];
  [self.messaging unregisterWithCompletion:^(NSError *_Nullable error) {
    XCTAssertNotNil(error);
    [unregisterExpectation fulfill];
  }];
  XCTAssertFalse(self.messaging.tokenManager.hasPendingDefaultTokenRequest);

  OCMReject([self.mockTokenManager tokenWithAuthorizedEntity:OCMOCK_ANY
                                                       scope:OCMOCK_ANY
                                                     options:OCMOCK_ANY
                                                     handler:OCMOCK_ANY]);
  [self.messaging setAPNSToken:[@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding]
                          type:FIRMessagingAPNSTokenTypeSandbox];

  [self waitForExpectations:@[ registerExpectation, unregisterExpectation ] timeout:5.0];
  XCTAssertEqual(installationIDCalls, 1);
  OCMVerifyAll(self.mockTokenManager);
}

- (void)testDeleteTokenBeforeAPNSTokenCancelsPendingRequestEvenIfInstallationIDFails {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(@NO);
  XCTAssertFalse(self.messaging.isAutoInitEnabled);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  [self.messaging configureMessagingWithOptions:mockOptions];

  XCTestExpectation *tokenExpectation =
      [self expectationWithDescription:@"Token request declined without APNs token"];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  [self.messaging tokenWithCompletion:^(NSString *_Nullable token, NSError *_Nullable error) {
    XCTAssertNil(token);
    XCTAssertEqual(error.code, kFIRMessagingErrorCodeMissingDeviceToken);
    [tokenExpectation fulfill];
  }];
#pragma clang diagnostic pop
  XCTAssertTrue(self.messaging.tokenManager.hasPendingDefaultTokenRequest);

  __block NSInteger installationIDCalls = 0;
  OCMStub(
      [(FIRInstallations *)self.testUtil.mockInstallations installationIDWithCompletion:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        installationIDCalls++;
        __unsafe_unretained FIRInstallationsIDHandler handler = nil;
        [invocation getArgument:&handler atIndex:2];
        NSError *fisError = [NSError errorWithDomain:@"FIRInstallationsErrorDomain"
                                                code:1
                                            userInfo:nil];
        handler(nil, fisError);
      });

  XCTestExpectation *deleteExpectation =
      [self expectationWithDescription:@"Delete token completed with FIS error"];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  [self.messaging deleteTokenWithCompletion:^(NSError *_Nullable error) {
    XCTAssertNotNil(error);
    [deleteExpectation fulfill];
  }];
#pragma clang diagnostic pop
  XCTAssertFalse(self.messaging.tokenManager.hasPendingDefaultTokenRequest);

  OCMReject([self.mockTokenManager tokenWithAuthorizedEntity:OCMOCK_ANY
                                                       scope:OCMOCK_ANY
                                                     options:OCMOCK_ANY
                                                     handler:OCMOCK_ANY]);
  [self.messaging setAPNSToken:[@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding]
                          type:FIRMessagingAPNSTokenTypeSandbox];

  [self waitForExpectations:@[ tokenExpectation, deleteExpectation ] timeout:5.0];
  XCTAssertEqual(installationIDCalls, 1);
  OCMVerifyAll(self.mockTokenManager);
}

- (void)testDidCompleteConfigureSkipsRefreshIfAutoInitDisabledBeforeInstallationIDCompletes {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(@YES);
  XCTAssertTrue(self.messaging.isAutoInitEnabled);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  FIRMessagingTokenInfo *staleTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"stale-cached-v4-token"
                                                   appVersion:@"0.1"
                                                firebaseAppID:@"test-app-id"
                                                    tokenType:@"V4"];
  OCMStub([self.mockTokenManager
              cachedTokenInfoWithAuthorizedEntity:@"123456789123"
                                            scope:kFIRMessagingDefaultTokenScope])
      .andReturn(staleTokenInfo);
  self.messaging.apnsTokenData = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];

  __block FIRInstallationsIDHandler installationIDHandler = nil;
  OCMStub([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:[OCMArg checkWithBlock:^BOOL(id handler) {
        installationIDHandler = [handler copy];
        return YES;
      }]]);

  OCMReject([self.mockMessaging retrieveTokenOrFidForSenderID:OCMOCK_ANY completion:OCMOCK_ANY]);
  OCMReject([self.mockTokenManager tokenAndRequestIfNotExist]);
  OCMReject([self.mockTokenManager checkTokenRefreshPolicyWithIID:OCMOCK_ANY]);

  [self.messaging configureMessagingWithOptions:mockOptions];
  XCTAssertNotNil(installationIDHandler);

  // Disable auto-init before FIS completes.
  self.messaging.autoInitEnabled = NO;
  installationIDHandler(@"fake-iid", nil);

  OCMVerifyAll(self.mockMessaging);
  OCMVerifyAll(self.mockTokenManager);
}

- (void)testLateOptInWithFreshCachedFIDNotifiesDelegate {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(@NO);
  XCTAssertFalse(self.messaging.isAutoInitEnabled);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  FIRMessagingTokenInfo *cachedTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"fake-cached-fid"
                                                   appVersion:FIRMessagingCurrentAppVersion()
                                                firebaseAppID:@"test-app-id"
                                                    tokenType:@"FID"];
  OCMStub([self.mockTokenManager
              cachedTokenInfoWithAuthorizedEntity:@"123456789123"
                                            scope:kFIRMessagingDefaultTokenScope])
      .andReturn(cachedTokenInfo);

  id mockDelegate = OCMProtocolMock(@protocol(FIRMessagingDelegate));
  self.messaging.delegate = mockDelegate;

  // Launch with auto-init disabled must not invoke the delegate.
  __block NSInteger delegateCallCount = 0;
  XCTestExpectation *delegateExpectation =
      [self expectationWithDescription:@"Delegate notified on late opt-in"];
  OCMStub([mockDelegate messaging:OCMOCK_ANY didReceiveRegistration:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        delegateCallCount++;
        __unsafe_unretained NSString *installationId = nil;
        [invocation getArgument:&installationId atIndex:3];
        XCTAssertEqualObjects(installationId, @"fake-cached-fid");
        [delegateExpectation fulfill];
      });

  [self.messaging configureMessagingWithOptions:mockOptions];
  XCTAssertEqual(delegateCallCount, 0);
  XCTAssertNil(self.messaging.tokenManager.defaultFCMToken);

  // Opting in later with a fresh cached token must notify the delegate.
  id installationIDArg = [OCMArg invokeBlockWithArgs:@"fake-cached-fid", [NSNull null], nil];
  OCMStub([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:installationIDArg]);
  OCMStub([self.mockTokenManager checkTokenRefreshPolicyWithIID:@"fake-cached-fid"]).andReturn(NO);

  self.messaging.autoInitEnabled = YES;

  [self waitForExpectations:@[ delegateExpectation ] timeout:5.0];
  XCTAssertEqual(delegateCallCount, 1);
  XCTAssertEqualObjects(self.messaging.tokenManager.defaultFCMToken, @"fake-cached-fid");
}

- (void)testRegisterWithCachedFIDWhenAutoInitDisabledNotifiesDelegateWithCachedFID {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(YES);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(@NO);
  XCTAssertFalse(self.messaging.isAutoInitEnabled);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  FIRMessagingTokenInfo *cachedTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"fake-cached-fid"
                                                   appVersion:FIRMessagingCurrentAppVersion()
                                                firebaseAppID:@"test-app-id"
                                                    tokenType:@"FID"];
  OCMStub([self.mockTokenManager
              cachedTokenInfoWithAuthorizedEntity:@"123456789123"
                                            scope:kFIRMessagingDefaultTokenScope])
      .andReturn(cachedTokenInfo);

  // Configure with auto-init disabled leaves defaultFCMToken nil in memory.
  [self.messaging configureMessagingWithOptions:mockOptions];
  XCTAssertNil(self.messaging.tokenManager.defaultFCMToken);

  id mockDelegate = OCMProtocolMock(@protocol(FIRMessagingDelegate));
  self.messaging.delegate = mockDelegate;

  XCTestExpectation *delegateExpectation =
      [self expectationWithDescription:@"Delegate notified with cached FID"];
  OCMStub([mockDelegate messaging:OCMOCK_ANY didReceiveRegistration:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        __unsafe_unretained NSString *installationId = nil;
        [invocation getArgument:&installationId atIndex:3];
        XCTAssertEqualObjects(installationId, @"fake-cached-fid");
        [delegateExpectation fulfill];
      });

  XCTestExpectation *completionExpectation =
      [self expectationWithDescription:@"Register completion called"];
  [self.messaging registerWithCompletion:^(NSError *_Nullable error) {
    XCTAssertNil(error);
    [completionExpectation fulfill];
  }];

  [self waitForExpectations:@[ delegateExpectation, completionExpectation ] timeout:5.0];
  XCTAssertEqualObjects(self.messaging.tokenManager.defaultFCMToken, @"fake-cached-fid");
}

- (void)testRetrieveTokenCacheHitPopulatesDefaultFCMTokenInMemoryWhenAutoInitDisabled {
  OCMStub([self.mockMessaging isInstallationIdEnabled]).andReturn(NO);
  self.bundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.bundleMock objectForInfoDictionaryKey:kFIRMessagingPlistAutoInitEnabled])
      .andReturn(@NO);
  XCTAssertFalse(self.messaging.isAutoInitEnabled);

  id mockOptions = OCMClassMock([FIROptions class]);
  OCMStub([mockOptions GCMSenderID]).andReturn(@"123456789123");
  OCMStub([mockOptions googleAppID]).andReturn(@"test-app-id");
  OCMStub([(FIRApp *)self.mockFirebaseApp options]).andReturn(mockOptions);

  NSData *apnsToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  BOOL isSandbox = NO;
#if TARGET_OS_SIMULATOR
  isSandbox = YES;
#else
  isSandbox = FIRMessagingIsSandboxApp();
#endif
  FIRMessagingTokenInfo *freshTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"fake-fid:cached-v4-token"
                                                   appVersion:FIRMessagingCurrentAppVersion()
                                                firebaseAppID:@"test-app-id"
                                                    tokenType:@"V4"];
  freshTokenInfo.APNSInfo = [[FIRMessagingAPNSInfo alloc] initWithDeviceToken:apnsToken
                                                                    isSandbox:isSandbox];
  freshTokenInfo.cacheTime = [NSDate date];
  // Stub isFreshWithIID: directly to avoid triggering FIROptions.defaultOptions's dispatch_once
  // cache without a plist in FIRMessagingTest.
  id mockFreshTokenInfo = OCMPartialMock(freshTokenInfo);
  [self addTeardownBlock:^{
    [mockFreshTokenInfo stopMocking];
  }];
  OCMStub([mockFreshTokenInfo isFreshWithIID:@"fake-fid"]).andReturn(YES);
  OCMStub([self.mockTokenManager
              cachedTokenInfoWithAuthorizedEntity:@"123456789123"
                                            scope:kFIRMessagingDefaultTokenScope])
      .andReturn(mockFreshTokenInfo);

  [self.messaging configureMessagingWithOptions:mockOptions];
  [self.messaging
      setAPNSToken:apnsToken
              type:isSandbox ? FIRMessagingAPNSTokenTypeSandbox : FIRMessagingAPNSTokenTypeProd];
  XCTAssertNil(self.messaging.tokenManager.defaultFCMToken);

  id mockAuthService = OCMPartialMock(self.messaging.tokenManager.authService);
  [self addTeardownBlock:^{
    [mockAuthService stopMocking];
  }];
  FIRMessagingCheckinPreferences *checkin =
      [[FIRMessagingCheckinPreferences alloc] initWithDeviceID:@"device-id" secretToken:@"secret"];
  id checkinArg = [OCMArg invokeBlockWithArgs:checkin, [NSNull null], nil];
  OCMStub([mockAuthService fetchCheckinInfoWithHandler:checkinArg]);
  id installationIDArg = [OCMArg invokeBlockWithArgs:@"fake-fid", [NSNull null], nil];
  OCMStub([(FIRInstallations *)self.testUtil.mockInstallations
      installationIDWithCompletion:installationIDArg]);

  XCTestExpectation *tokenExpectation = [self expectationWithDescription:@"Cached token returned"];
  [self.messaging
      retrieveTokenOrFidForSenderID:@"123456789123"
                         completion:^(NSString *_Nullable token, NSError *_Nullable error) {
                           XCTAssertNil(error);
                           XCTAssertEqualObjects(token, @"fake-fid:cached-v4-token");
                           XCTAssertEqualObjects(self.messaging.tokenManager.defaultFCMToken,
                                                 @"fake-fid:cached-v4-token");
                           [tokenExpectation fulfill];
                         }];

  [self waitForExpectations:@[ tokenExpectation ] timeout:5.0];
}

@end
