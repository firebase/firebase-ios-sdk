// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

#import <FirebaseCore/FirebaseCore.h>
#import <FirebaseFirestore/FirebaseFirestore.h>
#import <Foundation/Foundation.h>
#import <XCTest/XCTest.h>
#import <objc/runtime.h>

#import "FirebaseCore/Extension/FIRAppInternal.h"
#import "Firestore/Example/Tests/API/FSTAPIHelpers.h"
#import "Firestore/Example/Tests/Util/FSTEventAccumulator.h"
#import "Firestore/Example/Tests/Util/FSTHelpers.h"
#import "Firestore/Example/Tests/Util/FSTIntegrationTestCase.h"
#import "Firestore/Example/Tests/Util/FSTTestingHooks.h"
#import "Firestore/Example/Tests/Util/XCTestCase+Await.h"
#import "Firestore/Source/API/FIRFirestore+Internal.h"
#import "Firestore/Source/API/FIRLocalCacheSettings+Internal.h"
#include "Firestore/core/test/unit/testutil/app_testing.h"

// `FIRFirestoreErrorDomain` and `kFIRFirestoreCacheSizeUnlimited` come directly from
// production `FirebaseFirestoreObjCShim`.

extern "C" FIRFirestore *FSTCreateSwiftTestFirestore(const char *projectID,
                                                     const char *databaseID,
                                                     const char *host,
                                                     bool sslEnabled,
                                                     const char *persistenceDir);
extern "C" void FSTTriggerSwiftUserChange(FIRFirestore *firestore, const char *_Nullable uid);
extern "C" bool FSTIsSwiftFirestoreTerminated(FIRFirestore *firestore);
extern "C" void FSTSetSwiftSettingsPersistenceDir(FIRFirestoreSettings *settings,
                                                  const char *persistenceDir);

void LoadXCTestCaseAwait() {
}

#pragma mark - FSTHelpers

