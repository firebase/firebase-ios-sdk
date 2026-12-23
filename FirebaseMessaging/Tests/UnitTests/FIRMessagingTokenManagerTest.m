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

#import "FirebaseInstallations/Source/Library/Private/FirebaseInstallationsInternal.h"
#import "FirebaseMessaging/Sources/FIRMessagingConstants.h"
#import "FirebaseMessaging/Sources/NSError+FIRMessaging.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingAPNSInfo.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingAuthService.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingBackupExcludedPlist.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingCheckinPreferences.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingCheckinStore.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingKeychain.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingTokenInfo.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingTokenManager.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingTokenOperation.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingTokenStore.h"
#import "FirebaseMessaging/Tests/UnitTests/FIRMessagingTestUtilities.h"

@interface FIRMessaging (ExposedForTest)

@property(nonatomic, readwrite, strong) FIRMessagingTokenManager *tokenManager;

@end

@interface FIRMessagingTokenManager (ExposedForTest)

@property(nonatomic, readonly, strong) NSOperationQueue *tokenOperations;
@property(nonatomic, readonly) BOOL hasPendingDefaultTokenRequest;
@property(nonatomic, readonly, strong) FIRMessagingAPNSInfo *currentAPNSInfo;

- (void)didDeleteFCMScopedTokensForCheckin:(FIRMessagingCheckinPreferences *)checkin;

- (void)resetCredentialsIfNeeded;

- (FIRMessagingTokenOperation *)
    createDeleteOperationWithAuthorizedEntity:(NSString *)authorizedEntity
                                        scope:(NSString *)scope
                           checkinPreferences:(FIRMessagingCheckinPreferences *)checkinPreferences
                                   instanceID:(NSString *)instanceID
                                       action:(FIRMessagingTokenAction)action;

@end

@interface FIRMessagingAuthService (ExposedForTest)

@property(nonatomic, readwrite, strong) FIRMessagingCheckinStore *checkinStore;

@end

@interface FIRMessagingTokenManagerTest : XCTestCase {
  FIRMessaging *_messaging;
  id _mockMessaging;
  id _mockPubSub;
  id _mockTokenManager;
  id _mockInstallations;
  id _mockCheckinStore;
  id _mockAuthService;
  id _mockTokenStore;
  FIRMessagingTestUtilities *_testUtil;
}

@end

@implementation FIRMessagingTokenManagerTest

- (void)setUp {
  [super setUp];
  // Create the messaging instance with all the necessary dependencies.
  NSUserDefaults *defaults =
      [[NSUserDefaults alloc] initWithSuiteName:kFIRMessagingDefaultsTestDomain];
  _testUtil = [[FIRMessagingTestUtilities alloc] initWithUserDefaults:defaults withRMQManager:NO];
  _mockMessaging = _testUtil.mockMessaging;
  _messaging = _testUtil.messaging;
  _mockTokenManager = _testUtil.mockTokenManager;
  _mockAuthService = OCMPartialMock(_messaging.tokenManager.authService);
  _mockCheckinStore = OCMPartialMock(_messaging.tokenManager.authService.checkinStore);
}

- (void)tearDown {
  [_mockTokenStore stopMocking];
  [_mockCheckinStore stopMocking];
  [_mockAuthService stopMocking];
  [_testUtil cleanupAfterTest:self];
  _messaging = nil;
  [[[NSUserDefaults alloc] initWithSuiteName:kFIRMessagingDefaultsTestDomain]
      removePersistentDomainForName:kFIRMessagingDefaultsTestDomain];
  [super tearDown];
}

- (void)testTokenChangeMethod {
  NSString *oldToken = nil;
  NSString *newToken = @"new_token";
  XCTAssertTrue([_messaging.tokenManager hasTokenChangedFromOldToken:oldToken toNewToken:newToken]);

  oldToken = @"old_token";
  newToken = nil;
  XCTAssertTrue([_messaging.tokenManager hasTokenChangedFromOldToken:oldToken toNewToken:newToken]);

  oldToken = @"old_token";
  newToken = @"new_token";
  XCTAssertTrue([_messaging.tokenManager hasTokenChangedFromOldToken:oldToken toNewToken:newToken]);

  oldToken = @"The_same_token";
  newToken = @"The_same_token";
  XCTAssertFalse([_messaging.tokenManager hasTokenChangedFromOldToken:oldToken
                                                           toNewToken:newToken]);

  oldToken = nil;
  newToken = nil;
  XCTAssertFalse([_messaging.tokenManager hasTokenChangedFromOldToken:oldToken
                                                           toNewToken:newToken]);

  oldToken = @"";
  newToken = @"";
  XCTAssertFalse([_messaging.tokenManager hasTokenChangedFromOldToken:oldToken
                                                           toNewToken:newToken]);

  oldToken = nil;
  newToken = @"";
  XCTAssertFalse([_messaging.tokenManager hasTokenChangedFromOldToken:oldToken
                                                           toNewToken:newToken]);

  oldToken = @"";
  newToken = nil;
  XCTAssertFalse([_messaging.tokenManager hasTokenChangedFromOldToken:oldToken
                                                           toNewToken:newToken]);
}

- (void)testResetCredentialsWithNoCachedCheckin {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(YES);
  id completionArg = [OCMArg invokeBlockWithArgs:[NSNull null], nil];
  OCMReject([_mockCheckinStore removeCheckinPreferencesWithHandler:completionArg]);
  // Always setting up stub after expect.
  OCMStub([_mockAuthService checkinPreferences]).andReturn(nil);

  [_messaging.tokenManager resetCredentialsIfNeeded];

  OCMVerifyAll(_mockCheckinStore);
}

- (void)testResetCredentialsWithoutFreshInstall {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(YES);
  id completionArg = [OCMArg invokeBlockWithArgs:[NSNull null], nil];
  OCMReject([_mockCheckinStore removeCheckinPreferencesWithHandler:completionArg]);
  // Always setting up stub after expect.
  OCMStub([_mockAuthService hasCheckinPlist]).andReturn(YES);

  [_messaging.tokenManager resetCredentialsIfNeeded];

  OCMVerifyAll(_mockCheckinStore);
}

- (void)testResetCredentialsWithFreshInstall {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(YES);
  FIRMessagingCheckinPreferences *checkinPreferences =
      [[FIRMessagingCheckinPreferences alloc] initWithDeviceID:@"test-auth-id"
                                                   secretToken:@"test-secret"];
  // Expect checkin is removed if it's a fresh install.
  id completionArg = [OCMArg invokeBlockWithArgs:[NSNull null], nil];
  OCMExpect([_mockCheckinStore removeCheckinPreferencesWithHandler:completionArg]);
  // Always setting up stub after expect.
  OCMStub([_mockAuthService checkinPreferences]).andReturn(checkinPreferences);
  // Plist file doesn't exist, meaning this is a fresh install.
  OCMStub([_mockCheckinStore hasCheckinPlist]).andReturn(NO);
  // Expect reset operation but do nothing to avoid flakes due to delayed operation queue.
  OCMExpect(
      [_mockTokenManager didDeleteFCMScopedTokensForCheckin:[OCMArg isEqual:checkinPreferences]])
      .andDo(nil);

  [_messaging.tokenManager resetCredentialsIfNeeded];
  OCMVerifyAll(_mockCheckinStore);
  OCMVerifyAll(_mockTokenManager);
}

