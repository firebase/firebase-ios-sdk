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

/// Tests for FirebaseCore's logger: levels, debug mode and message codes. They don't use OCMock,
/// so they run unchanged against the Objective-C and Swift implementations of FirebaseCore.
///
/// Ported from FirebaseCore/Tests/Unit/FIRLoggerTest.m. Instead of partially mocking
/// `NSProcessInfo` for the launch arguments, the tests reset the logger with the launch arguments
/// and user defaults it should read (see `LoggerTestCase`).
///
/// FIRLoggerTest.m's testInitializeASLForNonDebugMode and testInitializeASLForDebugModeWithArgument
/// only asserted under `MAKE_THREAD_SAFE`, which is never defined, so they checked nothing. The
/// debug mode tests below check what they meant to.
final class LoggerTests: LoggerTestCase {
  private let debugModeKey = "/google/firebase/debug_mode"
  private let enableDebugModeArgument = "-FIRDebugEnabled"
  private let disableDebugModeArgument = "-FIRDebugDisabled"
  private let messageCode = "I-COR000001"

  // MARK: - Constants

  func testLoggerServiceNames() {
    // Other products and the FirebaseAnalytics binary log with these services.
    XCTAssertEqual(FirebaseLogger.analyticsService, "[FirebaseAnalytics]")
    XCTAssertEqual(FirebaseLogger.coreService, "[FirebaseCore]")
    let objcConstants = CoreTestHooks.objcExtensionConstants()
    XCTAssertEqual(objcConstants["kFIRLoggerAnalytics"], "[FirebaseAnalytics]")
    XCTAssertEqual(objcConstants["kFIRLoggerCore"], "[FirebaseCore]")
  }

  func testLoggerLevelValues() {
    // The levels match the ASL_LEVEL_* constants of <asl.h>.
    XCTAssertEqual(FirebaseLoggerLevel.error.rawValue, 3)
    XCTAssertEqual(FirebaseLoggerLevel.warning.rawValue, 4)
    XCTAssertEqual(FirebaseLoggerLevel.notice.rawValue, 5)
    XCTAssertEqual(FirebaseLoggerLevel.info.rawValue, 6)
    XCTAssertEqual(FirebaseLoggerLevel.debug.rawValue, 7)
    XCTAssertEqual(FirebaseLoggerLevel.min, .error)
    XCTAssertEqual(FirebaseLoggerLevel.max, .debug)
  }

  // MARK: - Levels

  func testDefaultLoggerLevelIsNotice() {
    XCTAssertEqual(FirebaseLogger.level, .notice)
    XCTAssertEqual(CoreTestHooks.objcGetLoggerLevel(), .notice)
    XCTAssertTrue(CoreTestHooks.objcIsLoggableLevel(.notice, analyticsComponent: false))
    XCTAssertFalse(CoreTestHooks.objcIsLoggableLevel(.info, analyticsComponent: false))
  }

  func testSetLoggerLevel() {
    CoreTestHooks.objcSetLoggerLevel(.debug)
    XCTAssertEqual(CoreTestHooks.objcGetLoggerLevel(), .debug)
    XCTAssertTrue(CoreTestHooks.objcIsLoggableLevel(.debug, analyticsComponent: false))

    CoreTestHooks.objcSetLoggerLevel(.error)
    XCTAssertEqual(CoreTestHooks.objcGetLoggerLevel(), .error)
    XCTAssertTrue(CoreTestHooks.objcIsLoggableLevel(.error, analyticsComponent: false))
    XCTAssertFalse(CoreTestHooks.objcIsLoggableLevel(.warning, analyticsComponent: false))
  }

  func testLevelSpecificFunctions() {
    // New: FIRLoggerTest.m didn't cover these.
    CoreTestHooks.objcSetLoggerLevelError()
    XCTAssertEqual(CoreTestHooks.objcGetLoggerLevel(), .error)
    XCTAssertTrue(CoreTestHooks.objcIsLoggableLevelError())
    XCTAssertFalse(CoreTestHooks.objcIsLoggableLevelWarning())

    CoreTestHooks.objcSetLoggerLevelWarning()
    XCTAssertEqual(CoreTestHooks.objcGetLoggerLevel(), .warning)
    XCTAssertTrue(CoreTestHooks.objcIsLoggableLevelWarning())
    XCTAssertFalse(CoreTestHooks.objcIsLoggableLevelNotice())

    CoreTestHooks.objcSetLoggerLevelNotice()
    XCTAssertEqual(CoreTestHooks.objcGetLoggerLevel(), .notice)
    XCTAssertTrue(CoreTestHooks.objcIsLoggableLevelNotice())
    XCTAssertFalse(CoreTestHooks.objcIsLoggableLevelDebug())

    CoreTestHooks.objcSetLoggerLevelDebug()
    XCTAssertEqual(CoreTestHooks.objcGetLoggerLevel(), .debug)
    XCTAssertTrue(CoreTestHooks.objcIsLoggableLevelDebug())
  }

