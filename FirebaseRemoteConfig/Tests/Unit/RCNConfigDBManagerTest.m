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

#import <OCMock/OCMock.h>
#import <XCTest/XCTest.h>

#import <sqlite3.h>

#import "FirebaseCore/Extension/FirebaseCoreInternal.h"
#import "FirebaseRemoteConfig/Sources/Private/RCNConfigSettings.h"
#import "FirebaseRemoteConfig/Sources/RCNConfigConstants.h"
#import "FirebaseRemoteConfig/Sources/RCNConfigContent.h"
#import "FirebaseRemoteConfig/Sources/RCNConfigDBManager.h"
#import "FirebaseRemoteConfig/Sources/RCNConfigDefines.h"
#import "FirebaseRemoteConfig/Tests/Unit/RCNTestUtilities.h"

@interface RCNConfigDBManager (Test)
- (void)removeDatabaseOnDatabaseQueueAtPath:(NSString *)path;
- (void)insertExperimentTableWithKey:(NSString *)key
                               value:(NSData *)serializedValue
                   completionHandler:(RCNDBCompletion)handler;
- (void)deleteExperimentTableForKey:(NSString *)key;
- (void)createOrOpenDatabase;
- (BOOL)executeQuery:(const char *)SQL withParams:(NSArray *)params;
@end

@interface RCNConfigDBManagerTest : XCTestCase {
  NSString *_DBPath;
}
@property(nonatomic, strong) RCNConfigDBManager *DBManager;
@property(nonatomic, assign) NSTimeInterval expectionTimeout;
@end

@implementation RCNConfigDBManagerTest

- (void)setUp {
  [super setUp];
  // always remove the database at the start of testing
  _DBPath = [RCNTestUtilities remoteConfigPathForTestDatabase];

  _expectionTimeout = 10.0;
  id classMock = OCMClassMock([RCNConfigDBManager class]);
  OCMStub([classMock remoteConfigPathForDatabase]).andReturn(_DBPath);
  _DBManager = [[RCNConfigDBManager alloc] init];
}

- (void)tearDown {
  // Causes crash if main thread exits before the RCNConfigDB queue cleans up
  //  [_DBManager removeDatabaseOnDatabaseQueueAtPath:_DBPath];
}

- (void)testV1NamespaceMigrationToV2Namespace {
  // Write v1 namespace.
  XCTestExpectation *loadConfigContentExpectation =
      [self expectationWithDescription:@"test v1 namespace migration to v2 namespace"];
  NSString *namespace_p = @"testNamespace";
  NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;
  NSMutableDictionary<NSString *, NSData *> *entries = [NSMutableDictionary dictionary];
  for (int i = 0; i <= 100; ++i) {
    NSString *value = [NSString stringWithFormat:@"value%d", i];
    NSString *key = [NSString stringWithFormat:@"key%d", i];
    entries[key] = [value dataUsingEncoding:NSUTF8StringEncoding];
  }

  // Check namespace is updated after database write is completed.
  RCNDBCompletion insertCompletion =
      ^void(BOOL success, NSDictionary<NSString *, NSString *> *result) {
        XCTAssertTrue(success);
        // Migrate to the new namespace.
        [self->_DBManager createOrOpenDatabase];
        [self->_DBManager
            loadMainWithBundleIdentifier:bundleIdentifier
                       completionHandler:^(
                           BOOL loadSuccess,
                           NSDictionary<NSString *, NSDictionary<NSString *, id> *> *fetchedConfig,
                           NSDictionary<NSString *, NSDictionary<NSString *, id> *> *activeConfig,
                           NSDictionary<NSString *, NSDictionary<NSString *, id> *> *defaultConfig,
                           NSDictionary *unusedRolloutMetadata) {
                         XCTAssertTrue(loadSuccess);
                         NSString *fullyQualifiedNamespace =
                             [NSString stringWithFormat:@"%@:%@", namespace_p, kFIRDefaultAppName];
                         XCTAssertNotNil(fetchedConfig[fullyQualifiedNamespace]);
                         XCTAssertEqual([fetchedConfig[fullyQualifiedNamespace] count], 101U);
                         XCTAssertEqual([fetchedConfig[namespace_p] count], 0);
                         if (loadSuccess) {
                           [loadConfigContentExpectation fulfill];
                         }
                       }];
      };
  [_DBManager replaceMainTableWithNamespace:namespace_p
                           bundleIdentifier:bundleIdentifier
                                 fromSource:RCNDBSourceFetched
                                    entries:entries
                          completionHandler:insertCompletion];

  [self waitForExpectationsWithTimeout:_expectionTimeout
                               handler:^(NSError *error) {
                                 XCTAssertNil(error);
                               }];
}

- (void)testWriteAndLoadMainTableResult {
  XCTestExpectation *loadConfigContentExpectation =
      [self expectationWithDescription:@"Write and read metadata in database serializedly"];
  NSString *namespace_p = @"namespace_1";
  NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;
  NSMutableDictionary<NSString *, NSData *> *entries = [NSMutableDictionary dictionary];
  for (int i = 0; i <= 100; ++i) {
    NSString *value = [NSString stringWithFormat:@"value%d", i];
    NSString *key = [NSString stringWithFormat:@"key%d", i];
    entries[key] = [value dataUsingEncoding:NSUTF8StringEncoding];
  }

  // check DB write correctly
  RCNDBCompletion insertCompletion = ^void(BOOL success, NSDictionary *result) {
    XCTAssertTrue(success);
    // check DB read correctly
    [self->_DBManager
        loadMainWithBundleIdentifier:bundleIdentifier
                   completionHandler:^(BOOL success, NSDictionary *fetchedConfig,
                                       NSDictionary *activeConfig, NSDictionary *defaultConfig,
                                       NSDictionary *unusedRolloutMetadata) {
                     NSMutableDictionary *res = [fetchedConfig mutableCopy];
                     XCTAssertTrue(success);
                     FIRRemoteConfigValue *value = res[namespace_p][@"key100"];
                     XCTAssertEqualObjects(value.stringValue, @"value100");
                     if (success) {
                       [loadConfigContentExpectation fulfill];
                     }
                   }];
  };
  [_DBManager replaceMainTableWithNamespace:namespace_p
                           bundleIdentifier:bundleIdentifier
                                 fromSource:RCNDBSourceFetched
                                    entries:entries
                          completionHandler:insertCompletion];

  [self waitForExpectationsWithTimeout:_expectionTimeout
                               handler:^(NSError *error) {
                                 XCTAssertNil(error);
                               }];
}

