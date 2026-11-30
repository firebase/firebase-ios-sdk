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

#if canImport(UIKit) && !os(watchOS)
  import UIKit
#elseif os(macOS)
  import AppKit
#elseif os(watchOS)
  import WatchKit
#endif

#if _runtime(_ObjC)
  /// Private non-`FIR` proxy protocols for pure Objective-C runtime dispatch to optional sibling
  /// SDK classes (`FIRAnalytics` and Swift SDK component classes).
  @objc private protocol _CoreAnalyticsClassProxy: NSObjectProtocol {
    @objc(startWithConfiguration:options:)
    func start(withConfiguration configuration: AnyObject, options: FirebaseOptions)
  }

  @objc private protocol _CoreSwiftLibraryClassProxy: NSObjectProtocol {
    @objc(componentsToRegister)
    func componentsToRegister() -> NSArray?
    @objc(sdkVersion)
    func sdkVersion() -> String?
  }
#endif

/**
 * The entry point of Firebase SDKs.
 *
 * Initialize and configure `FirebaseApp` using `FirebaseApp.configure()`
 * or other customized ways as shown below.
 *
 * The logging system has two modes: default mode and debug mode. In default mode, only logs with
 * log level Notice, Warning and Error will be sent to device. In debug mode, all logs will be sent
 * to device. The log levels that Firebase uses are consistent with the ASL log levels.
 *
 * Enable debug mode by passing the `-FIRDebugEnabled` argument to the application. You can add this
 * argument in the application's Xcode scheme. When debug mode is enabled via `-FIRDebugEnabled`,
 * further executions of the application will also be in debug mode. In order to return to default
 * mode, you must explicitly disable the debug mode with the application argument
 * `-FIRDebugDisabled`.
 *
 * It is also possible to change the default logging level in code by calling
 * `FirebaseConfiguration.shared.setLoggerLevel(_:)` with the desired level.
 */
#if _runtime(_ObjC)
  @objc(FIRApp)
#endif
open class FirebaseApp: NSObject {
  /// The URL to download plist files.
  private static let plistURL = "https://console.firebase.google.com/"

  /// Guards `allAppsStorage` and `defaultAppStorage`.
  ///
  /// It's held only while reading or writing that storage, never while calling into Analytics,
  /// other SDKs' components, notification observers or other code FirebaseCore doesn't control.
  /// So that code can wait on threads that read the apps (`+[FIRApp defaultApp]` took no lock in
  /// the Objective-C implementation), and an Objective-C exception it raises can't leave the lock
  /// held: unlike `@synchronized`, Swift frames don't release locks when an exception unwinds
  /// through them. Recursive in case releasing an app while the lock is held runs code that reads
  /// the apps.
  private static let appsLock = NSRecursiveLock()
  private nonisolated(unsafe) static var allAppsStorage: [String: FirebaseApp]?
  private nonisolated(unsafe) static var defaultAppStorage: FirebaseApp?

  private static let applicationNameAllowedCharacters: CharacterSet = {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-_")
    return allowed
  }()

  private static let libraryDisallowedCharacters: CharacterSet = {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-_.")
    return allowed.inverted
  }()

  // Pre-cache the locale and calendar to prevent a race condition with C++ dependencies
  // that temporarily mutate the global POSIX C locale during initialization.
  // See https://github.com/firebase/firebase-ios-sdk/issues/16542
  private static let localeCacheOnce: Void = {
    _ = Locale.current
    _ = Calendar.current
    _ = Calendar.autoupdatingCurrent
  }()

  private static let userAgentInstance: FirebaseUserAgent = {
    let agent = FirebaseUserAgent()
    agent.setValue(firebaseVersion, forComponent: "fire-ios")
    return agent
  }()

  private static let cachedPlistDataCollectionFlag: NSNumber? = {
    guard let plistValue = Bundle.main.object(
      forInfoDictionaryKey: FirebaseCoreConstants.globalAppDataCollectionEnabledPlistKey
    ) as? NSNumber else {
      return nil
    }
    return plistValue
  }()

  #if _runtime(_ObjC)
    private static let registerSwiftComponentsOnce: Void = {
      FirebaseApp.registerSwiftComponents()
    }()
  #endif

  #if DEBUG
    /// Guards the test overrides below. A dedicated lock so reading them never waits on
    /// `configure`.
    private static let testOverridesLock = UnfairLock<Void>(())
    private nonisolated(unsafe) static var userDefaultsForTesting: UserDefaults?
    private nonisolated(unsafe) static var infoDictionaryForTesting: NSDictionary?
    #if _runtime(_ObjC)
      private nonisolated(unsafe) static var heartbeatLoggerFactoryForTesting:
        ((String) -> HeartbeatLogger)?
    #endif
  #endif

  private let _name: String
  private let _options: FirebaseOptions
  private let _isDefaultApp: Bool
  private var _container: FirebaseComponentContainer
  #if _runtime(_ObjC)
    private let _heartbeatLogger: HeartbeatLogger
  #endif
  #if DEBUG
    private let dataCollectionLogLock = UnfairLock<Bool>(false)
  #endif

