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

import FirebaseCore
import FirebaseMessaging
import XCTest

/// Base class for tests that send requests to the FCM backend.
///
/// The tests need a `GoogleService-Info.plist` for a real Firebase project in
/// `TestConfig/MessagingHostedTests`, and are skipped without one. Set
/// `TEST_RUNNER_FCM_INTEGRATION_TESTS_REQUIRED=1` in xcodebuild's environment, as CI does, to make
/// them fail instead.
class MessagingIntegrationTestCase: XCTestCase {
  /// How long to wait for a request to the FCM backend. This is the SDK's own limit for each
  /// request. Topic requests sometimes take more than 10 seconds.
  static let requestTimeout: TimeInterval = 60

  var messaging: Messaging!

  override func setUpWithError() throws {
    try super.setUpWithError()
    try Self.configureFirebaseIfNeeded()
    messaging = Messaging.messaging()
    // fake APNS Token
    messaging.apnsToken = "eb706b132b2f9270faac751e4ceab283f1803b729ac1dd399db3fd2a98bb101b"
      .data(using: .utf8)
  }

  override func tearDown() {
    messaging = nil
    super.tearDown()
  }

  /// Requests the default FCM token, and fails the test if there isn't one.
  func assertDefaultToken() {
    let expectation = self.expectation(description: "getToken")
    (messaging as LegacyMessaging).token { token, error in
      XCTAssertNil(error)
      XCTAssertNotNil(token)
      expectation.fulfill()
    }
    wait(for: [expectation], timeout: Self.requestTimeout)
  }

  /// Calls `delete`, and fails the test if it completes with an error other than HTTP 404.
  ///
  /// For the first few seconds after a new device registers, the FCM backend can respond to a
  /// request to delete its token with HTTP 404, even after it has accepted another one. CI starts
  /// with a new device, and `Messaging.deleteData()` makes the next test start with one, so retry
  /// until the backend has caught up.
  ///
  /// - Returns: `true` if `delete` succeeded, or `false` if it failed or timed out.
  func assertDeleteSucceeds(_ delete: (@escaping @Sendable (Error?) -> Void) -> Void) -> Bool {
    let deadline = Date(timeIntervalSinceNow: Self.requestTimeout)
    while true {
      let finished = XCTestExpectation(description: "Delete finished")
      let succeeded = XCTestExpectation(description: "Delete succeeded")
      let shouldRetry = XCTestExpectation(description: "Delete should be retried")
      let canRetry = Date() < deadline
      delete { error in
        if canRetry, Self.isNotFound(error) {
          print("The FCM backend responded to a delete with HTTP 404. Retrying.")
          shouldRetry.fulfill()
        } else {
          XCTAssertNil(error)
          if error == nil {
            succeeded.fulfill()
          }
        }
        finished.fulfill()
      }
      wait(for: [finished], timeout: Self.requestTimeout)
      guard XCTWaiter().wait(for: [shouldRetry], timeout: 0) == .completed else {
        return XCTWaiter().wait(for: [succeeded], timeout: 0) == .completed
      }
      RunLoop.current.run(until: Date(timeIntervalSinceNow: 1))
    }
  }

  /// The SDK reports an HTTP 404 with a general error code, and only describes the response in the
  /// failure reason.
  private static func isNotFound(_ error: Error?) -> Bool {
    let failureReason = (error as NSError?)?.localizedFailureReason
    return failureReason?.contains("Status Code: 404") ?? false
  }

  private static func configureFirebaseIfNeeded() throws {
    guard FirebaseApp.app() == nil else { return }
    // The plist is in the test bundle, not the host app, so `FirebaseApp.configure()` can't find
    // it.
    let bundle = Bundle(for: MessagingIntegrationTestCase.self)
    guard let path = bundle.path(forResource: "GoogleService-Info", ofType: "plist"),
          let options = FirebaseOptions(contentsOfFile: path) else {
      let message = "These tests need TestConfig/MessagingHostedTests/GoogleService-Info.plist."
      if ProcessInfo.processInfo.environment["FCM_INTEGRATION_TESTS_REQUIRED"] == "1" {
        throw MissingConfigurationError(description: message)
      }
      throw XCTSkip(message)
    }
    FirebaseApp.configure(options: options)
  }
}

private struct MissingConfigurationError: Error, CustomStringConvertible {
  let description: String
}

/// The deprecated FCM token APIs. Calling them through a protocol avoids deprecation warnings,
/// which the hosted tests treat as errors.
protocol LegacyMessaging {
  static var registrationTokenRefreshed: Notification.Name { get }
  func token(completion: @escaping @Sendable (String?, Error?) -> Void)
  func deleteToken(completion: @escaping @Sendable (Error?) -> Void)
  func retrieveFCMToken(forSenderID senderID: String,
                        completion: @escaping @Sendable (String?, Error?) -> Void)
  func deleteFCMToken(forSenderID senderID: String,
                      completion: @escaping @Sendable (Error?) -> Void)
}

extension Messaging: LegacyMessaging {
  @available(*, deprecated)
  static var registrationTokenRefreshed: Notification.Name {
    .MessagingRegistrationTokenRefreshed
  }
}
