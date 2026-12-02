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

#if os(iOS)

  import AuthenticationServices
  import Foundation
  import UIKit
  import WebKit

  /// The parts of `ASWebAuthenticationSession` that `AuthURLPresenter` uses.
  ///
  /// This protocol exists so that unit tests can replace the system session with a fake.
  protocol AuthWebAuthenticationSession: AnyObject {
    var presentationContextProvider: ASWebAuthenticationPresentationContextProviding? { get set }
    var prefersEphemeralWebBrowserSession: Bool { get set }
    func start() -> Bool
    func cancel()
  }

  extension ASWebAuthenticationSession: AuthWebAuthenticationSession {}

  /// A Class responsible for presenting URL via ASWebAuthenticationSession or WKWebView.
  class AuthURLPresenter: NSObject, AuthWebViewControllerDelegate {
    /// Creates the session used to present a URL.
    /// - Parameter url: The URL to present.
    /// - Parameter callbackScheme: The custom URL scheme the session waits for.
    /// - Parameter completion: The handler the session calls once when it finishes.
    typealias SessionFactory = (_ url: URL,
                                _ callbackScheme: String,
                                _ completion: @escaping (URL?, Error?) -> Void)
      -> AuthWebAuthenticationSession

    /// Presents an URL to interact with user.
    /// - Parameter url: The URL to present.
    /// - Parameter uiDelegate: The UI delegate used to find where to present from.
    /// - Parameter callbackScheme: The custom URL scheme of the callback URL.
    /// - Parameter prefersEphemeralSession: Whether the web authentication session keeps its
    /// cookies and site data to itself, instead of sharing them with Safari.
    /// - Parameter callbackMatcher: Decides whether a URL is the callback for this presentation.
    /// - Parameter completion: A block to be called asynchronously in future on an unspecified
    /// thread once the presentation finishes or fails to start.
    func present(_ url: URL,
                 uiDelegate: AuthUIDelegate?,
                 callbackScheme: String,
                 prefersEphemeralSession: Bool,
                 callbackMatcher: @escaping (URL?) -> Bool,
                 completion: @escaping (URL?, Error?) -> Void) {
      kAuthGlobalWorkQueue.async {
        if self.isPresenting {
          // Unable to start a new presentation on top of another.
          // Invoke the new completion closure and leave the old one as-is
          // to be invoked when the presentation finishes.
          DispatchQueue.main.async {
            completion(nil, AuthErrorUtils.webContextCancelledError(message: nil))
          }
          return
        }
        self.isPresenting = true
        self.callbackMatcher = callbackMatcher
        self.completion = completion
        let presentationID = UUID()
        self.presentationID = presentationID
        DispatchQueue.main.async {
          #if targetEnvironment(macCatalyst)
            self.uiDelegate = uiDelegate ?? AuthDefaultUIDelegate.defaultUIDelegate()
            self.webViewController = AuthWebViewController(url: url, delegate: self)
            if let webViewController = self.webViewController {
              let navController = UINavigationController(rootViewController: webViewController)
              navController.modalPresentationStyle = .fullScreen
              if let fakeUIDelegate = self.fakeUIDelegate {
                fakeUIDelegate.present(navController, animated: true)
              } else {
                self.uiDelegate?.present(navController, animated: true)
              }
            }
          #else
            self.startSession(url: url,
                              callbackScheme: callbackScheme,
                              prefersEphemeralSession: prefersEphemeralSession,
                              uiDelegate: uiDelegate,
                              presentationID: presentationID)
          #endif
        }
      }
    }

    /// Determines if a URL was produced by the currently presented URL.
    ///
    /// On Mac Catalyst a matching URL finishes the presentation. On iOS the web authentication
    /// session receives the callback URL itself, so no URL is handled here.
    /// - Parameter url: The URL to handle.
    /// - Returns: Whether the URL could be handled or not.
    func canHandle(url: URL) -> Bool {
      #if targetEnvironment(macCatalyst)
        if isPresenting,
           let callbackMatcher = callbackMatcher,
           callbackMatcher(url) {
          finishPresentation(withURL: url, error: nil)
          return true
        }
        return false
      #else
        return false
      #endif
    }

    // MARK: AuthWebViewControllerDelegate

    func webViewControllerDidCancel(_ controller: AuthWebViewController) {
      kAuthGlobalWorkQueue.async {
        if self.webViewController == controller {
          self.finishPresentation(withURL: nil,
                                  error: AuthErrorUtils.webContextCancelledError(message: nil))
        }
      }
    }

    func webViewController(_ controller: AuthWebViewController, canHandle url: URL) -> Bool {
      var result = false
      kAuthGlobalWorkQueue.sync {
        if self.webViewController == controller {
          result = self.canHandle(url: url)
        }
      }
      return result
    }

    func webViewController(_ controller: AuthWebViewController,
                           didFailWithError error: Error) {
      kAuthGlobalWorkQueue.async {
        if self.webViewController == controller {
          self.finishPresentation(withURL: nil, error: error)
        }
      }
    }

    /// Whether or not some web-based content is being presented.
    ///
    /// Accesses to this property are serialized on the global Auth work queue
    /// and thus this variable should not be read or written outside of the work queue.
    private var isPresenting: Bool = false

    /// Identifies the current presentation, so that a late callback from an earlier one is ignored.
    ///
    /// Accesses to this property are serialized on the global Auth work queue.
    private var presentationID: UUID?

    /// The callback URL matcher for the current presentation, if one is active.
    ///
    /// Accesses to this property are serialized on the global Auth work queue.
    private var callbackMatcher: ((URL) -> Bool)?

    /// The `AuthWebViewController` used for the current presentation, if any.
    private var webViewController: AuthWebViewController?

    /// The UIDelegate used to present the `AuthWebViewController`.
    var uiDelegate: AuthUIDelegate?

    /// The completion handler for the current presentation, if one is active.
    ///
    /// Accesses to this variable are serialized on the global Auth work queue
    /// and thus this variable should not be read or written outside of the work queue.
    var completion: ((URL?, Error?) -> Void)?

    /// Test-only option to validate the calls to the uiDelegate.
    var fakeUIDelegate: AuthUIDelegate?

    /// Creates the web authentication session. Tests replace this to avoid showing system UI.
    var sessionFactory: SessionFactory = { url, callbackScheme, completion in
      ASWebAuthenticationSession(url: url,
                                 callbackURLScheme: callbackScheme,
                                 completionHandler: completion)
    }

    /// Test-only option to supply the window that the session is presented from.
    var anchorProvider: ((AuthUIDelegate?) -> UIWindow?)?

    /// The session used for the current presentation, if any. Only accessed on the main thread.
    private var session: AuthWebAuthenticationSession?

    /// The window the current session is presented from. Only accessed on the main thread.
    private var anchorWindow: UIWindow?

    // MARK: Private methods

    private func finishPresentation(withURL url: URL?, error: Error?) {
      callbackMatcher = nil
      presentationID = nil
      let completion = self.completion
      self.completion = nil
      #if targetEnvironment(macCatalyst)
        let uiDelegate = self.uiDelegate
        self.uiDelegate = nil
        let webViewController = self.webViewController
        self.webViewController = nil
        if webViewController != nil {
          DispatchQueue.main.async {
            uiDelegate?.dismiss(animated: true) {
              self.isPresenting = false
              if let completion {
                completion(url, error)
              }
            }
          }
        } else {
          isPresenting = false
          if let completion {
            completion(url, error)
          }
        }
      #else
        isPresenting = false
        DispatchQueue.main.async {
          self.session = nil
          self.anchorWindow = nil
        }
        if let completion {
          completion(url, error)
        }
      #endif
    }
  }

  #if !targetEnvironment(macCatalyst)

    // MARK: Web authentication session

    extension AuthURLPresenter: ASWebAuthenticationPresentationContextProviding {
      @MainActor
      func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        return anchorWindow ?? ASPresentationAnchor()
      }

      /// Creates and starts the session for a presentation.
      @MainActor
      private func startSession(url: URL,
                                callbackScheme: String,
                                prefersEphemeralSession: Bool,
                                uiDelegate: AuthUIDelegate?,
                                presentationID: UUID) {
        guard !callbackScheme.isEmpty else {
          failPresentation(presentationID, reason: "The callback URL scheme is empty.")
          return
        }
        let anchor: UIWindow?
        if let anchorProvider {
          anchor = anchorProvider(uiDelegate)
        } else {
          anchor = Self.defaultAnchor(for: uiDelegate)
        }
        guard let anchor else {
          failPresentation(presentationID,
                           reason: "No window is available to present the sign-in flow from.")
          return
        }
        let session = sessionFactory(url,
                                     callbackScheme,
                                     sessionCompletion(for: presentationID))
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = prefersEphemeralSession
        anchorWindow = anchor
        self.session = session
        if !session.start() {
          failPresentation(presentationID,
                           reason: "The web authentication session failed to start.")
        }
      }

      /// Finds the window to present from: the UI delegate's window if it has one, otherwise the
      /// app's key window.
      @MainActor
      private static func defaultAnchor(for uiDelegate: AuthUIDelegate?) -> UIWindow? {
        if let viewController = uiDelegate as? UIViewController,
           let window = viewController.viewIfLoaded?.window {
          return window
        }
        if let defaultUIDelegate = uiDelegate as? AuthDefaultUIDelegate,
           let window = defaultUIDelegate.viewController?.viewIfLoaded?.window {
          return window
        }
        return AuthDefaultUIDelegate.keyWindow()
      }

      /// Returns the handler given to the session. It moves the result onto the Auth work queue.
      private func sessionCompletion(for presentationID: UUID) -> (URL?, Error?) -> Void {
        return { [weak self] callbackURL, error in
          kAuthGlobalWorkQueue.async {
            self?.sessionDidComplete(presentationID: presentationID,
                                     callbackURL: callbackURL,
                                     error: error)
          }
        }
      }

      /// Handles the result of the session. Must be called on the Auth work queue.
      private func sessionDidComplete(presentationID: UUID, callbackURL: URL?, error: Error?) {
        guard self.presentationID == presentationID else {
          return
        }
        if let error {
          finishPresentation(withURL: nil, error: Self.authError(forSessionError: error))
          return
        }
        guard let callbackURL, let callbackMatcher, callbackMatcher(callbackURL) else {
          // The session only matches on the callback scheme, so check the rest of the URL too.
          let reason = "The web authentication session returned an unexpected callback URL."
          finishPresentation(withURL: nil,
                             error: AuthErrorUtils.webSignInUserInteractionFailure(reason: reason))
          return
        }
        finishPresentation(withURL: callbackURL, error: nil)
      }

      /// Fails a presentation that could not start.
      private func failPresentation(_ presentationID: UUID, reason: String) {
        kAuthGlobalWorkQueue.async {
          guard self.presentationID == presentationID else {
            return
          }
          self.finishPresentation(
            withURL: nil,
            error: AuthErrorUtils.webSignInUserInteractionFailure(reason: reason)
          )
        }
      }

      private static func authError(forSessionError error: Error) -> Error {
        let nsError = error as NSError
        if nsError.domain == ASWebAuthenticationSessionErrorDomain,
           nsError.code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
          return AuthErrorUtils.webContextCancelledError(message: nil)
        }
        return AuthErrorUtils.webSignInUserInteractionFailure(
          reason: "The web authentication session failed: \(nsError.localizedDescription)"
        )
      }
    }

  #endif
#endif
