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

// Transitional helper so remaining Objective-C sources in FirebaseCoreObjC route logs to the
// Swift logger core (`FIRLoggerCore`) via runtime lookup without linking FirebaseCoreExtension.
// Removed in Phase 4 when FirebaseOptions and FirebaseApp move to Swift.

#ifndef FIREBASECORE_FIRCOREOBJCLOG_H
#define FIREBASECORE_FIRCOREOBJCLOG_H

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@protocol _CoreLoggerBridge <NSObject>
+ (void)logWithLevel:(NSInteger)level
             service:(nullable NSString *)service
                code:(nullable NSString *)code
             message:(nullable NSString *)message;
+ (BOOL)isLoggableLevel:(NSInteger)level analyticsComponent:(BOOL)analyticsComponent;
@end

static NSString *const kFIRLoggerCore = @"[FirebaseCore]";

static inline void FIRCoreObjCLogFormat(
    NSInteger level, NSString *service, NSString *code, NSString *format, va_list args) {
  Class loggerCore = NSClassFromString(@"FIRLoggerCore");
  if (![(id<_CoreLoggerBridge>)loggerCore isLoggableLevel:level analyticsComponent:NO]) {
    return;
  }
  NSString *formatted = [[NSString alloc] initWithFormat:format arguments:args];
  [(id<_CoreLoggerBridge>)loggerCore logWithLevel:level
                                          service:service
                                             code:code
                                          message:formatted];
}

static inline void FIRLogError(NSString *service, NSString *code, NSString *format, ...)
    NS_FORMAT_FUNCTION(3, 4);
static inline void FIRLogError(NSString *service, NSString *code, NSString *format, ...) {
  va_list args;
  va_start(args, format);
  FIRCoreObjCLogFormat(3, service, code, format, args);
  va_end(args);
}

static inline void FIRLogWarning(NSString *service, NSString *code, NSString *format, ...)
    NS_FORMAT_FUNCTION(3, 4);
static inline void FIRLogWarning(NSString *service, NSString *code, NSString *format, ...) {
  va_list args;
  va_start(args, format);
  FIRCoreObjCLogFormat(4, service, code, format, args);
  va_end(args);
}

static inline void FIRLogNotice(NSString *service, NSString *code, NSString *format, ...)
    NS_FORMAT_FUNCTION(3, 4);
static inline void FIRLogNotice(NSString *service, NSString *code, NSString *format, ...) {
  va_list args;
  va_start(args, format);
  FIRCoreObjCLogFormat(5, service, code, format, args);
  va_end(args);
}

static inline void FIRLogInfo(NSString *service, NSString *code, NSString *format, ...)
    NS_FORMAT_FUNCTION(3, 4);
static inline void FIRLogInfo(NSString *service, NSString *code, NSString *format, ...) {
  va_list args;
  va_start(args, format);
  FIRCoreObjCLogFormat(6, service, code, format, args);
  va_end(args);
}

static inline void FIRLogDebug(NSString *service, NSString *code, NSString *format, ...)
    NS_FORMAT_FUNCTION(3, 4);
static inline void FIRLogDebug(NSString *service, NSString *code, NSString *format, ...) {
  va_list args;
  va_start(args, format);
  FIRCoreObjCLogFormat(7, service, code, format, args);
  va_end(args);
}

NS_ASSUME_NONNULL_END

#endif  // FIREBASECORE_FIRCOREOBJCLOG_H
