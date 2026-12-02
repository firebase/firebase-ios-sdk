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

#import <GoogleUtilities/GULAppEnvironmentUtil.h>

#import "FirebaseMessaging/Sources/FIRMessagingConstants.h"
#import "FirebaseMessaging/Sources/Public/FirebaseMessaging/FIRMessaging.h"
#import "FirebaseMessaging/Sources/Public/FirebaseMessaging/FIRMessagingExtensionHelper.h"

typedef void (^FIRMessagingContentHandler)(UNNotificationContent *content);

#if !TARGET_OS_TV
static NSString *const kFCMPayloadOptionsName = @"fcm_options";
static NSString *const kFCMPayloadOptionsImageURLName = @"image";
static NSString *const kValidImageURL =
    @"https://firebasestorage.googleapis.com/v0/b/fcm-ios-f7f9c.appspot.com/o/"
    @"chubbyBunny.jpg?alt=media&token=d6c56a57-c007-4b27-b20f-f267cc83e9e5";

@interface FIRMessagingExtensionHelper (ExposedForTest)

- (void)loadAttachmentForURL:(NSURL *)attachmentURL
           completionHandler:(void (^)(UNNotificationAttachment *))completionHandler;
+ (NSString *)bundleIdentifierByRemovingLastPartFrom:(NSString *)bundleIdentifier;
- (NSString *)fileExtensionForResponse:(NSURLResponse *)response;
@end

@interface FIRMessagingExtensionHelperTest : XCTestCase {
  id _mockExtensionHelper;
  id _mockUtilClass;
  id _mockURLResponse;
}
@end

@implementation FIRMessagingExtensionHelperTest

- (void)setUp {
  [super setUp];
  FIRMessagingExtensionHelper *extensionHelper = [FIRMessaging extensionHelper];
  _mockExtensionHelper = OCMPartialMock(extensionHelper);
  _mockUtilClass = OCMClassMock([GULAppEnvironmentUtil class]);
  _mockURLResponse = OCMClassMock([NSURLResponse class]);
}

- (void)tearDown {
  [_mockExtensionHelper stopMocking];
  [_mockUtilClass stopMocking];
  [_mockURLResponse stopMocking];
}

#ifdef COCOAPODS
// This test requires internet access.
- (void)testModifyNotificationWithValidPayloadData {
  XCTestExpectation *validPayloadExpectation =
      [self expectationWithDescription:@"Test payload is valid."];
  UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
  content.userInfo = @{kFCMPayloadOptionsName : @{kFCMPayloadOptionsImageURLName : kValidImageURL}};
  FIRMessagingContentHandler handler = ^(UNNotificationContent *content) {
    [validPayloadExpectation fulfill];
  };
  [_mockExtensionHelper populateNotificationContent:content withContentHandler:handler];
  OCMVerify([_mockExtensionHelper loadAttachmentForURL:[OCMArg any]
                                     completionHandler:[OCMArg any]]);
  // Wait longer to accommodate increased network latency when running on CI.
  [self waitForExpectationsWithTimeout:5.0 handler:nil];
}
#endif  // COCOAPODS

- (void)testModifyNotificationWithInvalidPayloadData {
  XCTestExpectation *validPayloadExpectation =
      [self expectationWithDescription:@"Test payload is valid."];
  UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
  content.userInfo =
      @{kFCMPayloadOptionsName : @{kFCMPayloadOptionsImageURLName : @"a invalid URL"}};
  FIRMessagingContentHandler handler = ^(UNNotificationContent *content) {
    [validPayloadExpectation fulfill];
  };
  [_mockExtensionHelper populateNotificationContent:content withContentHandler:handler];

  OCMReject([_mockExtensionHelper loadAttachmentForURL:[OCMArg any]
                                     completionHandler:[OCMArg any]]);
  [self waitForExpectationsWithTimeout:1.0 handler:nil];
}

- (void)testModifyNotificationWithEmptyPayloadData {
  XCTestExpectation *handlerCalledExpectation =
      [self expectationWithDescription:@"Content handler was called."];
  UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
  // Simulate empty payload data relevant to image loading.
  content.userInfo = @{kFCMPayloadOptionsName : @{}};
  FIRMessagingContentHandler handler = ^(UNNotificationContent *content) {
    [handlerCalledExpectation fulfill];
  };
  [_mockExtensionHelper populateNotificationContent:content withContentHandler:handler];
  OCMReject([_mockExtensionHelper loadAttachmentForURL:[OCMArg any]
                                     completionHandler:[OCMArg any]]);
  [self waitForExpectationsWithTimeout:1.0 handler:nil];
}

