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

typealias AnalyticsConfiguration = _FirebaseCoreObjCImpl.AnalyticsConfiguration

extension _FirebaseCoreObjCImpl {
  /// Forwards the Analytics collection flag to GoogleAppMeasurement. Looked up by class name
  /// (`FIRAnalyticsConfiguration`) by GoogleAppMeasurement.
  #if _runtime(_ObjC)
    @usableFromInline
    @objc(FIRAnalyticsConfiguration)
  #endif
  final class AnalyticsConfiguration: NSObject, Sendable {
    /// Values stored in persisted analyticsEnabledState. Never alter these constants since they
    /// must
    /// match values persisted to disk and read by FIRAPersistedConfig.
    private enum EnabledState: Int64 {
      case notSet = 0
      case setYes = 1
      case setNo = 2
    }

    /// The UserDefaults key for the persisted measurementEnabledState value.
    static let persistedMeasurementEnabledStateKey = "/google/measurement/measurement_enabled_state"

    /// Notification posted when the Analytics collection enabled setting changes.
    static let setEnabledNotificationName =
      Notification.Name("FIRAnalyticsConfigurationSetEnabledNotification")

    private static let shared = AnalyticsConfiguration()

    #if DEBUG
      private static let testOverridesLock = UnfairLock<Void>(())
      private nonisolated(unsafe) static var userDefaultsForTesting: UserDefaults?

      /// For tests only, and only in DEBUG builds. Replaces `UserDefaults.standard` for the
      /// persisted setting, or restores it when `userDefaults` is `nil`.
      #if _runtime(_ObjC)
        @objc(setUserDefaultsForTesting:)
      #endif
      dynamic class func setUserDefaultsForTesting(_ userDefaults: UserDefaults?) {
        testOverridesLock.withLock { _ in
          userDefaultsForTesting = userDefaults
        }
      }
    #endif

    private static func currentUserDefaults() -> UserDefaults {
      #if DEBUG
        let override: UserDefaults? = testOverridesLock.withLock { _ in
          userDefaultsForTesting
        }
        if let override {
          return override
        }
      #endif
      return UserDefaults.standard
    }

    /// Returns the shared instance of `AnalyticsConfiguration`.
    #if _runtime(_ObjC)
      @objc(sharedInstance)
    #endif
    dynamic class func sharedInstance() -> AnalyticsConfiguration {
      return shared
    }

    /// Sets whether Analytics collection is enabled for this app on this device, and whether to
    /// persist the value in UserDefaults.
    #if _runtime(_ObjC)
      @objc(setAnalyticsCollectionEnabled:persistSetting:)
    #endif
    dynamic func setAnalyticsCollectionEnabled(_ analyticsCollectionEnabled: Bool,
                                               persistSetting shouldPersist: Bool) {
      let enabledState: EnabledState = analyticsCollectionEnabled ? .setYes : .setNo
      if shouldPersist {
        let userDefaults = AnalyticsConfiguration.currentUserDefaults()
        userDefaults.set(
          NSNumber(value: enabledState.rawValue),
          forKey: AnalyticsConfiguration.persistedMeasurementEnabledStateKey
        )
        #if _runtime(_ObjC)
          userDefaults.synchronize()
        #endif
      }

      let notificationName = AnalyticsConfiguration.setEnabledNotificationName
      NotificationCenter.default.post(
        name: notificationName,
        object: self,
        userInfo: [notificationName.rawValue: NSNumber(value: analyticsCollectionEnabled)]
      )
    }
  }
}
