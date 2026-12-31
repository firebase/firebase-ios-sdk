/*
 * Copyright 2020 Google LLC
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

// macOS requests a user password when accessing the Keychain for the first time,
// so the tests may fail. Disable integration tests on macOS so far.
// TODO: Configure the tests to run on macOS without requesting the keychain password.
#if !os(OSX)
  import FirebaseCore
  import FirebaseMessaging
  import XCTest

  // This class should be only used once to ensure the test is independent
  class fakeAppDelegate: NSObject, MessagingDelegate {
    var messaging = Messaging.messaging()
    var delegateIsCalled = false

    func messaging(_: Messaging, didReceiveRegistrationToken _: String?) {
      delegateIsCalled = true
    }
  }

  class FIRMessagingTokenRefreshTests: MessagingIntegrationTestCase {
    func testDeleteTokenWithTokenRefreshDelegatesAndNotifications() {
      assertTokenWithAuthorizedEntity()

      let notificationExpectation = expectation(
        forNotification: tokenRefreshedNotification,
        object: nil,
        handler: nil
      )

      let testDelegate = fakeAppDelegate()
      messaging.delegate = testDelegate
      testDelegate.delegateIsCalled = false

      assertDeleteSucceeds { completion in
        (messaging as LegacyMessaging).deleteFCMToken(
          forSenderID: tokenAuthorizedEntity(),
          completion: completion
        )
      }
      wait(for: [notificationExpectation], timeout: Self.requestTimeout)
      XCTAssertTrue(testDelegate.delegateIsCalled)
    }

    func testDeleteDefaultTokenWithTokenRefreshDelegatesAndNotifications() {
      assertDefaultToken()

      let notificationExpectation = expectation(
        forNotification: tokenRefreshedNotification,
        object: nil,
        handler: nil
      )

      let testDelegate = fakeAppDelegate()
      messaging.delegate = testDelegate
      testDelegate.delegateIsCalled = false
      assertDeleteSucceeds { completion in
        (messaging as LegacyMessaging).deleteToken(completion: completion)
      }
      wait(for: [notificationExpectation], timeout: Self.requestTimeout)
      XCTAssertTrue(testDelegate.delegateIsCalled)
    }

    func testDeleteDataWithTokenRefreshDelegatesAndNotifications() {
      assertDefaultToken()

      let notificationExpectation = expectation(
        forNotification: tokenRefreshedNotification,
        object: nil,
        handler: nil
      )

      let testDelegate = fakeAppDelegate()
      messaging.delegate = testDelegate
      testDelegate.delegateIsCalled = false

      assertDeleteSucceeds { completion in
        messaging.deleteData(completion: completion)
      }
      wait(for: [notificationExpectation], timeout: Self.requestTimeout)
      XCTAssertTrue(testDelegate.delegateIsCalled)
    }

    // pragma mark - Helpers
    var tokenRefreshedNotification: Notification.Name {
      return (Messaging.self as LegacyMessaging.Type).registrationTokenRefreshed
    }

    func assertTokenWithAuthorizedEntity() {
      let expectation = self.expectation(description: "tokenWithAuthorizedEntity")

      (messaging as LegacyMessaging)
        .retrieveFCMToken(forSenderID: tokenAuthorizedEntity()) { token, error in
          XCTAssertNil(error)
          XCTAssertNotNil(token)
          expectation.fulfill()
        }
      wait(for: [expectation], timeout: Self.requestTimeout)
    }

    func tokenAuthorizedEntity() -> String {
      guard let app = FirebaseApp.app() else {
        return ""
      }
      return app.options.gcmSenderID
    }
  }
#endif // !os(OSX)
