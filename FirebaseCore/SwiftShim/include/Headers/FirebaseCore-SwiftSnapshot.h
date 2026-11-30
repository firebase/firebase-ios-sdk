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

// SNAPSHOT of the generated FirebaseCore-Swift.h. DO NOT EDIT: run scripts/core_api/update_snapshot.sh.
// SNAPSHOT: used by ObjC++ under Swift Build and transitive ObjC dependents of FirebaseCoreSwiftShim.
// SNAPSHOT: Apple Swift version 6.2 (swiftlang-6.2.3.3.20 clang-1700.6.3.2)
#ifndef FIREBASECORE_SWIFT_H
#define FIREBASECORE_SWIFT_H
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wgcc-compat"

#if !defined(__has_include)
# define __has_include(x) 0
#endif
#if !defined(__has_attribute)
# define __has_attribute(x) 0
#endif
#if !defined(__has_feature)
# define __has_feature(x) 0
#endif
#if !defined(__has_warning)
# define __has_warning(x) 0
#endif

#if __has_include(<swift/objc-prologue.h>)
# include <swift/objc-prologue.h>
#endif

#pragma clang diagnostic ignored "-Wauto-import"
#if defined(__OBJC__)
#include <Foundation/Foundation.h>
#endif
#if defined(__cplusplus)
#include <cstdint>
#include <cstddef>
#include <cstdbool>
#include <cstring>
#include <stdlib.h>
#include <new>
#include <type_traits>
#else
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include <string.h>
#endif
#if defined(__cplusplus)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnon-modular-include-in-framework-module"
#if defined(__arm64e__) && __has_include(<ptrauth.h>)
# include <ptrauth.h>
#else
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wreserved-macro-identifier"
# ifndef __ptrauth_swift_value_witness_function_pointer
#  define __ptrauth_swift_value_witness_function_pointer(x)
# endif
# ifndef __ptrauth_swift_class_method_pointer
#  define __ptrauth_swift_class_method_pointer(x)
# endif
#pragma clang diagnostic pop
#endif
#pragma clang diagnostic pop
#endif

#if !defined(SWIFT_TYPEDEFS)
# define SWIFT_TYPEDEFS 1
# if __has_include(<uchar.h>)
#  include <uchar.h>
# elif !defined(__cplusplus)
typedef unsigned char char8_t;
typedef uint_least16_t char16_t;
typedef uint_least32_t char32_t;
# endif
typedef float swift_float2  __attribute__((__ext_vector_type__(2)));
typedef float swift_float3  __attribute__((__ext_vector_type__(3)));
typedef float swift_float4  __attribute__((__ext_vector_type__(4)));
typedef double swift_double2  __attribute__((__ext_vector_type__(2)));
typedef double swift_double3  __attribute__((__ext_vector_type__(3)));
typedef double swift_double4  __attribute__((__ext_vector_type__(4)));
typedef int swift_int2  __attribute__((__ext_vector_type__(2)));
typedef int swift_int3  __attribute__((__ext_vector_type__(3)));
typedef int swift_int4  __attribute__((__ext_vector_type__(4)));
typedef unsigned int swift_uint2  __attribute__((__ext_vector_type__(2)));
typedef unsigned int swift_uint3  __attribute__((__ext_vector_type__(3)));
typedef unsigned int swift_uint4  __attribute__((__ext_vector_type__(4)));
#endif

