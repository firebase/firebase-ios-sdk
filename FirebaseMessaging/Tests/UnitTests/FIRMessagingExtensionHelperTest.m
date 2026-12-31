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

#import <GoogleDataTransport/GoogleDataTransport.h>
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

// Protobuf field tags and enum values from FirebaseMessaging/Sources/Protogen/nanopb/me.nanopb.h.
static const NSUInteger kClientEventExtensionField = 1;
static const NSUInteger kProjectNumberField = 1;
static const NSUInteger kMessageIDField = 2;
static const NSUInteger kInstanceIDField = 3;
static const NSUInteger kMessageTypeField = 4;
static const NSUInteger kAnalyticsLabelField = 13;
static const NSUInteger kCampaignIDField = 14;
static const NSUInteger kComposerLabelField = 15;
static const uint64_t kMessageTypeData = 1;
static const uint64_t kMessageTypeDisplay = 3;

static BOOL FIRMessagingReadVarint(const uint8_t *bytes,
                                   NSUInteger length,
                                   NSUInteger *offset,
                                   uint64_t *outValue) {
  uint64_t value = 0;
  unsigned int shift = 0;
  while (*offset < length && shift < 64) {
    uint8_t byte = bytes[(*offset)++];
    value |= (uint64_t)(byte & 0x7F) << shift;
    if ((byte & 0x80) == 0) {
      *outValue = value;
      return YES;
    }
    shift += 7;
  }
  return NO;
}

static NSDictionary<NSNumber *, id> *FIRMessagingDecodeProtoFields(NSData *data) {
  NSMutableDictionary<NSNumber *, id> *fields = [NSMutableDictionary dictionary];
  const uint8_t *bytes = data.bytes;
  NSUInteger length = data.length;
  NSUInteger offset = 0;

  while (offset < length) {
    uint64_t tag = 0;
    if (!FIRMessagingReadVarint(bytes, length, &offset, &tag)) {
      return nil;
    }
    NSUInteger fieldNumber = (NSUInteger)(tag >> 3);
    uint8_t wireType = (uint8_t)(tag & 0x07);
    if (wireType == 0) {
      uint64_t value = 0;
      if (!FIRMessagingReadVarint(bytes, length, &offset, &value)) {
        return nil;
      }
      fields[@(fieldNumber)] = @(value);
    } else if (wireType == 2) {
      uint64_t subLength = 0;
      if (!FIRMessagingReadVarint(bytes, length, &offset, &subLength) ||
          subLength > length - offset) {
        return nil;
      }
      fields[@(fieldNumber)] = [NSData dataWithBytes:bytes + offset length:(NSUInteger)subLength];
      offset += (NSUInteger)subLength;
    } else {
      return nil;
    }
  }
  return fields;
}

static NSDictionary<NSNumber *, id> *FIRMessagingDecodeClientEvent(GDTCOREvent *event) {
  NSDictionary<NSNumber *, id> *extensionFields =
      FIRMessagingDecodeProtoFields(event.serializedDataObjectBytes);
  NSData *clientEventBytes = extensionFields[@(kClientEventExtensionField)];
  if (![clientEventBytes isKindOfClass:[NSData class]]) {
    return nil;
  }
  return FIRMessagingDecodeProtoFields(clientEventBytes);
}

static NSString *FIRMessagingUTF8String(NSData *data) {
  return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}

@interface FIRMessagingExtensionHelper (ExposedForTest)

- (void)loadAttachmentForURL:(NSURL *)attachmentURL
           completionHandler:(void (^)(UNNotificationAttachment *))completionHandler;
+ (NSString *)bundleIdentifierByRemovingLastPartFrom:(NSString *)bundleIdentifier;
- (NSString *)fileExtensionForResponse:(NSURLResponse *)response;
- (void)exportDeliveryMetricsToBigQueryWithMessageInfo:(NSDictionary *)info
                                             transport:(GDTCORTransport *)transport;
@end

@interface FIRMessagingFakeDownloadTask : NSObject
@property(nonatomic, copy) void (^onResume)(void);
@end

@implementation FIRMessagingFakeDownloadTask
- (void)resume {
  if (self.onResume) {
    self.onResume();
  }
}
@end

@interface FIRMessagingFakeDownloadSession : NSObject
@property(nonatomic, strong) NSURL *expectedURL;
@property(nonatomic, strong) NSURL *tempFileURL;
@property(nonatomic, strong) NSURLResponse *response;
@end

