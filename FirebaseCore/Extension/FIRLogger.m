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

#import "FirebaseCore/Extension/FIRLogger.h"

NSString *const kFIRLoggerCore = @"[FirebaseCore]";

// All the FIRLoggerService definitions should be migrated to clients. Do not add new ones!
NSString *const kFIRLoggerAnalytics = @"[FirebaseAnalytics]";
NSString *const kFIRLoggerCrash = @"[FirebaseCrash]";
NSString *const kFIRLoggerRemoteConfig = @"[FirebaseRemoteConfig]";

/// Arguments passed on launch. Not declared in a header; kept because the Objective-C
/// implementation of FirebaseCore exported them.
NSString *const kFIRDisableDebugModeApplicationArgument = @"-FIRDebugDisabled";
NSString *const kFIREnableDebugModeApplicationArgument = @"-FIRDebugEnabled";

/// Key for the debug mode bit in NSUserDefaults. Not declared in a header; kept because the
/// Objective-C implementation of FirebaseCore exported it.
NSString *const kFIRPersistedDebugModeKey = @"/google/firebase/debug_mode";

/// Internal Swift bridge defined in `FirebaseCore/Swift/Sources/FirebaseLogger.swift`.
/// Dispatched via protocol rather than `@interface FIRLoggerCore` so builds where
/// `FirebaseCore-Swift.h` emits internal `@objc` classes (e.g. `APPLICATION_EXTENSION_API_ONLY=YES`
/// on Xcode 26) never hit a duplicate `@interface` error.
@protocol _FIRLoggerCoreBridge <NSObject>
+ (void)logWithLevel:(NSInteger)level
             service:(nullable NSString *)service
                code:(nullable NSString *)code
             message:(nullable NSString *)message;
@end

void FIRLogBasic(FIRLoggerLevel level,
                 NSString *category,
                 NSString *messageCode,
                 NSString *message,
                 va_list args_ptr) {
  BOOL isAnalytics = [kFIRLoggerAnalytics isEqualToString:category];
  if (!FIRIsLoggableLevel(level, isAnalytics)) {
    return;
  }
  NSString *formattedMessage = message;
  if (args_ptr != NULL && message != nil) {
    va_list arguments;
    va_copy(arguments, args_ptr);
    formattedMessage = [[NSString alloc] initWithFormat:message arguments:arguments];
    va_end(arguments);
  }
  Class loggerCore = NSClassFromString(@"FIRLoggerCore");
  [(id<_FIRLoggerCoreBridge>)loggerCore logWithLevel:level
                                             service:category
                                                code:messageCode
                                             message:formattedMessage];
}

#define FIR_LOGGING_FUNCTION_BASIC(level)                                               \
  void FIRLogBasic##level(NSString *category, NSString *messageCode, NSString *message, \
                          va_list args_ptr) {                                           \
    FIRLogBasic(FIRLoggerLevel##level, category, messageCode, message, args_ptr);       \
  }

FIR_LOGGING_FUNCTION_BASIC(Error)
FIR_LOGGING_FUNCTION_BASIC(Warning)
FIR_LOGGING_FUNCTION_BASIC(Notice)
FIR_LOGGING_FUNCTION_BASIC(Info)
FIR_LOGGING_FUNCTION_BASIC(Debug)

#undef FIR_LOGGING_FUNCTION_BASIC

#define FIR_LOGGING_FUNCTION(level)                                                       \
  void FIRLog##level(NSString *category, NSString *messageCode, NSString *message, ...) { \
    va_list args_ptr;                                                                     \
    va_start(args_ptr, message);                                                          \
    FIRLogBasic(FIRLoggerLevel##level, category, messageCode, message, args_ptr);         \
    va_end(args_ptr);                                                                     \
  }

FIR_LOGGING_FUNCTION(Error)
FIR_LOGGING_FUNCTION(Warning)
FIR_LOGGING_FUNCTION(Notice)
FIR_LOGGING_FUNCTION(Info)
FIR_LOGGING_FUNCTION(Debug)

#undef FIR_LOGGING_FUNCTION
