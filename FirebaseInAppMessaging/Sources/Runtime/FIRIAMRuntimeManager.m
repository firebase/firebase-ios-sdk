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

#import <TargetConditionals.h>
#if TARGET_OS_IOS || TARGET_OS_TV || TARGET_OS_VISION

#import <stdatomic.h>

#import <GoogleUtilities/GULUserDefaults.h>

#import "FirebaseCore/Extension/FirebaseCoreInternal.h"

#import "FirebaseInAppMessaging/Sources/Analytics/FIRIAMAnalyticsEventLoggerImpl.h"
#import "FirebaseInAppMessaging/Sources/Analytics/FIRIAMClearcutHttpRequestSender.h"
#import "FirebaseInAppMessaging/Sources/Analytics/FIRIAMClearcutLogStorage.h"
#import "FirebaseInAppMessaging/Sources/FIRCore+InAppMessaging.h"
#import "FirebaseInAppMessaging/Sources/FIRInAppMessagingPrivate.h"
#import "FirebaseInAppMessaging/Sources/Flows/FIRIAMDisplayCheckOnFetchDoneNotificationFlow.h"
#import "FirebaseInAppMessaging/Sources/Private/Analytics/FIRIAMClearcutLogger.h"
#import "FirebaseInAppMessaging/Sources/Private/Analytics/FIRIAMClearcutUploader.h"
#import "FirebaseInAppMessaging/Sources/Private/Analytics/FIRIAMClientInfoFetcher.h"
#import "FirebaseInAppMessaging/Sources/Private/Data/FIRIAMFetchResponseParser.h"
#import "FirebaseInAppMessaging/Sources/Private/Flows/FIRIAMActivityLogger.h"
#import "FirebaseInAppMessaging/Sources/Private/Flows/FIRIAMBookKeeper.h"
#import "FirebaseInAppMessaging/Sources/Private/Flows/FIRIAMDisplayCheckOnAnalyticEventsFlow.h"
#import "FirebaseInAppMessaging/Sources/Private/Flows/FIRIAMDisplayCheckOnAppForegroundFlow.h"
#import "FirebaseInAppMessaging/Sources/Private/Flows/FIRIAMDisplayExecutor.h"
#import "FirebaseInAppMessaging/Sources/Private/Flows/FIRIAMFetchOnAppForegroundFlow.h"
#import "FirebaseInAppMessaging/Sources/Private/Flows/FIRIAMMessageClientCache.h"
#import "FirebaseInAppMessaging/Sources/Private/Flows/FIRIAMMsgFetcherUsingRestful.h"
#import "FirebaseInAppMessaging/Sources/Private/Runtime/FIRIAMRuntimeManager.h"
#import "FirebaseInAppMessaging/Sources/Private/Runtime/FIRIAMSDKModeManager.h"
#import "FirebaseInAppMessaging/Sources/Public/FirebaseInAppMessaging/FIRInAppMessaging.h"

// A enum indicating 3 different possibilities of a setting about auto data collection.
typedef NS_ENUM(NSInteger, FIRIAMAutoDataCollectionSetting) {
  // This indicates that the config is not explicitly set.
  FIRIAMAutoDataCollectionSettingNone = 0,

  // This indicates that the setting explicitly enables the auto data collection.
  FIRIAMAutoDataCollectionSettingEnabled = 1,

  // This indicates that the setting explicitly disables the auto data collection.
  FIRIAMAutoDataCollectionSettingDisabled = 2,
};

@interface FIRIAMRuntimeManager () <FIRIAMTestingModeListener>
@property(nonatomic, nonnull) FIRIAMMsgFetcherUsingRestful *restfulFetcher;
@property(nonatomic, nonnull) FIRIAMDisplayCheckOnAppForegroundFlow *displayOnAppForegroundFlow;
@property(nonatomic, nonnull) FIRIAMDisplayCheckOnFetchDoneNotificationFlow *displayOnFetchDoneFlow;
@property(nonatomic, nonnull)
    FIRIAMDisplayCheckOnAnalyticEventsFlow *displayOnFIRAnalyticEventsFlow;

@property(nonatomic, nonnull) FIRIAMFetchOnAppForegroundFlow *fetchOnAppForegroundFlow;
@property(nonatomic, nonnull) FIRIAMClientInfoFetcher *clientInfoFetcher;
@property(nonatomic, nonnull) FIRIAMFetchResponseParser *responseParser;
@property(nonatomic, nullable) FIRIAMSDKModeManager *sdkModeManager;
@end