@implementation FIRMessagingFakeDownloadSession
- (FIRMessagingFakeDownloadTask *)downloadTaskWithURL:(NSURL *)url
                                    completionHandler:(void (^)(NSURL *location,
                                                                NSURLResponse *response,
                                                                NSError *error))handler {
  FIRMessagingFakeDownloadTask *task = [[FIRMessagingFakeDownloadTask alloc] init];
  if ([url isEqual:self.expectedURL]) {
    NSURL *tempFileURL = self.tempFileURL;
    NSURLResponse *response = self.response;
    void (^handlerCopy)(NSURL *, NSURLResponse *, NSError *) = [handler copy];
    task.onResume = ^{
      handlerCopy(tempFileURL, response, nil);
    };
  }
  return task;
}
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

- (void)testModifyNotificationWithValidPayloadData {
  XCTestExpectation *validPayloadExpectation =
      [self expectationWithDescription:@"Test payload is valid."];

  // Minimal valid 1x1 PNG so `loadAttachmentForURL:completionHandler:` can exercise the full
  // download, file-move, and `UNNotificationAttachment` creation path without network access.
  static const unsigned char kPNGBytes[] = {
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
      0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00,
      0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78,
      0x9C, 0x63, 0x00, 0x01, 0x00, 0x00, 0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
      0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82};
  NSData *pngData = [NSData dataWithBytes:kPNGBytes length:sizeof(kPNGBytes)];
  NSString *tempPath =
      [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
  NSURL *tempURL = [NSURL fileURLWithPath:tempPath];
  NSError *writeError = nil;
  XCTAssertTrue([pngData writeToURL:tempURL options:NSDataWritingAtomic error:&writeError], @"%@",
                writeError);
  NSURL *movedURL = [NSURL fileURLWithPath:[tempPath stringByAppendingString:@".png"]];
  [self addTeardownBlock:^{
    [[NSFileManager defaultManager] removeItemAtURL:tempURL error:nil];
    [[NSFileManager defaultManager] removeItemAtURL:movedURL error:nil];
  }];

  NSURL *expectedURL = [NSURL URLWithString:kValidImageURL];
  NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:expectedURL
                                                            statusCode:200
                                                           HTTPVersion:@"HTTP/1.1"
                                                          headerFields:@{
                                                            @"Content-Type" : @"image/png",
                                                          }];
  FIRMessagingFakeDownloadSession *fakeSession = [[FIRMessagingFakeDownloadSession alloc] init];
  fakeSession.expectedURL = expectedURL;
  fakeSession.tempFileURL = tempURL;
  fakeSession.response = response;

  id mockSessionClass = OCMClassMock([NSURLSession class]);
  [self addTeardownBlock:^{
    [mockSessionClass stopMocking];
  }];
  OCMStub([mockSessionClass sessionWithConfiguration:[OCMArg any]]).andReturn(fakeSession);

  UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
  content.userInfo = @{kFCMPayloadOptionsName : @{kFCMPayloadOptionsImageURLName : kValidImageURL}};
  __block UNNotificationContent *deliveredContent = nil;
  FIRMessagingContentHandler handler = ^(UNNotificationContent *modifiedContent) {
    deliveredContent = modifiedContent;
    [validPayloadExpectation fulfill];
  };
  [_mockExtensionHelper populateNotificationContent:content withContentHandler:handler];
  OCMVerify([_mockExtensionHelper loadAttachmentForURL:expectedURL completionHandler:[OCMArg any]]);
  [self waitForExpectationsWithTimeout:5.0 handler:nil];
  XCTAssertEqual(deliveredContent.attachments.count, 1u);
}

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

- (GDTCOREvent *)captureDeliveryMetricsEventForMessageInfo:(NSDictionary *)info {
  GDTCORTransport *transport = [[GDTCORTransport alloc] initWithMappingID:@"1249"
                                                             transformers:nil
                                                                   target:kGDTCORTargetCCT];
  id mockTransport = OCMPartialMock(transport);
  __block GDTCOREvent *capturedEvent = nil;
  __block NSUInteger sendCount = 0;
  OCMStub([mockTransport sendDataEvent:[OCMArg any]]).andDo(^(NSInvocation *invocation) {
    __unsafe_unretained GDTCOREvent *event = nil;
    [invocation getArgument:&event atIndex:2];
    capturedEvent = event;
    sendCount++;
  });
  @try {
    [_mockExtensionHelper exportDeliveryMetricsToBigQueryWithMessageInfo:info
                                                               transport:mockTransport];
  } @finally {
    [mockTransport stopMocking];
  }
  XCTAssertLessThanOrEqual(sendCount, 1u);
  return capturedEvent;
}

