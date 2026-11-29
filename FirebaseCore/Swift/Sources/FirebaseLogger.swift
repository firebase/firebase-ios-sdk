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

#if canImport(Darwin)
  import Darwin
#endif

#if canImport(GoogleUtilities_Logger)
  internal import GoogleUtilities_Logger
#elseif canImport(GoogleUtilities)
  internal import GoogleUtilities
#endif

/// Internal Firebase logger API for Swift Firebase SDKs and core implementation.
@_spi(FirebaseCoreInternal)
public enum FirebaseLogger {
  /// Subsystem identifier for OSLog.
  static let subsystem = "com.google.firebase"

  /// Standard service tags.
  @_spi(FirebaseCoreInternal)
  public static let coreService = "[FirebaseCore]"
  @_spi(FirebaseCoreInternal)
  public static let analyticsService = "[FirebaseAnalytics]"
  @_spi(FirebaseCoreInternal)
  public static let crashService = "[FirebaseCrash]"
  @_spi(FirebaseCoreInternal)
  public static let remoteConfigService = "[FirebaseRemoteConfig]"

  /// Launch arguments controlling persisted debug mode.
  static let disableDebugModeArgument = "-FIRDebugDisabled"
  static let enableDebugModeArgument = "-FIRDebugEnabled"

  /// UserDefaults key for persisted debug mode.
  static let persistedDebugModeKey = "/google/firebase/debug_mode"

  private static let stateLock = UnfairLock<Void>(())
  private nonisolated(unsafe) static var isInitialized = false
  private nonisolated(unsafe) static var userDefaults: UserDefaults?
  private nonisolated(unsafe) static var analyticsDebugMode = false

  #if !(canImport(GoogleUtilities_Logger) || canImport(GoogleUtilities))
    private nonisolated(unsafe) static var fallbackLoggerLevel: FirebaseLoggerLevel = .notice
    private nonisolated(unsafe) static var fallbackDebugMode = false
  #endif

  #if DEBUG
    private static let testOverridesLock = UnfairLock<Void>(())
    private nonisolated(unsafe) static var launchArgumentsForTesting: [String]?
    private nonisolated(unsafe) static var logHandlerForTesting:
      ((FirebaseLoggerLevel, String, String, String) -> Void)?
  #endif

  static func initializeIfNeeded() {
    stateLock.withLock { _ in
      if isInitialized {
        return
      }
      isInitialized = true

      #if canImport(GoogleUtilities_Logger) || canImport(GoogleUtilities)
        GULLoggerRegisterVersion(firebaseVersion)
      #endif

      var arguments = ProcessInfo.processInfo.arguments
      #if DEBUG
        let overrideArgs: [String]? = testOverridesLock.withLock { _ in
          launchArgumentsForTesting
        }
        if let overrideArgs {
          arguments = overrideArgs
        }
      #endif

      if userDefaults == nil {
        userDefaults = UserDefaults.standard
      }

      var forceDebugMode = false
      let debugMode = userDefaults?.bool(forKey: persistedDebugModeKey) ?? false
      if arguments.contains(disableDebugModeArgument) {
        userDefaults?.removeObject(forKey: persistedDebugModeKey)
      } else if arguments.contains(enableDebugModeArgument) || debugMode {
        userDefaults?.set(true, forKey: persistedDebugModeKey)
        forceDebugMode = true
      }

      #if canImport(GoogleUtilities_Logger) || canImport(GoogleUtilities)
        GULLoggerInitialize()
        if forceDebugMode {
          GULLoggerForceDebug()
        }
      #else
        fallbackLoggerLevel = forceDebugMode ? .debug : .notice
        fallbackDebugMode = forceDebugMode
      #endif
    }
  }

  /// Gets the current logging level.
  @_spi(FirebaseCoreInternal)
  public static var level: FirebaseLoggerLevel {
    initializeIfNeeded()
    #if canImport(GoogleUtilities_Logger) || canImport(GoogleUtilities)
      let raw = GULGetLoggerLevel().rawValue
      return FirebaseLoggerLevel(rawValue: raw) ?? .notice
    #else
      return stateLock.withLock { _ in fallbackLoggerLevel }
    #endif
  }