  // MARK: - Configuring

  /**
   * Configures a default Firebase app. Raises an exception if any configuration step fails. The
   * default app is named "__FIRAPP_DEFAULT". This method should be called after the app is launched
   * and before using Firebase services. This method should be called from the main thread and
   * contains synchronous file I/O (reading GoogleService-Info.plist from disk).
   */
  #if _runtime(_ObjC)
    @objc(configure)
  #endif
  open dynamic class func configure() {
    guard let options = FirebaseOptions.defaultOptions() else {
      #if DEBUG
        findMisnamedGoogleServiceInfoPlist()
      #endif
      raiseCoreException(
        name: FirebaseCoreConstants.errorDomain,
        reason: "`FirebaseApp.configure()` could not find a valid GoogleService-Info.plist in " +
          "your project. Please download one from \(plistURL)."
      )
    }
    configure(options: options)
  }

  /**
   * Configures the default Firebase app with the provided options. The default app is named
   * "__FIRAPP_DEFAULT". Raises an exception if any configuration step fails. This method should be
   * called from the main thread.
   *
   * @param options The Firebase application options used to configure the service.
   */
  #if _runtime(_ObjC)
    @objc(configureWithOptions:)
  #endif
  open dynamic class func configure(options: FirebaseOptions) {
    if unsafeBitCast(options, to: Int.self) == 0 {
      raiseCoreException(
        name: FirebaseCoreConstants.errorDomain,
        reason: "Options is nil. Please pass a valid options."
      )
    }
    configure(name: FirebaseCoreConstants.defaultAppName, options: options)
  }

  /**
   * Configures a Firebase app with the given name and options. Raises an exception if any
   * configuration step fails. This method should be called from the main thread.
   *
   * @param name The application's name given by the developer. The name should should only contain
   *             Letters, Numbers and Underscore.
   * @param options The Firebase application options used to configure the services.
   */
  #if _runtime(_ObjC)
    @objc(configureWithName:options:)
  #endif
  open dynamic class func configure(name: String, options: FirebaseOptions) {
    if unsafeBitCast(options, to: Int.self) == 0 {
      raiseCoreException(
        name: FirebaseCoreConstants.errorDomain,
        reason: "Neither name nor options can be nil."
      )
    }

    _ = localeCacheOnce

    if name.isEmpty {
      raiseCoreException(
        name: FirebaseCoreConstants.errorDomain,
        reason: "Name cannot be empty."
      )
    }

    let isDefault = (name == FirebaseCoreConstants.defaultAppName)
    if !isDefault {
      let nameCharacters = CharacterSet(charactersIn: name)
      if !applicationNameAllowedCharacters.isSuperset(of: nameCharacters) {
        raiseCoreException(
          name: FirebaseCoreConstants.errorDomain,
          reason: "App name can only contain alphanumeric, hyphen (-), and underscore (_) " +
            "characters"
        )
      }
    }

    #if _runtime(_ObjC)
      // Default instantiation: make sure we populate with Swift SDKs that can't register in time.
      _ = registerSwiftComponentsOnce
    #endif

    if let existingApp = registeredApp(named: name, isDefault: isDefault) {
      appWasConfiguredTwice(existingApp, usingOptions: options)
      return
    }

    if isDefault {
      FirebaseLogger.log(
        level: .debug,
        service: FirebaseLogger.coreService,
        code: "I-COR000001",
        message: "Configuring the default app."
      )
    } else {
      FirebaseLogger.log(
        level: .debug,
        service: FirebaseLogger.coreService,
        code: "I-COR000002",
        message: "Configuring app named \(name)"
      )
    }

    // Creating the app's component container calls every registered library's
    // `componentsToRegister`, so create and validate the app before taking `appsLock`.
    let app = FirebaseApp(_instanceWithName: name, options: options)
    app.checkExpectedBundleID()
    if !app.isAppIDValidValue() {
      raiseCoreException(
        name: FirebaseCoreConstants.errorDomain,
        reason: "Configuration fails. It may be caused by an invalid GOOGLE_APP_ID in " +
          "GoogleService-Info.plist or set in the customized options."
      )
    }

    // Check and register atomically: when several threads configure the same name, exactly one
    // succeeds and the others are handled as a duplicate `configure`, as on a single thread.
    if let existingApp = register(app) {
      appWasConfiguredTwice(existingApp, usingOptions: options)
      return
    }

    // The app is registered, so other SDKs are now ready to be instantiated. These calls run code
    // FirebaseCore doesn't control, so they must run without `appsLock` held.
    app.startAnalyticsIfNeeded()
    app.subscribeForAppDidBecomeActiveNotifications()
    #if _runtime(_ObjC)
      app._container.instantiateEagerComponents()
    #endif
    sendNotificationsToSDKs(app)
  }

  /// Returns the registered app with the given name, or the default app if `isDefault` is true.
  private class func registeredApp(named name: String, isDefault: Bool) -> FirebaseApp? {
    appsLock.lock()
    let app = isDefault ? defaultAppStorage : allAppsStorage?[name]
    appsLock.unlock()
    return app
  }

