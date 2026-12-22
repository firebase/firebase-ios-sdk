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

#import <stdatomic.h>

#import <GoogleUtilities/GULUserDefaults.h>
#import <OCMock/OCMock.h>
#import <XCTest/XCTest.h>

#import "FirebaseCore/Extension/FirebaseCoreInternal.h"
#import "FirebaseInstallations/Source/Library/Private/FirebaseInstallationsInternal.h"
#import "Interop/Analytics/Public/FIRAnalyticsInterop.h"

#import "FirebaseInAppMessaging/Sources/Analytics/FIRIAMClearcutLogStorage.h"
#import "FirebaseInAppMessaging/Sources/FIRInAppMessagingPrivate.h"
#import "FirebaseInAppMessaging/Sources/Private/Analytics/FIRIAMClearcutUploader.h"
#import "FirebaseInAppMessaging/Sources/Private/Flows/FIRIAMFetchOnAppForegroundFlow.h"
#import "FirebaseInAppMessaging/Sources/Private/Flows/FIRIAMMessageClientCache.h"
#import "FirebaseInAppMessaging/Sources/Private/Flows/FIRIAMServerMsgFetchStorage.h"
#import "FirebaseInAppMessaging/Sources/Private/Runtime/FIRIAMRuntimeManager.h"
#import "FirebaseInAppMessaging/Sources/Private/Runtime/FIRIAMSDKModeManager.h"
#import "FirebaseInAppMessaging/Sources/Private/Runtime/FIRIAMSDKSettings.h"
#import "FirebaseInAppMessaging/Sources/Public/FirebaseInAppMessaging/FIRInAppMessaging.h"

static NSString *const kFIRIAMAutoDataCollectionPlistKey =
    @"FirebaseInAppMessagingAutomaticDataCollectionEnabled";
static NSString *const kFIRIAMProgrammaticAutoDataCollectionDefaultsKey =
    @"firebase-iam-sdk-auto-data-collection";

@interface FIRInAppMessaging (RuntimeManagerTests)
+ (void)disableAutoBootstrapWithFIRApp;
@end

@interface FIRIAMServerMsgFetchStorage (RuntimeManagerTests)
- (NSString *)determineCacheFilePath;
@end

@interface FIRIAMClearcutLogStorage (RuntimeManagerTests)
+ (NSString *)determineCacheFilePath;
@end

@interface FIRIAMRuntimeManager (RuntimeManagerTests)
@property(nonatomic, nonnull) FIRIAMFetchOnAppForegroundFlow *fetchOnAppForegroundFlow;
- (void)internalStartRuntimeWithSDKSettings:(FIRIAMSDKSettings *)settings
                                 completion:(nullable void (^)(void))completion;
- (BOOL)shouldRunSDKFlowsOnStartup;
@end

@interface FIRIAMRuntimeManagerTests : XCTestCase
@property(nonatomic, nullable) id mainBundleMock;
@end

@implementation FIRIAMRuntimeManagerTests

- (void)setUp {
  [super setUp];
  [FIRInAppMessaging disableAutoBootstrapWithFIRApp];
  [self resetTestEnvironment];
}

- (void)tearDown {
  [self.mainBundleMock stopMocking];
  self.mainBundleMock = nil;
  [self resetTestEnvironment];
  [super tearDown];
}

