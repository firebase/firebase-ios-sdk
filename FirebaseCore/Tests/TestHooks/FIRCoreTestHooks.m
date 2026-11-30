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

#import "FirebaseCore/Tests/TestHooks/include/FIRCoreTestHooks.h"

// Internal FirebaseCore classes and test seams. Declared here so the hooks don't depend on
// FirebaseCore's private headers, which go away when FirebaseCore is implemented in Swift.
@interface FIRBundleUtil (CoreTestSeams)
+ (void)setRelevantBundlesForTesting:(nullable NSArray<NSBundle *> *)bundles;
+ (void)setIsAppExtensionForTesting:(nullable NSNumber *)isAppExtension;
@end

@interface FIRAnalyticsConfiguration (CoreTestSeams)
+ (void)setUserDefaultsForTesting:(nullable NSUserDefaults *)userDefaults;
@end

@interface FIRApp (CoreTestSeams)
+ (void)setUserDefaultsForTesting:(nullable NSUserDefaults *)userDefaults;
+ (void)setIsAppExtensionForTesting:(nullable NSNumber *)isAppExtension;
+ (void)setInfoDictionaryForTesting:(nullable NSDictionary<NSString *, id> *)infoDictionary;
+ (void)setHeartbeatLoggerFactoryForTesting:
    (nullable FIRHeartbeatLogger * (^)(NSString *appID))factory;
@end

@interface FIRConfiguration (CoreTestSeams)
+ (void)resetLoggerForTestingWithUserDefaults:(nullable NSUserDefaults *)userDefaults
                              launchArguments:(nullable NSArray<NSString *> *)launchArguments;
+ (void)setLogHandlerForTesting:(nullable void (^)(FIRLoggerLevel level,
                                                   NSString *service,
                                                   NSString *messageCode,
                                                   NSString *message))handler;
@end

@implementation FIROrderedTestSet {
  NSArray *_objects;
}

- (instancetype)initWithOrderedObjects:(NSArray *)objects {
  self = [super init];
  if (self) {
    _objects = [objects copy];
  }
  return self;
}

- (instancetype)initWithObjects:(const id _Nonnull[_Nullable])objects count:(NSUInteger)count {
  return [self initWithOrderedObjects:[NSArray arrayWithObjects:objects count:count]];
}

- (NSUInteger)count {
  return _objects.count;
}

- (nullable id)member:(id)object {
  if (object == nil) {
    return nil;
  }
  NSUInteger index = [_objects indexOfObject:object];
  return index == NSNotFound ? nil : _objects[index];
}

- (NSEnumerator *)objectEnumerator {
  return [_objects objectEnumerator];
}

- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained _Nullable[_Nonnull])buffer
                                    count:(NSUInteger)length {
  return [_objects countByEnumeratingWithState:state objects:buffer count:length];
}

- (id)copyWithZone:(nullable NSZone *)zone {
  // Immutable, so a copy is the same set, which keeps the order.
  return self;
}

@end

/// Returns whether `klass` implements the DEBUG-only test seam `selector`. Passing a non-nil
/// override (`hasValue == YES`) in a non-DEBUG build raises an exception instead of silently
/// ignoring it; passing nil (teardown) is a no-op because defaults are already active.
static BOOL FIRCanCallDebugSeam(Class klass, SEL selector, BOOL hasValue) {
  if ([klass respondsToSelector:selector]) {
    return YES;
  }
  if (hasValue) {
    [NSException raise:NSInternalInconsistencyException
                format:@"+[%@ %@] is only available in DEBUG builds.", NSStringFromClass(klass),
                       NSStringFromSelector(selector)];
  }
  return NO;
}
@implementation FIRCoreTestHooks

+ (void)setRelevantBundles:(nullable NSArray<NSBundle *> *)bundles {
  if (FIRCanCallDebugSeam([FIRBundleUtil class], @selector(setRelevantBundlesForTesting:),
                          bundles != nil)) {
    [FIRBundleUtil setRelevantBundlesForTesting:bundles];
  }
}