  /// Registers `app`, unless an app with the same name is already registered. Returns that
  /// existing app in that case, and `nil` if `app` was registered.
  private class func register(_ app: FirebaseApp) -> FirebaseApp? {
    appsLock.lock()
    let existingApp = app._isDefaultApp ? defaultAppStorage : allAppsStorage?[app._name]
    if existingApp == nil {
      if app._isDefaultApp {
        defaultAppStorage = app
      }
      if allAppsStorage == nil {
        allAppsStorage = [:]
      }
      allAppsStorage?[app._name] = app
    }
    appsLock.unlock()
    return existingApp
  }

  /// Unregisters the app with the given name. Returns the removed app, or `nil` if no app with
  /// that name was registered. The removed app is released by the caller, after `appsLock` has
  /// been unlocked.
  private class func unregisterApp(named name: String) -> FirebaseApp? {
    appsLock.lock()
    let removedApp = allAppsStorage?.removeValue(forKey: name)
    if removedApp != nil, name == FirebaseCoreConstants.defaultAppName {
      defaultAppStorage = nil
    }
    appsLock.unlock()
    return removedApp
  }

  /// Called when `configure` has been called multiple times for the same app. This can either
  /// raise an exception (most cases) or ignore the duplicate configuration in situations where
  /// it's allowed like an app extension.
  private class func appWasConfiguredTwice(_ app: FirebaseApp,
                                           usingOptions options: FirebaseOptions) {
    // Only extensions should potentially be able to call `configure` more than once.
    if !BundleUtil.isAppExtension() {
      if app._isDefaultApp {
        raiseCoreException(
          name: FirebaseCoreConstants.errorDomain,
          reason: "Default app has already been configured."
        )
      } else {
        raiseCoreException(
          name: FirebaseCoreConstants.errorDomain,
          reason: "App named \(app.name) has already been configured."
        )
      }
    }

    // In an extension, the entry point could be called multiple times. As long as the options are
    // identical we should allow multiple `configure` calls.
    if options.isEqual(app.options) {
      FirebaseLogger.log(
        level: .debug,
        service: FirebaseLogger.coreService,
        code: "I-COR000035",
        message: "Ignoring second `configure` call in an extension."
      )
      return
    } else {
      raiseCoreException(
        name: FirebaseCoreConstants.errorDomain,
        reason: "App named \(app.name) has already been configured."
      )
    }
  }

  // MARK: - Finding apps

  /**
   * Returns the default app, or `nil` if the default app does not exist.
   */
  #if _runtime(_ObjC)
    @objc(defaultApp)
  #endif
  @discardableResult
  open dynamic class func app() -> FirebaseApp? {
    if let app = registeredApp(named: FirebaseCoreConstants.defaultAppName, isDefault: true) {
      return app
    }
    FirebaseLogger.log(
      level: .error,
      service: FirebaseLogger.coreService,
      code: "I-COR000003",
      message: "The default Firebase app has not yet been configured. Add " +
        "`FirebaseApp.configure()` to your application initialization. This can be done in " +
        "the App Delegate's `application(_:didFinishLaunchingWithOptions:)` (or the `@main` " +
        "struct's initializer in SwiftUI). Read more: " +
        "https://firebase.google.com/docs/ios/setup#initialize_firebase_in_your_app"
    )
    return nil
  }

  /**
   * Returns a previously created `FirebaseApp` instance with the given name, or `nil` if no such
   * app exists. This method is thread safe.
   */
  #if _runtime(_ObjC)
    @objc(appNamed:)
  #endif
  @discardableResult
  open dynamic class func app(name: String) -> FirebaseApp? {
    if let app = registeredApp(named: name, isDefault: false) {
      return app
    }
    FirebaseLogger.log(
      level: .error,
      service: FirebaseLogger.coreService,
      code: "I-COR000004",
      message: "App with name \(name) does not exist."
    )
    return nil
  }

  /**
   * Returns the set of all extant `FirebaseApp` instances, or `nil` if there are no `FirebaseApp`
   * instances. This method is thread safe.
   */
  #if _runtime(_ObjC)
    @objc(allApps)
  #endif
  open dynamic class var allApps: [String: FirebaseApp]? {
    appsLock.lock()
    let snapshot = allAppsStorage
    appsLock.unlock()
    if snapshot == nil {
      FirebaseLogger.log(
        level: .error,
        service: FirebaseLogger.coreService,
        code: "I-COR000005",
        message: "No app has been configured yet."
      )
    }
    return snapshot
  }

  #if _runtime(_ObjC)
    /** Returns the current version of Firebase. */
    @available(swift, obsoleted: 1)
    @objc(firebaseVersion)
    public dynamic class var _firebaseVersion: String {
      return firebaseVersion
    }
  #endif

  // MARK: - Initializers & lifecycle

