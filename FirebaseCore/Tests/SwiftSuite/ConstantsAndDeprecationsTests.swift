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

@_spi(FirebaseCoreInternal) import FirebaseCore
internal import FirebaseCoreExtension
import FirebaseCoreTestHooks
import Foundation
import XCTest

/// Verifies parity between Swift SPI constants and Objective-C `FirebaseCoreExtension` data
/// symbols, runtime parity of deprecated Objective-C public APIs, and `FirebaseApp.delete() async`.
final class ConstantsAndDeprecationsTests: CoreTestCase {
  func testObjectiveCAndSwiftConstantsMatch() {
    let objc = CoreTestHooks.objcExtensionConstants()
    let expected: [String: String] = [
      "kFIRDefaultAppName": FirebaseCoreConstants.defaultAppName,
      "kFIRAppReadyToConfigureSDKNotification":
        FirebaseCoreConstants.appReadyToConfigureSDKNotification.rawValue,
      "kFIRAppDeleteNotification": FirebaseCoreConstants.appDeleteNotification.rawValue,
      "kFIRAppIsDefaultAppKey": FirebaseCoreConstants.appIsDefaultAppKey,
      "kFIRAppNameKey": FirebaseCoreConstants.appNameKey,
      "kFIRGoogleAppIDKey": FirebaseCoreConstants.googleAppIDKey,
      "kFirebaseCoreErrorDomain": FirebaseCoreConstants.errorDomain,
      "kFIRAPIKey": FirebaseCoreConstants.apiKey,
      "kFIRGoogleAppID": FirebaseCoreConstants.googleAppID,
      "kFIRClientID": FirebaseCoreConstants.clientID,
      "kFIRGCMSenderID": FirebaseCoreConstants.gcmSenderID,
      "kFIRDatabaseURL": FirebaseCoreConstants.databaseURL,
      "kFIRStorageBucket": FirebaseCoreConstants.storageBucket,
      "kFIRBundleID": FirebaseCoreConstants.bundleID,
      "kFIRProjectID": FirebaseCoreConstants.projectID,
      "kServiceInfoFileName": FirebaseCoreConstants.serviceInfoFileName,
      "kServiceInfoFileType": FirebaseCoreConstants.serviceInfoFileType,
      "kFIRGlobalAppDataCollectionEnabledDefaultsKeyFormat":
        FirebaseCoreConstants.globalAppDataCollectionEnabledDefaultsKeyFormat,
      "kFIRGlobalAppDataCollectionEnabledPlistKey":
        FirebaseCoreConstants.globalAppDataCollectionEnabledPlistKey,
      "FIRAuthStateDidChangeInternalNotification":
        FirebaseCoreConstants.authStateDidChangeInternalNotification.rawValue,
      "FIRAuthStateDidChangeInternalNotificationAppKey":
        FirebaseCoreConstants.authStateDidChangeInternalNotificationAppKey,
      "FIRAuthStateDidChangeInternalNotificationTokenKey":
        FirebaseCoreConstants.authStateDidChangeInternalNotificationTokenKey,
      "FIRAuthStateDidChangeInternalNotificationUIDKey":
        FirebaseCoreConstants.authStateDidChangeInternalNotificationUIDKey,
      "kFIRLoggerCore": FirebaseLogger.coreService,
      "kFIRLoggerAnalytics": FirebaseLogger.analyticsService,
      "kFIRLoggerCrash": FirebaseLogger.crashService,
      "kFIRLoggerRemoteConfig": FirebaseLogger.remoteConfigService,
    ]
    XCTAssertEqual(Set(objc.keys), Set(expected.keys))
    for (name, swiftValue) in expected {
      XCTAssertEqual(objc[name], swiftValue, "Mismatch for \(name)")
    }
  }

  func testVersionAPIsAgree() {
    let swiftVersion = FirebaseVersion()
    let objcProperty = CoreTestHooks.objcAppFirebaseVersion()
    let objcDeprecated = CoreTestHooks.objcDeprecatedFirebaseVersion()
    XCTAssertFalse(swiftVersion.isEmpty)
    XCTAssertEqual(objcProperty, swiftVersion)
    XCTAssertEqual(objcDeprecated, swiftVersion)
  }

  func testDeprecatedLoggerLevelMacrosMatchReplacements() {
    XCTAssertEqual(CoreTestHooks.objcDeprecatedLoggerLevelMin(), .error)
    XCTAssertEqual(CoreTestHooks.objcDeprecatedLoggerLevelMax(), .debug)
    XCTAssertEqual(FirebaseLoggerLevel.min, .error)
    XCTAssertEqual(FirebaseLoggerLevel.max, .debug)
  }

  func testAsyncDeleteApp() async throws {
    let name = "testAsyncDeleteApp"
    let app = try configureApp(named: name)
    let firstResult = await app.delete()
    XCTAssertTrue(firstResult)
    XCTAssertNil(FirebaseApp.app(name: name))

    let secondResult = await app.delete()
    XCTAssertFalse(secondResult)
  }
}
