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

@import FirebaseCore;
@import FirebaseFirestore;
@import Foundation;
@import XCTest;
#import <objc/runtime.h>

/// Pure Objective-C consumer test importing ONLY `@import FirebaseFirestore;` (zero legacy
/// `Firestore/Source/Public` header search paths) to verify `-Swift.h` +
/// `FirebaseFirestoreObjCShim`.
@interface ObjCModuleImportTests : XCTestCase
@end

@implementation ObjCModuleImportTests

- (void)testExportedCSymbolsAndErrorEnumAndLoadBundleTask {
  XCTAssertEqualObjects(FIRFirestoreErrorDomain, @"FIRFirestoreErrorDomain");
  XCTAssertEqual(kFIRFirestoreCacheSizeUnlimited, (int64_t)-1);
  XCTAssertEqual(FIRFirestoreErrorCodePermissionDenied, (FIRFirestoreErrorCode)7);
  XCTAssertEqual(FIRFirestoreErrorCodeUnavailable, (FIRFirestoreErrorCode)14);

  FIRFirestoreSettings *settings = [[FIRFirestoreSettings alloc] init];
  XCTAssertEqual(settings.dispatchQueue, dispatch_get_main_queue());
  XCTAssertTrue([FIRLoadBundleTask instancesRespondToSelector:@selector(addObserver:)]);
  XCTAssertTrue(
      [FIRLoadBundleTask instancesRespondToSelector:@selector(removeObserverWithHandle:)]);
  XCTAssertTrue([FIRLoadBundleTask instancesRespondToSelector:@selector(removeAllObservers)]);
}

- (void)testMissingProjectIDExceptionDoesNotDeadlockRegistry {
  NSString *badAppName = [NSString stringWithFormat:@"bad-proj-%@", [[NSUUID UUID] UUIDString]];
  FIROptions *badOptions =
      [[FIROptions alloc] initWithGoogleAppID:@"1:123456789012:ios:abcdef1234567890"
                                  GCMSenderID:@"123456789012"];
  badOptions.APIKey = @"fake-key";
  badOptions.projectID = nil;
  [FIRApp configureWithName:badAppName options:badOptions];
  FIRApp *badApp = [FIRApp appNamed:badAppName];
  XCTAssertNotNil(badApp);

  BOOL caught = NO;
  @try {
    (void)[FIRFirestore firestoreForApp:badApp];
  } @catch (NSException *ex) {
    caught = [ex.name isEqualToString:@"FIRInvalidArgumentException"];
  }
  XCTAssertTrue(caught, @"Expected FIRInvalidArgumentException for nil projectID");

  // Subsequent valid firestoreForApp: call MUST NOT deadlock `FSTFirestoreComponent` lock.
  NSString *goodAppName = [NSString stringWithFormat:@"good-proj-%@", [[NSUUID UUID] UUIDString]];
  FIROptions *goodOptions =
      [[FIROptions alloc] initWithGoogleAppID:@"1:123456789012:ios:abcdef1234567891"
                                  GCMSenderID:@"123456789012"];
  goodOptions.APIKey = @"fake-key";
  goodOptions.projectID = @"demo-good-objc";
  [FIRApp configureWithName:goodAppName options:goodOptions];
  FIRApp *goodApp = [FIRApp appNamed:goodAppName];
  FIRFirestore *db = [FIRFirestore firestoreForApp:goodApp];
  XCTAssertNotNil(db);

  XCTestExpectation *del1 = [self expectationWithDescription:@"delete badApp"];
  [badApp deleteApp:^(BOOL success) {
    [del1 fulfill];
  }];
  XCTestExpectation *del2 = [self expectationWithDescription:@"delete goodApp"];
  [goodApp deleteApp:^(BOOL success) {
    [del2 fulfill];
  }];
  [self waitForExpectations:@[ del1, del2 ] timeout:5.0];
}

