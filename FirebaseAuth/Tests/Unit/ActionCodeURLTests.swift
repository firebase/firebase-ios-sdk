// Copyright 2025 Google LLC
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

@testable import FirebaseAuth
import Foundation
import XCTest

/// Unit tests for ActionCodeURL
class ActionCodeURLTests: XCTestCase {
  /// Tests parsing a valid URL with resetPassword mode.
  func testParseURL() {
    let urlString = "https://www.example.com?apiKey=API_KEY&mode=resetPassword&oobCode=OOB_CODE"
    let actionCodeURL = ActionCodeURL(link: urlString)
    XCTAssertNotNil(actionCodeURL)
    XCTAssertEqual(actionCodeURL?.apiKey, "API_KEY")
    XCTAssertEqual(actionCodeURL?.operation, .passwordReset)
    XCTAssertEqual(actionCodeURL?.code, "OOB_CODE")
  }

  /// Tests parsing an invalid URL.
  func testParseInvalidURL() {
    let urlString = "invalid_url"
    let actionCodeURL = ActionCodeURL(link: urlString)
    XCTAssertNil(actionCodeURL)
  }

  /// Tests parsing a URL with missing parameters.
  func testParseURLMissingParameters() {
    let urlString = "https://www.example.com"
    let actionCodeURL = ActionCodeURL(link: urlString)
    XCTAssertNil(actionCodeURL)
  }

  // Tests parsing a URL with an operation and a code.
  func testParseURLDifferentMode() {
    let urlString = "https://www.example.com?apiKey=API_KEY&mode=verifyEmail&oobCode=OOB_CODE"
    let actionCodeURL = ActionCodeURL(link: urlString)
    XCTAssertNotNil(actionCodeURL)
    XCTAssertEqual(actionCodeURL?.apiKey, "API_KEY")
    XCTAssertEqual(actionCodeURL?.operation, .verifyEmail)
    XCTAssertEqual(actionCodeURL?.code, "OOB_CODE")
  }

  /// Tests parsing a URL with all properties.
  func testParseURLWithAllProperties() {
    let urlString =
      "https://www.example.com?apiKey=API_KEY&mode=recoverEmail&oobCode=OOB_CODE&continueUrl=https://www.continue.com&lang=en"
    let actionCodeURL = ActionCodeURL(link: urlString)
    XCTAssertNotNil(actionCodeURL)
    XCTAssertEqual(actionCodeURL?.apiKey, "API_KEY")
    XCTAssertEqual(actionCodeURL?.operation, .recoverEmail)
    XCTAssertEqual(actionCodeURL?.code, "OOB_CODE")
    XCTAssertEqual(actionCodeURL?.continueURL?.absoluteString, "https://www.continue.com")
    XCTAssertEqual(actionCodeURL?.languageCode, "en")
  }

  /// Tests parsing a URL with missing oobCode.
  func testParseURLMissingOobCode() {
    let urlString = "https://www.example.com?apiKey=API_KEY&mode=resetPassword"
    let actionCodeURL = ActionCodeURL(link: urlString)
    XCTAssertNil(actionCodeURL?.code)
  }

  /// Tests parsing a URL with invalid mode.
  func testParseURLInvalidMode() {
    let urlString = "https://www.example.com?apiKey=API_KEY&mode=invalidMode&oobCode=OOB_CODE"
    let actionCodeURL = ActionCodeURL(link: urlString)
    XCTAssertEqual(actionCodeURL?.operation, .unknown)
  }