NSDate *FSTTestDate(int year, int month, int day, int hour, int minute, int second) {
  NSDateComponents *comps = [[NSDateComponents alloc] init];
  comps.year = year;
  comps.month = month;
  comps.day = day;
  comps.hour = hour;
  comps.minute = minute;
  comps.second = second;
  comps.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
  NSCalendar *calendar =
      [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
  calendar.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
  return [calendar dateFromComponents:comps];
}

NSData *FSTTestData(int bytes, ...) {
  NSMutableData *data = [NSMutableData data];
  va_list args;
  va_start(args, bytes);
  int current = bytes;
  while (current >= 0) {
    uint8_t byte = (uint8_t)current;
    [data appendBytes:&byte length:1];
    current = va_arg(args, int);
  }
  va_end(args);
  return data;
}

FIRGeoPoint *FSTTestGeoPoint(double latitude, double longitude) {
  return [[FIRGeoPoint alloc] initWithLatitude:latitude longitude:longitude];
}

#pragma mark - XCTestCase (Await)

@implementation XCTestCase (Await)

- (double)defaultExpectationWaitSeconds {
  return [FSTIntegrationTestCase isRunningAgainstEmulator] ? 10.0 : 25.0;
}

- (void)awaitExpectations {
  [self waitForExpectationsWithTimeout:[self defaultExpectationWaitSeconds]
                               handler:^(NSError *_Nullable error) {
                                 if (error) {
                                   XCTFail(@"Error waiting for expectations: %@", error);
                                 }
                               }];
}

- (void)awaitExpectation:(XCTestExpectation *)expectation {
  [self awaitExpectations:@[ expectation ]];
}

- (void)awaitExpectations:(NSArray<XCTestExpectation *> *)expectations {
  XCTWaiterResult result = [XCTWaiter waitForExpectations:expectations
                                                  timeout:[self defaultExpectationWaitSeconds]];
  if (result != XCTWaiterResultCompleted) {
    XCTFail(@"Timed out waiting for expectations: %@", expectations);
  }
}

- (FSTVoidErrorBlock)completionForExpectationWithName:(NSString *)expectationName {
  XCTestExpectation *expectation = [self expectationWithDescription:expectationName];
  return [self completionForExpectation:expectation];
}

- (FSTVoidErrorBlock)completionForExpectation:(XCTestExpectation *)expectation {
  return ^(NSError *_Nullable error) {
    XCTAssertNil(error, @"Unexpected error: %@", error);
    [expectation fulfill];
  };
}

@end

#pragma mark - FSTEventAccumulator

@implementation FSTEventAccumulator {
  __weak XCTestCase *_testCase;
  NSMutableArray *_events;
  NSUInteger _maxEvents;
  XCTestExpectation *_expectation;
  BOOL _rejectAdditionalEvents;
}

+ (instancetype)accumulatorForTest:(XCTestCase *)testCase {
  return [[FSTEventAccumulator alloc] initForTest:testCase];
}

- (instancetype)initForTest:(XCTestCase *)testCase {
  if (self = [super init]) {
    _testCase = testCase;
    _events = [NSMutableArray array];
    _maxEvents = 0;
    _rejectAdditionalEvents = NO;
  }
  return self;
}

- (FSTValueEventHandler)valueEventHandler {
  __weak FSTEventAccumulator *weakSelf = self;
  return ^(id _Nullable value, NSError *_Nullable error) {
    FSTEventAccumulator *strongSelf = weakSelf;
    if (!strongSelf) return;
    if (error) {
      XCTFail(@"Unexpected error in event accumulator: %@", error);
      return;
    }
    id recordedValue = value ?: [NSNull null];
    XCTestExpectation *expToFulfill = nil;
    BOOL rejected = NO;
    @synchronized(strongSelf) {
      rejected = strongSelf->_rejectAdditionalEvents;
      [strongSelf->_events addObject:recordedValue];
      if (strongSelf->_expectation && strongSelf->_events.count >= strongSelf->_maxEvents) {
        expToFulfill = strongSelf->_expectation;
        strongSelf->_expectation = nil;
      }
    }
    if (rejected) {
      XCTFail(@"Received unexpected additional event: %@", recordedValue);
    }
    if (expToFulfill) {
      [expToFulfill fulfill];
    }
  };
}

- (NSArray *)awaitEvents:(NSUInteger)events name:(NSString *)name {
  XCTestExpectation *exp = nil;
  @synchronized(self) {
    if (_events.count >= events) {
      NSRange range = NSMakeRange(0, events);
      NSArray *result = [_events subarrayWithRange:range];
      [_events removeObjectsInRange:range];
      return result;
    }
    _maxEvents = events;
    exp = [[XCTestExpectation alloc] initWithDescription:name];
    _expectation = exp;
  }

  NSTimeInterval timeout = [FSTIntegrationTestCase isRunningAgainstEmulator] ? 10.0 : 25.0;
  XCTWaiterResult waitRes = [XCTWaiter waitForExpectations:@[ exp ] timeout:timeout];
  if (waitRes != XCTWaiterResultCompleted) {
    XCTFail(@"Timed out waiting for %lu event(s): %@", (unsigned long)events, name);
  }

  @synchronized(self) {
    NSUInteger take = MIN(events, _events.count);
    NSRange range = NSMakeRange(0, take);
    NSArray *result = [_events subarrayWithRange:range];
    [_events removeObjectsInRange:range];
    return result;
  }
}

- (id)awaitEventWithName:(NSString *)name {
  NSArray *events = [self awaitEvents:1 name:name];
  return events.firstObject;
}

- (id)awaitLocalEvent {
  while (YES) {
    id event = [self awaitEventWithName:@"local event"];
    if (!event) return nil;
    if ([event isKindOfClass:[FIRDocumentSnapshot class]] &&
        ((FIRDocumentSnapshot *)event).metadata.hasPendingWrites) {
      return event;
    }
    if ([event isKindOfClass:[FIRQuerySnapshot class]] &&
        ((FIRQuerySnapshot *)event).metadata.hasPendingWrites) {
      return event;
    }
  }
}

- (id)awaitRemoteEvent {
  while (YES) {
    id event = [self awaitEventWithName:@"remote event"];
    if (!event) return nil;
    if ([event isKindOfClass:[FIRDocumentSnapshot class]]) {
      FIRSnapshotMetadata *meta = ((FIRDocumentSnapshot *)event).metadata;
      if (!meta.hasPendingWrites) return event;
    }
    if ([event isKindOfClass:[FIRQuerySnapshot class]]) {
      FIRSnapshotMetadata *meta = ((FIRQuerySnapshot *)event).metadata;
      if (!meta.hasPendingWrites) return event;
    }
  }
}

- (void)assertNoAdditionalEvents {
  NSUInteger leftover = 0;
  @synchronized(self) {
    _rejectAdditionalEvents = YES;
    leftover = _events.count;
  }
  if (leftover > 0) {
    XCTFail(@"Expected no additional events, found %lu buffered.", (unsigned long)leftover);
  }
}

@end

#pragma mark - FSTIntegrationTestCase

static NSString *_enterpriseDatabaseIDOverride = nil;

@implementation FSTIntegrationTestCase {
  NSString *_tempRootPath;
  NSMutableSet<NSString *> *_trackedAppNames;
}

+ (NSString *)projectID {
  NSString *pid = NSProcessInfo.processInfo.environment[@"PROJECT_ID"];
  if (pid.length > 0) return pid;
  if ([self targetBackend] == FSTTargetBackendNightly) return @"firestore-sdk-nightly";
  return @"test-db";
}

+ (NSString *)databaseID {
  if (_enterpriseDatabaseIDOverride.length > 0) return _enterpriseDatabaseIDOverride;
  NSDictionary<NSString *, NSString *> *env = NSProcessInfo.processInfo.environment;
  NSString *dbID = env[@"TARGET_DATABASE_ID"];
  if (dbID.length > 0) return dbID;
  dbID = env[@"DATABASE_ID"];
  if (dbID.length > 0) return dbID;
  if ([self backendEdition] == FSTBackendEditionEnterprise &&
      [self targetBackend] != FSTTargetBackendEmulator) {
    NSString *entDB = env[@"ENTERPRISE_DATABASE_ID"];
    return entDB.length > 0 ? entDB : @"enterprise";
  }
  return @"(default)";
}

+ (FSTBackendEdition)backendEdition {
  NSString *raw = NSProcessInfo.processInfo.environment[@"BACKEND_EDITION"].lowercaseString;
  if ([raw isEqualToString:@"enterprise"]) {
    return FSTBackendEditionEnterprise;
  }
  return FSTBackendEditionStandard;
}

+ (FSTTargetBackend)targetBackend {
  NSString *raw = NSProcessInfo.processInfo.environment[@"TARGET_BACKEND"].lowercaseString;
  if ([raw isEqualToString:@"prod"]) return FSTTargetBackendProd;
  if ([raw isEqualToString:@"nightly"]) return FSTTargetBackendNightly;
  if ([raw isEqualToString:@"qa"]) return FSTTargetBackendQA;
  return FSTTargetBackendEmulator;
}

+ (void)switchToEnterpriseMode {
  NSDictionary<NSString *, NSString *> *env = NSProcessInfo.processInfo.environment;
  NSString *entDB = env[@"ENTERPRISE_DATABASE_ID"];
  if (entDB.length > 0) {
    _enterpriseDatabaseIDOverride = entDB;
  } else if ([self targetBackend] != FSTTargetBackendEmulator) {
    _enterpriseDatabaseIDOverride = @"enterprise";
  }
}

+ (bool)isRunningAgainstEmulator {
  return [self targetBackend] == FSTTargetBackendEmulator;
}

+ (FIRFirestoreSettings *)settings {
  FIRFirestoreSettings *s = [[FIRFirestoreSettings alloc] init];
  NSDictionary<NSString *, NSString *> *env = NSProcessInfo.processInfo.environment;
  switch ([self targetBackend]) {
    case FSTTargetBackendEmulator:
      s.host = env[@"FIRESTORE_EMULATOR_HOST"] ?: @"127.0.0.1:8080";
      s.sslEnabled = NO;
      break;
    case FSTTargetBackendNightly:
      s.host = env[@"DATASTORE_HOST"]
                   ?: ([self backendEdition] == FSTBackendEditionEnterprise
                           ? @"us-central1-test-firestore.sandbox.googleapis.com"
                           : @"nam5-test-firestore.sandbox.googleapis.com");
      s.sslEnabled = YES;
      break;
    case FSTTargetBackendProd:
      s.host = env[@"DATASTORE_HOST"] ?: @"firestore.googleapis.com";
      s.sslEnabled = YES;
      break;
    case FSTTargetBackendQA:
      s.host = env[@"DATASTORE_HOST"] ?: @"staging-firestore.sandbox.googleapis.com";
      s.sslEnabled = YES;
      break;
  }
  return s;
}

- (void)setUp {
  [super setUp];
  _tempRootPath = [NSTemporaryDirectory()
      stringByAppendingPathComponent:[NSString stringWithFormat:@"fst-objc-int-%@",
                                                                [[NSUUID UUID] UUIDString]]];
  [[NSFileManager defaultManager] createDirectoryAtPath:_tempRootPath
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
  _trackedAppNames = [NSMutableSet set];
  self.firestores = [NSMutableArray array];
  self.db = [self firestore];
  self.eventAccumulator = [FSTEventAccumulator accumulatorForTest:self];
}

- (void)tearDown {
  for (FIRFirestore *fs in self.firestores) {
    [self terminateFirestore:fs];
  }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
  self.firestores = nil;
  self.db = nil;
  self.eventAccumulator = nil;
#pragma clang diagnostic pop
  if (_tempRootPath.length > 0) {
    [[NSFileManager defaultManager] removeItemAtPath:_tempRootPath error:nil];
    _tempRootPath = nil;
  }
  if (_trackedAppNames.count > 0) {
    NSURL *appSupport =
        [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                               inDomains:NSUserDomainMask]
            .firstObject;
    if (appSupport) {
      NSURL *firestoreRoot = [appSupport URLByAppendingPathComponent:@"firestore" isDirectory:YES];
      for (NSString *appName in _trackedAppNames) {
        if (appName.length > 0) {
          NSURL *appDir = [firestoreRoot URLByAppendingPathComponent:appName isDirectory:YES];
          [[NSFileManager defaultManager] removeItemAtURL:appDir error:nil];
        }
      }
    }
    [_trackedAppNames removeAllObjects];
  }
  [super tearDown];
}

- (FIRFirestore *)firestore {
  return [self firestoreWithProjectID:[FSTIntegrationTestCase projectID]];
}

- (FIRFirestore *)firestoreWithProjectID:(NSString *)projectID {
  FIRApp *app =
      firebase::firestore::testutil::AppForUnitTesting(std::string_view(projectID.UTF8String));
  return [self firestoreWithApp:app];
}

- (void)triggerUserChangeWithUid:(NSString *)uid {
  for (FIRFirestore *fs in self.firestores) {
    FSTTriggerSwiftUserChange(fs, uid ? uid.UTF8String : nullptr);
  }
}

- (FIRFirestore *)firestoreWithApp:(FIRApp *)app {
  FIRFirestore *fs = [FIRFirestore firestoreForApp:app
                                          database:[FSTIntegrationTestCase databaseID]];
  FIRFirestoreSettings *settings = [FSTIntegrationTestCase settings];
  if (_tempRootPath.length > 0) {
    NSString *appKey = app.name.length > 0 ? app.name : @"default";
    NSString *instanceDir = [_tempRootPath stringByAppendingPathComponent:appKey];
    FSTSetSwiftSettingsPersistenceDir(settings, instanceDir.UTF8String);
  }
  fs.settings = settings;
  [self.firestores addObject:fs];
  if (app.name.length > 0) {
    [_trackedAppNames addObject:app.name];
  }
  return fs;
}

- (void)terminateFirestore:(FIRFirestore *)firestore {
  XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"terminate"];
  [firestore terminateWithCompletion:^(NSError *_Nullable error) {
    [exp fulfill];
  }];
  [self awaitExpectation:exp];
}

- (void)deleteApp:(FIRApp *)app {
  XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"deleteApp"];
  [app deleteApp:^(BOOL success) {
    XCTAssertTrue(success);
    [exp fulfill];
  }];
  [self awaitExpectation:exp];
}