- (void)testNSNumberIntVsBoolRoundTripAndMainQueueCallback {
  NSString *emu = NSProcessInfo.processInfo.environment[@"FIRESTORE_EMULATOR_HOST"];
  if (emu.length == 0) {
    XCTSkip(@"FIRESTORE_EMULATOR_HOST is not set; skipping emulator ObjC round-trip test.");
  }
  NSArray<NSString *> *parts = [emu componentsSeparatedByString:@":"];
  NSString *host = parts.firstObject ?: @"127.0.0.1";
  NSInteger port = parts.count > 1 ? [parts[1] integerValue] : 8080;

  NSString *appName = [NSString stringWithFormat:@"objc-mod-%@", [[NSUUID UUID] UUIDString]];
  FIROptions *opts = [[FIROptions alloc] initWithGoogleAppID:@"1:123456789012:ios:abcdef1234567892"
                                                 GCMSenderID:@"123456789012"];
  opts.APIKey = @"fake-key";
  opts.projectID =
      [NSString stringWithFormat:@"demo-objcmod-%@", [[NSUUID UUID] UUIDString].lowercaseString];
  [FIRApp configureWithName:appName options:opts];
  FIRApp *app = [FIRApp appNamed:appName];
  FIRFirestore *db = [FIRFirestore firestoreForApp:app];
  FIRFirestoreSettings *settings = [[FIRFirestoreSettings alloc] init];
  settings.persistenceEnabled = NO;
  db.settings = settings;
  [db useEmulatorWithHost:host port:port];

  FIRDocumentReference *doc = [[db collectionWithPath:@"objc_types"] documentWithPath:@"t1"];
  XCTestExpectation *writeExp = [self expectationWithDescription:@"setData"];
  [doc setData:@{
    @"bYes" : @YES,
    @"bNo" : @NO,
    @"iOne" : @(1),
    @"iZero" : @(0),
    @"nullVal" : [NSNull null]
  }
      completion:^(NSError *error) {
        XCTAssertTrue([NSThread isMainThread], @"Default callback queue must be main thread");
        XCTAssertNil(error);
        [writeExp fulfill];
      }];
  [self waitForExpectations:@[ writeExp ] timeout:10.0];

  XCTestExpectation *readExp = [self expectationWithDescription:@"getDocument"];
  [doc getDocumentWithSource:FIRFirestoreSourceServer
                  completion:^(FIRDocumentSnapshot *snap, NSError *error) {
                    XCTAssertTrue([NSThread isMainThread],
                                  @"Default callback queue must be main thread");
                    XCTAssertNil(error);
                    XCTAssertTrue(snap.exists);
                    NSDictionary<NSString *, id> *data = [snap data];
                    XCTAssertEqual(CFGetTypeID((__bridge CFTypeRef)data[@"bYes"]),
                                   CFBooleanGetTypeID());
                    XCTAssertEqual(CFGetTypeID((__bridge CFTypeRef)data[@"bNo"]),
                                   CFBooleanGetTypeID());
                    XCTAssertNotEqual(CFGetTypeID((__bridge CFTypeRef)data[@"iOne"]),
                                      CFBooleanGetTypeID());
                    XCTAssertNotEqual(CFGetTypeID((__bridge CFTypeRef)data[@"iZero"]),
                                      CFBooleanGetTypeID());
                    XCTAssertEqualObjects(data[@"iOne"], @(1));
                    XCTAssertEqualObjects(data[@"iZero"], @(0));
                    XCTAssertTrue([data[@"nullVal"] isKindOfClass:[NSNull class]]);
                    [readExp fulfill];
                  }];
  [self waitForExpectations:@[ readExp ] timeout:10.0];

  XCTestExpectation *delExp = [self expectationWithDescription:@"delete app"];
  [app deleteApp:^(BOOL success) {
    [delExp fulfill];
  }];
  [self waitForExpectations:@[ delExp ] timeout:5.0];
}

#pragma mark - Audit Regression Tests (P0-27, P1-51, P2-38)

- (FIRApp *)configureTempAppWithPrefix:(NSString *)prefix {
  NSString *suffix = [[NSUUID UUID] UUIDString].lowercaseString;
  NSString *appName = [NSString stringWithFormat:@"%@-%@", prefix, suffix];
  FIROptions *opts = [[FIROptions alloc] initWithGoogleAppID:@"1:123456789012:ios:abcdef1234567893"
                                                 GCMSenderID:@"123456789012"];
  opts.APIKey = @"fake-key";
  opts.projectID = [NSString stringWithFormat:@"demo-%@", suffix];
  [FIRApp configureWithName:appName options:opts];
  return [FIRApp appNamed:appName];
}

- (void)deleteTempApp:(FIRApp *)app {
  XCTestExpectation *delExp = [self expectationWithDescription:@"delete temp app"];
  [app deleteApp:^(BOOL success) {
    [delExp fulfill];
  }];
  [self waitForExpectations:@[ delExp ] timeout:5.0];
}

- (NSString *)swiftRewriteRootPath {
  NSString *thisFile = [NSString stringWithUTF8String:__FILE__];
  return [[[thisFile stringByDeletingLastPathComponent] stringByDeletingLastPathComponent]
      stringByDeletingLastPathComponent];
}