  /**
   * `FirebaseApp` instances should not be initialized directly. Call `FirebaseApp.configure()`,
   * `FirebaseApp.configure(options:)`, or `FirebaseApp.configure(name:options:)` directly.
   */
  @available(*, unavailable)
  override public init() {
    fatalError(
      "FirebaseApp instances should not be initialized directly. Call FirebaseApp.configure()."
    )
  }

  #if _runtime(_ObjC)
    @objc(initInstanceWithName:options:)
  #endif
  private init(_instanceWithName name: String, options: FirebaseOptions) {
    _name = name
    let copiedOptions = (options.copy() as? FirebaseOptions) ?? options
    copiedOptions._isEditingLocked = true
    _options = copiedOptions
    let isDefault = (name == FirebaseCoreConstants.defaultAppName)
    _isDefaultApp = isDefault
    #if _runtime(_ObjC)
      _heartbeatLogger = Self.makeHeartbeatLogger(appID: copiedOptions.googleAppID)
      _container = FirebaseComponentContainer(isDefaultApp: isDefault)
      super.init()
      _container = FirebaseComponentContainer(app: self)
    #else
      _container = FirebaseComponentContainer(isDefaultApp: isDefault)
      super.init()
    #endif
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  // MARK: - Deleting apps

  /**
   * Cleans up the current `FirebaseApp`, freeing associated data and returning its name to the pool
   * for future use. This method is thread safe.
   */
  #if _runtime(_ObjC)
    @objc(deleteApp:)
  #endif
  open dynamic func delete(_ completion: @escaping @Sendable (Bool) -> Void) {
    let appName = name
    // Like the Objective-C implementation, look the app up by name, and tear down its container
    // while it can still be found. Run the teardown, which calls `appWillBeDeleted:` on component
    // instances, and the notification without `appsLock` held.
    if Self.registeredApp(named: appName, isDefault: false) != nil {
      FirebaseLogger.log(
        level: .debug,
        service: FirebaseLogger.coreService,
        code: "I-COR000006",
        message: "Deleting app named \(appName)"
      )

      #if _runtime(_ObjC)
        // Remove all registered libraries from the container to avoid creating new instances.
        _container.removeAllComponents()
        // Remove all cached instances from the container before deleting the app.
        _container.removeAllCachedInstances()
      #endif

      // Another thread may have deleted the app meanwhile, in which case this call fails.
      if Self.unregisterApp(named: appName) != nil {
        clearDataCollectionSwitchFromUserDefaults()
        let appInfoDict: [String: Any] = [FirebaseCoreConstants.appNameKey: appName]
        NotificationCenter.default.post(
          name: FirebaseCoreConstants.appDeleteNotification,
          object: type(of: self),
          userInfo: appInfoDict
        )
        completion(true)
        return
      }
    }
    FirebaseLogger.log(
      level: .error,
      service: FirebaseLogger.coreService,
      code: "I-COR000007",
      message: "App does not exist."
    )
    completion(false)
  }

  /**
   * Cleans up the current `FirebaseApp`, freeing associated data and returning its name to the pool
   * for future use. This method is thread safe.
   */
  #if _runtime(_ObjC)
    @nonobjc
  #endif
  @discardableResult
  open func delete() async -> Bool {
    return await withCheckedContinuation { continuation in
      delete { success in
        continuation.resume(returning: success)
      }
    }
  }

  // MARK: - Public properties

  /**
   * Gets the name of this app.
   */
  #if _runtime(_ObjC)
    @objc(name)
  #endif
  open dynamic var name: String {
    return _name
  }

  /**
   * Gets a copy of the options for this app. These are non-modifiable.
   */
  #if _runtime(_ObjC)
    @objc(options)
  #endif
  open dynamic var options: FirebaseOptions {
    return (_options.copy() as? FirebaseOptions) ?? _options
  }

  /**
   * Gets or sets whether automatic data collection is enabled for all products. Defaults to `true`
   * unless `FirebaseDataCollectionDefaultEnabled` is set to `NO` in your app's Info.plist. This
   * value is persisted across runs of the app so that it can be set once when users have consented
   * to collection.
   */
  #if _runtime(_ObjC)
    @objc(dataCollectionDefaultEnabled)
  #endif
  open dynamic var isDataCollectionDefaultEnabled: Bool {
    @objc(isDataCollectionDefaultEnabled) get {
      // Check if it's been manually set before in code, and use that as the higher priority value.
      if let defaultsFlag = Self.readDataCollectionSwitchFromUserDefaults(for: self) {
        #if DEBUG
          let shouldLog = dataCollectionLogLock.withLock { alreadyLogged -> Bool in
            if !alreadyLogged {
              alreadyLogged = true
              return true
            }
            return false
          }
          if shouldLog {
            FirebaseLogger.log(
              level: .debug,
              service: FirebaseLogger.coreService,
              code: "I-COR000031",
              message: "Data Collection flag is \(defaultsFlag ? "enabled" : "disabled") in " +
                "user defaults."
            )
          }
        #endif
        return defaultsFlag
      }

      // Read the Info.plist to see if the flag is set. If it's not set, it should default to
      // `true`.
      if let plistFlag = Self.readDataCollectionSwitchFromPlist() {
        #if DEBUG
          let shouldLog = dataCollectionLogLock.withLock { alreadyLogged -> Bool in
            if !alreadyLogged {
              alreadyLogged = true
              return true
            }
            return false
          }
          if shouldLog {
            FirebaseLogger.log(
              level: .debug,
              service: FirebaseLogger.coreService,
              code: "I-COR000032",
              message: "Data Collection flag is \(plistFlag ? "enabled" : "disabled") in plist."
            )
          }
        #endif
        return plistFlag
      }

      #if DEBUG
        let shouldLog = dataCollectionLogLock.withLock { alreadyLogged -> Bool in
          if !alreadyLogged {
            alreadyLogged = true
            return true
          }
          return false
        }
        if shouldLog {
          FirebaseLogger.log(
            level: .debug,
            service: FirebaseLogger.coreService,
            code: "I-COR000033",
            message: "Data Collection flag is not set."
          )
        }
      #endif
      return true
    }

    @objc(setDataCollectionDefaultEnabled:) set {
      #if DEBUG
        FirebaseLogger.log(
          level: .debug,
          service: FirebaseLogger.coreService,
          code: "I-COR000034",
          message: "Explicitly \(newValue ? "enabled" : "disabled") data collection flag."
        )
        dataCollectionLogLock.withLock { alreadyLogged in
          alreadyLogged = true
        }
      #endif

      let key = Self.dataCollectionDefaultsKey(forAppName: name)
      Self.currentUserDefaults().set(newValue, forKey: key)

      // Core also controls the FirebaseAnalytics flag, so check if the Analytics flags are set
      // within FirebaseOptions and change the Analytics value if necessary. Analytics only works
      // with the default app, so return if this isn't the default app.
      guard _isDefaultApp else {
        return
      }

      // Check if the Analytics flag is explicitly set. If so, no further actions are necessary.
      if options.isAnalyticsCollectionExplicitlySetValue {
        return
      }

      // The Analytics flag has not been explicitly set, so update with the value being set.
      AnalyticsConfiguration.sharedInstance().setAnalyticsCollectionEnabled(
        newValue,
        persistSetting: false
      )
    }
  }

  // MARK: - Internal Swift API

  static func _isDefaultAppConfigured() -> Bool {
    return registeredApp(named: FirebaseCoreConstants.defaultAppName, isDefault: true) != nil
  }

  static func _firebaseUserAgent() -> String {
    return userAgentInstance.firebaseUserAgent()
  }

  static func _resetApps() {
    appsLock.lock()
    let removedApps = allAppsStorage
    let removedDefaultApp = defaultAppStorage
    defaultAppStorage = nil
    allAppsStorage = nil
    appsLock.unlock()
    // Release the apps, which can run arbitrary deinitializers, after unlocking.
    withExtendedLifetime((removedApps, removedDefaultApp)) {}
    userAgentInstance.reset()
  }

  static func _registerLibrary(_ name: String, withVersion version: String) {
    if name.rangeOfCharacter(from: libraryDisallowedCharacters) == nil &&
      version.rangeOfCharacter(from: libraryDisallowedCharacters) == nil {
      userAgentInstance.setValue(version, forComponent: name)
    } else {
      FirebaseLogger.log(
        level: .error,
        service: FirebaseLogger.coreService,
        code: "I-COR000027",
        message: "The library name (\(name)) or version number (\(version)) contain invalid " +
          "characters. Only alphanumeric, dash, underscore and period characters are allowed."
      )
    }
  }

  // MARK: - Private helpers

  private static func dataCollectionDefaultsKey(forAppName appName: String) -> String {
    return "/google/firebase/global_data_collection_enabled:\(appName)"
  }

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

  #if _runtime(_ObjC)
    private static func makeHeartbeatLogger(appID: String) -> HeartbeatLogger {
      #if DEBUG
        let factory: ((String) -> HeartbeatLogger)? = testOverridesLock.withLock { _ in
          heartbeatLoggerFactoryForTesting
        }
        if let factory {
          return factory(appID)
        }
      #endif
      return HeartbeatLogger(appID: appID)
    }
  #endif

  private class func sendNotificationsToSDKs(_ app: FirebaseApp) {
    let appInfoDict: [String: Any] = [
      FirebaseCoreConstants.appNameKey: app._name,
      FirebaseCoreConstants.appIsDefaultAppKey: NSNumber(value: app._isDefaultApp),
      FirebaseCoreConstants.googleAppIDKey: app._options.googleAppID,
    ]
    NotificationCenter.default.post(
      name: FirebaseCoreConstants.appReadyToConfigureSDKNotification,
      object: self,
      userInfo: appInfoDict
    )
  }

  private func startAnalyticsIfNeeded() {
    #if _runtime(_ObjC)
      // Initialize Analytics once there are valid options under the default app. Analytics should
      // always initialize first by itself before the other SDKs.
      guard _name == FirebaseCoreConstants.defaultAppName else {
        return
      }
      guard let analyticsClass: AnyClass = NSClassFromString("FIRAnalytics") else {
        return
      }
      let analyticsClassObj: AnyObject = analyticsClass
      let startSelector = #selector(
        _CoreAnalyticsClassProxy.start(withConfiguration:options:)
      )
      guard analyticsClassObj.responds(to: startSelector) else {
        return
      }
      let proxy = unsafeBitCast(analyticsClassObj, to: _CoreAnalyticsClassProxy.self)
      proxy.start(
        withConfiguration: FirebaseConfiguration.shared._analyticsConfiguration,
        options: _options
      )
    #endif
  }

