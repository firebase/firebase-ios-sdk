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

#if os(iOS) || os(tvOS) || os(visionOS)
  import Foundation
  import UIKit

  /// Private Objective-C protocols so `SceneFinder` sends pure Objective-C messages without
  /// checked Swift bridging/downcasts. This matches the Objective-C implementation and works
  /// identically with real UIKit objects, test fakes, and OCMock proxies.
  @objc private protocol _CoreSceneApplicationProxy {
    @objc var connectedScenes: NSSet { get }
  }

  @objc private protocol _CoreSceneProxy: NSObjectProtocol {
    @objc var activationState: UIScene.ActivationState { get }
    @objc var delegate: AnyObject? { get }
  }

  @objc private protocol _CoreWindowSceneProxy {
    @objc var windows: NSArray { get }
  }

  @objc private protocol _CoreWindowProxy {
    @objc var isKeyWindow: Bool { get }
  }

  extension _FirebaseCoreObjCImpl {
    /// Internal implementation of `FIRSceneFinder` (declared in
    /// `FirebaseCoreExtension/FIRSceneFinder.h`).
    @usableFromInline
    @objc(FIRSceneFinder)
    final class _SceneFinder: NSObject {
      @available(*, unavailable)
      override init() {
        fatalError("FIRSceneFinder cannot be instantiated.")
      }

      private static func sceneHasKeyWindow(_ scene: AnyObject) -> Bool {
        let objcScene = unsafeBitCast(scene, to: _CoreSceneProxy.self)
        if objcScene.isKind(of: UIWindowScene.self) {
          let windowScene = unsafeBitCast(scene, to: _CoreWindowSceneProxy.self)
          for rawWindow in windowScene.windows {
            let window = unsafeBitCast(rawWindow as AnyObject, to: _CoreWindowProxy.self)
            if window.isKeyWindow {
              return true
            }
          }
        }
        return false
      }

      @objc(findForegroundSceneForApplication:matchingPredicate:)
      class func _findForegroundScene(for application: AnyObject?,
                                      matchingPredicate predicate: ((AnyObject) -> Bool)?)
        -> AnyObject? {
        assert(
          Thread.isMainThread,
          "FIRSceneFinder findForegroundSceneForApplication:matchingPredicate: must be " +
            "called on the main thread."
        )

        guard let application, let predicate else {
          return nil
        }

        var activeWithoutKeyWindow: AnyObject?
        var inactiveWithKeyWindow: AnyObject?
        var inactiveWithoutKeyWindow: AnyObject?

        let objcApplication = unsafeBitCast(application, to: _CoreSceneApplicationProxy.self)
        for rawScene in objcApplication.connectedScenes {
          let scene = rawScene as AnyObject
          if !predicate(scene) {
            continue
          }

          let objcScene = unsafeBitCast(scene, to: _CoreSceneProxy.self)
          let state = objcScene.activationState
          if state != .foregroundActive && state != .foregroundInactive {
            continue
          }

          let isKey = sceneHasKeyWindow(scene)

          if state == .foregroundActive {
            if isKey {
              // Active foreground scene with the key window; best case, so return early.
              return scene
            } else if activeWithoutKeyWindow == nil {
              activeWithoutKeyWindow = scene
            }
          } else if state == .foregroundInactive {
            if isKey && inactiveWithKeyWindow == nil {
              inactiveWithKeyWindow = scene
            } else if inactiveWithoutKeyWindow == nil {
              inactiveWithoutKeyWindow = scene
            }
          }
        }

        if let activeWithoutKeyWindow {
          return activeWithoutKeyWindow
        }
        if let inactiveWithKeyWindow {
          return inactiveWithKeyWindow
        }
        return inactiveWithoutKeyWindow
      }

      @objc(findForegroundSceneForApplication:matchingSelector:)
      class func _findForegroundScene(for application: AnyObject?,
                                      matchingSelector selector: Selector?) -> AnyObject? {
        guard let selector else {
          return nil
        }

        return _findForegroundScene(for: application) { scene in
          let objcScene = unsafeBitCast(scene, to: _CoreSceneProxy.self)
          guard let sceneDelegate = objcScene.delegate else {
            return false
          }
          return sceneDelegate.responds(to: selector)
        }
      }

      @objc(findForegroundWindowSceneForApplication:)
      class func _findForegroundWindowScene(for application: AnyObject?) -> AnyObject? {
        return _findForegroundScene(for: application) { scene in
          let objcScene = unsafeBitCast(scene, to: _CoreSceneProxy.self)
          return objcScene.isKind(of: UIWindowScene.self)
        }
      }
    }
  }
#endif