- (void)testP1_51_ObjCSurfaceSelectorsAndProtocols {
  // 1. Shipping ObjC property aliases (`fromCache`, `pendingWrites`, `empty`).
  BOOL hasFromCache =
      class_getProperty([FIRSnapshotMetadata class], "fromCache") != NULL ||
      [FIRSnapshotMetadata instancesRespondToSelector:NSSelectorFromString(@"fromCache")];
  BOOL hasPendingWrites =
      class_getProperty([FIRSnapshotMetadata class], "pendingWrites") != NULL ||
      [FIRSnapshotMetadata instancesRespondToSelector:NSSelectorFromString(@"pendingWrites")];
  BOOL hasEmpty = class_getProperty([FIRQuerySnapshot class], "empty") != NULL ||
                  [FIRQuerySnapshot instancesRespondToSelector:NSSelectorFromString(@"empty")];

  XCTAssertTrue(hasFromCache,
                @"FIRSnapshotMetadata must expose Objective-C `fromCache` property (P1-51)");
  XCTAssertTrue(hasPendingWrites,
                @"FIRSnapshotMetadata must expose Objective-C `pendingWrites` property (P1-51)");
  XCTAssertTrue(hasEmpty, @"FIRQuerySnapshot must expose Objective-C `empty` property (P1-51)");

  // 2. NSCopying protocol conformance on BSON and extended value classes.
  NSArray<Class> *copyableClasses = @[
    [FIRMinKey class],
    [FIRMaxKey class],
    [FIRRegexValue class],
    [FIRInt32Value class],
    [FIRDecimal128Value class],
    [FIRBSONObjectId class],
    [FIRBSONTimestamp class],
  ];
  for (Class cls in copyableClasses) {
    XCTAssertTrue([cls conformsToProtocol:@protocol(NSCopying)],
                  @"%@ must conform to NSCopying (P1-51)", NSStringFromClass(cls));
  }

  // 3. Value-based isEqual: / hash on FIRFilter.
  FIRFilter *f1 = [FIRFilter filterWhereField:@"score" isEqualTo:@(42)];
  FIRFilter *f2 = [FIRFilter filterWhereField:@"score" isEqualTo:@(42)];
  FIRFilter *f3 = [FIRFilter filterWhereField:@"score" isEqualTo:@(99)];
  XCTAssertEqualObjects(f1, f2, @"Equal FIRFilter instances must satisfy isEqual: (P1-51)");
  XCTAssertEqual(f1.hash, f2.hash, @"Equal FIRFilter instances must produce equal hashes (P1-51)");
  XCTAssertNotEqualObjects(f1, f3, @"Distinct FIRFilter instances must not compare equal (P1-51)");

  // 4. Value-based isEqual: / hash on FIRQuerySnapshot and FIRDocumentChange (pure offline).
  FIRApp *app = [self configureTempAppWithPrefix:@"objc-p151"];
  FIRFirestore *db = [FIRFirestore firestoreForApp:app];
  FIRFirestoreSettings *settings = [[FIRFirestoreSettings alloc] init];
  settings.persistenceEnabled = NO;
  db.settings = settings;

  XCTestExpectation *offlineExp = [self expectationWithDescription:@"disableNetwork"];
  [db disableNetworkWithCompletion:^(NSError *error) {
    XCTAssertNil(error);
    [offlineExp fulfill];
  }];
  [self waitForExpectations:@[ offlineExp ] timeout:5.0];

  FIRCollectionReference *col = [db collectionWithPath:@"p151_equality"];
  [[col documentWithPath:@"doc1"] setData:@{@"name" : @"alpha"} completion:nil];

  __block FIRQuerySnapshot *snap1 = nil;
  XCTestExpectation *read1Exp = [self expectationWithDescription:@"cache getDocuments 1"];
  [col getDocumentsWithSource:FIRFirestoreSourceCache
                   completion:^(FIRQuerySnapshot *snapshot, NSError *error) {
                     XCTAssertNil(error);
                     snap1 = snapshot;
                     [read1Exp fulfill];
                   }];
  [self waitForExpectations:@[ read1Exp ] timeout:5.0];

  __block FIRQuerySnapshot *snap2 = nil;
  XCTestExpectation *read2Exp = [self expectationWithDescription:@"cache getDocuments 2"];
  [col getDocumentsWithSource:FIRFirestoreSourceCache
                   completion:^(FIRQuerySnapshot *snapshot, NSError *error) {
                     XCTAssertNil(error);
                     snap2 = snapshot;
                     [read2Exp fulfill];
                   }];
  [self waitForExpectations:@[ read2Exp ] timeout:5.0];

  XCTAssertNotNil(snap1);
  XCTAssertNotNil(snap2);
  XCTAssertEqualObjects(snap1, snap2,
                        @"FIRQuerySnapshot must implement value-based isEqual: (P1-51)");
  XCTAssertEqual(snap1.hash, snap2.hash,
                 @"Equal FIRQuerySnapshot instances must share hash (P1-51)");

  XCTAssertGreaterThan(snap1.documentChanges.count, 0u);
  XCTAssertGreaterThan(snap2.documentChanges.count, 0u);
  if (snap1.documentChanges.count > 0 && snap2.documentChanges.count > 0) {
    FIRDocumentChange *dc1 = snap1.documentChanges.firstObject;
    FIRDocumentChange *dc2 = snap2.documentChanges.firstObject;
    XCTAssertEqualObjects(dc1, dc2,
                          @"FIRDocumentChange must implement value-based isEqual: (P1-51)");
    XCTAssertEqual(dc1.hash, dc2.hash,
                   @"Equal FIRDocumentChange instances must share hash (P1-51)");
  }

  XCTestExpectation *termExp = [self expectationWithDescription:@"terminate p151"];
  [db terminateWithCompletion:^(NSError *error) {
    [termExp fulfill];
  }];
  [self waitForExpectations:@[ termExp ] timeout:5.0];
  [self deleteTempApp:app];
}