- (NSString *)documentPath {
  NSString *autoID = [[[NSUUID UUID] UUIDString] stringByReplacingOccurrencesOfString:@"-"
                                                                           withString:@""];
  return [NSString stringWithFormat:@"test-collection/%@", autoID];
}

- (FIRDocumentReference *)documentRef {
  return [self.db documentWithPath:[self documentPath]];
}

- (FIRCollectionReference *)collectionRef {
  NSString *autoID = [[[NSUUID UUID] UUIDString] stringByReplacingOccurrencesOfString:@"-"
                                                                           withString:@""];
  return [self.db collectionWithPath:[NSString stringWithFormat:@"test-collection-%@", autoID]];
}

- (FIRCollectionReference *)collectionRefWithDocuments:
    (NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)documents {
  FIRCollectionReference *collection = [self collectionRef];
  [self writeAllDocuments:documents
             toCollection:[[self firestore] collectionWithPath:collection.path]];
  return collection;
}

- (void)writeAllDocuments:(NSDictionary<NSString *, NSDictionary<NSString *, id> *> *)documents
             toCollection:(FIRCollectionReference *)collection {
  NSMutableArray<XCTestExpectation *> *commits = [NSMutableArray array];
  __block FIRWriteBatch *writeBatch = nil;
  __block int writeBatchSize = 0;

  [documents enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSDictionary<NSString *, id> *value,
                                                 BOOL *) {
    if (!writeBatch) {
      writeBatch = [collection.firestore batch];
    }
    [writeBatch setData:value forDocument:[collection documentWithPath:key]];
    writeBatchSize++;
    if (writeBatchSize == 400) {
      XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"WriteBatch commit"];
      [writeBatch commitWithCompletion:^(NSError *_Nullable error) {
        XCTAssertNil(error, @"WriteBatch commit failed: %@", error);
        [exp fulfill];
      }];
      [commits addObject:exp];
      writeBatch = nil;
      writeBatchSize = 0;
    }
  }];

  if (writeBatch) {
    XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"WriteBatch commit"];
    [writeBatch commitWithCompletion:^(NSError *_Nullable error) {
      XCTAssertNil(error, @"WriteBatch commit failed: %@", error);
      [exp fulfill];
    }];
    [commits addObject:exp];
  }

  for (XCTestExpectation *exp in commits) {
    [self awaitExpectation:exp];
  }
}