static NSString *const _userDefaultsKeyForFIAMProgrammaticAutoDataCollectionSetting =
    @"firebase-iam-sdk-auto-data-collection";

@implementation FIRIAMRuntimeManager {
  // since we allow the SDK feature to be disabled/enabled at runtime, we need a field to track
  // its state on this
  atomic_bool _running;
  BOOL _runtimeInitialized;
  NSUInteger _startupGeneration;
}
+ (FIRIAMRuntimeManager *)getSDKRuntimeInstance {
  static FIRIAMRuntimeManager *managerInstance = nil;
  static dispatch_once_t onceToken;

  dispatch_once(&onceToken, ^{
    managerInstance = [[FIRIAMRuntimeManager alloc] init];
  });

  return managerInstance;
}

- (instancetype)init {
  if (self = [super init]) {
    atomic_init(&_running, NO);
    _runtimeInitialized = NO;
    _startupGeneration = 0;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appDidDelete:)
                                                 name:kFIRAppDeleteNotification
                                               object:nil];
  }
  return self;
}

- (void)dealloc {
  [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (BOOL)isRunning {
  return atomic_load(&_running);
}

- (void)appDidDelete:(NSNotification *)notification {
  NSString *appName = notification.userInfo[kFIRAppNameKey];
  if (![appName isEqualToString:kFIRDefaultAppName]) {
    return;
  }

  @synchronized(self) {
    _startupGeneration += 1;
    _runtimeInitialized = NO;
    self.messageCache.analyticsEventDisplayCheckFlow = nil;
    self.displayExecutor.messageDisplayComponent = nil;
    if (atomic_load(&_running)) {
      atomic_store(&_running, NO);
      [self.fetchOnAppForegroundFlow stop];
      [self.displayOnAppForegroundFlow stop];
      [self.displayOnFetchDoneFlow stop];
      [self.displayOnFIRAnalyticEventsFlow stop];
    }
  }
}

- (void)clearProgrammaticAutoDataCollectionSetting {
  @synchronized(self) {
    [[GULUserDefaults standardUserDefaults]
        removeObjectForKey:_userDefaultsKeyForFIAMProgrammaticAutoDataCollectionSetting];
  }
}

// For protocol FIRIAMTestingModeListener.
- (void)testingModeSwitchedOn {
  FIRLogDebug(kFIRLoggerInAppMessaging, @"I-IAM180015",
              @"Dynamically switch to the display flow for testing mode instance.");

  @synchronized(self) {
    [self.displayOnAppForegroundFlow stop];
    if (atomic_load(&_running) && [self automaticDataCollectionEnabled]) {
      [self.displayOnFetchDoneFlow start];
    }
  }
}

- (FIRIAMAutoDataCollectionSetting)FIAMProgrammaticAutoDataCollectionSetting {
  id settingEntry = [[GULUserDefaults standardUserDefaults]
      objectForKey:_userDefaultsKeyForFIAMProgrammaticAutoDataCollectionSetting];

  if (![settingEntry isKindOfClass:[NSNumber class]]) {
    return FIRIAMAutoDataCollectionSettingNone;
  } else {
    if ([(NSNumber *)settingEntry boolValue]) {
      return FIRIAMAutoDataCollectionSettingEnabled;
    } else {
      return FIRIAMAutoDataCollectionSettingDisabled;
    }
  }
}

// the key for the plist entry to suppress auto start
static NSString *const kFirebaseInAppMessagingAutoDataCollectionKey =
    @"FirebaseInAppMessagingAutomaticDataCollectionEnabled";

- (FIRIAMAutoDataCollectionSetting)FIAMPlistAutoDataCollectionSetting {
  id fiamAutoDataCollectionPlistEntry = [[NSBundle mainBundle]
      objectForInfoDictionaryKey:kFirebaseInAppMessagingAutoDataCollectionKey];

  if ([fiamAutoDataCollectionPlistEntry isKindOfClass:[NSNumber class]]) {
    BOOL fiamDataCollectionEnabledPlistSetting =
        [(NSNumber *)fiamAutoDataCollectionPlistEntry boolValue];

    if (fiamDataCollectionEnabledPlistSetting) {
      return FIRIAMAutoDataCollectionSettingEnabled;
    } else {
      return FIRIAMAutoDataCollectionSettingDisabled;
    }
  } else {
    return FIRIAMAutoDataCollectionSettingNone;
  }
}

// Evaluates automatic data collection using 3-tier descending priority:
//   1. Programmatic runtime setting persisted in UserDefaults.
//   2. FIAM-specific Info.plist setting (`FirebaseInAppMessagingAutomaticDataCollectionEnabled`).
//   3. Live global Firebase setting (`FIRApp.defaultApp.isDataCollectionDefaultEnabled`),
//      defaulting to YES.
- (BOOL)automaticDataCollectionEnabled {
  FIRIAMAutoDataCollectionSetting programmaticSetting =
      [self FIAMProgrammaticAutoDataCollectionSetting];

  if (programmaticSetting != FIRIAMAutoDataCollectionSettingNone) {
    return programmaticSetting == FIRIAMAutoDataCollectionSettingEnabled;
  }

  FIRIAMAutoDataCollectionSetting fiamPlistDataCollectionSetting =
      [self FIAMPlistAutoDataCollectionSetting];
  if (fiamPlistDataCollectionSetting != FIRIAMAutoDataCollectionSettingNone) {
    return fiamPlistDataCollectionSetting == FIRIAMAutoDataCollectionSettingEnabled;
  }

  if ([FIRApp isDefaultAppConfigured]) {
    return [FIRApp defaultApp].isDataCollectionDefaultEnabled;
  }
  return YES;
}

// Sets FIAM's programmatic flag for auto data collection.
- (void)setAutomaticDataCollectionEnabled:(BOOL)automaticDataCollectionEnabled {
  if (automaticDataCollectionEnabled) {
    [self resume];
  } else {
    [self pause];
  }
}

- (BOOL)shouldRunSDKFlowsOnStartup {
  BOOL enabled = [self automaticDataCollectionEnabled];
  if (enabled) {
    FIRLogDebug(kFIRLoggerInAppMessaging, @"I-IAM180010",
                @"FIAM auto data-collection is enabled, start SDK flows.");
  } else {
    FIRLogDebug(kFIRLoggerInAppMessaging, @"I-IAM180013",
                @"FIAM auto data-collection is disabled, do not start SDK flows.");
  }
  return enabled;
}

- (void)resume {
  @synchronized(self) {
    // persist the setting
    [[GULUserDefaults standardUserDefaults]
        setObject:@(YES)
           forKey:_userDefaultsKeyForFIAMProgrammaticAutoDataCollectionSetting];

    if (!atomic_load(&_running)) {
      if (_runtimeInitialized) {
        atomic_store(&_running, YES);
        self.messageCache.analyticsEventDisplayCheckFlow = self.displayOnFIRAnalyticEventsFlow;
        [self.fetchOnAppForegroundFlow start];
        if (self.sdkModeManager.currentMode == FIRIAMSDKModeTesting) {
          [self.displayOnFetchDoneFlow start];
        } else {
          [self.displayOnAppForegroundFlow start];
        }
        [self.messageCache setupAnalyticsEventListening];
        FIRLogDebug(kFIRLoggerInAppMessaging, @"I-IAM180019",
                    @"Start Firebase In-App Messaging flows from inactive.");
      }
    } else {
      FIRLogWarning(kFIRLoggerInAppMessaging, @"I-IAM180004",
                    @"Runtime is already active, resume is just a no-op");
    }
  }
}

- (void)pause {
  @synchronized(self) {
    // persist the setting
    [[GULUserDefaults standardUserDefaults]
        setObject:@(NO)
           forKey:_userDefaultsKeyForFIAMProgrammaticAutoDataCollectionSetting];

    self.messageCache.analyticsEventDisplayCheckFlow = nil;
    if (atomic_load(&_running)) {
      atomic_store(&_running, NO);
      [self.fetchOnAppForegroundFlow stop];
      [self.displayOnAppForegroundFlow stop];
      [self.displayOnFetchDoneFlow stop];
      [self.displayOnFIRAnalyticEventsFlow stop];
      FIRLogDebug(kFIRLoggerInAppMessaging, @"I-IAM180006",
                  @"Shutdown Firebase In-App Messaging flows.");
    } else {
      FIRLogWarning(kFIRLoggerInAppMessaging, @"I-IAM180005",
                    @"No runtime active yet, pause is just a no-op");
    }
  }
}

- (void)setShouldSuppressMessageDisplay:(BOOL)shouldSuppress {
  FIRLogDebug(kFIRLoggerInAppMessaging, @"I-IAM180003", @"Message display suppress set to %@",
              @(shouldSuppress));
  self.displayExecutor.suppressMessageDisplay = shouldSuppress;
}

- (void)startRuntimeWithSDKSettings:(FIRIAMSDKSettings *)settings {
  dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0ul), ^{
    [self internalStartRuntimeWithSDKSettings:settings];
  });
}