- (void)testModifyNotificationWithNonDictionaryOptions {
  XCTestExpectation *handlerCalledExpectation =
      [self expectationWithDescription:@"Content handler was called."];
  UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
  // A sender can set `fcm_options` to any JSON type; a non-dictionary must not
  // be subscripted for the image key.
  content.userInfo = @{kFCMPayloadOptionsName : @"not a dictionary"};
  FIRMessagingContentHandler handler = ^(UNNotificationContent *content) {
    [handlerCalledExpectation fulfill];
  };
  OCMReject([_mockExtensionHelper loadAttachmentForURL:[OCMArg any]
                                     completionHandler:[OCMArg any]]);
  [_mockExtensionHelper populateNotificationContent:content withContentHandler:handler];
  [self waitForExpectationsWithTimeout:1.0 handler:nil];
}

- (void)testModifyNotificationWithNonStringImageURL {
  XCTestExpectation *handlerCalledExpectation =
      [self expectationWithDescription:@"Content handler was called."];
  UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
  // The `image` entry is likewise untrusted; a non-string must not be handed to
  // URLWithString:.
  content.userInfo = @{kFCMPayloadOptionsName : @{kFCMPayloadOptionsImageURLName : @42}};
  FIRMessagingContentHandler handler = ^(UNNotificationContent *content) {
    [handlerCalledExpectation fulfill];
  };
  OCMReject([_mockExtensionHelper loadAttachmentForURL:[OCMArg any]
                                     completionHandler:[OCMArg any]]);
  [_mockExtensionHelper populateNotificationContent:content withContentHandler:handler];
  [self waitForExpectationsWithTimeout:1.0 handler:nil];
}

- (void)testModifyNotificationWithValidPayloadDataNoMimeType {
  NSString *const kValidTestURL = @"test.jpg";
  NSString *const kValidTestExtension = @".jpg";
  OCMStub([_mockURLResponse suggestedFilename]).andReturn(kValidTestURL);
  NSString *const extension = [_mockExtensionHelper fileExtensionForResponse:_mockURLResponse];
  XCTAssertTrue([extension isEqualToString:kValidTestExtension]);
}

- (void)testModifyNotificationWithInvalidPayloadDataInvalidMimeType {
  NSString *const kInvalidTestURL = @"test";
  NSString *const kInvalidTestExtension = @"";
  OCMStub([_mockURLResponse suggestedFilename]).andReturn(kInvalidTestURL);
  OCMStub([_mockURLResponse MIMEType]).andReturn(nil);
  NSString *const extension = [_mockExtensionHelper fileExtensionForResponse:_mockURLResponse];
  XCTAssertTrue([extension isEqualToString:kInvalidTestExtension]);
}

- (void)testModifyNotificationWithInvalidPayloadDataValidMimeType {
  NSString *const kValidMIMETypeTestURL = @"test";
  NSString *const kValidMIMETypeTestMIMEType = @"image/jpeg";
  NSString *const kValidMIMETypeTestExtension = @".jpeg";
  OCMStub([_mockURLResponse suggestedFilename]).andReturn(kValidMIMETypeTestURL);
  OCMStub([_mockURLResponse MIMEType]).andReturn(kValidMIMETypeTestMIMEType);
  NSString *const extension = [_mockExtensionHelper fileExtensionForResponse:_mockURLResponse];
  XCTAssertTrue([extension isEqualToString:kValidMIMETypeTestExtension]);
}

- (void)testFileExtensionRejectsPathSeparatorInMimeType {
  if (@available(macOS 10.14, iOS 10.0, *)) {
    // suggestedFilename has no extension so the MIME type branch is used.
    OCMStub([_mockURLResponse suggestedFilename]).andReturn(@"image");
    OCMStub([_mockURLResponse MIMEType]).andReturn(@"image/../../../../evil");
    NSString *const extension = [_mockExtensionHelper fileExtensionForResponse:_mockURLResponse];
    XCTAssertFalse([extension containsString:@"/"]);
    XCTAssertTrue([extension isEqualToString:@""]);
  }
}

- (void)testDeliveryMetricsLoggingWithEmptyPayload {
  OCMStub([_mockUtilClass isAppExtension]).andReturn(YES);
  NSDictionary *fakeMessageInfo = @{@"aps" : @{}};

  OCMReject([_mockExtensionHelper bundleIdentifierByRemovingLastPartFrom:[OCMArg any]]);
  [_mockExtensionHelper exportDeliveryMetricsToBigQueryWithMessageInfo:fakeMessageInfo];
  OCMVerifyAll(_mockExtensionHelper);
}