- (void)readerAndWriterOnDocumentRef:(void (^)(FIRDocumentReference *,
                                               FIRDocumentReference *))action {
  FIRFirestore *reader = self.db;
  FIRFirestore *writer = [self firestore];
  NSString *path = [self documentPath];
  action([reader documentWithPath:path], [writer documentWithPath:path]);
}

- (FIRDocumentSnapshot *)readDocumentForRef:(FIRDocumentReference *)ref {
  return [self readDocumentForRef:ref source:FIRFirestoreSourceDefault];
}

- (FIRDocumentSnapshot *)readDocumentForRef:(FIRDocumentReference *)ref
                                     source:(FIRFirestoreSource)source {
  __block FIRDocumentSnapshot *result = nil;
  XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"getDocument"];
  [ref getDocumentWithSource:source
                  completion:^(FIRDocumentSnapshot *doc, NSError *_Nullable error) {
                    XCTAssertNil(error);
                    result = doc;
                    [exp fulfill];
                  }];
  [self awaitExpectation:exp];
  return result;
}

- (FIRQuerySnapshot *)readDocumentSetForRef:(FIRQuery *)query {
  return [self readDocumentSetForRef:query source:FIRFirestoreSourceDefault];
}

- (FIRQuerySnapshot *)readDocumentSetForRef:(FIRQuery *)query source:(FIRFirestoreSource)source {
  __block FIRQuerySnapshot *result = nil;
  XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"getDocuments"];
  [query getDocumentsWithSource:source
                     completion:^(FIRQuerySnapshot *documentSet, NSError *_Nullable error) {
                       XCTAssertNil(error);
                       result = documentSet;
                       [exp fulfill];
                     }];
  [self awaitExpectation:exp];
  return result;
}