#if !defined(SWIFT_PASTE)
# define SWIFT_PASTE_HELPER(x, y) x##y
# define SWIFT_PASTE(x, y) SWIFT_PASTE_HELPER(x, y)
#endif
#if !defined(SWIFT_METATYPE)
# define SWIFT_METATYPE(X) Class
#endif
#if !defined(SWIFT_CLASS_PROPERTY)
# if __has_feature(objc_class_property)
#  define SWIFT_CLASS_PROPERTY(...) __VA_ARGS__
# else
#  define SWIFT_CLASS_PROPERTY(...)
# endif
#endif
#if !defined(SWIFT_RUNTIME_NAME)
# if __has_attribute(objc_runtime_name)
#  define SWIFT_RUNTIME_NAME(X) __attribute__((objc_runtime_name(X)))
# else
#  define SWIFT_RUNTIME_NAME(X)
# endif
#endif
#if !defined(SWIFT_COMPILE_NAME)
# if __has_attribute(swift_name)
#  define SWIFT_COMPILE_NAME(X) __attribute__((swift_name(X)))
# else
#  define SWIFT_COMPILE_NAME(X)
# endif
#endif
#if !defined(SWIFT_METHOD_FAMILY)
# if __has_attribute(objc_method_family)
#  define SWIFT_METHOD_FAMILY(X) __attribute__((objc_method_family(X)))
# else
#  define SWIFT_METHOD_FAMILY(X)
# endif
#endif
#if !defined(SWIFT_NOESCAPE)
# if __has_attribute(noescape)
#  define SWIFT_NOESCAPE __attribute__((noescape))
# else
#  define SWIFT_NOESCAPE
# endif
#endif
#if !defined(SWIFT_RELEASES_ARGUMENT)
# if __has_attribute(ns_consumed)
#  define SWIFT_RELEASES_ARGUMENT __attribute__((ns_consumed))
# else
#  define SWIFT_RELEASES_ARGUMENT
# endif
#endif
#if !defined(SWIFT_WARN_UNUSED_RESULT)
# if __has_attribute(warn_unused_result)
#  define SWIFT_WARN_UNUSED_RESULT __attribute__((warn_unused_result))
# else
#  define SWIFT_WARN_UNUSED_RESULT
# endif
#endif
#if !defined(SWIFT_NORETURN)
# if __has_attribute(noreturn)
#  define SWIFT_NORETURN __attribute__((noreturn))
# else
#  define SWIFT_NORETURN
# endif
#endif
#if !defined(SWIFT_CLASS_EXTRA)
# define SWIFT_CLASS_EXTRA
#endif
#if !defined(SWIFT_PROTOCOL_EXTRA)
# define SWIFT_PROTOCOL_EXTRA
#endif
#if !defined(SWIFT_ENUM_EXTRA)
# define SWIFT_ENUM_EXTRA
#endif
#if !defined(SWIFT_CLASS)
# if __has_attribute(objc_subclassing_restricted)
#  define SWIFT_CLASS(SWIFT_NAME) SWIFT_RUNTIME_NAME(SWIFT_NAME) __attribute__((objc_subclassing_restricted)) SWIFT_CLASS_EXTRA
#  define SWIFT_CLASS_NAMED(SWIFT_NAME) __attribute__((objc_subclassing_restricted)) SWIFT_COMPILE_NAME(SWIFT_NAME) SWIFT_CLASS_EXTRA
# else
#  define SWIFT_CLASS(SWIFT_NAME) SWIFT_RUNTIME_NAME(SWIFT_NAME) SWIFT_CLASS_EXTRA
#  define SWIFT_CLASS_NAMED(SWIFT_NAME) SWIFT_COMPILE_NAME(SWIFT_NAME) SWIFT_CLASS_EXTRA
# endif
#endif
#if !defined(SWIFT_RESILIENT_CLASS)
# if __has_attribute(objc_class_stub)
#  define SWIFT_RESILIENT_CLASS(SWIFT_NAME) SWIFT_CLASS(SWIFT_NAME) __attribute__((objc_class_stub))
#  define SWIFT_RESILIENT_CLASS_NAMED(SWIFT_NAME) __attribute__((objc_class_stub)) SWIFT_CLASS_NAMED(SWIFT_NAME)
# else
#  define SWIFT_RESILIENT_CLASS(SWIFT_NAME) SWIFT_CLASS(SWIFT_NAME)
#  define SWIFT_RESILIENT_CLASS_NAMED(SWIFT_NAME) SWIFT_CLASS_NAMED(SWIFT_NAME)
# endif
#endif
#if !defined(SWIFT_PROTOCOL)
# define SWIFT_PROTOCOL(SWIFT_NAME) SWIFT_RUNTIME_NAME(SWIFT_NAME) SWIFT_PROTOCOL_EXTRA
# define SWIFT_PROTOCOL_NAMED(SWIFT_NAME) SWIFT_COMPILE_NAME(SWIFT_NAME) SWIFT_PROTOCOL_EXTRA
#endif
#if !defined(SWIFT_EXTENSION)
# define SWIFT_EXTENSION(M) SWIFT_PASTE(M##_Swift_, __LINE__)
#endif
#if !defined(OBJC_DESIGNATED_INITIALIZER)
# if __has_attribute(objc_designated_initializer)
#  define OBJC_DESIGNATED_INITIALIZER __attribute__((objc_designated_initializer))
# else
#  define OBJC_DESIGNATED_INITIALIZER
# endif
#endif
#if !defined(SWIFT_ENUM_ATTR)
# if __has_attribute(enum_extensibility)
#  define SWIFT_ENUM_ATTR(_extensibility) __attribute__((enum_extensibility(_extensibility)))
# else
#  define SWIFT_ENUM_ATTR(_extensibility)
# endif
#endif
#if !defined(SWIFT_ENUM)
# define SWIFT_ENUM(_type, _name, _extensibility) enum _name : _type _name; enum SWIFT_ENUM_ATTR(_extensibility) SWIFT_ENUM_EXTRA _name : _type
# if __has_feature(generalized_swift_name)
#  define SWIFT_ENUM_NAMED(_type, _name, SWIFT_NAME, _extensibility) enum _name : _type _name SWIFT_COMPILE_NAME(SWIFT_NAME); enum SWIFT_COMPILE_NAME(SWIFT_NAME) SWIFT_ENUM_ATTR(_extensibility) SWIFT_ENUM_EXTRA _name : _type
# else
#  define SWIFT_ENUM_NAMED(_type, _name, SWIFT_NAME, _extensibility) SWIFT_ENUM(_type, _name, _extensibility)
# endif
#endif
#if !defined(SWIFT_UNAVAILABLE)
# define SWIFT_UNAVAILABLE __attribute__((unavailable))
#endif
#if !defined(SWIFT_UNAVAILABLE_MSG)
# define SWIFT_UNAVAILABLE_MSG(msg) __attribute__((unavailable(msg)))
#endif
#if !defined(SWIFT_AVAILABILITY)
# define SWIFT_AVAILABILITY(plat, ...) __attribute__((availability(plat, __VA_ARGS__)))
#endif
#if !defined(SWIFT_WEAK_IMPORT)
# define SWIFT_WEAK_IMPORT __attribute__((weak_import))
#endif
#if !defined(SWIFT_DEPRECATED)
# define SWIFT_DEPRECATED __attribute__((deprecated))
#endif
#if !defined(SWIFT_DEPRECATED_MSG)
# define SWIFT_DEPRECATED_MSG(...) __attribute__((deprecated(__VA_ARGS__)))
#endif
#if !defined(SWIFT_DEPRECATED_OBJC)
# if __has_feature(attribute_diagnose_if_objc)
#  define SWIFT_DEPRECATED_OBJC(Msg) __attribute__((diagnose_if(1, Msg, "warning")))
# else
#  define SWIFT_DEPRECATED_OBJC(Msg) SWIFT_DEPRECATED_MSG(Msg)
# endif
#endif
#if defined(__OBJC__)
#if !defined(IBSegueAction)
# define IBSegueAction
#endif
#endif
#if !defined(SWIFT_EXTERN)
# if defined(__cplusplus)
#  define SWIFT_EXTERN extern "C"
# else
#  define SWIFT_EXTERN extern
# endif
#endif
#if !defined(SWIFT_CALL)
# define SWIFT_CALL __attribute__((swiftcall))
#endif
#if !defined(SWIFT_INDIRECT_RESULT)
# define SWIFT_INDIRECT_RESULT __attribute__((swift_indirect_result))
#endif
#if !defined(SWIFT_CONTEXT)
# define SWIFT_CONTEXT __attribute__((swift_context))
#endif
#if !defined(SWIFT_ERROR_RESULT)
# define SWIFT_ERROR_RESULT __attribute__((swift_error_result))
#endif
#if defined(__cplusplus)
# define SWIFT_NOEXCEPT noexcept
#else
# define SWIFT_NOEXCEPT
#endif
#if !defined(SWIFT_C_INLINE_THUNK)
# if __has_attribute(always_inline)
# if __has_attribute(nodebug)
#  define SWIFT_C_INLINE_THUNK inline __attribute__((always_inline)) __attribute__((nodebug))
# else
#  define SWIFT_C_INLINE_THUNK inline __attribute__((always_inline))
# endif
# else
#  define SWIFT_C_INLINE_THUNK inline
# endif
#endif
#if defined(_WIN32)
#if !defined(SWIFT_IMPORT_STDLIB_SYMBOL)
# define SWIFT_IMPORT_STDLIB_SYMBOL __declspec(dllimport)
#endif
#else
#if !defined(SWIFT_IMPORT_STDLIB_SYMBOL)
# define SWIFT_IMPORT_STDLIB_SYMBOL
#endif
#endif
#if defined(__OBJC__)
#if __has_feature(objc_modules)
#if __has_warning("-Watimport-in-framework-header")
#pragma clang diagnostic ignored "-Watimport-in-framework-header"
#endif
@import FirebaseCoreObjC;
@import Foundation;
@import ObjectiveC;
#endif

