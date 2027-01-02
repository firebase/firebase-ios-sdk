// Copyright 2019 Google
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

#pragma once

#include <stdint.h>
#include <sys/cdefs.h>

#include "Crashlytics/Crashlytics/Helpers/FIRCLSDefines.h"

#ifdef __OBJC__
#import <Foundation/Foundation.h>
@class FIRStackFrame;
@class FIRExceptionModel;
#endif

#define CLS_EXCEPTION_STRING_LENGTH_MAX (1024 * 16)
#define CLS_APPKIT_EXCEPTION_HANDLING (CLS_TARGET_OS_OSX || TARGET_OS_IOS)

typedef enum {
  FIRCLSExceptionTypeUnknown = 0,
  FIRCLSExceptionTypeObjectiveC = 1,
  FIRCLSExceptionTypeCpp = 2,
  // 3 was FIRCLSExceptionTypeJavascript
  // Keeping these numbers the same just to be safe
  FIRCLSExceptionTypeCustom = 4
} FIRCLSExceptionType;

typedef struct {
  const char *path;

  void (*originalTerminateHandler)(void);

#if CLS_APPKIT_EXCEPTION_HANDLING
  void *originalNSApplicationReportException;
#endif

  uint32_t maxCustomExceptions;
} FIRCLSExceptionReadOnlyContext;

typedef struct {
  uint32_t customExceptionCount;
#if CLS_APPKIT_EXCEPTION_HANDLING
  const void *lastRecordedException;
#endif
} FIRCLSExceptionWritableContext;

__BEGIN_DECLS

void FIRCLSExceptionInitialize(FIRCLSExceptionReadOnlyContext *roContext,
                               FIRCLSExceptionWritableContext *rwContext);
void FIRCLSExceptionCheckHandlers(void *delegate);

void FIRCLSExceptionRaiseTestObjCException(void) __attribute((noreturn));
void FIRCLSExceptionRaiseTestCppException(void) __attribute((noreturn));

#ifdef __OBJC__
#if CLS_APPKIT_EXCEPTION_HANDLING
void FIRCLSNSApplicationReportException(id self, SEL cmd, NSException *exception);
#endif
void FIRCLSExceptionRecordModel(FIRExceptionModel *exceptionModel, NSString *rolloutsInfoJSON);
NSString *FIRCLSExceptionRecordOnDemandModel(FIRExceptionModel *exceptionModel,
                                             int previousRecordedOnDemandExceptions,
                                             int previousDroppedOnDemandExceptions,
                                             BOOL shouldSuspendThread);
void FIRCLSExceptionRecordNSException(NSException *exception);
void FIRCLSExceptionRecord(FIRCLSExceptionType type,
                           const char *name,
                           const char *reason,
                           NSArray<FIRStackFrame *> *frames,
                           NSString *rolloutsInfoJSON);
NSString *FIRCLSExceptionRecordOnDemand(FIRCLSExceptionType type,
                                        const char *name,
                                        const char *reason,
                                        NSArray<FIRStackFrame *> *frames,
                                        BOOL fatal,
                                        int previousRecordedOnDemandExceptions,
                                        int previousDroppedOnDemandExceptions,
                                        BOOL shouldSuspendThread);
#endif

__END_DECLS
