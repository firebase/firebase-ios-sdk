#import "FIRFirestoreErrors.h"

NSErrorDomain const FIRFirestoreErrorDomain = @"FIRFirestoreErrorDomain";

const int64_t kFIRFirestoreCacheSizeUnlimited = -1;

/// Registers `FSTFirestoreComponent` with `FIRApp` at image load time when `FirebaseCore` is
/// linked, without requiring a compile-time link dependency on `FirebaseCore` in standalone builds.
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
