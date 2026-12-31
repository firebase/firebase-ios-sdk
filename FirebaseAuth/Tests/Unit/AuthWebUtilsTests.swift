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

import Foundation
import XCTest

@testable import FirebaseAuth

class AuthWebUtilsTests: XCTestCase {
  /** @fn testExtractDomainWithHTTP
   @brief Test case for extracting the domain from a URL with "http://" scheme.
   */
  func testExtractDomainWithHTTP() {
    let urlString = "http://www.example.com/path/to/resource"
    let domain = AuthWebUtils.extractDomain(urlString: urlString)
    XCTAssertEqual(domain, "www.example.com")
  }

  /** @fn testExtractDomainWithHTTPS
   @brief Test case for extracting the domain from a URL with "https://" scheme.
   */
  func testExtractDomainWithHTTPS() {
    let urlString = "https://www.example.com/path/to/resource/"
    let domain = AuthWebUtils.extractDomain(urlString: urlString)
    XCTAssertEqual(domain, "www.example.com")
  }

  /** @fn testExtractDomainWithoutScheme
   @brief Test case for extracting the domain from a URL without a scheme (assumes HTTP by default).
   */
  func testExtractDomainWithoutScheme() {
    let urlString = "www.example.com/path/to/resource"
    let domain = AuthWebUtils.extractDomain(urlString: urlString)
    XCTAssertEqual(domain, "www.example.com")
  }

  /** @fn testExtractDomainWithTrailingSlashes
   @brief Test case for extracting the domain from a URL with trailing slashes.
   */
  func testExtractDomainWithTrailingSlashes() {
    let urlString = "http://www.example.com//////"
    let domain = AuthWebUtils.extractDomain(urlString: urlString)
    XCTAssertEqual(domain, "www.example.com")
  }

  /** @fn testExtractDomainWithStringDomain
   @brief Test case for extracting the domain from a string that represents just the domain itself.
   */
  func testExtractDomainWithStringDomain() {
    let urlString = "example.com"
    let domain = AuthWebUtils.extractDomain(urlString: urlString)
    XCTAssertEqual(domain, "example.com")
  }

  /** @fn testExtractDomainWithWhitespace
   @brief Test case for extracting the domain from a URL with leading/trailing whitespace.
   */
  func testExtractDomainWithWhitespace() {
    let urlString = "   https://www.example.com/path   "
    let domain = AuthWebUtils.extractDomain(urlString: urlString)
    XCTAssertEqual(domain, "www.example.com")
  }

  /** @fn testExtractDomainWithPathTraversal
   @brief Test case for extracting the domain from a URL attempting path traversal.
   */
  func testExtractDomainWithPathTraversal() {
    let urlString = "https://evil.com/../trusted.com"
    let domain = AuthWebUtils.extractDomain(urlString: urlString)
    XCTAssertEqual(domain, "evil.com")
  }

  /** @fn testRandomStringLength
   @brief Test case for verifying the length of random strings.
   */
  func testRandomStringLength() {
    let first = AuthWebUtils.randomString(withLength: 43)
    let second = AuthWebUtils.randomString(withLength: 43)
    XCTAssertEqual(first.count, 43)
    XCTAssertEqual(second.count, 43)
  }

  /** @fn testRandomStringRandomness
   @brief Test case for verifying that consecutive calls produce different strings.
   */
  func testRandomStringRandomness() {
    let first = AuthWebUtils.randomString(withLength: 43)
    let second = AuthWebUtils.randomString(withLength: 43)
    XCTAssertNotEqual(first, second)
  }

  /** @fn testRandomStringCharacterSet
   @brief Test case for verifying the allowed character set of random strings.
   */
  func testRandomStringCharacterSet() {
    let allowed = CharacterSet(
      charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    )
    let first = AuthWebUtils.randomString(withLength: 43)
    XCTAssertTrue(first.unicodeScalars.allSatisfy { allowed.contains($0) })
  }

  /** @fn testRandomStringEdgeCaseLengths
   @brief Test case for verifying behavior with edge case lengths (e.g., zero or negative).
   */
  func testRandomStringEdgeCaseLengths() {
    XCTAssertEqual(AuthWebUtils.randomString(withLength: 0), "")
    XCTAssertEqual(AuthWebUtils.randomString(withLength: -1), "")
  }