- (FIRDocumentSnapshot *)readSnapshotForRef:(FIRDocumentReference *)ref requireOnline:(BOOL)online {
  __block FIRDocumentSnapshot *result = nil;
  __block BOOL fulfilled = NO;
  XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"listener"];
  id<FIRListenerRegistration> reg =
      [ref addSnapshotListenerWithIncludeMetadataChanges:YES
                                                listener:^(FIRDocumentSnapshot *snapshot,
                                                           NSError *error) {
                                                  XCTAssertNil(error);
                                                  if (!fulfilled &&
                                                      (!online || !snapshot.metadata.isFromCache)) {
                                                    fulfilled = YES;
                                                    result = snapshot;
                                                    [exp fulfill];
                                                  }
                                                }];
  [self awaitExpectation:exp];
  [reg remove];
  return result;
}

- (FIRAggregateQuerySnapshot *)readSnapshotForAggregate:(FIRAggregateQuery *)query {
  __block FIRAggregateQuerySnapshot *result = nil;
  XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"aggregate"];
  [query aggregationWithSource:FIRAggregateSourceServer
                    completion:^(FIRAggregateQuerySnapshot *snapshot, NSError *error) {
                      XCTAssertNil(error);
                      result = snapshot;
                      [exp fulfill];
                    }];
  [self awaitExpectation:exp];
  return result;
}

- (void)writeDocumentRef:(FIRDocumentReference *)ref data:(NSDictionary<NSString *, id> *)data {
  XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"setData"];
  [ref setData:data completion:[self completionForExpectation:exp]];
  [self awaitExpectation:exp];
}

- (void)updateDocumentRef:(FIRDocumentReference *)ref data:(NSDictionary<id, id> *)data {
  XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"updateData"];
  [ref updateData:data completion:[self completionForExpectation:exp]];
  [self awaitExpectation:exp];
}

- (void)deleteDocumentRef:(FIRDocumentReference *)ref {
  XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"deleteDocument"];
  [ref deleteDocumentWithCompletion:[self completionForExpectation:exp]];
  [self awaitExpectation:exp];
}