- (void)testResetCredentialsWithFreshInstallInFIDMode {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(YES);
  OCMStub([_mockMessaging isInstallationIdEnabled]).andReturn(YES);
  FIRMessagingCheckinPreferences *checkinPreferences =
      [[FIRMessagingCheckinPreferences alloc] initWithDeviceID:@"test-auth-id"
                                                   secretToken:@"test-secret"];
  id completionArg = [OCMArg invokeBlockWithArgs:[NSNull null], nil];
  OCMExpect([_mockCheckinStore removeCheckinPreferencesWithHandler:completionArg]);
  OCMStub([_mockAuthService checkinPreferences]).andReturn(checkinPreferences);
  OCMStub([_mockCheckinStore hasCheckinPlist]).andReturn(NO);
  OCMExpect(
      [_mockTokenManager didDeleteFCMScopedTokensForCheckin:[OCMArg isEqual:checkinPreferences]])
      .andDo(nil);

  [_messaging.tokenManager resetCredentialsIfNeeded];
  OCMVerifyAll(_mockCheckinStore);
  OCMVerifyAll(_mockTokenManager);
}

- (void)testResetCredentialsWithFreshInstallDeferredWhenAutoInitDisabledLegacyMode {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(NO);
  OCMStub([_mockMessaging isInstallationIdEnabled]).andReturn(NO);
  FIRMessagingCheckinPreferences *checkinPreferences =
      [[FIRMessagingCheckinPreferences alloc] initWithDeviceID:@"test-auth-id"
                                                   secretToken:@"test-secret"];
  OCMReject([_mockCheckinStore removeCheckinPreferencesWithHandler:OCMOCK_ANY]);
  OCMReject([_mockTokenManager didDeleteFCMScopedTokensForCheckin:OCMOCK_ANY]);
  OCMReject([_mockTokenManager
      createDeleteOperationWithAuthorizedEntity:OCMOCK_ANY
                                          scope:OCMOCK_ANY
                             checkinPreferences:OCMOCK_ANY
                                     instanceID:OCMOCK_ANY
                                         action:FIRMessagingTokenActionDeleteToken]);
  OCMStub([_mockAuthService checkinPreferences]).andReturn(checkinPreferences);
  OCMStub([_mockCheckinStore hasCheckinPlist]).andReturn(NO);

  [_messaging.tokenManager resetCredentialsIfNeeded];

  XCTAssertEqual(_messaging.tokenManager.tokenOperations.operationCount, 0U);
  OCMVerifyAll(_mockCheckinStore);
  OCMVerifyAll(_mockTokenManager);
}

- (void)testResetCredentialsWithFreshInstallDeferredWhenAutoInitDisabledFIDMode {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(NO);
  OCMStub([_mockMessaging isInstallationIdEnabled]).andReturn(YES);
  FIRMessagingCheckinPreferences *checkinPreferences =
      [[FIRMessagingCheckinPreferences alloc] initWithDeviceID:@"test-auth-id"
                                                   secretToken:@"test-secret"];
  OCMReject([_mockCheckinStore removeCheckinPreferencesWithHandler:OCMOCK_ANY]);
  OCMReject([_mockTokenManager didDeleteFCMScopedTokensForCheckin:OCMOCK_ANY]);
  OCMReject([(FIRInstallations *)_testUtil.mockInstallations authTokenWithCompletion:OCMOCK_ANY]);
  OCMStub([_mockAuthService checkinPreferences]).andReturn(checkinPreferences);
  OCMStub([_mockCheckinStore hasCheckinPlist]).andReturn(NO);

  [_messaging.tokenManager resetCredentialsIfNeeded];

  XCTAssertEqual(_messaging.tokenManager.tokenOperations.operationCount, 0U);
  OCMVerifyAll(_mockCheckinStore);
  OCMVerifyAll(_mockTokenManager);
  OCMVerifyAll(_testUtil.mockInstallations);
}

- (void)testInitDefersResetCredentialsWhenAutoInitDisabled {
  // Ensure no checkin plist exists on disk to simulate an app reinstall.
  FIRMessagingBackupExcludedPlist *checkinPlist = [[FIRMessagingBackupExcludedPlist alloc]
      initWithPlistFile:@"g-checkin"
           subDirectory:kFIRMessagingInstanceIDSubDirectoryName];
  [checkinPlist deleteFile:nil];

  NSData *checkinData = [@"old-device-id|old-secret" dataUsingEncoding:NSUTF8StringEncoding];
  id mockKeychain = OCMClassMock([FIRMessagingKeychain class]);
  [self addTeardownBlock:^{
    [mockKeychain stopMocking];
  }];
  OCMStub([mockKeychain sharedInstance]).andReturn(mockKeychain);
  OCMStub([mockKeychain itemWithQuery:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *query = nil;
    [invocation getArgument:&query atIndex:2];
    NSString *service = query[(__bridge id)kSecAttrService];
    CFTypeRef result = NULL;
    if ([service isEqualToString:@"com.google.iid.checkin"]) {
#if TARGET_OS_OSX || TARGET_OS_WATCH
      result = CFBridgingRetain(checkinData);
#else
      result = CFBridgingRetain(@[ @{(__bridge id)kSecValueData : checkinData} ]);
#endif
    }
    [invocation setReturnValue:&result];
  });
  OCMReject([mockKeychain removeItemWithQuery:OCMOCK_ANY handler:OCMOCK_ANY]);

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
  FIRMessagingTokenManager *tokenManager =
      [[FIRMessagingTokenManager alloc] initWithHeartbeatLogger:nil
                                           autoInitEnabledBlock:^BOOL {
                                             return NO;
                                           }];
#pragma clang diagnostic pop

  XCTAssertFalse([tokenManager.authService hasCheckinPlist]);
  XCTAssertEqualObjects(tokenManager.authService.checkinPreferences.deviceID, @"old-device-id");
  XCTAssertEqualObjects(tokenManager.authService.checkinPreferences.secretToken, @"old-secret");
  XCTAssertEqual(tokenManager.tokenOperations.operationCount, 0U);
  OCMVerifyAll(mockKeychain);
}

