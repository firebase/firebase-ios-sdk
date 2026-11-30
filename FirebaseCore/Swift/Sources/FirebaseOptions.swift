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
 * This class provides constant fields of Google APIs.
 */
#if _runtime(_ObjC)
  @objc(FIROptions)
#endif
open class FirebaseOptions: NSObject, NSCopying {
  private static let isMeasurementEnabledKey = "IS_MEASUREMENT_ENABLED"
  private static let isAnalyticsCollectionEnabledKey = "FIREBASE_ANALYTICS_COLLECTION_ENABLED"
  private static let isAnalyticsCollectionDeactivatedKey =
    "FIREBASE_ANALYTICS_COLLECTION_DEACTIVATED"

  private static let badModificationExceptionReason =
    "Attempted to modify options after it's set on FIRApp. Please modify all properties before " +
    "initializing FIRApp."

  // Library version ID formatted like:
  // "13"    // Major version (at least 2 digits, zero-padded)
  // "03"    // Minor version (at least 2 digits, zero-padded)
  // "00"    // Patch version (at least 2 digits, zero-padded)
  // "000"   // Fixed "000"
  private static let computedLibraryVersionID: String = {
    let components = firebaseVersion.components(separatedBy: ".")
    func parseTwoDigits(_ index: Int) -> String {
      guard index < components.count else { return "00" }
      let raw = components[index]
      let digits = String(raw.prefix(while: { $0.isASCII && $0.isNumber }))
      let value = Int(digits) ?? 0
      return value < 10 ? "0\(value)" : "\(value)"
    }
    return "\(parseTwoDigits(0))\(parseTwoDigits(1))\(parseTwoDigits(2))000"
  }()

  private static let defaultOptionsLock = UnfairLock<Void>(())
  private static let defaultOptionsDictionaryLock = UnfairLock<Void>(())
  private nonisolated(unsafe) static var cachedDefaultOptions: FirebaseOptions?
  private nonisolated(unsafe) static var hasLoadedDefaultOptions = false
  private nonisolated(unsafe) static var cachedDefaultOptionsDictionary: NSDictionary?
  private nonisolated(unsafe) static var hasLoadedDefaultOptionsDictionary = false

  private var optionsDictionary: NSMutableDictionary
  private let analyticsOptionsLock = UnfairLock<Void>(())
  private nonisolated(unsafe) var cachedAnalyticsOptionsDictionary: NSDictionary?
  private var _appGroupID: String?
  var _isEditingLocked = false
  var _usingOptionsFromDefaultPlist = false

  // MARK: - Default options

  /**
   * Returns the default options. The first time this is called it synchronously reads
   * GoogleService-Info.plist from disk.
   */
  #if _runtime(_ObjC)
    @objc(defaultOptions)
  #endif
  @discardableResult
  open dynamic class func defaultOptions() -> FirebaseOptions? {
    // Check cached state first without holding defaultOptionsLock while calling
    // `_objcDefaultOptionsDictionary()` (which can be stubbed by OCMock or acquire
    // defaultOptionsDictionaryLock).
    let existing: (loaded: Bool, options: FirebaseOptions?) = defaultOptionsLock.withLock { _ in
      (hasLoadedDefaultOptions, cachedDefaultOptions)
    }
    if existing.loaded {
      return existing.options
    }

    let dictionary = _objcDefaultOptionsDictionary()
    return defaultOptionsLock.withLock { _ in
      if hasLoadedDefaultOptions {
        return cachedDefaultOptions
      }
      if let dictionary {
        cachedDefaultOptions = FirebaseOptions(_internalOptionsDictionary: dictionary)
      }
      hasLoadedDefaultOptions = true
      return cachedDefaultOptions
    }
  }