#endif
#pragma clang diagnostic ignored "-Wproperty-attribute-mismatch"
#pragma clang diagnostic ignored "-Wduplicate-method-arg"
#if __has_warning("-Wpragma-clang-attribute")
# pragma clang diagnostic ignored "-Wpragma-clang-attribute"
#endif
#pragma clang diagnostic ignored "-Wunknown-pragmas"
#pragma clang diagnostic ignored "-Wnullability"
#pragma clang diagnostic ignored "-Wdollar-in-identifier-extension"
#pragma clang diagnostic ignored "-Wunsafe-buffer-usage"

#if __has_attribute(external_source_symbol)
# pragma push_macro("any")
# undef any
# pragma clang attribute push(__attribute__((external_source_symbol(language="Swift", defined_in="FirebaseCore",generated_declaration))), apply_to=any(function,enum,objc_interface,objc_category,objc_protocol))
# pragma pop_macro("any")
#endif

#if defined(__OBJC__)

@class FIROptions;
@class NSString;
/// The entry point of Firebase SDKs.
/// Initialize and configure <code>FirebaseApp</code> using <code>FirebaseApp.configure()</code>
/// or other customized ways as shown below.
/// The logging system has two modes: default mode and debug mode. In default mode, only logs with
/// log level Notice, Warning and Error will be sent to device. In debug mode, all logs will be sent
/// to device. The log levels that Firebase uses are consistent with the ASL log levels.
/// Enable debug mode by passing the <code>-FIRDebugEnabled</code> argument to the application. You can add this
/// argument in the application’s Xcode scheme. When debug mode is enabled via <code>-FIRDebugEnabled</code>,
/// further executions of the application will also be in debug mode. In order to return to default
/// mode, you must explicitly disable the debug mode with the application argument
/// <code>-FIRDebugDisabled</code>.
/// It is also possible to change the default logging level in code by calling
/// <code>FirebaseConfiguration.shared.setLoggerLevel(_:)</code> with the desired level.
SWIFT_CLASS_NAMED("FirebaseApp")
@interface FIRApp : NSObject
/// Configures a default Firebase app. Raises an exception if any configuration step fails. The
/// default app is named “__FIRAPP_DEFAULT”. This method should be called after the app is launched
/// and before using Firebase services. This method should be called from the main thread and
/// contains synchronous file I/O (reading GoogleService-Info.plist from disk).
+ (void)configure;
/// Configures the default Firebase app with the provided options. The default app is named
/// “__FIRAPP_DEFAULT”. Raises an exception if any configuration step fails. This method should be
/// called from the main thread.
/// @param options The Firebase application options used to configure the service.
+ (void)configureWithOptions:(FIROptions * _Nonnull)options;
/// Configures a Firebase app with the given name and options. Raises an exception if any
/// configuration step fails. This method should be called from the main thread.
/// @param name The application’s name given by the developer. The name should should only contain
/// Letters, Numbers and Underscore.
/// @param options The Firebase application options used to configure the services.
+ (void)configureWithName:(NSString * _Nonnull)name options:(FIROptions * _Nonnull)options;
/// Returns the default app, or <code>nil</code> if the default app does not exist.
+ (FIRApp * _Nullable)defaultApp SWIFT_WARN_UNUSED_RESULT;
/// Returns a previously created <code>FirebaseApp</code> instance with the given name, or <code>nil</code> if no such
/// app exists. This method is thread safe.
+ (FIRApp * _Nullable)appNamed:(NSString * _Nonnull)name SWIFT_WARN_UNUSED_RESULT;
/// Returns the set of all extant <code>FirebaseApp</code> instances, or <code>nil</code> if there are no <code>FirebaseApp</code>
/// instances. This method is thread safe.
SWIFT_CLASS_PROPERTY(@property (nonatomic, class, readonly, copy) NSDictionary<NSString *, FIRApp *> * _Nullable allApps;)
+ (NSDictionary<NSString *, FIRApp *> * _Nullable)allApps SWIFT_WARN_UNUSED_RESULT;
/// Returns the current version of Firebase.
SWIFT_CLASS_PROPERTY(@property (nonatomic, class, readonly, copy) NSString * _Nonnull firebaseVersion;)
+ (NSString * _Nonnull)firebaseVersion SWIFT_WARN_UNUSED_RESULT;
/// <code>FirebaseApp</code> instances should not be initialized directly. Call <code>FirebaseApp.configure()</code>,
/// <code>FirebaseApp.configure(options:)</code>, or <code>FirebaseApp.configure(name:options:)</code> directly.
- (nonnull instancetype)init OBJC_DESIGNATED_INITIALIZER SWIFT_UNAVAILABLE;
/// Cleans up the current <code>FirebaseApp</code>, freeing associated data and returning its name to the pool
/// for future use. This method is thread safe.
- (void)deleteApp:(void (^ _Nonnull)(BOOL))completion;
/// Gets the name of this app.
@property (nonatomic, readonly, copy) NSString * _Nonnull name;
/// Gets a copy of the options for this app. These are non-modifiable.
@property (nonatomic, readonly, strong) FIROptions * _Nonnull options;
/// Gets or sets whether automatic data collection is enabled for all products. Defaults to <code>true</code>
/// unless <code>FirebaseDataCollectionDefaultEnabled</code> is set to <code>NO</code> in your app’s Info.plist. This
/// value is persisted across runs of the app so that it can be set once when users have consented
/// to collection.
@property (nonatomic, getter=isDataCollectionDefaultEnabled) BOOL dataCollectionDefaultEnabled;
@end

