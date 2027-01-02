// Copyright 2027 Google LLC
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

#import <XCTest/XCTest.h>

#include "Crashlytics/Crashlytics/Components/FIRCLSContext.h"
#include "Crashlytics/Crashlytics/Components/FIRCLSGlobals.h"
#include "Crashlytics/Crashlytics/Handlers/FIRCLSException.h"
#include "Crashlytics/Crashlytics/Helpers/FIRCLSFile.h"
#import "Crashlytics/Crashlytics/Models/FIRCLSInternalReport.h"

#if CLS_APPKIT_EXCEPTION_HANDLING
#import <objc/runtime.h>
#endif

#if CLS_APPKIT_EXCEPTION_HANDLING

static NSInteger gOriginalReportExceptionCallCount = 0;
static id gOriginalReportExceptionSelf = nil;
static SEL gOriginalReportExceptionCmd = NULL;
static NSException *gOriginalReportExceptionArg = nil;

static void FIRCLSTestOriginalReportException(id self, SEL cmd, NSException *exception) {
  gOriginalReportExceptionCallCount += 1;
  gOriginalReportExceptionSelf = self;
  gOriginalReportExceptionCmd = cmd;
  gOriginalReportExceptionArg = exception;
}

static Method FIRCLSTestGetNSApplicationReportExceptionMethod(void) {
  Class nsApplicationClass = NSClassFromString(@"NSApplication");
  if (!nsApplicationClass) {
    return NULL;
  }
  return class_getInstanceMethod(nsApplicationClass, NSSelectorFromString(@"reportException:"));
}

static BOOL FIRCLSTestIsRunningWithAppKit(void) {
#if TARGET_OS_IPHONE
  NSProcessInfo *processInfo = [NSProcessInfo processInfo];
  if (!processInfo.isiOSAppOnMac && !processInfo.isMacCatalystApp) {
    return NO;
  }
#endif
  return FIRCLSTestGetNSApplicationReportExceptionMethod() != NULL;
}

#endif  // CLS_APPKIT_EXCEPTION_HANDLING

@interface FIRCLSExceptionTests : XCTestCase

@property(nonatomic, copy) NSString *tempDir;
@property(nonatomic, copy) NSString *exceptionPath;
@property(nonatomic, copy) NSString *crashedMarkerPath;
@property(nonatomic, strong) id previousCrashOnExceptionsValue;
#if CLS_APPKIT_EXCEPTION_HANDLING
@property(nonatomic, assign) IMP savedNSApplicationReportExceptionImp;
#endif

@end

@implementation FIRCLSExceptionTests