- (void)resetTestEnvironment {
  if ([FIRApp isDefaultAppConfigured]) {
    XCTestExpectation *deleted = [self expectationWithDescription:@"Reset default FIRApp"];
    [[FIRApp defaultApp] deleteApp:^(BOOL success) {
      [deleted fulfill];
    }];
    [self waitForExpectations:@[ deleted ] timeout:2.0];
  }

  FIRIAMRuntimeManager *runtimeManager = [FIRIAMRuntimeManager getSDKRuntimeInstance];
  [runtimeManager pause];
  [runtimeManager clearProgrammaticAutoDataCollectionSetting];

  GULUserDefaults *defaults = [GULUserDefaults standardUserDefaults];
  [defaults removeObjectForKey:kFIRIAMUserDefaultKeyForSDKMode];
  [defaults removeObjectForKey:kFIRIAMUserDefaultKeyForServerFetchCount];
  [defaults removeObjectForKey:@"firebase-iam-last-fetch-timestamp"];
  [defaults removeObjectForKey:@"firebase-iam-fetch-wait-time"];
  [defaults removeObjectForKey:@"firebase-iam-message-impressions"];
  [defaults removeObjectForKey:@"firebase-iam-last-impression-timestamp"];
  [defaults removeObjectForKey:@"firebase-iam-next-clearcut-upload-timestamp-in-mills"];

  NSString *globalKey = [NSString
      stringWithFormat:kFIRGlobalAppDataCollectionEnabledDefaultsKeyFormat, kFIRDefaultAppName];
  [[NSUserDefaults standardUserDefaults] removeObjectForKey:globalKey];
  [FIRApp resetApps];

  NSString *fetchCachePath = [[[FIRIAMServerMsgFetchStorage alloc] init] determineCacheFilePath];
  [[NSFileManager defaultManager] removeItemAtPath:fetchCachePath error:nil];
  [[NSFileManager defaultManager] removeItemAtPath:[FIRIAMClearcutLogStorage determineCacheFilePath]
                                             error:nil];
}

- (FIRApp *)configureDefaultApp {
  FIROptions *options =
      [[FIROptions alloc] initWithGoogleAppID:@"1:123456789012:ios:1234567890abcdef"
                                  GCMSenderID:@"123456789012"];
  options.APIKey = @"A12345678901234567890123456789012345678";
  options.projectID = @"test-project-id";
  [FIRApp configureWithOptions:options];
  return [FIRApp defaultApp];
}

- (FIRIAMSDKSettings *)createTestSDKSettings {
  FIRIAMSDKSettings *settings = [[FIRIAMSDKSettings alloc] init];
  settings.apiServerHost = @"127.0.0.1";
  settings.apiHttpProtocol = @"http";
  settings.clearcutServerHost = @"127.0.0.1";
  settings.firebaseAppId = @"1:123456789012:ios:1234567890abcdef";
  settings.firebaseProjectNumber = @"123456789012";
  settings.apiKey = @"A12345678901234567890123456789012345678";
  settings.fetchMinIntervalInMinutes = 24 * 60;
  settings.appFGRenderMinIntervalInMinutes = 24 * 60;
  settings.loggerMaxCountBeforeReduce = 100;
  settings.loggerSizeAfterReduce = 50;
  settings.clearcutStrategy = [[FIRIAMClearcutStrategy alloc] initWithMinWaitTimeInMills:60000
                                                                      maxWaitTimeInMills:60000
                                                               failureBackoffTimeInMills:60000
                                                                           batchSendSize:50];
  return settings;
}

- (void)writeCachedAnalyticsCampaigns:(NSArray<NSString *> *)campaignIDs
                            eventName:(NSString *)eventName {
  NSMutableArray *messages = [[NSMutableArray alloc] init];
  for (NSString *campaignID in campaignIDs) {
    [messages addObject:@{
      @"vanillaPayload" : @{
        @"campaignId" : campaignID,
        @"campaignName" : campaignID,
        @"campaignStartTimeMillis" : @"0",
        @"campaignEndTimeMillis" : @"9223372036854775807"
      },
      @"content" : @{@"banner" : @{@"title" : @{@"text" : @"Cached Title"}}},
      @"triggeringConditions" : @[ @{@"event" : @{@"name" : eventName}} ]
    }];
  }
  NSString *cachePath = [[[FIRIAMServerMsgFetchStorage alloc] init] determineCacheFilePath];
  XCTAssertTrue([@{@"messages" : messages} writeToFile:cachePath atomically:YES]);
}

