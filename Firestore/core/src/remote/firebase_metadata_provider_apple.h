/*
 * Copyright 2020 Google LLC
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

#ifndef FIRESTORE_CORE_SRC_REMOTE_FIREBASE_METADATA_PROVIDER_APPLE_H_
#define FIRESTORE_CORE_SRC_REMOTE_FIREBASE_METADATA_PROVIDER_APPLE_H_

#if !defined(__OBJC__)
#error "This header only supports Objective-C++."
#endif  // !defined(__OBJC__)

#import <Foundation/Foundation.h>

#include <map>
#include <string>

#include "Firestore/core/src/remote/firebase_metadata_provider.h"

NS_ASSUME_NONNULL_BEGIN

@class FIRApp;
@protocol FIRHeartbeatLoggerProtocol;

namespace firebase {
namespace firestore {
namespace remote {

class FirebaseMetadataProviderApple : public FirebaseMetadataProvider {
 public:
  explicit FirebaseMetadataProviderApple(FIRApp* app);
  FirebaseMetadataProviderApple(
      FIRApp* app, id<FIRHeartbeatLoggerProtocol> heartbeat_logger);

  void UpdateMetadata(grpc::ClientContext& context) override;

  // Returns the Firebase platform-logging headers that `UpdateMetadata`
  // attaches to `grpc::ClientContext`, or an empty map when data collection is
  // disabled. This isn't a pure getter: when data collection is enabled, it
  // consumes today's heartbeat, so the next call won't include it. Exposed for
  // unit testing.
  std::map<std::string, std::string> BuildMetadata() const;

 private:
  FIRApp* app_;
  id<FIRHeartbeatLoggerProtocol> heartbeat_logger_;
};

}  // namespace remote
}  // namespace firestore
}  // namespace firebase

NS_ASSUME_NONNULL_END

#endif  // FIRESTORE_CORE_SRC_REMOTE_FIREBASE_METADATA_PROVIDER_APPLE_H_
