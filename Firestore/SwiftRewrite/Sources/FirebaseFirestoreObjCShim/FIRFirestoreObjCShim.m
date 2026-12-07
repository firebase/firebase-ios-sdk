#import "FIRFirestoreErrors.h"

#import <objc/runtime.h>

NSErrorDomain const FIRFirestoreErrorDomain = @"FIRFirestoreErrorDomain";

const int64_t kFIRFirestoreCacheSizeUnlimited = -1;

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
  Method setHostMethod = class_getInstanceMethod(settingsClass, @selector(setHost:));
  if (setHostMethod != NULL) {
    IMP origSetHost = method_getImplementation(setHostMethod);
    IMP guardedSetHost = imp_implementationWithBlock(^(id selfObj, NSString *host) {
      if (host == nil) {
        [[NSException exceptionWithName:@"FIRInvalidArgumentException"
                                 reason:@"Host setting may not be nil. You should generally just "
                                        @"use the default value (which is firestore.googleapis.com)"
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
        [[NSException exceptionWithName:@"FIRInvalidArgumentException"
                                 reason:@"Dispatch queue setting may not be nil. Create a new "
                                        @"dispatch queue with "
                                        @"dispatch_queue_create(\"com.example.MyQueue\", NULL) or "
                                        @"just use the default (which is the main queue, returned "
                                        @"from dispatch_get_main_queue())"
                               userInfo:nil] raise];
      }
      ((void (*)(id, SEL, dispatch_queue_t))origSetQueue)(
          selfObj, @selector(setDispatchQueue:), queue);
    });
    method_setImplementation(setQueueMethod, guardedSetQueue);
  }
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