  /// Tests that each camelCase `mode` value used in out of band links maps to the expected
  /// operation.
  func testParseURLAllModes() {
    let expectedOperations: [(mode: String, operation: ActionCodeOperation)] = [
      ("resetPassword", .passwordReset),
      ("verifyEmail", .verifyEmail),
      ("recoverEmail", .recoverEmail),
      ("signIn", .emailLink),
      ("verifyAndChangeEmail", .verifyAndChangeEmail),
      ("revertSecondFactorAddition", .revertSecondFactorAddition),
    ]
    for (mode, operation) in expectedOperations {
      let urlString = "https://www.example.com?apiKey=API_KEY&mode=\(mode)&oobCode=OOB_CODE"
      let actionCodeURL = ActionCodeURL(link: urlString)
      XCTAssertEqual(actionCodeURL?.operation, operation, "mode: \(mode)")
    }
  }

  /// Tests parsing a URL with language code.
  func testActionCodeURL_languageCode() {
    let urlString = "https://example.com?lang=fr"
    let actionCodeURL = ActionCodeURL(link: urlString)
    XCTAssertEqual(actionCodeURL?.languageCode, "fr")
  }

  /// Tests parsing a URL whose query has a component without a '=' separator.
  func testParseURLQueryComponentWithoutEquals() {
    // The trailing "foo" component has no '=' and must not index past the split
    // result. The valid parameters should still be parsed.
    let urlString = "https://www.example.com?apiKey=API_KEY&mode=resetPassword&oobCode=OOB_CODE&foo"
    let actionCodeURL = ActionCodeURL(link: urlString)
    XCTAssertNotNil(actionCodeURL)
    XCTAssertEqual(actionCodeURL?.apiKey, "API_KEY")
    XCTAssertEqual(actionCodeURL?.operation, .passwordReset)
    XCTAssertEqual(actionCodeURL?.code, "OOB_CODE")
  }

  /// Tests that percent-encoded parameters inside `continueUrl` cannot smuggle or overwrite
  /// top-level `mode` and `oobCode`, and that `=` inside `continueUrl` is not truncated.
  func testParseURLSmuggledParametersInContinueURL() {
    let urlString =
      "https://myapp.firebaseapp.com/__/auth/action?apiKey=REAL_KEY&mode=resetPassword&oobCode=REAL_CODE" +
      "&continueUrl=https%3A%2F%2Fapp.example.com%2Fdone%3Fnext%3D%2Fhome%26mode%3DsignIn%26oobCode%3DSPOOF_CODE"
    let actionCodeURL = ActionCodeURL(link: urlString)
    XCTAssertNotNil(actionCodeURL)
    XCTAssertEqual(actionCodeURL?.apiKey, "REAL_KEY")
    XCTAssertEqual(actionCodeURL?.operation, .passwordReset)
    XCTAssertEqual(actionCodeURL?.code, "REAL_CODE")
    XCTAssertEqual(
      actionCodeURL?.continueURL?.absoluteString,
      "https://app.example.com/done?next=/home&mode=signIn&oobCode=SPOOF_CODE"
    )
  }

  /// Tests that a benign `continueUrl` containing its own query string is preserved intact.
  func testParseURLContinueURLWithQueryParameters() {
    let urlString =
      "https://myapp.firebaseapp.com/__/auth/action?apiKey=KEY&mode=verifyEmail&oobCode=CODE123" +
      "&continueUrl=https%3A%2F%2Fapp.example.com%2Fcb%3Ftab%3Dprofile"
    let actionCodeURL = ActionCodeURL(link: urlString)
    XCTAssertNotNil(actionCodeURL)
    XCTAssertEqual(actionCodeURL?.apiKey, "KEY")
    XCTAssertEqual(actionCodeURL?.operation, .verifyEmail)
    XCTAssertEqual(actionCodeURL?.code, "CODE123")
    XCTAssertEqual(
      actionCodeURL?.continueURL?.absoluteString,
      "https://app.example.com/cb?tab=profile"
    )
  }

