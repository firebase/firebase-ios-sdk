/*
 * Copyright 2026 Google LLC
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

#import <XCTest/XCTest.h>

#import "FirebaseMessaging/Sources/FIRMessagingPersistentSyncMessage.h"

static const int64_t kExpirationTime = 1700000000;

@interface FIRMessagingPersistentSyncMessageTest : XCTestCase
@end

@implementation FIRMessagingPersistentSyncMessageTest

/**
 *  The description labels the two received flags, so each flag must be printed after its own
 *  label.
 */
- (void)testDescriptionPrintsEachReceivedFlagAfterItsOwnLabel {
  FIRMessagingPersistentSyncMessage *message =
      [[FIRMessagingPersistentSyncMessage alloc] initWithRMQID:@"fake-rmq-id"
                                                expirationTime:kExpirationTime];
  NSDate *expiry = [NSDate dateWithTimeIntervalSince1970:kExpirationTime];

  message.apnsReceived = YES;
  message.mcsReceived = NO;
  NSString *receivedViaAPNS =
      [NSString stringWithFormat:@"FIRMessagingPersistentSyncMessage: (rmqID: fake-rmq-id, "
                                 @"apns: 1, mcs: 0, expiry: %@)",
                                 expiry];
  XCTAssertEqualObjects(message.description, receivedViaAPNS);

  message.apnsReceived = NO;
  message.mcsReceived = YES;
  NSString *receivedViaMCS =
      [NSString stringWithFormat:@"FIRMessagingPersistentSyncMessage: (rmqID: fake-rmq-id, "
                                 @"apns: 0, mcs: 1, expiry: %@)",
                                 expiry];
  XCTAssertEqualObjects(message.description, receivedViaMCS);
}

@end
