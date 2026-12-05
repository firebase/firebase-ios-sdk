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

#import "FirebaseDatabase/Tests/Integration/SwiftSupport/Public/FIRDatabaseTestSupport+Realtime.h"

#import "FirebaseDatabase/Sources/Api/Private/FIRDatabaseQuery_Private.h"
#import "FirebaseDatabase/Sources/Core/FRepoInfo.h"
#import "FirebaseDatabase/Sources/Realtime/FConnection.h"
#import "FirebaseDatabase/Sources/Utilities/FParsedUrl.h"
#import "FirebaseDatabase/Sources/Utilities/FUtilities.h"

NS_ASSUME_NONNULL_BEGIN

@interface FIRDatabaseTestRepoInfo ()
@property(nonatomic, readonly) FRepoInfo *repoInfo;
@end

@implementation FIRDatabaseTestRepoInfo

- (instancetype)initWithRepoInfo:(FRepoInfo *)repoInfo {
  self = [super init];
  if (self) {
    _repoInfo = repoInfo;
  }
  return self;
}

- (instancetype)initWithHost:(NSString *)host
                    isSecure:(BOOL)secure
                   namespace:(NSString *)databaseNamespace {
  return [self initWithRepoInfo:[[FRepoInfo alloc] initWithHost:host
                                                       isSecure:secure
                                                  withNamespace:databaseNamespace]];
}

- (NSString *)host {
  return self.repoInfo.host;
}

- (NSString *)internalHost {
  return self.repoInfo.internalHost;
}

- (void)setInternalHost:(NSString *)internalHost {
  self.repoInfo.internalHost = internalHost;
}

- (BOOL)secure {
  return self.repoInfo.secure;
}

- (void)clearInternalHostCache {
  [self.repoInfo clearInternalHostCache];
}

@end

@implementation FIRDatabaseTestParsedURL

- (instancetype)initWithParsedUrl:(FParsedUrl *)parsedUrl {
  self = [super init];
  if (self) {
    _path = [parsedUrl.path description];
    _repoInfo = [[FIRDatabaseTestRepoInfo alloc] initWithRepoInfo:parsedUrl.repoInfo];
  }
  return self;
}

@end

@interface FIRDatabaseTestConnection () <FConnectionDelegate>
@end

@implementation FIRDatabaseTestConnection {
  FRepoInfo *_repoInfo;
  FConnection *_connection;
}

- (instancetype)initWithURL:(NSString *)url {
  self = [super init];
  if (self) {
    _repoInfo = [FUtilities parseUrl:url].repoInfo;
  }
  return self;
}

- (void)open {
  // FConnection's delegate is weak, so the connection doesn't retain this object.
  _connection = [[FConnection alloc] initWith:_repoInfo
                             andDispatchQueue:[FIRDatabaseQuery sharedQueue]
                                  googleAppID:@"fake-app-id"
                                lastSessionID:nil
                                appCheckToken:nil];
  _connection.delegate = self;
  [_connection open];
}

- (void)close {
  [_connection close];
}

#pragma mark - FConnectionDelegate

- (void)onReady:(FConnection *)fconnection
         atTime:(NSNumber *)timestamp
      sessionID:(NSString *)sessionID {
  if (self.onReady) {
    self.onReady(sessionID);
  }
}

- (void)onDataMessage:(FConnection *)fconnection withMessage:(NSDictionary *)message {
}

- (void)onDisconnect:(FConnection *)fconnection withReason:(FDisconnectReason)reason {
  if (self.onDisconnect) {
    self.onDisconnect(reason == DISCONNECT_REASON_SERVER_RESET
                          ? FIRDatabaseTestDisconnectReasonServerReset
                          : FIRDatabaseTestDisconnectReasonOther);
  }
}

- (void)onKill:(FConnection *)fconnection withReason:(NSString *)reason {
}

@end

@implementation FIRDatabaseTestSupport (Realtime)

+ (FIRDatabaseTestParsedURL *)parseURL:(NSString *)url {
  return [[FIRDatabaseTestParsedURL alloc] initWithParsedUrl:[FUtilities parseUrl:url]];
}

@end

NS_ASSUME_NONNULL_END