  /// Reads and caches the contents of `GoogleService-Info.plist`.
  ///
  /// Kept `@objc dynamic` so `SharedTestUtilities/FIROptionsMock` can stub
  /// `+[FIROptions defaultOptionsDictionary]` in downstream Objective-C tests.
  #if _runtime(_ObjC)
    @objc(defaultOptionsDictionary)
  #endif
  private dynamic class func _objcDefaultOptionsDictionary() -> NSDictionary? {
    let existing: (loaded: Bool, dict: NSDictionary?) =
      defaultOptionsDictionaryLock.withLock { _ in
        (hasLoadedDefaultOptionsDictionary, cachedDefaultOptionsDictionary)
      }
    if existing.loaded {
      return existing.dict
    }

    let plistFilePath = _objcPlistFilePath(withName: FirebaseCoreConstants.serviceInfoFileName)
    let loadedDict: NSDictionary?
    if let plistFilePath {
      loadedDict = NSDictionary(contentsOfFile: plistFilePath)
      if loadedDict == nil {
        FirebaseLogger.log(
          level: .error,
          service: FirebaseLogger.coreService,
          code: "I-COR000011",
          message: "The configuration file is not a dictionary: " +
            "'\(FirebaseCoreConstants.serviceInfoFileName)." +
            "\(FirebaseCoreConstants.serviceInfoFileType)'."
        )
      }
    } else {
      loadedDict = nil
    }

    return defaultOptionsDictionaryLock.withLock { _ in
      if hasLoadedDefaultOptionsDictionary {
        return cachedDefaultOptionsDictionary
      }
      cachedDefaultOptionsDictionary = loadedDict
      hasLoadedDefaultOptionsDictionary = true
      return cachedDefaultOptionsDictionary
    }
  }

  /// Returns the path of the plist file with a given file name.
  #if _runtime(_ObjC)
    @objc(plistFilePathWithName:)
  #endif
  private dynamic class func _objcPlistFilePath(withName fileName: String) -> String? {
    let bundles = BundleUtil.relevantBundles()
    #if _runtime(_ObjC)
      let plistFilePath = BundleUtil.optionsDictionaryPath(
        resourceName: fileName,
        andFileType: FirebaseCoreConstants.serviceInfoFileType,
        inBundles: bundles as NSArray
      )
    #else
      let plistFilePath = BundleUtil.optionsDictionaryPath(
        resourceName: fileName,
        andFileType: FirebaseCoreConstants.serviceInfoFileType,
        inBundles: bundles
      )
    #endif
    if plistFilePath == nil {
      FirebaseLogger.log(
        level: .error,
        service: FirebaseLogger.coreService,
        code: "I-COR000012",
        message: "Could not locate configuration file: " +
          "'\(fileName).\(FirebaseCoreConstants.serviceInfoFileType)'."
      )
    }
    return plistFilePath
  }

  /// Clears the cached default options and default options dictionary.
  #if _runtime(_ObjC)
    @objc(resetDefaultOptions)
  #endif
  private dynamic class func _objcResetDefaultOptions() {
    defaultOptionsLock.withLock { _ in
      defaultOptionsDictionaryLock.withLock { _ in
        cachedDefaultOptions = nil
        hasLoadedDefaultOptions = false
        cachedDefaultOptionsDictionary = nil
        hasLoadedDefaultOptionsDictionary = false
      }
    }
  }

  // MARK: - Initializers

  /** Unavailable. Please use `init(contentsOfFile:)` or `init(googleAppID:gcmSenderID:)` instead. */
  @available(*, unavailable)
  override public init() {
    fatalError(
      "init() is unavailable. Use init(contentsOfFile:) or init(googleAppID:gcmSenderID:) instead."
    )
  }

  /**
   * Initializes a customized instance of FirebaseOptions from the file at the given plist file path.
   * This will read the file synchronously from disk.
   * For example:
   * ```swift
   *   if let path = Bundle.main.path(forResource:"GoogleService-Info", ofType:"plist") {
   *       let options = FirebaseOptions(contentsOfFile: path)
   *   }
   * ```
   * Note that it is not possible to customize `FirebaseOptions` for Firebase Analytics which expects
   * a static file named `GoogleService-Info.plist` -
   * https://github.com/firebase/firebase-ios-sdk/issues/230.
   * Returns `nil` if the plist file does not exist or is invalid.
   */
  #if _runtime(_ObjC)
    @objc(initWithContentsOfFile:)
  #endif
  public dynamic init?(contentsOfFile plistPath: String) {
    if plistPath.isEmpty {
      FirebaseLogger.log(
        level: .error,
        service: FirebaseLogger.coreService,
        code: "I-COR000013",
        message: "The plist file path is nil."
      )
      return nil
    }
    guard let dictionary = NSDictionary(contentsOfFile: plistPath) else {
      FirebaseLogger.log(
        level: .error,
        service: FirebaseLogger.coreService,
        code: "I-COR000014",
        message: "The configuration file at \(plistPath) does not exist or " +
          "is not a well-formed plist file."
      )
      return nil
    }
    optionsDictionary = NSMutableDictionary(dictionary: dictionary)
    super.init()
  }