- (FIRDocumentReference *)addDocumentRef:(FIRCollectionReference *)ref
                                    data:(NSDictionary<NSString *, id> *)data {
  XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"addDocument"];
  FIRDocumentReference *doc = [ref addDocumentWithData:data
                                            completion:[self completionForExpectation:exp]];
  [self awaitExpectation:exp];
  return doc;
}

- (void)runTransaction:(FIRFirestore *)db
                 block:(id _Nullable (^)(FIRTransaction *, NSError **))block
            completion:(nullable void (^)(id _Nullable, NSError *_Nullable))completion {
  XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"runTransaction"];
  [db runTransactionWithOptions:nil
                          block:block
                     completion:^(id _Nullable result, NSError *_Nullable error) {
                       if (completion) {
                         completion(result, error);
                       }
                       [exp fulfill];
                     }];
  [self awaitExpectation:exp];
}

- (void)mergeDocumentRef:(FIRDocumentReference *)ref data:(NSDictionary<NSString *, id> *)data {
  XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"merge"];
  [ref setData:data merge:YES completion:[self completionForExpectation:exp]];
  [self awaitExpectation:exp];
}

- (void)mergeDocumentRef:(FIRDocumentReference *)ref
                    data:(NSDictionary<NSString *, id> *)data
                  fields:(NSArray<id> *)fields {
  XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"mergeFields"];
  [ref setData:data mergeFields:fields completion:[self completionForExpectation:exp]];
  [self awaitExpectation:exp];
}

- (void)commitWriteBatch:(FIRWriteBatch *)batch {
  XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"commitWriteBatch"];
  [batch commitWithCompletion:^(NSError *_Nullable error) {
    XCTAssertNil(error, @"WriteBatch commit failed: %@", error);
    [exp fulfill];
  }];
  [self awaitExpectation:exp];
}

- (void)disableNetwork {
  XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"disableNetwork"];
  [self.db disableNetworkWithCompletion:[self completionForExpectation:exp]];
  [self awaitExpectation:exp];
}

- (void)enableNetwork {
  XCTestExpectation *exp = [[XCTestExpectation alloc] initWithDescription:@"enableNetwork"];
  [self.db enableNetworkWithCompletion:[self completionForExpectation:exp]];
  [self awaitExpectation:exp];
}

- (void)checkOnlineAndOfflineCollection:(FIRQuery *)collection
                                  query:(FIRQuery *)query
                          matchesResult:(NSArray *)expectedDocs {
  [self readDocumentSetForRef:collection source:FIRFirestoreSourceServer];
  FIRQuerySnapshot *cacheFull = [self readDocumentSetForRef:query source:FIRFirestoreSourceCache];
  FIRQuerySnapshot *server = [self readDocumentSetForRef:query source:FIRFirestoreSourceServer];
  FIRQuerySnapshot *cacheRemote = [self readDocumentSetForRef:query source:FIRFirestoreSourceCache];
  XCTAssertEqualObjects(FIRQuerySnapshotGetIDs(server), FIRQuerySnapshotGetIDs(cacheFull));
  XCTAssertEqualObjects(FIRQuerySnapshotGetIDs(server), FIRQuerySnapshotGetIDs(cacheRemote));
  XCTAssertEqualObjects(FIRQuerySnapshotGetIDs(server), expectedDocs);
}