  private func checkExpectedBundleID() {
    let bundles = BundleUtil.relevantBundles()
    guard let expectedBundleID = _options.rawBundleID else {
      return
    }
    #if _runtime(_ObjC)
      let hasPrefix = BundleUtil.hasBundleIdentifierPrefix(
        expectedBundleID,
        inBundles: bundles as NSArray
      )
    #else
      let hasPrefix = BundleUtil.hasBundleIdentifierPrefix(expectedBundleID, inBundles: bundles)
    #endif
    if !hasPrefix {
      FirebaseLogger.log(
        level: .error,
        service: FirebaseLogger.coreService,
        code: "I-COR000008",
        message: "The project's Bundle ID is inconsistent with either the Bundle ID in " +
          "'\(FirebaseCoreConstants.serviceInfoFileName)." +
          "\(FirebaseCoreConstants.serviceInfoFileType)', or the Bundle ID in the options if " +
          "you are using a customized options. To ensure that everything can be configured " +
          "correctly, you may need to make the Bundle IDs consistent. To continue with this " +
          "plist file, you may change your app's bundle identifier to '\(expectedBundleID)'. " +
          "Or you can download a new configuration file that matches your bundle identifier " +
          "from \(Self.plistURL) and replace the current one."
      )
    }
  }

  // MARK: - App ID Validation

