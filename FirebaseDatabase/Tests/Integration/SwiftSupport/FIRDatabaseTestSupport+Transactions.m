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

#import "FirebaseDatabase/Tests/Integration/SwiftSupport/Public/FIRDatabaseTestSupport+Transactions.h"

#import "FirebaseDatabase/Sources/Api/Private/FIRDatabaseQuery_Private.h"
#import "FirebaseDatabase/Sources/Api/Private/FIRDatabase_Private.h"
#import "FirebaseDatabase/Sources/Core/FRepo.h"
#import "FirebaseDatabase/Sources/Core/FRepo_Private.h"
#import "FirebaseDatabase/Sources/FIRDatabaseConfig_Private.h"
#import "FirebaseDatabase/Sources/Login/FIRDatabaseConnectionContextProvider.h"

/// Returns an auth token that the server rejects until the connection asks for a new token because
/// the server rejected it, then no token. Based on `FIROneBadTokenProvider` in
/// `FTransactionTest.m`, which returns the bad token only for the first fetch. When a test
/// creates a database and immediately takes it offline, that first fetch belongs to a connection
/// attempt that the interruption supersedes, so the bad token is never sent.
@interface FIRDatabaseOneBadTokenProvider : NSObject <FIRDatabaseConnectionContextProvider>
/// Whether the connection asked for a new token after the server rejected the bad one. Access it on
/// the work queue.
@property(nonatomic) BOOL badTokenRejected;
@end

@implementation FIRDatabaseOneBadTokenProvider

- (void)fetchContextForcingRefresh:(BOOL)forceRefresh
                      withCallback:(void (^)(FIRDatabaseConnectionContext *_Nullable context,
                                             NSError *_Nullable error))callback {
  // The connection forces a refresh only after the server rejects or revokes its token.
  if (forceRefresh) {
    self.badTokenRejected = YES;
  }
  NSString *token = self.badTokenRejected ? nil : @"bad-token";
  // Simulate a delay.
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_MSEC)),
                 [FIRDatabaseQuery sharedQueue], ^{
                   callback(token ? [[FIRDatabaseConnectionContext alloc] initWithAuthToken:token
                                                                              appCheckToken:nil]
                                  : nil,
                            nil);
                 });
}

- (void)listenForAuthTokenChanges:(fbt_void_nsstring)listener {
}

- (void)listenForAppCheckTokenChanges:(fbt_void_nsstring)listener {
}

@end

@implementation FIRDatabaseTestSupport (Transactions)

+ (void)setHijackHashOnWorkQueue:(BOOL)hijackHash forReference:(FIRDatabaseReference *)reference {
  dispatch_assert_queue([FIRDatabaseQuery sharedQueue]);
  [reference.repo setHijackHash:hijackHash];
}

+ (void)useOneBadAuthTokenForDatabase:(FIRDatabase *)database {
  database.config.contextProvider = [[FIRDatabaseOneBadTokenProvider alloc] init];
}

+ (BOOL)badAuthTokenWasRejectedForDatabase:(FIRDatabase *)database {
  id provider = database.config.contextProvider;
  if (![provider isKindOfClass:[FIRDatabaseOneBadTokenProvider class]]) {
    return NO;
  }
  __block BOOL rejected = NO;
  dispatch_sync([FIRDatabaseQuery sharedQueue], ^{
    rejected = ((FIRDatabaseOneBadTokenProvider *)provider).badTokenRejected;
  });
  return rejected;
}

@end