  /**
   * Initializes a customized instance of `FirebaseOptions` with required fields. Use the mutable
   * properties to modify fields for configuring specific services. Note that it is not possible to
   * customize `FirebaseOptions` for Firebase Analytics which expects a static file named
   * `GoogleServices-Info.plist` - https://github.com/firebase/firebase-ios-sdk/issues/230.
   */
  #if _runtime(_ObjC)
    @objc(initWithGoogleAppID:GCMSenderID:)
  #endif
  public dynamic init(googleAppID: String, gcmSenderID GCMSenderID: String) {
    let mutableOptionsDict = NSMutableDictionary()
    mutableOptionsDict[FirebaseCoreConstants.googleAppID] = googleAppID
    mutableOptionsDict[FirebaseCoreConstants.gcmSenderID] = GCMSenderID
    if let bundleID = Bundle.main.bundleIdentifier {
      mutableOptionsDict[FirebaseCoreConstants.bundleID] = bundleID
    }
    optionsDictionary = mutableOptionsDict
    super.init()
  }

  /// Internal initializer used by `defaultOptions()`, `copy(with:)`, and unit tests.
  ///
  /// Kept as a `convenience` initializer so `FirebaseOptions` adds no hidden designated
  /// initializers for external Swift subclasses.
  #if _runtime(_ObjC)
    @objc(initInternalWithOptionsDictionary:)
  #endif
  private dynamic convenience init(_internalOptionsDictionary serviceInfoDictionary: NSDictionary?) {
    self.init(googleAppID: "", gcmSenderID: "")
    if let serviceInfoDictionary {
      optionsDictionary = NSMutableDictionary(dictionary: serviceInfoDictionary)
    } else {
      optionsDictionary = NSMutableDictionary()
    }
    _usingOptionsFromDefaultPlist = true
  }

  // MARK: - Public properties

  /**
   * An API key used for authenticating requests from your Apple app, e.g.
   * The key must begin with "A" and contain exactly 39 alphanumeric characters, used to identify your
   * app to Google servers.
   */
  #if _runtime(_ObjC)
    @objc(APIKey)
  #endif
  open dynamic var apiKey: String? {
    get { optionsDictionary[FirebaseCoreConstants.apiKey] as? String }
    set {
      checkEditingLocked()
      optionsDictionary[FirebaseCoreConstants.apiKey] = newValue
    }
  }

  /**
   * The bundle ID for the application. Defaults to `Bundle.main.bundleIdentifier` when not set
   * manually or in a plist.
   */
  #if _runtime(_ObjC)
    @objc(bundleID)
  #endif
  open dynamic var bundleID: String {
    get { (optionsDictionary[FirebaseCoreConstants.bundleID] as? String) ?? "" }
    set {
      checkEditingLocked()
      optionsDictionary[FirebaseCoreConstants.bundleID] = newValue
    }
  }

  /**
   * The OAuth2 client ID for Apple applications used to authenticate Google users, for example
   * @"12345.apps.googleusercontent.com", used for signing in with Google.
   */
  #if _runtime(_ObjC)
    @objc(clientID)
  #endif
  open dynamic var clientID: String? {
    get { optionsDictionary[FirebaseCoreConstants.clientID] as? String }
    set {
      checkEditingLocked()
      optionsDictionary[FirebaseCoreConstants.clientID] = newValue
    }
  }

  /**
   * The Project Number from the Google Developer's console, for example @"012345678901", used to
   * configure Firebase Cloud Messaging.
   */
  #if _runtime(_ObjC)
    @objc(GCMSenderID)
  #endif
  open dynamic var gcmSenderID: String {
    get { (optionsDictionary[FirebaseCoreConstants.gcmSenderID] as? String) ?? "" }
    set {
      checkEditingLocked()
      optionsDictionary[FirebaseCoreConstants.gcmSenderID] = newValue
    }
  }

