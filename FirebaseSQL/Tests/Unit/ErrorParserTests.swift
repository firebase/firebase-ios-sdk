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

import Foundation
import XCTest

@testable import FirebaseSQL

/// Tests how error responses become a `FirebaseSQLError`, and the error type itself.
final class ErrorParserTests: XCTestCase {
  private func error(status: Int, body: String, proxyStatus: String? = nil) -> FirebaseSQLError {
    ResponseErrorParser.error(status: status, body: Data(body.utf8), proxyStatus: proxyStatus)
  }

  // MARK: - PostgREST errors

  func testAPostgrestErrorKeepsItsFields() {
    let error = error(
      status: 406,
      body: #"{"code":"PGRST116","message":"Cannot coerce the result to a single JSON object","# +
        #""details":"The result contains 0 rows","hint":null}"#
    )

    XCTAssertEqual(error, FirebaseSQLError(
      message: "Cannot coerce the result to a single JSON object",
      category: .postgrest,
      code: "PGRST116",
      status: 406,
      details: "The result contains 0 rows"
    ))
  }

  func testADatabaseErrorKeepsItsHint() {
    let error = error(
      status: 404,
      body: #"{"code":"42883","message":"function add(integer) does not exist","details":null,"# +
        #""hint":"No function matches the given name and argument types."}"#
    )

    XCTAssertEqual(error.category, .postgrest)
    XCTAssertEqual(error.code, "42883")
    XCTAssertNil(error.details)
    XCTAssertEqual(error.hint, "No function matches the given name and argument types.")
  }

  func testAnErrorWithAnEmptyOrBlankMessageUsesTheStatusAndTheBody() {
    let empty = #"{"code":"P0001","message":""}"#
    let blank = #"{"code":"P0001","message":" \n"}"#
    let codeOnly = #"{"code":"PGRST000"}"#

    XCTAssertEqual(error(status: 400, body: empty), FirebaseSQLError(
      message: "HTTP 400: " + empty, category: .postgrest, code: "P0001", status: 400
    ))
    XCTAssertEqual(error(status: 400, body: blank).message, "HTTP 400: " + blank)
    XCTAssertEqual(error(status: 503, body: codeOnly), FirebaseSQLError(
      message: "HTTP 503: " + codeOnly, category: .postgrest, code: "PGRST000", status: 503
    ))
  }