  /// Changes the default logging level of `.notice` to a user-specified level.
  @_spi(FirebaseCoreInternal)
  public static func setLevel(_ loggerLevel: FirebaseLoggerLevel) {
    initializeIfNeeded()
    #if canImport(GoogleUtilities_Logger) || canImport(GoogleUtilities)
      if let gulLevel = GoogleLoggerLevel(rawValue: loggerLevel.rawValue) {
        GULSetLoggerLevel(gulLevel)
      }
    #else
      stateLock.withLock { _ in
        fallbackLoggerLevel = loggerLevel
      }
    #endif
  }

  /// Enables or disables Analytics debug mode.
  @_spi(FirebaseCoreInternal)
  public static func setAnalyticsDebugMode(_ enabled: Bool) {
    stateLock.withLock { _ in
      analyticsDebugMode = enabled
    }
  }

  /// Checks whether a message at `loggerLevel` should be logged under the current settings.
  @_spi(FirebaseCoreInternal)
  public static func isLoggable(_ loggerLevel: FirebaseLoggerLevel,
                                analyticsComponent: Bool = false) -> Bool {
    initializeIfNeeded()
    let analyticsDebug: Bool = stateLock.withLock { _ in analyticsDebugMode }
    if analyticsDebug && analyticsComponent {
      return true
    }
    #if canImport(GoogleUtilities_Logger) || canImport(GoogleUtilities)
      guard let gulLevel = GoogleLoggerLevel(rawValue: loggerLevel.rawValue) else {
        return false
      }
      return GULIsLoggableLevel(gulLevel)
    #else
      return stateLock.withLock { _ in
        fallbackDebugMode || loggerLevel.rawValue <= fallbackLoggerLevel.rawValue
      }
    #endif
  }

  /// Logs a formatted message at a given log level.
  @_spi(FirebaseCoreInternal)
  public static func log(level: FirebaseLoggerLevel,
                         service: String,
                         code: String,
                         message: String) {
    initializeIfNeeded()
    let isAnalytics = service == analyticsService
    let analyticsDebug: Bool = stateLock.withLock { _ in analyticsDebugMode }
    let forceLog = analyticsDebug && isAnalytics

    #if DEBUG
      let handler: ((FirebaseLoggerLevel, String, String, String) -> Void)? =
        testOverridesLock.withLock { _ in
          logHandlerForTesting
        }
      if let handler, isLoggable(level, analyticsComponent: isAnalytics) {
        handler(level, service, code, message)
      }
    #endif

    #if canImport(GoogleUtilities_Logger) || canImport(GoogleUtilities)
      guard let gulLevel = GoogleLoggerLevel(rawValue: level.rawValue) else {
        return
      }
      // Pass "%@" with the pre-formatted message so literal "%" characters in `message` are never
      // interpreted as format specifiers by `GULOSLogBasic`.
      withVaList([message as NSString]) { args in
        GULOSLogBasic(gulLevel, subsystem, service, forceLog, code, "%@", args)
      }
    #else
      if isLoggable(level, analyticsComponent: isAnalytics) {
        fputs("\(firebaseVersion) - \(service)[\(code)] \(message)\n", stderr)
      }
    #endif
  }

  #if DEBUG
    /// Resets the logger to its initial state and clears the persisted debug mode key in the
    /// previous user defaults (mirrors legacy `FIRResetLogger`).
    static func resetLegacy() {
      stateLock.withLock { _ in
        isInitialized = false
        userDefaults?.removeObject(forKey: persistedDebugModeKey)
        userDefaults = nil
      }
      resetGULLogger(drainQueue: false)
    }

    /// Sets the `UserDefaults` instance used by the logger (mirrors legacy
    /// `FIRSetLoggerUserDefaults`).
    static func setUserDefaultsLegacy(_ defaults: UserDefaults?) {
      stateLock.withLock { _ in
        userDefaults = defaults
      }
    }

