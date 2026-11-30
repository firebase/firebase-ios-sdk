/*
 * Copyright 2017 Google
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

#ifndef FIREBASECORE_FIRLOGGER_H
#define FIREBASECORE_FIRLOGGER_H

#import <Foundation/Foundation.h>

#if __has_feature(modules)
@import FirebaseCore;
#elif __has_include(<FirebaseCore/FirebaseCore.h>)
#import <FirebaseCore/FirebaseCore.h>
#else
#import "FirebaseCore/Sources/Public/FirebaseCore/FirebaseCore.h"
#endif

#ifndef FIR_DEPRECATED_INTERNAL
#ifdef FIR_WARN_INTERNAL_OBJC_DEPRECATIONS
#define FIR_DEPRECATED_INTERNAL(msg) __attribute__((deprecated(msg)))
#else
#define FIR_DEPRECATED_INTERNAL(msg)
#endif
#endif

NS_ASSUME_NONNULL_BEGIN

/**
 * The Firebase services used in Firebase logger.
 */
typedef NSString *const FIRLoggerService
    NS_SWIFT_UNAVAILABLE("Use String with FirebaseLogger instead.")
        FIR_DEPRECATED_INTERNAL("Use Swift FirebaseLogger instead.");

extern NSString *const kFIRLoggerAnalytics
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.analyticsService instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.analyticsService from Swift.");
extern NSString *const kFIRLoggerCrash
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.crashService instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.crashService from Swift.");
extern NSString *const kFIRLoggerCore
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.coreService instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.coreService from Swift.");
extern NSString *const kFIRLoggerRemoteConfig
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.remoteConfigService instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.remoteConfigService from Swift.");

/**
 * The key used to store the logger's error count.
 */
extern NSString *const kFIRLoggerErrorCountKey NS_SWIFT_UNAVAILABLE("Unused legacy constant.")
    FIR_DEPRECATED_INTERNAL("Unused legacy constant.");

/**
 * The key used to store the logger's warning count.
 */
extern NSString *const kFIRLoggerWarningCountKey NS_SWIFT_UNAVAILABLE("Unused legacy constant.")
    FIR_DEPRECATED_INTERNAL("Unused legacy constant.");