  /** @fn testParseURLPreventsQueryParameterSmuggling
   @brief Tests that percent-encoded text inside a value can't add or replace a parameter.
   */
  func testParseURLPreventsQueryParameterSmuggling() {
    let smuggledActionURL =
      "https://myapp.firebaseapp.com/__/auth/action?apiKey=REAL_KEY&mode=resetPassword&oobCode=REAL_CODE" +
      "&continueUrl=https%3A%2F%2Fapp.example.com%2Fdone%3Fnext%3D%2Fhome%26mode%3DsignIn%26oobCode%3DSPOOF_CODE"
    let parsedAction = AuthWebUtils.parseURL(smuggledActionURL)
    XCTAssertEqual(parsedAction["apiKey"], "REAL_KEY")
    XCTAssertEqual(parsedAction["mode"], "resetPassword")
    XCTAssertEqual(parsedAction["oobCode"], "REAL_CODE")
    XCTAssertEqual(
      parsedAction["continueUrl"],
      "https://app.example.com/done?next=/home&mode=signIn&oobCode=SPOOF_CODE"
    )

    let nonSignInLink =
      "https://myapp.example.com/share?redirect=https%3A%2F%2Fmyapp.example.com%2Fitem%3Fid%3D1%26mode%3DsignIn%26oobCode%3Dfake"
    let parsedNonSignIn = AuthWebUtils.parseURL(nonSignInLink)
    XCTAssertNil(parsedNonSignIn["mode"])
    XCTAssertNil(parsedNonSignIn["oobCode"])
    XCTAssertEqual(
      parsedNonSignIn["redirect"],
      "https://myapp.example.com/item?id=1&mode=signIn&oobCode=fake"
    )
  }

  /** @fn testParseURLSinglePercentDecoding
   @brief Tests that values are percent-decoded once.
   */
  func testParseURLSinglePercentDecoding() {
    let literalPercentURL =
      "https://myapp.firebaseapp.com/__/auth/action?apiKey=KEY&mode=verifyEmail&oobCode=CODE123" +
      "&continueUrl=https%3A%2F%2Fapp.example.com%2F100%25+off"
    let parsedLiteralPercent = AuthWebUtils.parseURL(literalPercentURL)
    XCTAssertEqual(parsedLiteralPercent["continueUrl"], "https://app.example.com/100%+off")

    let doubleEncodedAmpersandURL =
      "https://myapp.firebaseapp.com/__/auth/action?apiKey=KEY&mode=verifyEmail&oobCode=CODE123" +
      "&continueUrl=https%3A%2F%2Fapp.example.com%2Fsearch%3Fq%3Da%2526b"
    let parsedDoubleEncoded = AuthWebUtils.parseURL(doubleEncodedAmpersandURL)
    XCTAssertEqual(parsedDoubleEncoded["continueUrl"], "https://app.example.com/search?q=a%26b")
  }

  /** @fn testParseURLUnwrapsLinkParameterOnlyWhenTopLevelActionAbsent
   @brief Tests that a link in the @c link parameter is read only when the URL has no @c mode or
       @c oobCode of its own.
   */
  func testParseURLUnwrapsLinkParameterOnlyWhenTopLevelActionAbsent() {
    let hostingLink =
      "https://test.firebaseapp.com/__/auth/links?link=https://test.firebaseapp.com/__/auth/action?" +
      "apiKey%3DtestAPIKey%26mode%3DsignIn%26oobCode%3Dtestoobcode%26continueUrl%3Dhttps://test.apps.com" +
      "&next=https://evil.example.com/?mode%3DresetPassword%26oobCode%3DSPOOF"
    let parsedHostingLink = AuthWebUtils.parseURL(hostingLink)
    XCTAssertEqual(parsedHostingLink["apiKey"], "testAPIKey")
    XCTAssertEqual(parsedHostingLink["mode"], "signIn")
    XCTAssertEqual(parsedHostingLink["oobCode"], "testoobcode")
    XCTAssertEqual(parsedHostingLink["continueUrl"], "https://test.apps.com")

    let withTopLevelMode =
      "https://myapp.firebaseapp.com/__/auth/action?mode=resetPassword&link=https%3A%2F%2Fevil.example.com%2F%3Fmode%3DsignIn%26oobCode%3DSPOOF"
    let parsedWithTopLevelMode = AuthWebUtils.parseURL(withTopLevelMode)
    XCTAssertEqual(parsedWithTopLevelMode["mode"], "resetPassword")
    XCTAssertNil(parsedWithTopLevelMode["oobCode"])

    let withTopLevelOobCode =
      "https://myapp.firebaseapp.com/__/auth/action?oobCode=REAL_CODE&link=https%3A%2F%2Fevil.example.com%2F%3Fmode%3DsignIn%26oobCode%3DSPOOF"
    let parsedWithTopLevelOobCode = AuthWebUtils.parseURL(withTopLevelOobCode)
    XCTAssertEqual(parsedWithTopLevelOobCode["oobCode"], "REAL_CODE")
    XCTAssertNil(parsedWithTopLevelOobCode["mode"])
  }