- (void)testWriteAndLoadMetadataResult {
  XCTestExpectation *writeAndLoadMetadataExpectation =
      [self expectationWithDescription:@"Write and load metadata in database successfully"];
  NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;
  NSString *namespace = @"test_namespace";
  NSTimeInterval lastFetchTimestamp = [NSDate date].timeIntervalSince1970;

  NSDictionary *deviceContext =
      @{@"app_version" : @"1.0.1", @"app_build" : @"1.0.1.11", @"os_version" : @"iOS9.1"};
  NSDictionary *syncedDBCustomVariables = @{@"user_level" : @15, @"user_experiences" : @"2468"};
  NSArray *successFetchTimes = @[];
  NSTimeInterval now = [NSDate date].timeIntervalSince1970;
  NSArray *failureFetchTimes =
      @[ [NSNumber numberWithDouble:now - 200], [NSNumber numberWithDouble:now] ];

  // serialize objects
  NSError *error;
  NSData *serializedAppContext = [NSJSONSerialization dataWithJSONObject:syncedDBCustomVariables
                                                                 options:NSJSONWritingPrettyPrinted
                                                                   error:&error];
  NSData *serializedDeviceContext =
      [NSJSONSerialization dataWithJSONObject:deviceContext
                                      options:NSJSONWritingPrettyPrinted
                                        error:&error];
  NSData *serializedDigestPerNamespace =
      [NSJSONSerialization dataWithJSONObject:@{} options:NSJSONWritingPrettyPrinted error:&error];
  NSData *serializedSuccessTime = [NSJSONSerialization dataWithJSONObject:successFetchTimes
                                                                  options:NSJSONWritingPrettyPrinted
                                                                    error:&error];
  NSData *serializedFailureTime = [NSJSONSerialization dataWithJSONObject:failureFetchTimes
                                                                  options:NSJSONWritingPrettyPrinted
                                                                    error:&error];
  NSDictionary *columnNameToValue = @{
    RCNKeyBundleIdentifier : bundleIdentifier,
    RCNKeyNamespace : namespace,
    RCNKeyFetchTime : @(lastFetchTimestamp),
    RCNKeyDigestPerNamespace : serializedDigestPerNamespace,
    RCNKeyDeviceContext : serializedDeviceContext,
    RCNKeyAppContext : serializedAppContext,
    RCNKeySuccessFetchTime : serializedSuccessTime,
    RCNKeyFailureFetchTime : serializedFailureTime,
    RCNKeyLastFetchStatus : @(FIRRemoteConfigFetchStatusSuccess),
    RCNKeyLastFetchError : @(FIRRemoteConfigErrorUnknown),
    RCNKeyLastApplyTime : @(now - 100),
    RCNKeyLastSetDefaultsTime : @(now - 200)
  };

  RCNDBCompletion completion = ^(BOOL success, NSDictionary *result1) {
    NSDictionary *result = [self->_DBManager loadMetadataWithBundleIdentifier:bundleIdentifier
                                                                    namespace:namespace];
    XCTAssertNotNil(result);
    XCTAssertEqualObjects(result[RCNKeyBundleIdentifier], bundleIdentifier);
    XCTAssertEqual([result[RCNKeyFetchTime] doubleValue], lastFetchTimestamp);
    XCTAssertEqualObjects([result[RCNKeyDigestPerNamespace] copy], @{});
    XCTAssertEqualObjects([result[RCNKeyDeviceContext] copy], deviceContext);
    XCTAssertEqualObjects([result[RCNKeyAppContext] copy], syncedDBCustomVariables);
    XCTAssertEqualObjects([result[RCNKeySuccessFetchTime] copy], successFetchTimes);
    // TODO(chliang): Fix the flakiness caused by the commented out test
    // XCTAssertTrue([[result[RCNKeyFailureFetchTime] copy] isEqualToArray:failureFetchTimes]);
    XCTAssertEqual([result[RCNKeyLastFetchStatus] intValue],
                   (int)FIRRemoteConfigFetchStatusSuccess);
    XCTAssertEqual([result[RCNKeyLastFetchError] intValue], (int)FIRRemoteConfigErrorUnknown);
    XCTAssertEqual([result[RCNKeyLastApplyTime] doubleValue], now - 100);
    XCTAssertEqual([result[RCNKeyLastSetDefaultsTime] doubleValue], now - 200);
    [writeAndLoadMetadataExpectation fulfill];
  };

  [_DBManager insertMetadataTableWithValues:columnNameToValue completionHandler:completion];
  [self waitForExpectationsWithTimeout:_expectionTimeout
                               handler:^(NSError *error) {
                                 XCTAssertNil(error);
                               }];
}

- (void)testWriteAndLoadMetadataForMultipleNamespaces {
  XCTestExpectation *writeAndLoadMetadataForMultipleNamespacesExpectation =
      [self expectationWithDescription:@"Metadata is stored and read based on namespace"];
  NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;
  NSDictionary *deviceContext = @{};
  NSDictionary *syncedDBCustomVariables = @{};
  NSError *error;
  NSData *serializedAppContext = [NSJSONSerialization dataWithJSONObject:syncedDBCustomVariables
                                                                 options:NSJSONWritingPrettyPrinted
                                                                   error:&error];
  NSData *serializedDeviceContext =
      [NSJSONSerialization dataWithJSONObject:deviceContext
                                      options:NSJSONWritingPrettyPrinted
                                        error:&error];
  NSData *serializedDigestPerNamespace =
      [NSJSONSerialization dataWithJSONObject:@{} options:NSJSONWritingPrettyPrinted error:&error];
  NSData *serializedSuccessTime = [NSJSONSerialization dataWithJSONObject:@[]
                                                                  options:NSJSONWritingPrettyPrinted
                                                                    error:&error];
  NSData *serializedFailureTime = [NSJSONSerialization dataWithJSONObject:@[]
                                                                  options:NSJSONWritingPrettyPrinted
                                                                    error:&error];

  // Metadata for first namespace
  NSString *namespace = @"test_namespace";
  double lastApplyTime = 100;
  double lastSetDefaultsTime = 200;
  NSDictionary *valuesForNamespace = @{
    RCNKeyBundleIdentifier : bundleIdentifier,
    RCNKeyNamespace : namespace,
    RCNKeyFetchTime : @(0),
    RCNKeyDigestPerNamespace : serializedDigestPerNamespace,
    RCNKeyDeviceContext : serializedDeviceContext,
    RCNKeyAppContext : serializedAppContext,
    RCNKeySuccessFetchTime : serializedSuccessTime,
    RCNKeyFailureFetchTime : serializedFailureTime,
    RCNKeyLastFetchStatus : @(FIRRemoteConfigFetchStatusSuccess),
    RCNKeyLastFetchError : @(FIRRemoteConfigErrorUnknown),
    RCNKeyLastApplyTime : @(lastApplyTime),
    RCNKeyLastSetDefaultsTime : @(lastSetDefaultsTime)
  };

  // Metadata for second namespace
  NSString *namespace2 = @"test_namespace_2";
  double lastApplyTime2 = 300;
  double lastSetDefaultsTime2 = 400;
  NSDictionary *valuesForNamespace2 = @{
    RCNKeyBundleIdentifier : bundleIdentifier,
    RCNKeyNamespace : namespace2,
    RCNKeyFetchTime : @(0),
    RCNKeyDigestPerNamespace : serializedDigestPerNamespace,
    RCNKeyDeviceContext : serializedDeviceContext,
    RCNKeyAppContext : serializedAppContext,
    RCNKeySuccessFetchTime : serializedSuccessTime,
    RCNKeyFailureFetchTime : serializedFailureTime,
    RCNKeyLastFetchStatus : @(FIRRemoteConfigFetchStatusSuccess),
    RCNKeyLastFetchError : @(FIRRemoteConfigErrorUnknown),
    RCNKeyLastApplyTime : @(lastApplyTime2),
    RCNKeyLastSetDefaultsTime : @(lastSetDefaultsTime2)
  };

  RCNDBCompletion insertMetadataCompletion = ^void(BOOL success, NSDictionary *result) {
    XCTAssertTrue(success);

    // Load metadata for both namespaces and verify they retain their separate values
    NSDictionary *resultForNamespace =
        [self->_DBManager loadMetadataWithBundleIdentifier:bundleIdentifier namespace:namespace];
    NSDictionary *resultForNamespace2 =
        [self->_DBManager loadMetadataWithBundleIdentifier:bundleIdentifier namespace:namespace2];

    XCTAssertNotNil(resultForNamespace);
    XCTAssertEqual([resultForNamespace[RCNKeyLastApplyTime] doubleValue], lastApplyTime);
    XCTAssertEqual([resultForNamespace[RCNKeyLastSetDefaultsTime] doubleValue],
                   lastSetDefaultsTime);

    XCTAssertNotNil(resultForNamespace2);
    XCTAssertEqual([resultForNamespace2[RCNKeyLastApplyTime] doubleValue], lastApplyTime2);
    XCTAssertEqual([resultForNamespace2[RCNKeyLastSetDefaultsTime] doubleValue],
                   lastSetDefaultsTime2);
    [writeAndLoadMetadataForMultipleNamespacesExpectation fulfill];
  };

  // Write metadata for first namespace
  [_DBManager insertMetadataTableWithValues:valuesForNamespace
                          completionHandler:^(BOOL success, NSDictionary *result1) {
                            XCTAssertTrue(success);
                            // Write metadata for second namespace
                            [self->_DBManager
                                insertMetadataTableWithValues:valuesForNamespace2
                                            completionHandler:insertMetadataCompletion];
                          }];
  [self waitForExpectationsWithTimeout:_expectionTimeout
                               handler:^(NSError *error) {
                                 XCTAssertNil(error);
                               }];
}