- (void)testDeliveryMetricsLoggingWithInvalidMessageID {
  OCMStub([_mockUtilClass isAppExtension]).andReturn(YES);
  NSDictionary *fakeMessageInfo = @{
    @"aps" : @{@"badge" : @9, @"mutable-content" : @1},
    @"fcm_options" : @{@"image" : @"https://google.com"},
    @"google.c.fid" : @"fakeFIDForTest",
    @"google.c.sender.id" : @123456789
  };
  OCMReject([_mockExtensionHelper bundleIdentifierByRemovingLastPartFrom:[OCMArg any]]);
  [_mockExtensionHelper exportDeliveryMetricsToBigQueryWithMessageInfo:fakeMessageInfo];
  OCMVerifyAll(_mockExtensionHelper);
}

- (void)testDeliveryMetricsLoggingWithInvalidFID {
  OCMStub([_mockUtilClass isAppExtension]).andReturn(YES);
  NSDictionary *fakeMessageInfo = @{
    @"aps" : @{@"badge" : @9, @"mutable-content" : @1},
    @"fcm_options" : @{@"image" : @"https://google.com"},
    @"google.c.sender.id" : @123456789
  };
  OCMReject([_mockExtensionHelper bundleIdentifierByRemovingLastPartFrom:[OCMArg any]]);
  [_mockExtensionHelper exportDeliveryMetricsToBigQueryWithMessageInfo:fakeMessageInfo];
  OCMVerifyAll(_mockExtensionHelper);
}

- (void)testDeliveryMetricsLoggingWithDisplayPayload {
  OCMStub([_mockUtilClass isAppExtension]).andReturn(YES);
  NSDictionary *fakeMessageInfo = @{
    @"aps" : @{@"badge" : @9, @"mutable-content" : @1},
    @"fcm_options" : @{@"image" : @"https://google.com"},
    @"gcm.message_id" : @"1627428480762269",
    @"google.c.fid" : @"fakeFIDForTest",
    @"google.c.sender.id" : @123456789
  };
  OCMExpect([_mockExtensionHelper bundleIdentifierByRemovingLastPartFrom:[OCMArg any]]);
  [_mockExtensionHelper exportDeliveryMetricsToBigQueryWithMessageInfo:fakeMessageInfo];
  OCMVerifyAll(_mockExtensionHelper);
}

- (void)testDeliveryMetricsLoggingWithDataPayload {
  OCMStub([_mockUtilClass isAppExtension]).andReturn(NO);
  NSDictionary *fakeMessageInfo = @{
    @"aps" : @{@"badge" : @9, @"content-available" : @1},
    @"fcm_options" : @{@"image" : @"https://google.com"},
    @"gcm.message_id" : @"1627428480762269",
    @"google.c.fid" : @"fakeFIDForTest",
    @"google.c.sender.id" : @123456789
  };
  OCMReject([_mockExtensionHelper bundleIdentifierByRemovingLastPartFrom:[OCMArg any]]);
  [_mockExtensionHelper exportDeliveryMetricsToBigQueryWithMessageInfo:fakeMessageInfo];
  OCMVerifyAll(_mockExtensionHelper);
}

- (void)testDeliveryMetricsLoggingWithNonNumericSenderID {
  OCMStub([_mockUtilClass isAppExtension]).andReturn(YES);
  NSArray *invalidSenderIDs = @[ @[ @"123456789" ], @{@"id" : @"123456789"}, [NSNull null] ];
  OCMReject([_mockExtensionHelper bundleIdentifierByRemovingLastPartFrom:[OCMArg any]]);
  for (id badSenderID in invalidSenderIDs) {
    NSDictionary *fakeMessageInfo = @{
      @"aps" : @{@"badge" : @9, @"mutable-content" : @1},
      @"gcm.message_id" : @"1627428480762269",
      @"google.c.fid" : @"fakeFIDForTest",
      kFIRMessagingSenderID : badSenderID,
    };
    XCTAssertNoThrow(
        [_mockExtensionHelper exportDeliveryMetricsToBigQueryWithMessageInfo:fakeMessageInfo],
        @"sender ID: %@", badSenderID);
  }
  OCMVerifyAll(_mockExtensionHelper);
}