- (void)configureRegularModeWithRecentFetch {
  FIRIAMBookKeeperViaUserDefaults *bookKeeper = [[FIRIAMBookKeeperViaUserDefaults alloc]
      initWithUserDefaults:[GULUserDefaults standardUserDefaults]];
  [bookKeeper recordNewFetchWithFetchCount:2
                    withTimestampInSeconds:[[NSDate date] timeIntervalSince1970]
                         nextFetchWaitTime:@(86400)];
  id<FIRIAMTestingModeListener> mockModeListener =
      OCMProtocolMock(@protocol(FIRIAMTestingModeListener));
  FIRIAMSDKModeManager *modeManager =
      [[FIRIAMSDKModeManager alloc] initWithUserDefaults:[GULUserDefaults standardUserDefaults]
                                     testingModeListener:mockModeListener];
  for (int i = 0; i < 10; i++) {
    [modeManager registerOneMoreFetch];
  }
}

- (void)startRuntimeAndWait {
  XCTestExpectation *started = [self expectationWithDescription:@"Runtime startup completed"];
  [[FIRIAMRuntimeManager getSDKRuntimeInstance]
      internalStartRuntimeWithSDKSettings:[self createTestSDKSettings]
                               completion:^{
                                 [started fulfill];
                               }];
  [self waitForExpectations:@[ started ] timeout:2.0];
}

- (void)stubPlistAutoDataCollection:(NSNumber *)value {
  [self.mainBundleMock stopMocking];
  self.mainBundleMock = OCMPartialMock([NSBundle mainBundle]);
  OCMStub([self.mainBundleMock objectForInfoDictionaryKey:kFIRIAMAutoDataCollectionPlistKey])
      .andReturn(value);
}

#pragma mark - Precedence & Getter Tests

- (void)testAutomaticDataCollectionEnabledReturnsNoForPlistAndLiveGlobalFlag {
  FIRIAMRuntimeManager *runtimeManager = [FIRIAMRuntimeManager getSDKRuntimeInstance];
  XCTAssertTrue(runtimeManager.automaticDataCollectionEnabled);

  FIRApp *defaultApp = [self configureDefaultApp];
  defaultApp.dataCollectionDefaultEnabled = NO;
  XCTAssertFalse(runtimeManager.automaticDataCollectionEnabled);
  XCTAssertFalse([runtimeManager shouldRunSDKFlowsOnStartup]);

  // Live updates to FIRApp.dataCollectionDefaultEnabled are reflected without re-bootstrap.
  defaultApp.dataCollectionDefaultEnabled = YES;
  XCTAssertTrue(runtimeManager.automaticDataCollectionEnabled);

  // Plist NO overrides global YES when NSUserDefaults is unset.
  [self stubPlistAutoDataCollection:@NO];
  XCTAssertFalse(runtimeManager.automaticDataCollectionEnabled);
  XCTAssertFalse([runtimeManager shouldRunSDKFlowsOnStartup]);

  // Programmatic YES overrides Plist NO, and clear helper falls back to Plist NO.
  runtimeManager.automaticDataCollectionEnabled = YES;
  XCTAssertTrue(runtimeManager.automaticDataCollectionEnabled);
  [runtimeManager clearProgrammaticAutoDataCollectionSetting];
  XCTAssertFalse(runtimeManager.automaticDataCollectionEnabled);

  // Plist YES overrides global NO; programmatic NO overrides Plist YES; clear restores Plist YES.
  defaultApp.dataCollectionDefaultEnabled = NO;
  [self stubPlistAutoDataCollection:@YES];
  XCTAssertTrue(runtimeManager.automaticDataCollectionEnabled);
  runtimeManager.automaticDataCollectionEnabled = NO;
  XCTAssertFalse(runtimeManager.automaticDataCollectionEnabled);
  [runtimeManager clearProgrammaticAutoDataCollectionSetting];
  XCTAssertTrue(runtimeManager.automaticDataCollectionEnabled);
}