// Create a key each for two namespaces, delete it from one namespace, read both namespaces.
- (void)testDeleteParamAndLoadMainTable {
  XCTestExpectation *namespaceDeleteExpectation =
      [self expectationWithDescription:@"Contents of 'namespace_delete' should be deleted."];
  XCTestExpectation *namespaceKeepExpectation =
      [self expectationWithDescription:@"Write a key to namespace_keep and read back again."];
  NSString *namespaceToDelete = @"namespace_delete";
  NSString *namespaceToKeep = @"namespace_keep";
  NSString *bundleIdentifier = @"testBundleID";

  // Write something to the database for both namespaces.
  // Completion handler for the write to namespace_delete namespace.
  RCNDBCompletion insertNamespace1Completion = ^void(BOOL success, NSDictionary *result) {
    XCTAssertTrue(success);

    // Delete the key for given namespace.
    [self->_DBManager replaceMainTableWithNamespace:namespaceToDelete
                                   bundleIdentifier:bundleIdentifier
                                         fromSource:RCNDBSourceActive
                                            entries:@{}
                                  completionHandler:nil];

    // Read from the database and verify expected values.
    [self->_DBManager
        loadMainWithBundleIdentifier:bundleIdentifier
                   completionHandler:^(BOOL success, NSDictionary *fetchedConfig,
                                       NSDictionary *activeConfig, NSDictionary *defaultConfig,
                                       NSDictionary *unusedRolloutMetadata) {
                     NSMutableDictionary *res = [activeConfig mutableCopy];
                     XCTAssertTrue(success);
                     FIRRemoteConfigValue *value = res[namespaceToDelete][@"keyToDelete"];
                     XCTAssertNil(value);

                     FIRRemoteConfigValue *value2 = res[namespaceToKeep][@"keyToRetain"];
                     XCTAssertTrue([value2.stringValue isEqualToString:@"valueToRetain"]);

                     [namespaceDeleteExpectation fulfill];
                   }];
  };

  // Insert a key into the second namespace.
  RCNDBCompletion insertNamespace2Completion = ^void(BOOL success, NSDictionary *result) {
    XCTAssertTrue(success);

    // Ensure DB read succeeds.
    [self->_DBManager
        loadMainWithBundleIdentifier:bundleIdentifier
                   completionHandler:^(BOOL success, NSDictionary *fetchedConfig,
                                       NSDictionary *activeConfig, NSDictionary *defaultConfig,
                                       NSDictionary *unusedRolloutMetadata) {
                     NSMutableDictionary *res = [activeConfig mutableCopy];
                     XCTAssertTrue(success);
                     FIRRemoteConfigValue *value2 = res[namespaceToKeep][@"keyToRetain"];
                     XCTAssertTrue([value2.stringValue isEqualToString:@"valueToRetain"]);

                     [namespaceKeepExpectation fulfill];
                   }];
  };
  // This key value will be retained. Write it first: completion handlers run on a background queue,
  // so the handler for `namespace_delete` can read the database before a later write is enqueued.
  NSString *valueToRetain = @"valueToRetain";
  NSString *keyToRetain = @"keyToRetain";
  [_DBManager
      replaceMainTableWithNamespace:namespaceToKeep
                   bundleIdentifier:bundleIdentifier
                         fromSource:RCNDBSourceActive
                            entries:@{
                              keyToRetain : [valueToRetain dataUsingEncoding:NSUTF8StringEncoding]
                            }
                  completionHandler:insertNamespace2Completion];

  // We will delete this key after storing in the database.
  NSString *valueToDelete = @"valueToDelete";
  NSString *keyToDelete = @"keyToDelete";
  [_DBManager
      replaceMainTableWithNamespace:namespaceToDelete
                   bundleIdentifier:bundleIdentifier
                         fromSource:RCNDBSourceActive
                            entries:@{
                              keyToDelete : [valueToDelete dataUsingEncoding:NSUTF8StringEncoding]
                            }
                  completionHandler:insertNamespace1Completion];

  [self waitForExpectationsWithTimeout:_expectionTimeout
                               handler:^(NSError *error) {
                                 XCTAssertNil(error);
                               }];
}

