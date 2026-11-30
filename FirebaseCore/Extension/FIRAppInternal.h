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

#ifndef FIREBASECORE_FIRAPPINTERNAL_H
#define FIREBASECORE_FIRAPPINTERNAL_H

#import <FirebaseCore/FIRApp.h>

#ifndef FIR_DEPRECATED_INTERNAL
#ifdef FIR_WARN_INTERNAL_OBJC_DEPRECATIONS
#define FIR_DEPRECATED_INTERNAL(msg) __attribute__((deprecated(msg)))
#else
#define FIR_DEPRECATED_INTERNAL(msg)
#endif
#endif

@class FIRComponentContainer;
@class FIRHeartbeatLogger;
@protocol FIRLibrary;

/**
 * The internal interface to `FirebaseApp`. This is meant for first-party integrators, who need to
 * receive `FirebaseApp` notifications, log info about the success or failure of their
 * configuration, and access other internal functionality of `FirebaseApp`.
 */
NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, FIRConfigType) {
  FIRConfigTypeCore = 1,
  FIRConfigTypeSDK = 2,
};

extern NSString *const kFIRDefaultAppName
    NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.defaultAppName instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseCoreConstants.defaultAppName from Swift.");
extern NSString *const kFIRAppReadyToConfigureSDKNotification
    NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.appReadyToConfigureSDKNotification instead.")
        FIR_DEPRECATED_INTERNAL(
            "Use FirebaseCoreConstants.appReadyToConfigureSDKNotification from Swift.");
extern NSString *const kFIRAppDeleteNotification
    NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.appDeleteNotification instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseCoreConstants.appDeleteNotification from Swift.");
extern NSString *const kFIRAppIsDefaultAppKey
    NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.appIsDefaultAppKey instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseCoreConstants.appIsDefaultAppKey from Swift.");
extern NSString *const kFIRAppNameKey
    NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.appNameKey instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseCoreConstants.appNameKey from Swift.");
extern NSString *const kFIRGoogleAppIDKey
    NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.googleAppIDKey instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseCoreConstants.googleAppIDKey from Swift.");
extern NSString *const kFirebaseCoreErrorDomain
    NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.errorDomain instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseCoreConstants.errorDomain from Swift.");

/**
 * Keys for the strings in the plist file.
 */
extern NSString *const kFIRAPIKey NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.apiKey instead.")
    FIR_DEPRECATED_INTERNAL("Use FirebaseCoreConstants.apiKey from Swift.");
extern NSString *const kFIRTrackingID NS_SWIFT_UNAVAILABLE("Unused legacy constant.")
    FIR_DEPRECATED_INTERNAL("Unused legacy constant.");
extern NSString *const kFIRGoogleAppID
    NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.googleAppID instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseCoreConstants.googleAppID from Swift.");
extern NSString *const kFIRClientID
    NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.clientID instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseCoreConstants.clientID from Swift.");
extern NSString *const kFIRGCMSenderID
    NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.gcmSenderID instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseCoreConstants.gcmSenderID from Swift.");
extern NSString *const kFIRAndroidClientID NS_SWIFT_UNAVAILABLE("Unused legacy constant.")
    FIR_DEPRECATED_INTERNAL("Unused legacy constant.");
extern NSString *const kFIRDatabaseURL
    NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.databaseURL instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseCoreConstants.databaseURL from Swift.");
extern NSString *const kFIRStorageBucket
    NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.storageBucket instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseCoreConstants.storageBucket from Swift.");
extern NSString *const kFIRBundleID
    NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.bundleID instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseCoreConstants.bundleID from Swift.");
extern NSString *const kFIRProjectID
    NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.projectID instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseCoreConstants.projectID from Swift.");

/**
 * Keys for the plist file name
 */
extern NSString *const kServiceInfoFileName
    NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.serviceInfoFileName instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseCoreConstants.serviceInfoFileName from Swift.");

extern NSString *const kServiceInfoFileType
    NS_SWIFT_UNAVAILABLE("Use FirebaseCoreConstants.serviceInfoFileType instead.")
        FIR_DEPRECATED_INTERNAL("Use FirebaseCoreConstants.serviceInfoFileType from Swift.");

/**
 * The format string for the `UserDefaults` key used for storing the data collection enabled flag.
 * This includes formatting to append the `FirebaseApp`'s name.
 */
extern NSString *const kFIRGlobalAppDataCollectionEnabledDefaultsKeyFormat NS_SWIFT_UNAVAILABLE(
    "Use FirebaseCoreConstants.globalAppDataCollectionEnabledDefaultsKeyFormat instead.")
    FIR_DEPRECATED_INTERNAL(
        "Use FirebaseCoreConstants.globalAppDataCollectionEnabledDefaultsKeyFormat from Swift.");

/**
 * The plist key used for storing the data collection enabled flag.
 */
extern NSString *const kFIRGlobalAppDataCollectionEnabledPlistKey NS_SWIFT_UNAVAILABLE(
    "Use FirebaseCoreConstants.globalAppDataCollectionEnabledPlistKey instead.")
    FIR_DEPRECATED_INTERNAL(
        "Use FirebaseCoreConstants.globalAppDataCollectionEnabledPlistKey from Swift.");