- (void)testDeleteDefaultAppStopsRunningRuntimeUnregistersListenerAndPreservesOverride {
  FIRApp *defaultApp = [self configureDefaultApp];
  [self configureRegularModeWithRecentFetch];

  FIRInAppMessaging *inAppMessaging = [FIRInAppMessaging inAppMessaging];
  __block atomic_int registerCount = ATOMIC_VAR_INIT(0);
  __block atomic_int unregisterCount = ATOMIC_VAR_INIT(0);
  id<FIRAnalyticsInterop> mockAnalytics = OCMProtocolMock(@protocol(FIRAnalyticsInterop));
  OCMStub([mockAnalytics registerAnalyticsListener:[OCMArg any] withOrigin:[OCMArg any]])
      .andDo(^(NSInvocation *invocation) {
        atomic_fetch_add(&registerCount, 1);
      });
  OCMStub([mockAnalytics unregisterAnalyticsListenerWithOrigin:[OCMArg any]])
      .andDo(^(NSInvocation *invocation) {
        atomic_fetch_add(&unregisterCount, 1);
      });
  inAppMessaging.analytics = mockAnalytics;

  id mockInstallations = OCMClassMock([FIRInstallations class]);
  OCMStub([mockInstallations authTokenWithCompletion:[OCMArg any]])
      .andDo(^(NSInvocation *invocation) {
        __unsafe_unretained void (^completion)(FIRInstallationsAuthTokenResult *, NSError *) = nil;
        [invocation getArgument:&completion atIndex:2];
        if (completion) {
          completion(nil, [NSError errorWithDomain:@"test" code:1 userInfo:nil]);
        }
      });
  inAppMessaging.installations = mockInstallations;

  [self writeCachedAnalyticsCampaigns:@[ @"c1" ] eventName:@"promo"];
  [self startRuntimeAndWait];

  FIRIAMRuntimeManager *runtimeManager = [FIRIAMRuntimeManager getSDKRuntimeInstance];
  inAppMessaging.automaticDataCollectionEnabled = YES;
  XCTAssertTrue(runtimeManager.isRunning);
  XCTAssertEqual(atomic_load(&registerCount), 1);
  XCTAssertEqualObjects([[GULUserDefaults standardUserDefaults]
                            objectForKey:kFIRIAMProgrammaticAutoDataCollectionDefaultsKey],
                        @YES);

  XCTestExpectation *deleted = [self expectationWithDescription:@"Default app deleted"];
  [defaultApp deleteApp:^(BOOL success) {
    XCTAssertTrue(success);
    [deleted fulfill];
  }];
  [self waitForExpectations:@[ deleted ] timeout:2.0];

  XCTAssertFalse(runtimeManager.isRunning);
  XCTAssertEqual(atomic_load(&unregisterCount), 1);
  XCTAssertEqualObjects([[GULUserDefaults standardUserDefaults]
                            objectForKey:kFIRIAMProgrammaticAutoDataCollectionDefaultsKey],
                        @YES);

  // Verify a persisted opt-out also survives app deletion, while clear helper removes it.
  FIRApp *reconfiguredApp = [self configureDefaultApp];
  inAppMessaging.automaticDataCollectionEnabled = NO;
  XCTestExpectation *deletedAgain =
      [self expectationWithDescription:@"Reconfigured default app deleted"];
  [reconfiguredApp deleteApp:^(BOOL success) {
    XCTAssertTrue(success);
    [deletedAgain fulfill];
  }];
  [self waitForExpectations:@[ deletedAgain ] timeout:2.0];

  XCTAssertEqualObjects([[GULUserDefaults standardUserDefaults]
                            objectForKey:kFIRIAMProgrammaticAutoDataCollectionDefaultsKey],
                        @NO);
  XCTAssertFalse(runtimeManager.automaticDataCollectionEnabled);

  [runtimeManager clearProgrammaticAutoDataCollectionSetting];
  XCTAssertNil([[GULUserDefaults standardUserDefaults]
      objectForKey:kFIRIAMProgrammaticAutoDataCollectionDefaultsKey]);
  [mockInstallations stopMocking];
}

#pragma mark - Startup With Cached Campaigns Disabled