    /// Drains pending log writes and resets the logger with test `userDefaults` and
    /// `launchArguments`.
    static func resetForTesting(userDefaults newDefaults: UserDefaults?,
                                launchArguments: [String]?) {
      resetGULLogger(drainQueue: true)
      testOverridesLock.withLock { _ in
        launchArgumentsForTesting = launchArguments
      }
      stateLock.withLock { _ in
        userDefaults = newDefaults
        analyticsDebugMode = false
        isInitialized = false
      }
    }

    /// Installs or clears the test log handler.
    static func setLogHandlerForTesting(_ handler: (
      (FirebaseLoggerLevel, String, String, String) -> Void
    )?) {
      testOverridesLock.withLock { _ in
        logHandlerForTesting = handler
      }
    }

    private static func resetGULLogger(drainQueue: Bool) {
      #if canImport(Darwin) && (canImport(GoogleUtilities_Logger) || canImport(GoogleUtilities))
        typealias GULGetClientQueueFn = @convention(c) () -> Unmanaged<DispatchQueue>?
        typealias GULResetLoggerFn = @convention(c) () -> Void

        // RTLD_DEFAULT is (void *)-2 on Darwin.
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        if drainQueue, let sym = dlsym(rtldDefault, "getGULClientQueue") {
          let getQueue = unsafeBitCast(sym, to: GULGetClientQueueFn.self)
          if let queue = getQueue()?.takeUnretainedValue() {
            queue.sync {}
          }
        }
        if let sym = dlsym(rtldDefault, "GULResetLogger") {
          let resetFn = unsafeBitCast(sym, to: GULResetLoggerFn.self)
          resetFn()
        }
      #elseif !(canImport(GoogleUtilities_Logger) || canImport(GoogleUtilities))
        stateLock.withLock { _ in
          fallbackLoggerLevel = .notice
          fallbackDebugMode = false
        }
      #endif
    }
  #endif
}

// MARK: - Objective-C & C runtime entry points