  private func isAppIDValidValue() -> Bool {
    let appID = _options.googleAppID
    let isValid = Self.validateAppIDValue(appID)
    if !isValid {
      let expectedBundleID = _options.rawBundleID ?? "(null)"
      FirebaseLogger.log(
        level: .error,
        service: FirebaseLogger.coreService,
        code: "I-COR000009",
        message: "The GOOGLE_APP_ID either in the plist file " +
          "'\(FirebaseCoreConstants.serviceInfoFileName)." +
          "\(FirebaseCoreConstants.serviceInfoFileType)' or the one set in the customized " +
          "options is invalid. If you are using the plist file, use the iOS version of bundle " +
          "identifier to download the file, and do not manually edit the GOOGLE_APP_ID. You may " +
          "change your app's bundle identifier to '\(expectedBundleID)'. Or you can download a " +
          "new configuration file that matches your bundle identifier from \(Self.plistURL) " +
          "and replace the current one."
      )
    }
    return isValid
  }

  private static func validateAppIDValue(_ appID: String?) -> Bool {
    guard let appID, !appID.isEmpty else {
      return false
    }

    let scanner = Scanner(string: appID)
    scanner.charactersToBeSkipped = nil

    guard let appIDVersion = scanner.scanCharacters(from: .decimalDigits),
          !appIDVersion.isEmpty else {
      return false
    }

    guard scanner.scanString(":") != nil else {
      return false
    }

    let knownVersions = ["1"]
    if !knownVersions.contains(appIDVersion) {
      // Permit unknown yet properly formatted app ID versions.
      FirebaseLogger.log(
        level: .info,
        service: FirebaseLogger.coreService,
        code: "I-COR000010",
        message: "Unknown GOOGLE_APP_ID version: \(appIDVersion)"
      )
      return true
    }

    guard validateAppIDFormatValue(appID, withVersion: appIDVersion) else {
      return false
    }

    guard validateBundleIDHashValue(withinAppID: appID, forVersion: appIDVersion) else {
      return false
    }

    return true
  }

  private static func validateAppIDFormatValue(_ appID: String?, withVersion version: String?)
    -> Bool {
    guard let appID, !appID.isEmpty, let version, !version.isEmpty else {
      return false
    }

    let scanner = Scanner(string: appID)
    scanner.charactersToBeSkipped = nil

    // '<version #>:<project number>:ios:<hashed bundle id>'
    guard scanner.scanString(version) != nil else {
      return false
    }
    guard scanner.scanString(":") != nil else {
      return false
    }
    guard scanner.scanInt() != nil else {
      return false
    }
    guard scanner.scanString(":") != nil else {
      return false
    }
    guard let platform = scanner.scanUpToString(":"), platform == "ios" else {
      return false
    }
    guard scanner.scanString(":") != nil else {
      return false
    }
    guard scanner.scanUInt64(representation: .hexadecimal) != nil else {
      return false
    }
    guard scanner.isAtEnd else {
      return false
    }

    return true
  }