- (void)testDeferredResetCredentialsRunsOnExplicitTokenFetchWhenAutoInitDisabled {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(NO);
  OCMStub([_mockMessaging isInstallationIdEnabled]).andReturn(NO);
  FIRMessagingCheckinPreferences *checkinPreferences =
      [[FIRMessagingCheckinPreferences alloc] initWithDeviceID:@"test-auth-id"
                                                   secretToken:@"test-secret"];
  OCMStub([_mockAuthService checkinPreferences]).andReturn(checkinPreferences);
  OCMStub([_mockCheckinStore hasCheckinPlist]).andReturn(NO);

  // Startup reset is deferred while auto-init is disabled.
  [_messaging.tokenManager resetCredentialsIfNeeded];
  XCTAssertEqual(_messaging.tokenManager.tokenOperations.operationCount, 0U);

  // Explicit token fetch must run the deferred credential reset before fetching checkin info.
  __block NSInteger step = 0;
  __block NSInteger resetStep = 0;
  __block NSInteger deleteOpStep = 0;
  __block NSInteger fetchCheckinStep = 0;

  OCMExpect([_mockCheckinStore removeCheckinPreferencesWithHandler:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        resetStep = ++step;
        __unsafe_unretained void (^handler)(NSError *error) = nil;
        [invocation getArgument:&handler atIndex:2];
        handler(nil);
      });
  OCMExpect(
      [_mockTokenManager didDeleteFCMScopedTokensForCheckin:[OCMArg isEqual:checkinPreferences]])
      .andDo(^(NSInvocation *invocation) {
        deleteOpStep = ++step;
      });
  OCMExpect([_mockAuthService fetchCheckinInfoWithHandler:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        fetchCheckinStep = ++step;
      });

  NSData *APNSToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  [_messaging.tokenManager
      tokenWithAuthorizedEntity:@"123456789123"
                          scope:kFIRMessagingDefaultTokenScope
                        options:@{kFIRMessagingTokenOptionsAPNSKey : APNSToken}
                        handler:^(NSString *_Nullable token, NSError *_Nullable error){
                        }];

  OCMVerifyAll(_mockCheckinStore);
  OCMVerifyAll(_mockTokenManager);
  OCMVerifyAll(_mockAuthService);
  XCTAssertEqual(resetStep, 1);
  XCTAssertEqual(deleteOpStep, 2);
  XCTAssertEqual(fetchCheckinStep, 3);
}

- (void)testDeferredResetCredentialsRunsOnExplicitDeleteTokenWhenAutoInitDisabled {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(NO);
  OCMStub([_mockMessaging isInstallationIdEnabled]).andReturn(NO);
  FIRMessagingCheckinPreferences *checkinPreferences =
      [[FIRMessagingCheckinPreferences alloc] initWithDeviceID:@"test-auth-id"
                                                   secretToken:@"test-secret"];
  OCMStub([_mockAuthService checkinPreferences]).andReturn(checkinPreferences);
  OCMStub([_mockCheckinStore hasCheckinPlist]).andReturn(NO);

  // Startup reset is deferred while auto-init is disabled.
  [_messaging.tokenManager resetCredentialsIfNeeded];

  id completionArg = [OCMArg invokeBlockWithArgs:[NSNull null], nil];
  OCMExpect([_mockCheckinStore removeCheckinPreferencesWithHandler:completionArg]);
  OCMExpect(
      [_mockTokenManager didDeleteFCMScopedTokensForCheckin:[OCMArg isEqual:checkinPreferences]])
      .andDo(nil);

  id mockOperation = OCMClassMock([FIRMessagingTokenOperation class]);
  OCMStub([_mockTokenManager
              createDeleteOperationWithAuthorizedEntity:@"123456789123"
                                                  scope:kFIRMessagingDefaultTokenScope
                                     checkinPreferences:OCMOCK_ANY
                                             instanceID:@"fake-fid"
                                                 action:FIRMessagingTokenActionDeleteToken])
      .andReturn(mockOperation);
  id mockOperationQueue = OCMClassMock([NSOperationQueue class]);
  OCMExpect([mockOperationQueue addOperation:mockOperation]);
  OCMStub([_mockTokenManager tokenOperations]).andReturn(mockOperationQueue);

  [_messaging.tokenManager deleteTokenWithAuthorizedEntity:@"123456789123"
                                                     scope:kFIRMessagingDefaultTokenScope
                                                instanceID:@"fake-fid"
                                                   handler:^(NSError *_Nullable error){
                                                   }];

  OCMVerifyAll(_mockCheckinStore);
  OCMVerifyAll(_mockTokenManager);
  OCMVerifyAll(mockOperationQueue);
}

- (void)testTokenAndRequestIfNotExistCallsTokenWithAuthorizedEntityWhenCachedTokenIsV4 {
  OCMStub([_mockMessaging isInstallationIdEnabled]).andReturn(YES);

  _messaging.tokenManager.fcmSenderID = @"123456789123";

  FIRMessagingTokenInfo *cachedTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"old-v4-token"
                                                   appVersion:@"1.0"
                                                firebaseAppID:@"app-id"
                                                    tokenType:@"V4"];

  OCMStub([_mockTokenManager cachedTokenInfoWithAuthorizedEntity:@"123456789123"
                                                           scope:kFIRMessagingDefaultTokenScope])
      .andReturn(cachedTokenInfo);

  OCMExpect([_mockTokenManager tokenWithAuthorizedEntity:@"123456789123"
                                                   scope:kFIRMessagingDefaultTokenScope
                                                 options:OCMOCK_ANY
                                                 handler:OCMOCK_ANY]);

  NSString *token = [_messaging.tokenManager tokenAndRequestIfNotExist];

  XCTAssertNil(token);
  OCMVerifyAll(_mockTokenManager);
}

- (void)testTokenAndRequestIfNotExistReturnsCachedV4TokenWhenInstallationIdDisabled {
  OCMStub([_mockMessaging isInstallationIdEnabled]).andReturn(NO);

  _messaging.tokenManager.fcmSenderID = @"123456789123";

  FIRMessagingTokenInfo *cachedTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"cached-v4-token"
                                                   appVersion:@"1.0"
                                                firebaseAppID:@"app-id"
                                                    tokenType:@"V4"];

  OCMStub([_mockTokenManager cachedTokenInfoWithAuthorizedEntity:@"123456789123"
                                                           scope:kFIRMessagingDefaultTokenScope])
      .andReturn(cachedTokenInfo);

  [[_mockTokenManager reject] tokenWithAuthorizedEntity:OCMOCK_ANY
                                                  scope:OCMOCK_ANY
                                                options:OCMOCK_ANY
                                                handler:OCMOCK_ANY];

  NSString *token = [_messaging.tokenManager tokenAndRequestIfNotExist];

  XCTAssertEqualObjects(token, @"cached-v4-token");
  // defaultFCMToken should not be set yet so that updateDefaultFCMToken can detect the change.
  XCTAssertNil([_messaging.tokenManager defaultFCMToken]);
  OCMVerifyAll(_mockTokenManager);
}