+ (void)setUserDefaults:(nullable NSUserDefaults *)userDefaults {
  if (FIRCanCallDebugSeam([FIRApp class], @selector(setUserDefaultsForTesting:),
                          userDefaults != nil)) {
    [FIRApp setUserDefaultsForTesting:userDefaults];
  }
  if (FIRCanCallDebugSeam([FIRAnalyticsConfiguration class], @selector(setUserDefaultsForTesting:),
                          userDefaults != nil)) {
    [FIRAnalyticsConfiguration setUserDefaultsForTesting:userDefaults];
  }
}

+ (void)setIsAppExtension:(nullable NSNumber *)isAppExtension {
  // FIRBundleUtil holds the override for all of FirebaseCore. `+[FIRApp
  // setIsAppExtensionForTesting:]` forwards to it.
  if (FIRCanCallDebugSeam([FIRBundleUtil class], @selector(setIsAppExtensionForTesting:),
                          isAppExtension != nil)) {
    [FIRBundleUtil setIsAppExtensionForTesting:isAppExtension];
  }
}

+ (void)setIsAppExtensionThroughFirebaseApp:(nullable NSNumber *)isAppExtension {
  if (FIRCanCallDebugSeam([FIRApp class], @selector(setIsAppExtensionForTesting:),
                          isAppExtension != nil)) {
    [FIRApp setIsAppExtensionForTesting:isAppExtension];
  }
}

+ (void)setInfoDictionary:(nullable NSDictionary<NSString *, id> *)infoDictionary {
  if (FIRCanCallDebugSeam([FIRApp class], @selector(setInfoDictionaryForTesting:),
                          infoDictionary != nil)) {
    [FIRApp setInfoDictionaryForTesting:infoDictionary];
  }
}

/// The heartbeat loggers created through `+setHeartbeatLogHandler:`, so their stored heartbeats can
/// be removed when recording stops.
static NSMutableArray<FIRHeartbeatLogger *> *sRecordingHeartbeatLoggers;

+ (void)setHeartbeatLogHandler:(nullable void (^)(NSString *appID))handler {
  // Remove the heartbeats that the previous loggers stored. Flushing empties a logger's storage.
  NSArray<FIRHeartbeatLogger *> *previousLoggers;
  @synchronized(self) {
    previousLoggers = sRecordingHeartbeatLoggers;
    sRecordingHeartbeatLoggers = [NSMutableArray array];
  }
  for (FIRHeartbeatLogger *logger in previousLoggers) {
    [logger flushHeartbeatsIntoPayload];
  }

  if (!FIRCanCallDebugSeam([FIRApp class], @selector(setHeartbeatLoggerFactoryForTesting:),
                           handler != nil)) {
    return;
  }
  if (!handler) {
    [FIRApp setHeartbeatLoggerFactoryForTesting:nil];
    return;
  }
  [FIRApp setHeartbeatLoggerFactoryForTesting:^FIRHeartbeatLogger *(NSString *appID) {
    // A real logger, so the app logs heartbeats exactly as it does in production.
    // FIRHeartbeatLogger asks for the user agent each time it logs, which is when the handler is
    // called. A separate storage ID keeps test heartbeats apart from a real app's.
    NSString *storageID = [@"FIRCoreTestHooks-" stringByAppendingString:appID];
    FIRHeartbeatLogger *logger = [[FIRHeartbeatLogger alloc] initWithAppID:storageID
                                                         userAgentProvider:^NSString * {
                                                           handler(appID);
                                                           return @"FIRCoreTestHooks";
                                                         }];
    @synchronized(self) {
      [sRecordingHeartbeatLoggers addObject:logger];
    }
    return logger;
  }];
}

+ (void)registerInternalLibraryWithUncheckedClass:(Class)library
                                             name:(NSString *)name
                                          version:(NSString *)version {
  [FIRApp registerInternalLibrary:library withName:name withVersion:version];
}

+ (BOOL)resetLoggerWithUserDefaults:(nullable NSUserDefaults *)userDefaults
                    launchArguments:(nullable NSArray<NSString *> *)launchArguments {
  // The seam only exists in DEBUG builds.
  SEL selector = @selector(resetLoggerForTestingWithUserDefaults:launchArguments:);
  if (![FIRConfiguration respondsToSelector:selector]) {
    return NO;
  }
  [FIRConfiguration resetLoggerForTestingWithUserDefaults:userDefaults
                                          launchArguments:launchArguments];
  return YES;
}