  private static func validateBundleIDHashValue(withinAppID appID: String?,
                                                forVersion version: String?) -> Bool {
    guard let appID, !appID.isEmpty, let version, !version.isEmpty else {
      return false
    }
    let components = appID.components(separatedBy: ":")
    guard components.count == 4 else {
      return false
    }
    let suppliedBundleIDHashString = components[3]
    guard !suppliedBundleIDHashString.isEmpty else {
      return false
    }
    let scanner = Scanner(string: suppliedBundleIDHashString)
    guard scanner.scanUInt64(representation: .hexadecimal) != nil else {
      return false
    }
    if version == "1" {
      // The v1 hash algorithm is not permitted on the client so the actual hash cannot be
      // validated.
      return true
    }
    return false
  }

  // MARK: - Reading From Plist & User Defaults

  private func clearDataCollectionSwitchFromUserDefaults() {
    let key = Self.dataCollectionDefaultsKey(forAppName: name)
    Self.currentUserDefaults().removeObject(forKey: key)
  }

  private static func readDataCollectionSwitchFromUserDefaults(for app: FirebaseApp) -> Bool? {
    let key = dataCollectionDefaultsKey(forAppName: app.name)
    let value = currentUserDefaults().object(forKey: key)
    #if _runtime(_ObjC)
      return (value as? NSNumber)?.boolValue
    #else
      if let bool = value as? Bool { return bool }
      return (value as? NSNumber)?.boolValue
    #endif
  }

  private static func readDataCollectionSwitchFromPlist() -> Bool? {
    #if DEBUG
      let override: NSDictionary? = testOverridesLock.withLock { _ in
        infoDictionaryForTesting
      }
      if let override {
        let plistValue = override[FirebaseCoreConstants.globalAppDataCollectionEnabledPlistKey]
        #if _runtime(_ObjC)
          return (plistValue as? NSNumber)?.boolValue
        #else
          if let bool = plistValue as? Bool { return bool }
          return (plistValue as? NSNumber)?.boolValue
        #endif
      }
    #endif
    return cachedPlistDataCollectionFlag?.boolValue
  }

  // MARK: - Swift Components & App Lifecycle

  #if _runtime(_ObjC)
    private static func registerSwiftComponents() {
      let componentsSelector = #selector(_CoreSwiftLibraryClassProxy.componentsToRegister)
      // Dictionary of class names that conform to `FIRLibrary` and their user agents. These should
      // only be SDKs that are written in Swift but still visible to ObjC.
      let swiftComponents: [String: String] = [
        "FIRSessions": "fire-ses",
        "FIRAuthComponent": "fire-auth",
      ]
      for (className, libName) in swiftComponents {
        if let klass: AnyClass = NSClassFromString(className),
           (klass as AnyObject).responds(to: componentsSelector) {
          _objcRegisterInternalLibrary(klass, withName: libName)
        }
      }

      // Swift libraries that don't need component behavior.
      let swiftLibraries: [String: String] = [
        "FIRCombineAuthLibrary": "comb-auth",
        "FIRCombineFirestoreLibrary": "comb-firestore",
        "FIRCombineFunctionsLibrary": "comb-functions",
        "FIRCombineStorageLibrary": "comb-storage",
        "FIRFunctions": "fire-fun",
        "FIRStorage": "fire-str",
        "FIRVertexAIComponent": "fire-vertex",
        "FIRDataConnectComponent": "fire-dc",
      ]
      let sdkVersionSelector = #selector(_CoreSwiftLibraryClassProxy.sdkVersion)
      for (className, libName) in swiftLibraries {
        if let klass: AnyClass = NSClassFromString(className) {
          var version = firebaseVersion
          let classObj: AnyObject = klass
          if classObj.responds(to: sdkVersionSelector) {
            let proxy = unsafeBitCast(classObj, to: _CoreSwiftLibraryClassProxy.self)
            if let sdkVersion = proxy.sdkVersion() {
              version = sdkVersion
            }
          }
          _registerLibrary(libName, withVersion: version)
        }
      }
    }
  #endif