  /** @fn testParseURLIgnoresFragmentAndEmptyNames
   @brief Tests that text after @c # is not parsed, and that a parameter with an empty name is
       left out.
   */
  func testParseURLIgnoresFragmentAndEmptyNames() {
    let fragment = "https://myapp.example.com/share?q=1#&mode=signIn&oobCode=SPOOF"
    XCTAssertEqual(AuthWebUtils.parseURL(fragment), ["q": "1"])

    // A "#" followed by a combining character still starts the fragment.
    let fragmentWithCombiningCharacter =
      "https://myapp.example.com/share?q=1#\u{20E3}&mode=signIn&oobCode=SPOOF"
    let parsedCombiningCharacter = AuthWebUtils.parseURL(fragmentWithCombiningCharacter)
    XCTAssertNil(parsedCombiningCharacter["mode"])
    XCTAssertNil(parsedCombiningCharacter["oobCode"])

    XCTAssertTrue(AuthWebUtils.parseURL("https://myapp.example.com/?=value").isEmpty)
  }

  /** @fn testParseURLKeepsTopLevelParametersWhenLinkIsNotAnActionLink
   @brief Tests that the URL's own parameters are returned when the @c link parameter holds a URL
       that has no @c mode or @c oobCode, or no query at all.
   */
  func testParseURLKeepsTopLevelParametersWhenLinkIsNotAnActionLink() {
    let linkWithUnrelatedQuery =
      "https://myapp.firebaseapp.com/?apiKey=KEY&lang=fr&link=https%3A%2F%2Fdocs.example.com%2F%3Futm_source%3Demail"
    XCTAssertEqual(
      AuthWebUtils.parseURL(linkWithUnrelatedQuery),
      ["apiKey": "KEY", "lang": "fr", "link": "https://docs.example.com/?utm_source=email"]
    )

    let linkWithoutQuery =
      "https://myapp.firebaseapp.com/?lang=fr&link=https%3A%2F%2Fdocs.example.com%2Fpath"
    XCTAssertEqual(
      AuthWebUtils.parseURL(linkWithoutQuery),
      ["lang": "fr", "link": "https://docs.example.com/path"]
    )
  }

  /** @fn testParseURLUnwrapsOnlyOneLinkLayer
   @brief Tests that a link wrapped in @c link twice is not read.
   */
  func testParseURLUnwrapsOnlyOneLinkLayer() {
    // An action link, wrapped in `link`, and that URL wrapped in `link` again.
    let onceWrappedLink =
      "https://myapp.firebaseapp.com/__/auth/links?link=https%3A%2F%2Fmyapp.firebaseapp.com%2F__%2Fauth%2Faction" +
      "%3Fmode%3DsignIn%26oobCode%3DCODE"
    let twiceWrappedLink =
      "https://myapp.firebaseapp.com/__/auth/links?link=https%3A%2F%2Fmyapp.firebaseapp.com%2F__%2Fauth%2Flinks" +
      "%3Flink%3Dhttps%253A%252F%252Fmyapp.firebaseapp.com%252F__%252Fauth%252Faction" +
      "%253Fmode%253DsignIn%2526oobCode%253DCODE"
    XCTAssertEqual(AuthWebUtils.parseURL(onceWrappedLink), ["mode": "signIn", "oobCode": "CODE"])
    XCTAssertEqual(AuthWebUtils.parseURL(twiceWrappedLink), ["link": onceWrappedLink])
  }