#ifdef __cplusplus
extern "C" {
#endif  // __cplusplus

/**
 * Enables or disables Analytics debug mode.
 * If set to true, the logging level for Analytics will be set to FirebaseLoggerLevelDebug.
 * Enabling the debug mode has no effect if the app is running from App Store.
 * (required) analytics debug mode flag.
 */
void FIRSetAnalyticsDebugMode(BOOL analyticsDebugMode)
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.setAnalyticsDebugMode(_:) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.setAnalyticsDebugMode(_:) from Swift.");

/**
 * Gets the current FIRLoggerLevel.
 */
FIRLoggerLevel FIRGetLoggerLevel(void) NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.level instead.")
    FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.level from Swift.");

/**
 * Changes the default logging level of FirebaseLoggerLevelNotice to a user-specified level.
 * The default level cannot be set above FirebaseLoggerLevelNotice if the app is running from App
 * Store. (required) log level (one of the FirebaseLoggerLevel enum values).
 */
void FIRSetLoggerLevel(FIRLoggerLevel loggerLevel)
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.setLevel(_:) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.setLevel(_:) from Swift.");

void FIRSetLoggerLevelNotice(void)
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.setLevel(.notice) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.setLevel(.notice) from Swift.");
void FIRSetLoggerLevelWarning(void)
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.setLevel(.warning) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.setLevel(.warning) from Swift.");
void FIRSetLoggerLevelError(void)
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.setLevel(.error) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.setLevel(.error) from Swift.");
void FIRSetLoggerLevelDebug(void)
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.setLevel(.debug) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.setLevel(.debug) from Swift.");

/**
 * Checks if the specified logger level is loggable given the current settings.
 * (required) log level (one of the FirebaseLoggerLevel enum values).
 * (required) whether or not this function is called from the Analytics component.
 */
BOOL FIRIsLoggableLevel(FIRLoggerLevel loggerLevel, BOOL analyticsComponent)
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.isLoggable(_:analyticsComponent:) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.isLoggable(_:analyticsComponent:) from Swift.");

BOOL FIRIsLoggableLevelNotice(void)
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.isLoggable(.notice) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.isLoggable(.notice) from Swift.");
BOOL FIRIsLoggableLevelWarning(void)
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.isLoggable(.warning) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.isLoggable(.warning) from Swift.");
BOOL FIRIsLoggableLevelError(void)
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.isLoggable(.error) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.isLoggable(.error) from Swift.");
BOOL FIRIsLoggableLevelDebug(void)
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.isLoggable(.debug) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.isLoggable(.debug) from Swift.");

/**
 * Logs a message to the Xcode console and the device log. If running from AppStore, will
 * not log any messages with a level higher than FirebaseLoggerLevelNotice to avoid log spamming.
 * (required) log level (one of the FirebaseLoggerLevel enum values).
 * (required) service name of type FirebaseLoggerService.
 * (required) message code starting with "I-" which means iOS, followed by a capitalized
 *            three-character service identifier and a six digit integer message ID that is unique
 *            within the service.
 *            An example of the message code is @"I-COR000001".
 * (required) message string which can be a format string.
 * (optional) variable arguments list obtained from calling va_start, used when message is a format
 *            string.
 */
extern void FIRLogBasic(FIRLoggerLevel level,
                        NSString *category,
                        NSString *messageCode,
                        NSString *message,
// On 64-bit simulators, va_list is not a pointer, so cannot be marked nullable
// See: http://stackoverflow.com/q/29095469
#if __LP64__ && TARGET_OS_SIMULATOR || TARGET_OS_OSX
                        va_list args_ptr
#else
                        va_list _Nullable args_ptr
#endif
                        ) NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.log(...) instead.")
    FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.log(...) from Swift.");

/**
 * The following functions accept the following parameters in order:
 * (required) service name of type FirebaseLoggerService.
 * (required) message code starting from "I-" which means iOS, followed by a capitalized
 *            three-character service identifier and a six digit integer message ID that is unique
 *            within the service.
 *            An example of the message code is @"I-COR000001".
 *            See go/firebase-log-proposal for details.
 * (required) message string which can be a format string.
 * (optional) the list of arguments to substitute into the format string.
 * Example usage:
 * FirebaseLogError(kFirebaseLoggerCore, @"I-COR000001", @"Configuration of %@ failed.", app.name);
 */
extern void FIRLogError(NSString *category, NSString *messageCode, NSString *message, ...)
    NS_FORMAT_FUNCTION(3, 4) NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.log(...) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.log(...) from Swift.");
extern void FIRLogWarning(NSString *category, NSString *messageCode, NSString *message, ...)
    NS_FORMAT_FUNCTION(3, 4) NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.log(...) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.log(...) from Swift.");
extern void FIRLogNotice(NSString *category, NSString *messageCode, NSString *message, ...)
    NS_FORMAT_FUNCTION(3, 4) NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.log(...) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.log(...) from Swift.");
extern void FIRLogInfo(NSString *category, NSString *messageCode, NSString *message, ...)
    NS_FORMAT_FUNCTION(3, 4) NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.log(...) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.log(...) from Swift.");
extern void FIRLogDebug(NSString *category, NSString *messageCode, NSString *message, ...)
    NS_FORMAT_FUNCTION(3, 4) NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.log(...) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.log(...) from Swift.");

/**
 * This function is similar to the one above, except it takes a `va_list` instead of the listed
 * variables.
 *
 * The following functions accept the following parameters in order: (required) service
 * name of type FirebaseLoggerService.
 *
 * (required) message code starting from "I-" which means iOS,
 *    followed by a capitalized three-character service identifier and a six digit integer message
 *    ID that is unique within the service. An example of the message code is @"I-COR000001".
 *    See go/firebase-log-proposal for details.
 * (required) message string which can be a format string.
 * (optional) A va_list
 */
extern void FIRLogBasicError(NSString *category,
                             NSString *messageCode,
                             NSString *message,
                             va_list args_ptr)
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.log(...) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.log(...) from Swift.");
extern void FIRLogBasicWarning(NSString *category,
                               NSString *messageCode,
                               NSString *message,
                               va_list args_ptr)
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.log(...) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.log(...) from Swift.");
extern void FIRLogBasicNotice(NSString *category,
                              NSString *messageCode,
                              NSString *message,
                              va_list args_ptr)
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.log(...) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.log(...) from Swift.");
extern void FIRLogBasicInfo(NSString *category,
                            NSString *messageCode,
                            NSString *message,
                            va_list args_ptr)
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.log(...) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.log(...) from Swift.");
extern void FIRLogBasicDebug(NSString *category,
                             NSString *messageCode,
                             NSString *message,
                             va_list args_ptr)
    NS_SWIFT_UNAVAILABLE("Use FirebaseLogger.log(...) instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseLogger.log(...) from Swift.");

#ifdef __cplusplus
}  // extern "C"
#endif  // __cplusplus

NS_ASSUME_NONNULL_END

#endif  // FIREBASECORE_FIRLOGGER_H
