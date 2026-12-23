/*
 * Copyright 2019 Google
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

#import "FirebaseMessaging/Sources/Public/FirebaseMessaging/FIRMessaging.h"

NS_ASSUME_NONNULL_BEGIN

@class FIRMessagingAuthService;
@class FIRMessagingCheckinPreferences;
@class FIRMessagingTokenInfo;

@protocol FIRHeartbeatLoggerProtocol;

typedef NS_OPTIONS(NSUInteger, FIRMessagingInvalidTokenReason) {
  FIRMessagingInvalidTokenReasonNone = 0,               // 0
  FIRMessagingInvalidTokenReasonAppVersion = (1 << 0),  // 0...00001
  FIRMessagingInvalidTokenReasonAPNSToken = (1 << 1),   // 0...00010
};

/**
 *  Manager for the InstanceID token requests i.e `newToken` and `deleteToken`. This
 *  manages the overall interaction of the `FIRMessagingTokenStore`, the token register
 *  service and the callbacks associated with `GCMInstanceID`.
 */
@interface FIRMessagingTokenManager : NSObject

@property(nonatomic, readonly, copy, nullable) NSString *deviceAuthID;
@property(nonatomic, readonly, copy, nullable) NSString *secretToken;
@property(nonatomic, readonly, copy, nullable) NSString *versionInfo;
@property(nonatomic, readonly, copy, nullable) NSString *defaultFCMToken;
@property(nonatomic, readwrite, copy, nullable) NSString *fcmSenderID;
@property(nonatomic, readwrite, copy, nullable) NSString *firebaseAppID;

/// Expose the auth service, so it can be used by others
@property(nonatomic, readonly, strong) FIRMessagingAuthService *authService;

- (instancetype)init NS_UNAVAILABLE;

/**
 *  Convenience initializer with auto-init defaulting to enabled.
 *
 *  @param heartbeatLogger The heartbeat logger that is injected into token operations.
 */
- (instancetype)initWithHeartbeatLogger:(id<FIRHeartbeatLoggerProtocol>)heartbeatLogger;

/**
 *  Designated initializer.
 *
 *  @param heartbeatLogger The heartbeat logger that is injected into token operations.
 *  @param autoInitEnabledBlock Optional block queried to determine the live auto-init enabled
 *                              state. If nil, auto-init is treated as enabled.
 */
- (instancetype)initWithHeartbeatLogger:(id<FIRHeartbeatLoggerProtocol>)heartbeatLogger
                   autoInitEnabledBlock:(nullable BOOL (^)(void))autoInitEnabledBlock
    NS_DESIGNATED_INITIALIZER;

/**
 *  Fetch new token for the given authorizedEntity and scope. This makes an
 *  asynchronous request to the InstanceID backend to create a new token for
 *  the service and returns it. This will replace any old token for the given
 *  authorizedEntity and scope that has been cached before.
 *
 *  @param authorizedEntity The authorized entity for the token, should not be nil.
 *  @param scope            The scope for the token, should not be nil.
 *  @param instanceID       The unique string identifying the app instance.
 *  @param options          The options to be added to the fetch request.
 *  @param handler          The handler to be invoked once we have the token or the
 *                          fetch request to InstanceID backend results in an error. Also
 *                          since it's a public handler it should always be called
 *                          asynchronously. This should be non-nil.
 */
- (void)fetchNewTokenWithAuthorizedEntity:(NSString *)authorizedEntity
                                    scope:(NSString *)scope
                               instanceID:(NSString *)instanceID
                                  options:(nullable NSDictionary *)options
                                  handler:(void (^)(NSString *_Nullable token,
                                                    NSError *_Nullable error))handler;

- (void)tokenWithAuthorizedEntity:(NSString *)authorizedEntity
                            scope:(NSString *)scope
                          options:(nullable NSDictionary *)options
                          handler:(void (^)(NSString *_Nullable token,
                                            NSError *_Nullable error))handler;

/**
 *  Return the cached token info, if one exists, for the given authorizedEntity and scope.
 *
 *  @param authorizedEntity The authorized entity for the token.
 *  @param scope            The scope for the token.
 *
 *  @return The cached token info, if available, matching the parameters.
 */
- (nullable FIRMessagingTokenInfo *)cachedTokenInfoWithAuthorizedEntity:(NSString *)authorizedEntity
                                                                  scope:(NSString *)scope;

/**
 *  Delete the token for the given authorizedEntity and scope. If the token has
 *  been cached, it will be deleted from the store. It will also make an
 *  asynchronous request to the InstanceID backend to invalidate the token.
 *
 *  @param authorizedEntity The authorized entity for the token, should not be nil.
 *  @param scope            The scope for the token, should not be nil.
 *  @param instanceID       The unique string identifying the app instance.
 *  @param handler          The handler to be invoked once the delete request to
 *                          InstanceID backend has returned. If the request was
 *                          successful we invoke the handler with a nil error;
 *                          otherwise we call it with an appropriate error. Also since
 *                          it's a public handler it should always be called
 *                          asynchronously. This should be non-nil.
 */
