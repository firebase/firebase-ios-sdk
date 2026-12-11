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

#import "FirebaseMessaging/Sources/Token/FIRMessagingAuthKeychain.h"
#import "FirebaseMessaging/Sources/FIRMessagingLogger.h"
#import "FirebaseMessaging/Sources/Token/FIRMessagingKeychain.h"

/**
 *  The error type representing why we couldn't read data from the keychain.
 */
typedef NS_ENUM(int, FIRMessagingKeychainErrorType) {
  kFIRMessagingKeychainErrorBadArguments = -1301,
};

NSString *const kFIRMessagingKeychainWildcardIdentifier = @"*";

@interface FIRMessagingAuthKeychain () {
  NSObject *_cacheLock;
}

@property(nonatomic, copy) NSString *generic;
// cachedKeychainData is keyed by service and account, the value is an array of NSData.
// It is used to cache the tokens per service, per account, as well as checkin data per service,
// per account inside the keychain.
// Production code must access `_cachedKeychainData` directly while holding
// `@synchronized(_cacheLock)`. This property's synthesized accessors are not synchronized and are
// only used by unit tests.
@property(nonatomic, strong)
    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSArray<NSData *> *> *>
        *cachedKeychainData;

@end

@implementation FIRMessagingAuthKeychain

- (instancetype)initWithIdentifier:(NSString *)identifier {
  self = [super init];
  if (self) {
    _generic = [identifier copy];
    _cachedKeychainData = [[NSMutableDictionary alloc] init];
    _cacheLock = [[NSObject alloc] init];
  }
  return self;
}