  /// Tests that percent-encoded values are decoded once, not double-decoded or dropped.
  func testParseURLSinglePercentDecoding() {
    let encodedAmpersand =
      "https://myapp.firebaseapp.com/__/auth/action?apiKey=KEY&mode=verifyEmail&oobCode=CODE123" +
      "&continueUrl=https%3A%2F%2Fapp.example.com%2Fsearch%3Fq%3Da%2526b"
    let parsedAmpersand = ActionCodeURL(link: encodedAmpersand)
    XCTAssertEqual(
      parsedAmpersand?.continueURL?.absoluteString,
      "https://app.example.com/search?q=a%26b"
    )

    // A "%" in the continue URL is `%25` there, and `%2525` in the link.
    let encodedPercent =
      "https://myapp.firebaseapp.com/__/auth/action?apiKey=KEY&mode=verifyEmail&oobCode=CODE123" +
      "&continueUrl=https%3A%2F%2Fapp.example.com%2F100%2525+off"
    let parsedEncodedPercent = ActionCodeURL(link: encodedPercent)
    XCTAssertEqual(
      parsedEncodedPercent?.continueURL?.absoluteString,
      "https://app.example.com/100%25+off"
    )

    // With `%25` in the link, the decoded continue URL has a bare "%" and is not a valid URL.
    // `URL(string:)` percent-encodes the "%" on these OS versions. Earlier versions are expected
    // to return `nil`. No test run covers them.
    if #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) {
      let literalPercent =
        "https://myapp.firebaseapp.com/__/auth/action?apiKey=KEY&mode=verifyEmail&oobCode=CODE123" +
        "&continueUrl=https%3A%2F%2Fapp.example.com%2F100%25+off"
      let parsedPercent = ActionCodeURL(link: literalPercent)
      XCTAssertEqual(
        parsedPercent?.continueURL?.absoluteString,
        "https://app.example.com/100%25+off"
      )
    }
  }

  /// Tests links that Firebase Hosting wraps for mobile apps in the `link` parameter of a
  /// `/__/auth/links` URL: `apiKey` is set, the continue URL keeps its query and fragment, and
  /// encoded text inside `continueUrl` can't replace the wrapped link's parameters.
  func testParseURLHostingWrappedLink() {
    // A link the backend emailed for an iOS app, with the project, API key, and code replaced.
    let hostingLink =
      "https://test.firebaseapp.com/__/auth/links?link=https://test.firebaseapp.com/__/auth/action?" +
      "apiKey%3DtestAPIKey%26mode%3DsignIn%26oobCode%3Dtestoobcode" +
      "%26continueUrl%3Dhttps://test.firebaseapp.com/finish?tab%253D1%2526x%253D2%2523section%26lang%3Den"
    let parsedHostingLink = ActionCodeURL(link: hostingLink)
    XCTAssertNotNil(parsedHostingLink)
    XCTAssertEqual(parsedHostingLink?.apiKey, "testAPIKey")
    XCTAssertEqual(parsedHostingLink?.operation, .emailLink)
    XCTAssertEqual(parsedHostingLink?.code, "testoobcode")
    XCTAssertEqual(
      parsedHostingLink?.continueURL?.absoluteString,
      "https://test.firebaseapp.com/finish?tab=1&x=2#section"
    )
    XCTAssertEqual(parsedHostingLink?.languageCode, "en")

    let encodedHostingLink =
      "https://myapp.firebaseapp.com/__/auth/links?link=https%3A%2F%2Fmyapp.firebaseapp.com%2F__%2Fauth%2Faction" +
      "%3FapiKey%3DREAL_KEY%26mode%3DresetPassword%26oobCode%3DREAL_CODE" +
      "%26continueUrl%3Dhttps%253A%252F%252Fapp.example.com%252Fdone%253Fnext%253D%252Fhome%2526mode%253DsignIn%2526oobCode%253DSPOOF_CODE"
    let parsedEncodedHostingLink = ActionCodeURL(link: encodedHostingLink)
    XCTAssertNotNil(parsedEncodedHostingLink)
    XCTAssertEqual(parsedEncodedHostingLink?.apiKey, "REAL_KEY")
    XCTAssertEqual(parsedEncodedHostingLink?.operation, .passwordReset)
    XCTAssertEqual(parsedEncodedHostingLink?.code, "REAL_CODE")
    XCTAssertEqual(
      parsedEncodedHostingLink?.continueURL?.absoluteString,
      "https://app.example.com/done?next=/home&mode=signIn&oobCode=SPOOF_CODE"
    )
  }

  /// Tests that a top-level `link` parameter is not unwrapped when top-level `mode` or `oobCode`
  /// is already present, and that a query without `=` cannot smuggle an embedded URL.
  func testParseURLDoesNotSmuggleViaLinkOrBareQuery() {
    let withTopLevelAction =
      "https://myapp.firebaseapp.com/__/auth/action?apiKey=REAL_KEY&mode=resetPassword&oobCode=REAL_CODE" +
      "&link=https%3A%2F%2Fevil.example.com%2F%3Fmode%3DsignIn%26oobCode%3DSPOOF_CODE"
    let parsedTopLevel = ActionCodeURL(link: withTopLevelAction)
    XCTAssertEqual(parsedTopLevel?.apiKey, "REAL_KEY")
    XCTAssertEqual(parsedTopLevel?.operation, .passwordReset)
    XCTAssertEqual(parsedTopLevel?.code, "REAL_CODE")

    let bareEncodedQuery =
      "https://myapp.example.com/share?https%3A%2F%2Fevil.example.com%2F%3Fmode%3DsignIn%26oobCode%3Dfake"
    XCTAssertNil(ActionCodeURL(link: bareEncodedQuery))

    XCTAssertNil(ActionCodeURL(link: "https://myapp.example.com/?=value"))
  }

  /// Tests that a parameter with an empty value is treated as not provided.
  func testParseURLEmptyValues() {
    XCTAssertNil(ActionCodeURL(link: "https://example.com/?foo="))

    let emptyValues =
      "https://example.com/?apiKey=&mode=resetPassword&oobCode=&continueUrl=&lang="
    let actionCodeURL = ActionCodeURL(link: emptyValues)
    XCTAssertNotNil(actionCodeURL)
    XCTAssertNil(actionCodeURL?.apiKey)
    XCTAssertEqual(actionCodeURL?.operation, .passwordReset)
    XCTAssertNil(actionCodeURL?.code)
    XCTAssertNil(actionCodeURL?.continueURL)
    XCTAssertNil(actionCodeURL?.languageCode)
  }

  /// Tests that a link wrapped in `deep_link_id`, as Firebase Dynamic Links wrapped it for a
  /// custom URL scheme, is not unwrapped.
  func testParseURLDeepLinkIDWrappedLink() {
    let deepLinkIDWrappedLink =
      "com.example.app://google/link/?deep_link_id=https%3A%2F%2Fmyapp.firebaseapp.com%2F__%2Fauth%2Faction" +
      "%3FapiKey%3DtestAPIKey%26mode%3DsignIn%26oobCode%3Dtestoobcode"
    let actionCodeURL = ActionCodeURL(link: deepLinkIDWrappedLink)
    XCTAssertNotNil(actionCodeURL)
    XCTAssertNil(actionCodeURL?.apiKey)
    XCTAssertEqual(actionCodeURL?.operation, .unknown)
    XCTAssertNil(actionCodeURL?.code)
  }

  /// Tests that a link with a character that is not valid in a URL is rejected, instead of
  /// returning a continue URL that is still percent-encoded.
  func testParseURLLinkThatIsNotAValidURL() {
    let linkWithSpace =
      "https://myapp.firebaseapp.com/__/auth/action?apiKey=KEY&mode=verifyEmail&oobCode=CODE123" +
      "&continueUrl=https%3A%2F%2Fapp.example.com%2Fdone&utm=a b"
    XCTAssertNil(ActionCodeURL(link: linkWithSpace))
  }
}