- (void)testWriteAndLoadExperiments {
  XCTestExpectation *updateAndLoadExperimentExpectation =
      [self expectationWithDescription:@"Update and load experiment in database successfully"];

  NSError *error;
  NSArray *payload2 = @[ @"ab", @"cd" ];
  NSData *payloadData2 = [NSJSONSerialization dataWithJSONObject:payload2
                                                         options:NSJSONWritingPrettyPrinted
                                                           error:&error];
  NSDictionary *payload3 =
      @{@"experiment_ID" : @"35667", @"experiment_activate_name" : @"activate_game"};
  NSData *payloadData3 = [NSJSONSerialization dataWithJSONObject:payload3
                                                         options:NSJSONWritingPrettyPrinted
                                                           error:&error];
  NSArray *payloads = @[ [[NSData alloc] init], payloadData2, payloadData3 ];

  RCNDBCompletion writePayloadCompletion = ^(BOOL success, NSDictionary *result) {
    NSDictionary *metadata =
        @{@"last_known_start_time" : @(-11), @"experiment_new_metadata" : @"wonderful"};
    XCTAssertTrue(success);
    RCNDBCompletion writeMetadataCompletion = ^(BOOL success, NSDictionary *result) {
      XCTAssertTrue(success);
      RCNDBCompletion readCompletion = ^(BOOL success, NSDictionary *experimentResults) {
        XCTAssertTrue(success);
        XCTAssertNotNil(experimentResults[@RCNExperimentTableKeyPayload]);
        XCTAssertEqualObjects(payloads, experimentResults[@RCNExperimentTableKeyPayload]);

        XCTAssertNotNil(experimentResults[@RCNExperimentTableKeyMetadata]);
        XCTAssertEqualWithAccuracy(
            -11,
            [experimentResults[@RCNExperimentTableKeyMetadata][@"last_known_start_time"]
                doubleValue],
            1.0);
        XCTAssertEqualObjects(
            @"wonderful",
            experimentResults[@RCNExperimentTableKeyMetadata][@"experiment_new_metadata"]);
        [updateAndLoadExperimentExpectation fulfill];
      };
      [self->_DBManager loadExperimentWithCompletionHandler:readCompletion];
    };

    NSError *error;
    XCTAssertTrue([NSJSONSerialization isValidJSONObject:metadata]);
    NSData *serializedMetadata = [NSJSONSerialization dataWithJSONObject:metadata
                                                                 options:NSJSONWritingPrettyPrinted
                                                                   error:&error];

    [self->_DBManager insertExperimentTableWithKey:@RCNExperimentTableKeyMetadata
                                             value:serializedMetadata
                                 completionHandler:writeMetadataCompletion];
  };
  [_DBManager insertExperimentTableWithKey:@RCNExperimentTableKeyPayload
                                     value:[[NSData alloc] init]
                         completionHandler:nil];
  [_DBManager insertExperimentTableWithKey:@RCNExperimentTableKeyPayload
                                     value:payloadData2
                         completionHandler:nil];
  [_DBManager insertExperimentTableWithKey:@RCNExperimentTableKeyPayload
                                     value:payloadData3
                         completionHandler:writePayloadCompletion];

  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];
}

- (void)testWriteAndLoadActivatedExperiments {
  XCTestExpectation *updateAndLoadExperimentExpectation =
      [self expectationWithDescription:@"Update and load experiment in database successfully"];

  NSError *error;
  NSArray *payload2 = @[ @"ab", @"cd" ];
  NSData *payloadData2 = [NSJSONSerialization dataWithJSONObject:payload2
                                                         options:NSJSONWritingPrettyPrinted
                                                           error:&error];
  NSDictionary *payload3 =
      @{@"experiment_ID" : @"35667", @"experiment_activate_name" : @"activate_game"};
  NSData *payloadData3 = [NSJSONSerialization dataWithJSONObject:payload3
                                                         options:NSJSONWritingPrettyPrinted
                                                           error:&error];
  NSArray *payloads = @[ [[NSData alloc] init], payloadData2, payloadData3 ];

  RCNDBCompletion writePayloadCompletion = ^(BOOL success, NSDictionary *result) {
    XCTAssertTrue(success);
    RCNDBCompletion readCompletion = ^(BOOL success, NSDictionary *experimentResults) {
      XCTAssertTrue(success);
      XCTAssertNotNil(experimentResults[@RCNExperimentTableKeyActivePayload]);
      XCTAssertEqualObjects(payloads, experimentResults[@RCNExperimentTableKeyActivePayload]);
      [updateAndLoadExperimentExpectation fulfill];
    };
    [self->_DBManager loadExperimentWithCompletionHandler:readCompletion];
  };
  [_DBManager insertExperimentTableWithKey:@RCNExperimentTableKeyActivePayload
                                     value:[[NSData alloc] init]
                         completionHandler:nil];
  [_DBManager insertExperimentTableWithKey:@RCNExperimentTableKeyActivePayload
                                     value:payloadData2
                         completionHandler:nil];
  [_DBManager insertExperimentTableWithKey:@RCNExperimentTableKeyActivePayload
                                     value:payloadData3
                         completionHandler:writePayloadCompletion];

  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];
}

- (void)testWriteAndLoadMetadataMultipleTimes {
  XCTestExpectation *updateAndLoadMetadataExpectation = [self
      expectationWithDescription:@"Update and load experiment metadata in database successfully"];

  RCNDBCompletion readCompletion = ^(BOOL success, NSDictionary *experimentResults) {
    XCTAssertTrue(success);
    XCTAssertNotNil(experimentResults[@RCNExperimentTableKeyPayload]);
    XCTAssertNotNil(experimentResults[@RCNExperimentTableKeyMetadata]);
    XCTAssertEqualWithAccuracy(
        12345678,
        [experimentResults[@RCNExperimentTableKeyMetadata][@"last_known_start_time"] doubleValue],
        1.0);
    XCTAssertEqualObjects(
        @"wonderful",
        experimentResults[@RCNExperimentTableKeyMetadata][@"experiment_new_metadata"]);

    [updateAndLoadMetadataExpectation fulfill];
  };
  NSDictionary *metadata =
      @{@"last_known_start_time" : @(-11), @"experiment_new_metadata" : @"wonderful"};
  NSError *error;
  XCTAssertTrue([NSJSONSerialization isValidJSONObject:metadata]);
  NSData *serializedMetadata = [NSJSONSerialization dataWithJSONObject:metadata
                                                               options:NSJSONWritingPrettyPrinted
                                                                 error:&error];

  [_DBManager insertExperimentTableWithKey:@RCNExperimentTableKeyMetadata
                                     value:serializedMetadata
                         completionHandler:nil];

  metadata = @{@"last_known_start_time" : @(12345678), @"experiment_new_metadata" : @"wonderful"};
  XCTAssertTrue([NSJSONSerialization isValidJSONObject:metadata]);
  serializedMetadata = [NSJSONSerialization dataWithJSONObject:metadata
                                                       options:NSJSONWritingPrettyPrinted
                                                         error:&error];

  [_DBManager insertExperimentTableWithKey:@RCNExperimentTableKeyMetadata
                                     value:serializedMetadata
                         completionHandler:nil];
  [_DBManager loadExperimentWithCompletionHandler:readCompletion];

  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];
}