+ (NSMutableDictionary *)keychainQueryForService:(NSString *)service
                                         account:(NSString *)account
                                         generic:(NSString *)generic {
  NSDictionary *query = @{(__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword};

  NSMutableDictionary *finalQuery = [NSMutableDictionary dictionaryWithDictionary:query];
  if ([generic length] && ![kFIRMessagingKeychainWildcardIdentifier isEqualToString:generic]) {
    finalQuery[(__bridge NSString *)kSecAttrGeneric] = generic;
  }
  if ([account length] && ![kFIRMessagingKeychainWildcardIdentifier isEqualToString:account]) {
    finalQuery[(__bridge NSString *)kSecAttrAccount] = account;
  }
  if ([service length] && ![kFIRMessagingKeychainWildcardIdentifier isEqualToString:service]) {
    finalQuery[(__bridge NSString *)kSecAttrService] = service;
  }

  // Ensures that the keychain query behaves the same across all platforms.
  // See go/firebase-macos-keychain-popups for details.
  finalQuery[(__bridge id)kSecUseDataProtectionKeychain] = (__bridge id)kCFBooleanTrue;

  return finalQuery;
}

- (NSMutableDictionary *)keychainQueryForService:(NSString *)service account:(NSString *)account {
  return [[self class] keychainQueryForService:service account:account generic:self.generic];
}

// Must be called while holding `@synchronized(_cacheLock)`.
- (void)setCacheValueLocked:(NSArray<NSData *> *)value
                 forService:(NSString *)service
                    account:(NSString *)account {
  if (!_cachedKeychainData[service]) {
    _cachedKeychainData[service] = [[NSMutableDictionary alloc] init];
  }
  _cachedKeychainData[service][account] = value;
}

- (NSArray<NSData *> *)queryKeychainForService:(NSString *)service account:(NSString *)account {
  NSMutableDictionary *keychainQuery = [self keychainQueryForService:service account:account];
  keychainQuery[(__bridge id)kSecReturnData] = (__bridge id)kCFBooleanTrue;
#if TARGET_OS_OSX || TARGET_OS_WATCH
  keychainQuery[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
  NSData *passwordInfos =
      CFBridgingRelease([[FIRMessagingKeychain sharedInstance] itemWithQuery:keychainQuery]);
#else   // TARGET_OS_OSX || TARGET_OS_WATCH
  keychainQuery[(__bridge id)kSecReturnAttributes] = (__bridge id)kCFBooleanTrue;
  keychainQuery[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitAll;
  // FIRMessagingKeychain should only take a query and return a result, will handle the query here.
  NSArray *passwordInfos =
      CFBridgingRelease([[FIRMessagingKeychain sharedInstance] itemWithQuery:keychainQuery]);
#endif  // TARGET_OS_OSX || TARGET_OS_WATCH

  if (!passwordInfos) {
    return @[];
  }
  NSMutableArray<NSData *> *results = [[NSMutableArray alloc] init];
#if TARGET_OS_OSX || TARGET_OS_WATCH
  [results addObject:passwordInfos];
#else   // TARGET_OS_OSX || TARGET_OS_WATCH
  NSUInteger numPasswords = passwordInfos.count;
  for (NSUInteger i = 0; i < numPasswords; i++) {
    NSDictionary *passwordInfo = passwordInfos[i];
    if (passwordInfo[(__bridge id)kSecValueData]) {
      [results addObject:passwordInfo[(__bridge id)kSecValueData]];
    }
  }
#endif  // TARGET_OS_OSX || TARGET_OS_WATCH
  return [results copy];
}

- (NSArray<NSData *> *)itemsMatchingService:(NSString *)service account:(NSString *)account {
  // If querying wildcard service or account, bypass the cache and always query from keychain.
  if ([service isEqualToString:kFIRMessagingKeychainWildcardIdentifier] ||
      [account isEqualToString:kFIRMessagingKeychainWildcardIdentifier]) {
    return [self queryKeychainForService:service account:account];
  }

  @synchronized(_cacheLock) {
    // As long as service, account array exist, even if empty, it means we've queried it before,
    // so return the cached value.
    NSArray<NSData *> *cachedItems = _cachedKeychainData[service][account];
    if (cachedItems) {
      return cachedItems;
    }

    NSArray<NSData *> *results = [self queryKeychainForService:service account:account];
    [self setCacheValueLocked:results forService:service account:account];
    return results;
  }
}

- (NSData *)dataForService:(NSString *)service account:(NSString *)account {
  NSArray<NSData *> *items = [self itemsMatchingService:service account:account];
  // If items is nil or empty, nil will be returned.
  return items.firstObject;
}

// Must be called while holding `@synchronized(_cacheLock)`.
- (void)removeItemsLockedMatchingService:(NSString *)service
                                 account:(NSString *)account
                                 handler:(void (^)(NSError *error))handler {
  if ([service isEqualToString:kFIRMessagingKeychainWildcardIdentifier]) {
    // Delete all keychain items.
    _cachedKeychainData = [[NSMutableDictionary alloc] init];
  } else if ([account isEqualToString:kFIRMessagingKeychainWildcardIdentifier]) {
    // Delete all entries under service.
    if (_cachedKeychainData[service]) {
      _cachedKeychainData[service] = [[NSMutableDictionary alloc] init];
    }
  } else {
    // Keep an empty entry instead of nil so we know it's empty rather than unqueried.
    [self setCacheValueLocked:@[] forService:service account:account];
  }
  // Enqueue the delete while holding `_cacheLock` so any subsequent cache miss is ordered
  // strictly after this delete on FIRMessagingKeychain's serial operation queue.
  NSMutableDictionary *keychainQuery = [self keychainQueryForService:service account:account];
  [[FIRMessagingKeychain sharedInstance] removeItemWithQuery:keychainQuery handler:handler];
}

- (void)removeItemsMatchingService:(NSString *)service
                           account:(NSString *)account
                           handler:(void (^)(NSError *error))handler {
  @synchronized(_cacheLock) {
    [self removeItemsLockedMatchingService:service account:account handler:handler];
  }
}

- (void)setData:(NSData *)data
     forService:(NSString *)service
        account:(NSString *)account
        handler:(void (^)(NSError *))handler {
  if ([service isEqualToString:kFIRMessagingKeychainWildcardIdentifier] ||
      [account isEqualToString:kFIRMessagingKeychainWildcardIdentifier]) {
    if (handler) {
      handler([NSError errorWithDomain:kFIRMessagingKeychainErrorDomain
                                  code:kFIRMessagingKeychainErrorBadArguments
                              userInfo:nil]);
    }
    return;
  }
  // Runs on the main queue when the delete finishes. On success, adds the new item.
  void (^removeHandler)(NSError *) = ^(NSError *error) {
    if (error) {
      if (handler) {
        handler(error);
      }
      return;
    }
    if (data.length > 0) {
      NSMutableDictionary *keychainQuery = [self keychainQueryForService:service account:account];
      keychainQuery[(__bridge id)kSecValueData] = data;

      keychainQuery[(__bridge id)kSecAttrAccessible] =
          (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
      [[FIRMessagingKeychain sharedInstance] addItemWithQuery:keychainQuery handler:handler];
    } else if (handler) {
      // There's nothing to add, so the delete completes the operation.
      handler(nil);
    }
  };
  @synchronized(_cacheLock) {
    [self removeItemsLockedMatchingService:service account:account handler:removeHandler];
    // Set the cache value while holding `_cacheLock` so concurrent readers do not observe the
    // transient empty array written by `removeItemsLockedMatchingService:account:handler:`.
    if (data.length > 0) {
      [self setCacheValueLocked:@[ data ] forService:service account:account];
    }
  }
}

- (void)setCacheData:(NSData *)data forService:(NSString *)service account:(NSString *)account {
  // Unlike setData:, this never writes the keychain, so there's no deleted item for an empty
  // entry to mirror. Keep the current entry instead.
  if (data.length == 0) {
    return;
  }
  @synchronized(_cacheLock) {
    [self setCacheValueLocked:@[ data ] forService:service account:account];
  }
}

@end