+ (BOOL)setLogHandler:(nullable void (^)(FIRLoggerLevel level,
                                         NSString *service,
                                         NSString *messageCode,
                                         NSString *message))handler {
  // The seam only exists in DEBUG builds.
  if (![FIRConfiguration respondsToSelector:@selector(setLogHandlerForTesting:)]) {
    return NO;
  }
  [FIRConfiguration setLogHandlerForTesting:handler];
  return YES;
}

+ (nullable FIROptions *)optionsWithContentsOfNullableFile:(nullable NSString *)path {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullable-to-nonnull-conversion"
  return [[FIROptions alloc] initWithContentsOfFile:path];
#pragma clang diagnostic pop
}

+ (void)configureWithNullableOptions:(nullable FIROptions *)options {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullable-to-nonnull-conversion"
  [FIRApp configureWithOptions:options];
#pragma clang diagnostic pop
}

+ (void)configureWithNullableName:(nullable NSString *)name options:(nullable FIROptions *)options {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullable-to-nonnull-conversion"
  [FIRApp configureWithName:name options:options];
#pragma clang diagnostic pop
}

+ (nullable NSException *)exceptionRaisedBy:(NS_NOESCAPE void (^)(void))block {
  @try {
    block();
  } @catch (NSException *exception) {
    return exception;
  }
  return nil;
}

+ (FIRLoggerLevel)objcGetLoggerLevel {
  return FIRGetLoggerLevel();
}

+ (void)objcSetLoggerLevel:(FIRLoggerLevel)level {
  FIRSetLoggerLevel(level);
}

+ (void)objcSetLoggerLevelError {
  FIRSetLoggerLevelError();
}

+ (void)objcSetLoggerLevelWarning {
  FIRSetLoggerLevelWarning();
}

+ (void)objcSetLoggerLevelNotice {
  FIRSetLoggerLevelNotice();
}

+ (void)objcSetLoggerLevelDebug {
  FIRSetLoggerLevelDebug();
}

+ (BOOL)objcIsLoggableLevel:(FIRLoggerLevel)level analyticsComponent:(BOOL)analyticsComponent {
  return FIRIsLoggableLevel(level, analyticsComponent);
}

+ (BOOL)objcIsLoggableLevelError {
  return FIRIsLoggableLevelError();
}

+ (BOOL)objcIsLoggableLevelWarning {
  return FIRIsLoggableLevelWarning();
}

+ (BOOL)objcIsLoggableLevelNotice {
  return FIRIsLoggableLevelNotice();
}

+ (BOOL)objcIsLoggableLevelDebug {
  return FIRIsLoggableLevelDebug();
}

+ (void)objcSetAnalyticsDebugMode:(BOOL)enabled {
  FIRSetAnalyticsDebugMode(enabled);
}

static void FIRCoreTestHooksCallBasic(FIRLoggerLevel level,
                                      BOOL useSpecific,
                                      NSString *service,
                                      NSString *code,
                                      NSString *format,
                                      ...) {
  va_list args;
  va_start(args, format);
  if (!useSpecific) {
    FIRLogBasic(level, service, code, format, args);
  } else {
    switch (level) {
      case FIRLoggerLevelError:
        FIRLogBasicError(service, code, format, args);
        break;
      case FIRLoggerLevelWarning:
        FIRLogBasicWarning(service, code, format, args);
        break;
      case FIRLoggerLevelNotice:
        FIRLogBasicNotice(service, code, format, args);
        break;
      case FIRLoggerLevelInfo:
        FIRLogBasicInfo(service, code, format, args);
        break;
      case FIRLoggerLevelDebug:
        FIRLogBasicDebug(service, code, format, args);
        break;
    }
  }
  va_end(args);
}

+ (void)objcLogBasicLevel:(FIRLoggerLevel)level
                  service:(NSString *)service
                     code:(NSString *)code
                   format:(NSString *)format
                 argument:(nullable NSString *)argument {
  if (argument != nil) {
    FIRCoreTestHooksCallBasic(level, NO, service, code, format, argument);
  } else {
    FIRCoreTestHooksCallBasic(level, NO, service, code, format);
  }
}

