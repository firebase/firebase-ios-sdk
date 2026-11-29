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

typealias FirebaseUserAgent = _FirebaseCoreObjCImpl.FirebaseUserAgent

extension _FirebaseCoreObjCImpl {
  /// Builds the Firebase user agent string from environment metadata and registered SDK components.
  #if _runtime(_ObjC)
    @usableFromInline
    @objc(FIRFirebaseUserAgent)
  #endif
  final class FirebaseUserAgent: NSObject, Sendable {
    private struct State: Sendable {
      var valuesByComponent: [String: String] = [:]
      var environmentComponents: [String: String]?
      var cachedUserAgent: String?
    }

    private let lock = UnfairLock<State>(State())

    override init() {
      super.init()
    }

    /// Returns the Firebase user agent consisting of environment components and components added
    /// via
    /// `setValue(_:forComponent:)`.
    #if _runtime(_ObjC)
      @objc(firebaseUserAgent)
    #endif
    dynamic func firebaseUserAgent() -> String {
      return lock.withLock { state in
        if let cached = state.cachedUserAgent {
          return cached
        }
        let envComponents: [String: String]
        if let existing = state.environmentComponents {
          envComponents = existing
        } else {
          let computed = FirebaseUserAgent.computeEnvironmentComponents()
          state.environmentComponents = computed
          envComponents = computed
        }

        var allComponents = state.valuesByComponent
        for (key, value) in envComponents {
          allComponents[key] = value
        }

        var components: [String] = []
        components.reserveCapacity(allComponents.count)
        for (name, value) in allComponents {
          components.append("\(name)/\(value)")
        }
        components.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let joined = components.joined(separator: " ")
        state.cachedUserAgent = joined
        return joined
      }
    }

    /// Sets the value associated with the specified component, or removes it when `value` is `nil`.
    #if _runtime(_ObjC)
      @objc(setValue:forComponent:)
    #endif
    dynamic func setValue(_ value: String?, forComponent componentName: String) {
      lock.withLock { state in
        state.valuesByComponent[componentName] = value
        state.cachedUserAgent = nil
      }
    }

    /// Resets manually added components.
    #if _runtime(_ObjC)
      @objc(reset)
    #endif
    dynamic func reset() {
      lock.withLock { state in
        state.valuesByComponent = FirebaseUserAgent.computeEnvironmentComponents()
        state.cachedUserAgent = nil
      }
    }

    // MARK: - Environment components

    private static func computeEnvironmentComponents() -> [String: String] {
      var components: [String: String] = [:]

      let info = Bundle.main.infoDictionary
      if let xcodeVersion = info?["DTXcodeBuild"] as? String {
        components["xcode"] = xcodeVersion
      }
      if let appleSDKVersion = info?["DTSDKBuild"] as? String {
        components["apple-sdk"] = appleSDKVersion
      }

      #if canImport(GoogleUtilities_Environment) || canImport(GoogleUtilities)
        components["apple-platform"] = GULAppEnvironmentUtil.applePlatform()
        components["appstore"] = GULAppEnvironmentUtil.isFromAppStore() ? "true" : "false"
        components["deploy"] = GULAppEnvironmentUtil.deploymentType()
        if let deviceModel = GULAppEnvironmentUtil.deviceModel() {
          components["device"] = deviceModel
        }
        components["os-version"] = GULAppEnvironmentUtil.systemVersion()
      #else
        components["apple-platform"] = "unknown"
        components["appstore"] = "false"
        components["deploy"] = "swiftpm"
        components["os-version"] = ProcessInfo.processInfo.operatingSystemVersionString
      #endif

      return components
    }
  }
}