@interface FIRApp (SWIFT_EXTENSION(FirebaseCore)) <FIRCoreObjCAnchor>
@end

enum FIRLoggerLevel : NSInteger;
/// This interface provides global level properties that the developer can tweak.
SWIFT_CLASS_NAMED("FirebaseConfiguration")
@interface FIRConfiguration : NSObject
/// Returns the shared configuration object.
SWIFT_CLASS_PROPERTY(@property (nonatomic, class, readonly, strong) FIRConfiguration * _Nonnull sharedInstance;)
+ (FIRConfiguration * _Nonnull)sharedInstance SWIFT_WARN_UNUSED_RESULT;
/// Sets the logging level for internal Firebase logging. Firebase will only log messages
/// that are logged at or below <code>loggerLevel</code>. The messages are logged both to the Xcode
/// console and to the device’s log. Note that if an app is running from AppStore, it will
/// never log above <code>.notice</code> even if <code>loggerLevel</code> is set to a higher (more verbose)
/// setting.
/// @param loggerLevel The maximum logging level. The default level is set to FIRLoggerLevelNotice.
- (void)setLoggerLevel:(enum FIRLoggerLevel)loggerLevel;
/// Returns the logging level for internal Firebase logging.
- (enum FIRLoggerLevel)loggerLevel SWIFT_WARN_UNUSED_RESULT;
- (nonnull instancetype)init OBJC_DESIGNATED_INITIALIZER;
@end

