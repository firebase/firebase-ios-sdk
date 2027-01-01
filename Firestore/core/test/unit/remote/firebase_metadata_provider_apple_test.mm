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

// Builds from gRPC's source (CMake) have this header, but the gRPC-C++ pod that
// the Xcode tests use doesn't.
#if __has_include("grpcpp/test/client_context_test_peer.h")
#include "grpcpp/test/client_context_test_peer.h"
#define HAS_CLIENT_CONTEXT_TEST_PEER
#endif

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

class FirebaseMetadataProviderAppleTest : public testing::Test {
 protected:
  void TearDown() override {
    // Setting `dataCollectionDefaultEnabled` saves it in `NSUserDefaults` under
    // the app's name, and `AppForUnitTesting` uses the same names in every run.
    // Deleting the app removes the saved value.
    [app_ deleteApp:^(BOOL success) {
      EXPECT_TRUE(success);
    }];
  }

  FIRApp* app_ = AppForUnitTesting();
};

TEST_F(FirebaseMetadataProviderAppleTest, AttachesAllHeadersWhenEnabled) {
  app_.dataCollectionDefaultEnabled = YES;

  FSTHeartbeatLoggerFake* heartbeat_logger =
      [[FSTHeartbeatLoggerFake alloc] init];
  heartbeat_logger.heartbeatCode = FIRDailyHeartbeatCodeSome;

  FirebaseMetadataProviderApple provider(app_, heartbeat_logger);
  std::map<std::string, std::string> metadata = provider.BuildMetadata();

  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 1);
  EXPECT_EQ(metadata.size(), 3u);
  EXPECT_EQ(metadata[FirebaseMetadataProvider::kXFirebaseClientHeader],
            MakeString([FIRApp firebaseUserAgent]));
  EXPECT_EQ(metadata[FirebaseMetadataProvider::kXFirebaseClientLogTypeHeader],
            std::to_string(FIRDailyHeartbeatCodeSome));
  EXPECT_EQ(metadata[FirebaseMetadataProvider::kXFirebaseGmpIdHeader],
            MakeString(app_.options.googleAppID));
}

TEST_F(FirebaseMetadataProviderAppleTest, OmitsHeartbeatHeaderWhenCodeIsNone) {
  app_.dataCollectionDefaultEnabled = YES;

  FSTHeartbeatLoggerFake* heartbeat_logger =
      [[FSTHeartbeatLoggerFake alloc] init];
  heartbeat_logger.heartbeatCode = FIRDailyHeartbeatCodeNone;

  FirebaseMetadataProviderApple provider(app_, heartbeat_logger);
  std::map<std::string, std::string> metadata = provider.BuildMetadata();

  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 1);
  EXPECT_EQ(metadata.size(), 2u);
  EXPECT_EQ(metadata[FirebaseMetadataProvider::kXFirebaseClientHeader],
            MakeString([FIRApp firebaseUserAgent]));
  EXPECT_EQ(
      metadata.count(FirebaseMetadataProvider::kXFirebaseClientLogTypeHeader),
      0u);
  EXPECT_EQ(metadata[FirebaseMetadataProvider::kXFirebaseGmpIdHeader],
            MakeString(app_.options.googleAppID));
}

TEST_F(FirebaseMetadataProviderAppleTest,
       OmitsAllHeadersWhenDataCollectionDisabled) {
  app_.dataCollectionDefaultEnabled = NO;

  FSTHeartbeatLoggerFake* heartbeat_logger =
      [[FSTHeartbeatLoggerFake alloc] init];
  heartbeat_logger.heartbeatCode = FIRDailyHeartbeatCodeSome;

  FirebaseMetadataProviderApple provider(app_, heartbeat_logger);
  std::map<std::string, std::string> metadata = provider.BuildMetadata();

  EXPECT_TRUE(metadata.empty());
  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 0);
}

