// Copyright 2023 Google LLC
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

#if os(iOS) || os(tvOS)

  import Foundation
  import UIKit
  #if COCOAPODS
    internal import GoogleUtilities
  #else
    internal import GoogleUtilities_Environment
  #endif

  /// Class responsible for providing a default AuthUIDelegate.
  ///
  /// This class should be used in the case that a UIDelegate was expected and necessary to
  /// continue a given flow, but none was provided.
  final class AuthDefaultUIDelegate: NSObject, AuthUIDelegate {
    /// Returns a default AuthUIDelegate object.
    /// - Returns: The default AuthUIDelegate object.
    @MainActor static func defaultUIDelegate() -> AuthUIDelegate? {
      guard let application = sharedApplication() else {
        return nil
      }
      var topViewController = keyWindow(in: application)?.rootViewController
      while true {
        if let controller = topViewController?.presentedViewController {
          topViewController = controller
        } else if let navController = topViewController as? UINavigationController {
          topViewController = navController.topViewController
        } else if let tabBarController = topViewController as? UITabBarController {
          topViewController = tabBarController.selectedViewController
        } else {
          break
        }
      }
      return AuthDefaultUIDelegate(withViewController: topViewController)
    }

    /// Returns the key window of the app's foreground scene, or else any key window. Returns `nil`
    /// in an app extension or if there is no key window.
    @MainActor static func keyWindow() -> UIWindow? {
      guard let application = sharedApplication() else {
        return nil
      }
      for scene in application.connectedScenes {
        if let windowScene = scene as? UIWindowScene,
           windowScene.activationState == .foregroundActive,
           let window = windowScene.windows.first(where: { $0.isKeyWindow }) {
          return window
        }
      }
      return keyWindow(in: application)
    }

    @MainActor private static func sharedApplication() -> UIApplication? {
      if GULAppEnvironmentUtil.isAppExtension() {
        // iOS App extensions should not call [UIApplication sharedApplication], even if
        // UIApplication responds to it.
        return nil
      }

      // Using reflection here to avoid build errors in extensions.
      let sel = NSSelectorFromString("sharedApplication")
      guard UIApplication.responds(to: sel),
            let rawApplication = UIApplication.perform(sel),
            let application = rawApplication.takeUnretainedValue() as? UIApplication else {
        return nil
      }
      return application
    }

    @MainActor private static func keyWindow(in application: UIApplication) -> UIWindow? {
      var keyWindow: UIWindow?
      for scene in application.connectedScenes {
        if let windowScene = scene as? UIWindowScene {
          for window in windowScene.windows {
            if window.isKeyWindow {
              keyWindow = window
            }
          }
        }
      }
      return keyWindow
    }

    init(withViewController viewController: UIViewController?) {
      self.viewController = viewController
    }

    func present(_ viewControllerToPresent: UIViewController, animated flag: Bool,
                 completion: (() -> Void)? = nil) {
      viewController?.present(viewControllerToPresent, animated: flag, completion: completion)
    }

    func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
      viewController?.dismiss(animated: flag, completion: completion)
    }

    /// The view controller that presents and dismisses, also used to find the window it is in.
    let viewController: UIViewController?
  }
#endif