- (void)testP0_27_ObjCExceptionInListenerDoesNotDeadlockRemoval {
  // Exercise listener registration, snapshot delivery, off-thread removal, and re-entrant removal
  // within bounded 2s windows. Throwing an uncaught NSException out of a GCD-dispatched listener
  // block aborts xctest inside libdispatch (`_dispatch_client_callout`), so direct in-process
  // `ListenerTokenBox` exception unwinding is covered in Swift by
  // `FacadeAndCodableAuditTests.testP0_27_ListenerTokenBoxObjCExceptionDoesNotDeadlockRemoval`,
  // while this test verifies real ObjC removal lifecycles and the exact `@try/@finally` call site.
  FIRApp *app = [self configureTempAppWithPrefix:@"objc-p027-listen"];
  FIRFirestore *db = [FIRFirestore firestoreForApp:app];
  FIRFirestoreSettings *settings = [[FIRFirestoreSettings alloc] init];
  settings.persistenceEnabled = NO;
  settings.dispatchQueue =
      dispatch_queue_create("com.google.firestore.p027.listener", DISPATCH_QUEUE_SERIAL);
  db.settings = settings;

  XCTestExpectation *offlineExp = [self expectationWithDescription:@"disableNetwork listener"];
  [db disableNetworkWithCompletion:^(NSError *error) {
    XCTAssertNil(error);
    [offlineExp fulfill];
  }];
  [self waitForExpectations:@[ offlineExp ] timeout:2.0];

  FIRDocumentReference *doc = [[db collectionWithPath:@"p027_listen"] documentWithPath:@"d1"];
  [doc setData:@{@"v" : @(1)} completion:nil];

  dispatch_semaphore_t receivedSem = dispatch_semaphore_create(0);
  id<FIRListenerRegistration> reg =
      [doc addSnapshotListener:^(FIRDocumentSnapshot *snapshot, NSError *error) {
        XCTAssertNil(error);
        if (snapshot.exists) {
          dispatch_semaphore_signal(receivedSem);
        }
      }];

  XCTAssertEqual(
      dispatch_semaphore_wait(receivedSem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)), 0,
      @"Expected local snapshot callback within 2 seconds");

  dispatch_group_t removeGroup = dispatch_group_create();
  dispatch_group_enter(removeGroup);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    [reg remove];
    dispatch_group_leave(removeGroup);
  });
  XCTAssertEqual(
      dispatch_group_wait(removeGroup, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)), 0,
      @"ListenerRegistration.remove() timed out");

  // Also verify re-entrant removal from inside an ObjC snapshot listener callback does not
  // deadlock `callbackLock`.
  dispatch_semaphore_t reentrantReadySem = dispatch_semaphore_create(0);
  dispatch_semaphore_t reentrantRemovedSem = dispatch_semaphore_create(0);
  __block id<FIRListenerRegistration> reentrantReg = nil;
  reentrantReg = [doc addSnapshotListener:^(FIRDocumentSnapshot *snapshot, NSError *error) {
    XCTAssertNil(error);
    if (snapshot.exists) {
      XCTAssertEqual(dispatch_semaphore_wait(reentrantReadySem,
                                             dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)),
                     0, @"Timed out waiting for re-entrant registration handle");
      [reentrantReg remove];
      dispatch_semaphore_signal(reentrantRemovedSem);
    }
  }];
  dispatch_semaphore_signal(reentrantReadySem);
  XCTAssertEqual(
      dispatch_semaphore_wait(reentrantRemovedSem,
                              dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)),
      0, @"Re-entrant ListenerRegistration.remove() inside callback timed out (P0-27 / P1-52)");

  // Non-vacuous P0-27 / P1-52 call-site verification: `ListenerTokenBox.invokeIfActive` must
  // unlock `callbackLock` via an Objective-C `@try/@finally` or `@try/@catch` trampoline (never
  // via Swift `defer`, which Objective-C `NSException` unwinding skips).
  NSString *docRefPath = [[self swiftRewriteRootPath]
      stringByAppendingPathComponent:@"Sources/FirebaseFirestore/DocumentReference.swift"];
  NSError *readErr = nil;
  NSString *docRefSource = [NSString stringWithContentsOfFile:docRefPath
                                                     encoding:NSUTF8StringEncoding
                                                        error:&readErr];
  XCTAssertNil(readErr, @"Failed to read DocumentReference.swift: %@", readErr);
  NSRange invokeRange = [docRefSource rangeOfString:@"func invokeIfActive"];
  XCTAssertNotEqual(
      invokeRange.location, (NSUInteger)NSNotFound,
      @"DocumentReference.swift must define ListenerTokenBox.invokeIfActive (P0-27 / P1-52)");
  if (invokeRange.location != NSNotFound) {
    NSUInteger searchStart = NSMaxRange(invokeRange);
    NSRange tailRange = NSMakeRange(searchStart, docRefSource.length - searchStart);
    NSRange nextFuncRange = [docRefSource rangeOfString:@"\n  func " options:0 range:tailRange];
    NSUInteger endLoc =
        (nextFuncRange.location != NSNotFound) ? nextFuncRange.location : docRefSource.length;
    NSString *invokeBody = [docRefSource
        substringWithRange:NSMakeRange(invokeRange.location, endLoc - invokeRange.location)];
    XCTAssertFalse(
        [invokeBody containsString:@"defer"],
        @"ListenerTokenBox.invokeIfActive must not use Swift `defer` for callbackLock.unlock() "
        @"because NSException unwinding bypasses Swift defer (P0-27 / P1-52)");
    BOOL usesObjCExceptionGuard = [invokeBody containsString:@"_FSTInvokeWithObjCFinally"] ||
                                  [invokeBody containsString:@"_FSTInvokeCatchingObjCException"];
    XCTAssertTrue(
        usesObjCExceptionGuard,
        @"ListenerTokenBox.invokeIfActive must wrap ObjC listener execution with an Objective-C "
        @"@try/@finally or @try/@catch helper (P0-27 / P1-52)");
    XCTAssertTrue(
        [invokeBody containsString:@"callbackLock.unlock()"],
        @"ListenerTokenBox.invokeIfActive must release callbackLock inside its ObjC finally block "
        @"(P0-27 / P1-52)");
  }

  XCTestExpectation *termExp = [self expectationWithDescription:@"terminate p027 listen"];
  [db terminateWithCompletion:^(NSError *error) {
    [termExp fulfill];
  }];
  [self waitForExpectations:@[ termExp ] timeout:2.0];
  [self deleteTempApp:app];
}