- (void)testWriteAndLoadFetchedAndActiveRollout {
  XCTestExpectation *writeAndLoadFetchedRolloutExpectation =
      [self expectationWithDescription:@"Write and load rollout in database successfully"];

  NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;

  NSArray *fetchedRollout = @[
    @{
      @"rollout_id" : @"1",
      @"variant_id" : @"B",
      @"affected_parameter_keys" : @[ @"key_1", @"key_2" ]
    },
    @{
      @"rollout_id" : @"2",
      @"variant_id" : @"1",
      @"affected_parameter_keys" : @[ @"key_1", @"key_3" ]
    }
  ];

  NSArray *activeRollout = @[
    @{
      @"rollout_id" : @"1",
      @"variant_id" : @"B",
      @"affected_parameter_keys" : @[ @"key_1", @"key_2" ]
    },
    @{
      @"rollout_id" : @"3",
      @"variant_id" : @"a",
      @"affected_parameter_keys" : @[ @"key_1", @"key_3" ]
    }
  ];

  RCNDBCompletion writeRolloutCompletion = ^(BOOL success, NSDictionary *result) {
    XCTAssertTrue(success);
    RCNDBLoadCompletion loadCompletion = ^(
        BOOL success, NSDictionary *unusedFetchedConfig, NSDictionary *unusedActiveConfig,
        NSDictionary *unusedDefaultConfig, NSDictionary *rolloutMetadata) {
      XCTAssertTrue(success);
      XCTAssertNotNil(rolloutMetadata[@RCNRolloutTableKeyFetchedMetadata]);
      XCTAssertEqualObjects(fetchedRollout, rolloutMetadata[@RCNRolloutTableKeyFetchedMetadata]);
      XCTAssertNotNil(rolloutMetadata[@RCNRolloutTableKeyActiveMetadata]);
      XCTAssertEqualObjects(activeRollout, rolloutMetadata[@RCNRolloutTableKeyActiveMetadata]);

      [writeAndLoadFetchedRolloutExpectation fulfill];
    };
    [self->_DBManager loadMainWithBundleIdentifier:bundleIdentifier
                                 completionHandler:loadCompletion];
  };
  [_DBManager insertOrUpdateRolloutTableWithKey:@RCNRolloutTableKeyFetchedMetadata
                                          value:fetchedRollout
                              completionHandler:nil];
  [_DBManager insertOrUpdateRolloutTableWithKey:@RCNRolloutTableKeyActiveMetadata
                                          value:activeRollout
                              completionHandler:writeRolloutCompletion];

  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];
}

- (void)testUpdateAndLoadRollout {
  XCTestExpectation *updateAndLoadFetchedRolloutExpectation =
      [self expectationWithDescription:@"Update and load rollout in database successfully"];

  NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;

  NSArray *fetchedRollout = @[ @{
    @"rollout_id" : @"1",
    @"variant_id" : @"B",
    @"affected_parameter_keys" : @[ @"key_1", @"key_2" ]
  } ];

  NSArray *updatedFetchedRollout = @[
    @{
      @"rollout_id" : @"1",
      @"variant_id" : @"B",
      @"affected_parameter_keys" : @[ @"key_1", @"key_2" ]
    },
    @{
      @"rollout_id" : @"2",
      @"variant_id" : @"1",
      @"affected_parameter_keys" : @[ @"key_1", @"key_3" ]
    }
  ];

  RCNDBCompletion writeRolloutCompletion = ^(BOOL success, NSDictionary *result) {
    XCTAssertTrue(success);
    RCNDBLoadCompletion loadCompletion =
        ^(BOOL success, NSDictionary *unusedFetchedConfig, NSDictionary *unusedActiveConfig,
          NSDictionary *unusedDefaultConfig, NSDictionary *rolloutMetadata) {
          XCTAssertTrue(success);
          XCTAssertNotNil(rolloutMetadata[@RCNRolloutTableKeyFetchedMetadata]);
          XCTAssertEqualObjects(updatedFetchedRollout,
                                rolloutMetadata[@RCNRolloutTableKeyFetchedMetadata]);

          [updateAndLoadFetchedRolloutExpectation fulfill];
        };
    [self->_DBManager loadMainWithBundleIdentifier:bundleIdentifier
                                 completionHandler:loadCompletion];
  };
  [_DBManager insertOrUpdateRolloutTableWithKey:@RCNRolloutTableKeyFetchedMetadata
                                          value:fetchedRollout
                              completionHandler:nil];
  [_DBManager insertOrUpdateRolloutTableWithKey:@RCNRolloutTableKeyFetchedMetadata
                                          value:updatedFetchedRollout
                              completionHandler:writeRolloutCompletion];

  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];
}
- (void)testLoadEmptyRollout {
  XCTestExpectation *updateAndLoadFetchedRolloutExpectation =
      [self expectationWithDescription:@"Load empty rollout in database successfully"];

  NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;

  NSArray *emptyResult = [[NSArray alloc] init];

  RCNDBLoadCompletion loadCompletion =
      ^(BOOL success, NSDictionary *unusedFetchedConfig, NSDictionary *unusedActiveConfig,
        NSDictionary *unusedDefaultConfig, NSDictionary *rolloutMetadata) {
        XCTAssertTrue(success);
        XCTAssertNotNil(rolloutMetadata[@RCNRolloutTableKeyFetchedMetadata]);
        XCTAssertEqualObjects(emptyResult, rolloutMetadata[@RCNRolloutTableKeyFetchedMetadata]);
        XCTAssertNotNil(rolloutMetadata[@RCNRolloutTableKeyActiveMetadata]);
        XCTAssertEqualObjects(emptyResult, rolloutMetadata[@RCNRolloutTableKeyActiveMetadata]);

        [updateAndLoadFetchedRolloutExpectation fulfill];
      };
  [self->_DBManager loadMainWithBundleIdentifier:bundleIdentifier completionHandler:loadCompletion];
  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];
}

- (void)testLoadMainTableSkipsCorruptRows {
  XCTestExpectation *loadExpectation = [self expectationWithDescription:@"Skip corrupt rows"];
  NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;
  NSString *namespace_p = @"namespace_1";
  NSDictionary<NSString *, NSData *> *entries =
      @{@"valid_key" : [@"value" dataUsingEncoding:NSUTF8StringEncoding]};
  RCNDBCompletion insertCompletion = ^(BOOL success, NSDictionary *result) {
    XCTAssertTrue(success);
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
      // Rows with NULL or non-UTF-8 namespace/key columns, e.g. from a corrupted database.
      const char *nullNamespace = "INSERT INTO main (bundle_identifier, namespace, key, value) "
                                  "VALUES (?, NULL, 'key', NULL)";
      const char *nullKey = "INSERT INTO main (bundle_identifier, namespace, key, value) "
                            "VALUES (?, ?, NULL, NULL)";
      const char *invalidUTF8Key = "INSERT INTO main (bundle_identifier, namespace, key, value) "
                                   "VALUES (?, ?, CAST(x'FF' AS TEXT), NULL)";
      NSArray *params = @[ bundleIdentifier, namespace_p ];
      XCTAssertTrue([self->_DBManager executeQuery:nullNamespace withParams:@[ bundleIdentifier ]]);
      XCTAssertTrue([self->_DBManager executeQuery:nullKey withParams:params]);
      XCTAssertTrue([self->_DBManager executeQuery:invalidUTF8Key withParams:params]);

      [self->_DBManager
          loadMainWithBundleIdentifier:bundleIdentifier
                     completionHandler:^(BOOL loadSuccess, NSDictionary *fetchedConfig,
                                         NSDictionary *activeConfig, NSDictionary *defaultConfig,
                                         NSDictionary *unusedRolloutMetadata) {
                       XCTAssertTrue(loadSuccess);
                       XCTAssertEqual([fetchedConfig[namespace_p] count], 1);
                       FIRRemoteConfigValue *value = fetchedConfig[namespace_p][@"valid_key"];
                       XCTAssertEqualObjects(value.stringValue, @"value");
                       [loadExpectation fulfill];
                     }];
    });
  };
  [_DBManager replaceMainTableWithNamespace:namespace_p
                           bundleIdentifier:bundleIdentifier
                                 fromSource:RCNDBSourceFetched
                                    entries:entries
                          completionHandler:insertCompletion];
  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];
}

