/*
 * Copyright 2019 Google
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

#import "FirebaseRemoteConfig/Sources/RCNConfigContent.h"

#import "FirebaseRemoteConfig/Sources/Private/FIRRemoteConfig_Private.h"
#import "FirebaseRemoteConfig/Sources/Public/FirebaseRemoteConfig/FIRRemoteConfig.h"
#import "FirebaseRemoteConfig/Sources/RCNConfigConstants.h"
#import "FirebaseRemoteConfig/Sources/RCNConfigDBManager.h"
#import "FirebaseRemoteConfig/Sources/RCNConfigDefines.h"
#import "FirebaseRemoteConfig/Sources/RCNConfigValue_Internal.h"

#import "FirebaseCore/Extension/FirebaseCoreInternal.h"

static NSString *const kAffectedParameterKeys = @"affectedParameterKeys";

@implementation RCNConfigContent {
  /// Active config data that is currently used.
  NSMutableDictionary *_activeConfig;
  /// Pending config (aka Fetched config) data that is latest data from server that might or might
  /// not be applied.
  NSMutableDictionary *_fetchedConfig;
  /// Default config provided by user.
  NSMutableDictionary *_defaultConfig;
  /// Active Personalization metadata that is currently used.
  NSDictionary *_activePersonalization;
  /// Pending Personalization metadata that is latest data from server that might or might not be
  /// applied.
  NSDictionary *_fetchedPersonalization;
  /// Active Rollout metadata that is currently used.
  NSArray<NSDictionary *> *_activeRolloutMetadata;
  /// Pending Rollout metadata that is latest data from server that might or might not be applied.
  NSArray<NSDictionary *> *_fetchedRolloutMetadata;
  /// DBManager
  RCNConfigDBManager *_DBManager;
  /// Current bundle identifier;
  NSString *_bundleIdentifier;
  /// Blocks all config reads until we have read from the database. This only
  /// potentially blocks on the first read. Should be a no-wait for all subsequent reads once we
  /// have data read into memory from the database.
  dispatch_group_t _dispatch_group;
  /// Boolean indicating if initial DB load of fetched,active and default config has succeeded.
  BOOL _isConfigLoadFromDBCompleted;
  /// Boolean indicating that the load from database has initiated at least once.
  BOOL _isDatabaseLoadAlreadyInitiated;
}

/// Default timeout when waiting to read data from database.
const NSTimeInterval kDatabaseLoadTimeoutSecs = 30.0;

/// Singleton instance of RCNConfigContent.
+ (instancetype)sharedInstance {
  static dispatch_once_t onceToken;
  static RCNConfigContent *sharedInstance;
  dispatch_once(&onceToken, ^{
    sharedInstance =
        [[RCNConfigContent alloc] initWithDBManager:[RCNConfigDBManager sharedInstance]];
  });
  return sharedInstance;
}

- (instancetype)init {
  NSAssert(NO, @"Invalid initializer.");
  return nil;
}

/// Designated initializer
- (instancetype)initWithDBManager:(RCNConfigDBManager *)DBManager {
  self = [super init];
  if (self) {
    _activeConfig = [[NSMutableDictionary alloc] init];
    _fetchedConfig = [[NSMutableDictionary alloc] init];
    _defaultConfig = [[NSMutableDictionary alloc] init];
    _activePersonalization = [[NSDictionary alloc] init];
    _fetchedPersonalization = [[NSDictionary alloc] init];
    _activeRolloutMetadata = [[NSArray alloc] init];
    _fetchedRolloutMetadata = [[NSArray alloc] init];
    _bundleIdentifier = [[NSBundle mainBundle] bundleIdentifier];
    if (!_bundleIdentifier) {
      FIRLogNotice(kFIRLoggerRemoteConfig, @"I-RCN000038",
                   @"Main bundle identifier is missing. Remote Config might not work properly.");
      _bundleIdentifier = @"";
    }
    _DBManager = DBManager;
    // Waits for both config and Personalization data to load.
    _dispatch_group = dispatch_group_create();
    [self loadConfigFromMainTable];
  }
  return self;
}

// Blocking call that returns true/false once database load completes / times out.
// @return Initialization status.
- (BOOL)initializationSuccessful {
  RCN_MUST_NOT_BE_MAIN_THREAD();
  BOOL isDatabaseLoadSuccessful = [self checkAndWaitForInitialDatabaseLoad];
  return isDatabaseLoadSuccessful;
}

#pragma mark - database

/// This method is only meant to be called at init time. The underlying logic will need to be
/// reevaluated if the assumption changes at a later time.
- (void)loadConfigFromMainTable {
  if (!_DBManager) {
    return;
  }

  NSAssert(!_isDatabaseLoadAlreadyInitiated, @"Database load has already been initiated");
  _isDatabaseLoadAlreadyInitiated = true;

  dispatch_group_enter(_dispatch_group);
  [_DBManager loadMainWithBundleIdentifier:_bundleIdentifier
                         completionHandler:^(
                             BOOL success, NSDictionary *fetchedConfig, NSDictionary *activeConfig,
                             NSDictionary *defaultConfig, NSDictionary *rolloutMetadata) {
                           @synchronized(self) {
                             self->_fetchedConfig = [fetchedConfig mutableCopy];
                             self->_activeConfig = [activeConfig mutableCopy];
                             self->_defaultConfig = [defaultConfig mutableCopy];
                             self->_fetchedRolloutMetadata =
                                 [rolloutMetadata[@RCNRolloutTableKeyFetchedMetadata] copy];
                             self->_activeRolloutMetadata =
                                 [rolloutMetadata[@RCNRolloutTableKeyActiveMetadata] copy];
                           }
                           dispatch_group_leave(self->_dispatch_group);
                         }];

  // TODO(karenzeng): Refactor personalization to be returned in loadMainWithBundleIdentifier above
  dispatch_group_enter(_dispatch_group);
  [_DBManager
      loadPersonalizationWithCompletionHandler:^(
          BOOL success, NSDictionary *fetchedPersonalization, NSDictionary *activePersonalization,
          NSDictionary *defaultConfig, NSDictionary *rolloutMetadata) {
        @synchronized(self) {
          self->_fetchedPersonalization = [fetchedPersonalization copy];
          self->_activePersonalization = [activePersonalization copy];
        }
        dispatch_group_leave(self->_dispatch_group);
      }];
}

#pragma mark - update
/// This function is for copying dictionary when user set up a default config or when user clicks
/// activate. For now the DBSource can only be Active or Default.
- (void)copyFromDictionary:(NSDictionary *)fromDict
                  toSource:(RCNDBSource)DBSource
              forNamespace:(NSString *)FIRNamespace {
  // Make sure database load has completed.
  [self checkAndWaitForInitialDatabaseLoad];
  NSMutableDictionary *toDict;
  if (!fromDict) {
    FIRLogError(kFIRLoggerRemoteConfig, @"I-RCN000007",
                @"The source dictionary to copy from does not exist.");
    return;
  }
  FIRRemoteConfigSource source = FIRRemoteConfigSourceRemote;
  switch (DBSource) {
    case RCNDBSourceDefault:
      toDict = _defaultConfig;
      source = FIRRemoteConfigSourceDefault;
      break;
    case RCNDBSourceFetched:
      FIRLogWarning(kFIRLoggerRemoteConfig, @"I-RCN000008",
                    @"This shouldn't happen. Destination dictionary should never be pending type.");
      return;
    case RCNDBSourceActive:
      toDict = _activeConfig;
      source = FIRRemoteConfigSourceRemote;
      [toDict removeObjectForKey:FIRNamespace];
      break;
    default:
      toDict = _activeConfig;
      source = FIRRemoteConfigSourceRemote;
      [toDict removeObjectForKey:FIRNamespace];
      break;
  }

  toDict[FIRNamespace] = [[NSMutableDictionary alloc] init];
  NSDictionary *config = fromDict[FIRNamespace];
  NSMutableDictionary<NSString *, NSData *> *entriesToStore =
      [[NSMutableDictionary alloc] initWithCapacity:config.count];
  for (NSString *key in config) {
    if (DBSource == RCNDBSourceDefault) {
      NSObject *value = config[key];
      NSData *valueData;
      if ([value isKindOfClass:[NSData class]]) {
        valueData = (NSData *)value;
      } else if ([value isKindOfClass:[NSString class]]) {
        valueData = [(NSString *)value dataUsingEncoding:NSUTF8StringEncoding];
      } else if ([value isKindOfClass:[NSNumber class]]) {
        NSString *strValue = [(NSNumber *)value stringValue];
        valueData = [(NSString *)strValue dataUsingEncoding:NSUTF8StringEncoding];
      } else if ([value isKindOfClass:[NSDate class]]) {
        NSDateFormatter *dateFormatter = [[NSDateFormatter alloc] init];
        [dateFormatter setDateFormat:@"yyyy-MM-dd HH:mm:ss"];
        NSString *strValue = [dateFormatter stringFromDate:(NSDate *)value];
        valueData = [(NSString *)strValue dataUsingEncoding:NSUTF8StringEncoding];
      } else if ([value isKindOfClass:[NSArray class]]) {
        if ([NSJSONSerialization isValidJSONObject:value]) {
          valueData = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
        }
        if (!valueData) {
          FIRLogError(kFIRLoggerRemoteConfig, @"I-RCN000076", @"Invalid array value for key '%@'",
                      key);
        }
      } else if ([value isKindOfClass:[NSDictionary class]]) {
        if ([NSJSONSerialization isValidJSONObject:value]) {
          valueData = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
        }
        if (!valueData) {
          FIRLogError(kFIRLoggerRemoteConfig, @"I-RCN000077",
                      @"Invalid dictionary value for key '%@'", key);
        }
      } else {
        continue;
      }
      // Skip values that couldn't be converted to data, such as containers that aren't valid JSON.
      if (!valueData) {
        continue;
      }
      toDict[FIRNamespace][key] = [[FIRRemoteConfigValue alloc] initWithData:valueData
                                                                      source:source];
      entriesToStore[key] = valueData;
    } else {
      FIRRemoteConfigValue *value = config[key];
      toDict[FIRNamespace][key] = [[FIRRemoteConfigValue alloc] initWithData:value.dataValue
                                                                      source:source];
      entriesToStore[key] = value.dataValue;
    }
  }
  [_DBManager replaceMainTableWithNamespace:FIRNamespace
                           bundleIdentifier:_bundleIdentifier
                                 fromSource:DBSource
                                    entries:entriesToStore
                          completionHandler:nil];
}

- (void)updateConfigContentWithResponse:(NSDictionary *)response
                           forNamespace:(NSString *)currentNamespace {
  [self updateConfigContentWithResponse:response
                           forNamespace:currentNamespace
                      completionHandler:nil];
}

- (void)updateConfigContentWithResponse:(NSDictionary *)response
                           forNamespace:(NSString *)currentNamespace
                      completionHandler:(void (^)(BOOL success))completionHandler {
  // Make sure database load has completed.
  [self checkAndWaitForInitialDatabaseLoad];
  NSString *state = response[RCNFetchResponseKeyState];

  if (![state isKindOfClass:[NSString class]]) {
    FIRLogError(kFIRLoggerRemoteConfig, @"I-RCN000049",
                @"State field in fetch response is missing or not a string.");
    if (completionHandler) {
      completionHandler(YES);
    }
    return;
  }
  FIRLogDebug(kFIRLoggerRemoteConfig, @"I-RCN000059",
              @"Updating config content from Response for namespace:%@ with state: %@",
              currentNamespace, response[RCNFetchResponseKeyState]);

  if ([state isEqualToString:RCNFetchResponseKeyStateNoChange]) {
    [self handleNoChangeStateForConfigNamespace:currentNamespace];
    if (completionHandler) {
      completionHandler(YES);
    }
    return;
  }

  /// Handle empty config state
  if ([state isEqualToString:RCNFetchResponseKeyStateEmptyConfig]) {
    [self handleEmptyConfigStateForConfigNamespace:currentNamespace
                                 completionHandler:completionHandler];
    return;
  }

  /// Handle no template state.
  if ([state isEqualToString:RCNFetchResponseKeyStateNoTemplate]) {
    [self handleNoTemplateStateForConfigNamespace:currentNamespace
                                completionHandler:completionHandler];
    return;
  }

  /// Handle update state
  if ([state isEqualToString:RCNFetchResponseKeyStateUpdate]) {
    [self handleUpdatePersonalization:response[RCNFetchResponseKeyPersonalizationMetadata]];
    [self handleUpdateRolloutFetchedMetadata:response[RCNFetchResponseKeyRolloutMetadata]];
    [self handleUpdateStateForConfigNamespace:currentNamespace
                                  withEntries:response[RCNFetchResponseKeyEntries]
                            completionHandler:completionHandler];
    return;
  }

  if (completionHandler) {
    completionHandler(YES);
  }
}

- (void)activatePersonalization {
  @synchronized(self) {
    _activePersonalization = _fetchedPersonalization;
  }
  [_DBManager insertOrUpdatePersonalizationConfig:_activePersonalization
                                       fromSource:RCNDBSourceActive];
}

- (void)activateRolloutMetadata:(void (^)(BOOL success))completionHandler {
  @synchronized(self) {
    _activeRolloutMetadata = _fetchedRolloutMetadata;
  }
  [_DBManager insertOrUpdateRolloutTableWithKey:@RCNRolloutTableKeyActiveMetadata
                                          value:_activeRolloutMetadata
                              completionHandler:^(BOOL success, NSDictionary *result) {
                                completionHandler(success);
                              }];
}

#pragma mark State handling
- (void)handleNoChangeStateForConfigNamespace:(NSString *)currentNamespace {
  if (!_fetchedConfig[currentNamespace]) {
    _fetchedConfig[currentNamespace] = [[NSMutableDictionary alloc] init];
  }
}

- (void)handleEmptyConfigStateForConfigNamespace:(NSString *)currentNamespace
                               completionHandler:(void (^)(BOOL success))completionHandler {
  @synchronized(self) {
    if (_fetchedConfig[currentNamespace]) {
      [_fetchedConfig[currentNamespace] removeAllObjects];
    } else {
      // If namespace has empty status and it doesn't exist in _fetchedConfig, we will
      // still add an entry for that namespace. Even if it will not be persisted in database.
      // TODO: Add generics for all collection types.
      _fetchedConfig[currentNamespace] = [[NSMutableDictionary alloc] init];
    }
  }
  if (_DBManager) {
    [_DBManager replaceMainTableWithNamespace:currentNamespace
                             bundleIdentifier:_bundleIdentifier
                                   fromSource:RCNDBSourceFetched
                                      entries:@{}
                            completionHandler:^(BOOL success, NSDictionary *result) {
                              if (completionHandler) {
                                completionHandler(success);
                              }
                            }];
  } else if (completionHandler) {
    completionHandler(YES);
  }
}

- (void)handleNoTemplateStateForConfigNamespace:(NSString *)currentNamespace
                              completionHandler:(void (^)(BOOL success))completionHandler {
  // Remove the namespace.
  @synchronized(self) {
    [_fetchedConfig removeObjectForKey:currentNamespace];
  }
  if (_DBManager) {
    [_DBManager replaceMainTableWithNamespace:currentNamespace
                             bundleIdentifier:_bundleIdentifier
                                   fromSource:RCNDBSourceFetched
                                      entries:@{}
                            completionHandler:^(BOOL success, NSDictionary *result) {
                              if (completionHandler) {
                                completionHandler(success);
                              }
                            }];
  } else if (completionHandler) {
    completionHandler(YES);
  }
}

- (void)handleUpdateStateForConfigNamespace:(NSString *)currentNamespace
                                withEntries:(NSDictionary *)entries
                          completionHandler:(void (^)(BOOL success))completionHandler {
  FIRLogDebug(kFIRLoggerRemoteConfig, @"I-RCN000058", @"Update config in DB for namespace:%@",
              currentNamespace);
  // A missing `entries` is a valid empty config; only a present value with the wrong type is
  // malformed.
  if (entries && ![entries isKindOfClass:[NSDictionary class]]) {
    FIRLogError(kFIRLoggerRemoteConfig, @"I-RCN000079",
                @"Entries field in fetch response is not a dictionary. Update dropped.");
    if (completionHandler) {
      completionHandler(NO);
    }
    return;
  }

  NSMutableDictionary<NSString *, NSData *> *entriesToStore =
      [[NSMutableDictionary alloc] initWithCapacity:entries.count];

  @synchronized(self) {
    if ([_fetchedConfig objectForKey:currentNamespace]) {
      [_fetchedConfig[currentNamespace] removeAllObjects];
    } else {
      _fetchedConfig[currentNamespace] = [[NSMutableDictionary alloc] init];
    }

    // Store the fetched config values.
    for (NSString *key in entries) {
      NSString *value = entries[key];
      if (![key isKindOfClass:[NSString class]] || ![value isKindOfClass:[NSString class]]) {
        FIRLogWarning(kFIRLoggerRemoteConfig, @"I-RCN000082",
                      @"Ignoring invalid value in fetch response for key: %@", key);
        continue;
      }
      NSData *valueData = [value dataUsingEncoding:NSUTF8StringEncoding];
      if (!valueData) {
        continue;
      }
      _fetchedConfig[currentNamespace][key] =
          [[FIRRemoteConfigValue alloc] initWithData:valueData source:FIRRemoteConfigSourceRemote];
      entriesToStore[key] = valueData;
    }
  }

  if (_DBManager) {
    [_DBManager replaceMainTableWithNamespace:currentNamespace
                             bundleIdentifier:_bundleIdentifier
                                   fromSource:RCNDBSourceFetched
                                      entries:entriesToStore
                            completionHandler:^(BOOL success, NSDictionary *result) {
                              if (completionHandler) {
                                completionHandler(success);
                              }
                            }];
  } else if (completionHandler) {
    completionHandler(YES);
  }
}

- (void)handleUpdatePersonalization:(NSDictionary *)metadata {
  if (!metadata) {
    return;
  }
  if (![metadata isKindOfClass:[NSDictionary class]]) {
    FIRLogWarning(kFIRLoggerRemoteConfig, @"I-RCN000080",
                  @"Ignoring invalid personalization metadata in fetch response.");
    return;
  }
  @synchronized(self) {
    _fetchedPersonalization = metadata;
  }
  [_DBManager insertOrUpdatePersonalizationConfig:metadata fromSource:RCNDBSourceFetched];
}

- (void)handleUpdateRolloutFetchedMetadata:(NSArray<NSDictionary *> *)metadata {
  if (metadata && ![metadata isKindOfClass:[NSArray class]]) {
    FIRLogWarning(kFIRLoggerRemoteConfig, @"I-RCN000081",
                  @"Ignoring invalid rollout metadata in fetch response.");
    metadata = nil;
  }
  if (!metadata) {
    metadata = [[NSArray alloc] init];
  }
  @synchronized(self) {
    _fetchedRolloutMetadata = metadata;
  }
  [_DBManager insertOrUpdateRolloutTableWithKey:@RCNRolloutTableKeyFetchedMetadata
                                          value:metadata
                              completionHandler:nil];
}

#pragma mark - getter/setter
- (NSDictionary *)fetchedConfig {
  /// If this is the first time reading the fetchedConfig, we might still be reading it from the
  /// database.
  [self checkAndWaitForInitialDatabaseLoad];
  return _fetchedConfig;
}

- (NSDictionary *)activeConfig {
  /// If this is the first time reading the activeConfig, we might still be reading it from the
  /// database.
  [self checkAndWaitForInitialDatabaseLoad];
  return _activeConfig;
}

- (NSDictionary *)defaultConfig {
  /// If this is the first time reading the fetchedConfig, we might still be reading it from the
  /// database.
  [self checkAndWaitForInitialDatabaseLoad];
  return _defaultConfig;
}

- (NSDictionary *)activePersonalization {
  [self checkAndWaitForInitialDatabaseLoad];
  return _activePersonalization;
}

- (NSArray<NSDictionary *> *)activeRolloutMetadata {
  [self checkAndWaitForInitialDatabaseLoad];
  return _activeRolloutMetadata;
}

- (NSDictionary *)getConfigAndMetadataForNamespace:(NSString *)FIRNamespace {
  /// If this is the first time reading the active metadata, we might still be reading it from the
  /// database.
  [self checkAndWaitForInitialDatabaseLoad];
  return @{
    RCNFetchResponseKeyEntries : _activeConfig[FIRNamespace] ?: @{},
    RCNFetchResponseKeyPersonalizationMetadata : _activePersonalization ?: @{}
  };
}

/// We load the database async at init time. Block all further calls to active/fetched/default
/// configs until load is done.
/// @return Database load completion status.
- (BOOL)checkAndWaitForInitialDatabaseLoad {
  /// Wait until load is done. This should be a no-op for subsequent calls.
  if (!_isConfigLoadFromDBCompleted) {
    intptr_t isErrorOrTimeout = dispatch_group_wait(
        _dispatch_group,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kDatabaseLoadTimeoutSecs * NSEC_PER_SEC)));
    if (isErrorOrTimeout) {
      FIRLogError(kFIRLoggerRemoteConfig, @"I-RCN000048",
                  @"Timed out waiting for fetched config to be loaded from DB");
      return false;
    }
    _isConfigLoadFromDBCompleted = true;
  }
  return true;
}

/// Load active and fetched experiment payloads asynchronously.
- (void)loadExperimentsPayloadsWithCompletion:
    (void (^)(NSDictionary<NSString *, NSMutableArray<NSData *> *> *payloads))completion {
  if (!_DBManager) {
    if (completion) {
      completion(@{
        @RCNExperimentTableKeyPayload : [[NSMutableArray alloc] init],
        @RCNExperimentTableKeyActivePayload : [[NSMutableArray alloc] init]
      });
    }
    return;
  }

  __weak RCNConfigContent *weakSelf = self;
  [_DBManager loadExperimentWithCompletionHandler:^(BOOL success, NSDictionary *result) {
    RCNConfigContent *strongSelf = weakSelf;
    if (!strongSelf) {
      if (completion) {
        completion(@{
          @RCNExperimentTableKeyPayload : [[NSMutableArray alloc] init],
          @RCNExperimentTableKeyActivePayload : [[NSMutableArray alloc] init]
        });
      }
      return;
    }

    NSMutableArray *activeExperimentPayloads = [[NSMutableArray alloc] init];
    NSMutableArray *experimentPayloads = [[NSMutableArray alloc] init];

    if (success && result) {
      experimentPayloads =
          [result[@RCNExperimentTableKeyPayload] mutableCopy] ?: experimentPayloads;
      activeExperimentPayloads =
          [result[@RCNExperimentTableKeyActivePayload] mutableCopy] ?: activeExperimentPayloads;
    }

    NSDictionary *payloads = @{
      @RCNExperimentTableKeyPayload : experimentPayloads,
      @RCNExperimentTableKeyActivePayload : activeExperimentPayloads
    };

    if (completion) {
      completion(payloads);
    }
  }];
}

/// Creates a map where the key is the config key and the value is the experiment description.
- (NSMutableDictionary *)createExperimentsMap:(NSMutableArray<NSData *> *)experiments {
  NSMutableDictionary<NSString *, NSMutableDictionary *> *experimentsMap =
      [[NSMutableDictionary alloc] init];

  /// Iterate through all the experiments and check if they contain `affectedParameterKeys`.
  for (NSData *experiment in experiments) {
    NSError *error;
    NSDictionary *experimentJSON =
        [NSJSONSerialization JSONObjectWithData:experiment
                                        options:NSJSONReadingMutableContainers
                                          error:&error];
    if (!error && [experimentJSON isKindOfClass:[NSDictionary class]]) {
      NSArray *configKeys = experimentJSON[kAffectedParameterKeys];
      if ([configKeys isKindOfClass:[NSArray class]]) {
        NSMutableDictionary *experimentCopy = [experimentJSON mutableCopy];
        /// Remove `affectedParameterKeys` because the values come out of order and could affect the
        /// diffing.
        [experimentCopy removeObjectForKey:kAffectedParameterKeys];

        /// Map experiments to config keys.
        for (NSString *key in configKeys) {
          if ([key isKindOfClass:[NSString class]]) {
            [experimentsMap setObject:experimentCopy forKey:key];
          }
        }
      }
    }
  }

  return experimentsMap;
}

- (NSMutableSet<NSString *> *)getKeysAffectedByChangedExperiments:(NSMutableArray *)activePayloads
                                        fetchedExperimentPayloads:
                                            (NSMutableArray *)fetchedPayloads {
  NSMutableSet<NSString *> *changedKeys = [[NSMutableSet alloc] init];

  /// Create config keys to experiments map.
  NSDictionary *activeMap = [self createExperimentsMap:activePayloads];
  NSDictionary *fetchedMap = [self createExperimentsMap:fetchedPayloads];

  /// Combine all unique keys from both maps to iterate exactly once per key
  NSMutableSet *allKeys = [NSMutableSet setWithArray:[activeMap allKeys]];
  [allKeys addObjectsFromArray:[fetchedMap allKeys]];

  for (NSString *key in allKeys) {
    NSDictionary *activeExp = activeMap[key];
    NSDictionary *fetchedExp = fetchedMap[key];

    // If one exists and the other doesn't, or if they both exist but differ
    if (![activeExp isEqual:fetchedExp]) {
      [changedKeys addObject:key];
    }
  }

  return changedKeys;
}

// Compare fetched config with active config and output what has changed
- (void)getConfigUpdateForNamespace:(NSString *)FIRNamespace
                  completionHandler:(void (^)(FIRRemoteConfigUpdate *update))completionHandler {
  NSDictionary *fetchedConfig;
  NSDictionary *activeConfig;
  NSDictionary *fetchedP13n;
  NSDictionary *activeP13n;
  NSArray<NSDictionary *> *fetchedRolloutMetadata;
  NSArray<NSDictionary *> *activeRolloutMetadata;

  // Fully synchronize direct reads of shared state to prevent data races.
  @synchronized(self) {
    fetchedConfig = [self->_fetchedConfig[FIRNamespace] copy] ?: @{};
    activeConfig = [self->_activeConfig[FIRNamespace] copy] ?: @{};
    fetchedP13n = [self->_fetchedPersonalization copy] ?: @{};
    activeP13n = [self->_activePersonalization copy] ?: @{};
    fetchedRolloutMetadata = [self->_fetchedRolloutMetadata copy] ?: @[];
    activeRolloutMetadata = [self->_activeRolloutMetadata copy] ?: @[];
  }

  __weak RCNConfigContent *weakSelf = self;
  [self loadExperimentsPayloadsWithCompletion:^(NSDictionary *experiments) {
    RCNConfigContent *strongSelf = weakSelf;
    if (!strongSelf) {
      if (completionHandler) {
        completionHandler(nil);
      }
      return;
    }

    NSMutableSet<NSString *> *updatedKeys = [[NSMutableSet alloc] init];

    // add new/updated params
    // Note: We use the captured immutable snapshots here safely.
    for (NSString *key in [fetchedConfig allKeys]) {
      if (activeConfig[key] == nil ||
          ![[activeConfig[key] stringValue] isEqualToString:[fetchedConfig[key] stringValue]]) {
        [updatedKeys addObject:key];
      }
    }
    // add deleted params
    for (NSString *key in [activeConfig allKeys]) {
      if (fetchedConfig[key] == nil) {
        [updatedKeys addObject:key];
      }
    }

    // add params with new/updated p13n metadata
    for (NSString *key in [fetchedP13n allKeys]) {
      if (activeP13n[key] == nil || ![activeP13n[key] isEqual:fetchedP13n[key]]) {
        [updatedKeys addObject:key];
      }
    }
    // add params with deleted p13n metadata
    for (NSString *key in [activeP13n allKeys]) {
      if (fetchedP13n[key] == nil) {
        [updatedKeys addObject:key];
      }
    }

    NSDictionary<NSString *, NSDictionary *> *fetchedRollouts =
        [strongSelf getParameterKeyToRolloutMetadata:fetchedRolloutMetadata];
    NSDictionary<NSString *, NSDictionary *> *activeRollouts =
        [strongSelf getParameterKeyToRolloutMetadata:activeRolloutMetadata];

    // add params with new/updated rollout metadata
    for (NSString *key in [fetchedRollouts allKeys]) {
      if (activeRollouts[key] == nil ||
          ![activeRollouts[key] isEqualToDictionary:fetchedRollouts[key]]) {
        [updatedKeys addObject:key];
      }
    }
    // add params with deleted rollout metadata
    for (NSString *key in [activeRollouts allKeys]) {
      if (fetchedRollouts[key] == nil) {
        [updatedKeys addObject:key];
      }
    }

    // add params with updated experiment metadata
    if (experiments) {
      NSMutableSet *experimentKeys = [strongSelf
          getKeysAffectedByChangedExperiments:[experiments
                                                  objectForKey:@RCNExperimentTableKeyActivePayload]
                    fetchedExperimentPayloads:[experiments
                                                  objectForKey:@RCNExperimentTableKeyPayload]];
      [updatedKeys unionSet:experimentKeys];
    }

    FIRRemoteConfigUpdate *configUpdate =
        [[FIRRemoteConfigUpdate alloc] initWithUpdatedKeys:updatedKeys];
    if (completionHandler) {
      completionHandler(configUpdate);
    }
  }];
}

- (NSDictionary<NSString *, NSDictionary *> *)getParameterKeyToRolloutMetadata:
    (NSArray<NSDictionary *> *)rolloutMetadata {
  NSMutableDictionary<NSString *, NSMutableDictionary *> *result =
      [[NSMutableDictionary alloc] init];
  if (![rolloutMetadata isKindOfClass:[NSArray class]]) {
    return @{};
  }
  for (NSDictionary *metadata in rolloutMetadata) {
    if (![metadata isKindOfClass:[NSDictionary class]]) {
      continue;
    }
    NSString *rolloutId = metadata[RCNFetchResponseKeyRolloutID];
    NSString *variantId = metadata[RCNFetchResponseKeyVariantID];
    NSArray<NSString *> *affectedKeys = metadata[RCNFetchResponseKeyAffectedParameterKeys];
    if ([rolloutId isKindOfClass:[NSString class]] && [variantId isKindOfClass:[NSString class]] &&
        [affectedKeys isKindOfClass:[NSArray class]]) {
      for (NSString *key in affectedKeys) {
        if (![key isKindOfClass:[NSString class]]) {
          continue;
        }
        if (result[key]) {
          NSMutableDictionary *rolloutIdToVariantId = result[key];
          [rolloutIdToVariantId setValue:variantId forKey:rolloutId];
        } else {
          NSMutableDictionary *rolloutIdToVariantId = [@{rolloutId : variantId} mutableCopy];
          [result setValue:rolloutIdToVariantId forKey:key];
        }
      }
    }
  }
  return [result copy];
}

@end