#if _runtime(_ObjC)
  // Objective-C `BOOL` is `signed char` (`ObjCBool`) on x86_64 macOS / Mac Catalyst and `bool`
  // (`Bool`) on all other Apple targets. Matching the exact C type in `@_cdecl` signatures keeps
  // ABI parity and avoids SILFunction type mismatches on Xcode 26.2 when Swift callers also import
  // `FirebaseCoreExtension/FIRLogger.h`.
  #if arch(x86_64) && (os(macOS) || targetEnvironment(macCatalyst))
    @usableFromInline
    typealias _FIRLoggerCBool = ObjCBool

    @inline(__always)
    private func _fromCLoggerBool(_ value: _FIRLoggerCBool) -> Bool {
      value.boolValue
    }

    @inline(__always)
    private func _toCLoggerBool(_ value: Bool) -> _FIRLoggerCBool {
      ObjCBool(value)
    }
  #else
    @usableFromInline
    typealias _FIRLoggerCBool = Bool

    @inline(__always)
    private func _fromCLoggerBool(_ value: _FIRLoggerCBool) -> Bool {
      value
    }

    @inline(__always)
    private func _toCLoggerBool(_ value: Bool) -> _FIRLoggerCBool {
      value
    }
  #endif

  extension _FirebaseCoreObjCImpl {
    /// Internal bridge called by `FirebaseCoreExtension/FIRLogger.m` (and transitional ObjC files)
    /// to forward formatted log messages into the Swift logger core.
    @usableFromInline
    @objc(FIRLoggerCore)
    final class _FirebaseLoggerCore: NSObject {
      @objc(logWithLevel:service:code:message:)
      class func log(level rawLevel: Int,
                     service: String?,
                     code: String?,
                     message: String?) {
        guard let level = FirebaseLoggerLevel(rawValue: rawLevel) else {
          return
        }
        FirebaseLogger.log(
          level: level,
          service: service ?? "",
          code: code ?? "",
          message: message ?? ""
        )
      }

      @objc(isLoggableLevel:analyticsComponent:)
      class func isLoggable(level rawLevel: Int,
                            analyticsComponent: Bool) -> Bool {
        guard let level = FirebaseLoggerLevel(rawValue: rawLevel) else {
          return false
        }
        return FirebaseLogger.isLoggable(level, analyticsComponent: analyticsComponent)
      }
    }
  }

  @usableFromInline
  @_cdecl("FIRLoggerInitialize")
  func _FIRLoggerInitialize() {
    FirebaseLogger.initializeIfNeeded()
  }

  @usableFromInline
  @_cdecl("FIRSetAnalyticsDebugMode")
  func _FIRSetAnalyticsDebugMode(_ analyticsDebugMode: _FIRLoggerCBool) {
    FirebaseLogger.setAnalyticsDebugMode(_fromCLoggerBool(analyticsDebugMode))
  }

  @usableFromInline
  @_cdecl("FIRGetLoggerLevel")
  func _FIRGetLoggerLevel() -> FirebaseLoggerLevel {
    return FirebaseLogger.level
  }

  @usableFromInline
  @_cdecl("FIRSetLoggerLevel")
  func _FIRSetLoggerLevel(_ loggerLevel: FirebaseLoggerLevel) {
    if let level = FirebaseLoggerLevel(rawValue: loggerLevel.rawValue) {
      FirebaseLogger.setLevel(level)
    }
  }

  @usableFromInline
  @_cdecl("FIRSetLoggerLevelNotice")
  func _FIRSetLoggerLevelNotice() {
    FirebaseLogger.setLevel(.notice)
  }

  @usableFromInline
  @_cdecl("FIRSetLoggerLevelWarning")
  func _FIRSetLoggerLevelWarning() {
    FirebaseLogger.setLevel(.warning)
  }

  @usableFromInline
  @_cdecl("FIRSetLoggerLevelError")
  func _FIRSetLoggerLevelError() {
    FirebaseLogger.setLevel(.error)
  }

  @usableFromInline
  @_cdecl("FIRSetLoggerLevelDebug")
  func _FIRSetLoggerLevelDebug() {
    FirebaseLogger.setLevel(.debug)
  }

  @usableFromInline
  @_cdecl("FIRIsLoggableLevel")
  func _FIRIsLoggableLevel(_ loggerLevel: FirebaseLoggerLevel,
                           _ analyticsComponent: _FIRLoggerCBool) -> _FIRLoggerCBool {
    guard let level = FirebaseLoggerLevel(rawValue: loggerLevel.rawValue) else {
      return _toCLoggerBool(false)
    }
    return _toCLoggerBool(
      FirebaseLogger.isLoggable(level, analyticsComponent: _fromCLoggerBool(analyticsComponent))
    )
  }

  @usableFromInline
  @_cdecl("FIRIsLoggableLevelNotice")
  func _FIRIsLoggableLevelNotice() -> _FIRLoggerCBool {
    return _toCLoggerBool(FirebaseLogger.isLoggable(.notice, analyticsComponent: false))
  }

  @usableFromInline
  @_cdecl("FIRIsLoggableLevelWarning")
  func _FIRIsLoggableLevelWarning() -> _FIRLoggerCBool {
    return _toCLoggerBool(FirebaseLogger.isLoggable(.warning, analyticsComponent: false))
  }

  @usableFromInline
  @_cdecl("FIRIsLoggableLevelError")
  func _FIRIsLoggableLevelError() -> _FIRLoggerCBool {
    return _toCLoggerBool(FirebaseLogger.isLoggable(.error, analyticsComponent: false))
  }

  @usableFromInline
  @_cdecl("FIRIsLoggableLevelDebug")
  func _FIRIsLoggableLevelDebug() -> _FIRLoggerCBool {
    return _toCLoggerBool(FirebaseLogger.isLoggable(.debug, analyticsComponent: false))
  }

  #if DEBUG
    @usableFromInline
    @_cdecl("FIRResetLogger")
    func _FIRResetLogger() {
      FirebaseLogger.resetLegacy()
    }

    @usableFromInline
    @_cdecl("FIRSetLoggerUserDefaults")
    func _FIRSetLoggerUserDefaults(_ defaults: UserDefaults?) {
      FirebaseLogger.setUserDefaultsLegacy(defaults)
    }
  #endif
#endif
