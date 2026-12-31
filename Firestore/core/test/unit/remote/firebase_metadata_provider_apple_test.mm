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

#include "Firestore/core/src/remote/firebase_metadata_provider_apple.h"

#if defined(__APPLE__)

#import <FirebaseCore/FIROptions.h>
#import <Foundation/Foundation.h>

#include <map>
#include <string>

#import "FirebaseCore/Extension/FIRAppInternal.h"
#import "FirebaseCore/Extension/FIRHeartbeatLogger.h"

#include "Firestore/core/src/util/string_apple.h"
#include "Firestore/core/test/unit/testutil/app_testing.h"
#include "grpcpp/client_context.h"
#include "gtest/gtest.h"

@interface FSTHeartbeatLoggerFake : NSObject <FIRHeartbeatLoggerProtocol>
@property(nonatomic, assign) FIRDailyHeartbeatCode heartbeatCode;
@property(nonatomic, assign) NSInteger heartbeatCodeCallCount;
@end

@implementation FSTHeartbeatLoggerFake

- (void)log {
}

- (FIRDailyHeartbeatCode)heartbeatCodeForToday {
  self.heartbeatCodeCallCount += 1;
  return self.heartbeatCode;
}

#ifndef FIREBASE_BUILD_CMAKE
- (void)asyncHeaderValueWithCompletionHandler:
    (void (^)(NSString* _Nullable))completionHandler {
  completionHandler(nil);
}

- (NSString* _Nullable)headerValue {
  return nil;
}
#endif  // FIREBASE_BUILD_CMAKE

@end

namespace firebase {
namespace firestore {
namespace remote {
namespace {

using testutil::AppForUnitTesting;
using util::MakeString;

TEST(FirebaseMetadataProviderAppleTest, AttachesAllHeadersWhenEnabled) {
  FIRApp* app = AppForUnitTesting();
  app.dataCollectionDefaultEnabled = YES;

  FSTHeartbeatLoggerFake* heartbeat_logger =
      [[FSTHeartbeatLoggerFake alloc] init];
  heartbeat_logger.heartbeatCode = FIRDailyHeartbeatCodeSome;

  FirebaseMetadataProviderApple provider(app, heartbeat_logger);
  std::map<std::string, std::string> metadata = provider.BuildMetadata();

  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 1);
  EXPECT_EQ(metadata.size(), 3u);
  EXPECT_EQ(metadata[FirebaseMetadataProvider::kXFirebaseClientHeader],
            MakeString([FIRApp firebaseUserAgent]));
  EXPECT_EQ(metadata[FirebaseMetadataProvider::kXFirebaseClientLogTypeHeader],
            std::to_string(FIRDailyHeartbeatCodeSome));
  EXPECT_EQ(metadata[FirebaseMetadataProvider::kXFirebaseGmpIdHeader],
            MakeString(app.options.googleAppID));
}

TEST(FirebaseMetadataProviderAppleTest, OmitsHeartbeatHeaderWhenCodeIsNone) {
  FIRApp* app = AppForUnitTesting();
  app.dataCollectionDefaultEnabled = YES;

  FSTHeartbeatLoggerFake* heartbeat_logger =
      [[FSTHeartbeatLoggerFake alloc] init];
  heartbeat_logger.heartbeatCode = FIRDailyHeartbeatCodeNone;

  FirebaseMetadataProviderApple provider(app, heartbeat_logger);
  std::map<std::string, std::string> metadata = provider.BuildMetadata();

  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 1);
  EXPECT_EQ(metadata.size(), 2u);
  EXPECT_EQ(metadata[FirebaseMetadataProvider::kXFirebaseClientHeader],
            MakeString([FIRApp firebaseUserAgent]));
  EXPECT_EQ(
      metadata.count(FirebaseMetadataProvider::kXFirebaseClientLogTypeHeader),
      0u);
  EXPECT_EQ(metadata[FirebaseMetadataProvider::kXFirebaseGmpIdHeader],
            MakeString(app.options.googleAppID));
}

TEST(FirebaseMetadataProviderAppleTest,
     OmitsAllHeadersWhenDataCollectionDisabled) {
  FIRApp* app = AppForUnitTesting();
  app.dataCollectionDefaultEnabled = NO;

  FSTHeartbeatLoggerFake* heartbeat_logger =
      [[FSTHeartbeatLoggerFake alloc] init];
  heartbeat_logger.heartbeatCode = FIRDailyHeartbeatCodeSome;

  FirebaseMetadataProviderApple provider(app, heartbeat_logger);
  std::map<std::string, std::string> metadata = provider.BuildMetadata();

  EXPECT_TRUE(metadata.empty());
  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 0);
}

TEST(FirebaseMetadataProviderAppleTest, RespectsDataCollectionToggling) {
  FIRApp* app = AppForUnitTesting();
  app.dataCollectionDefaultEnabled = NO;

  FSTHeartbeatLoggerFake* heartbeat_logger =
      [[FSTHeartbeatLoggerFake alloc] init];
  heartbeat_logger.heartbeatCode = FIRDailyHeartbeatCodeSome;

  FirebaseMetadataProviderApple provider(app, heartbeat_logger);

  // Disabled initially: no headers and heartbeat logger not queried.
  EXPECT_TRUE(provider.BuildMetadata().empty());
  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 0);