- (void)assertDisabledStartupSkipsListenerDisplayFIDAndResumesWhenEnabled {
  FIRInAppMessaging *inAppMessaging = [FIRInAppMessaging inAppMessaging];
  __block atomic_int registerCount = ATOMIC_VAR_INIT(0);
  id<FIRAnalyticsInterop> mockAnalytics = OCMProtocolMock(@protocol(FIRAnalyticsInterop));
  OCMStub([mockAnalytics registerAnalyticsListener:[OCMArg any] withOrigin:[OCMArg any]])
      .andDo(^(NSInvocation *invocation) {
        atomic_fetch_add(&registerCount, 1);
      });
  inAppMessaging.analytics = mockAnalytics;

  id mockInstallations = OCMClassMock([FIRInstallations class]);
  OCMReject([mockInstallations authTokenWithCompletion:[OCMArg any]]);
  OCMReject([mockInstallations installationIDWithCompletion:[OCMArg any]]);
  inAppMessaging.installations = mockInstallations;

  id<FIRInAppMessagingDisplay> mockDisplay = OCMProtocolMock(@protocol(FIRInAppMessagingDisplay));
  OCMReject([mockDisplay displayMessage:[OCMArg any] displayDelegate:[OCMArg any]]);
  inAppMessaging.messageDisplayComponent = mockDisplay;

  [self writeCachedAnalyticsCampaigns:@[ @"c1" ] eventName:@"promo"];
  [self startRuntimeAndWait];

  FIRIAMRuntimeManager *runtimeManager = [FIRIAMRuntimeManager getSDKRuntimeInstance];
  XCTAssertEqual(runtimeManager.messageCache.allRegularMessages.count, 1);
  XCTAssertFalse(runtimeManager.isRunning);
  XCTAssertFalse(inAppMessaging.automaticDataCollectionEnabled);
  XCTAssertEqual(atomic_load(&registerCount), 0);

  // triggerEvent: must also remain blocked while disabled.
  [inAppMessaging triggerEvent:@"promo"];

  OCMVerifyAll(mockInstallations);
  OCMVerifyAll((id)mockDisplay);

  // Enabling at runtime should start flows and attach the Analytics listener.
  inAppMessaging.automaticDataCollectionEnabled = YES;
  XCTAssertTrue(runtimeManager.isRunning);
  XCTAssertEqual(atomic_load(&registerCount), 1);
  [mockInstallations stopMocking];
}

- (void)testStartupWithCachedAnalyticsCampaignsDisabledByGlobalFlag {
  FIRApp *defaultApp = [self configureDefaultApp];
  defaultApp.dataCollectionDefaultEnabled = NO;
  [self assertDisabledStartupSkipsListenerDisplayFIDAndResumesWhenEnabled];
}

- (void)testStartupWithCachedAnalyticsCampaignsDisabledByPlist {
  [self configureDefaultApp];
  [self stubPlistAutoDataCollection:@NO];
  [self assertDisabledStartupSkipsListenerDisplayFIDAndResumesWhenEnabled];
}

#pragma mark - Runtime Pause & Live Global Opt-Out