/** @var FirebaseAuthStateDidChangeInternalNotification
 @brief The name of the @c NotificationCenter notification which is posted when the auth state
 changes (e.g. a new token has been produced, a user logs in or out). The object parameter of
 the notification is a dictionary possibly containing the key:
 @c FirebaseAuthStateDidChangeInternalNotificationTokenKey (the new access token.) If it does not
 contain this key it indicates a sign-out event took place.
 */
extern NSString *const FIRAuthStateDidChangeInternalNotification NS_SWIFT_UNAVAILABLE(
    "Use FirebaseCoreConstants.authStateDidChangeInternalNotification instead.")
    FIR_DEPRECATED_INTERNAL(
        "Use FirebaseCoreConstants.authStateDidChangeInternalNotification from Swift.");

/** @var FirebaseAuthStateDidChangeInternalNotificationTokenKey
 @brief A key present in the dictionary object parameter of the
 @c FirebaseAuthStateDidChangeInternalNotification notification. The value associated with this
 key will contain the new access token.
 */
extern NSString *const FIRAuthStateDidChangeInternalNotificationTokenKey NS_SWIFT_UNAVAILABLE(
    "Use FirebaseCoreConstants.authStateDidChangeInternalNotificationTokenKey instead.")
    FIR_DEPRECATED_INTERNAL(
        "Use FirebaseCoreConstants.authStateDidChangeInternalNotificationTokenKey from Swift.");

/** @var FirebaseAuthStateDidChangeInternalNotificationAppKey
 @brief A key present in the dictionary object parameter of the
 @c FirebaseAuthStateDidChangeInternalNotification notification. The value associated with this
 key will contain the FirebaseApp associated with the auth instance.
 */
extern NSString *const FIRAuthStateDidChangeInternalNotificationAppKey NS_SWIFT_UNAVAILABLE(
    "Use FirebaseCoreConstants.authStateDidChangeInternalNotificationAppKey instead.")
    FIR_DEPRECATED_INTERNAL(
        "Use FirebaseCoreConstants.authStateDidChangeInternalNotificationAppKey from Swift.");

/** @var FirebaseAuthStateDidChangeInternalNotificationUIDKey
 @brief A key present in the dictionary object parameter of the
 @c FirebaseAuthStateDidChangeInternalNotification notification. The value associated with this
 key will contain the new user's UID (or nil if there is no longer a user signed in).
 */
extern NSString *const FIRAuthStateDidChangeInternalNotificationUIDKey NS_SWIFT_UNAVAILABLE(
    "Use FirebaseCoreConstants.authStateDidChangeInternalNotificationUIDKey instead.")
    FIR_DEPRECATED_INTERNAL(
        "Use FirebaseCoreConstants.authStateDidChangeInternalNotificationUIDKey from Swift.");

@interface FIRApp ()

/**
 * A flag indicating if this is the default app (has the default app name).
 */
@property(nonatomic, readonly) BOOL isDefaultApp;

/**
 * The container of interop SDKs for this app.
 */
@property(nonatomic) FIRComponentContainer *container;

/**
 * The heartbeat logger associated with this app.
 *
 * Firebase apps have a 1:1 relationship with heartbeat loggers.
 */
@property(readonly) FIRHeartbeatLogger *heartbeatLogger;

/**
 * Checks if the default app is configured without trying to configure it.
 */
+ (BOOL)isDefaultAppConfigured;

/**
 * Registers a given third-party library with the given version number to be reported for
 * analytics.
 *
 * @param name Name of the library.
 * @param version Version of the library.
 */
+ (void)registerLibrary:(nonnull NSString *)name withVersion:(nonnull NSString *)version;

/**
 * Registers a given internal library to be reported for analytics.
 *
 * @param library Optional parameter for component registration.
 * @param name Name of the library.
 */
+ (void)registerInternalLibrary:(nonnull Class<FIRLibrary>)library
                       withName:(nonnull NSString *)name;

/**
 * Registers a given internal library with the given version number to be reported for
 * analytics. This should only be used for non-Firebase libraries that have their own versioning
 * scheme.
 *
 * @param library Optional parameter for component registration.
 * @param name Name of the library.
 * @param version Version of the library.
 */
+ (void)registerInternalLibrary:(nonnull Class<FIRLibrary>)library
                       withName:(nonnull NSString *)name
                    withVersion:(nonnull NSString *)version;

/**
 * A concatenated string representing all the third-party libraries and version numbers.
 */
+ (NSString *)firebaseUserAgent;

/**
 * Can be used by the unit tests in each SDK to reset `FirebaseApp`. This method is thread unsafe.
 */
+ (void)resetApps;

/**
 * Can be used by the unit tests in each SDK to set customized options.
 */
- (instancetype)initInstanceWithName:(NSString *)name options:(FIROptions *)options;

@end

NS_ASSUME_NONNULL_END

#endif  // FIREBASECORE_FIRAPPINTERNAL_H
