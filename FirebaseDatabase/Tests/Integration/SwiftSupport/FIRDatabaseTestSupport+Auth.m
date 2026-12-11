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

#import "FirebaseDatabase/Tests/Integration/SwiftSupport/Public/FIRDatabaseTestSupport+Auth.h"

#import <FirebaseAppCheckInterop/FirebaseAppCheckInterop.h>

#import "FirebaseAuth/Interop/Public/FirebaseAuthInterop/FIRAuthInterop.h"
#import "FirebaseDatabase/Sources/Api/Private/FIRDatabase_Private.h"
#import "FirebaseDatabase/Sources/FIRDatabaseConfig_Private.h"
#import "FirebaseDatabase/Sources/Login/FIRDatabaseConnectionContextProvider.h"

NS_ASSUME_NONNULL_BEGIN

/// An Auth with no signed-in user, like `FIRAuthInteropFake` with no token.
@interface FIRDatabaseTestFakeAuth : NSObject <FIRAuthInterop>
@end

@implementation FIRDatabaseTestFakeAuth

- (void)getTokenForcingRefresh:(BOOL)forceRefresh
                  withCallback:(void (^)(NSString *_Nullable_result token,
                                         NSError *_Nullable error))callback {
  callback(nil, nil);
}

- (nullable NSString *)getUserID {
  return nil;
}

@end

/// An App Check token result, like `FIRAppCheckTokenResultFake`.
@interface FIRDatabaseTestFakeAppCheckTokenResult : NSObject <FIRAppCheckTokenResultInterop>
@property(nonatomic, readonly) NSString *token;
@property(nonatomic, readonly, nullable) NSError *error;
@end

@implementation FIRDatabaseTestFakeAppCheckTokenResult

- (instancetype)initWithToken:(NSString *)token {
  self = [super init];
  if (self) {
    _token = [token copy];
  }
  return self;
}

@end

/// An App Check that reports a valid token on the main queue, like `FIRAppCheckFake`.
@interface FIRDatabaseTestFakeAppCheck : NSObject <FIRAppCheckInterop>
@end

@implementation FIRDatabaseTestFakeAppCheck

- (void)getTokenForcingRefresh:(BOOL)forcingRefresh
                    completion:(FIRAppCheckTokenHandlerInterop)handler {
  dispatch_async(dispatch_get_main_queue(), ^{
    handler([[FIRDatabaseTestFakeAppCheckTokenResult alloc] initWithToken:@"fake_valid_token"]);
  });
}

- (void)getLimitedUseTokenWithCompletion:(FIRAppCheckTokenHandlerInterop)handler {
  dispatch_async(dispatch_get_main_queue(), ^{
    handler([[FIRDatabaseTestFakeAppCheckTokenResult alloc]
        initWithToken:@"fake_limited_use_valid_token"]);
  });
}

- (NSString *)notificationAppNameKey {
  return @"FIRDatabaseTestFakeAppCheckAppNameNotificationKey";
}

- (NSString *)notificationTokenKey {
  return @"FIRDatabaseTestFakeAppCheckTokenNotificationKey";
}

- (NSString *)tokenDidChangeNotificationName {
  return @"FIRDatabaseTestFakeAppCheckTokenDidChangeNotification";
}

@end

@implementation FIRDatabaseTestSupport (Auth)

+ (void)useFakeAuthAndAppCheckForDatabase:(FIRDatabase *)database {
  NSAssert(database.repo == nil, @"Call this before the database is first used.");
  database.config.contextProvider = [FIRDatabaseConnectionContextProvider
      contextProviderWithAuth:[[FIRDatabaseTestFakeAuth alloc] init]
                     appCheck:[[FIRDatabaseTestFakeAppCheck alloc] init]];
}

@end

NS_ASSUME_NONNULL_END