  /**
   * The Project ID from the Firebase console, for example @"abc-xyz-123".
   */
  #if _runtime(_ObjC)
    @objc(projectID)
  #endif
  open dynamic var projectID: String? {
    get { optionsDictionary[FirebaseCoreConstants.projectID] as? String }
    set {
      checkEditingLocked()
      optionsDictionary[FirebaseCoreConstants.projectID] = newValue
    }
  }

  /**
   * The Google App ID that is used to uniquely identify an instance of an app.
   */
  #if _runtime(_ObjC)
    @objc(googleAppID)
  #endif
  open dynamic var googleAppID: String {
    get { (optionsDictionary[FirebaseCoreConstants.googleAppID] as? String) ?? "" }
    set {
      checkEditingLocked()
      optionsDictionary[FirebaseCoreConstants.googleAppID] = newValue
    }
  }

  /**
   * The database root URL, e.g. @"http://abc-xyz-123.firebaseio.com".
   */
  #if _runtime(_ObjC)
    @objc(databaseURL)
  #endif
  open dynamic var databaseURL: String? {
    get { optionsDictionary[FirebaseCoreConstants.databaseURL] as? String }
    set {
      checkEditingLocked()
      optionsDictionary[FirebaseCoreConstants.databaseURL] = newValue
    }
  }

  /**
   * The Google Cloud Storage bucket name, e.g. @"abc-xyz-123.storage.firebase.com".
   */
  #if _runtime(_ObjC)
    @objc(storageBucket)
  #endif
  open dynamic var storageBucket: String? {
    get { optionsDictionary[FirebaseCoreConstants.storageBucket] as? String }
    set {
      checkEditingLocked()
      optionsDictionary[FirebaseCoreConstants.storageBucket] = newValue
    }
  }

  /**
   * The App Group identifier to share data between the application and the application extensions.
   * The App Group must be configured in the application and on the Apple Developer Portal. Default
   * value `nil`.
   */
  #if _runtime(_ObjC)
    @objc(appGroupID)
  #endif
  open dynamic var appGroupID: String? {
    get { _appGroupID }
    set {
      checkEditingLocked()
      _appGroupID = newValue
    }
  }

  // MARK: - NSCopying & Equality

  #if _runtime(_ObjC)
    @objc(copyWithZone:)
  #endif
  open dynamic func copy(with zone: NSZone? = nil) -> Any {
    let newOptions = Self.makeOptions(copying: self, zone: zone)
    newOptions.appGroupID = appGroupID
    newOptions._isEditingLocked = _isEditingLocked
    newOptions._usingOptionsFromDefaultPlist = _usingOptionsFromDefaultPlist
    return newOptions
  }

  /// Creates the options that `copy(with:)` fills in, of the same class as `original`.
  private static func makeOptions(copying original: FirebaseOptions,
                                  zone: NSZone?) -> FirebaseOptions {
    #if _runtime(_ObjC)
      // Like `[[[self class] allocWithZone:zone] initInternalWithOptionsDictionary:]` in the
      // Objective-C implementation, so copies of subclasses (including `FirebaseApp.options`)
      // keep their class and overrides.
      if let objcClass = original._objcClass, objcClass != FirebaseOptions.self,
         let copy = allocInitInternal(objcClass, zone: zone,
                                      optionsDictionary: original.optionsDictionary) {
        return copy
      }
    #endif
    return FirebaseOptions(_internalOptionsDictionary: original.optionsDictionary)
  }

  #if _runtime(_ObjC)
    /// `-[NSObject class]`. Unlike `type(of:)`, it skips the classes that key-value observing and
    /// mocking frameworks create at run time, as `[self class]` did in Objective-C.
    private var _objcClass: AnyClass? {
      guard let result = perform(NSSelectorFromString("class")) else {
        return nil
      }
      return unsafeBitCast(result.takeUnretainedValue(), to: AnyClass.self)
    }