- (void)deleteTokenWithAuthorizedEntity:(NSString *)authorizedEntity
                                  scope:(NSString *)scope
                             instanceID:(NSString *)instanceID
                                handler:(void (^)(NSError *_Nullable error))handler;

/**
 *  Deletes all cached tokens from the persistent store. This method should only be triggered
 *  when InstanceID is deleted
 *
 *  @param handler    The handler to be invoked once the delete request to InstanceID backend
 *                    has returned. If the request was successful we invoke the handler with
 *                    a nil error; else we pass in an appropriate error. This should be non-nil
 *                    and be called asynchronously.
 */
- (void)deleteAllTokensWithHandler:(void (^)(NSError *_Nullable error))handler;

/**
 *  Deletes all cached tokens from the persistent store.
 *  @param handler       The callback handler which is invoked when tokens deletion is complete,
 *                       with an error if there is any.
 *
 */

- (void)deleteWithHandler:(void (^)(NSError *_Nullable error))handler;

/**
 *  Stop any ongoing token operations.
 */
- (void)stopAllTokenOperations;

/**
 *  Invalidate any cached tokens, if the app version has changed since last launch or if the token
 *  is cached for more than 7 days.
 *  @param IID The cached instanceID, check if token is prefixed by such IID.
 *
 *  @return Whether we should fetch default token from server.
 *
 *  @discussion This should safely be called prior to any tokens being retrieved from
 *  the cache or being fetched from the network.
 */
- (BOOL)checkTokenRefreshPolicyWithIID:(nullable NSString *)IID;

/**
 *  Upon being provided with different APNs or sandbox, any locally cached tokens
 *  should be deleted, and the new APNs token should be cached.
 *
 *  @discussion It is possible for this method to be called while token operations are
 *  in-progress or queued. In this case, the in-flight token operations will have stale
 *  APNs information. The default token is checked for being out-of-date by Instance ID,
 *  and re-fetched. Custom tokens are not currently checked.
 *
 *  @param deviceToken  The APNS device token, provided by the operating system.
 *  @param isSandbox    YES if the device token is for the sandbox environment, NO otherwise.
 *  @param tokenInfos   The currently cached tokens, which are checked and invalidated if needed.
 *                      Callers pass them in so that they can reuse them, since reading them is
 *                      a synchronous keychain query.
 *
 *  @return The array of FIRMessagingTokenInfo objects which were invalidated.
 */
- (NSArray<FIRMessagingTokenInfo *> *)
    updateTokensToAPNSDeviceToken:(NSData *)deviceToken
                        isSandbox:(BOOL)isSandbox
                 cachedTokenInfos:(NSArray<FIRMessagingTokenInfo *> *)tokenInfos;

/*
 * Sets APNS token
 */
- (void)setAPNSToken:(NSData *)APNSToken withUserInfo:(nullable NSDictionary *)userInfo;

- (BOOL)hasValidCheckinInfo;

/*
 * Gets the current cached default token without requesting a new one from the server.
 */
- (nullable NSString *)cachedDefaultFCMToken;

/*
 * Gets the current default token, if not exist, request a new one from server.
 */
- (nullable NSString *)tokenAndRequestIfNotExist;

/*
 * Updates the in-memory default FCM token without writing to the keychain or triggering network
 * operations.
 */
- (void)updateDefaultFCMTokenInMemory:(nullable NSString *)defaultFCMToken;

/*
 * Resets cached checkin credentials if the app was reinstalled and auto-init is enabled,
 * invoking the optional completion handler once any reset work has finished (or immediately if
 * no reset is performed).
 */
- (void)resetCredentialsIfNeededWithCompletion:(nullable void (^)(void))completion;

/*
 * Cancels any pending default token request that was previously declined because no APNs token
 * was available yet.
 */
- (void)cancelPendingDefaultTokenRequest;

/*
 * Saves the default token to the keychain.
 */
- (void)saveDefaultTokenInfoInKeychain:(NSString *)defaultFcmToken;

/*
 * Posts a token refresh notification when a default FCM token is generated.
 *
 */
- (void)postTokenRefreshNotificationWithDefaultFCMToken:(nullable NSString *)defaultFCMToken;

/*
 * Checks if two tokens have changed.
 */
- (BOOL)hasTokenChangedFromOldToken:(nullable NSString *)oldToken
                         toNewToken:(nullable NSString *)newToken;

@end

NS_ASSUME_NONNULL_END