- (void)internalStartRuntimeWithSDKSettings:(FIRIAMSDKSettings *)settings {
  [self internalStartRuntimeWithSDKSettings:settings completion:nil];
}

- (void)internalStartRuntimeWithSDKSettings:(FIRIAMSDKSettings *)settings
                                 completion:(nullable void (^)(void))completion {
  FIRIAMTimerWithNSDate *timeFetcher = [[FIRIAMTimerWithNSDate alloc] init];
  NSTimeInterval start = [timeFetcher currentTimestampInSeconds];

  FIRIAMActivityLogger *activityLogger =
      [[FIRIAMActivityLogger alloc] initWithMaxCountBeforeReduce:settings.loggerMaxCountBeforeReduce
                                             withSizeAfterReduce:settings.loggerSizeAfterReduce
                                                     verboseMode:settings.loggerInVerboseMode
                                                   loadFromCache:YES];

  FIRIAMFetchResponseParser *responseParser =
      [[FIRIAMFetchResponseParser alloc] initWithTimeFetcher:timeFetcher];

  FIRIAMBookKeeperViaUserDefaults *bookKeeper = [[FIRIAMBookKeeperViaUserDefaults alloc]
      initWithUserDefaults:[GULUserDefaults standardUserDefaults]];

  FIRIAMMessageClientCache *messageCache =
      [[FIRIAMMessageClientCache alloc] initWithBookkeeper:bookKeeper
                                       usingResponseParser:responseParser];
  FIRIAMServerMsgFetchStorage *fetchResultStorage = [[FIRIAMServerMsgFetchStorage alloc] init];

  FIRInAppMessaging *inAppMessaging = [FIRInAppMessaging inAppMessaging];
  FIRIAMClientInfoFetcher *clientInfoFetcher =
      [[FIRIAMClientInfoFetcher alloc] initWithFirebaseInstallations:inAppMessaging.installations];

  FIRIAMMsgFetcherUsingRestful *restfulFetcher =
      [[FIRIAMMsgFetcherUsingRestful alloc] initWithHost:settings.apiServerHost
                                            HTTPProtocol:settings.apiHttpProtocol
                                                 project:settings.firebaseProjectNumber
                                             firebaseApp:settings.firebaseAppId
                                                  APIKey:settings.apiKey
                                            fetchStorage:fetchResultStorage
                                       instanceIDFetcher:clientInfoFetcher
                                         usingURLSession:nil
                                          responseParser:responseParser];

  // start fetch on app foreground flow
  FIRIAMFetchSetting *fetchSetting = [[FIRIAMFetchSetting alloc] init];
  fetchSetting.fetchMinIntervalInMinutes = settings.fetchMinIntervalInMinutes;

  // start render on app foreground flow
  FIRIAMDisplaySetting *appForegroundDisplaysetting = [[FIRIAMDisplaySetting alloc] init];
  appForegroundDisplaysetting.displayMinIntervalInMinutes =
      settings.appFGRenderMinIntervalInMinutes;

  // clearcut log expires after 14 days: give up on attempting to deliver them any more
  NSInteger ctLogExpiresInSeconds = 14 * 24 * 60 * 60;

  FIRIAMClearcutLogStorage *ctLogStorage =
      [[FIRIAMClearcutLogStorage alloc] initWithExpireAfterInSeconds:ctLogExpiresInSeconds
                                                     withTimeFetcher:timeFetcher];

  FIRIAMClearcutHttpRequestSender *clearcutRequestSender = [[FIRIAMClearcutHttpRequestSender alloc]
      initWithClearcutHost:settings.clearcutServerHost
          usingTimeFetcher:timeFetcher
        withOSMajorVersion:[clientInfoFetcher getOSMajorVersion]];

  FIRIAMClearcutUploader *ctUploader =
      [[FIRIAMClearcutUploader alloc] initWithRequestSender:clearcutRequestSender
                                                timeFetcher:timeFetcher
                                                 logStorage:ctLogStorage
                                              usingStrategy:settings.clearcutStrategy
                                          usingUserDefaults:nil];

  FIRIAMClearcutLogger *clearcutLogger =
      [[FIRIAMClearcutLogger alloc] initWithFBProjectNumber:settings.firebaseProjectNumber
                                                    fbAppId:settings.firebaseAppId
                                          clientInfoFetcher:clientInfoFetcher
                                           usingTimeFetcher:timeFetcher
                                              usingUploader:ctUploader];

  FIRIAMAnalyticsEventLoggerImpl *analyticsEventLogger =
      [[FIRIAMAnalyticsEventLoggerImpl alloc] initWithClearcutLogger:clearcutLogger
                                                    usingTimeFetcher:timeFetcher
                                                   usingUserDefaults:nil
                                                           analytics:inAppMessaging.analytics];

  FIRIAMSDKModeManager *sdkModeManager =
      [[FIRIAMSDKModeManager alloc] initWithUserDefaults:GULUserDefaults.standardUserDefaults
                                     testingModeListener:self];

  FIRIAMActionURLFollower *actionFollower = [FIRIAMActionURLFollower actionURLFollower];

  FIRIAMDisplayExecutor *displayExecutor =
      [[FIRIAMDisplayExecutor alloc] initWithInAppMessaging:inAppMessaging
                                                    setting:appForegroundDisplaysetting
                                               messageCache:messageCache
                                                timeFetcher:timeFetcher
                                                 bookKeeper:bookKeeper
                                          actionURLFollower:actionFollower
                                             activityLogger:activityLogger
                                       analyticsEventLogger:analyticsEventLogger];

  FIRIAMFetchOnAppForegroundFlow *fetchOnAppForegroundFlow =
      [[FIRIAMFetchOnAppForegroundFlow alloc] initWithSetting:fetchSetting
                                                 messageCache:messageCache
                                               messageFetcher:restfulFetcher
                                                  timeFetcher:timeFetcher
                                                   bookKeeper:bookKeeper
                                               activityLogger:activityLogger
                                         analyticsEventLogger:analyticsEventLogger
                                         FIRIAMSDKModeManager:sdkModeManager
                                              displayExecutor:displayExecutor];

  // Setting the message display component and suppression. It's needed in case
  // headless SDK is initialized after the these properties are already set on FIRInAppMessaging.
  displayExecutor.messageDisplayComponent = inAppMessaging.messageDisplayComponent;
  displayExecutor.suppressMessageDisplay = inAppMessaging.messageDisplaySuppressed;

  // Both display flows are created on startup. But they would only be turned on (started) based on
  // the sdk mode for the current instance
  FIRIAMDisplayCheckOnFetchDoneNotificationFlow *displayOnFetchDoneFlow =
      [[FIRIAMDisplayCheckOnFetchDoneNotificationFlow alloc] initWithDisplayFlow:displayExecutor];
  FIRIAMDisplayCheckOnAppForegroundFlow *displayOnAppForegroundFlow =
      [[FIRIAMDisplayCheckOnAppForegroundFlow alloc] initWithDisplayFlow:displayExecutor];
  FIRIAMDisplayCheckOnAnalyticEventsFlow *displayOnFIRAnalyticEventsFlow =
      [[FIRIAMDisplayCheckOnAnalyticEventsFlow alloc] initWithDisplayFlow:displayExecutor];

  NSUInteger generation;
  @synchronized(self) {
    self.messageCache.analyticsEventDisplayCheckFlow = nil;
    if (atomic_load(&_running)) {
      // Runtime has been started previously. Stop all the flows first.
      atomic_store(&_running, NO);
      [self.fetchOnAppForegroundFlow stop];
      [self.displayOnAppForegroundFlow stop];
      [self.displayOnFetchDoneFlow stop];
      [self.displayOnFIRAnalyticEventsFlow stop];
    }

    self.currentSetting = settings;
    self.activityLogger = activityLogger;
    self.responseParser = responseParser;
    self.bookKeeper = bookKeeper;
    self.messageCache = messageCache;
    self.fetchResultStorage = fetchResultStorage;
    self.clientInfoFetcher = clientInfoFetcher;
    self.restfulFetcher = restfulFetcher;
    self.sdkModeManager = sdkModeManager;
    self.displayExecutor = displayExecutor;
    self.fetchOnAppForegroundFlow = fetchOnAppForegroundFlow;
    self.displayOnFetchDoneFlow = displayOnFetchDoneFlow;
    self.displayOnAppForegroundFlow = displayOnAppForegroundFlow;
    self.displayOnFIRAnalyticEventsFlow = displayOnFIRAnalyticEventsFlow;
    _runtimeInitialized = YES;
    _startupGeneration += 1;
    generation = _startupGeneration;
  }

  [messageCache
      loadMessageDataFromServerFetchStorage:fetchResultStorage
                             withCompletion:^(BOOL success) {
                               // start flows regardless whether we can load messages from fetch
                               // storage successfully
                               FIRLogDebug(kFIRLoggerInAppMessaging, @"I-IAM180001",
                                           @"Message loading from fetch storage was done.");

                               BOOL stale = NO;
                               BOOL shouldStart = NO;
                               @synchronized(self) {
                                 if (generation != self->_startupGeneration) {
                                   stale = YES;
                                 } else if ([self shouldRunSDKFlowsOnStartup]) {
                                   messageCache.analyticsEventDisplayCheckFlow =
                                       displayOnFIRAnalyticEventsFlow;
                                   if (!atomic_load(&self->_running)) {
                                     FIRLogDebug(kFIRLoggerInAppMessaging, @"I-IAM180008",
                                                 @"Start SDK runtime components.");
                                     atomic_store(&self->_running, YES);
                                     shouldStart = YES;
                                     [fetchOnAppForegroundFlow start];
                                     if (sdkModeManager.currentMode == FIRIAMSDKModeTesting) {
                                       FIRLogDebug(kFIRLoggerInAppMessaging, @"I-IAM180007",
                                                   @"InAppMessaging testing mode enabled. App "
                                                    "foreground messages will be displayed "
                                                    "following fetch");
                                       [displayOnFetchDoneFlow start];
                                     } else {
                                       FIRLogDebug(kFIRLoggerInAppMessaging, @"I-IAM180020",
                                                   @"Start regular display flow for non-testing "
                                                    "instance mode");
                                       [displayOnAppForegroundFlow start];
                                     }
                                   }
                                   [messageCache setupAnalyticsEventListening];
                                 } else {
                                   FIRLogDebug(kFIRLoggerInAppMessaging, @"I-IAM180009",
                                               @"No FIAM SDK startup due to settings.");
                                 }
                               }

                               if (!stale && shouldStart && atomic_load(&self->_running) &&
                                   [self automaticDataCollectionEnabled]) {
                                 [clientInfoFetcher
                                     fetchFirebaseInstallationDataWithProjectNumber:
                                         settings.firebaseProjectNumber
                                                                     withCompletion:^(
                                                                         NSString *_Nullable FID,
                                                                         NSString
                                                                             *_Nullable FISToken,
                                                                         NSError *_Nullable error) {
                                                                       // Always dump the
                                                                       // installation ID into log
                                                                       // on startup to help
                                                                       // developers to find it for
                                                                       // their app instance.
                                                                       FIRLogDebug(
                                                                           kFIRLoggerInAppMessaging,
                                                                           @"I-IAM180017",
                                                                           @"Starting "
                                                                           @"InAppMessaging "
                                                                           @"runtime "
                                                                           @"with "
                                                                            "Firebase Installation "
                                                                            "ID %@",
                                                                           FID);
                                                                     }];

                                 if (sdkModeManager.currentMode != FIRIAMSDKModeTesting) {
                                   // Simulate app going into foreground on startup
                                   [displayExecutor checkAndDisplayNextAppForegroundMessage];
                                 }

                                 // One-time triggering of checks for both fetch flow
                                 // upon SDK/app startup.
                                 [fetchOnAppForegroundFlow checkAndFetchForInitialAppLaunch:YES];
                               }

                               if (completion) {
                                 completion();
                               }
                             }];

  FIRLogDebug(kFIRLoggerInAppMessaging, @"I-IAM180002",
              @"Firebase In-App Messaging SDK version %@ finished startup in %lf seconds "
               "with these settings: %@",
              [clientInfoFetcher getIAMSDKVersion],
              (double)([timeFetcher currentTimestampInSeconds] - start), settings);
}
@end

#endif  // TARGET_OS_IOS || TARGET_OS_TV || TARGET_OS_VISION