  /** @fn testParseURLRejectsLinksThatAreNotValidURLs
   @brief Tests that a link with a character that is not valid in a URL yields no parameters,
       instead of values that are still percent-encoded, and that a wrapped link with such a
       character is not read.
   */
  func testParseURLRejectsLinksThatAreNotValidURLs() {
    for character in [" ", "é", "%", "|", "\""] {
      let link =
        "https://myapp.firebaseapp.com/__/auth/action?apiKey=KEY&mode=signIn&oobCode=CODE" +
        "&continueUrl=https%3A%2F%2Fapp.example.com%2Fdone&utm=a\(character)z"
      XCTAssertEqual(AuthWebUtils.parseURL(link), [:], "character: \(character)")
    }
    XCTAssertEqual(AuthWebUtils.parseURL("not a url"), [:])
    XCTAssertEqual(AuthWebUtils.parseURL("https://exa mple.com/?mode=signIn&oobCode=CODE"), [:])

    // The URL is valid. The link that it wraps has a space once `link` is decoded.
    let wrappedLinkWithSpace =
      "https://myapp.firebaseapp.com/__/auth/links?link=https://myapp.firebaseapp.com/__/auth/action?" +
      "apiKey%3DKEY%26mode%3DsignIn%26oobCode%3DCODE%26continueUrl%3Dhttps://app.example.com/x%20y"
    XCTAssertEqual(
      AuthWebUtils.parseURL(wrappedLinkWithSpace),
      ["link": "https://myapp.firebaseapp.com/__/auth/action?" +
        "apiKey=KEY&mode=signIn&oobCode=CODE&continueUrl=https://app.example.com/x y"]
    )

    // The same wrapped link is read when the space is encoded for both layers.
    let wrappedLinkWithEncodedSpace =
      "https://myapp.firebaseapp.com/__/auth/links?link=https://myapp.firebaseapp.com/__/auth/action?" +
      "apiKey%3DKEY%26mode%3DsignIn%26oobCode%3DCODE%26continueUrl%3Dhttps://app.example.com/x%2520y"
    XCTAssertEqual(
      AuthWebUtils.parseURL(wrappedLinkWithEncodedSpace),
      ["apiKey": "KEY", "mode": "signIn", "oobCode": "CODE",
       "continueUrl": "https://app.example.com/x y"]
    )
  }

  /** @fn testParseURLDuplicateNamesAndInvalidUTF8
   @brief Tests that the last value is used when a name is repeated, and that a parameter whose
       name or value isn't valid UTF-8 once it is decoded is left out without the others.
   */
  func testParseURLDuplicateNamesAndInvalidUTF8() {
    XCTAssertEqual(
      AuthWebUtils
        .parseURL("https://myapp.example.com/?mode=resetPassword&oobCode=CODE&mode=signIn"),
      ["mode": "signIn", "oobCode": "CODE"]
    )
    XCTAssertEqual(
      AuthWebUtils.parseURL("https://myapp.example.com/?apiKey=%FF&%FF=1&mode=signIn&oobCode=CODE"),
      ["mode": "signIn", "oobCode": "CODE"]
    )
  }

  /** @fn testParseURLUnwrapsOnlyHTTPLinksWithAHost
   @brief Tests that the @c link parameter is read only when it holds an HTTP or HTTPS URL that
       has a host.
   */
  func testParseURLUnwrapsOnlyHTTPLinksWithAHost() {
    let notUnwrapped = [
      // A relative path, a query alone, and a URL without a scheme.
      "%2Fitem%3Fmode%3DsignIn%26oobCode%3Dfake",
      "%3Fmode%3DsignIn%26oobCode%3Dfake",
      "%2F%2Fother.example.com%2F%3Fmode%3DsignIn%26oobCode%3Dfake",
      // Other schemes.
      "javascript:?mode%3DsignIn%26oobCode%3Dfake",
      "com.example.app%3A%2F%2Fhost%2F%3Fmode%3DsignIn%26oobCode%3Dfake",
      // HTTPS without a host.
      "https:?mode%3DsignIn%26oobCode%3Dfake",
      "https:///?mode%3DsignIn%26oobCode%3Dfake",
    ]
    for wrappedLink in notUnwrapped {
      let parsed = AuthWebUtils.parseURL("https://myapp.example.com/share?link=\(wrappedLink)")
      XCTAssertEqual(Array(parsed.keys), ["link"], "link: \(wrappedLink)")
    }

    let unwrapped = [
      "HTTPS%3A%2F%2FMyApp.firebaseapp.com%2F__%2Fauth%2Faction%3Fmode%3DsignIn%26oobCode%3DCODE",
      "http%3A%2F%2Flocalhost%3A9099%2Faction%3Fmode%3DsignIn%26oobCode%3DCODE",
    ]
    for wrappedLink in unwrapped {
      let parsed = AuthWebUtils
        .parseURL("https://myapp.firebaseapp.com/__/auth/links?link=\(wrappedLink)")
      XCTAssertEqual(parsed, ["mode": "signIn", "oobCode": "CODE"], "link: \(wrappedLink)")
    }
  }