- (void)testDeliveryMetricsLoggingWithMalformedAPSPayload {
  OCMStub([_mockUtilClass isAppExtension]).andReturn(YES);
  NSArray *invalidAPSValues = @[ @"not a dictionary", @123, @[ @1 ], [NSNull null] ];
  for (id badAPS in invalidAPSValues) {
    NSDictionary *fakeMessageInfo = @{
      @"aps" : badAPS,
      @"gcm.message_id" : @"1627428480762269",
      @"google.c.fid" : @"fakeFIDForTest",
      @"google.c.sender.id" : @123456789,
    };
    OCMExpect([_mockExtensionHelper bundleIdentifierByRemovingLastPartFrom:[OCMArg any]]);
    XCTAssertNoThrow(
        [_mockExtensionHelper exportDeliveryMetricsToBigQueryWithMessageInfo:fakeMessageInfo],
        @"aps: %@", badAPS);
    OCMVerifyAll(_mockExtensionHelper);
  }

  NSArray *invalidContentAvailableValues = @[ @[ @1 ], @{@"value" : @1}, [NSNull null] ];
  for (id badContentAvailable in invalidContentAvailableValues) {
    NSDictionary *fakeMessageInfo = @{
      @"aps" : @{kFIRMessagingMessageAPNSContentAvailableKey : badContentAvailable},
      @"gcm.message_id" : @"1627428480762269",
      @"google.c.fid" : @"fakeFIDForTest",
      @"google.c.sender.id" : @123456789,
    };
    OCMExpect([_mockExtensionHelper bundleIdentifierByRemovingLastPartFrom:[OCMArg any]]);
    XCTAssertNoThrow(
        [_mockExtensionHelper exportDeliveryMetricsToBigQueryWithMessageInfo:fakeMessageInfo],
        @"content-available: %@", badContentAvailable);
    OCMVerifyAll(_mockExtensionHelper);
  }
}

- (void)testDeliveryMetricsLoggingWithMalformedOptionalAnalyticsFields {
  OCMStub([_mockUtilClass isAppExtension]).andReturn(YES);
  NSArray *nonStringValues = @[ @42, @[ @"label" ], @{@"label" : @"v"}, [NSNull null] ];
  NSArray *stringKeys =
      @[ kFIRMessagingAnalyticsMessageLabel, kFIRMessagingAnalyticsComposerLabel ];
  for (NSString *key in stringKeys) {
    for (id badValue in nonStringValues) {
      NSDictionary *fakeMessageInfo = @{
        @"aps" : @{@"badge" : @9},
        @"gcm.message_id" : @"1627428480762269",
        @"google.c.fid" : @"fakeFIDForTest",
        @"google.c.sender.id" : @"123456789",
        key : badValue,
      };
      OCMExpect([_mockExtensionHelper bundleIdentifierByRemovingLastPartFrom:[OCMArg any]]);
      XCTAssertNoThrow(
          [_mockExtensionHelper exportDeliveryMetricsToBigQueryWithMessageInfo:fakeMessageInfo],
          @"%@: %@", key, badValue);
      OCMVerifyAll(_mockExtensionHelper);
    }
  }

  NSArray *nonNumericValues = @[ @[ @"123" ], @{@"id" : @123}, [NSNull null] ];
  NSArray *numericKeys = @[ kFIRMessagingAnalyticsComposerIdentifier, kFIRMessagingProductID ];
  for (NSString *key in numericKeys) {
    for (id badValue in nonNumericValues) {
      NSDictionary *fakeMessageInfo = @{
        @"aps" : @{@"badge" : @9},
        @"gcm.message_id" : @"1627428480762269",
        @"google.c.fid" : @"fakeFIDForTest",
        @"google.c.sender.id" : @"123456789",
        key : badValue,
      };
      OCMExpect([_mockExtensionHelper bundleIdentifierByRemovingLastPartFrom:[OCMArg any]]);
      XCTAssertNoThrow(
          [_mockExtensionHelper exportDeliveryMetricsToBigQueryWithMessageInfo:fakeMessageInfo],
          @"%@: %@", key, badValue);
      OCMVerifyAll(_mockExtensionHelper);
    }
  }
}

- (void)testDeliveryMetricsLoggingWithValidOptionalFields {
  OCMStub([_mockUtilClass isAppExtension]).andReturn(YES);
  NSDictionary *fakeMessageInfo = @{
    @"aps" : @{@"badge" : @9, @"content-available" : @"1"},
    @"gcm.message_id" : @"1627428480762269",
    @"google.c.fid" : @"fakeFIDForTest",
    @"google.c.sender.id" : @"123456789",
    kFIRMessagingAnalyticsMessageLabel : @"promo",
    kFIRMessagingAnalyticsComposerIdentifier : @"987654321",
    kFIRMessagingAnalyticsComposerLabel : @"spring-campaign",
    kFIRMessagingProductID : @12345,
  };
  OCMExpect([_mockExtensionHelper bundleIdentifierByRemovingLastPartFrom:[OCMArg any]]);
  XCTAssertNoThrow(
      [_mockExtensionHelper exportDeliveryMetricsToBigQueryWithMessageInfo:fakeMessageInfo]);
  OCMVerifyAll(_mockExtensionHelper);
}

@end

#endif  // !TARGET_OS_TV
