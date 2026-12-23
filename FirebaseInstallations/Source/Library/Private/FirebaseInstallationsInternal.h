// Copyright 2020 Google LLC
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

// An umbrella header, for any other libraries in this repo to access Firebase
// Installations Public and Private headers. Any package manager complexity
// should be handled here.

#import <FirebaseInstallations/FirebaseInstallations.h>

NS_ASSUME_NONNULL_BEGIN

@interface FIRInstallations (Internal)

/**
 * Retrieves the locally stored installation ID if one exists, without creating a new installation,
 * writing to storage, posting notifications, or triggering network requests.
 * @param completion A completion handler invoked with `(identifier, nil)` when a valid stored
 * installation exists, `(nil, nil)` when no valid stored installation exists, or `(nil, error)` on
 * an unexpected storage read error.
 */
- (void)installationIDIfExistsWithCompletion:
    (void (^)(NSString *_Nullable_result identifier, NSError *_Nullable error))completion
    NS_SWIFT_NAME(installationIDIfExists(completion:));

@end

NS_ASSUME_NONNULL_END
