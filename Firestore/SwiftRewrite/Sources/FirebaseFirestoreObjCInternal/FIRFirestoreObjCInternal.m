// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

#import "FIRFirestoreObjCInternal.h"

#import <objc/runtime.h>

void _FSTInvokeWithObjCFinally(void (^NS_NOESCAPE body)(void),
                               void (^NS_NOESCAPE finallyBlock)(void)) {
  @try {
    body();
  } @finally {
    finallyBlock();
  }
}

BOOL _FSTInvokeCatchingObjCException(void (^NS_NOESCAPE body)(void),
                                     NSException *_Nullable *_Nullable outException) {
  @try {
    body();
    return YES;
  } @catch (NSException *exception) {
    if (outException != NULL) {
      *outException = exception;
    }
    return NO;
  }
}

void _FSTInstallSettingsNilGuards(Class settingsClass) {
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    Method setHostMethod = class_getInstanceMethod(settingsClass, @selector(setHost:));
    if (setHostMethod != NULL) {
      IMP origSetHost = method_getImplementation(setHostMethod);
      IMP guardedSetHost = imp_implementationWithBlock(^(id selfObj, NSString *host) {
        if (host == nil) {
          [[NSException
              exceptionWithName:@"FIRInvalidArgumentException"
                         reason:@"Host setting may not be nil. You should generally just use the "
                                @"default value (which is firestore.googleapis.com)"
                       userInfo:nil] raise];
        }
        ((void (*)(id, SEL, NSString *))origSetHost)(selfObj, @selector(setHost:), host);
      });
      method_setImplementation(setHostMethod, guardedSetHost);
    }

    Method setQueueMethod = class_getInstanceMethod(settingsClass, @selector(setDispatchQueue:));
    if (setQueueMethod != NULL) {
      IMP origSetQueue = method_getImplementation(setQueueMethod);
      IMP guardedSetQueue = imp_implementationWithBlock(^(id selfObj, dispatch_queue_t queue) {
        if (queue == nil) {
          [[NSException
              exceptionWithName:@"FIRInvalidArgumentException"
                         reason:@"Dispatch queue setting may not be nil. Create a new dispatch "
                                @"queue with dispatch_queue_create(\"com.example.MyQueue\", NULL) "
                                @"or just use the default (which is the main queue, returned from "
                                @"dispatch_get_main_queue())"
                       userInfo:nil] raise];
        }
        ((void (*)(id, SEL, dispatch_queue_t))origSetQueue)(selfObj, @selector(setDispatchQueue:),
                                                            queue);
      });
      method_setImplementation(setQueueMethod, guardedSetQueue);
    }
  });
}

/// Registers `FSTFirestoreComponent` with `FIRApp` at image load time when `FirebaseCore` is
/// linked as a secondary fallback to `FIRApp +registerSwiftComponents`.
@interface FSTSwiftFirestoreComponentRegistrar : NSObject
@end

@implementation FSTSwiftFirestoreComponentRegistrar

+ (void)load {
  Class firAppClass = NSClassFromString(@"FIRApp");
  Class componentClass = NSClassFromString(@"FSTFirestoreComponent");
  SEL registerSel = NSSelectorFromString(@"registerInternalLibrary:withName:");
  if (firAppClass != Nil && componentClass != Nil && [firAppClass respondsToSelector:registerSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    [firAppClass performSelector:registerSel withObject:componentClass withObject:@"fire-fst"];
#pragma clang diagnostic pop
  }
}

@end

NS_ASSUME_NONNULL_BEGIN

@interface _FSTSendableArray : NSArray <_FSTSendableCollection>
- (instancetype)initWithImmutableArray:(NSArray *)array NS_DESIGNATED_INITIALIZER;
- (nullable instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;
@end

@interface _FSTSendableDictionary : NSDictionary <_FSTSendableCollection>
- (instancetype)initWithImmutableDictionary:(NSDictionary *)dictionary NS_DESIGNATED_INITIALIZER;
- (nullable instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;
@end

NS_ASSUME_NONNULL_END

@implementation _FSTSendableArray {
  NSArray *_storage;
}

- (instancetype)init {
  return [self initWithImmutableArray:@[]];
}

- (instancetype)initWithObjects:(const id _Nonnull[_Nullable])objects count:(NSUInteger)cnt {
  NSArray *array = (objects && cnt > 0) ? [[NSArray alloc] initWithObjects:objects count:cnt] : @[];
  return [self initWithImmutableArray:array];
}

- (instancetype)initWithImmutableArray:(NSArray *)array {
  self = [super init];
  if (self) {
    _storage = [[NSArray alloc] initWithArray:array copyItems:NO];
  }
  return self;
}

- (NSUInteger)count {
  return _storage.count;
}

- (id)objectAtIndex:(NSUInteger)index {
  return [_storage objectAtIndex:index];
}

- (id)copyWithZone:(nullable NSZone *)zone {
  return self;
}

@end

@implementation _FSTSendableDictionary {
  NSDictionary *_storage;
}

- (instancetype)init {
  return [self initWithImmutableDictionary:@{}];
}

- (instancetype)initWithObjects:(const id _Nonnull[_Nullable])objects
                        forKeys:(const id<NSCopying> _Nonnull[_Nullable])keys
                          count:(NSUInteger)cnt {
  NSDictionary *dictionary = (objects && keys && cnt > 0)
                                 ? [[NSDictionary alloc] initWithObjects:objects
                                                                 forKeys:keys
                                                                   count:cnt]
                                 : @{};
  return [self initWithImmutableDictionary:dictionary];
}

- (instancetype)initWithImmutableDictionary:(NSDictionary *)dictionary {
  self = [super init];
  if (self) {
    _storage = [[NSDictionary alloc] initWithDictionary:dictionary copyItems:NO];
  }
  return self;
}

- (NSUInteger)count {
  return _storage.count;
}

- (nullable id)objectForKey:(id)aKey {
  return [_storage objectForKey:aKey];
}

- (NSEnumerator *)keyEnumerator {
  return [_storage keyEnumerator];
}

- (id)copyWithZone:(nullable NSZone *)zone {
  return self;
}

@end

id<_FSTSendableCollection> _FSTMakeSendableArray(NSArray *array) {
  return [[_FSTSendableArray alloc] initWithImmutableArray:array];
}

id<_FSTSendableCollection> _FSTMakeSendableDictionary(NSDictionary *dictionary) {
  return [[_FSTSendableDictionary alloc] initWithImmutableDictionary:dictionary];
}
