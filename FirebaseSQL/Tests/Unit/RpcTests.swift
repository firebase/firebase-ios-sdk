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

final class RpcTests: XCTestCase {
  /// Arguments of every JSON type.
  private struct Arguments: Encodable {
    let ids: [Int]
    let tags: [String]
    let filter: [String: String]
    let nested: [[Int]]
    let mixed: [Int?]
    let objects: [[String: Int]]
    let text: String
  }

  // MARK: - POST

  func testAFunctionWithoutArgumentsIsCalledWithAnEmptyObject() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.rpc("count_open_todos"))

    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.url?.absoluteString, SQLTestValues.serviceURL + "/rpc/count_open_todos")
    XCTAssertEqual(request.bodyText, "{}")
    XCTAssertEqual(request.header("Content-Type"), "application/json")
    XCTAssertNil(request.header("Prefer"))
    XCTAssertNil(request.header("Accept"))
  }

  func testTheArgumentsArePostedAsAJSONObject() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.rpc("add_numbers", params: Numbers(a: 2, b: 3))
    )

    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.relativeURL, "/rpc/add_numbers")
    XCTAssertJSONEqual(request.httpBody, #"{"a": 2, "b": 3}"#)
  }

  func testArgumentsOfDifferentTypesArePostedAsAJSONObject() async throws {
    let fixture = SQLFixture()
    let uuid = try XCTUnwrap(UUID(uuidString: "E621E1F8-C36C-495A-93FC-0C247A3E6E5F"))
    let params: [String: any Encodable] = [
      "day": "2026-12-01",
      "limit": 5,
      "active": true,
      "tags": ["urgent", "home"],
      "bounds": ["min": 1, "max": 10],
      "numbers": Numbers(a: 2, b: 3),
      "requestId": uuid,
    ]

    let request = try await fixture.send(fixture.sql.rpc("todos_due_before", params: params))

    XCTAssertJSONEqual(
      request.httpBody,
      #"{"day": "2026-12-01", "limit": 5, "active": true, "tags": ["urgent", "home"], "# +
        #""bounds": {"min": 1, "max": 10}, "numbers": {"a": 2, "b": 3}, "# +
        #""requestId": "E621E1F8-C36C-495A-93FC-0C247A3E6E5F"}"#
    )
  }

  func testArgumentsThatAreNotAnObjectAreRejected() {
    let sql = SQLFixture().sql
    let prefix = "The arguments of a function must be an object, like a struct or a dictionary, " +
      "but are "

    let array = syncSQLError { try sql.rpc("f", params: [1, 2]) }
    let string = syncSQLError { try sql.rpc("f", params: "x") }
    let number = syncSQLError { try sql.rpc("f", params: 5, get: true) }

    XCTAssertEqual(array?.message, prefix + "an array.")
    XCTAssertEqual(array?.code, FirebaseSQLError.Code.invalidArgument)
    XCTAssertEqual(string?.message, prefix + "a single value.")
    XCTAssertEqual(number?.message, prefix + "a single value.")
  }

  func testNullArgumentsCallTheFunctionWithoutArguments() async throws {
    let fixture = SQLFixture()

    let post = try await fixture.send(fixture.sql.rpc("f", params: Int?.none))
    let get = try await fixture.send(fixture.sql.rpc("f", params: Int?.none, get: true))

    XCTAssertEqual(post.httpMethod, "POST")
    XCTAssertEqual(post.bodyText, "{}")
    XCTAssertEqual(get.httpMethod, "GET")
    XCTAssertEqual(get.relativeURL, "/rpc/f")
  }

  func testTheCountIsSentInThePreferHeader() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.rpc("f", count: .planned))

    XCTAssertEqual(request.header("Prefer"), "count=planned")
  }

  func testFiltersOfAPostCallAreSentInTheQuery() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.rpc("search", params: ["term": "milk"]).eq("done", value: false).order("id")
        .limit(5)
    )

    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.query, ["done=eq.false", "limit=5", "order=id.asc"])
    XCTAssertJSONEqual(request.httpBody, #"{"term": "milk"}"#)
  }

  func testArgumentsThatStartWithADollarArePosted() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.rpc("f", params: ["$x": 1]))

    XCTAssertJSONEqual(request.httpBody, #"{"$x": 1}"#)
  }

  func testSelectAfterAPostCallSelectsTheColumnsOfTheResult() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.rpc("f").select("id, title"))

    XCTAssertEqual(request.query, ["select=id, title"])
    XCTAssertEqual(request.header("Prefer"), "return=representation")
  }

  // MARK: - GET and HEAD

  func testGetSendsTheArgumentsAsQueryParametersInTheOrderOfTheirNames() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.rpc("f", params: ["b": "x y", "a": 1, "c": true, "d": 2.5], get: true)
    )

    XCTAssertEqual(request.httpMethod, "GET")
    XCTAssertEqual(request.relativeURL, "/rpc/f?a=1&b=x%20y&c=true&d=2.5")
    XCTAssertNil(request.httpBody)
    XCTAssertNil(request.header("Content-Type"))
  }

  func testGetKeepsTheDigitsOfTheNumbers() async throws {
    struct Bounds: Encodable {
      let min: Double
    }
    let fixture = SQLFixture()
    let params: [String: any Encodable] = [
      "sum": 0.1 + 0.2,
      "bounds": Bounds(min: 0.1),
      "big": Decimal(string: "123456789012345678901234567890")!,
      "list": [0.1, 0.2],
    ]

    let request = try await fixture.send(fixture.sql.rpc("f", params: params, get: true))

    XCTAssertEqual(request.query, [
      "big=123456789012345678901234567890", #"bounds={"min":0.1}"#, "list={0.1,0.2}",
      "sum=0.30000000000000004",
    ])
  }

  func testGetSendsArraysAsArrayLiteralsAndObjectsAsJSON() async throws {
    let fixture = SQLFixture()
    let arguments = Arguments(
      ids: [1, 2], tags: ["a b", "c"], filter: ["k": "v/w", "a": "b"], nested: [[1], [2]],
      mixed: [1, nil], objects: [["a": 1]], text: "x,y{z}"
    )

    let request = try await fixture.send(fixture.sql.rpc("f", params: arguments, get: true))

    XCTAssertEqual(request.query, [
      #"filter={"a":"b","k":"v/w"}"#, "ids={1,2}", "mixed={1,NULL}", "nested={{1},{2}}",
      #"objects={"{\"a\":1}"}"#, #"tags={"a b",c}"#, "text=x,y{z}",
    ])
  }

  func testGetLeavesOutTheNullArguments() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.rpc("f", params: ["a": Int?.none, "b": 1], get: true)
    )

    XCTAssertEqual(request.query, ["b=1"])
  }

  func testGetSendsDatesAsTimestamps() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.rpc(
      "events_after", params: ["day": Date(timeIntervalSince1970: 1_000_000_000)], get: true
    ))

    XCTAssertEqual(request.query, ["day=2001-09-09T01:46:40.000000Z"])
  }

  func testGetArgumentsComeBeforeTheFilters() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.rpc("f", params: ["z": 1], get: true).eq("a", value: 2).order("a").limit(3)
    )

    XCTAssertEqual(request.query, ["z=1", "a=eq.2", "limit=3", "order=a.asc"])
  }

  func testGetRejectsArgumentsThatStartWithADollar() async throws {
    let fixture = SQLFixture()

    let error = try await fixture.rejection(fixture.sql.rpc("f", params: ["$x": 1], get: true))

    XCTAssertEqual(
      error?.message,
      "The query parameter \"$x\" starts with \"$\", which the server ignores, so the request " +
        "would run without it."
    )
  }

  func testHeadSendsTheArgumentsAndTheCount() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.rpc("f", params: ["a": 1], head: true, count: .exact)
    )

    XCTAssertEqual(request.httpMethod, "HEAD")
    XCTAssertEqual(request.query, ["a=1"])
    XCTAssertEqual(request.header("Prefer"), "count=exact")
    XCTAssertNil(request.httpBody)
  }

  func testEachMethodOfAFunctionCallWithoutArguments() async throws {
    let fixture = SQLFixture()

    let post = try await fixture.send(fixture.sql.rpc("f"))
    let get = try await fixture.send(fixture.sql.rpc("f", get: true))
    let head = try await fixture.send(fixture.sql.rpc("f", head: true, count: .exact))
    let headWins = try await fixture.send(fixture.sql.rpc("f", head: true, get: true))
    let headWithArguments = try await fixture.send(
      fixture.sql.rpc("f", params: ["a": 1], head: true, get: true)
    )

    XCTAssertEqual(post.httpMethod, "POST")
    XCTAssertEqual(get.httpMethod, "GET")
    XCTAssertEqual(get.relativeURL, "/rpc/f")
    XCTAssertEqual(head.httpMethod, "HEAD")
    XCTAssertEqual(head.header("Prefer"), "count=exact")
    XCTAssertEqual(headWins.httpMethod, "HEAD")
    XCTAssertEqual(headWithArguments.httpMethod, "HEAD")
  }

  // MARK: - Function names

  func testTheFunctionNameIsSentAsOnePathSegment() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.rpc("my fn/x"))

    XCTAssertEqual(request.relativePath, "/rpc/my%20fn%2Fx")
  }

  func testEmptyAndDotFunctionNamesAreRejected() async throws {
    let fixture = SQLFixture()

    for name in ["", ".", ".."] {
      let error = await fixture.rejection(fixture.sql.rpc(name))
      try await fixture.rejection(fixture.sql.rpc(name, params: ["a": 1]))
      try await fixture.rejection(fixture.sql.rpc(name, params: ["a": 1, "b": "c"], get: true))

      XCTAssertEqual(
        error?.message,
        "The function name must not be empty, \".\", or \"..\", but is \"\(name)\"."
      )
    }
  }

  // MARK: - Encoding

  func testTheGivenEncoderEncodesTheArguments() async throws {
    let fixture = SQLFixture()
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase

    let post = try await fixture.send(
      fixture.sql.rpc("f", params: Chore(isDone: true), encoder: encoder)
    )
    let get = try await fixture.send(
      fixture.sql.rpc("f", params: Chore(isDone: true), get: true, encoder: encoder)
    )

    XCTAssertJSONEqual(post.httpBody, #"{"is_done": true}"#)
    XCTAssertEqual(get.query, ["is_done=true"])
  }

  func testTheErrorOfTheEncoderIsThrown() {
    let sql = SQLFixture().sql

    XCTAssertThrowsError(try sql.rpc("f", params: ["x": Double.nan])) { error in
      XCTAssertTrue(error is EncodingError, "\(error)")
    }
  }

  // MARK: - Modifiers

  func testMaxAffectedWorksWithAFunctionCall() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.rpc("archive_old_todos").maxAffected(3))

    XCTAssertEqual(request.header("Prefer"), "handling=strict,max-affected=3")
  }

  func testSingleAndMaybeSingleOfAPostCallRequestAnObject() async throws {
    let fixture = SQLFixture()

    let single = try await fixture.send(fixture.sql.rpc("f").single())
    let maybeSingle = try await fixture.send(fixture.sql.rpc("f").maybeSingle())
    let getMaybeSingle = try await fixture.send(fixture.sql.rpc("f", get: true).maybeSingle())

    XCTAssertEqual(single.header("Accept"), "application/vnd.pgrst.object+json")
    XCTAssertEqual(maybeSingle.header("Accept"), "application/vnd.pgrst.object+json")
    XCTAssertEqual(getMaybeSingle.header("Accept"), "application/json")
  }

  func testACustomHeaderIsSentWithTheCount() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.rpc("f", count: .exact).setHeader(name: "X-Request-Id", value: "42")
    )

    XCTAssertEqual(request.header("Prefer"), "count=exact")
    XCTAssertEqual(request.header("X-Request-Id"), "42")
  }

  func testTheSchemaIsSentInTheProfileHeaderOfTheMethod() async throws {
    let fixture = SQLFixture(config: ServiceConfig(serviceID: "my-service",
                                                   location: "us-central1",
                                                   schemaName: "api"))

    let post = try await fixture.send(fixture.sql.rpc("f"))
    let get = try await fixture.send(fixture.sql.rpc("f", get: true))
    let head = try await fixture.send(fixture.sql.rpc("f", head: true))

    XCTAssertEqual(post.header("Content-Profile"), "api")
    XCTAssertNil(post.header("Accept-Profile"))
    for request in [get, head] {
      XCTAssertEqual(request.header("Accept-Profile"), "api")
      XCTAssertNil(request.header("Content-Profile"))
    }
  }

  // MARK: - Results

  func testTheValueOfAFunctionIsDecoded() async throws {
    let fixture = SQLFixture(responses: [.json("5")])

    let sum: Int = try await fixture.sql.rpc("add_numbers", params: Numbers(a: 2, b: 3)).execute()
      .value

    XCTAssertEqual(sum, 5)
  }

  func testTheRowsOfAFunctionAreDecodedWithTheCount() async throws {
    let fixture = SQLFixture(responses: [.json(
      #"[{"id": 1, "title": "Buy milk", "done": false}]"#,
      headers: ["Content-Range": "0-0/7"]
    )])

    let result: OperationResult<[Todo]> = try await fixture.sql
      .rpc("todos_due_before", params: ["day": "2026-12-01"], get: true, count: .exact)
      .limit(1)
      .execute()

    XCTAssertEqual(result.value, [Todo(id: 1, title: "Buy milk", done: false)])
    XCTAssertEqual(result.count, 7)
  }
}
