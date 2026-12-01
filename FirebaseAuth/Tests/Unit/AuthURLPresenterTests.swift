// Copyright 2023 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License")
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
  import XCTest

  @testable import FirebaseAuth
  import FirebaseCore

  #if targetEnvironment(macCatalyst)

    class AuthURLPresenterTests: XCTestCase {
      /** @fn testFIRAuthURLPresenterNonNilUIDelegate
          @brief Tests @c FIRAuthURLPresenter class showing UI with a non-nil UIDelegate.
       */
      func testAuthURLPresenterNonNilUIDelegate() throws {
        try internalAuthURLPresenterTests(useDefaultUIDelegate: false)
      }

      /** @fn testFIRAuthURLPresenterNilUIDelegate
          @brief Tests @c FIRAuthURLPresenter class showing UI with a nil UIDelegate.
       */
      func testFIRAuthURLPresenterNilUIDelegate() throws {
        try internalAuthURLPresenterTests(useDefaultUIDelegate: true)
      }

      private func internalAuthURLPresenterTests(useDefaultUIDelegate: Bool) throws {
        let presenterExpectation = expectation(description: "presentation expectation")
        let presenter = AuthURLPresenter()
        presenter.fakeUIDelegate = FakeUIDelegate(presenter, presenterExpectation)

        let presenterURL = try XCTUnwrap(URL(string: "https://presenter.url"))
        let uiDelegate = useDefaultUIDelegate ? AuthDefaultUIDelegate(withViewController: nil) : nil

        let callbackMatcherExpectation = expectation(description: "callback matcher expectation")
        let callbackMatcher: (URL?) -> Bool = { callbackURL in
          XCTAssertEqual(callbackURL, presenterURL)
          callbackMatcherExpectation.fulfill()
          return true
        }

        let completionExpectation = expectation(description: "completion expectation")
        let completion: (URL?, Error?) -> Void = { callbackURL, error in
          XCTAssertEqual(callbackURL, presenterURL)
          XCTAssertNil(error)
          completionExpectation.fulfill()
        }

        // Present the content.
        presenter.present(presenterURL,
                          uiDelegate: uiDelegate,
                          callbackScheme: "https",
                          prefersEphemeralSession: false,
                          callbackMatcher: callbackMatcher,
                          completion: completion)

        // Close the presented content and trigger callbacks. The presenter records the
        // presentation on the Auth work queue, so check on that queue.
        kAuthGlobalWorkQueue.sync {
          XCTAssertTrue(presenter.canHandle(url: presenterURL))
        }

        waitForExpectations(timeout: 5)

        class FakeUIDelegate: NSObject, AuthUIDelegate {
          func present(_ viewControllerToPresent: UIViewController,
                       animated flag: Bool,
                       completion: (() -> Void)? = nil) {
            let navigationController = viewControllerToPresent as? UINavigationController
            let webViewController = navigationController?.viewControllers
              .first as? AuthWebViewController
            let delegate = webViewController?.delegate as? AuthURLPresenter
            XCTAssertEqual(delegate, presenter)
            presenterExpectation.fulfill()
          }

          func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
            XCTFail("implement me")
          }

          init(_ presenter: AuthURLPresenter, _ expectation: XCTestExpectation) {
            self.presenter = presenter
            presenterExpectation = expectation
          }

          let presenter: AuthURLPresenter
          let presenterExpectation: XCTestExpectation
        }
      }
    }

  #else

    class AuthURLPresenterTests: XCTestCase {
      private static let kCallbackScheme = "app-1-123456789-ios-123abc456def"
      private let presentURL = URL(string: "https://example.firebaseapp.com/__/auth/handler")!
      private let callbackURL =
        URL(string: "\(kCallbackScheme)://firebaseauth/link?deep_link_id=callback")!

      private var presenter: AuthURLPresenter!
      private var recorder: SessionRecorder!
      private var window: UIWindow?

      override func setUp() {
        super.setUp()
        let recorder = SessionRecorder()
        let presenter = AuthURLPresenter()
        window = UIWindow()
        presenter.sessionFactory = { url, callbackScheme, completion in
          let session = FakeSession(url: url,
                                    callbackScheme: callbackScheme,
                                    completion: completion,
                                    recorder: recorder)
          recorder.sessions.append(session)
          return session
        }
        presenter.anchorProvider = { [weak self] uiDelegate in
          recorder.anchorRequests.append(uiDelegate)
          return self?.window
        }
        self.recorder = recorder
        self.presenter = presenter
      }

      override func tearDown() {
        presenter = nil
        recorder = nil
        window = nil
        super.tearDown()
      }

      /// Tests that presenting creates and starts one session with the URL and callback scheme.
      @MainActor func testPresentStartsSession() throws {
        recorder.started = expectation(description: "session started")
        let uiDelegate = UnusedUIDelegate()

        presenter.present(presentURL,
                          uiDelegate: uiDelegate,
                          callbackScheme: Self.kCallbackScheme,
                          prefersEphemeralSession: false,
                          callbackMatcher: { _ in true },
                          completion: { _, _ in })
        waitForExpectations(timeout: 5)

        XCTAssertEqual(recorder.sessions.count, 1)
        let session = try XCTUnwrap(recorder.sessions.first)
        XCTAssertEqual(session.url, presentURL)
        XCTAssertEqual(session.callbackScheme, Self.kCallbackScheme)
        XCTAssertEqual(session.startCount, 1)
        XCTAssertTrue(session.startedOnMainThread)
        XCTAssertTrue(session.presentationContextProvider === presenter)
        XCTAssertEqual(session.ephemeralSettings, [false])

        // The UI delegate is only used to find the window.
        XCTAssertEqual(recorder.anchorRequests.count, 1)
        XCTAssertTrue(recorder.anchorRequests.first as? UnusedUIDelegate === uiDelegate)
        let systemSession = ASWebAuthenticationSession(url: presentURL,
                                                       callbackURLScheme: Self.kCallbackScheme,
                                                       completionHandler: { _, _ in })
        XCTAssertEqual(presenter.presentationAnchor(for: systemSession), window)
      }

      /// Tests that a nil UI delegate still starts a session.
      func testPresentWithNilUIDelegate() throws {
        recorder.started = expectation(description: "session started")

        presenter.present(presentURL,
                          uiDelegate: nil,
                          callbackScheme: Self.kCallbackScheme,
                          prefersEphemeralSession: false,
                          callbackMatcher: { _ in true },
                          completion: { _, _ in })
        waitForExpectations(timeout: 5)

        XCTAssertEqual(recorder.sessions.count, 1)
        XCTAssertEqual(recorder.anchorRequests.count, 1)
        XCTAssertNil(try XCTUnwrap(recorder.anchorRequests.first))
      }

      /// Tests that an ephemeral session is requested when asked for.
      func testPresentWithEphemeralSession() throws {
        recorder.started = expectation(description: "session started")

        presenter.present(presentURL,
                          uiDelegate: nil,
                          callbackScheme: Self.kCallbackScheme,
                          prefersEphemeralSession: true,
                          callbackMatcher: { _ in true },
                          completion: { _, _ in })
        waitForExpectations(timeout: 5)

        XCTAssertEqual(try XCTUnwrap(recorder.sessions.first).ephemeralSettings, [true])
      }

      /// Tests that a callback URL accepted by the matcher completes the presentation.
      func testCallbackSuccess() throws {
        recorder.started = expectation(description: "session started")
        let matcherExpectation = expectation(description: "callback matcher")
        let completionExpectation = expectation(description: "completion")
        let callbackURL = self.callbackURL

        presenter.present(presentURL,
                          uiDelegate: nil,
                          callbackScheme: Self.kCallbackScheme,
                          prefersEphemeralSession: false,
                          callbackMatcher: { url in
                            XCTAssertEqual(url, callbackURL)
                            matcherExpectation.fulfill()
                            return true
                          },
                          completion: { url, error in
                            XCTAssertEqual(url, callbackURL)
                            XCTAssertNil(error)
                            completionExpectation.fulfill()
                          })
        wait(for: [try XCTUnwrap(recorder.started)], timeout: 5)

        try XCTUnwrap(recorder.sessions.first).completion(callbackURL, nil)
        waitForExpectations(timeout: 5)
      }

      /// Tests that a callback URL rejected by the matcher fails the presentation and is not
      /// passed on, and that the presenter can be used again afterwards.
      func testMismatchedCallbackURL() throws {
        recorder.started = expectation(description: "session started")
        let completionExpectation = expectation(description: "completion")

        presenter.present(presentURL,
                          uiDelegate: nil,
                          callbackScheme: Self.kCallbackScheme,
                          prefersEphemeralSession: false,
                          callbackMatcher: { _ in false },
                          completion: { url, error in
                            XCTAssertNil(url)
                            XCTAssertEqual((error as? NSError)?.code,
                                           AuthErrorCode.webSignInUserInteractionFailure.rawValue)
                            completionExpectation.fulfill()
                          })
        wait(for: [try XCTUnwrap(recorder.started)], timeout: 5)

        try XCTUnwrap(recorder.sessions.first).completion(callbackURL, nil)
        wait(for: [completionExpectation], timeout: 5)

        recorder.started = expectation(description: "second session started")
        presenter.present(presentURL,
                          uiDelegate: nil,
                          callbackScheme: Self.kCallbackScheme,
                          prefersEphemeralSession: false,
                          callbackMatcher: { _ in true },
                          completion: { _, _ in })
        waitForExpectations(timeout: 5)
        XCTAssertEqual(recorder.sessions.count, 2)
      }

      /// Tests that a second presentation is rejected while one is active, and that the first one
      /// still completes.
      func testConcurrentPresentationIsRejected() throws {
        recorder.started = expectation(description: "session started")
        let firstCompletion = expectation(description: "first completion")
        let secondCompletion = expectation(description: "second completion")
        let callbackURL = self.callbackURL

        presenter.present(presentURL,
                          uiDelegate: nil,
                          callbackScheme: Self.kCallbackScheme,
                          prefersEphemeralSession: false,
                          callbackMatcher: { _ in true },
                          completion: { url, error in
                            XCTAssertEqual(url, callbackURL)
                            XCTAssertNil(error)
                            firstCompletion.fulfill()
                          })
        wait(for: [try XCTUnwrap(recorder.started)], timeout: 5)

        presenter.present(presentURL,
                          uiDelegate: nil,
                          callbackScheme: Self.kCallbackScheme,
                          prefersEphemeralSession: false,
                          callbackMatcher: { _ in true },
                          completion: { url, error in
                            XCTAssertTrue(Thread.isMainThread)
                            XCTAssertNil(url)
                            XCTAssertEqual((error as? NSError)?.code,
                                           AuthErrorCode.webContextCancelled.rawValue)
                            secondCompletion.fulfill()
                          })
        wait(for: [secondCompletion], timeout: 5)
        XCTAssertEqual(recorder.sessions.count, 1)

        try XCTUnwrap(recorder.sessions.first).completion(callbackURL, nil)
        wait(for: [firstCompletion], timeout: 5)
      }

      /// Tests that the user cancelling the session is reported as a cancelled web context.
      func testUserCancellation() throws {
        let error = NSError(domain: ASWebAuthenticationSessionErrorDomain,
                            code: ASWebAuthenticationSessionError.canceledLogin.rawValue)
        try checkSessionError(error, expectedCode: .webContextCancelled)
      }

      /// Tests that other session errors are reported as a web sign-in failure.
      func testOtherSessionError() throws {
        let error = NSError(
          domain: ASWebAuthenticationSessionErrorDomain,
          code: ASWebAuthenticationSessionError.presentationContextInvalid.rawValue
        )
        try checkSessionError(error, expectedCode: .webSignInUserInteractionFailure)
      }

      /// Tests that a session that fails to start fails the presentation.
      func testSessionFailsToStart() throws {
        recorder.startResult = false
        try checkPresentationFails(callbackScheme: Self.kCallbackScheme)
        XCTAssertEqual(recorder.sessions.count, 1)

        // The presenter can be used again afterwards.
        recorder.startResult = true
        recorder.started = expectation(description: "second session started")
        presenter.present(presentURL,
                          uiDelegate: nil,
                          callbackScheme: Self.kCallbackScheme,
                          prefersEphemeralSession: false,
                          callbackMatcher: { _ in true },
                          completion: { _, _ in })
        waitForExpectations(timeout: 5)
        XCTAssertEqual(recorder.sessions.count, 2)
      }

      /// Tests that an empty callback scheme fails the presentation without creating a session.
      func testEmptyCallbackScheme() throws {
        try checkPresentationFails(callbackScheme: "")
        XCTAssertTrue(recorder.sessions.isEmpty)
      }

      /// Tests that having no window fails the presentation without creating a session.
      func testNoPresentationAnchor() throws {
        window = nil
        try checkPresentationFails(callbackScheme: Self.kCallbackScheme)
        XCTAssertTrue(recorder.sessions.isEmpty)
      }

      /// Tests that a matching URL passed to `canHandle(url:)` is not handled and does not complete
      /// the presentation; only the session does.
      func testCanHandleDoesNotCompletePresentation() throws {
        recorder.started = expectation(description: "session started")
        let completionExpectation = expectation(description: "completion")
        let callbackURL = self.callbackURL
        let otherURL = try XCTUnwrap(URL(string: "https://example.com"))
        let completionCount = Counter()

        presenter.present(presentURL,
                          uiDelegate: nil,
                          callbackScheme: Self.kCallbackScheme,
                          prefersEphemeralSession: false,
                          callbackMatcher: { $0 == callbackURL },
                          completion: { url, error in
                            completionCount.increment()
                            XCTAssertEqual(url, callbackURL)
                            XCTAssertNil(error)
                            completionExpectation.fulfill()
                          })
        wait(for: [try XCTUnwrap(recorder.started)], timeout: 5)

        kAuthGlobalWorkQueue.sync {
          XCTAssertFalse(presenter.canHandle(url: callbackURL))
          XCTAssertFalse(presenter.canHandle(url: otherURL))
        }
        kAuthGlobalWorkQueue.sync {}
        XCTAssertEqual(completionCount.value, 0)

        try XCTUnwrap(recorder.sessions.first).completion(callbackURL, nil)
        wait(for: [completionExpectation], timeout: 5)
        XCTAssertEqual(completionCount.value, 1)

        kAuthGlobalWorkQueue.sync {
          XCTAssertFalse(presenter.canHandle(url: callbackURL))
        }
      }

      /// Tests that a second result from a session that has already finished is ignored.
      func testLateSessionResultIsIgnored() throws {
        recorder.started = expectation(description: "session started")
        let completionExpectation = expectation(description: "completion")
        let completionCount = Counter()

        presenter.present(presentURL,
                          uiDelegate: nil,
                          callbackScheme: Self.kCallbackScheme,
                          prefersEphemeralSession: false,
                          callbackMatcher: { _ in true },
                          completion: { _, _ in
                            completionCount.increment()
                            completionExpectation.fulfill()
                          })
        wait(for: [try XCTUnwrap(recorder.started)], timeout: 5)

        let session = try XCTUnwrap(recorder.sessions.first)
        session.completion(callbackURL, nil)
        wait(for: [completionExpectation], timeout: 5)
        session.completion(callbackURL, nil)
        kAuthGlobalWorkQueue.sync {}
        XCTAssertEqual(completionCount.value, 1)
      }

      // MARK: Helpers

      private func checkSessionError(_ sessionError: Error,
                                     expectedCode: AuthErrorCode) throws {
        recorder.started = expectation(description: "session started")
        let completionExpectation = expectation(description: "completion")

        presenter.present(presentURL,
                          uiDelegate: nil,
                          callbackScheme: Self.kCallbackScheme,
                          prefersEphemeralSession: false,
                          callbackMatcher: { _ in
                            XCTFail("The matcher should not be called for an error.")
                            return true
                          },
                          completion: { url, error in
                            XCTAssertNil(url)
                            XCTAssertEqual((error as? NSError)?.code, expectedCode.rawValue)
                            completionExpectation.fulfill()
                          })
        wait(for: [try XCTUnwrap(recorder.started)], timeout: 5)

        try XCTUnwrap(recorder.sessions.first).completion(nil, sessionError)
        wait(for: [completionExpectation], timeout: 5)
      }

      private func checkPresentationFails(callbackScheme: String) throws {
        let completionExpectation = expectation(description: "completion")

        presenter.present(presentURL,
                          uiDelegate: nil,
                          callbackScheme: callbackScheme,
                          prefersEphemeralSession: false,
                          callbackMatcher: { _ in true },
                          completion: { url, error in
                            XCTAssertNil(url)
                            XCTAssertEqual((error as? NSError)?.code,
                                           AuthErrorCode.webSignInUserInteractionFailure.rawValue)
                            completionExpectation.fulfill()
                          })
        wait(for: [completionExpectation], timeout: 5)
      }

      /// Records the sessions the presenter creates. Only used on the main thread.
      private class SessionRecorder {
        var sessions: [FakeSession] = []
        var anchorRequests: [AuthUIDelegate?] = []
        var startResult = true
        var started: XCTestExpectation?
      }

      private class FakeSession: AuthWebAuthenticationSession {
        weak var presentationContextProvider: ASWebAuthenticationPresentationContextProviding?
        var prefersEphemeralWebBrowserSession = false {
          didSet { ephemeralSettings.append(prefersEphemeralWebBrowserSession) }
        }

        /// Every value the presenter set on `prefersEphemeralWebBrowserSession`, in order.
        var ephemeralSettings: [Bool] = []
        var startCount = 0
        var startedOnMainThread = false

        let url: URL
        let callbackScheme: String
        let completion: (URL?, Error?) -> Void
        let recorder: SessionRecorder

        init(url: URL, callbackScheme: String, completion: @escaping (URL?, Error?) -> Void,
             recorder: SessionRecorder) {
          self.url = url
          self.callbackScheme = callbackScheme
          self.completion = completion
          self.recorder = recorder
        }

        func start() -> Bool {
          startCount += 1
          startedOnMainThread = Thread.isMainThread
          recorder.started?.fulfill()
          return recorder.startResult
        }

        func cancel() {
          XCTFail("The presenter does not cancel sessions.")
        }
      }

      private class UnusedUIDelegate: NSObject, AuthUIDelegate {
        func present(_ viewControllerToPresent: UIViewController, animated flag: Bool,
                     completion: (() -> Void)? = nil) {
          XCTFail("The UI delegate should not be asked to present.")
        }

        func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
          XCTFail("The UI delegate should not be asked to dismiss.")
        }
      }

      private class Counter {
        private let lock = NSLock()
        private var count = 0

        var value: Int {
          lock.lock()
          defer { lock.unlock() }
          return count
        }

        func increment() {
          lock.lock()
          count += 1
          lock.unlock()
        }
      }
    }

  #endif
#endif
