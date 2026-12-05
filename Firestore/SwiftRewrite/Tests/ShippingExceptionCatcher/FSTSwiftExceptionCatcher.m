#import "FSTSwiftExceptionCatcher.h"

BOOL fst_catch_objc_exception(void (^block)(void), NSError *_Nullable *_Nullable error) {
  @try {
    block();
    return YES;
  } @catch (NSException *exception) {
    if (error != NULL) {
      NSMutableDictionary *info = [NSMutableDictionary dictionary];
      [info setValue:exception.name forKey:@"ExceptionName"];
      [info setValue:exception.reason forKey:@"ExceptionReason"];
      [info setValue:exception.callStackReturnAddresses forKey:@"ExceptionCallStackReturnAddresses"];
      [info setValue:exception.callStackSymbols forKey:@"ExceptionCallStackSymbols"];
      [info setValue:exception.userInfo forKey:@"ExceptionUserInfo"];
      *error = [[NSError alloc] initWithDomain:exception.name code:-114 userInfo:info];
    }
    return NO;
  }
}