    /// `[[cls allocWithZone:zone] initInternalWithOptionsDictionary:optionsDictionary]`.
    private static func allocInitInternal(_ cls: AnyClass, zone: NSZone?,
                                          optionsDictionary: NSDictionary) -> FirebaseOptions? {
      typealias AllocWithZone = @convention(c) (AnyClass, Selector, NSZone?)
        -> Unmanaged<AnyObject>?
      typealias InitInternal = @convention(c) (Unmanaged<AnyObject>, Selector, NSDictionary)
        -> Unmanaged<AnyObject>?
      let allocSelector = NSSelectorFromString("allocWithZone:")
      let initSelector = NSSelectorFromString("initInternalWithOptionsDictionary:")
      guard let metaclass = object_getClass(cls),
            let allocIMP = class_getMethodImplementation(metaclass, allocSelector),
            let initIMP = class_getMethodImplementation(cls, initSelector) else {
        return nil
      }
      let alloc = unsafeBitCast(allocIMP, to: AllocWithZone.self)
      let initialize = unsafeBitCast(initIMP, to: InitInternal.self)
      // As under ARC in Objective-C: `alloc` returns +1, and `init` consumes it and returns +1.
      guard let allocated = alloc(cls, allocSelector, zone) else {
        return nil
      }
      return initialize(allocated, initSelector, optionsDictionary)?.takeRetainedValue()
        as? FirebaseOptions
    }
  #endif