- (void)setUp {
  [super setUp];

  self.tempDir = [NSTemporaryDirectory()
      stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
  [[NSFileManager defaultManager] createDirectoryAtPath:self.tempDir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
  self.exceptionPath =
      [self.tempDir stringByAppendingPathComponent:FIRCLSReportExceptionFile];
  self.crashedMarkerPath =
      [self.tempDir stringByAppendingPathComponent:@"previously_crashed"];

  self.previousCrashOnExceptionsValue =
      [[NSUserDefaults standardUserDefaults] objectForKey:@"NSApplicationCrashOnExceptions"];

#if CLS_APPKIT_EXCEPTION_HANDLING
  gOriginalReportExceptionCallCount = 0;
  gOriginalReportExceptionSelf = nil;
  gOriginalReportExceptionCmd = NULL;
  gOriginalReportExceptionArg = nil;

  Method m = FIRCLSTestGetNSApplicationReportExceptionMethod();
  self.savedNSApplicationReportExceptionImp = m != NULL ? method_getImplementation(m) : NULL;
#endif

  [self resetCrashlyticsContext];
}

- (void)tearDown {
#if CLS_APPKIT_EXCEPTION_HANDLING
  Method m = FIRCLSTestGetNSApplicationReportExceptionMethod();
  if (m != NULL && self.savedNSApplicationReportExceptionImp != NULL) {
    method_setImplementation(m, self.savedNSApplicationReportExceptionImp);
  }
  gOriginalReportExceptionSelf = nil;
  gOriginalReportExceptionArg = nil;
#endif

  if (self.previousCrashOnExceptionsValue != nil) {
    [[NSUserDefaults standardUserDefaults] setObject:self.previousCrashOnExceptionsValue
                                              forKey:@"NSApplicationCrashOnExceptions"];
  } else {
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"NSApplicationCrashOnExceptions"];
  }

  free((void *)_firclsContext.readonly->exception.path);
  free((void *)_firclsContext.readonly->previouslyCrashedFileFullPath);
  FIRCLSContextBaseDeinit();

  [[NSFileManager defaultManager] removeItemAtPath:self.tempDir error:nil];

  [super tearDown];
}

- (void)resetCrashlyticsContext {
  FIRCLSContextBaseInit();
  _firclsContext.readonly->exception.path = strdup([self.exceptionPath fileSystemRepresentation]);
  _firclsContext.readonly->previouslyCrashedFileFullPath =
      strdup([self.crashedMarkerPath fileSystemRepresentation]);
  _firclsContext.readonly->initialized = true;
}

- (NSArray<NSDictionary *> *)recordedExceptionSections {
  NSArray *sections = FIRCLSFileReadSections(_firclsContext.readonly->exception.path, false, nil);
  NSMutableArray<NSDictionary *> *exceptions = [NSMutableArray array];
  for (NSDictionary *section in sections) {
    if (section[@"exception"] != nil) {
      [exceptions addObject:section[@"exception"]];
    }
  }
  return exceptions;
}

- (NSException *)raisedTestExceptionWithName:(NSExceptionName)name reason:(NSString *)reason {
  NSException *caught = nil;
  @try {
    [[NSException exceptionWithName:name reason:reason userInfo:nil] raise];
  } @catch (NSException *exception) {
    caught = exception;
  }
  return caught;
}

#if CLS_APPKIT_EXCEPTION_HANDLING

- (void)testInitializeDoesNotSwizzleWhenCrashOnExceptionsDisabled {
  [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"NSApplicationCrashOnExceptions"];

  Method m = FIRCLSTestGetNSApplicationReportExceptionMethod();
  if (m != NULL) {
    method_setImplementation(m, (IMP)FIRCLSTestOriginalReportException);
  }

  FIRCLSExceptionInitialize(&_firclsContext.readonly->exception,
                            &_firclsContext.writable->exception);

  XCTAssertEqual(_firclsContext.readonly->exception.originalNSApplicationReportException, NULL);
  if (m != NULL) {
    XCTAssertEqual(method_getImplementation(m), (IMP)FIRCLSTestOriginalReportException);
  }
}

- (void)testInitializeAndReportExceptionRecordsNSExceptionDetails {
  [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"NSApplicationCrashOnExceptions"];

  if (!FIRCLSTestIsRunningWithAppKit()) {
    FIRCLSExceptionInitialize(&_firclsContext.readonly->exception,
                              &_firclsContext.writable->exception);
    XCTAssertEqual(_firclsContext.readonly->exception.originalNSApplicationReportException, NULL);
    return;
  }

  Method m = FIRCLSTestGetNSApplicationReportExceptionMethod();
  XCTAssertNotEqual(m, NULL);
  method_setImplementation(m, (IMP)FIRCLSTestOriginalReportException);

  FIRCLSExceptionInitialize(&_firclsContext.readonly->exception,
                            &_firclsContext.writable->exception);

  XCTAssertEqual(method_getImplementation(m), (IMP)FIRCLSNSApplicationReportException);
  XCTAssertEqual(_firclsContext.readonly->exception.originalNSApplicationReportException,
                 (void *)FIRCLSTestOriginalReportException);

  NSException *exception = [self raisedTestExceptionWithName:NSInvalidArgumentException
                                                      reason:@"Crashlytics on Mac test"];
  SEL reportSelector = NSSelectorFromString(@"reportException:");
  FIRCLSNSApplicationReportException(self, reportSelector, exception);

  XCTAssertEqual(gOriginalReportExceptionCallCount, 1);
  XCTAssertEqual(gOriginalReportExceptionSelf, self);
  XCTAssertEqual(gOriginalReportExceptionCmd, reportSelector);
  XCTAssertEqual(gOriginalReportExceptionArg, exception);

  NSArray<NSDictionary *> *exceptions = [self recordedExceptionSections];
  XCTAssertEqual(exceptions.count, 1U);
  NSDictionary *recorded = exceptions.firstObject;
  XCTAssertEqualObjects(recorded[@"type"], @"objective-c");
  XCTAssertEqualObjects(FIRCLSFileHexDecodeString([recorded[@"name"] UTF8String]),
                        NSInvalidArgumentException);
  XCTAssertEqualObjects(FIRCLSFileHexDecodeString([recorded[@"reason"] UTF8String]),
                        @"Crashlytics on Mac test");
  NSArray *frames = recorded[@"frames"];
  XCTAssertGreaterThan(frames.count, 0U);
}

- (void)testInitializeTwicePreservesOriginalReportExceptionImplementation {
  if (!FIRCLSTestIsRunningWithAppKit()) {
    return;
  }

  [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"NSApplicationCrashOnExceptions"];
  Method m = FIRCLSTestGetNSApplicationReportExceptionMethod();
  XCTAssertNotEqual(m, NULL);
  method_setImplementation(m, (IMP)FIRCLSTestOriginalReportException);

  FIRCLSExceptionInitialize(&_firclsContext.readonly->exception,
                            &_firclsContext.writable->exception);
  FIRCLSExceptionInitialize(&_firclsContext.readonly->exception,
                            &_firclsContext.writable->exception);

  XCTAssertEqual(method_getImplementation(m), (IMP)FIRCLSNSApplicationReportException);
  XCTAssertEqual(_firclsContext.readonly->exception.originalNSApplicationReportException,
                 (void *)FIRCLSTestOriginalReportException);

  NSException *exception = [self raisedTestExceptionWithName:NSGenericException
                                                      reason:@"Re-init safety test"];
  FIRCLSNSApplicationReportException(self, NSSelectorFromString(@"reportException:"), exception);

  XCTAssertEqual(gOriginalReportExceptionCallCount, 1);
  XCTAssertEqual([self recordedExceptionSections].count, 1U);
}

- (void)testReportExceptionSkipsDuplicateRecordingForSameNSException {
  if (!FIRCLSTestIsRunningWithAppKit()) {
    return;
  }

  [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"NSApplicationCrashOnExceptions"];
  Method m = FIRCLSTestGetNSApplicationReportExceptionMethod();
  XCTAssertNotEqual(m, NULL);
  method_setImplementation(m, (IMP)FIRCLSTestOriginalReportException);

  FIRCLSExceptionInitialize(&_firclsContext.readonly->exception,
                            &_firclsContext.writable->exception);

  NSException *firstException = [self raisedTestExceptionWithName:NSInvalidArgumentException
                                                           reason:@"First exception"];
  SEL reportSelector = NSSelectorFromString(@"reportException:");

  // Invoke twice with the same NSException instance to mirror the terminate-handler -> AppKit
  // forwarding sequence: the exception must be recorded once while the original IMP runs each time.
  FIRCLSNSApplicationReportException(self, reportSelector, firstException);
  FIRCLSNSApplicationReportException(self, reportSelector, firstException);

  XCTAssertEqual(gOriginalReportExceptionCallCount, 2);
  XCTAssertEqual([self recordedExceptionSections].count, 1U);

  // A distinct NSException instance is still recorded normally.
  NSException *secondException = [self raisedTestExceptionWithName:NSRangeException
                                                            reason:@"Second exception"];
  FIRCLSNSApplicationReportException(self, reportSelector, secondException);

  XCTAssertEqual(gOriginalReportExceptionCallCount, 3);
  XCTAssertEqual([self recordedExceptionSections].count, 2U);
}

#endif  // CLS_APPKIT_EXCEPTION_HANDLING

@end
