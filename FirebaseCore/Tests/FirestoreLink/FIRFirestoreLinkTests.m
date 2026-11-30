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

// Checks at run time that FirebaseCore works with the prebuilt FirebaseFirestoreInternal binary,
// which Swift Package Manager uses unless FIREBASE_SOURCE_FIRESTORE is set. The binary was
// compiled against FirebaseCore's internal API, so FirebaseCore must keep the contract it relies
// on:
//
// - Firestore registers itself from +load with +[FIRApp registerInternalLibrary:withName:], and
//   provides its instances through +[FIRComponent
//   componentWithProtocol:instantiationTiming:creationBlock:] and FIRComponentType.
// - Firestore logs through FIRLogBasic* and sets FirebaseCore's log level with FIRSetLoggerLevel*.
//
// scripts/core_api/check_binary_link.py checks the symbols, selectors and names that the binary
// uses. This test checks that they work. It runs with FirebaseCore linked statically (the
// CoreFirestoreLink target) and dynamically (scripts/core_api/binary_link). It never starts a
// Firestore client, so it doesn't use the network or the disk.

#import <TargetConditionals.h>
#if (TARGET_OS_IOS || TARGET_OS_OSX || TARGET_OS_TV) && defined(FIRESTORE_TRAIT_ENABLED)

#import <XCTest/XCTest.h>

#import <OSLog/OSLog.h>

@import FirebaseFirestore;

#import "FirebaseCore/Extension/FIRAppInternal.h"
#import "FirebaseCore/Extension/FIRLogger.h"
#import "FirebaseCore/Sources/Public/FirebaseCore/FirebaseCore.h"

NS_ASSUME_NONNULL_BEGIN

/// The service name that Firestore logs with, written out because the binary contains it.
static NSString *const kFIRFirestoreLinkService = @"[FirebaseFirestore]";

@interface FIRFirestoreLinkTests : XCTestCase
@end

@implementation FIRFirestoreLinkTests

+ (void)setUp {
  [super setUp];
  // FirebaseFirestoreInternal is a static framework, so the linker only keeps its object files if
  // something refers to them, as calling the Firestore API in an app does.
  (void)[FIRFirestore class];

  // Options built in code, as an app without a GoogleService-Info.plist would do. Firestore needs
  // a project ID.
  FIROptions *options = [[FIROptions alloc] initWithGoogleAppID:@"1:123:ios:123abc"
                                                    GCMSenderID:@"123"];
  options.APIKey = @"AIzaSy-ApiKeyWithValidFormat_0123456789";
  options.projectID = @"abc-xyz-123";
  NSString *bundleID = [NSBundle mainBundle].bundleIdentifier;
  if (bundleID) {
    options.bundleID = bundleID;
  }
  [FIRApp configureWithOptions:options];
}

- (void)testFirestoreRegistersWithFirebaseCore {
  // +[FIRApp registerInternalLibrary:withName:] adds the library to the user agent, with
  // FirebaseCore's version.
  NSString *userAgent = [FIRApp firebaseUserAgent];
  NSString *expected = [NSString stringWithFormat:@"fire-fst/%@", FIRApp.firebaseVersion];
  NSArray<NSString *> *components = [userAgent componentsSeparatedByString:@" "];
  XCTAssertTrue([components containsObject:expected],
                @"FirebaseFirestore didn't register with FirebaseCore. Expected %@ in: %@",
                expected, userAgent);
}

- (void)testFirestoreComesFromTheComponentContainer {
  FIRApp *app = [FIRApp defaultApp];
  XCTAssertNotNil(app);
  // The default instance comes from Firestore's component in the app's container, which caches
  // it. Creating an instance doesn't start a client.
  FIRFirestore *firestore = [FIRFirestore firestore];
  XCTAssertNotNil(firestore, @"FirebaseCore didn't create FirebaseFirestore's component.");
  XCTAssertEqual(firestore.app, app);
  XCTAssertEqual([FIRFirestore firestoreForApp:app], firestore);
  XCTAssertEqual([FIRFirestore firestore], firestore);
}

