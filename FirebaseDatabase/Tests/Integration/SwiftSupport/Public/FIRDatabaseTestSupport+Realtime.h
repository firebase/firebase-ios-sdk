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

#import <Foundation/Foundation.h>

#import "FIRDatabaseTestSupport.h"

NS_ASSUME_NONNULL_BEGIN

/// Wraps the SDK's `FRepoInfo`: where a database lives and the host to connect to.
NS_SWIFT_NAME(TestRepoInfo)
@interface FIRDatabaseTestRepoInfo : NSObject

/// Creates repo info for `host`. Like `FRepoInfo`, it picks up an internal host cached for `host`.
- (instancetype)initWithHost:(NSString *)host
                    isSecure:(BOOL)secure
                   namespace:(NSString *)databaseNamespace
    NS_SWIFT_NAME(init(host:isSecure:namespace:));

- (instancetype)init NS_UNAVAILABLE;

/// The host that the database should connect to.
@property(nonatomic, readonly, copy) NSString *host;

/// The host to connect to: a host provided by the server, if any, else `host`. Setting it caches it
/// across instances for the same host.
@property(nonatomic, copy) NSString *internalHost;

@property(nonatomic, readonly) BOOL secure;

/// Resets `internalHost` to `host` and removes the cached internal host.
- (void)clearInternalHostCache;

@end

/// Wraps the SDK's `FParsedUrl`: the result of parsing a database URL.
NS_SWIFT_NAME(TestParsedURL)
@interface FIRDatabaseTestParsedURL : NSObject

- (instancetype)init NS_UNAVAILABLE;

/// The path in the database, such as `/foo/bar`.
@property(nonatomic, readonly, copy) NSString *path;

@property(nonatomic, readonly) FIRDatabaseTestRepoInfo *repoInfo;

@end

/// Why a `FIRDatabaseTestConnection` disconnected. Mirrors the SDK's `FDisconnectReason`.
typedef NS_ENUM(NSInteger, FIRDatabaseTestDisconnectReason) {
  /// The server sent the connection to another host, or reset it.
  FIRDatabaseTestDisconnectReasonServerReset,
  FIRDatabaseTestDisconnectReasonOther,
} NS_SWIFT_NAME(TestDisconnectReason);

/// Drives a low-level `FConnection` to a database, without a repo. Call `open` and `close` on
/// `DatabaseTestSupport.workQueue()`, where the callbacks also run.
NS_SWIFT_NAME(TestConnection)
@interface FIRDatabaseTestConnection : NSObject

/// Creates a connection to the database at `url`, such as
/// `http://localhost:9000?ns=my-namespace`. It doesn't connect until `open` is called.
- (instancetype)initWithURL:(NSString *)url NS_SWIFT_NAME(init(url:));

- (instancetype)init NS_UNAVAILABLE;

/// Called with the session ID when the connection is ready. The ID is nullable so that tests can
/// check that the server sent one.
@property(nonatomic, copy, nullable) void (^onReady)(NSString *_Nullable sessionID);

/// Called when the connection disconnects.
@property(nonatomic, copy, nullable) void (^onDisconnect)(FIRDatabaseTestDisconnectReason reason);

/// Opens a new `FConnection` to the repo info's internal host, which a server redirect updates.
- (void)open;

/// Closes the current `FConnection`.
- (void)close;

@end

@interface FIRDatabaseTestSupport (Realtime)

/// Parses a database URL the way the SDK does.
+ (FIRDatabaseTestParsedURL *)parseURL:(NSString *)url NS_SWIFT_NAME(parseURL(_:));

@end

NS_ASSUME_NONNULL_END