  func testFieldsThatAreNotStringsAreTheirJSONText() {
    let error = error(
      status: 400,
      body: #"{"code":42,"message":"m","details":{"b":1,"a":[true,null,"x/y"]},"hint":false}"#
    )

    XCTAssertEqual(error.code, "42")
    XCTAssertEqual(error.details, #"{"a":[true,null,"x/y"],"b":1}"#)
    XCTAssertEqual(error.hint, "false")
  }

  // MARK: - Errors of the service

  func testAnErrorOfTheGoogleAPILayerIsAPlatformError() {
    let error = error(
      status: 403,
      body: #"{"error":{"code":403,"message":"App Check token is invalid.","# +
        #""status":"PERMISSION_DENIED"}}"#
    )

    XCTAssertEqual(error, FirebaseSQLError(message: "App Check token is invalid.",
                                           category: .platform, code: "PERMISSION_DENIED",
                                           status: 403))
  }

  func testTheDetailsOfAnErrorOfTheGoogleAPILayerAreJSONText() {
    let error = error(
      status: 429,
      body: #"{"error":{"code":429,"message":"Quota exceeded.","status":"RESOURCE_EXHAUSTED","# +
        #""details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"QUOTA","# +
        #""domain":"googleapis.com"}]}}"#
    )

    XCTAssertEqual(
      error.details,
      #"[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","domain":"googleapis.com","# +
        #""reason":"QUOTA"}]"#
    )
    XCTAssertEqual(error.code, "RESOURCE_EXHAUSTED")
  }

  func testAnErrorOfTheGoogleAPILayerWithoutMessageUsesTheStatusAndTheBody() {
    let body = #"{"error":{"status":"UNAVAILABLE"}}"#

    XCTAssertEqual(error(status: 503, body: body), FirebaseSQLError(
      message: "HTTP 503: " + body, category: .platform, code: "UNAVAILABLE", status: 503
    ))
  }

  func testABodyThatIsNotAJSONObjectIsAPlatformErrorWithoutCode() {
    let cases: [(Int, String)] = [
      (502, "<html>Bad Gateway</html>"), (404, ""), (404, "[]"), (500, "\"text\""),
      (500, #"{"foo":"bar"}"#),
    ]

    for (status, body) in cases {
      XCTAssertEqual(error(status: status, body: body), FirebaseSQLError(
        message: "HTTP \(status): \(body)", category: .platform, status: status
      ), body)
    }
  }

  func testABodyThatIsNotUTF8IsLeftOutOfTheMessage() {
    let error = ResponseErrorParser.error(status: 500, body: Data([0xFF, 0xFE, 0x00]),
                                          proxyStatus: nil)

    XCTAssertEqual(error, FirebaseSQLError(message: "HTTP 500: ", category: .platform, status: 500))
  }

  // MARK: - Proxy-Status

  func testTheProxyStatusHeaderGivesTheCodeOfAnErrorWithoutBody() {
    let error = error(status: 404, body: "", proxyStatus: "PostgREST; error=PGRST205")

    XCTAssertEqual(error, FirebaseSQLError(message: "HTTP 404: ", category: .postgrest,
                                           code: "PGRST205", status: 404))
  }

  func testTheProxyStatusHeaderIsIgnoredWhenTheBodyHasTheError() {
    let error = error(status: 404, body: #"{"code":"42P01","message":"missing table"}"#,
                      proxyStatus: "PostgREST; error=PGRST205")

    XCTAssertEqual(error.code, "42P01")
    XCTAssertEqual(error.message, "missing table")
  }

  func testTheCodeIsReadFromThePostgrestMemberOfTheProxyStatusHeader() {
    let cases: [(String, String?)] = [
      ("PostgREST; error=PGRST116", "PGRST116"),
      ("postgrest;error=\"42P01\"", "42P01"),
      ("PostgREST ; error = PGRST100", "PGRST100"),
      (#"Envoy; error=connection_timeout, PostgREST; error=PGRST301; details="x""#, "PGRST301"),
      ("PostgREST; details=x", nil),
      ("Envoy; error=x", nil),
      ("PostgREST; error=", nil),
      ("PostgREST; error=\"\"", nil),
      ("", nil),
    ]

    for (header, code) in cases {
      XCTAssertEqual(ResponseErrorParser.postgrestCode(inProxyStatus: header), code, header)
    }
  }

  func testAProxyStatusWithoutPostgrestCodeGivesAPlatformError() {
    let error = error(status: 502, body: " ", proxyStatus: "Envoy; error=connection_timeout")

    XCTAssertEqual(error, FirebaseSQLError(message: "HTTP 502:  ", category: .platform,
                                           status: 502))
  }

  // MARK: - FirebaseSQLError

  func testAnErrorHasNoOptionalFieldsByDefault() {
    let error = FirebaseSQLError(message: "m", category: .client)

    XCTAssertEqual(error.message, "m")
    XCTAssertEqual(error.category, .client)
    XCTAssertNil(error.code)
    XCTAssertNil(error.status)
    XCTAssertNil(error.details)
    XCTAssertNil(error.hint)
  }

  func testTheDescriptionContainsEveryField() {
    let error = FirebaseSQLError(message: "duplicate key", category: .postgrest, code: "23505",
                                 status: 409, details: "Key (id)=(1) already exists.",
                                 hint: "Use upsert().")

    XCTAssertEqual(
      error.description,
      "FirebaseSQLError(category: sql-postgrest, code: 23505, status: 409, details: Key (id)=(1) " +
        "already exists., hint: Use upsert().): duplicate key"
    )
    XCTAssertEqual(FirebaseSQLError(message: "m", category: .client).description,
                   "FirebaseSQLError(category: sql-client): m")
  }

  func testTheLocalizedDescriptionIsTheMessage() {
    let error: any Error = FirebaseSQLError(message: "The token is not valid.",
                                            category: .platform, status: 401)

    XCTAssertEqual(error.localizedDescription, "The token is not valid.")
    XCTAssertEqual((error as? LocalizedError)?.errorDescription, "The token is not valid.")
  }

  func testTheCategoriesAndTheCodesOfTheSDK() {
    XCTAssertEqual(FirebaseSQLErrorCategory.postgrest.rawValue, "sql-postgrest")
    XCTAssertEqual(FirebaseSQLErrorCategory.platform.rawValue, "sql-platform")
    XCTAssertEqual(FirebaseSQLErrorCategory.client.rawValue, "sql-client")
    XCTAssertEqual(FirebaseSQLErrorCategory.client.description, "sql-client")
    XCTAssertEqual(FirebaseSQLError.Code.invalidArgument, "INVALID_ARGUMENT")
    XCTAssertEqual(FirebaseSQLError.Code.reservedHeader, "RESERVED_HEADER")
    XCTAssertEqual(FirebaseSQLError.Code.alreadyInitialized, "ALREADY_INITIALIZED")
    XCTAssertEqual(FirebaseSQLError.Code.terminated, "TERMINATED")
    XCTAssertEqual(FirebaseSQLError.Code.dryRunNotApplied, "DRY_RUN_NOT_APPLIED")
  }

  func testErrorsWithEqualFieldsAreEqual() {
    let error = FirebaseSQLError(message: "m", category: .postgrest, code: "c", status: 400,
                                 details: "d", hint: "h")
    let different = [
      FirebaseSQLError(message: "n", category: .postgrest, code: "c", status: 400, details: "d",
                       hint: "h"),
      FirebaseSQLError(message: "m", category: .platform, code: "c", status: 400, details: "d",
                       hint: "h"),
      FirebaseSQLError(message: "m", category: .postgrest, code: nil, status: 400, details: "d",
                       hint: "h"),
      FirebaseSQLError(message: "m", category: .postgrest, code: "c", status: 401, details: "d",
                       hint: "h"),
      FirebaseSQLError(message: "m", category: .postgrest, code: "c", status: 400, details: nil,
                       hint: "h"),
      FirebaseSQLError(message: "m", category: .postgrest, code: "c", status: 400, details: "d",
                       hint: nil),
    ]

    XCTAssertEqual(error, FirebaseSQLError(message: "m", category: .postgrest, code: "c",
                                           status: 400, details: "d", hint: "h"))
    for other in different {
      XCTAssertNotEqual(error, other)
    }
    XCTAssertEqual(Set([error, error] + different).count, 1 + different.count)
  }
}
