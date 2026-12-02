/*
 * Copyright 2017 Google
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

#import "FirebaseCore/Extension/FirebaseCoreInternal.h"

#import "FirebaseDatabase/Sources/Api/Private/FIRDatabaseQuery_Private.h"
#import "FirebaseDatabase/Sources/Realtime/FConnection.h"
#import "FirebaseDatabase/Sources/Utilities/FParsedUrl.h"
#import "FirebaseDatabase/Sources/Utilities/FUtilities.h"
#import "FirebaseDatabase/Tests/Helpers/FTestBase.h"
#import "FirebaseDatabase/Tests/Helpers/FTestHelpers.h"

@interface FConnectionTest : FTestBase

@end

@interface FTestConnectionDelegate : NSObject <FConnectionDelegate>

@property(nonatomic, copy) void (^onReady)(NSString *);
@property(nonatomic, copy) void (^onDisconnect)(FDisconnectReason);

@end

@implementation FTestConnectionDelegate

- (void)onReady:(FConnection *)fconnection
         atTime:(NSNumber *)timestamp
      sessionID:(NSString *)sessionID {
  self.onReady(sessionID);
}
- (void)onDataMessage:(FConnection *)fconnection withMessage:(NSDictionary *)message {
}
- (void)onDisconnect:(FConnection *)fwebSocket withReason:(FDisconnectReason)reason {
  self.onDisconnect(reason);
}
- (void)onKill:(FConnection *)fconnection withReason:(NSString *)reason {
}

@end
@implementation FConnectionTest

- (void)testObtainSessionId {
  // Connect to the same backend as the other integration tests: the emulator, unless a
  // GoogleService-Info.plist is provided.
  FRepoInfo *info = [FUtilities parseUrl:[FTestHelpers databaseURL]].repoInfo;
  dispatch_queue_t queue = [FIRDatabaseQuery sharedQueue];
  FTestConnectionDelegate *delegate = [[FTestConnectionDelegate alloc] init];

  __block FConnection *conn = nil;
  // delegate.onDisconnect retains connect, so connect mustn't retain delegate.
  __weak FTestConnectionDelegate *weakDelegate = delegate;
  __block void (^connect)(void) = ^{
    conn = [[FConnection alloc] initWith:info
                        andDispatchQueue:queue
                             googleAppID:@"fake-app-id"
                           lastSessionID:nil
                           appCheckToken:nil];
    conn.delegate = weakDelegate;
    [conn open];
  };

  __block BOOL done = NO;
  delegate.onDisconnect = ^(FDisconnectReason reason) {
    if (reason == DISCONNECT_REASON_SERVER_RESET) {
      // A production server can redirect the first connection to the database's designated
      // host. FConnection then updates the repo info and closes, so reconnect to the new host
      // before 'onReady' is invoked.
      connect();
    }
  };
  delegate.onReady = ^(NSString *sessionID) {
    XCTAssertNotNil(sessionID);
    XCTAssertGreaterThan(sessionID.length, 0);
    done = YES;
  };

  dispatch_async(queue, connect);
  WAIT_FOR(done);

  dispatch_sync(queue, ^{
    delegate.onDisconnect = ^(FDisconnectReason reason) {
    };
    [conn close];
  });
  connect = nil;
}
@end