- (void)testLoadRolloutWithWrongTypeReturnsEmptyArray {
  XCTestExpectation *loadExpectation = [self expectationWithDescription:@"Load invalid rollout"];
  NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;
  // Persisted rollout metadata that decodes to a JSON object instead of an array.
  NSArray *invalidRollout = (NSArray *)@{@"rolloutId" : @"1"};

  RCNDBCompletion writeRolloutCompletion = ^(BOOL success, NSDictionary *result) {
    XCTAssertTrue(success);
    [self->_DBManager
        loadMainWithBundleIdentifier:bundleIdentifier
                   completionHandler:^(BOOL loadSuccess, NSDictionary *unusedFetchedConfig,
                                       NSDictionary *unusedActiveConfig,
                                       NSDictionary *unusedDefaultConfig,
                                       NSDictionary *rolloutMetadata) {
                     XCTAssertTrue(loadSuccess);
                     XCTAssertEqualObjects(rolloutMetadata[@RCNRolloutTableKeyFetchedMetadata],
                                           @[]);
                     XCTAssertEqualObjects(rolloutMetadata[@RCNRolloutTableKeyActiveMetadata], @[]);
                     [loadExpectation fulfill];
                   }];
  };
  [_DBManager insertOrUpdateRolloutTableWithKey:@RCNRolloutTableKeyFetchedMetadata
                                          value:invalidRollout
                              completionHandler:nil];
  [_DBManager insertOrUpdateRolloutTableWithKey:@RCNRolloutTableKeyActiveMetadata
                                          value:invalidRollout
                              completionHandler:writeRolloutCompletion];
  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];
}

- (void)testLoadPersonalizationWithWrongTypeReturnsEmptyDictionary {
  XCTestExpectation *loadExpectation = [self expectationWithDescription:@"Load invalid p13n"];
  // Persisted personalization metadata that decodes to a JSON array instead of an object.
  NSDictionary *invalidPersonalization = (NSDictionary *)@[ @"choiceId" ];
  dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
    // Wait for the database to be opened.
    [self->_DBManager loadMetadataWithBundleIdentifier:@"bundle" namespace:@"namespace"];
    XCTAssertTrue([self->_DBManager insertOrUpdatePersonalizationConfig:invalidPersonalization
                                                             fromSource:RCNDBSourceFetched]);
    XCTAssertTrue([self->_DBManager insertOrUpdatePersonalizationConfig:invalidPersonalization
                                                             fromSource:RCNDBSourceActive]);
    [self->_DBManager
        loadPersonalizationWithCompletionHandler:^(
            BOOL success, NSDictionary *fetchedPersonalization, NSDictionary *activePersonalization,
            NSDictionary *unusedDefaultConfig, NSDictionary *unusedRolloutMetadata) {
          XCTAssertTrue(success);
          XCTAssertTrue([fetchedPersonalization isKindOfClass:[NSDictionary class]]);
          XCTAssertEqual(fetchedPersonalization.count, 0);
          XCTAssertTrue([activePersonalization isKindOfClass:[NSDictionary class]]);
          XCTAssertEqual(activePersonalization.count, 0);
          [loadExpectation fulfill];
        }];
  });
  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];
}

- (void)testLoadExperimentMetadataWithWrongTypeReturnsEmptyDictionary {
  XCTestExpectation *loadExpectation =
      [self expectationWithDescription:@"Load invalid experiment metadata"];
  NSData *invalidMetadata = [NSJSONSerialization dataWithJSONObject:@[ @1 ] options:0 error:nil];
  RCNDBCompletion insertCompletion = ^(BOOL success, NSDictionary *result) {
    [self->_DBManager
        loadExperimentWithCompletionHandler:^(BOOL loadSuccess, NSDictionary *experimentResult) {
          XCTAssertTrue(loadSuccess);
          id metadata = experimentResult[@RCNExperimentTableKeyMetadata];
          XCTAssertTrue([metadata isKindOfClass:[NSDictionary class]]);
          XCTAssertEqual([metadata count], 0);
          [loadExpectation fulfill];
        }];
  };
  [_DBManager insertExperimentTableWithKey:@RCNExperimentTableKeyMetadata
                                     value:invalidMetadata
                         completionHandler:insertCompletion];
  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];
}

- (void)testUpdateAndloadLastFetchStatus {
  XCTestExpectation *updateAndLoadMetadataExpectation = [self
      expectationWithDescription:@"Update and load last fetch status in database successfully."];
  NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;
  NSString *namespace = @"test_namespace";

  // Metadata row must exist before update
  RCNDBCompletion createMetadataCompletion = ^(BOOL success, NSDictionary *createResult) {
    NSDictionary *result = [self->_DBManager loadMetadataWithBundleIdentifier:bundleIdentifier
                                                                    namespace:namespace];
    XCTAssertTrue(success);
    XCTAssertNotNil(result);
    XCTAssertEqual([result[RCNKeyLastFetchStatus] intValue],
                   (int)FIRRemoteConfigFetchStatusSuccess);
    XCTAssertEqual([result[RCNKeyLastFetchError] intValue], (int)FIRRemoteConfigErrorUnknown);

    RCNDBCompletion updateMetadataCompletion = ^(BOOL success, NSDictionary *updateResult) {
      NSDictionary *result = [self->_DBManager loadMetadataWithBundleIdentifier:bundleIdentifier
                                                                      namespace:namespace];

      XCTAssertTrue(success);
      XCTAssertNotNil(result);
      XCTAssertEqual([result[RCNKeyLastFetchStatus] intValue],
                     (int)FIRRemoteConfigFetchStatusThrottled);
      XCTAssertEqual([result[RCNKeyLastFetchError] intValue], (int)FIRRemoteConfigErrorThrottled);
      [updateAndLoadMetadataExpectation fulfill];
    };
    // Update with throttle status.
    [self->_DBManager
        updateMetadataWithOption:RCNUpdateOptionFetchStatus
                       namespace:namespace
                          values:@[
                            @(FIRRemoteConfigFetchStatusThrottled), @(FIRRemoteConfigErrorThrottled)
                          ]
               completionHandler:updateMetadataCompletion];
  };

  [_DBManager insertMetadataTableWithValues:[self createSampleMetadata]
                          completionHandler:createMetadataCompletion];
  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];
}

