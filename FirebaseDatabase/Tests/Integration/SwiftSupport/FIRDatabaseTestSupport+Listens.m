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

#import "FirebaseDatabase/Tests/Integration/SwiftSupport/Public/FIRDatabaseTestSupport+Listens.h"

#import "FirebaseDatabase/Sources/Api/Private/FIRDatabaseQuery_Private.h"
#import "FirebaseDatabase/Sources/Core/FQueryParams.h"
#import "FirebaseDatabase/Sources/Core/FQuerySpec.h"
#import "FirebaseDatabase/Sources/Core/FRepo.h"
#import "FirebaseDatabase/Sources/Core/Utilities/FPath.h"
#import "FirebaseDatabase/Sources/Public/FirebaseDatabase/FIRDatabaseReference.h"

NSString *const FIRDatabaseTestSupportListenPathKey = @"path";
NSString *const FIRDatabaseTestSupportListenParamsKey = @"params";

@implementation FIRDatabaseTestSupport (Listens)

+ (NSArray<NSDictionary<NSString *, id> *> *)listensUnderReference:
    (FIRDatabaseReference *)reference {
  FRepo *repo = reference.repo;
  FPath *nodePath = reference.path;
  NSMutableArray<NSDictionary<NSString *, id> *> *result = [NSMutableArray array];
  // The repo's listens change on the work queue, so read them there.
  dispatch_sync([FIRDatabaseQuery sharedQueue], ^{
    [[repo dumpListens] enumerateKeysAndObjectsUsingBlock:^(FQuerySpec *spec, id obj, BOOL *stop) {
      if ([nodePath contains:spec.path]) {
        FPath *relative = [FPath relativePathFrom:nodePath to:spec.path];
        [result addObject:@{
          FIRDatabaseTestSupportListenPathKey : [relative toString],
          FIRDatabaseTestSupportListenParamsKey : [spec.params wireProtocolParams],
        }];
      }
    }];
  });
  return result;
}

@end