- (void)testTokenAndRequestIfNotExistReturnsCachedFIDWhenInstallationIdEnabled {
  OCMStub([_mockMessaging isInstallationIdEnabled]).andReturn(YES);

  _messaging.tokenManager.fcmSenderID = @"123456789123";

  FIRMessagingTokenInfo *cachedTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"fake-cached-fid"
                                                   appVersion:@"1.0"
                                                firebaseAppID:@"app-id"
                                                    tokenType:@"FID"];

  OCMStub([_mockTokenManager cachedTokenInfoWithAuthorizedEntity:@"123456789123"
                                                           scope:kFIRMessagingDefaultTokenScope])
      .andReturn(cachedTokenInfo);

  [[_mockTokenManager reject] tokenWithAuthorizedEntity:OCMOCK_ANY
                                                  scope:OCMOCK_ANY
                                                options:OCMOCK_ANY
                                                handler:OCMOCK_ANY];

  NSString *token = [_messaging.tokenManager tokenAndRequestIfNotExist];

  XCTAssertEqualObjects(token, @"fake-cached-fid");
  // defaultFCMToken should not be set yet so that updateDefaultFCMToken can detect the change.
  XCTAssertNil([_messaging.tokenManager defaultFCMToken]);
  OCMVerifyAll(_mockTokenManager);
}

- (void)testCachedDefaultFCMTokenReturnsNilWithoutRequestingWhenTokenTypeMismatches {
  OCMStub([_mockMessaging isInstallationIdEnabled]).andReturn(YES);
  _messaging.tokenManager.fcmSenderID = @"123456789123";

  FIRMessagingTokenInfo *cachedTokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"old-v4-token"
                                                   appVersion:@"1.0"
                                                firebaseAppID:@"app-id"
                                                    tokenType:@"V4"];
  OCMStub([_mockTokenManager cachedTokenInfoWithAuthorizedEntity:@"123456789123"
                                                           scope:kFIRMessagingDefaultTokenScope])
      .andReturn(cachedTokenInfo);

  [[_mockTokenManager reject] tokenWithAuthorizedEntity:OCMOCK_ANY
                                                  scope:OCMOCK_ANY
                                                options:OCMOCK_ANY
                                                handler:OCMOCK_ANY];

  NSString *token = [_messaging.tokenManager cachedDefaultFCMToken];

  XCTAssertNil(token);
  OCMVerifyAll(_mockTokenManager);
}

#pragma mark - setAPNSToken:withUserInfo:

- (FIRMessagingTokenStore *)tokenStore {
  return [_messaging.tokenManager valueForKey:@"_tokenStore"];
}

/// Saves a default token that was fetched with the given sandbox APNs token.
- (void)cacheDefaultTokenWithSandboxAPNSToken:(NSData *)APNSToken {
  FIRMessagingTokenInfo *tokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"cached-token"
                                                   appVersion:@"1.0"
                                                firebaseAppID:@"app-id"
                                                    tokenType:@"V4"];
  tokenInfo.APNSInfo = [[FIRMessagingAPNSInfo alloc] initWithDeviceToken:APNSToken isSandbox:YES];
  [[self tokenStore] saveTokenInfo:tokenInfo handler:nil];
}

/// Sets a sandbox APNs token, which is what the simulator always uses, so that the tests behave the
/// same on all platforms.
- (void)setSandboxAPNSToken:(NSData *)APNSToken {
  [_messaging.tokenManager
      setAPNSToken:APNSToken
      withUserInfo:@{kFIRMessagingAPNSTokenType : @(FIRMessagingAPNSTokenTypeSandbox)}];
}

/// Matches token options that contain the given sandbox APNs token.
- (id)tokenOptionsWithSandboxAPNSToken:(NSData *)APNSToken {
  return [OCMArg checkWithBlock:^BOOL(NSDictionary *options) {
    return [options[kFIRMessagingTokenOptionsAPNSKey] isEqual:APNSToken] &&
           [options[kFIRMessagingTokenOptionsAPNSIsSandboxKey] isEqual:@YES];
  }];
}

- (void)testSetAPNSTokenReadsCachedTokensOnceAndFetchesDefaultTokenWhenNoTokenIsCached {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(YES);
  NSData *APNSToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  _mockTokenStore = OCMPartialMock([self tokenStore]);
  // Save the installation ID handler instead of calling it, to check what happens synchronously.
  __block FIRInstallationsIDHandler installationIDHandler;
  OCMStub([(FIRInstallations *)_testUtil.mockInstallations
      installationIDWithCompletion:[OCMArg checkWithBlock:^BOOL(id handler) {
        installationIDHandler = [handler copy];
        return YES;
      }]]);
  OCMExpect([_mockTokenManager
                tokenWithAuthorizedEntity:@"123456789123"
                                    scope:kFIRMessagingDefaultTokenScope
                                  options:[self tokenOptionsWithSandboxAPNSToken:APNSToken]
                                  handler:OCMOCK_ANY])
      .andDo(nil);

  [self setSandboxAPNSToken:APNSToken];

  // The cached tokens are read from the keychain only once before `setAPNSToken` returns.
  OCMVerify(times(1), [_mockTokenStore cachedTokenInfos]);
  // No token is cached, so the default token is fetched once the installation ID is available.
  XCTAssertNotNil(installationIDHandler);
  installationIDHandler(@"fake-fid", nil);
  OCMVerifyAll(_mockTokenManager);
  // The callback reads the cached tokens again, since they may have changed by then.
  OCMVerify(times(2), [_mockTokenStore cachedTokenInfos]);
}

- (void)testSetAPNSTokenReadsCachedTokensOnceAndKeepsTokenCachedWithSameAPNSToken {
  // This is the usual case at app launch: the APNs token is the same as when the cached token was
  // fetched.
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(YES);
  NSData *APNSToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  [self cacheDefaultTokenWithSandboxAPNSToken:APNSToken];
  _mockTokenStore = OCMPartialMock([self tokenStore]);

  [self setSandboxAPNSToken:APNSToken];

  // The cached tokens are read from the keychain only once.
  OCMVerify(times(1), [_mockTokenStore cachedTokenInfos]);
  // The cached token is still valid, so it's kept and nothing is fetched.
  XCTAssertNotNil([[self tokenStore] tokenInfoWithAuthorizedEntity:@"123456789123"
                                                             scope:kFIRMessagingDefaultTokenScope]);
  OCMVerify(never(), [(FIRInstallations *)_testUtil.mockInstallations
                         installationIDWithCompletion:OCMOCK_ANY]);
}

