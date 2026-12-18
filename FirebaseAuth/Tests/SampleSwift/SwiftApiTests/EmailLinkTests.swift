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

import FirebaseAuth
import FirebaseCore
import Foundation
import XCTest

/// Tests email link sign-in with a link that the backend generates.
///
/// The backend returns the link only to an administrator. The test reads an access token for a
/// service account with the Firebase Authentication Admin role from `AccessToken.json`. CI
/// generates the token with `scripts/generate_access_token.sh`. Without a token, the test is
/// skipped. To run it locally, generate a token and don't commit it:
///
///     scripts/generate_access_token.sh local_dev PATH/TO/ServiceAccount.json \
///       FirebaseAuth/Tests/SampleSwift/SwiftApiTests/AccessToken.json
class EmailLinkTests: TestsBase {
  func testSignInWithEmailLink() async throws {
    let accessToken = try adminAccessToken()
    let options = try XCTUnwrap(FirebaseApp.app()?.options)
    let projectID = try XCTUnwrap(options.projectID)
    let email = fakeRandomEmail()
    // The query and the fragment check that the link carries the whole continue URL. The escaped
    // "é", spaces, and "%" check that the escapes in it come back as they were sent.
    let continueURL = "https://\(projectID).firebaseapp.com/finish" +
      "?tab=1&x=2&q=caf%C3%A9%20au%20lait&p=100%25#section"

    let link = try await emailSignInLink(
      email: email,
      continueURL: continueURL,
      projectID: projectID,
      bundleID: options.bundleID,
      accessToken: accessToken
    )

    // For an iOS app, the backend wraps the action link in a `link` parameter. The wrapped link
    // has to be a valid URL once `link` is decoded, with nothing left to percent-encode.
    let wrappedLink = try XCTUnwrap(
      validComponents(link)?.queryItems?.first { $0.name == "link" }?.value,
      "Not a valid URL with a `link` parameter: \(redactingSecrets(in: link))"
    )
    XCTAssertNotNil(
      validComponents(wrappedLink),
      "The wrapped link is not a valid URL: \(redactingSecrets(in: wrappedLink))"
    )

    let auth = Auth.auth()
    // `signIn(withEmail:link:)` stops the process when the link is not a sign-in link.
    guard auth.isSignIn(withEmailLink: link) else {
      XCTFail("Not recognized as an email sign-in link: \(redactingSecrets(in: link))")
      return
    }

    let actionCodeURL = try XCTUnwrap(ActionCodeURL(link: link))
    XCTAssertEqual(actionCodeURL.operation, .emailLink)
    XCTAssertNotNil(actionCodeURL.code)
    XCTAssertEqual(actionCodeURL.continueURL?.absoluteString, continueURL)

    let result = try await auth.signIn(withEmail: email, link: link)
    XCTAssertEqual(result.user.email, email)
    try await deleteCurrentUserAsync()
  }

  /// Returns the access token from `AccessToken.json`, or skips the test if the file has none.
  private func adminAccessToken() throws -> String {
    let url = try XCTUnwrap(
      Bundle(for: EmailLinkTests.self).url(forResource: "AccessToken", withExtension: "json")
    )
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
    guard let token = json?["access_token"] as? String, !token.isEmpty else {
      throw XCTSkip("AccessToken.json has no access token. See the comment on EmailLinkTests.")
    }
    return token
  }

  /// Asks the backend for the email sign-in link that it would email for the iOS app.
  private func emailSignInLink(email: String,
                               continueURL: String,
                               projectID: String,
                               bundleID: String,
                               accessToken: String) async throws -> String {
    let url = try XCTUnwrap(URL(
      string: "https://identitytoolkit.googleapis.com/v1/projects/\(projectID)/accounts:sendOobCode"
    ))
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let body: [String: Any] = [
      "requestType": "EMAIL_SIGNIN",
      "email": email,
      "continueUrl": continueURL,
      "canHandleCodeInApp": true,
      "iOSBundleId": bundleID,
      "returnOobLink": true,
    ]
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    let (data, response) = try await URLSession.shared.data(for: request)
    let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    let text = String(data: data, encoding: .utf8) ?? ""
    // The message is used only when there is no link, so it can't contain a one-time code.
    return try XCTUnwrap(
      json?["oobLink"] as? String,
      "sendOobCode returned no link. HTTP \(status): \(text)"
    )
  }

  /// Returns the components of `string`, or `nil` if `string` is not a valid URL. On iOS 17 and
  /// later, `URLComponents(string:)` percent-encodes invalid characters instead.
  private func validComponents(_ string: String) -> URLComponents? {
    if #available(iOS 17, *) {
      return URLComponents(string: string, encodingInvalidCharacters: false)
    }
    return URLComponents(string: string)
  }

  /// Returns `link` without its one-time code and API key, for failure messages.
  private func redactingSecrets(in link: String) -> String {
    link.replacingOccurrences(
      of: "((oobCode|apiKey)(=|%3D|%253D))[A-Za-z0-9_-]+",
      with: "$1REDACTED",
      options: .regularExpression
    )
  }
}