  // Re-enabled: all three headers attached and heartbeat logger queried.
  app.dataCollectionDefaultEnabled = YES;
  std::map<std::string, std::string> enabled_metadata =
      provider.BuildMetadata();
  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 1);
  EXPECT_EQ(enabled_metadata.size(), 3u);
  EXPECT_EQ(enabled_metadata[FirebaseMetadataProvider::kXFirebaseClientHeader],
            MakeString([FIRApp firebaseUserAgent]));
  EXPECT_EQ(
      enabled_metadata[FirebaseMetadataProvider::kXFirebaseClientLogTypeHeader],
      std::to_string(FIRDailyHeartbeatCodeSome));
  EXPECT_EQ(enabled_metadata[FirebaseMetadataProvider::kXFirebaseGmpIdHeader],
            MakeString(app.options.googleAppID));

  // Disabled again: no headers and heartbeat logger not queried again.
  app.dataCollectionDefaultEnabled = NO;
  EXPECT_TRUE(provider.BuildMetadata().empty());
  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 1);
}

TEST(FirebaseMetadataProviderAppleTest, OmitsAllHeadersWhenAppIsNil) {
  FSTHeartbeatLoggerFake* heartbeat_logger =
      [[FSTHeartbeatLoggerFake alloc] init];
  heartbeat_logger.heartbeatCode = FIRDailyHeartbeatCodeSome;

  FirebaseMetadataProviderApple provider(nil, heartbeat_logger);
  std::map<std::string, std::string> metadata = provider.BuildMetadata();

  EXPECT_TRUE(metadata.empty());
  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 0);
}

TEST(FirebaseMetadataProviderAppleTest, UpdateMetadataPopulatesClientContext) {
  FIRApp* app = AppForUnitTesting();
  FSTHeartbeatLoggerFake* heartbeat_logger =
      [[FSTHeartbeatLoggerFake alloc] init];
  heartbeat_logger.heartbeatCode = FIRDailyHeartbeatCodeSome;

  FirebaseMetadataProviderApple provider(app, heartbeat_logger);

  app.dataCollectionDefaultEnabled = NO;
  grpc::ClientContext disabled_context;
  provider.UpdateMetadata(disabled_context);
  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 0);

  app.dataCollectionDefaultEnabled = YES;
  grpc::ClientContext enabled_context;
  provider.UpdateMetadata(enabled_context);
  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 1);
}

}  // namespace
}  // namespace remote
}  // namespace firestore
}  // namespace firebase

#endif  // defined(__APPLE__)
