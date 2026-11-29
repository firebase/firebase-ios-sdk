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
  import Foundation
  import XCTest

  @testable import FirebaseAuth
  @_spi(FirebaseCoreInternal) import FirebaseCore

  class AuthAPNSTokenManagerTests: XCTestCase {
    private var fakeApplication: FakeApplication?
    var manager: AuthAPNSTokenManager?
    let data = "qwerty".data(using: .utf8)
    let kRegistrationTimeout = 0.5
    let error = NSError(domain: "dummy", code: 1)

    override func setUp() {
      fakeApplication = FakeApplication()
      manager = AuthAPNSTokenManager(withApplication: fakeApplication!)
    }

    /** @fn testSetToken
        @brief Tests setting and getting the `token` property.
     */
    func testSetToken() throws {
      XCTAssertNil(manager?.token)
      manager?.token = AuthAPNSToken(withData: data!, type: .prod)
      let managerToken = try XCTUnwrap(manager?.token)
      XCTAssertEqual(managerToken.data, data)
      XCTAssertEqual(managerToken.type, .prod)
      manager?.token = nil
      XCTAssertNil(manager?.token)
    }

    /** @fn testDetectTokenType
        @brief Tests automatic detection of token type.
     */
    func testDetectTokenType() throws {
      XCTAssertNil(manager?.token)
      manager?.token = AuthAPNSToken(withData: data!, type: .unknown)
      let managerToken = try XCTUnwrap(manager?.token)
      XCTAssertEqual(managerToken.data, data)
      XCTAssertNotEqual(managerToken.type, .unknown)
    }

    /** @fn testCallback
        @brief Tests callbacks are called.
     */
    func testCallback() throws {
      let expectation = self.expectation(description: #function)
      XCTAssertFalse(fakeApplication!.registerCalled)
      let firstCallbackCalled = UnfairLock(false)
      let manager = try XCTUnwrap(manager)
      manager.getTokenInternal { result in
        firstCallbackCalled.withLock { $0 = true }
        switch result {
        case let .success(token):
          XCTAssertEqual(token.data, self.data)
          XCTAssertEqual(token.type, .sandbox)
        case let .failure(error):
          XCTFail("Unexpected error: \(error)")
        }
      }
      XCTAssertFalse(firstCallbackCalled.value())

      // Add second callback, which is yet to be called either.
      let secondCallbackCalled = UnfairLock(false)
      manager.getTokenInternal { result in
        secondCallbackCalled.withLock { $0 = true }
        switch result {
        case let .success(token):
          XCTAssertEqual(token.data, self.data)
          XCTAssertEqual(token.type, .sandbox)
        case let .failure(error):
          XCTFail("Unexpected error: \(error)")
        }
      }
      XCTAssertFalse(secondCallbackCalled.value())

      // Setting nil token shouldn't trigger either callbacks.
      manager.token = nil
      XCTAssertFalse(firstCallbackCalled.value())
      XCTAssertFalse(secondCallbackCalled.value())
      XCTAssertNil(manager.token)

      // Setting a real token should trigger both callbacks.
      manager.token = AuthAPNSToken(withData: data!, type: .sandbox)
      XCTAssertTrue(firstCallbackCalled.value())
      XCTAssertTrue(secondCallbackCalled.value())
      XCTAssertEqual(manager.token?.data, data)
      XCTAssertEqual(manager.token?.type, .sandbox)

      // Add third callback, which should be called back immediately.
      let thirdCallbackCalled = UnfairLock(false)
      manager.getTokenInternal { result in
        thirdCallbackCalled.withLock { $0 = true }
        switch result {
        case let .success(token):
          XCTAssertEqual(token.data, self.data)
          XCTAssertEqual(token.type, .sandbox)
        case let .failure(error):
          XCTFail("Unexpected error: \(error)")
        }
      }
      XCTAssertTrue(thirdCallbackCalled.value())

      // In the main thread, Verify the that the fake `registerForRemoteNotifications` was called.
      DispatchQueue.main.async {
        XCTAssertTrue(self.fakeApplication!.registerCalled)
        expectation.fulfill()
      }
      waitForExpectations(timeout: 5)
    }

    /** @fn testTimeout
        @brief Tests callbacks can be timed out.
     */
    func testTimeout() throws {
      // Set up timeout.
      manager = AuthAPNSTokenManager(
        withApplication: fakeApplication!,
        timeout: kRegistrationTimeout
      )
      let manager = try XCTUnwrap(manager)
      XCTAssertGreaterThan(try XCTUnwrap(manager.timeout), 0)

      // Add callback to time out.
      let expectation = self.expectation(description: #function)
      manager.getTokenInternal { result in
        switch result {
        case let .success(token):
          XCTFail("Unexpected success: \(token)")
        case let .failure(error):
          XCTAssertEqual(
            error as NSError,
            AuthErrorUtils.missingAppTokenError(underlyingError: nil) as NSError
          )
        }
        expectation.fulfill()
      }
      // Time out.
      waitForExpectations(timeout: 2)

      // In the main thread, Verify the that the fake `registerForRemoteNotifications` was called.
      let expectation2 = self.expectation(description: "registerCalled")
      DispatchQueue.main.async {
        XCTAssertTrue(self.fakeApplication!.registerCalled)
        expectation2.fulfill()
      }
      // Calling cancel afterwards should have no effect.
      manager.cancel(withError: NSError(domain: "dummy", code: 1))
      waitForExpectations(timeout: 5)
    }

    /** @fn testMultipleCallbacksTimeout
        @brief Tests all pending callbacks are called when registration times out.
     */
    func testMultipleCallbacksTimeout() throws {
      manager = AuthAPNSTokenManager(
        withApplication: fakeApplication!,
        timeout: kRegistrationTimeout
      )
      let manager = try XCTUnwrap(manager)
      let expectation = self.expectation(description: #function)
      expectation.expectedFulfillmentCount = 2
      let callbackCount = UnfairLock(0)

      for _ in 0 ..< 2 {
        manager.getTokenInternal { result in
          switch result {
          case let .success(token):
            XCTFail("Unexpected success: \(token)")
          case let .failure(error):
            XCTAssertEqual(
              error as NSError,
              AuthErrorUtils.missingAppTokenError(underlyingError: nil) as NSError
            )
          }
          callbackCount.withLock { $0 += 1 }
          expectation.fulfill()
        }
      }

      waitForExpectations(timeout: 2)
      XCTAssertEqual(callbackCount.value(), 2)
    }

    /** @fn testOldTimeoutDoesNotCancelNewRequest
        @brief Tests a timeout from a cancelled request cannot complete a later request.
     */
    func testOldTimeoutDoesNotCancelNewRequest() throws {
      let timeout: TimeInterval = 1
      manager = AuthAPNSTokenManager(
        withApplication: fakeApplication!,
        timeout: timeout
      )
      let manager = try XCTUnwrap(manager)
      let expectedError = error

      let firstRequestCanceled = expectation(description: "firstRequestCanceled")
      let secondCallbackCalled = UnfairLock(false)

      manager.getTokenInternal { result in
        switch result {
        case let .success(token):
          XCTFail("Unexpected success: \(token)")
        case let .failure(error):
          XCTAssertEqual(error as NSError, expectedError)
        }
        firstRequestCanceled.fulfill()
      }

      // Start the second request before the first request's timeout fires, so the old
      // timeout would incorrectly match it if requests were compared by callback count.
      let noEarlyCallback = expectation(description: "noEarlyCallback")

      DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
        manager.cancel(withError: expectedError)

        manager.getTokenInternal { result in
          secondCallbackCalled.withLock { $0 = true }

          switch result {
          case let .success(token):
            XCTFail("Unexpected success: \(token)")
          case let .failure(error):
            XCTAssertEqual(error as NSError, expectedError)
          }
        }
      }

      DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) {
        XCTAssertFalse(secondCallbackCalled.value())
        manager.cancel(withError: expectedError)
        noEarlyCallback.fulfill()
      }

      waitForExpectations(timeout: 2)
    }

    /** @fn testGetTokenTimeoutWithMultipleWaiters
        @brief Tests concurrent async callers complete when registration times out.
     */
    func testGetTokenTimeoutWithMultipleWaiters() async throws {
      manager = AuthAPNSTokenManager(
        withApplication: fakeApplication!,
        timeout: kRegistrationTimeout
      )
      let manager = try XCTUnwrap(manager)

      async let firstResult = getTokenResult(from: manager)
      async let secondResult = getTokenResult(from: manager)

      let results = await [firstResult, secondResult]
      for result in results {
        switch result {
        case let .success(token):
          XCTFail("Unexpected success: \(token)")
        case let .failure(error):
          XCTAssertEqual(
            error as NSError,
            AuthErrorUtils.missingAppTokenError(underlyingError: nil) as NSError
          )
        }
      }
    }

    /** @fn testConcurrentGetTokenInternalCallbacksAllCompleteOnTimeout
        @brief Tests that concurrent callers to `getTokenInternal` across multiple threads do not
            drop callbacks when registration times out.
     */
    func testConcurrentGetTokenInternalCallbacksAllCompleteOnTimeout() throws {
      let waiterCount = 50
      manager = AuthAPNSTokenManager(
        withApplication: fakeApplication!,
        timeout: 0.05
      )
      let manager = try XCTUnwrap(manager)
      let expectation = self.expectation(description: #function)
      expectation.expectedFulfillmentCount = waiterCount

      DispatchQueue.concurrentPerform(iterations: waiterCount) { _ in
        manager.getTokenInternal { result in
          switch result {
          case let .success(token):
            XCTFail("Unexpected success: \(token)")
          case let .failure(error):
            XCTAssertEqual(
              error as NSError,
              AuthErrorUtils.missingAppTokenError(underlyingError: nil) as NSError
            )
          }
          expectation.fulfill()
        }
      }

      waitForExpectations(timeout: 2)
    }

    /** @fn testPendingCallbackCompletesAfterManagerIsReleased
        @brief Tests that a pending callback still gets the timeout error when the caller releases
            its reference to the manager before the deadline.
     */
    func testPendingCallbackCompletesAfterManagerIsReleased() {
      let expectation = self.expectation(description: #function)
      var tokenManager: AuthAPNSTokenManager? = AuthAPNSTokenManager(
        withApplication: fakeApplication!,
        timeout: kRegistrationTimeout
      )
      tokenManager?.getTokenInternal { result in
        switch result {
        case let .success(token):
          XCTFail("Unexpected success: \(token)")
        case let .failure(error):
          XCTAssertEqual(
            error as NSError,
            AuthErrorUtils.missingAppTokenError(underlyingError: nil) as NSError
          )
        }
        expectation.fulfill()
      }
      // Release the only reference outside the manager before the timeout fires.
      tokenManager = nil
      waitForExpectations(timeout: 2)
    }

    /** @fn testCancel
        @brief Tests cancelling the pending callbacks.
     */
    func testCancel() throws {
      // Set up timeout.
      manager = AuthAPNSTokenManager(
        withApplication: fakeApplication!,
        timeout: kRegistrationTimeout
      )
      let manager = try XCTUnwrap(manager)
      XCTAssertGreaterThan(try XCTUnwrap(manager.timeout), 0)

      // Add callback to cancel.
      let callbackCalled = UnfairLock(false)
      manager.getTokenInternal { result in
        switch result {
        case let .success(token):
          XCTFail("Unexpected success: \(token)")
        case let .failure(error):
          XCTAssertEqual(error as NSError, self.error as NSError)
        }
        XCTAssertFalse(callbackCalled.value()) // verify callback is not called twice
        callbackCalled.withLock { $0 = true }
      }
      XCTAssertFalse(callbackCalled.value())

      // Call cancel.
      manager.cancel(withError: error)

      // In the main thread, Verify the that the fake `registerForRemoteNotifications` was called.
      let expectation2 = expectation(description: "registerCalled")
      DispatchQueue.main.async {
        XCTAssertTrue(self.fakeApplication!.registerCalled)
        expectation2.fulfill()
      }

      // Calling cancel afterwards should have no effect.
      manager.cancel(withError: error)
      waitForExpectations(timeout: 5)
    }

    private class FakeApplication: NSObject, AuthAPNSTokenApplication {
      var registerCalled = false
      func registerForRemoteNotifications() {
        registerCalled = true
      }
    }

    private func getTokenResult(from manager: AuthAPNSTokenManager) async ->
      Result<AuthAPNSToken, Error> {
      do {
        return try .success(await manager.getToken())
      } catch {
        return .failure(error)
      }
    }
  }
#endif
