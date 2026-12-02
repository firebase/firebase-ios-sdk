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

#import "FirebaseDatabase/Tests/Integration/SwiftSupport/Public/FIRDatabaseTestSupport.h"

#import "FirebaseDatabase/Sources/Api/Private/FIRDatabaseQuery_Private.h"
#import "FirebaseDatabase/Sources/Core/FRepo.h"
#import "FirebaseDatabase/Sources/Core/FRepo_Private.h"

@implementation FIRDatabaseTestSupport

+ (nullable NSException *)exceptionFromBlock:(NS_NOESCAPE void (^)(void))block {
  @try {
    block();
  } @catch (NSException *exception) {
    return exception;
  }
  return nil;
}

+ (dispatch_queue_t)workQueue {
  return [FIRDatabaseQuery sharedQueue];
}

+ (long)dataUpdateCountForReference:(FIRDatabaseReference *)reference {
  return reference.repo.dataUpdateCount;
}

+ (long)rangeMergeUpdateCountForReference:(FIRDatabaseReference *)reference {
  return reference.repo.rangeMergeUpdateCount;
}

+ (NSTimeInterval)serverTimeForReference:(FIRDatabaseReference *)reference {
  return [reference.repo serverTime];
}

+ (void)setHijackHash:(BOOL)hijackHash forReference:(FIRDatabaseReference *)reference {
  FRepo *repo = reference.repo;
  dispatch_sync([FIRDatabaseQuery sharedQueue], ^{
    [repo setHijackHash:hijackHash];
  });
}

@end