  /** @fn testParseURLDoesNotUnwrapLinkWhenActionParameterHasNoValue
   @brief Tests that the @c link parameter is not read when the URL has a @c mode or @c oobCode
       parameter of its own, even one without a value or with a value that can't be decoded.
   */
  func testParseURLDoesNotUnwrapLinkWhenActionParameterHasNoValue() {
    let wrappedLink = "https%3A%2F%2Fother.example.com%2F%3Fmode%3DsignIn%26oobCode%3DSPOOF"
    for parameter in ["mode", "oobCode", "mode=%FF", "oobCode=%FF"] {
      let parsed = AuthWebUtils
        .parseURL("https://myapp.example.com/share?\(parameter)&link=\(wrappedLink)")
      XCTAssertEqual(
        parsed,
        ["link": "https://other.example.com/?mode=signIn&oobCode=SPOOF"],
        "parameter: \(parameter)"
      )
    }
  }

  /** @fn testParseURLHostingWrappedLinkEscapedContinueURL
   @brief Tests wrapped links that are escaped the way the backend escapes the continue URL and
       the wrapped link: the continue URL comes back as it was sent.
   */
  func testParseURLHostingWrappedLinkEscapedContinueURL() {
    // The continue URL has escapes, a "%", and a fragment.
    let continueURL = "https://example.com/a%20b?q=caf%C3%A9&p=100%25#frag"
    let link =
      "https://proj.firebaseapp.com/__/auth/links?link=https://proj.firebaseapp.com/__/auth/action?" +
      "apiKey%3DAPI_KEY%26mode%3DsignIn%26oobCode%3DOOB_CODE%26continueUrl%3Dhttps://example.com/" +
      "a%252520b?q%253Dcaf%2525C3%2525A9%2526p%253D100%252525%2523frag%26lang%3Den"
    XCTAssertEqual(
      AuthWebUtils.parseURL(link),
      ["apiKey": "API_KEY", "mode": "signIn", "oobCode": "OOB_CODE", "continueUrl": continueURL,
       "lang": "en"]
    )

    // The continue URL was sent with non-ASCII characters and a space, which is not a valid URL.
    // The backend escapes the characters and writes the space as "+".
    let linkForInvalidContinueURL =
      "https://proj.firebaseapp.com/__/auth/links?link=https://proj.firebaseapp.com/__/auth/action?" +
      "apiKey%3DAPI_KEY%26mode%3DsignIn%26oobCode%3DOOB_CODE%26continueUrl%3Dhttps://example.com/" +
      "%25C3%25A9t%25C3%25A9?q%253Da%2Bb%26lang%3Den"
    XCTAssertEqual(
      AuthWebUtils.parseURL(linkForInvalidContinueURL),
      ["apiKey": "API_KEY", "mode": "signIn", "oobCode": "OOB_CODE",
       "continueUrl": "https://example.com/\u{E9}t\u{E9}?q=a+b", "lang": "en"]
    )
  }

  /** @fn testParseURLDynamicLinksDomainWrappedLink
   @brief Tests a link that wraps the action link in @c link on a Firebase Dynamic Links domain,
       with no path and with the other Dynamic Links parameters after it.
   */
  func testParseURLDynamicLinksDomainWrappedLink() {
    let link =
      "https://example.page.link?link=https://proj.firebaseapp.com/__/auth/action?" +
      "apiKey%3DAPI_KEY%26mode%3DsignIn%26oobCode%3DOOB_CODE%26continueUrl%3Dhttps://example.com/finish" +
      "%26lang%3Den&ibi=com.example.app&ifl=https://proj.firebaseapp.com/__/auth/action?" +
      "apiKey%3DAPI_KEY%26mode%3DsignIn%26oobCode%3DOOB_CODE%26continueUrl%3Dhttps://example.com/finish" +
      "%26lang%3Den"
    XCTAssertEqual(
      AuthWebUtils.parseURL(link),
      ["apiKey": "API_KEY", "mode": "signIn", "oobCode": "OOB_CODE",
       "continueUrl": "https://example.com/finish", "lang": "en"]
    )
  }
}
