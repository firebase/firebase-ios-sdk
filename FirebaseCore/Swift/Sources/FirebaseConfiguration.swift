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

/**
 * This interface provides global level properties that the developer can tweak.
 */
#if _runtime(_ObjC)
  @objc(FIRConfiguration)
#endif
open class FirebaseConfiguration: NSObject {
  private nonisolated(unsafe) static let _shared = FirebaseConfiguration()
  private let lock = UnfairLock<Void>(())

  /** Returns the shared configuration object. */
  #if _runtime(_ObjC)
    @objc(sharedInstance)
  #endif
  open dynamic class var shared: FirebaseConfiguration {
    return _shared
  }

  /// Internal Analytics configuration instance read by `FirebaseApp` and tests.
  #if _runtime(_ObjC)
    var _analyticsConfiguration: AnalyticsConfiguration = .sharedInstance()

    @objc(analyticsConfiguration)
    private dynamic var _objcAnalyticsConfiguration: AnalyticsConfiguration {
      get { _analyticsConfiguration }
      set { _analyticsConfiguration = newValue }
    }
  #endif

  /**
   * Sets the logging level for internal Firebase logging. Firebase will only log messages
   * that are logged at or below `loggerLevel`. The messages are logged both to the Xcode
   * console and to the device's log. Note that if an app is running from AppStore, it will
   * never log above `.notice` even if `loggerLevel` is set to a higher (more verbose)
   * setting.
   *
   * @param loggerLevel The maximum logging level. The default level is set to FIRLoggerLevelNotice.
   */
  #if _runtime(_ObjC)
    @objc(setLoggerLevel:)
  #endif
  open dynamic func setLoggerLevel(_ loggerLevel: FirebaseLoggerLevel) {
    assert(
      loggerLevel.rawValue <= FirebaseLoggerLevel.max.rawValue &&
        loggerLevel.rawValue >= FirebaseLoggerLevel.min.rawValue,
      "Invalid logger level, \(loggerLevel.rawValue)"
    )
    lock.withLock { _ in
      FirebaseLogger.setLevel(loggerLevel)
    }
  }

  /// Returns the logging level for internal Firebase logging.
  #if _runtime(_ObjC)
    @objc(loggerLevel)
  #endif
  @discardableResult
  open dynamic func loggerLevel() -> FirebaseLoggerLevel {
    return lock.withLock { _ in
      FirebaseLogger.level
    }
  }

  #if DEBUG && _runtime(_ObjC)
    /// For tests only, and only in DEBUG builds. Resets the logger to its launch state with
    /// injected `userDefaults` and `launchArguments`.
    @objc(resetLoggerForTestingWithUserDefaults:launchArguments:)
    private class func _resetLoggerForTesting(userDefaults: UserDefaults?,
                                              launchArguments: [String]?) {
      FirebaseLogger.resetForTesting(userDefaults: userDefaults, launchArguments: launchArguments)
    }

    /// For tests only, and only in DEBUG builds. Calls `handler` for each message that passes
    /// level filtering before it is logged.
    @objc(setLogHandlerForTesting:)
    private class func _setLogHandlerForTesting(_ handler: (
      (FirebaseLoggerLevel, String, String, String) -> Void
    )?) {
      FirebaseLogger.setLogHandlerForTesting(handler)
    }
  #endif
}