TEST_F(FirebaseMetadataProviderAppleTest, RespectsDataCollectionToggling) {
  app_.dataCollectionDefaultEnabled = NO;

  FSTHeartbeatLoggerFake* heartbeat_logger =
      [[FSTHeartbeatLoggerFake alloc] init];
  heartbeat_logger.heartbeatCode = FIRDailyHeartbeatCodeSome;

  FirebaseMetadataProviderApple provider(app_, heartbeat_logger);

  // Disabled initially: no headers and heartbeat logger not queried.
  EXPECT_TRUE(provider.BuildMetadata().empty());
  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 0);

  // Re-enabled: all three headers attached and heartbeat logger queried.
  app_.dataCollectionDefaultEnabled = YES;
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
            MakeString(app_.options.googleAppID));

  // Disabled again: no headers and heartbeat logger not queried again.
  app_.dataCollectionDefaultEnabled = NO;
  EXPECT_TRUE(provider.BuildMetadata().empty());
  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 1);
}

TEST_F(FirebaseMetadataProviderAppleTest, UsesHeartbeatLoggerOfAppByDefault) {
  FSTHeartbeatLoggerFake* heartbeat_logger =
      [[FSTHeartbeatLoggerFake alloc] init];
  heartbeat_logger.heartbeatCode = FIRDailyHeartbeatCodeSome;
  // The property is read-only, so this sets its instance variable.
  [app_ setValue:heartbeat_logger forKey:@"heartbeatLogger"];

  FirebaseMetadataProviderApple provider(app_);

  app_.dataCollectionDefaultEnabled = NO;
  EXPECT_TRUE(provider.BuildMetadata().empty());
  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 0);

  app_.dataCollectionDefaultEnabled = YES;
  std::map<std::string, std::string> metadata = provider.BuildMetadata();
  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 1);
  EXPECT_EQ(metadata.size(), 3u);
  EXPECT_EQ(metadata[FirebaseMetadataProvider::kXFirebaseClientLogTypeHeader],
            std::to_string(FIRDailyHeartbeatCodeSome));
}

TEST_F(FirebaseMetadataProviderAppleTest,
       UpdateMetadataHonorsDataCollectionFlag) {
  FSTHeartbeatLoggerFake* heartbeat_logger =
      [[FSTHeartbeatLoggerFake alloc] init];
  heartbeat_logger.heartbeatCode = FIRDailyHeartbeatCodeSome;

  FirebaseMetadataProviderApple provider(app_, heartbeat_logger);

  app_.dataCollectionDefaultEnabled = NO;
  grpc::ClientContext disabled_context;
  provider.UpdateMetadata(disabled_context);
  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 0);

  app_.dataCollectionDefaultEnabled = YES;
  grpc::ClientContext enabled_context;
  provider.UpdateMetadata(enabled_context);
  EXPECT_EQ(heartbeat_logger.heartbeatCodeCallCount, 1);
}

#ifdef HAS_CLIENT_CONTEXT_TEST_PEER

TEST_F(FirebaseMetadataProviderAppleTest, UpdateMetadataAddsHeadersToContext) {
  using grpc::testing::ClientContextTestPeer;

  FSTHeartbeatLoggerFake* heartbeat_logger =
      [[FSTHeartbeatLoggerFake alloc] init];
  heartbeat_logger.heartbeatCode = FIRDailyHeartbeatCodeSome;

  FirebaseMetadataProviderApple provider(app_, heartbeat_logger);

  app_.dataCollectionDefaultEnabled = NO;
  grpc::ClientContext disabled_context;
  provider.UpdateMetadata(disabled_context);
  EXPECT_TRUE(ClientContextTestPeer(&disabled_context)
                  .GetSendInitialMetadata()
                  .empty());

  app_.dataCollectionDefaultEnabled = YES;
  grpc::ClientContext enabled_context;
  provider.UpdateMetadata(enabled_context);
  std::multimap<std::string, std::string> expected = {
      {FirebaseMetadataProvider::kXFirebaseClientHeader,
       MakeString([FIRApp firebaseUserAgent])},
      {FirebaseMetadataProvider::kXFirebaseClientLogTypeHeader,
       std::to_string(FIRDailyHeartbeatCodeSome)},
      {FirebaseMetadataProvider::kXFirebaseGmpIdHeader,
       MakeString(app_.options.googleAppID)},
  };
  EXPECT_EQ(ClientContextTestPeer(&enabled_context).GetSendInitialMetadata(),
            expected);
}

#endif  // HAS_CLIENT_CONTEXT_TEST_PEER

}  // namespace
}  // namespace remote
}  // namespace firestore
}  // namespace firebase

#endif  // defined(__APPLE__)