+ (void)objcLogBasicSpecificLevel:(FIRLoggerLevel)level
                          service:(NSString *)service
                             code:(NSString *)code
                           format:(NSString *)format
                         argument:(nullable NSString *)argument {
  if (argument != nil) {
    FIRCoreTestHooksCallBasic(level, YES, service, code, format, argument);
  } else {
    FIRCoreTestHooksCallBasic(level, YES, service, code, format);
  }
}

+ (void)objcLogVariadicSpecificLevel:(FIRLoggerLevel)level
                             service:(NSString *)service
                                code:(NSString *)code
                              format:(NSString *)format
                            argument:(nullable NSString *)argument {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wformat-nonliteral"
  switch (level) {
    case FIRLoggerLevelError:
      FIRLogError(service, code, format, argument);
      break;
    case FIRLoggerLevelWarning:
      FIRLogWarning(service, code, format, argument);
      break;
    case FIRLoggerLevelNotice:
      FIRLogNotice(service, code, format, argument);
      break;
    case FIRLoggerLevelInfo:
      FIRLogInfo(service, code, format, argument);
      break;
    case FIRLoggerLevelDebug:
      FIRLogDebug(service, code, format, argument);
      break;
  }
#pragma clang diagnostic pop
}

+ (NSDictionary<NSString *, NSString *> *)objcExtensionConstants {
  return @{
    @"kFIRDefaultAppName" : kFIRDefaultAppName,
    @"kFIRAppReadyToConfigureSDKNotification" : kFIRAppReadyToConfigureSDKNotification,
    @"kFIRAppDeleteNotification" : kFIRAppDeleteNotification,
    @"kFIRAppIsDefaultAppKey" : kFIRAppIsDefaultAppKey,
    @"kFIRAppNameKey" : kFIRAppNameKey,
    @"kFIRGoogleAppIDKey" : kFIRGoogleAppIDKey,
    @"kFirebaseCoreErrorDomain" : kFirebaseCoreErrorDomain,
    @"kFIRAPIKey" : kFIRAPIKey,
    @"kFIRGoogleAppID" : kFIRGoogleAppID,
    @"kFIRClientID" : kFIRClientID,
    @"kFIRGCMSenderID" : kFIRGCMSenderID,
    @"kFIRDatabaseURL" : kFIRDatabaseURL,
    @"kFIRStorageBucket" : kFIRStorageBucket,
    @"kFIRBundleID" : kFIRBundleID,
    @"kFIRProjectID" : kFIRProjectID,
    @"kServiceInfoFileName" : kServiceInfoFileName,
    @"kServiceInfoFileType" : kServiceInfoFileType,
    @"kFIRGlobalAppDataCollectionEnabledDefaultsKeyFormat" :
        kFIRGlobalAppDataCollectionEnabledDefaultsKeyFormat,
    @"kFIRGlobalAppDataCollectionEnabledPlistKey" : kFIRGlobalAppDataCollectionEnabledPlistKey,
    @"FIRAuthStateDidChangeInternalNotification" : FIRAuthStateDidChangeInternalNotification,
    @"FIRAuthStateDidChangeInternalNotificationAppKey" :
        FIRAuthStateDidChangeInternalNotificationAppKey,
    @"FIRAuthStateDidChangeInternalNotificationTokenKey" :
        FIRAuthStateDidChangeInternalNotificationTokenKey,
    @"FIRAuthStateDidChangeInternalNotificationUIDKey" :
        FIRAuthStateDidChangeInternalNotificationUIDKey,
    @"kFIRLoggerCore" : kFIRLoggerCore,
    @"kFIRLoggerAnalytics" : kFIRLoggerAnalytics,
    @"kFIRLoggerCrash" : kFIRLoggerCrash,
    @"kFIRLoggerRemoteConfig" : kFIRLoggerRemoteConfig,
  };
}

+ (NSString *)objcAppFirebaseVersion {
  return FIRApp.firebaseVersion;
}

+ (NSString *)objcDeprecatedFirebaseVersion {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  return FIRFirebaseVersion();
#pragma clang diagnostic pop
}

+ (FIRLoggerLevel)objcDeprecatedLoggerLevelMin {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  return FIRLoggerLevelMin;
#pragma clang diagnostic pop
}

+ (FIRLoggerLevel)objcDeprecatedLoggerLevelMax {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  return FIRLoggerLevelMax;
#pragma clang diagnostic pop
}

@end