/// The log levels used by internal logging.
typedef SWIFT_ENUM_NAMED(NSInteger, FIRLoggerLevel, "FirebaseLoggerLevel", closed) {
/// Error level, matches ASL_LEVEL_ERR.
  FIRLoggerLevelError = 3,
/// Warning level, matches ASL_LEVEL_WARNING.
  FIRLoggerLevelWarning = 4,
/// Notice level, matches ASL_LEVEL_NOTICE.
  FIRLoggerLevelNotice = 5,
/// Info level, matches ASL_LEVEL_INFO.
  FIRLoggerLevelInfo = 6,
/// Debug level, matches ASL_LEVEL_DEBUG.
  FIRLoggerLevelDebug = 7,
};

/// This class provides constant fields of Google APIs.
SWIFT_CLASS_NAMED("FirebaseOptions")
@interface FIROptions : NSObject <NSCopying>
/// Returns the default options. The first time this is called it synchronously reads
/// GoogleService-Info.plist from disk.
+ (FIROptions * _Nullable)defaultOptions SWIFT_WARN_UNUSED_RESULT;
/// Unavailable. Please use <code>init(contentsOfFile:)</code> or <code>init(googleAppID:gcmSenderID:)</code> instead.
- (nonnull instancetype)init OBJC_DESIGNATED_INITIALIZER SWIFT_UNAVAILABLE;
/// Initializes a customized instance of FirebaseOptions from the file at the given plist file path.
/// This will read the file synchronously from disk.
/// For example:
/// \code
///   if let path = Bundle.main.path(forResource:"GoogleService-Info", ofType:"plist") {
///       let options = FirebaseOptions(contentsOfFile: path)
///   }
///
/// \endcodeNote that it is not possible to customize <code>FirebaseOptions</code> for Firebase Analytics which expects
/// a static file named <code>GoogleService-Info.plist</code> -
/// https://github.com/firebase/firebase-ios-sdk/issues/230.
/// Returns <code>nil</code> if the plist file does not exist or is invalid.
- (nullable instancetype)initWithContentsOfFile:(NSString * _Nonnull)plistPath OBJC_DESIGNATED_INITIALIZER;
/// Initializes a customized instance of <code>FirebaseOptions</code> with required fields. Use the mutable
/// properties to modify fields for configuring specific services. Note that it is not possible to
/// customize <code>FirebaseOptions</code> for Firebase Analytics which expects a static file named
/// <code>GoogleServices-Info.plist</code> - https://github.com/firebase/firebase-ios-sdk/issues/230.
- (nonnull instancetype)initWithGoogleAppID:(NSString * _Nonnull)googleAppID GCMSenderID:(NSString * _Nonnull)GCMSenderID OBJC_DESIGNATED_INITIALIZER;
/// An API key used for authenticating requests from your Apple app, e.g.
/// The key must begin with “A” and contain exactly 39 alphanumeric characters, used to identify your
/// app to Google servers.
@property (nonatomic, copy) NSString * _Nullable APIKey;
/// The bundle ID for the application. Defaults to <code>Bundle.main.bundleIdentifier</code> when not set
/// manually or in a plist.
@property (nonatomic, copy) NSString * _Nonnull bundleID;
/// The OAuth2 client ID for Apple applications used to authenticate Google users, for example
/// @“12345.apps.googleusercontent.com”, used for signing in with Google.
@property (nonatomic, copy) NSString * _Nullable clientID;
/// The Project Number from the Google Developer’s console, for example @“012345678901”, used to
/// configure Firebase Cloud Messaging.
@property (nonatomic, copy) NSString * _Nonnull GCMSenderID;
/// The Project ID from the Firebase console, for example @“abc-xyz-123”.
@property (nonatomic, copy) NSString * _Nullable projectID;
/// The Google App ID that is used to uniquely identify an instance of an app.
@property (nonatomic, copy) NSString * _Nonnull googleAppID;
/// The database root URL, e.g. @“http://abc-xyz-123.firebaseio.com”.
@property (nonatomic, copy) NSString * _Nullable databaseURL;
/// The Google Cloud Storage bucket name, e.g. @“abc-xyz-123.storage.firebase.com”.
@property (nonatomic, copy) NSString * _Nullable storageBucket;
/// The App Group identifier to share data between the application and the application extensions.
/// The App Group must be configured in the application and on the Apple Developer Portal. Default
/// value <code>nil</code>.
@property (nonatomic, copy) NSString * _Nullable appGroupID;
- (id _Nonnull)copyWithZone:(struct _NSZone * _Nullable)zone SWIFT_WARN_UNUSED_RESULT;
- (BOOL)isEqual:(id _Nullable)object SWIFT_WARN_UNUSED_RESULT;
@property (nonatomic, readonly) NSUInteger hash;
@end