- (void)testSetAPNSTokenReadsCachedTokensOnceAndRefetchesTokenInvalidatedByAPNSTokenChange {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(YES);
  NSData *oldAPNSToken = [@"oldAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  NSData *newAPNSToken = [@"newAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  [self cacheDefaultTokenWithSandboxAPNSToken:oldAPNSToken];
  _mockTokenStore = OCMPartialMock([self tokenStore]);
  // Save the installation ID handler instead of calling it, to check what happens synchronously.
  __block FIRInstallationsIDHandler installationIDHandler;
  OCMStub([(FIRInstallations *)_testUtil.mockInstallations
      installationIDWithCompletion:[OCMArg checkWithBlock:^BOOL(id handler) {
        installationIDHandler = [handler copy];
        return YES;
      }]]);
  OCMExpect(
      [_mockTokenManager
          fetchNewTokenWithAuthorizedEntity:@"123456789123"
                                      scope:kFIRMessagingDefaultTokenScope
                                 instanceID:@"fake-fid"
                                    options:[self tokenOptionsWithSandboxAPNSToken:newAPNSToken]
                                    handler:OCMOCK_ANY])
      .andDo(nil);
  // No token is left after the invalidation, so the default token is requested too. Don't let that
  // request run.
  OCMStub([_mockTokenManager tokenWithAuthorizedEntity:OCMOCK_ANY
                                                 scope:OCMOCK_ANY
                                               options:OCMOCK_ANY
                                               handler:OCMOCK_ANY])
      .andDo(nil);

  [self setSandboxAPNSToken:newAPNSToken];

  // The cached tokens are read from the keychain only once before `setAPNSToken` returns.
  OCMVerify(times(1), [_mockTokenStore cachedTokenInfos]);
  // The token fetched with the old APNs token is invalidated, and re-fetched with the new one once
  // the installation ID is available.
  XCTAssertNil([[self tokenStore] tokenInfoWithAuthorizedEntity:@"123456789123"
                                                          scope:kFIRMessagingDefaultTokenScope]);
  XCTAssertNotNil(installationIDHandler);
  installationIDHandler(@"fake-fid", nil);
  OCMVerifyAll(_mockTokenManager);
  // The callback reads the cached tokens again, since they may have changed by then.
  OCMVerify(times(2), [_mockTokenStore cachedTokenInfos]);
}

- (void)testSetAPNSTokenWhenAutoInitDisabledFreshInstallLegacyModeCachesAPNSWithoutNetwork {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(NO);
  OCMStub([_mockMessaging isInstallationIdEnabled]).andReturn(NO);
  NSData *APNSToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];

  OCMReject(
      [(FIRInstallations *)_testUtil.mockInstallations installationIDWithCompletion:OCMOCK_ANY]);
  OCMReject([(FIRInstallations *)_testUtil.mockInstallations authTokenWithCompletion:OCMOCK_ANY]);
  OCMReject([_mockAuthService fetchCheckinInfoWithHandler:OCMOCK_ANY]);
  OCMReject([_mockTokenManager fetchNewTokenWithAuthorizedEntity:OCMOCK_ANY
                                                           scope:OCMOCK_ANY
                                                      instanceID:OCMOCK_ANY
                                                         options:OCMOCK_ANY
                                                         handler:OCMOCK_ANY]);
  OCMReject([_mockTokenManager tokenWithAuthorizedEntity:OCMOCK_ANY
                                                   scope:OCMOCK_ANY
                                                 options:OCMOCK_ANY
                                                 handler:OCMOCK_ANY]);

  [self setSandboxAPNSToken:APNSToken];

  XCTAssertEqualObjects(_messaging.tokenManager.currentAPNSInfo.deviceToken, APNSToken);
  XCTAssertTrue(_messaging.tokenManager.currentAPNSInfo.isSandbox);
  XCTAssertEqual(_messaging.tokenManager.tokenOperations.operationCount, 0U);
  OCMVerifyAll(_testUtil.mockInstallations);
  OCMVerifyAll(_mockAuthService);
  OCMVerifyAll(_mockTokenManager);
}

- (void)testSetAPNSTokenWhenAutoInitDisabledFreshInstallFIDModeCachesAPNSWithoutNetwork {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(NO);
  OCMStub([_mockMessaging isInstallationIdEnabled]).andReturn(YES);
  NSData *APNSToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];

  OCMReject(
      [(FIRInstallations *)_testUtil.mockInstallations installationIDWithCompletion:OCMOCK_ANY]);
  OCMReject([(FIRInstallations *)_testUtil.mockInstallations authTokenWithCompletion:OCMOCK_ANY]);
  OCMReject([_mockAuthService fetchCheckinInfoWithHandler:OCMOCK_ANY]);
  OCMReject([_mockTokenManager fetchNewTokenWithAuthorizedEntity:OCMOCK_ANY
                                                           scope:OCMOCK_ANY
                                                      instanceID:OCMOCK_ANY
                                                         options:OCMOCK_ANY
                                                         handler:OCMOCK_ANY]);
  OCMReject([_mockTokenManager tokenWithAuthorizedEntity:OCMOCK_ANY
                                                   scope:OCMOCK_ANY
                                                 options:OCMOCK_ANY
                                                 handler:OCMOCK_ANY]);

  [self setSandboxAPNSToken:APNSToken];

  XCTAssertEqualObjects(_messaging.tokenManager.currentAPNSInfo.deviceToken, APNSToken);
  XCTAssertTrue(_messaging.tokenManager.currentAPNSInfo.isSandbox);
  XCTAssertEqual(_messaging.tokenManager.tokenOperations.operationCount, 0U);
  OCMVerifyAll(_testUtil.mockInstallations);
  OCMVerifyAll(_mockAuthService);
  OCMVerifyAll(_mockTokenManager);
}