/// Tests that we can insert values in the database and can update them.
- (void)testInsertAndUpdateApplyTime {
  XCTestExpectation *updateAndLoadMetadataExpectation =
      [self expectationWithDescription:@"Update and load apply time in database successfully."];
  NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;
  NSString *namespace = @"test_namespace";
  NSTimeInterval lastApplyTimestamp = [NSDate date].timeIntervalSince1970;

  // Metadata row must exist before update
  RCNDBCompletion createMetadataCompletion = ^(BOOL success, NSDictionary *createResult) {
    XCTAssertTrue(success);
    // Read newly created metadata.
    NSDictionary *result = [self->_DBManager loadMetadataWithBundleIdentifier:bundleIdentifier
                                                                    namespace:namespace];
    XCTAssertNotNil(result);
    XCTAssertEqual([result[RCNKeyLastApplyTime] doubleValue], (double)100);
    RCNDBCompletion updateMetadataCompletion = ^(BOOL success, NSDictionary *updateResult) {
      NSDictionary *result = [self->_DBManager loadMetadataWithBundleIdentifier:bundleIdentifier
                                                                      namespace:namespace];

      XCTAssertTrue(success);
      XCTAssertNotNil(result);
      XCTAssertEqual([result[RCNKeyLastApplyTime] doubleValue], lastApplyTimestamp);
      [updateAndLoadMetadataExpectation fulfill];
    };
    // Update apply config timestamp.
    [self->_DBManager updateMetadataWithOption:RCNUpdateOptionApplyTime
                                     namespace:namespace
                                        values:@[ @(lastApplyTimestamp) ]
                             completionHandler:updateMetadataCompletion];
  };

  [_DBManager insertMetadataTableWithValues:[self createSampleMetadata]
                          completionHandler:createMetadataCompletion];
  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];
}

- (void)testUpdateAndLoadSetDefaultsTime {
  XCTestExpectation *updateAndLoadMetadataExpectation = [self
      expectationWithDescription:@"Update and load set defaults time in database successfully."];
  NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;
  NSString *namespace = @"test_namespace";
  NSTimeInterval lastSetDefaultsTimestamp = [NSDate date].timeIntervalSince1970;

  // Metadata row must exist before update
  RCNDBCompletion createMetadataCompletion = ^(BOOL success, NSDictionary *createResult) {
    NSDictionary *result = [self->_DBManager loadMetadataWithBundleIdentifier:bundleIdentifier
                                                                    namespace:namespace];
    XCTAssertTrue(success);
    XCTAssertNotNil(result);
    XCTAssertEqual([result[RCNKeyLastSetDefaultsTime] doubleValue], (double)200);
    RCNDBCompletion updateMetadataCompletion = ^(BOOL success, NSDictionary *updateResult) {
      NSDictionary *result = [self->_DBManager loadMetadataWithBundleIdentifier:bundleIdentifier
                                                                      namespace:namespace];

      XCTAssertTrue(success);
      XCTAssertNotNil(result);
      XCTAssertEqual([result[RCNKeyLastSetDefaultsTime] doubleValue], lastSetDefaultsTimestamp);
      [updateAndLoadMetadataExpectation fulfill];
    };
    // Update setting default config timestamp.
    [self->_DBManager updateMetadataWithOption:RCNUpdateOptionDefaultTime
                                     namespace:namespace
                                        values:@[ @(lastSetDefaultsTimestamp) ]
                             completionHandler:updateMetadataCompletion];
  };

  [_DBManager insertMetadataTableWithValues:[self createSampleMetadata]
                          completionHandler:createMetadataCompletion];
  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];
}

- (void)testReplaceMainTableReplacesEntriesAtomically {
  XCTestExpectation *expectation =
      [self expectationWithDescription:@"Replace main table entries atomically"];
  NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;
  NSString *namespace1 = @"namespace_replace_1";
  NSString *namespace2 = @"namespace_replace_2";

  NSDictionary<NSString *, NSData *> *initialEntries1 = @{
    @"old_key" : [@"old_value" dataUsingEncoding:NSUTF8StringEncoding],
    @"shared_key" : [@"v1" dataUsingEncoding:NSUTF8StringEncoding],
  };
  NSDictionary<NSString *, NSData *> *initialEntries2 = @{
    @"other_ns_key" : [@"other_ns_value" dataUsingEncoding:NSUTF8StringEncoding],
  };
  NSDictionary<NSString *, NSData *> *updatedEntries1 = @{
    @"shared_key" : [@"v2" dataUsingEncoding:NSUTF8StringEncoding],
    @"new_key" : [@"new_value" dataUsingEncoding:NSUTF8StringEncoding],
    @"empty_key" : [NSData data],
  };

  [_DBManager
      replaceMainTableWithNamespace:namespace1
                   bundleIdentifier:bundleIdentifier
                         fromSource:RCNDBSourceFetched
                            entries:initialEntries1
                  completionHandler:^(BOOL success1, NSDictionary *result1) {
                    XCTAssertTrue(success1);
                    [self->_DBManager
                        replaceMainTableWithNamespace:namespace2
                                     bundleIdentifier:bundleIdentifier
                                           fromSource:RCNDBSourceFetched
                                              entries:initialEntries2
                                    completionHandler:^(BOOL success2, NSDictionary *result2) {
                                      XCTAssertTrue(success2);
                                      [self->_DBManager
                                          replaceMainTableWithNamespace:namespace1
                                                       bundleIdentifier:bundleIdentifier
                                                             fromSource:RCNDBSourceFetched
                                                                entries:updatedEntries1
                                                      completionHandler:^(BOOL success3,
                                                                          NSDictionary *result3) {
                                                        XCTAssertTrue(success3);
                                                        [self->_DBManager
                                                            loadMainWithBundleIdentifier:
                                                                bundleIdentifier
                                                                       completionHandler:^(
                                                                           BOOL loadSuccess,
                                                                           NSDictionary
                                                                               *fetchedConfig,
                                                                           NSDictionary
                                                                               *activeConfig,
                                                                           NSDictionary
                                                                               *defaultConfig,
                                                                           NSDictionary
                                                                               *rolloutMetadata) {
                                                                         XCTAssertTrue(loadSuccess);
                                                                         NSDictionary *ns1 =
                                                                             fetchedConfig
                                                                                 [namespace1];
                                                                         XCTAssertEqual(ns1.count,
                                                                                        3U);
                                                                         XCTAssertNil(
                                                                             ns1[@"old_key"]);
                                                                         XCTAssertEqualObjects(
                                                                             [ns1[@"shared_key"]
                                                                                 stringValue],
                                                                             @"v2");
                                                                         XCTAssertEqualObjects(
                                                                             [ns1[@"new_key"]
                                                                                 stringValue],
                                                                             @"new_value");
                                                                         XCTAssertEqualObjects(
                                                                             [ns1[@"empty_key"]
                                                                                 stringValue],
                                                                             @"");
                                                                         NSDictionary *ns2 =
                                                                             fetchedConfig
                                                                                 [namespace2];
                                                                         XCTAssertEqual(ns2.count,
                                                                                        1U);
                                                                         XCTAssertEqualObjects(
                                                                             [ns2[@"other_ns_key"]
                                                                                 stringValue],
                                                                             @"other_ns_value");
                                                                         [expectation fulfill];
                                                                       }];
                                                      }];
                                    }];
                  }];

  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];
}