@class NSDate;
/// A Timestamp represents a point in time independent of any time zone or calendar, represented as
/// seconds and fractions of seconds at nanosecond resolution in UTC Epoch time. It is encoded using
/// the Proleptic Gregorian Calendar which extends the Gregorian calendar backwards to year one. It
/// is encoded assuming all minutes are 60 seconds long, i.e. leap seconds are “smeared” so that no
/// leap second table is needed for interpretation. Range is from 0001-01-01T00:00:00Z to
/// 9999-12-31T23:59:59.999999999Z. By restricting to that range, we ensure that we can convert to
/// and from RFC 3339 date strings.
/// @see https://github.com/google/protobuf/blob/main/src/google/protobuf/timestamp.proto for the
/// reference timestamp definition.
SWIFT_CLASS_NAMED("Timestamp")
@interface FIRTimestamp : NSObject <NSCopying>
/// Represents seconds of UTC time since Unix epoch 1970-01-01T00:00:00Z.
/// Must be from 0001-01-01T00:00:00Z to 9999-12-31T23:59:59Z inclusive.
@property (nonatomic, readonly) int64_t seconds;
/// Non-negative fractions of a second at nanosecond resolution. Negative second values with
/// fractions must still have non-negative nanos values that count forward in time.
/// Must be from 0 to 999,999,999 inclusive.
@property (nonatomic, readonly) int32_t nanoseconds;
/// Creates a new timestamp.
/// @param seconds the number of seconds since epoch.
/// @param nanoseconds the number of nanoseconds after the seconds.
- (nonnull instancetype)initWithSeconds:(int64_t)seconds nanoseconds:(int32_t)nanoseconds OBJC_DESIGNATED_INITIALIZER;
/// Creates a new timestamp with the current date / time.
- (nonnull instancetype)init;
/// Creates a new timestamp.
/// @param seconds the number of seconds since epoch.
/// @param nanoseconds the number of nanoseconds after the seconds.
+ (nonnull instancetype)timestampWithSeconds:(int64_t)seconds nanoseconds:(int32_t)nanoseconds SWIFT_WARN_UNUSED_RESULT;
/// Creates a new timestamp from the given date.
+ (nonnull instancetype)timestampWithDate:(NSDate * _Nonnull)date SWIFT_WARN_UNUSED_RESULT;
/// Creates a new timestamp with the current date / time.
+ (nonnull instancetype)timestamp SWIFT_WARN_UNUSED_RESULT;
/// Returns a new <code>Date</code> corresponding to this timestamp. This may lose precision.
- (NSDate * _Nonnull)dateValue SWIFT_WARN_UNUSED_RESULT;
/// Returns the result of comparing the receiver with another timestamp.
/// @param other the other timestamp to compare.
/// @return <code>orderedAscending</code> if <code>other</code> is chronologically following self,
/// <code>orderedDescending</code> if <code>other</code> is chronologically preceding self,
/// <code>orderedSame</code> otherwise.
- (enum NSComparisonResult)compare:(FIRTimestamp * _Nonnull)other SWIFT_WARN_UNUSED_RESULT;
- (BOOL)isEqual:(id _Nullable)object SWIFT_WARN_UNUSED_RESULT;
@property (nonatomic, readonly) NSUInteger hash;
@property (nonatomic, readonly, copy) NSString * _Nonnull description;
/// Implements NSCopying without actually copying because timestamps are immutable.
- (id _Nonnull)copyWithZone:(struct _NSZone * _Nullable)zone SWIFT_WARN_UNUSED_RESULT;
@end

#endif
#if __has_attribute(external_source_symbol)
# pragma clang attribute pop
#endif
#if defined(__cplusplus)
#endif
#pragma clang diagnostic pop
#endif