- (void)testP0_27_ObjCExceptionInTransactionDoesNotHang {
  // Real behavioral Objective-C verification (P0-27 / P1-52): throw an actual NSException from
  // inside `runTransactionWithBlock:completion:`, verify completion is invoked with an error
  // (no indefinite hang or process abort), and verify subsequent Firestore operations still work.
  FIRApp *app = [self configureTempAppWithPrefix:@"objc-p027-tx"];
  FIRFirestore *db = [FIRFirestore firestoreForApp:app];
  FIRFirestoreSettings *settings = [[FIRFirestoreSettings alloc] init];
  settings.persistenceEnabled = NO;
  settings.dispatchQueue =
      dispatch_queue_create("com.google.firestore.p027.transaction", DISPATCH_QUEUE_SERIAL);
  db.settings = settings;

  XCTestExpectation *offlineExp = [self expectationWithDescription:@"disableNetwork tx"];
  [db disableNetworkWithCompletion:^(NSError *error) {
    XCTAssertNil(error);
    [offlineExp fulfill];
  }];
  [self waitForExpectations:@[ offlineExp ] timeout:5.0];

  dispatch_group_t txGroup = dispatch_group_create();
  dispatch_group_enter(txGroup);
  __block BOOL blockExecuted = NO;
  __block id txResult = nil;
  __block NSError *txError = nil;
  [db
      runTransactionWithBlock:^id(FIRTransaction *transaction, NSError **errorPointer) {
        (void)transaction;
        (void)errorPointer;
        blockExecuted = YES;
        @throw [NSException exceptionWithName:@"TestUserException" reason:@"boom" userInfo:nil];
      }
      completion:^(id result, NSError *error) {
        txResult = result;
        txError = error;
        dispatch_group_leave(txGroup);
      }];
  XCTAssertEqual(
      dispatch_group_wait(txGroup, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0,
      @"runTransactionWithBlock:completion: must invoke completion instead of hanging when "
      @"updateBlock throws NSException (P0-27 / P1-52)");
  XCTAssertTrue(blockExecuted, @"Transaction updateBlock must have executed");
  XCTAssertNil(txResult, @"Throwing transaction must not return a non-nil result");
  XCTAssertNotNil(txError, @"Throwing transaction must complete with an error (P0-27 / P1-52)");
  XCTAssertEqualObjects(txError.domain, FIRFirestoreErrorDomain);
  XCTAssertEqual(txError.code, FIRFirestoreErrorCodeInvalidArgument);
  XCTAssertTrue([txError.localizedDescription containsString:@"boom"],
                @"Expected exception reason in error description; got: %@",
                txError.localizedDescription);

  // Verify subsequent transactions and document operations still work without deadlock.
  dispatch_group_t recoveryTxGroup = dispatch_group_create();
  dispatch_group_enter(recoveryTxGroup);
  __block id recoveryResult = nil;
  __block NSError *recoveryError = nil;
  [db
      runTransactionWithBlock:^id(FIRTransaction *transaction, NSError **errorPointer) {
        (void)transaction;
        (void)errorPointer;
        return @"recovered";
      }
      completion:^(id result, NSError *error) {
        recoveryResult = result;
        recoveryError = error;
        dispatch_group_leave(recoveryTxGroup);
      }];
  XCTAssertEqual(
      dispatch_group_wait(recoveryTxGroup, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0,
      @"Subsequent runTransaction after NSException must not deadlock (P0-27 / P1-52)");
  XCTAssertNil(recoveryError);
  XCTAssertEqualObjects(recoveryResult, @"recovered");

  FIRDocumentReference *doc = [[db collectionWithPath:@"p027_tx_after"] documentWithPath:@"d1"];
  [doc setData:@{@"afterTxException" : @YES} completion:nil];
  XCTestExpectation *readAfterExp =
      [self expectationWithDescription:@"cache read after throwing transaction"];
  [doc getDocumentWithSource:FIRFirestoreSourceCache
                  completion:^(FIRDocumentSnapshot *snapshot, NSError *error) {
                    XCTAssertNil(error);
                    XCTAssertTrue(snapshot.exists);
                    XCTAssertEqualObjects(snapshot[@"afterTxException"], @YES);
                    [readAfterExp fulfill];
                  }];
  [self waitForExpectations:@[ readAfterExp ] timeout:5.0];

  XCTestExpectation *termExp = [self expectationWithDescription:@"terminate p027 tx"];
  [db terminateWithCompletion:^(NSError *error) {
    [termExp fulfill];
  }];
  [self waitForExpectations:@[ termExp ] timeout:5.0];
  [self deleteTempApp:app];
}

- (void)testP2_38_ObjCNilSafetyThrowsInvalidArgumentException {
  FIRApp *app = [self configureTempAppWithPrefix:@"objc-p238-nil"];
  FIRFirestore *db = [FIRFirestore firestoreForApp:app];
  FIRFirestoreSettings *settings = [[FIRFirestoreSettings alloc] init];
  settings.persistenceEnabled = NO;
  db.settings = settings;

  id nilValue = nil;

  // Test useEmulatorWithHost:nil BEFORE starting Firestore so it checks invalid argument rather
  // than post-start illegal state.
  BOOL caughtUseEmulatorNil = NO;
  @try {
    [db useEmulatorWithHost:nilValue port:8080];
  } @catch (NSException *ex) {
    caughtUseEmulatorNil = [ex.name isEqualToString:@"FIRInvalidArgumentException"];
  }
  XCTAssertTrue(caughtUseEmulatorNil,
                @"useEmulatorWithHost:nil must raise FIRInvalidArgumentException instead of "
                @"silently accepting empty host (P2-38 / P1-48)");

  BOOL caughtDocNil = NO;
  @try {
    (void)[db documentWithPath:nilValue];
  } @catch (NSException *ex) {
    caughtDocNil = [ex.name isEqualToString:@"FIRInvalidArgumentException"];
  }
  XCTAssertTrue(caughtDocNil,
                @"documentWithPath:nil must raise FIRInvalidArgumentException (P2-38)");

  BOOL caughtColNil = NO;
  @try {
    (void)[db collectionWithPath:nilValue];
  } @catch (NSException *ex) {
    caughtColNil = [ex.name isEqualToString:@"FIRInvalidArgumentException"];
  }
  XCTAssertTrue(caughtColNil,
                @"collectionWithPath:nil must raise FIRInvalidArgumentException (P2-38)");

  XCTestExpectation *offlineExp = [self expectationWithDescription:@"disableNetwork p238"];
  [db disableNetworkWithCompletion:^(NSError *error) {
    XCTAssertNil(error);
    [offlineExp fulfill];
  }];
  [self waitForExpectations:@[ offlineExp ] timeout:2.0];

  FIRCollectionReference *col = [db collectionWithPath:@"p238_nil_safety"];
  BOOL caughtAddDocNil = NO;
  @try {
    (void)[col addDocumentWithData:nilValue];
  } @catch (NSException *ex) {
    caughtAddDocNil = [ex.name isEqualToString:@"FIRInvalidArgumentException"];
  }
  XCTAssertTrue(caughtAddDocNil, @"addDocumentWithData:nil must raise FIRInvalidArgumentException "
                                 @"instead of writing an empty document (P2-38)");

  BOOL caughtLoadBundleNil = NO;
  @try {
    (void)[db loadBundle:nilValue];
  } @catch (NSException *ex) {
    caughtLoadBundleNil = [ex.name isEqualToString:@"FIRInvalidArgumentException"];
  }
  XCTAssertTrue(caughtLoadBundleNil, @"loadBundle:nil must raise FIRInvalidArgumentException "
                                     @"instead of silently bridging empty Data (P2-38)");

  XCTestExpectation *termExp = [self expectationWithDescription:@"terminate p238"];
  [db terminateWithCompletion:^(NSError *error) {
    [termExp fulfill];
  }];
  [self waitForExpectations:@[ termExp ] timeout:2.0];
  [self deleteTempApp:app];
}

#pragma mark - Pass 2 Audit Regression Tests (P1-34, P1-40)

- (void)testPass2_P1_34_PublicObjCModuleDoesNotLeakInternalShimHelpers {
  NSString *includeDir = [[self swiftRewriteRootPath]
      stringByAppendingPathComponent:@"Sources/FirebaseFirestoreObjCShim/include"];
  NSString *errorsHeaderPath = [includeDir stringByAppendingPathComponent:@"FIRFirestoreErrors.h"];

  NSError *readErr = nil;
  NSString *errorsHeader = [NSString stringWithContentsOfFile:errorsHeaderPath
                                                     encoding:NSUTF8StringEncoding
                                                        error:&readErr];
  XCTAssertNil(readErr, @"Failed to read public FIRFirestoreErrors.h: %@", readErr);
  XCTAssertNotNil(errorsHeader);

  // Confirm the genuine public ABI declarations remain in FIRFirestoreErrors.h.
  XCTAssertTrue([errorsHeader containsString:@"FIRFirestoreErrorDomain"]);
  XCTAssertTrue([errorsHeader containsString:@"kFIRFirestoreCacheSizeUnlimited"]);
  XCTAssertTrue([errorsHeader containsString:@"FIRFirestoreErrorCode"]);

  // Inspect all public headers in `FirebaseFirestoreObjCShim/include` exported via
  // `@_exported import FirebaseFirestoreObjCShim` and assert internal runtime trampolines and
  // method swizzlers are absent from the public module surface.
  NSError *dirErr = nil;
  NSArray<NSString *> *entries =
      [[NSFileManager defaultManager] contentsOfDirectoryAtPath:includeDir error:&dirErr];
  XCTAssertNil(dirErr, @"Failed to list FirebaseFirestoreObjCShim/include: %@", dirErr);
  NSArray<NSString *> *leakedHelpers = @[
    @"_FSTInvokeWithObjCFinally",
    @"_FSTInvokeCatchingObjCException",
    @"_FSTInstallSettingsNilGuards",
  ];
  for (NSString *entry in entries) {
    if (![entry hasSuffix:@".h"]) {
      continue;
    }
    NSString *headerPath = [includeDir stringByAppendingPathComponent:entry];
    NSError *headerErr = nil;
    NSString *headerSource = [NSString stringWithContentsOfFile:headerPath
                                                       encoding:NSUTF8StringEncoding
                                                          error:&headerErr];
    XCTAssertNil(headerErr, @"Failed to read public header %@: %@", entry, headerErr);
    for (NSString *symbol in leakedHelpers) {
      XCTAssertFalse([headerSource containsString:symbol],
                     @"Public header %@ exported by `@import FirebaseFirestore;` must not leak "
                     @"internal ObjC shim helper %@ (P1-34 / TB-03 / FC-16)",
                     entry, symbol);
    }
  }
}

- (void)testPass2_P1_40_SetDataMergeFieldsAcceptsNullableObjCTypeEncoding {
  // Verify runtime selector availability and ObjC object parameter encoding (`@`) on
  // `FIRDocumentReference`. Do not invoke `setData:mergeFields:nil` in-process here because
  // unfixed code traps with SIGTRAP inside Swift's nonnull NSArray bridge thunk.
  Method setMergeFields =
      class_getInstanceMethod([FIRDocumentReference class], @selector(setData:mergeFields:));
  XCTAssertTrue(setMergeFields != NULL,
                @"FIRDocumentReference must implement setData:mergeFields:");
  if (setMergeFields != NULL) {
    XCTAssertEqual(method_getNumberOfArguments(setMergeFields), 4u);
    char argEncoding[32] = {0};
    method_getArgumentType(setMergeFields, 3, argEncoding, sizeof(argEncoding));
    XCTAssertEqual(argEncoding[0], '@');
  }

  Method setMergeFieldsCompletion = class_getInstanceMethod(
      [FIRDocumentReference class], @selector(setData:mergeFields:completion:));
  XCTAssertTrue(setMergeFieldsCompletion != NULL,
                @"FIRDocumentReference must implement setData:mergeFields:completion:");
  if (setMergeFieldsCompletion != NULL) {
    XCTAssertEqual(method_getNumberOfArguments(setMergeFieldsCompletion), 5u);
    char argEncoding[32] = {0};
    method_getArgumentType(setMergeFieldsCompletion, 3, argEncoding, sizeof(argEncoding));
    XCTAssertEqual(argEncoding[0], '@');
  }

  // Verify both Objective-C bridge wrappers in `DocumentReference.swift` accept nullable `Any?`
  // (`id _Nullable`) for `mergeFields` rather than nonnull `[Any]` (`NSArray * _Nonnull`).
  NSString *docRefPath = [[self swiftRewriteRootPath]
      stringByAppendingPathComponent:@"Sources/FirebaseFirestore/DocumentReference.swift"];
  NSError *readErr = nil;
  NSString *docRefSource = [NSString stringWithContentsOfFile:docRefPath
                                                     encoding:NSUTF8StringEncoding
                                                        error:&readErr];
  XCTAssertNil(readErr, @"Failed to read DocumentReference.swift: %@", readErr);

  NSError *nullableRegexErr = nil;
  NSRegularExpression *nullableMergeFieldsRegex =
      [NSRegularExpression regularExpressionWithPattern:@"mergeFields[^:]*:\\s*Any\\?"
                                                options:0
                                                  error:&nullableRegexErr];
  XCTAssertNil(nullableRegexErr);

  NSError *nonnullArrayRegexErr = nil;
  NSRegularExpression *nonnullArrayMergeFieldsRegex =
      [NSRegularExpression regularExpressionWithPattern:@"mergeFields[^:]*:\\s*\\[Any\\]\\s*[,)]"
                                                options:0
                                                  error:&nonnullArrayRegexErr];
  XCTAssertNil(nonnullArrayRegexErr);

  NSArray<NSString *> *objcSelectors = @[
    @"@objc(setData:mergeFields:)",
    @"@objc(setData:mergeFields:completion:)",
  ];
  for (NSString *attr in objcSelectors) {
    NSRange attrRange = [docRefSource rangeOfString:attr];
    XCTAssertNotEqual(attrRange.location, (NSUInteger)NSNotFound,
                      @"DocumentReference.swift must declare %@ (P1-40 / FR-06)", attr);
    if (attrRange.location == NSNotFound) {
      continue;
    }
    NSRange tailRange = NSMakeRange(attrRange.location, docRefSource.length - attrRange.location);
    NSRange braceRange = [docRefSource rangeOfString:@"{" options:0 range:tailRange];
    XCTAssertNotEqual(braceRange.location, (NSUInteger)NSNotFound,
                      @"Failed to locate signature closing brace for %@", attr);
    if (braceRange.location == NSNotFound) {
      continue;
    }
    NSString *signature =
        [docRefSource substringWithRange:NSMakeRange(attrRange.location,
                                                     braceRange.location - attrRange.location)];
    NSRange sigFullRange = NSMakeRange(0, signature.length);
    XCTAssertNotNil([nullableMergeFieldsRegex firstMatchInString:signature
                                                         options:0
                                                           range:sigFullRange],
                    @"%@ must accept nullable `Any?` (`id _Nullable`) for mergeFields instead of "
                    @"nonnull `[Any]`; found:\n%@ (P1-40 / FR-06)",
                    attr, signature);
    XCTAssertNil([nonnullArrayMergeFieldsRegex firstMatchInString:signature
                                                          options:0
                                                            range:sigFullRange],
                 @"%@ must not type mergeFields as nonnull `[Any]` which SIGTRAPs on nil from "
                 @"Objective-C; found:\n%@ (P1-40 / FR-06)",
                 attr, signature);
  }
}

@end
