/*
 * Copyright 2021 Google LLC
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

import FirebaseCore
import FirebaseMessaging
import XCTest

class FIRMessagingPubSubTest: MessagingIntegrationTestCase {
  // TODO(#17322): Run these tests again when the FCM backend accepts topic requests after
  // `Messaging.deleteData()` (b/601891884), which another test in this target calls.
  override func setUpWithError() throws {
    throw XCTSkip("Topic requests can fail after Messaging.deleteData(). See #17322.")
  }

  func testSubscribeTopic() {
    let expectation = self.expectation(description: "Successfully subscribe topic")
    assertDefaultToken()

    messaging.subscribe(toTopic: "cat_video") { error in
      XCTAssertNil(error)
      expectation.fulfill()
    }
    wait(for: [expectation], timeout: Self.requestTimeout)
  }

  func testUnsubscribeTopic() {
    let expectation = self.expectation(description: "Successfully unsubscribe topic")
    assertDefaultToken()

    messaging.unsubscribe(fromTopic: "cat_video") { error in
      XCTAssertNil(error)
      expectation.fulfill()
    }
    wait(for: [expectation], timeout: Self.requestTimeout)
  }
}