- (void)waitUntil:(BOOL (^)())predicate {
  NSTimeInterval start = [NSDate timeIntervalSinceReferenceDate];
  double waitSeconds = [self defaultExpectationWaitSeconds];
  while (!predicate() && ([NSDate timeIntervalSinceReferenceDate] - start < waitSeconds)) {
    [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                             beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
  }
  if (!predicate()) {
    XCTFail(@"Timeout in waitUntil");
  }
}

extern "C" NSArray<NSDictionary<NSString *, id> *> *FIRQuerySnapshotGetData(
    FIRQuerySnapshot *docs) {
  NSMutableArray<NSDictionary<NSString *, id> *> *result = [NSMutableArray array];
  for (FIRDocumentSnapshot *doc in docs.documents) {
    [result addObject:doc.data];
  }
  return result;
}

extern "C" NSArray<NSString *> *FIRQuerySnapshotGetIDs(FIRQuerySnapshot *docs) {
  NSMutableArray<NSString *> *result = [NSMutableArray array];
  for (FIRDocumentSnapshot *doc in docs.documents) {
    [result addObject:doc.documentID];
  }
  return result;
}

extern "C" NSArray<NSArray<id> *> *FIRQuerySnapshotGetDocChangesData(FIRQuerySnapshot *docs) {
  NSMutableArray<NSMutableArray<id> *> *result = [NSMutableArray array];
  for (FIRDocumentChange *docChange in docs.documentChanges) {
    NSMutableArray<id> *docChangeData = [NSMutableArray array];
    [docChangeData addObject:@(docChange.type)];
    [docChangeData addObject:docChange.document.documentID];
    [docChangeData addObject:docChange.document.data];
    [result addObject:docChangeData];
  }
  return result;
}

extern "C" NSArray<FIRDocumentReference *> *FIRDocumentReferenceArrayFromQuerySnapshot(
    FIRQuerySnapshot *docs) {
  NSMutableArray<FIRDocumentReference *> *result = [NSMutableArray array];
  for (FIRDocumentSnapshot *doc in docs.documents) {
    [result addObject:doc.reference];
  }
  return [result copy];
}

@end

#pragma mark - FSTAPIHelpers & app_testing & FSTTestingHooks

FIRFirestore *FSTTestFirestore(void) {
  static FIRFirestore *shared = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    NSString *tempDir = [NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSString stringWithFormat:@"fst-objc-unit-%@",
                                                                  [[NSUUID UUID] UUIDString]]];
    [[NSFileManager defaultManager] createDirectoryAtPath:tempDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    shared = FSTCreateSwiftTestFirestore("test-project", "(default)", "127.0.0.1:8080", false,
                                         tempDir.UTF8String);
  });
  return shared;
}

FIRCollectionReference *FSTTestCollectionRef(const char *path) {
  return [FSTTestFirestore() collectionWithPath:[NSString stringWithUTF8String:path]];
}

FIRDocumentReference *FSTTestDocRef(const char *path) {
  return [FSTTestFirestore() documentWithPath:[NSString stringWithUTF8String:path]];
}

namespace firebase {
namespace firestore {
namespace testutil {

FIROptions *OptionsForUnitTesting(std::string_view project_id) {
  FIROptions *options = [[FIROptions alloc] initWithGoogleAppID:@"1:123456789:ios:123456789"
                                                    GCMSenderID:@"123456789"];
  options.projectID = [[NSString alloc] initWithBytes:project_id.data()
                                               length:project_id.size()
                                             encoding:NSUTF8StringEncoding];
  options.APIKey = @"fake-api-key";
  return options;
}

FIRApp *AppForUnitTesting(std::string_view project_id) {
  return AppForUnitTesting(OptionsForUnitTesting(project_id));
}

FIRApp *AppForUnitTesting(FIROptions *options) {
  static NSUInteger counter = 0;
  NSString *name = [NSString stringWithFormat:@"firestore-unit-%lu", (unsigned long)++counter];
  [FIRApp configureWithName:name options:options];
  return [FIRApp appNamed:name];
}

}  // namespace testutil
}  // namespace firestore
}  // namespace firebase

extern "C" uint64_t FSTStartCapturingExistenceFilterMismatches(void);
extern "C" NSArray<NSDictionary *> *FSTStopCapturingExistenceFilterMismatches(uint64_t captureID);
extern "C" bool FSTBloomFilterMightContain(NSData *bitmap,
                                           int32_t padding,
                                           int32_t hashCount,
                                           const char *fullDocumentName);

@interface FSTTestingHooksBloomFilter ()
- (instancetype)initWithApplied:(BOOL)applied
                      hashCount:(int)hashCount
                   bitmapLength:(int)bitmapLength
                        padding:(int)padding
                      projectID:(NSString *)projectID
                     databaseID:(NSString *)databaseID
                         bitmap:(NSData *)bitmap;
@end

@implementation FSTTestingHooksBloomFilter {
  NSString *_projectID;
  NSString *_databaseID;
  NSData *_bitmap;
}

- (instancetype)initWithApplied:(BOOL)applied
                      hashCount:(int)hashCount
                   bitmapLength:(int)bitmapLength
                        padding:(int)padding
                      projectID:(NSString *)projectID
                     databaseID:(NSString *)databaseID
                         bitmap:(NSData *)bitmap {
  if ((self = [super init])) {
    _applied = applied;
    _hashCount = hashCount;
    _bitmapLength = bitmapLength;
    _padding = padding;
    _projectID = [projectID copy];
    _databaseID = [databaseID copy];
    _bitmap = [bitmap copy];
  }
  return self;
}

