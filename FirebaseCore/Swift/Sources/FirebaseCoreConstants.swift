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

import Foundation

/// Swift-native internal FirebaseCore constants, mirroring the Objective-C `extern NSString *const`
/// symbols defined in `FirebaseCore/Extension/FIRCoreConstants.m`.
///
/// Value parity with the Objective-C constants is verified by `ConstantsAndDeprecationsTests`.
@_spi(FirebaseCoreInternal)
public enum FirebaseCoreConstants {
  public static let defaultAppName = "__FIRAPP_DEFAULT"
  public static let appReadyToConfigureSDKNotification =
    Notification.Name("FIRAppReadyToConfigureSDKNotification")
  public static let appDeleteNotification =
    Notification.Name("FIRAppDeleteNotification")
  public static let appIsDefaultAppKey = "FIRAppIsDefaultAppKey"
  public static let appNameKey = "FIRAppNameKey"
  public static let googleAppIDKey = "FIRGoogleAppIDKey"
  public static let errorDomain = "com.firebase.core"

  // Keys for the strings in the plist file.
  public static let apiKey = "API_KEY"
  public static let googleAppID = "GOOGLE_APP_ID"
  public static let clientID = "CLIENT_ID"
  public static let gcmSenderID = "GCM_SENDER_ID"
  public static let databaseURL = "DATABASE_URL"
  public static let storageBucket = "STORAGE_BUCKET"
  public static let bundleID = "BUNDLE_ID"
  public static let projectID = "PROJECT_ID"

  // Keys for the plist file name.
  public static let serviceInfoFileName = "GoogleService-Info"
  public static let serviceInfoFileType = "plist"

  // Data collection flag storage keys.
  public static let globalAppDataCollectionEnabledDefaultsKeyFormat =
    "/google/firebase/global_data_collection_enabled:%@"
  public static let globalAppDataCollectionEnabledPlistKey =
    "FirebaseDataCollectionDefaultEnabled"

  // Auth internal notification and userInfo keys.
  public static let authStateDidChangeInternalNotification =
    Notification.Name("FIRAuthStateDidChangeInternalNotification")
  public static let authStateDidChangeInternalNotificationAppKey =
    "FIRAuthStateDidChangeInternalNotificationAppKey"
  public static let authStateDidChangeInternalNotificationTokenKey =
    "FIRAuthStateDidChangeInternalNotificationTokenKey"
  public static let authStateDidChangeInternalNotificationUIDKey =
    "FIRAuthStateDidChangeInternalNotificationUIDKey"
}