- (void)testSetAPNSTokenWhenAutoInitDisabledTokenRotationLegacyModeCachesAPNSWithoutNetwork {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(NO);
  OCMStub([_mockMessaging isInstallationIdEnabled]).andReturn(NO);
  NSData *oldAPNSToken = [@"oldAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  NSData *newAPNSToken = [@"newAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  [self cacheDefaultTokenWithSandboxAPNSToken:oldAPNSToken];
  [_messaging.tokenManager updateDefaultFCMTokenInMemory:@"cached-token"];

  OCMReject(
      [(FIRInstallations *)_testUtil.mockInstallations installationIDWithCompletion:OCMOCK_ANY]);
  OCMReject([_mockAuthService fetchCheckinInfoWithHandler:OCMOCK_ANY]);
  OCMReject([_mockTokenManager fetchNewTokenWithAuthorizedEntity:OCMOCK_ANY
                                                           scope:OCMOCK_ANY
                                                      instanceID:OCMOCK_ANY
                                                         options:OCMOCK_ANY
                                                         handler:OCMOCK_ANY]);
  OCMReject([_mockTokenManager tokenWithAuthorizedEntity:OCMOCK_ANY
                                                   scope:OCMOCK_ANY
                                                 options:OCMOCK_ANY
                                                 handler:OCMOCK_ANY]);

  [self setSandboxAPNSToken:newAPNSToken];

  XCTAssertEqualObjects(_messaging.tokenManager.currentAPNSInfo.deviceToken, newAPNSToken);
  XCTAssertTrue(_messaging.tokenManager.currentAPNSInfo.isSandbox);
  XCTAssertNil([[self tokenStore] tokenInfoWithAuthorizedEntity:@"123456789123"
                                                          scope:kFIRMessagingDefaultTokenScope]);
  XCTAssertNil(_messaging.tokenManager.defaultFCMToken);
  XCTAssertEqual(_messaging.tokenManager.tokenOperations.operationCount, 0U);
  OCMVerifyAll(_testUtil.mockInstallations);
  OCMVerifyAll(_mockAuthService);
  OCMVerifyAll(_mockTokenManager);
}

- (void)testSetAPNSTokenWhenAutoInitDisabledTokenRotationFIDModeCachesAPNSWithoutNetwork {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(NO);
  OCMStub([_mockMessaging isInstallationIdEnabled]).andReturn(YES);
  NSData *oldAPNSToken = [@"oldAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  NSData *newAPNSToken = [@"newAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  FIRMessagingTokenInfo *tokenInfo =
      [[FIRMessagingTokenInfo alloc] initWithAuthorizedEntity:@"123456789123"
                                                        scope:kFIRMessagingDefaultTokenScope
                                                        token:@"cached-fid"
                                                   appVersion:@"1.0"
                                                firebaseAppID:@"app-id"
                                                    tokenType:@"FID"];
  tokenInfo.APNSInfo = [[FIRMessagingAPNSInfo alloc] initWithDeviceToken:oldAPNSToken
                                                               isSandbox:YES];
  [[self tokenStore] saveTokenInfo:tokenInfo handler:nil];
  [_messaging.tokenManager updateDefaultFCMTokenInMemory:@"cached-fid"];

  OCMReject(
      [(FIRInstallations *)_testUtil.mockInstallations installationIDWithCompletion:OCMOCK_ANY]);
  OCMReject([(FIRInstallations *)_testUtil.mockInstallations authTokenWithCompletion:OCMOCK_ANY]);
  OCMReject([_mockTokenManager fetchNewTokenWithAuthorizedEntity:OCMOCK_ANY
                                                           scope:OCMOCK_ANY
                                                      instanceID:OCMOCK_ANY
                                                         options:OCMOCK_ANY
                                                         handler:OCMOCK_ANY]);
  OCMReject([_mockTokenManager tokenWithAuthorizedEntity:OCMOCK_ANY
                                                   scope:OCMOCK_ANY
                                                 options:OCMOCK_ANY
                                                 handler:OCMOCK_ANY]);

  [self setSandboxAPNSToken:newAPNSToken];

  XCTAssertEqualObjects(_messaging.tokenManager.currentAPNSInfo.deviceToken, newAPNSToken);
  XCTAssertTrue(_messaging.tokenManager.currentAPNSInfo.isSandbox);
  XCTAssertNil([[self tokenStore] tokenInfoWithAuthorizedEntity:@"123456789123"
                                                          scope:kFIRMessagingDefaultTokenScope]);
  XCTAssertNil(_messaging.tokenManager.defaultFCMToken);
  XCTAssertEqual(_messaging.tokenManager.tokenOperations.operationCount, 0U);
  OCMVerifyAll(_testUtil.mockInstallations);
  OCMVerifyAll(_mockTokenManager);
}

/// Requests the default token without an APNs token, which is declined.
- (void)requestDefaultTokenWithoutAPNSToken {
  _messaging.tokenManager.fcmSenderID = @"123456789123";
  [_messaging.tokenManager tokenWithAuthorizedEntity:@"123456789123"
                                               scope:kFIRMessagingDefaultTokenScope
                                             options:nil
                                             handler:^(NSString *token, NSError *error){
                                             }];
}

- (void)testSetAPNSTokenRetriesDefaultTokenRequestDeclinedWithoutAPNSTokenWhenAutoInitDisabled {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(NO);
  [self requestDefaultTokenWithoutAPNSToken];
  XCTAssertTrue(_messaging.tokenManager.hasPendingDefaultTokenRequest);

  NSData *APNSToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
  __block FIRInstallationsIDHandler installationIDHandler;
  OCMStub([(FIRInstallations *)_testUtil.mockInstallations
      installationIDWithCompletion:[OCMArg checkWithBlock:^BOOL(id handler) {
        installationIDHandler = [handler copy];
        return YES;
      }]]);
  OCMExpect([_mockTokenManager
                tokenWithAuthorizedEntity:@"123456789123"
                                    scope:kFIRMessagingDefaultTokenScope
                                  options:[self tokenOptionsWithSandboxAPNSToken:APNSToken]
                                  handler:OCMOCK_ANY])
      .andDo(nil);

  [self setSandboxAPNSToken:APNSToken];

  XCTAssertNotNil(installationIDHandler);
  installationIDHandler(@"fake-fid", nil);
  OCMVerifyAll(_mockTokenManager);
  // The request is only retried once.
  XCTAssertFalse(_messaging.tokenManager.hasPendingDefaultTokenRequest);
}

- (void)testTokenRequestForOtherSenderWithoutAPNSTokenIsNotRetried {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(NO);
  _messaging.tokenManager.fcmSenderID = @"123456789123";
  [_messaging.tokenManager tokenWithAuthorizedEntity:@"987654321987"
                                               scope:kFIRMessagingDefaultTokenScope
                                             options:nil
                                             handler:^(NSString *token, NSError *error){
                                             }];
  XCTAssertFalse(_messaging.tokenManager.hasPendingDefaultTokenRequest);

  [self setSandboxAPNSToken:[@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding]];

  OCMVerify(never(), [(FIRInstallations *)_testUtil.mockInstallations
                         installationIDWithCompletion:OCMOCK_ANY]);
}

- (void)testDeleteTokenBeforeAPNSTokenCancelsPendingDefaultTokenRequest {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(NO);
  [self requestDefaultTokenWithoutAPNSToken];
  XCTAssertTrue(_messaging.tokenManager.hasPendingDefaultTokenRequest);
  // Don't run the delete operation.
  id mockOperationQueue = OCMClassMock([NSOperationQueue class]);
  OCMStub([_mockTokenManager tokenOperations]).andReturn(mockOperationQueue);

  // For example, the app calls `unregister()` before the APNs token arrives.
  [_messaging.tokenManager deleteTokenWithAuthorizedEntity:@"123456789123"
                                                     scope:kFIRMessagingDefaultTokenScope
                                                instanceID:@"fake-fid"
                                                   handler:^(NSError *error){
                                                   }];
  XCTAssertFalse(_messaging.tokenManager.hasPendingDefaultTokenRequest);
  OCMReject([_mockTokenManager tokenWithAuthorizedEntity:OCMOCK_ANY
                                                   scope:OCMOCK_ANY
                                                 options:OCMOCK_ANY
                                                 handler:OCMOCK_ANY]);

  [self setSandboxAPNSToken:[@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding]];

  OCMVerify(never(), [(FIRInstallations *)_testUtil.mockInstallations
                         installationIDWithCompletion:OCMOCK_ANY]);
  OCMVerifyAll(_mockTokenManager);
}

- (void)testDeleteTokenBeforeInstallationIDCompletesCancelsPendingDefaultTokenRequest {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(NO);
  [self requestDefaultTokenWithoutAPNSToken];
  id mockOperationQueue = OCMClassMock([NSOperationQueue class]);
  OCMStub([_mockTokenManager tokenOperations]).andReturn(mockOperationQueue);
  __block FIRInstallationsIDHandler installationIDHandler;
  OCMStub([(FIRInstallations *)_testUtil.mockInstallations
      installationIDWithCompletion:[OCMArg checkWithBlock:^BOOL(id handler) {
        installationIDHandler = [handler copy];
        return YES;
      }]]);
  OCMReject([_mockTokenManager tokenWithAuthorizedEntity:OCMOCK_ANY
                                                   scope:OCMOCK_ANY
                                                 options:OCMOCK_ANY
                                                 handler:OCMOCK_ANY]);

  [self setSandboxAPNSToken:[@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding]];
  XCTAssertNotNil(installationIDHandler);
  // The app unregisters while the installation ID is being fetched.
  [_messaging.tokenManager deleteTokenWithAuthorizedEntity:@"123456789123"
                                                     scope:kFIRMessagingDefaultTokenScope
                                                instanceID:@"fake-fid"
                                                   handler:^(NSError *error){
                                                   }];
  installationIDHandler(@"fake-fid", nil);

  OCMVerifyAll(_mockTokenManager);
}

- (void)testDeleteAllTokensCancelsPendingDefaultTokenRequest {
  OCMStub([_mockMessaging isAutoInitEnabled]).andReturn(NO);
  [self requestDefaultTokenWithoutAPNSToken];
  XCTAssertTrue(_messaging.tokenManager.hasPendingDefaultTokenRequest);

  // The installation ID completion isn't called, so nothing is deleted.
  [_messaging.tokenManager deleteAllTokensWithHandler:^(NSError *error){
  }];

  XCTAssertFalse(_messaging.tokenManager.hasPendingDefaultTokenRequest);
}

- (void)testDeleteAllTokensWithNilHandlerWhenCheckinMissing {
  OCMStub([_mockAuthService checkinPreferences]).andReturn(nil);
  id installationIDArg = [OCMArg invokeBlockWithArgs:@"fake-fid", [NSNull null], nil];
  OCMStub([(FIRInstallations *)_testUtil.mockInstallations
      installationIDWithCompletion:installationIDArg]);

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
  [_messaging.tokenManager deleteAllTokensWithHandler:nil];
#pragma clang diagnostic pop

  XCTestExpectation *mainQueueDrained = [self expectationWithDescription:@"Main queue drained"];
  dispatch_async(dispatch_get_main_queue(), ^{
    [mainQueueDrained fulfill];
  });
  [self waitForExpectations:@[ mainQueueDrained ] timeout:5.0];
}

- (void)testDeleteAllTokensWithDeallocatedTokenManagerAndNilHandler {
  id mockKeychain = OCMClassMock([FIRMessagingKeychain class]);
  OCMStub([mockKeychain sharedInstance]).andReturn(mockKeychain);
  [OCMStub([mockKeychain itemWithQuery:OCMOCK_ANY]) andReturnValue:[NSValue valueWithPointer:NULL]];
  OCMStub([mockKeychain removeItemWithQuery:OCMOCK_ANY handler:OCMOCK_ANY]);
  [self addTeardownBlock:^{
    [mockKeychain stopMocking];
  }];

  __block FIRInstallationsIDHandler installationIDHandler = nil;
  OCMStub([(FIRInstallations *)_testUtil.mockInstallations
      installationIDWithCompletion:[OCMArg checkWithBlock:^BOOL(id handler) {
        installationIDHandler = [handler copy];
        return YES;
      }]]);

  __weak FIRMessagingTokenManager *weakTokenManager = nil;
  @autoreleasepool {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
    FIRMessagingTokenManager *tokenManager =
        [[FIRMessagingTokenManager alloc] initWithHeartbeatLogger:nil];
    weakTokenManager = tokenManager;
    [tokenManager deleteAllTokensWithHandler:nil];
#pragma clang diagnostic pop
    tokenManager = nil;
  }

  XCTAssertNil(weakTokenManager);
  XCTAssertNotNil(installationIDHandler);
  installationIDHandler(@"fake-fid", nil);

  XCTestExpectation *mainQueueDrained = [self expectationWithDescription:@"Main queue drained"];
  dispatch_async(dispatch_get_main_queue(), ^{
    [mainQueueDrained fulfill];
  });
  [self waitForExpectations:@[ mainQueueDrained ] timeout:5.0];
}

- (void)testDeleteAllTokensWhenTokenManagerDeallocatedReportsError {
  id mockKeychain = OCMClassMock([FIRMessagingKeychain class]);
  OCMStub([mockKeychain sharedInstance]).andReturn(mockKeychain);
  [OCMStub([mockKeychain itemWithQuery:OCMOCK_ANY]) andReturnValue:[NSValue valueWithPointer:NULL]];
  OCMStub([mockKeychain removeItemWithQuery:OCMOCK_ANY handler:OCMOCK_ANY]);
  [self addTeardownBlock:^{
    [mockKeychain stopMocking];
  }];

  __block FIRInstallationsIDHandler installationIDHandler = nil;
  OCMStub([(FIRInstallations *)_testUtil.mockInstallations
      installationIDWithCompletion:[OCMArg checkWithBlock:^BOOL(id handler) {
        installationIDHandler = [handler copy];
        return YES;
      }]]);

  XCTestExpectation *handlerCalled = [self expectationWithDescription:@"Handler called with error"];
  __block NSError *receivedError = nil;
  __weak FIRMessagingTokenManager *weakTokenManager = nil;
  @autoreleasepool {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
    FIRMessagingTokenManager *tokenManager =
        [[FIRMessagingTokenManager alloc] initWithHeartbeatLogger:nil];
#pragma clang diagnostic pop
    weakTokenManager = tokenManager;
    [tokenManager deleteAllTokensWithHandler:^(NSError *_Nullable error) {
      receivedError = error;
      [handlerCalled fulfill];
    }];
    tokenManager = nil;
  }

  XCTAssertNil(weakTokenManager);
  XCTAssertNotNil(installationIDHandler);
  installationIDHandler(@"fake-fid", nil);

  [self waitForExpectations:@[ handlerCalled ] timeout:5.0];
  XCTAssertEqualObjects(receivedError.domain, FIRMessagingErrorDomain);
  XCTAssertEqual(receivedError.code, kFIRMessagingErrorCodeInternal);
}

- (void)testDeleteAllTokensWithNilHandlerClearsDefaultFCMToken {
  FIRMessagingCheckinPreferences *checkinPreferences =
      [[FIRMessagingCheckinPreferences alloc] initWithDeviceID:@"test-auth-id"
                                                   secretToken:@"test-secret"];
  OCMStub([_mockAuthService checkinPreferences]).andReturn(checkinPreferences);
  id installationIDArg = [OCMArg invokeBlockWithArgs:@"fake-fid", [NSNull null], nil];
  OCMStub([(FIRInstallations *)_testUtil.mockInstallations
      installationIDWithCompletion:installationIDArg]);

  [_messaging.tokenManager setValue:@"cached-default-token" forKey:@"defaultFCMToken"];
  XCTAssertEqualObjects(_messaging.tokenManager.defaultFCMToken, @"cached-default-token");

  __block FIRMessagingTokenOperationCompletion operationCompletion = nil;
  id mockOperation = OCMClassMock([FIRMessagingTokenOperation class]);
  OCMStub([mockOperation addCompletionHandler:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained FIRMessagingTokenOperationCompletion completion = nil;
    [invocation getArgument:&completion atIndex:2];
    operationCompletion = [completion copy];
  });
  OCMStub([_mockTokenManager
              createDeleteOperationWithAuthorizedEntity:OCMOCK_ANY
                                                  scope:OCMOCK_ANY
                                     checkinPreferences:OCMOCK_ANY
                                             instanceID:OCMOCK_ANY
                                                 action:FIRMessagingTokenActionDeleteTokenAndIID])
      .andReturn(mockOperation);
  id mockOperationQueue = OCMClassMock([NSOperationQueue class]);
  OCMExpect([mockOperationQueue addOperation:mockOperation]);
  OCMStub([_mockTokenManager tokenOperations]).andReturn(mockOperationQueue);

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
  [_messaging.tokenManager deleteAllTokensWithHandler:nil];
#pragma clang diagnostic pop

  OCMVerifyAll(mockOperationQueue);
  XCTAssertNotNil(operationCompletion);
  operationCompletion(FIRMessagingTokenOperationSucceeded, nil, nil);
  XCTAssertNil(_messaging.tokenManager.defaultFCMToken);
}

- (void)testDeleteWithNilHandlerDoesNotCrash {
  OCMStub([_mockAuthService checkinPreferences]).andReturn(nil);
  XCTestExpectation *checkinResetExpectation =
      [self expectationWithDescription:@"Checkin reset completed"];
  OCMStub([_mockAuthService resetCheckinWithHandler:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained void (^resetHandler)(NSError *error) = nil;
    [invocation getArgument:&resetHandler atIndex:2];
    resetHandler(nil);
    [checkinResetExpectation fulfill];
  });
  id installationIDArg = [OCMArg invokeBlockWithArgs:@"fake-fid", [NSNull null], nil];
  OCMStub([(FIRInstallations *)_testUtil.mockInstallations
      installationIDWithCompletion:installationIDArg]);

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
  [_messaging.tokenManager deleteWithHandler:nil];
#pragma clang diagnostic pop

  [self waitForExpectations:@[ checkinResetExpectation ] timeout:5.0];
}

- (void)testDeallocDuringDeferredCredentialsResetStillCompletesQueuedTokenRequest {
  FIRMessagingBackupExcludedPlist *checkinPlist = [[FIRMessagingBackupExcludedPlist alloc]
      initWithPlistFile:@"g-checkin"
           subDirectory:kFIRMessagingInstanceIDSubDirectoryName];
  [checkinPlist deleteFile:nil];

  NSData *checkinData = [@"old-device-id|old-secret" dataUsingEncoding:NSUTF8StringEncoding];
  __block void (^removeKeychainHandler)(NSError *error) = nil;
  id mockKeychain = OCMClassMock([FIRMessagingKeychain class]);
  [self addTeardownBlock:^{
    [mockKeychain stopMocking];
  }];
  OCMStub([mockKeychain sharedInstance]).andReturn(mockKeychain);
  OCMStub([mockKeychain itemWithQuery:OCMOCK_ANY]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained NSDictionary *query = nil;
    [invocation getArgument:&query atIndex:2];
    NSString *service = query[(__bridge id)kSecAttrService];
    CFTypeRef result = NULL;
    if ([service isEqualToString:@"com.google.iid.checkin"]) {
#if TARGET_OS_OSX || TARGET_OS_WATCH
      result = CFBridgingRetain(checkinData);
#else
      result = CFBridgingRetain(@[ @{(__bridge id)kSecValueData : checkinData} ]);
#endif
    }
    [invocation setReturnValue:&result];
  });
  OCMStub([mockKeychain removeItemWithQuery:OCMOCK_ANY handler:OCMOCK_ANY])
      .andDo(^(NSInvocation *invocation) {
        __unsafe_unretained void (^handler)(NSError *error) = nil;
        [invocation getArgument:&handler atIndex:3];
        removeKeychainHandler = [handler copy];
      });

  XCTestExpectation *handlerCalled = [self expectationWithDescription:@"Handler called with error"];
  __block NSError *receivedError = nil;
  __weak FIRMessagingTokenManager *weakTokenManager = nil;
  @autoreleasepool {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
    FIRMessagingTokenManager *tokenManager =
        [[FIRMessagingTokenManager alloc] initWithHeartbeatLogger:nil
                                             autoInitEnabledBlock:^BOOL {
                                               return NO;
                                             }];
#pragma clang diagnostic pop
    weakTokenManager = tokenManager;
    NSData *apnsToken = [@"fakeAPNSToken" dataUsingEncoding:NSUTF8StringEncoding];
    [tokenManager tokenWithAuthorizedEntity:@"123456789123"
                                      scope:kFIRMessagingDefaultTokenScope
                                    options:@{kFIRMessagingTokenOptionsAPNSKey : apnsToken}
                                    handler:^(NSString *_Nullable token, NSError *_Nullable error) {
                                      receivedError = error;
                                      [handlerCalled fulfill];
                                    }];
    tokenManager = nil;
  }

  XCTAssertNil(weakTokenManager);
  XCTAssertNotNil(removeKeychainHandler);
  removeKeychainHandler(nil);

  [self waitForExpectations:@[ handlerCalled ] timeout:5.0];
  XCTAssertEqualObjects(receivedError.domain, FIRMessagingErrorDomain);
  XCTAssertEqual(receivedError.code, kFIRMessagingErrorCodeInternal);
}

@end