- (void)testDeliveryMetricsLoggingWithInvalidSenderID {
  OCMStub([_mockUtilClass isAppExtension]).andReturn(YES);
  NSArray *invalidSenderIDs =
      @[ @[ @"123456789" ], @{@"id" : @"123456789"}, [NSNull null], @"abc", @"", @0, @(-1) ];
  for (id badSenderID in invalidSenderIDs) {
    NSDictionary *fakeMessageInfo = @{
      @"aps" : @{@"badge" : @9, @"mutable-content" : @1},
      @"gcm.message_id" : @"1627428480762269",
      @"google.c.fid" : @"fakeFIDForTest",
      kFIRMessagingSenderID : badSenderID,
    };
    GDTCOREvent *event = nil;
    XCTAssertNoThrow(event = [self captureDeliveryMetricsEventForMessageInfo:fakeMessageInfo],
                     @"sender ID: %@", badSenderID);
    XCTAssertNil(event, @"sender ID: %@", badSenderID);
  }
}

- (void)testDeliveryMetricsLoggingWithMalformedAPSPayload {
  // Stub isAppExtension to NO so the DATA_MESSAGE branch is reachable.
  OCMStub([_mockUtilClass isAppExtension]).andReturn(NO);
  NSArray *invalidAPSValues = @[ @"not a dictionary", @123, @[ @1 ], [NSNull null] ];
  for (id badAPS in invalidAPSValues) {
    NSDictionary *fakeMessageInfo = @{
      @"aps" : badAPS,
      @"gcm.message_id" : @"1627428480762269",
      @"google.c.fid" : @"fakeFIDForTest",
      @"google.c.sender.id" : @123456789,
    };
    GDTCOREvent *event = nil;
    XCTAssertNoThrow(event = [self captureDeliveryMetricsEventForMessageInfo:fakeMessageInfo],
                     @"aps: %@", badAPS);
    XCTAssertNotNil(event, @"aps: %@", badAPS);
    NSDictionary<NSNumber *, id> *fields = FIRMessagingDecodeClientEvent(event);
    XCTAssertEqualObjects(fields[@(kMessageTypeField)], @(kMessageTypeDisplay), @"aps: %@", badAPS);
  }

  NSArray *invalidContentAvailableValues = @[ @[ @1 ], @{@"value" : @1}, [NSNull null] ];
  for (id badContentAvailable in invalidContentAvailableValues) {
    NSDictionary *fakeMessageInfo = @{
      @"aps" : @{kFIRMessagingMessageAPNSContentAvailableKey : badContentAvailable},
      @"gcm.message_id" : @"1627428480762269",
      @"google.c.fid" : @"fakeFIDForTest",
      @"google.c.sender.id" : @123456789,
    };
    GDTCOREvent *event = nil;
    XCTAssertNoThrow(event = [self captureDeliveryMetricsEventForMessageInfo:fakeMessageInfo],
                     @"content-available: %@", badContentAvailable);
    XCTAssertNotNil(event, @"content-available: %@", badContentAvailable);
    NSDictionary<NSNumber *, id> *fields = FIRMessagingDecodeClientEvent(event);
    XCTAssertEqualObjects(fields[@(kMessageTypeField)], @(kMessageTypeDisplay),
                          @"content-available: %@", badContentAvailable);
  }
}

- (void)testDeliveryMetricsLoggingWithMalformedOptionalAnalyticsFields {
  OCMStub([_mockUtilClass isAppExtension]).andReturn(YES);
  NSArray *nonStringValues = @[ @42, @[ @"label" ], @{@"label" : @"v"}, [NSNull null] ];
  NSDictionary<NSString *, NSNumber *> *stringKeyFields = @{
    kFIRMessagingAnalyticsMessageLabel : @(kAnalyticsLabelField),
    kFIRMessagingAnalyticsComposerLabel : @(kComposerLabelField),
  };
  for (NSString *key in stringKeyFields) {
    NSNumber *fieldTag = stringKeyFields[key];
    for (id badValue in nonStringValues) {
      NSDictionary *fakeMessageInfo = @{
        @"aps" : @{@"badge" : @9},
        @"gcm.message_id" : @"1627428480762269",
        @"google.c.fid" : @"fakeFIDForTest",
        @"google.c.sender.id" : @"123456789",
        key : badValue,
      };
      GDTCOREvent *event = nil;
      XCTAssertNoThrow(event = [self captureDeliveryMetricsEventForMessageInfo:fakeMessageInfo],
                       @"%@: %@", key, badValue);
      XCTAssertNotNil(event, @"%@: %@", key, badValue);
      NSDictionary<NSNumber *, id> *fields = FIRMessagingDecodeClientEvent(event);
      XCTAssertEqualObjects(fields[@(kProjectNumberField)], @123456789);
      XCTAssertNil(fields[fieldTag], @"%@: %@", key, badValue);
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
      GDTCOREvent *event = nil;
      XCTAssertNoThrow(event = [self captureDeliveryMetricsEventForMessageInfo:fakeMessageInfo],
                       @"%@: %@", key, badValue);
      XCTAssertNotNil(event, @"%@: %@", key, badValue);
      NSDictionary<NSNumber *, id> *fields = FIRMessagingDecodeClientEvent(event);
      XCTAssertEqualObjects(fields[@(kProjectNumberField)], @123456789);
      if ([key isEqualToString:kFIRMessagingAnalyticsComposerIdentifier]) {
        XCTAssertNil(fields[@(kCampaignIDField)], @"%@: %@", key, badValue);
      } else {
        XCTAssertNil(event.productData, @"%@: %@", key, badValue);
      }
    }
  }
}