  private func subscribeForAppDidBecomeActiveNotifications() {
    #if _runtime(_ObjC)
      #if canImport(UIKit) && !os(watchOS)
        let notificationName = UIApplication.didBecomeActiveNotification
      #elseif os(macOS)
        let notificationName = NSApplication.didBecomeActiveNotification
      #elseif os(watchOS)
        let notificationName = WKApplication.didBecomeActiveNotification
      #else
        return
      #endif
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(_appDidBecomeActive(_:)),
        name: notificationName,
        object: nil
      )
    #endif
  }

  #if _runtime(_ObjC)
    @objc(appDidBecomeActive:)
    private func _appDidBecomeActive(_ notification: Notification) {
      if isDataCollectionDefaultEnabled {
        // If changing the below line, consult with the Games team to ensure they are not
        // negatively impacted. For more details, see
        // go/firebase-game-sdk-user-agent-register-timing.
        _heartbeatLogger.log()
      }
    }
  #endif

  #if DEBUG
    private static func findMisnamedGoogleServiceInfoPlist() {
      for bundle in Bundle.allBundles {
        // Not recursive: we're looking for misnames, not files hidden in a subdirectory.
        let plistPaths = bundle.paths(forResourcesOfType: "plist", inDirectory: nil)
        for path in plistPaths {
          let contents = NSDictionary(contentsOfFile: path)
          if contents?["PROJECT_ID"] != nil {
            raiseCoreException(
              name: FirebaseCoreConstants.errorDomain,
              reason: "`FirebaseApp.configure()` could not find the default configuration " +
                "plist in your project, but did find one at \(path). Please rename this file to " +
                "GoogleService-Info.plist to use it as the default configuration."
            )
          }
        }
      }
    }
  #endif

  // MARK: - Objective-C internal bridge (kept private to stay out of FirebaseCore-Swift.h)

  #if _runtime(_ObjC)
    @objc(isDefaultApp)
    private dynamic var _objcIsDefaultApp: Bool {
      return _isDefaultApp
    }

    @objc(container)
    private dynamic var _objcContainer: FirebaseComponentContainer {
      get { _container }
      set { _container = newValue }
    }

    @objc(heartbeatLogger)
    private dynamic var _objcHeartbeatLogger: HeartbeatLogger {
      return _heartbeatLogger
    }

    @objc(isDefaultAppConfigured)
    private dynamic class func _objcIsDefaultAppConfigured() -> Bool {
      return _isDefaultAppConfigured()
    }

    @objc(registerLibrary:withVersion:)
    private dynamic class func _objcRegisterLibrary(_ name: String, withVersion version: String) {
      _registerLibrary(name, withVersion: version)
    }

    @objc(registerInternalLibrary:withName:)
    private dynamic class func _objcRegisterInternalLibrary(_ library: AnyClass,
                                                            withName name: String) {
      _objcRegisterInternalLibrary(library, withName: name, withVersion: firebaseVersion)
    }

    @objc(registerInternalLibrary:withName:withVersion:)
    private dynamic class func _objcRegisterInternalLibrary(_ library: AnyClass,
                                                            withName name: String,
                                                            withVersion version: String) {
      // This is called at +load time, keep the work to a minimum.
      let classObj: AnyObject = library
      let conforms = classObj.conforms(to: FirebaseComponentContainer.libraryProtocol)
      let responds = classObj.responds(
        to: #selector(_CoreSwiftLibraryClassProxy.componentsToRegister)
      )
      if !conforms || !responds {
        raiseCoreException(
          name: NSExceptionName.invalidArgumentException.rawValue,
          reason: "Class \(library) attempted to register components, but it does not conform " +
            "to `FIRLibrary` or provide a `componentsToRegister` method."
        )
      }
      FirebaseComponentContainer.registerAsComponentRegistrant(library)
      _registerLibrary(name, withVersion: version)
    }

    @objc(firebaseUserAgent)
    private dynamic class func _objcFirebaseUserAgent() -> String {
      return _firebaseUserAgent()
    }

    @objc(resetApps)
    private dynamic class func _objcResetApps() {
      _resetApps()
    }

    @objc(validateAppID:)
    private dynamic class func _objcValidateAppID(_ appID: String?) -> Bool {
      return validateAppIDValue(appID)
    }

    @objc(validateAppIDFormat:withVersion:)
    private dynamic class func _objcValidateAppIDFormat(_ appID: String?,
                                                        withVersion version: String?) -> Bool {
      return validateAppIDFormatValue(appID, withVersion: version)
    }

    @objc(validateBundleIDHashWithinAppID:forVersion:)
    private dynamic class func _objcValidateBundleIDHash(withinAppID appID: String?,
                                                         forVersion version: String?) -> Bool {
      return validateBundleIDHashValue(withinAppID: appID, forVersion: version)
    }

    @objc(isAppIDValid)
    private dynamic func _objcIsAppIDValid() -> Bool {
      return isAppIDValidValue()
    }

    #if DEBUG
      @objc(setUserDefaultsForTesting:)
      private class func _setUserDefaultsForTesting(_ userDefaults: UserDefaults?) {
        testOverridesLock.withLock { _ in
          userDefaultsForTesting = userDefaults
        }
      }

      @objc(setIsAppExtensionForTesting:)
      private class func _setIsAppExtensionForTesting(_ isAppExtension: NSNumber?) {
        BundleUtil.setIsAppExtensionForTesting(isAppExtension)
      }

      @objc(setInfoDictionaryForTesting:)
      private class func _setInfoDictionaryForTesting(_ infoDictionary: NSDictionary?) {
        testOverridesLock.withLock { _ in
          infoDictionaryForTesting = infoDictionary?.copy() as? NSDictionary
        }
      }

      @objc(setHeartbeatLoggerFactoryForTesting:)
      private class func _setHeartbeatLoggerFactoryForTesting(_ factory: (
        (String) -> HeartbeatLogger
      )?) {
        testOverridesLock.withLock { _ in
          heartbeatLoggerFactoryForTesting = factory
        }
      }
    #endif
  #endif
}
