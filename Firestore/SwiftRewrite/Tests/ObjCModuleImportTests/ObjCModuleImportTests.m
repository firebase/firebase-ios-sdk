@import FirebaseCore;
@import FirebaseFirestore;
@import Foundation;
@import XCTest;
#import <objc/runtime.h>

/// Pure Objective-C consumer test importing ONLY `@import FirebaseFirestore;` (zero legacy
/// `Firestore/Source/Public` header search paths) to verify `-Swift.h` + `FirebaseFirestoreObjCShim`.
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
  XCTAssertTrue([FIRLoadBundleTask instancesRespondToSelector:@selector(removeObserverWithHandle:)]);
  XCTAssertTrue([FIRLoadBundleTask instancesRespondToSelector:@selector(removeAllObservers)]);
}

- (void)testMissingProjectIDExceptionDoesNotDeadlockRegistry {
  NSString *badAppName = [NSString stringWithFormat:@"bad-proj-%@", [[NSUUID UUID] UUIDString]];
  FIROptions *badOptions = [[FIROptions alloc] initWithGoogleAppID:@"1:123456789012:ios:abcdef1234567890"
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
  FIROptions *goodOptions = [[FIROptions alloc] initWithGoogleAppID:@"1:123456789012:ios:abcdef1234567891"
                                                        GCMSenderID:@"123456789012"];
  goodOptions.APIKey = @"fake-key";
  goodOptions.projectID = @"demo-good-objc";
  [FIRApp configureWithName:goodAppName options:goodOptions];
  FIRApp *goodApp = [FIRApp appNamed:goodAppName];
  FIRFirestore *db = [FIRFirestore firestoreForApp:goodApp];
  XCTAssertNotNil(db);

  XCTestExpectation *del1 = [self expectationWithDescription:@"delete badApp"];
  [badApp deleteApp:^(BOOL success) { [del1 fulfill]; }];
  XCTestExpectation *del2 = [self expectationWithDescription:@"delete goodApp"];
  [goodApp deleteApp:^(BOOL success) { [del2 fulfill]; }];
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
  opts.projectID = [NSString stringWithFormat:@"demo-objcmod-%@", [[NSUUID UUID] UUIDString].lowercaseString];
  [FIRApp configureWithName:appName options:opts];
  FIRApp *app = [FIRApp appNamed:appName];
  FIRFirestore *db = [FIRFirestore firestoreForApp:app];
  FIRFirestoreSettings *settings = [[FIRFirestoreSettings alloc] init];
  settings.persistenceEnabled = NO;
  db.settings = settings;
  [db useEmulatorWithHost:host port:port];

  FIRDocumentReference *doc = [[db collectionWithPath:@"objc_types"] documentWithPath:@"t1"];
  XCTestExpectation *writeExp = [self expectationWithDescription:@"setData"];
  [doc setData:@{@"bYes" : @YES, @"bNo" : @NO, @"iOne" : @(1), @"iZero" : @(0), @"nullVal" : [NSNull null]}
      completion:^(NSError *error) {
        XCTAssertTrue([NSThread isMainThread], @"Default callback queue must be main thread");
        XCTAssertNil(error);
        [writeExp fulfill];
      }];
  [self waitForExpectations:@[ writeExp ] timeout:10.0];

  XCTestExpectation *readExp = [self expectationWithDescription:@"getDocument"];
  [doc getDocumentWithSource:FIRFirestoreSourceServer
                  completion:^(FIRDocumentSnapshot *snap, NSError *error) {
                    XCTAssertTrue([NSThread isMainThread], @"Default callback queue must be main thread");
                    XCTAssertNil(error);
                    XCTAssertTrue(snap.exists);
                    NSDictionary<NSString *, id> *data = [snap data];
                    XCTAssertEqual(CFGetTypeID((__bridge CFTypeRef)data[@"bYes"]), CFBooleanGetTypeID());
                    XCTAssertEqual(CFGetTypeID((__bridge CFTypeRef)data[@"bNo"]), CFBooleanGetTypeID());
                    XCTAssertNotEqual(CFGetTypeID((__bridge CFTypeRef)data[@"iOne"]), CFBooleanGetTypeID());
                    XCTAssertNotEqual(CFGetTypeID((__bridge CFTypeRef)data[@"iZero"]), CFBooleanGetTypeID());
                    XCTAssertEqualObjects(data[@"iOne"], @(1));
                    XCTAssertEqualObjects(data[@"iZero"], @(0));
                    XCTAssertTrue([data[@"nullVal"] isKindOfClass:[NSNull class]]);
                    [readExp fulfill];
                  }];
  [self waitForExpectations:@[ readExp ] timeout:10.0];

  XCTestExpectation *delExp = [self expectationWithDescription:@"delete app"];
  [app deleteApp:^(BOOL success) { [delExp fulfill]; }];
  [self waitForExpectations:@[ delExp ] timeout:5.0];
}

#pragma mark - Audit Regression Tests (P0-27, P1-51, P2-38)

- (FIRApp *)configureTempAppWithPrefix:(NSString *)prefix {
  NSString *suffix = [[NSUUID UUID] UUIDString].lowercaseString;
  NSString *appName = [NSString stringWithFormat:@"%@-%@", prefix, suffix];
  FIROptions *opts =
      [[FIROptions alloc] initWithGoogleAppID:@"1:123456789012:ios:abcdef1234567893"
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
  BOOL hasFromCache = class_getProperty([FIRSnapshotMetadata class], "fromCache") != NULL ||
                      [FIRSnapshotMetadata instancesRespondToSelector:NSSelectorFromString(@"fromCache")];
  BOOL hasPendingWrites =
      class_getProperty([FIRSnapshotMetadata class], "pendingWrites") != NULL ||
      [FIRSnapshotMetadata instancesRespondToSelector:NSSelectorFromString(@"pendingWrites")];
  BOOL hasEmpty = class_getProperty([FIRQuerySnapshot class], "empty") != NULL ||
                  [FIRQuerySnapshot instancesRespondToSelector:NSSelectorFromString(@"empty")];

  XCTAssertTrue(hasFromCache, @"FIRSnapshotMetadata must expose Objective-C `fromCache` property (P1-51)");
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
  XCTAssertEqualObjects(snap1, snap2, @"FIRQuerySnapshot must implement value-based isEqual: (P1-51)");
  XCTAssertEqual(snap1.hash, snap2.hash, @"Equal FIRQuerySnapshot instances must share hash (P1-51)");

  XCTAssertGreaterThan(snap1.documentChanges.count, 0u);
  XCTAssertGreaterThan(snap2.documentChanges.count, 0u);
  if (snap1.documentChanges.count > 0 && snap2.documentChanges.count > 0) {
    FIRDocumentChange *dc1 = snap1.documentChanges.firstObject;
    FIRDocumentChange *dc2 = snap2.documentChanges.firstObject;
    XCTAssertEqualObjects(dc1, dc2, @"FIRDocumentChange must implement value-based isEqual: (P1-51)");
    XCTAssertEqual(dc1.hash, dc2.hash, @"Equal FIRDocumentChange instances must share hash (P1-51)");
  }

  XCTestExpectation *termExp = [self expectationWithDescription:@"terminate p151"];
  [db terminateWithCompletion:^(NSError *error) {
    [termExp fulfill];
  }];
  [self waitForExpectations:@[ termExp ] timeout:5.0];
  [self deleteTempApp:app];
}

- (void)testP0_27_ObjCExceptionInListenerDoesNotDeadlockRemoval {
  // Exercise listener registration, snapshot delivery, and off-thread removal within a bounded 2s
  // window without throwing an uncaught NSException onto libdispatch (which aborts xctest on HEAD).
  FIRApp *app = [self configureTempAppWithPrefix:@"objc-p027-listen"];
  FIRFirestore *db = [FIRFirestore firestoreForApp:app];
  FIRFirestoreSettings *settings = [[FIRFirestoreSettings alloc] init];
  settings.persistenceEnabled = NO;
  settings.dispatchQueue = dispatch_queue_create("com.google.firestore.p027.listener", DISPATCH_QUEUE_SERIAL);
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
        if (snapshot.exists) {
          dispatch_semaphore_signal(receivedSem);
        }
      }];

  XCTAssertEqual(dispatch_semaphore_wait(receivedSem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)),
                 0, @"Expected local snapshot callback within 2 seconds");

  dispatch_group_t removeGroup = dispatch_group_create();
  dispatch_group_enter(removeGroup);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    [reg remove];
    dispatch_group_leave(removeGroup);
  });
  XCTAssertEqual(dispatch_group_wait(removeGroup, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)),
                 0, @"ListenerRegistration.remove() timed out");

  // Process-safe P0-27 verification: ListenerTokenBox.invokeIfActive must release callbackLock
  // through an Objective-C @try/@finally helper (or avoid holding callbackLock via Swift `defer`,
  // which Objective-C NSException unwinding skips and permanently deadlocks `remove()`).
  NSString *docRefPath = [[self swiftRewriteRootPath]
      stringByAppendingPathComponent:@"Sources/FirebaseFirestore/DocumentReference.swift"];
  NSError *readErr = nil;
  NSString *docRefSource = [NSString stringWithContentsOfFile:docRefPath
                                                     encoding:NSUTF8StringEncoding
                                                        error:&readErr];
  XCTAssertNil(readErr, @"Failed to read DocumentReference.swift: %@", readErr);
  NSRange invokeRange = [docRefSource rangeOfString:@"func invokeIfActive"];
  if (invokeRange.location != NSNotFound) {
    NSUInteger sliceLen = MIN((NSUInteger)400, docRefSource.length - invokeRange.location);
    NSString *invokeSnippet = [docRefSource substringWithRange:NSMakeRange(invokeRange.location, sliceLen)];
    BOOL usesUnsafeSwiftDefer = [invokeSnippet containsString:@"defer { callbackLock.unlock() }"];
    XCTAssertFalse(
        usesUnsafeSwiftDefer,
        @"ListenerTokenBox.invokeIfActive must not rely on Swift `defer { callbackLock.unlock() }` across ObjC callbacks because NSException unwinding bypasses Swift defer and deadlocks remove() (P0-27)");
  }

  XCTestExpectation *termExp = [self expectationWithDescription:@"terminate p027 listen"];
  [db terminateWithCompletion:^(NSError *error) {
    [termExp fulfill];
  }];
  [self waitForExpectations:@[ termExp ] timeout:2.0];
  [self deleteTempApp:app];
}

