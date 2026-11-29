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

#if canImport(GoogleUtilities_Environment)
  internal import GoogleUtilities_Environment
#elseif canImport(GoogleUtilities)
  internal import GoogleUtilities
#endif

#if _runtime(_ObjC)
  /// Private protocol so `BundleUtil` sends pure Objective-C messages when inspecting elements of
  /// `NSArray` bundle lists, preserving compatibility with `OCMClassMock([NSBundle class])` in
  /// legacy Objective-C unit tests.
  @objc private protocol _CoreBundleProxy {
    @objc(pathForResource:ofType:)
    func path(forResource name: String?, ofType ext: String?) -> String?
    @objc var bundleIdentifier: String? { get }
    @objc(objectForInfoDictionaryKey:)
    func object(forInfoDictionaryKey key: String) -> Any?
  }
#endif

typealias BundleUtil = _FirebaseCoreObjCImpl.BundleUtil

extension _FirebaseCoreObjCImpl {
  /// Utilities for accessing resources and metadata in application bundles.
  #if _runtime(_ObjC)
    @usableFromInline
    @objc(FIRBundleUtil)
  #endif
  final class BundleUtil: NSObject {
    #if DEBUG
      private static let testOverridesLock = UnfairLock<Void>(())
      private nonisolated(unsafe) static var relevantBundlesForTesting: [Bundle]?
      private nonisolated(unsafe) static var isAppExtensionForTesting: NSNumber?
    #endif

    /// Finds all relevant bundles, starting with `Bundle.main`.
    #if _runtime(_ObjC)
      @objc(relevantBundles)
    #endif
    dynamic class func relevantBundles() -> [Bundle] {
      #if DEBUG
        let override: [Bundle]? = testOverridesLock.withLock { _ in
          relevantBundlesForTesting
        }
        if let override {
          return override
        }
      #endif
      return [Bundle.main, Bundle(for: self)]
    }

    #if DEBUG
      /// For tests only, and only in DEBUG builds. Replaces the bundles returned by
      /// `relevantBundles()`, or restores the default bundles when `bundles` is `nil`.
      #if _runtime(_ObjC)
        @objc(setRelevantBundlesForTesting:)
      #endif
      dynamic class func setRelevantBundlesForTesting(_ bundles: [Bundle]?) {
        testOverridesLock.withLock { _ in
          relevantBundlesForTesting = bundles
        }
      }
    #endif

    /// Whether the code runs in an app extension.
    #if _runtime(_ObjC)
      @objc(isAppExtension)
    #endif
    dynamic class func isAppExtension() -> Bool {
      #if DEBUG
        let override: NSNumber? = testOverridesLock.withLock { _ in
          isAppExtensionForTesting
        }
        if let override {
          return override.boolValue
        }
      #endif
      #if canImport(GoogleUtilities_Environment) || canImport(GoogleUtilities)
        return GULAppEnvironmentUtil.isAppExtension()
      #else
        return false
      #endif
    }

    #if DEBUG
      /// For tests only, and only in DEBUG builds. Overrides `isAppExtension()` with a boolean
      /// `NSNumber`, or restores the real environment when `isAppExtension` is `nil`.
      #if _runtime(_ObjC)
        @objc(setIsAppExtensionForTesting:)
      #endif
      dynamic class func setIsAppExtensionForTesting(_ isAppExtension: NSNumber?) {
        testOverridesLock.withLock { _ in
          isAppExtensionForTesting = isAppExtension
        }
      }
    #endif

    /// Finds the path of the first resource with the given name and file type in `bundles`.
    #if _runtime(_ObjC)
      @objc(optionsDictionaryPathWithResourceName:andFileType:inBundles:)
      dynamic class func optionsDictionaryPath(resourceName: String,
                                               andFileType fileType: String,
                                               inBundles bundles: NSArray) -> String? {
        for rawBundle in bundles {
          let bundle = unsafeBitCast(rawBundle as AnyObject, to: _CoreBundleProxy.self)
          if let path = bundle.path(forResource: resourceName, ofType: fileType) {
            return path
          }
        }
        return nil
      }
    #else
      class func optionsDictionaryPath(resourceName: String,
                                       andFileType fileType: String,
                                       inBundles bundles: [Bundle]) -> String? {
        for bundle in bundles {
          if let path = bundle.path(forResource: resourceName, ofType: fileType) {
            return path
          }
        }
        return nil
      }
    #endif

    /// Finds URL schemes defined in all relevant bundles, starting with `Bundle.main`.
    #if _runtime(_ObjC)
      @objc(relevantURLSchemes)
    #endif
    dynamic class func relevantURLSchemes() -> [String] {
      var result: [String] = []
      for bundle in relevantBundles() {
        if let urlTypes = bundle
          .object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] {
          for urlType in urlTypes {
            if let schemes = urlType["CFBundleURLSchemes"] as? [String] {
              result.append(contentsOf: schemes)
            }
          }
        }
      }
      return result
    }

    /// Checks if any of the given bundles have a matching bundle identifier prefix (removing
    /// extension suffixes when running in an app extension).
    #if _runtime(_ObjC)
      @objc(hasBundleIdentifierPrefix:inBundles:)
      dynamic class func hasBundleIdentifierPrefix(_ bundleIdentifier: String,
                                                   inBundles bundles: NSArray) -> Bool {
        for rawBundle in bundles {
          let bundle = unsafeBitCast(rawBundle as AnyObject, to: _CoreBundleProxy.self)
          guard let currentBundleID = bundle.bundleIdentifier else {
            continue
          }
          if currentBundleID == bundleIdentifier {
            return true
          }
          if isAppExtension() {
            // A developer could be using the same `FirebaseOptions` for both their app and
            // extension. Since extensions have a suffix added to the bundleID, consider a matching
            // prefix valid.
            let appBundleIDFromExtension = bundleIdentifierByRemovingLastPart(from: currentBundleID)
            if appBundleIDFromExtension == bundleIdentifier {
              return true
            }
          }
        }
        return false
      }
    #else
      class func hasBundleIdentifierPrefix(_ bundleIdentifier: String,
                                           inBundles bundles: [Bundle]) -> Bool {
        for bundle in bundles {
          guard let currentBundleID = bundle.bundleIdentifier else {
            continue
          }
          if currentBundleID == bundleIdentifier {
            return true
          }
          if isAppExtension() {
            let appBundleIDFromExtension = bundleIdentifierByRemovingLastPart(from: currentBundleID)
            if appBundleIDFromExtension == bundleIdentifier {
              return true
            }
          }
        }
        return false
      }
    #endif

    private static func bundleIdentifierByRemovingLastPart(from bundleIdentifier: String)
      -> String {
      var components = bundleIdentifier.components(separatedBy: ".")
      if !components.isEmpty {
        components.removeLast()
      }
      return components.joined(separator: ".")
    }
  }
}