  override open dynamic func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? FirebaseOptions else {
      return false
    }
    return isEqual(to: other)
  }

  private func isEqual(to other: FirebaseOptions) -> Bool {
    if !other.optionsDictionary.isEqual(optionsDictionary) {
      return false
    }
    // Compared as NSStrings, like the Objective-C implementation, so equality agrees with `hash`.
    if (other.appGroupID as NSString?) != (appGroupID as NSString?) {
      return false
    }
    if !other.analyticsOptionsDictionary().isEqual(analyticsOptionsDictionary()) {
      return false
    }
    // We don't care about `editingLocked` or `usingOptionsFromDefaultPlist` since those relate to
    // lifecycle and construction; we only care if the contents of the options themselves are equal.
    return true
  }

  override open dynamic var hash: Int {
    // `analyticsOptionsDictionary` is omitted here since it depends on the main bundle Info.plist
    // and should be identical across instances.
    let appGroupHash = (appGroupID as NSString?)?.hash ?? 0
    return optionsDictionary.hash ^ appGroupHash
  }

  // MARK: - Internal helpers

  /// Returns the raw bundle ID from the options dictionary, or `nil` if none was set.
  var rawBundleID: String? {
    return optionsDictionary[FirebaseCoreConstants.bundleID] as? String
  }

  private func checkEditingLocked() {
    if _isEditingLocked {
      raiseCoreException(
        name: FirebaseCoreConstants.errorDomain,
        reason: Self.badModificationExceptionReason
      )
    }
  }

  private func analyticsOptionsDictionary() -> NSDictionary {
    // Only convert the main bundle's Info.plist the first time; later calls use the cached result.
    nonisolated(unsafe) var cached: NSDictionary?
    analyticsOptionsLock.withLock { _ in
      cached = cachedAnalyticsOptionsDictionary
    }
    if let cached {
      return cached
    }
    return computeAnalyticsOptionsDictionary(
      withInfoDictionary: Bundle.main.infoDictionary as NSDictionary?
    )
  }

  private func computeAnalyticsOptionsDictionary(withInfoDictionary infoDictionary: NSDictionary?)
    -> NSDictionary {
    nonisolated(unsafe) var result: NSDictionary?
    analyticsOptionsLock.withLock { _ in
      if let cached = cachedAnalyticsOptionsDictionary {
        result = cached
        return
      }
      let tempAnalyticsOptions = NSMutableDictionary()
      let measurementKeys = [
        Self.isMeasurementEnabledKey,
        Self.isAnalyticsCollectionEnabledKey,
        Self.isAnalyticsCollectionDeactivatedKey,
      ]
      for key in measurementKeys {
        if let value = infoDictionary?[key] ?? optionsDictionary[key] {
          tempAnalyticsOptions[key] = value
        }
      }
      let frozen = (tempAnalyticsOptions.copy() as? NSDictionary) ?? tempAnalyticsOptions
      cachedAnalyticsOptionsDictionary = frozen
      result = frozen
    }
    return result!
  }

  var isAnalyticsCollectionExplicitlySetValue: Bool {
    if isAnalyticsCollectionDeactivatedValue {
      return true
    }
    let analyticsOptions = analyticsOptionsDictionary()
    if let collectionEnabledObject = analyticsOptions[Self.isAnalyticsCollectionEnabledKey],
       isBooleanOrNumber(collectionEnabledObject) {
      return true
    }
    if let measurementEnabledObject = analyticsOptions[Self.isMeasurementEnabledKey],
       isBooleanOrNumber(measurementEnabledObject) {
      return true
    }
    return false
  }

  var isAnalyticsCollectionEnabledValue: Bool {
    if isAnalyticsCollectionDeactivatedValue {
      return false
    }
    if let value = boolValue(analyticsOptionsDictionary()[Self.isAnalyticsCollectionEnabledKey]) {
      return value
    }
    return isMeasurementEnabledValue
  }

  var isAnalyticsCollectionDeactivatedValue: Bool {
    return boolValue(analyticsOptionsDictionary()[Self.isAnalyticsCollectionDeactivatedKey]) ??
      false
  }

  var isMeasurementEnabledValue: Bool {
    if isAnalyticsCollectionDeactivatedValue {
      return false
    }
    guard let value = boolValue(analyticsOptionsDictionary()[Self.isMeasurementEnabledKey]) else {
      if !FirebaseApp._isDefaultAppConfigured() {
        return false
      }
      return FirebaseApp.app()?.isDataCollectionDefaultEnabled ?? false
    }
    return value
  }

  private func isBooleanOrNumber(_ value: Any) -> Bool {
    #if _runtime(_ObjC)
      return value is NSNumber
    #else
      return value is Bool || value is NSNumber
    #endif
  }

  /// Reads an analytics flag the way the Objective-C implementation did, by sending `-boolValue` to
  /// the stored object. Info.plist keys that Xcode's plist editor adds as String (for example
  /// `FIREBASE_ANALYTICS_COLLECTION_DEACTIVATED` = `YES`) therefore count, not only Booleans.
  /// Other plist types (arrays, dictionaries, data and dates) don't respond to `-boolValue`, so
  /// they
  /// count as unset.
  private func boolValue(_ value: Any?) -> Bool? {
    guard let value else { return nil }
    #if _runtime(_ObjC)
      if let number = value as? NSNumber {
        return number.boolValue
      }
      return (value as? NSString)?.boolValue
    #else
      if let bool = value as? Bool { return bool }
      if let number = value as? NSNumber { return number.boolValue }
      if let string = value as? String { return NSString(string: string).boolValue }
      return nil
    #endif
  }

  // MARK: - Objective-C internal bridge (kept private to stay out of FirebaseCore-Swift.h)

  #if _runtime(_ObjC)
    @objc(analyticsOptionsDictionaryWithInfoDictionary:)
    private dynamic func _objcAnalyticsOptionsDictionary(withInfoDictionary infoDictionary: NSDictionary?)
      -> NSDictionary {
      return computeAnalyticsOptionsDictionary(withInfoDictionary: infoDictionary)
    }

    @objc(isAnalyticsCollectionExplicitlySet)
    private dynamic var _objcIsAnalyticsCollectionExplicitlySet: Bool {
      return isAnalyticsCollectionExplicitlySetValue
    }

    @objc(isAnalyticsCollectionEnabled)
    private dynamic var _objcIsAnalyticsCollectionEnabled: Bool {
      return isAnalyticsCollectionEnabledValue
    }

    @objc(isAnalyticsCollectionDeactivated)
    private dynamic var _objcIsAnalyticsCollectionDeactivated: Bool {
      return isAnalyticsCollectionDeactivatedValue
    }

    @objc(isMeasurementEnabled)
    private dynamic var _objcIsMeasurementEnabled: Bool {
      return isMeasurementEnabledValue
    }

    @objc(libraryVersionID)
    private dynamic var _objcLibraryVersionID: String {
      return Self.computedLibraryVersionID
    }

    @objc(editingLocked)
    private dynamic var _objcEditingLocked: Bool {
      @objc(isEditingLocked) get { _isEditingLocked }
      @objc(setEditingLocked:) set { _isEditingLocked = newValue }
    }

    @objc(usingOptionsFromDefaultPlist)
    private dynamic var _objcUsingOptionsFromDefaultPlist: Bool {
      get { _usingOptionsFromDefaultPlist }
      set { _usingOptionsFromDefaultPlist = newValue }
    }
  #endif
}
