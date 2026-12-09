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

  func testParseURLUnwrapsLinkParameterOnlyWhenTopLevelActionAbsent() {
    let dynamicLink =
      "https://test.app.goo.gl/?link=https://test.firebaseapp.com/__/auth/action?" +
      "apiKey%3DtestAPIKey%26mode%3DsignIn%26oobCode%3Dtestoobcode%26continueUrl%3Dhttps://test.apps.com" +
      "&ibi=com.test.com&ifl=https://evil.example.com/?mode%3DresetPassword%26oobCode%3DSPOOF"
    let parsedDynamicLink = AuthWebUtils.parseURL(dynamicLink)
    XCTAssertEqual(parsedDynamicLink["apiKey"], "testAPIKey")
    XCTAssertEqual(parsedDynamicLink["mode"], "signIn")
    XCTAssertEqual(parsedDynamicLink["oobCode"], "testoobcode")
    XCTAssertEqual(parsedDynamicLink["continueUrl"], "https://test.apps.com")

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

  func testParseURLHandlesUnencodedQueryCharactersWithoutDoubleEncodingOrFragmentSmuggling() {
    let spaceAndSmuggle =
      "https://myapp.firebaseapp.com/__/auth/action?apiKey=KEY&mode=resetPassword&oobCode=REAL" +
      "&continueUrl=https%3A%2F%2Fapp.example.com%2Fhello world%26mode%3DsignIn%26oobCode%3DSPOOF"
    let parsedSpaceAndSmuggle = AuthWebUtils.parseURL(spaceAndSmuggle)
    XCTAssertEqual(parsedSpaceAndSmuggle["apiKey"], "KEY")
    XCTAssertEqual(parsedSpaceAndSmuggle["mode"], "resetPassword")
    XCTAssertEqual(parsedSpaceAndSmuggle["oobCode"], "REAL")
    XCTAssertEqual(
      parsedSpaceAndSmuggle["continueUrl"],
      "https://app.example.com/hello world&mode=signIn&oobCode=SPOOF"
    )

    let wrappedWithSpace =
      "https://test.app.goo.gl/?link=https://test.firebaseapp.com/__/auth/action?" +
      "apiKey%3DtestAPIKey%26mode%3DsignIn%26oobCode%3Dtestoobcode" +
      "%26continueUrl%3Dhttps://test.apps.com/hello world&ibi=com.test.com"
    let parsedWrappedWithSpace = AuthWebUtils.parseURL(wrappedWithSpace)
    XCTAssertEqual(parsedWrappedWithSpace["apiKey"], "testAPIKey")
    XCTAssertEqual(parsedWrappedWithSpace["mode"], "signIn")
    XCTAssertEqual(parsedWrappedWithSpace["oobCode"], "testoobcode")
    XCTAssertEqual(parsedWrappedWithSpace["continueUrl"], "https://test.apps.com/hello world")

    let fragmentSmuggle =
      "https://myapp.example.com/share?q=hello world#&mode=signIn&oobCode=SPOOF"
    let parsedFragmentSmuggle = AuthWebUtils.parseURL(fragmentSmuggle)
    XCTAssertEqual(parsedFragmentSmuggle, ["q": "hello world"])

    let fragmentBeforeQuery =
      "https://myapp.example.com/#frag space?mode=signIn&oobCode=SPOOF"
    XCTAssertTrue(AuthWebUtils.parseURL(fragmentBeforeQuery).isEmpty)

    let malformedAuthority = "https://[invalid?mode=signIn&oobCode=123"
    XCTAssertTrue(AuthWebUtils.parseURL(malformedAuthority).isEmpty)

    let emptyKey = "https://myapp.example.com/?=value"
    XCTAssertTrue(AuthWebUtils.parseURL(emptyKey).isEmpty)

    let unicodeAndBarePercent =
      "https://myapp.firebaseapp.com/__/auth/action?mode=verifyEmail&oobCode=CODE" +
      "&continueUrl=https://app.example.com/héllo/100%+off&arr[0]=1"
    let parsedUnicode = AuthWebUtils.parseURL(unicodeAndBarePercent)
    XCTAssertEqual(parsedUnicode["mode"], "verifyEmail")
    XCTAssertEqual(parsedUnicode["oobCode"], "CODE")
    XCTAssertEqual(parsedUnicode["continueUrl"], "https://app.example.com/héllo/100%+off")
    XCTAssertEqual(parsedUnicode["arr[0]"], "1")
  }
}
