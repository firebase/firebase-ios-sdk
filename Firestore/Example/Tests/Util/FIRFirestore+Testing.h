/*
 * Copyright 2018 Google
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

#import <Foundation/Foundation.h>

#import <FirebaseFirestore/FIRFirestore.h>

#include <memory>

#include "Firestore/core/src/credentials/credentials_fwd.h"
#include "Firestore/core/src/util/async_queue.h"

NS_ASSUME_NONNULL_BEGIN

@interface FIRFirestore (Testing)

- (const std::shared_ptr<firebase::firestore::util::AsyncQueue> &)workerQueue;

@end

/**
 * Returns an AuthCredentialsProvider backed by the FIRESTORE_ACCESS_TOKEN environment variable
 * when set, or an unauthenticated provider otherwise.
 */
std::shared_ptr<firebase::firestore::credentials::AuthCredentialsProvider>
FSTTestAuthCredentialsProvider();

NS_ASSUME_NONNULL_END