  func testResetRestoresDefaultLoggerLevel() {
    CoreTestHooks.objcSetLoggerLevel(.debug)
    resetLogger(launchArguments: [])
    XCTAssertEqual(CoreTestHooks.objcGetLoggerLevel(), .notice)
  }

  // MARK: - Debug mode

  func testNoDebugModeByDefault() {
    XCTAssertEqual(CoreTestHooks.objcGetLoggerLevel(), .notice)
    XCTAssertNil(userDefaults.object(forKey: debugModeKey))
  }

  func testEnableDebugModeArgument() {
    resetLogger(launchArguments: [enableDebugModeArgument])

    XCTAssertEqual(CoreTestHooks.objcGetLoggerLevel(), .debug)
    XCTAssertTrue(CoreTestHooks.objcIsLoggableLevel(.debug, analyticsComponent: false))
    // Debug mode is persisted, so it stays on in later launches without the argument.
    XCTAssertTrue(userDefaults.bool(forKey: debugModeKey))
  }

  func testPersistedDebugMode() {
    userDefaults.set(true, forKey: debugModeKey)
    resetLogger(launchArguments: [])

    XCTAssertEqual(CoreTestHooks.objcGetLoggerLevel(), .debug)
    XCTAssertTrue(userDefaults.bool(forKey: debugModeKey))
  }

  func testDisableDebugModeArgument() {
    userDefaults.set(true, forKey: debugModeKey)
    resetLogger(launchArguments: [disableDebugModeArgument])

    XCTAssertEqual(CoreTestHooks.objcGetLoggerLevel(), .notice)
    XCTAssertFalse(CoreTestHooks.objcIsLoggableLevel(.debug, analyticsComponent: false))
    XCTAssertNil(userDefaults.object(forKey: debugModeKey))
  }

  func testDisableDebugModeArgumentWins() {
    resetLogger(launchArguments: [enableDebugModeArgument, disableDebugModeArgument])

    XCTAssertEqual(CoreTestHooks.objcGetLoggerLevel(), .notice)
    XCTAssertNil(userDefaults.object(forKey: debugModeKey))
  }

  func testAnalyticsDebugMode() {
    // New: Analytics debug mode makes only Analytics log verbosely.
    CoreTestHooks.objcSetAnalyticsDebugMode(true)
    XCTAssertTrue(CoreTestHooks.objcIsLoggableLevel(.debug, analyticsComponent: true))
    XCTAssertFalse(CoreTestHooks.objcIsLoggableLevel(.debug, analyticsComponent: false))

    resetLogger(launchArguments: [])
    XCTAssertFalse(CoreTestHooks.objcIsLoggableLevel(.debug, analyticsComponent: true))
  }

  // MARK: - Logging and message codes

  func testLoggingAtEachLevel() {
    CoreTestHooks.objcSetLoggerLevel(.debug)
    let allLevels: [FirebaseLoggerLevel] = [.error, .warning, .notice, .info, .debug]
    for level in allLevels {
      assertNoException("level \(level.rawValue)") {
        FirebaseLogger.log(level: level, service: FirebaseLogger.coreService, code: messageCode,
                           message: "Message with literal 100% %s %@.")
      }
    }
    // The C logging functions (va_list and variadic), as Objective-C code and binaries call them.
    assertNoException {
      CoreTestHooks.objcLogBasicLevel(.error, service: FirebaseLogger.coreService,
                                      code: messageCode, format: "Configure %@.", argument: "blah")
      for level in allLevels {
        CoreTestHooks.objcLogBasicSpecificLevel(level, service: FirebaseLogger.coreService,
                                                code: messageCode, format: "Level %@.",
                                                argument: "\(level.rawValue)")
        CoreTestHooks.objcLogVariadicSpecificLevel(level, service: FirebaseLogger.coreService,
                                                   code: messageCode, format: "Variadic %@.",
                                                   argument: "\(level.rawValue)")
      }
    }
    // FIRLogBasic short-circuits before formatting when the level isn't loggable.
    CoreTestHooks.objcSetLoggerLevel(.error)
    assertNoException {
      CoreTestHooks.objcLogBasicLevel(.debug, service: FirebaseLogger.coreService,
                                      code: "invalid", format: "Filtered debug.", argument: nil)
    }
  }