- (void)testDeliveryMetricsLoggingWithValidStringOptionalFieldsInHostApp {
  OCMStub([_mockUtilClass isAppExtension]).andReturn(NO);
  NSDictionary *fakeMessageInfo = @{
    @"aps" : @{@"badge" : @9, @"content-available" : @"1"},
    @"gcm.message_id" : @"1627428480762269",
    @"google.c.fid" : @"fakeFIDForTest",
    @"google.c.sender.id" : @"123456789",
    kFIRMessagingAnalyticsMessageLabel : @"promo",
    kFIRMessagingAnalyticsComposerIdentifier : @"987654321",
    kFIRMessagingAnalyticsComposerLabel : @"spring-campaign",
    kFIRMessagingProductID : @"12345",
  };
  GDTCOREvent *event = [self captureDeliveryMetricsEventForMessageInfo:fakeMessageInfo];
  XCTAssertNotNil(event);
  NSDictionary<NSNumber *, id> *fields = FIRMessagingDecodeClientEvent(event);
  XCTAssertEqualObjects(fields[@(kProjectNumberField)], @123456789);
  XCTAssertEqualObjects(FIRMessagingUTF8String(fields[@(kMessageIDField)]), @"1627428480762269");
  XCTAssertEqualObjects(FIRMessagingUTF8String(fields[@(kInstanceIDField)]), @"fakeFIDForTest");
  XCTAssertEqualObjects(fields[@(kMessageTypeField)], @(kMessageTypeData));
  XCTAssertEqualObjects(FIRMessagingUTF8String(fields[@(kAnalyticsLabelField)]), @"promo");
  XCTAssertEqualObjects(fields[@(kCampaignIDField)], @987654321);
  XCTAssertEqualObjects(FIRMessagingUTF8String(fields[@(kComposerLabelField)]), @"spring-campaign");
  XCTAssertNotNil(event.productData);
  XCTAssertEqual(event.productData.productID, 12345);
}

- (void)testDeliveryMetricsLoggingWithValidNumericOptionalFieldsInHostApp {
  OCMStub([_mockUtilClass isAppExtension]).andReturn(NO);
  NSDictionary *fakeMessageInfo = @{
    @"aps" : @{@"content-available" : @1},
    @"gcm.message_id" : @"1627428480762269",
    @"google.c.fid" : @"fakeFIDForTest",
    @"google.c.sender.id" : @123456789,
    kFIRMessagingAnalyticsComposerIdentifier : @987654321,
    kFIRMessagingProductID : @54321,
  };
  GDTCOREvent *event = [self captureDeliveryMetricsEventForMessageInfo:fakeMessageInfo];
  XCTAssertNotNil(event);
  NSDictionary<NSNumber *, id> *fields = FIRMessagingDecodeClientEvent(event);
  XCTAssertEqualObjects(fields[@(kProjectNumberField)], @123456789);
  XCTAssertEqualObjects(fields[@(kMessageTypeField)], @(kMessageTypeData));
  XCTAssertEqualObjects(fields[@(kCampaignIDField)], @987654321);
  XCTAssertNotNil(event.productData);
  XCTAssertEqual(event.productData.productID, 54321);
}

- (void)testDeliveryMetricsLoggingWithContentAvailableInAppExtensionUsesDisplayType {
  OCMStub([_mockUtilClass isAppExtension]).andReturn(YES);
  NSDictionary *fakeMessageInfo = @{
    @"aps" : @{@"content-available" : @1},
    @"gcm.message_id" : @"1627428480762269",
    @"google.c.fid" : @"fakeFIDForTest",
    @"google.c.sender.id" : @123456789,
  };
  GDTCOREvent *event = [self captureDeliveryMetricsEventForMessageInfo:fakeMessageInfo];
  XCTAssertNotNil(event);
  NSDictionary<NSNumber *, id> *fields = FIRMessagingDecodeClientEvent(event);
  XCTAssertEqualObjects(fields[@(kMessageTypeField)], @(kMessageTypeDisplay));
}

@end

#endif  // !TARGET_OS_TV