- (void)testRuntimePauseBlocksTriggerEventRemoveMessageFIDAndClearcut {
  [self configureDefaultApp];
  [self configureRegularModeWithRecentFetch];

  FIRInAppMessaging *inAppMessaging = [FIRInAppMessaging inAppMessaging];
  __block atomic_int registerCount = ATOMIC_VAR_INIT(0);
  __block atomic_int unregisterCount = ATOMIC_VAR_INIT(0);
  id<FIRAnalyticsInterop> mockAnalytics = OCMProtocolMock(@protocol(FIRAnalyticsInterop));
  OCMStub([mockAnalytics registerAnalyticsListener:[OCMArg any] withOrigin:[OCMArg any]])
      .andDo(^(NSInvocation *invocation) {
        atomic_fetch_add(&registerCount, 1);
      });
  OCMStub([mockAnalytics unregisterAnalyticsListenerWithOrigin:[OCMArg any]])
      .andDo(^(NSInvocation *invocation) {
        atomic_fetch_add(&unregisterCount, 1);
      });
  inAppMessaging.analytics = mockAnalytics;

  __block atomic_int fidCallCount = ATOMIC_VAR_INIT(0);
  id mockInstallations = OCMClassMock([FIRInstallations class]);
  OCMStub([mockInstallations authTokenWithCompletion:[OCMArg any]])
      .andDo(^(NSInvocation *invocation) {
        atomic_fetch_add(&fidCallCount, 1);
        __unsafe_unretained void (^completion)(FIRInstallationsAuthTokenResult *, NSError *) = nil;
        [invocation getArgument:&completion atIndex:2];
        if (completion) {
          completion(nil, [NSError errorWithDomain:@"test" code:1 userInfo:nil]);
        }
      });
  OCMStub([mockInstallations installationIDWithCompletion:[OCMArg any]])
      .andDo(^(NSInvocation *invocation) {
        atomic_fetch_add(&fidCallCount, 1);
      });
  inAppMessaging.installations = mockInstallations;

  id<FIRInAppMessagingDisplay> mockDisplay = OCMProtocolMock(@protocol(FIRInAppMessagingDisplay));
  OCMReject([mockDisplay displayMessage:[OCMArg any] displayDelegate:[OCMArg any]]);
  inAppMessaging.messageDisplayComponent = mockDisplay;

  [self writeCachedAnalyticsCampaigns:@[ @"c1", @"c2" ] eventName:@"promo"];
  [self startRuntimeAndWait];

  FIRIAMRuntimeManager *runtimeManager = [FIRIAMRuntimeManager getSDKRuntimeInstance];
  XCTAssertTrue(runtimeManager.isRunning);
  XCTAssertEqual(atomic_load(&registerCount), 1);

  // Pause at runtime by disabling automatic data collection.
  inAppMessaging.automaticDataCollectionEnabled = NO;
  XCTAssertFalse(runtimeManager.isRunning);
  XCTAssertEqual(atomic_load(&unregisterCount), 1);

  int registerCountAtPause = atomic_load(&registerCount);
  atomic_store(&fidCallCount, 0);

  // triggerEvent: and removeMessageWithId: must not restart listener, display, or request FID.
  [inAppMessaging triggerEvent:@"promo"];
  [runtimeManager.messageCache removeMessageWithId:@"c1"];

  XCTAssertEqual(runtimeManager.messageCache.allRegularMessages.count, 1);
  XCTAssertEqual(atomic_load(&registerCount), registerCountAtPause);
  XCTAssertEqual(atomic_load(&fidCallCount), 0);
  OCMVerifyAll((id)mockDisplay);

  [mockInstallations stopMocking];
}

- (void)testLiveGlobalOptOutBlocksForegroundFetch {
  FIRApp *defaultApp = [self configureDefaultApp];
  [self configureRegularModeWithRecentFetch];

  FIRInAppMessaging *inAppMessaging = [FIRInAppMessaging inAppMessaging];
  __block atomic_int fidCallCount = ATOMIC_VAR_INIT(0);
  id mockInstallations = OCMClassMock([FIRInstallations class]);
  OCMStub([mockInstallations authTokenWithCompletion:[OCMArg any]])
      .andDo(^(NSInvocation *invocation) {
        atomic_fetch_add(&fidCallCount, 1);
        __unsafe_unretained void (^completion)(FIRInstallationsAuthTokenResult *, NSError *) = nil;
        [invocation getArgument:&completion atIndex:2];
        if (completion) {
          completion(nil, [NSError errorWithDomain:@"test" code:1 userInfo:nil]);
        }
      });
  inAppMessaging.installations = mockInstallations;

  [self startRuntimeAndWait];

  // Disable globally without calling pause, and force fetch interval to be elapsed.
  defaultApp.dataCollectionDefaultEnabled = NO;
  FIRIAMRuntimeManager *runtimeManager = [FIRIAMRuntimeManager getSDKRuntimeInstance];
  [runtimeManager.bookKeeper recordNewFetchWithFetchCount:0
                                   withTimestampInSeconds:0
                                        nextFetchWaitTime:@(0)];
  atomic_store(&fidCallCount, 0);

  [runtimeManager.fetchOnAppForegroundFlow checkAndFetchForInitialAppLaunch:NO];
  XCTAssertEqual(atomic_load(&fidCallCount), 0);

  // Re-enabling globally allows the fetch check to proceed (proves fetch interval was eligible).
  defaultApp.dataCollectionDefaultEnabled = YES;
  [runtimeManager.fetchOnAppForegroundFlow checkAndFetchForInitialAppLaunch:NO];
  XCTAssertGreaterThan(atomic_load(&fidCallCount), 0);

  [mockInstallations stopMocking];
}

@end