- (BOOL)mightContain:(FIRDocumentReference *)documentRef {
  if (!_bitmap || !documentRef) {
    return NO;
  }
  NSString *fullName = [NSString stringWithFormat:@"projects/%@/databases/%@/documents/%@",
                                                  _projectID, _databaseID, documentRef.path];
  return FSTBloomFilterMightContain(_bitmap, self.padding, self.hashCount, fullName.UTF8String)
             ? YES
             : NO;
}
@end

@interface FSTTestingHooksExistenceFilterMismatchInfo ()
- (instancetype)initWithLocalCacheCount:(int)localCacheCount
                   existenceFilterCount:(int)existenceFilterCount
                            bloomFilter:(nullable FSTTestingHooksBloomFilter *)bloomFilter;
@end

@implementation FSTTestingHooksExistenceFilterMismatchInfo
- (instancetype)initWithLocalCacheCount:(int)localCacheCount
                   existenceFilterCount:(int)existenceFilterCount
                            bloomFilter:(nullable FSTTestingHooksBloomFilter *)bloomFilter {
  if ((self = [super init])) {
    _localCacheCount = localCacheCount;
    _existenceFilterCount = existenceFilterCount;
    _bloomFilter = bloomFilter;
  }
  return self;
}
@end

@implementation FSTTestingHooks
+ (NSArray<FSTTestingHooksExistenceFilterMismatchInfo *> *)
    captureExistenceFilterMismatchesDuringBlock:(void (^)())block {
  uint64_t captureID = FSTStartCapturingExistenceFilterMismatches();
  NSArray<NSDictionary *> *rawEvents = nil;
  @try {
    if (block) block();
  } @finally {
    rawEvents = FSTStopCapturingExistenceFilterMismatches(captureID);
  }
  NSMutableArray<FSTTestingHooksExistenceFilterMismatchInfo *> *result =
      [NSMutableArray arrayWithCapacity:rawEvents.count];
  for (NSDictionary *dict in rawEvents) {
    FSTTestingHooksBloomFilter *bf = nil;
    NSData *bitmap = dict[@"bitmap"];
    if (bitmap) {
      bf = [[FSTTestingHooksBloomFilter alloc] initWithApplied:[dict[@"applied"] boolValue]
                                                     hashCount:[dict[@"hashCount"] intValue]
                                                  bitmapLength:[dict[@"bitmapLength"] intValue]
                                                       padding:[dict[@"padding"] intValue]
                                                     projectID:dict[@"projectID"]
                                                    databaseID:dict[@"databaseID"]
                                                        bitmap:bitmap];
    }
    FSTTestingHooksExistenceFilterMismatchInfo *info =
        [[FSTTestingHooksExistenceFilterMismatchInfo alloc]
            initWithLocalCacheCount:[dict[@"localCacheCount"] intValue]
               existenceFilterCount:[dict[@"existenceFilterCount"] intValue]
                        bloomFilter:bf];
    [result addObject:info];
  }
  return result;
}
@end

@implementation FIRPersistentCacheSettings (TestInternal)
- (firebase::firestore::api::TestInternalCacheSettings)internalSettings {
  NSNumber *num = [self valueForKey:@"sizeBytes"];
  if (!num) {
    [NSException raise:NSInternalInconsistencyException
                format:@"FIRPersistentCacheSettings did not expose a resolved sizeBytes value."];
  }
  return firebase::firestore::api::TestInternalCacheSettings{num.longLongValue};
}
@end

@interface FSTTestWorkerQueueBox : NSObject {
 @public
  firebase::firestore::util::TestWorkerQueueProxy proxy;
}
@end

@implementation FSTTestWorkerQueueBox
@end

@implementation FIRFirestore (TestWorkerQueue)
- (firebase::firestore::util::TestWorkerQueueProxy *)workerQueue {
  static const void *kWorkerQueueBoxKey = &kWorkerQueueBoxKey;
  @synchronized(self) {
    FSTTestWorkerQueueBox *box = objc_getAssociatedObject(self, kWorkerQueueBoxKey);
    if (!box) {
      box = [[FSTTestWorkerQueueBox alloc] init];
      box->proxy.firestorePtr = (__bridge void *)self;
      objc_setAssociatedObject(self, kWorkerQueueBoxKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return &box->proxy;
  }
}

- (std::shared_ptr<firebase::firestore::api::TestFirestoreWrappedProxy>)wrapped {
  auto proxy = std::make_shared<firebase::firestore::api::TestFirestoreWrappedProxy>();
  proxy->client_proxy.terminated = FSTIsSwiftFirestoreTerminated(self);
  return proxy;
}
@end