- (void)testFirestoreLogsThroughFirebaseCore {
  FIRApp *app = [FIRApp defaultApp];
  XCTAssertNotNil(app);
  FIRLoggerLevel originalLevel = FIRGetLoggerLevel();

  // +enableLogging: sets FirebaseCore's log level with FIRSetLoggerLevelDebug and
  // FIRSetLoggerLevelNotice.
  [FIRFirestore enableLogging:YES];
  XCTAssertEqual(FIRGetLoggerLevel(), FIRLoggerLevelDebug);
  [FIRFirestore enableLogging:NO];
  XCTAssertEqual(FIRGetLoggerLevel(), FIRLoggerLevelNotice);
  FIRSetLoggerLevel(originalLevel);

  // Replacing a custom host logs a warning with FIRLogBasicWarning. This only changes settings,
  // on an instance of its own, so it doesn't use the network.
  FIRFirestore *firestore = [FIRFirestore firestoreForApp:app database:@"binary-link"];
  FIRFirestoreSettings *settings = [[FIRFirestoreSettings alloc] init];
  settings.host = @"binary-link.invalid:1";
  firestore.settings = settings;
  NSDate *date = [NSDate date];
  [firestore useEmulatorWithHost:@"localhost" port:1];
  // The binary formats the host as "<invalid>", so don't match it.
  [self waitForFirestoreMessage:@"[I-FST000001] Overriding previously-set host value" since:date];
}

#pragma mark - Helpers

/// Waits up to 60 seconds for a message from FirebaseFirestore that contains `text` and was
/// logged at or after `date`. Fails the test if there's none.
- (void)waitForFirestoreMessage:(NSString *)text since:(NSDate *)date {
  if (@available(iOS 15, macOS 12, tvOS 15, *)) {
    // Run OSLogStore enumeration off the main thread so the main queue stays free while waiting,
    // and pace polls so simulator logd isn't saturated.
    static dispatch_queue_t logQueue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
      logQueue = dispatch_queue_create("com.google.firebase.core.firestorelink.log",
                                       DISPATCH_QUEUE_SERIAL);
    });

    NSString *targetText = [text copy];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:60];

    // Accessed only on the main thread.
    __block NSDate *nextPollDate = [NSDate date];
    __block BOOL finished = NO;
    __block BOOL scanInFlight = NO;
    __block BOOL matched = NO;
    __block NSArray<NSString *> *messages = @[];
    __block NSError *scanError = nil;
    __block NSString *errorContext = nil;

    while (!matched && !errorContext && [deadline timeIntervalSinceNow] > 0) {
      if (!scanInFlight && [nextPollDate timeIntervalSinceNow] <= 0) {
        scanInFlight = YES;
        dispatch_async(logQueue, ^{
          NSError *error = nil;
          NSString *context = nil;
          BOOL hit = NO;
          NSMutableArray<NSString *> *seen = [NSMutableArray array];
          OSLogStore *store = [OSLogStore storeWithScope:OSLogStoreCurrentProcessIdentifier
                                                   error:&error];
          if (!store) {
            context = @"Can't open the log";
          } else {
            NSPredicate *predicate = [NSPredicate
                predicateWithFormat:@"composedMessage CONTAINS %@", kFIRFirestoreLinkService];
            OSLogEnumerator *entries =
                [store entriesEnumeratorWithOptions:0
                                           position:[store positionWithDate:date]
                                          predicate:predicate
                                              error:&error];
            if (!entries) {
              context = @"Can't read the log";
            } else {
              for (OSLogEntry *entry in entries) {
                NSString *message = entry.composedMessage;
                [seen addObject:message];
                if ([message containsString:targetText]) {
                  hit = YES;
                  break;
                }
              }
            }
          }
          dispatch_async(dispatch_get_main_queue(), ^{
            scanInFlight = NO;
            if (finished) {
              return;
            }
            if (context) {
              scanError = error;
              errorContext = context;
            } else {
              messages = seen;
              matched = hit;
              nextPollDate = [NSDate dateWithTimeIntervalSinceNow:0.5];
            }
          });
        });
      }
      [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    }
    finished = YES;

    if (errorContext) {
      XCTFail(@"%@: %@", errorContext, scanError);
      return;
    }
    if (matched) {
      return;
    }
    XCTFail(@"FirebaseFirestore didn't log \"%@\" through FirebaseCore within 60 seconds. If no "
            @"message from this process can be read, a sandbox may be blocking access to the "
            @"log. Its messages since %@:\n%@",
            text, date, [messages componentsJoinedByString:@"\n"]);
  } else {
    XCTFail(@"OSLogStore needs iOS 15, macOS 12 or tvOS 15.");
  }
}

@end

NS_ASSUME_NONNULL_END

#endif  // (TARGET_OS_IOS || TARGET_OS_OSX || TARGET_OS_TV) && defined(FIRESTORE_TRAIT_ENABLED)