  func testMessageCodeFormat() {
    // Valid case.
    XCTAssertNil(messageCodeException("I-APP000001"))

    let invalidCodes = [
      // An extra or missing dash.
      "I-APP-000001", "IAPP000001",
      // The wrong number of digits.
      "I-APP00001", "I-APP0000001",
      // Lowercase.
      "I-app000001",
      // Empty.
      "",
      // An Android message code.
      "A-APP000001",
    ]
    for code in invalidCodes {
      let exception = messageCodeException(code)
      XCTAssertEqual(exception?.name, .internalInconsistencyException, code)
    }
  }

  func testMessageCodeIsOnlyCheckedWhenLogging() {
    // New: a message below the logger level isn't logged, so its message code isn't checked.
    XCTAssertEqual(FirebaseLogger.level, .notice)
    let exception = CoreTestHooks.exceptionRaised {
      FirebaseLogger.log(level: .debug, service: FirebaseLogger.coreService, code: "invalid",
                         message: "M.")
    }
    XCTAssertNil(exception)
  }

  func testObjectiveCLoggingFunctionsDeliverMessages() throws {
    // `FIRLogBasic*` and the variadic `FIRLogError`…`FIRLogDebug` hand each message to the Swift
    // logger core through `NSClassFromString(@"FIRLoggerCore")`. Check that every call arrives,
    // formatted and at its level, as Objective-C SDKs and the Firestore binary depend on.
    let recorder = LogRecorder()
    guard recorder.install() else {
      throw XCTSkip("The log handler seam is only available in DEBUG builds.")
    }
    defer { recorder.uninstall() }
    CoreTestHooks.objcSetLoggerLevel(.debug)
    let service = FirebaseLogger.coreService

    var expected: [String] = []
    for level in [FirebaseLoggerLevel.error, .warning, .notice, .info, .debug] {
      let value = "\(level.rawValue)"
      CoreTestHooks.objcLogBasicSpecificLevel(level, service: service, code: messageCode,
                                              format: "Basic %@.", argument: value)
      CoreTestHooks.objcLogVariadicSpecificLevel(level, service: service, code: messageCode,
                                                 format: "Variadic %@.", argument: value)
      expected += ["\(value) Basic \(value).", "\(value) Variadic \(value)."]
    }
    CoreTestHooks.objcLogBasicLevel(.warning, service: service, code: messageCode,
                                    format: "Generic %@.", argument: "message")
    expected.append("\(FirebaseLoggerLevel.warning.rawValue) Generic message.")

    let records = recorder.records(withCode: messageCode)
    XCTAssertEqual(records.map { "\($0.level.rawValue) \($0.message)" }, expected)
    XCTAssertEqual(Set(records.map(\.service)), [service])
  }

  func testObjectiveCLoggingFunctionsCheckMessageCodes() {
    // The C functions that Objective-C code and binaries call check message codes too.
    XCTAssertNil(objcMessageCodeException("I-APP000001"))
    for code in ["I-APP-000001", "IAPP000001", "I-app000001", "", "A-APP000001"] {
      XCTAssertEqual(objcMessageCodeException(code)?.name, .internalInconsistencyException, code)
    }
  }

  // MARK: - Helpers

  /// Logs an error with `code` and returns the exception that the message code check raised.
  private func messageCodeException(_ code: String) -> NSException? {
    CoreTestHooks.exceptionRaised {
      FirebaseLogger.log(level: .error, service: FirebaseLogger.coreService, code: code,
                         message: "Message.")
    }
  }

  /// Logs an error with `code` through `FIRLogError` and returns the exception that the message
  /// code check raised.
  private func objcMessageCodeException(_ code: String) -> NSException? {
    CoreTestHooks.exceptionRaised {
      CoreTestHooks.objcLogVariadicSpecificLevel(.error, service: FirebaseLogger.coreService,
                                                 code: code, format: "Message.", argument: nil)
    }
  }
}
