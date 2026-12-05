@import FirebaseCore;
@import FirebaseFirestore;
@import Foundation;
@import XCTest;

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
    return;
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

@end