// #17302: an error mid-write rolls back the entire transaction so the prior template stays intact.
- (void)testReplaceMainTableRollsBackOnInsertFailure {
  NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;
  NSString *namespace_p = @"namespace_rollback";
  NSDictionary<NSString *, NSData *> *v1Entries = @{
    @"k1" : [@"v1_1" dataUsingEncoding:NSUTF8StringEncoding],
    @"k2" : [@"v1_2" dataUsingEncoding:NSUTF8StringEncoding],
    @"k3" : [@"v1_3" dataUsingEncoding:NSUTF8StringEncoding],
  };

  XCTestExpectation *seedExpectation = [self expectationWithDescription:@"Seed v1 entries"];
  [_DBManager replaceMainTableWithNamespace:namespace_p
                           bundleIdentifier:bundleIdentifier
                                 fromSource:RCNDBSourceFetched
                                    entries:v1Entries
                          completionHandler:^(BOOL success, NSDictionary *result) {
                            XCTAssertTrue(success);
                            [seedExpectation fulfill];
                          }];
  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];

  // Install a trigger that aborts when inserting `k_fail`, simulating a failure after DELETE and
  // partial INSERTs.
  [_DBManager waitForDatabaseOperationQueue];
  sqlite3 *rawDB = NULL;
  XCTAssertEqual(sqlite3_open([_DBPath UTF8String], &rawDB), SQLITE_OK);
  const char *createTriggerSQL =
      "CREATE TRIGGER fail_on_k_fail BEFORE INSERT ON main "
      "WHEN NEW.key = 'k_fail' BEGIN SELECT RAISE(ABORT, 'simulated failure'); END;";
  XCTAssertEqual(sqlite3_exec(rawDB, createTriggerSQL, NULL, NULL, NULL), SQLITE_OK);
  XCTAssertEqual(sqlite3_close(rawDB), SQLITE_OK);

  NSDictionary<NSString *, NSData *> *v2Entries = @{
    @"k_ok_1" : [@"v2_1" dataUsingEncoding:NSUTF8StringEncoding],
    @"k_fail" : [@"v2_fail" dataUsingEncoding:NSUTF8StringEncoding],
    @"k_ok_2" : [@"v2_2" dataUsingEncoding:NSUTF8StringEncoding],
  };

  XCTestExpectation *failExpectation =
      [self expectationWithDescription:@"Rollback on mid-transaction insert failure"];
  [_DBManager
      replaceMainTableWithNamespace:namespace_p
                   bundleIdentifier:bundleIdentifier
                         fromSource:RCNDBSourceFetched
                            entries:v2Entries
                  completionHandler:^(BOOL success, NSDictionary *result) {
                    XCTAssertFalse(success);
                    [self->_DBManager
                        loadMainWithBundleIdentifier:bundleIdentifier
                                   completionHandler:^(
                                       BOOL loadSuccess, NSDictionary *fetchedConfig,
                                       NSDictionary *activeConfig, NSDictionary *defaultConfig,
                                       NSDictionary *rolloutMetadata) {
                                     XCTAssertTrue(loadSuccess);
                                     NSDictionary *stored = fetchedConfig[namespace_p];
                                     XCTAssertEqual(stored.count, 3U);
                                     XCTAssertEqualObjects([stored[@"k1"] stringValue], @"v1_1");
                                     XCTAssertEqualObjects([stored[@"k2"] stringValue], @"v1_2");
                                     XCTAssertEqualObjects([stored[@"k3"] stringValue], @"v1_3");
                                     XCTAssertNil(stored[@"k_ok_1"]);
                                     XCTAssertNil(stored[@"k_fail"]);
                                     XCTAssertNil(stored[@"k_ok_2"]);
                                     [failExpectation fulfill];
                                   }];
                  }];
  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];

  // Drop the trigger and confirm subsequent transactions succeed (no lingering open transaction).
  [_DBManager waitForDatabaseOperationQueue];
  XCTAssertEqual(sqlite3_open([_DBPath UTF8String], &rawDB), SQLITE_OK);
  XCTAssertEqual(sqlite3_exec(rawDB, "DROP TRIGGER fail_on_k_fail;", NULL, NULL, NULL), SQLITE_OK);
  XCTAssertEqual(sqlite3_close(rawDB), SQLITE_OK);

  XCTestExpectation *recoverExpectation =
      [self expectationWithDescription:@"Subsequent replacement succeeds after rollback"];
  [_DBManager replaceMainTableWithNamespace:namespace_p
                           bundleIdentifier:bundleIdentifier
                                 fromSource:RCNDBSourceFetched
                                    entries:v2Entries
                          completionHandler:^(BOOL success, NSDictionary *result) {
                            XCTAssertTrue(success);
                            [recoverExpectation fulfill];
                          }];
  [self waitForExpectationsWithTimeout:_expectionTimeout handler:nil];
}

- (NSDictionary *)createSampleMetadata {
  NSString *bundleIdentifier = [NSBundle mainBundle].bundleIdentifier;
  NSString *namespace = @"test_namespace";

  NSDictionary *deviceContext = @{};
  NSDictionary *syncedDBCustomVariables = @{};
  NSArray *successFetchTimes = @[];
  NSArray *failureFetchTimes = @[];

  // serialize objects
  NSError *error;
  NSData *serializedAppContext = [NSJSONSerialization dataWithJSONObject:syncedDBCustomVariables
                                                                 options:NSJSONWritingPrettyPrinted
                                                                   error:&error];
  NSData *serializedDeviceContext =
      [NSJSONSerialization dataWithJSONObject:deviceContext
                                      options:NSJSONWritingPrettyPrinted
                                        error:&error];
  NSData *serializedDigestPerNamespace =
      [NSJSONSerialization dataWithJSONObject:@{} options:NSJSONWritingPrettyPrinted error:&error];
  NSData *serializedSuccessTime = [NSJSONSerialization dataWithJSONObject:successFetchTimes
                                                                  options:NSJSONWritingPrettyPrinted
                                                                    error:&error];
  NSData *serializedFailureTime = [NSJSONSerialization dataWithJSONObject:failureFetchTimes
                                                                  options:NSJSONWritingPrettyPrinted
                                                                    error:&error];
  return @{
    RCNKeyBundleIdentifier : bundleIdentifier,
    RCNKeyNamespace : namespace,
    RCNKeyFetchTime : @(0),
    RCNKeyDigestPerNamespace : serializedDigestPerNamespace,
    RCNKeyDeviceContext : serializedDeviceContext,
    RCNKeyAppContext : serializedAppContext,
    RCNKeySuccessFetchTime : serializedSuccessTime,
    RCNKeyFailureFetchTime : serializedFailureTime,
    RCNKeyLastFetchStatus : @(FIRRemoteConfigFetchStatusSuccess),
    RCNKeyLastFetchError : @(FIRRemoteConfigErrorUnknown),
    RCNKeyLastApplyTime : @(100),
    RCNKeyLastSetDefaultsTime : @(200)
  };
}

@end