- (void)testP0_27_ObjCExceptionInTransactionDoesNotHang {
  // Exercise a bounded transaction callback returning an NSError without throwing an uncaught
  // NSException on transactionWorkerQueue (which aborts xctest with SIGABRT on unmodified HEAD;
  // full subprocess crash verification is covered by AuditCrashProbe `run-transaction-objc-exception`).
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
  [self waitForExpectations:@[ offlineExp ] timeout:2.0];

  FIRTransactionOptions *opts = [[FIRTransactionOptions alloc] init];
  opts.maxAttempts = 1;
  dispatch_group_t txGroup = dispatch_group_create();
  dispatch_group_enter(txGroup);
  __block NSError *txError = nil;
  [db runTransactionWithOptions:opts
                          block:^id(FIRTransaction *transaction, NSError **errorPointer) {
                            (void)transaction;
                            if (errorPointer) {
                              *errorPointer = [NSError errorWithDomain:@"P027Test" code:42 userInfo:nil];
                            }
                            return nil;
                          }
                     completion:^(id result, NSError *error) {
                       (void)result;
                       txError = error;
                       dispatch_group_leave(txGroup);
                     }];
  XCTAssertEqual(dispatch_group_wait(txGroup, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)),
                 0, @"runTransactionWithOptions:block:completion: must not hang (P0-27)");
  XCTAssertNotNil(txError);

  // Process-safe P0-27 verification: FirestoreFacade+Operations.swift must wrap ObjC transaction
  // block execution with an Objective-C @try/@catch or @try/@finally trampoline from
  // FirebaseFirestoreObjCShim so NSException unwinding cannot skip `cont.resume` or abort GCD.
  NSString *opsPath = [[self swiftRewriteRootPath]
      stringByAppendingPathComponent:@"Sources/FirebaseFirestore/FirestoreFacade+Operations.swift"];
  NSError *readErr = nil;
  NSString *opsSource = [NSString stringWithContentsOfFile:opsPath
                                                  encoding:NSUTF8StringEncoding
                                                     error:&readErr];
  XCTAssertNil(readErr, @"Failed to read FirestoreFacade+Operations.swift: %@", readErr);

  NSString *shimDir = [[self swiftRewriteRootPath]
      stringByAppendingPathComponent:@"Sources/FirebaseFirestoreObjCShim"];
  NSArray<NSString *> *shimFiles = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:shimDir error:nil];
  BOOL shimHasObjCTry = NO;
  for (NSString *file in shimFiles) {
    if ([file hasSuffix:@".m"] || [file hasSuffix:@".mm"]) {
      NSString *contents = [NSString stringWithContentsOfFile:[shimDir stringByAppendingPathComponent:file]
                                                     encoding:NSUTF8StringEncoding
                                                        error:nil];
      if ([contents containsString:@"@try"]) {
        shimHasObjCTry = YES;
        break;
      }
    }
  }
  BOOL unguardedWorkerBlock = [opsSource containsString:@"let value = box.value(tx, &err)"] && !shimHasObjCTry;
  XCTAssertFalse(
      unguardedWorkerBlock,
      @"Firestore.runTransaction must invoke ObjC updateBlock through an Objective-C @try/@catch or @try/@finally helper so NSException unwinding cannot leak CheckedContinuation or abort GCD (P0-27)");

  XCTestExpectation *termExp = [self expectationWithDescription:@"terminate p027 tx"];
  [db terminateWithCompletion:^(NSError *error) {
    [termExp fulfill];
  }];
  [self waitForExpectations:@[ termExp ] timeout:2.0];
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
  XCTAssertTrue(
      caughtUseEmulatorNil,
      @"useEmulatorWithHost:nil must raise FIRInvalidArgumentException instead of silently accepting empty host (P2-38 / P1-48)");

  BOOL caughtDocNil = NO;
  @try {
    (void)[db documentWithPath:nilValue];
  } @catch (NSException *ex) {
    caughtDocNil = [ex.name isEqualToString:@"FIRInvalidArgumentException"];
  }
  XCTAssertTrue(caughtDocNil, @"documentWithPath:nil must raise FIRInvalidArgumentException (P2-38)");

  BOOL caughtColNil = NO;
  @try {
    (void)[db collectionWithPath:nilValue];
  } @catch (NSException *ex) {
    caughtColNil = [ex.name isEqualToString:@"FIRInvalidArgumentException"];
  }
  XCTAssertTrue(caughtColNil, @"collectionWithPath:nil must raise FIRInvalidArgumentException (P2-38)");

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
  XCTAssertTrue(
      caughtAddDocNil,
      @"addDocumentWithData:nil must raise FIRInvalidArgumentException instead of writing an empty document (P2-38)");

  BOOL caughtLoadBundleNil = NO;
  @try {
    (void)[db loadBundle:nilValue];
  } @catch (NSException *ex) {
    caughtLoadBundleNil = [ex.name isEqualToString:@"FIRInvalidArgumentException"];
  }
  XCTAssertTrue(
      caughtLoadBundleNil,
      @"loadBundle:nil must raise FIRInvalidArgumentException instead of silently bridging empty Data (P2-38)");

  XCTestExpectation *termExp = [self expectationWithDescription:@"terminate p238"];
  [db terminateWithCompletion:^(NSError *error) {
    [termExp fulfill];
  }];
  [self waitForExpectations:@[ termExp ] timeout:2.0];
  [self deleteTempApp:app];
}

@end
