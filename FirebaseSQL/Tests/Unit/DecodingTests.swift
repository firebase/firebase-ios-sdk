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

/// Tests the `OperationResult` of `execute()` and the decoding of its value.
final class DecodingTests: XCTestCase {
  private static let todos = #"[{"id":1,"title":"Buy milk","done":false},"# +
    #"{"id":2,"title":"Call Mom","done":true}]"#

  func testTheValueIsTheDecodedBody() async throws {
    let fixture = SQLFixture(responses: [.json(Self.todos)])

    let todos: [Todo] = try await fixture.sql.from("todos").select().execute().value

    XCTAssertEqual(todos, [
      Todo(id: 1, title: "Buy milk", done: false), Todo(id: 2, title: "Call Mom", done: true),
    ])
  }

  func testExecuteDecodesTheInferredResultType() async throws {
    let fixture = SQLFixture(responses: [.json(Self.todos, headers: ["Content-Range": "0-1/2"])])

    let result: OperationResult<[Todo]> = try await fixture.sql.from("todos").select(count: .exact)
      .execute()

    XCTAssertEqual(result.value.map(\.id), [1, 2])
    XCTAssertEqual(result.count, 2)
    XCTAssertEqual(result.status, 200)
    XCTAssertEqual(result.data, Data(Self.todos.utf8))
  }

  func testSingleDecodesTheObject() async throws {
    let fixture = SQLFixture(responses: [.json(#"{"id":1,"title":"Buy milk","done":false}"#)])

    let todo: Todo = try await fixture.sql.from("todos").select().eq("id", value: 1).single()
      .execute().value

    XCTAssertEqual(todo, Todo(id: 1, title: "Buy milk", done: false))
  }

  func testMaybeSingleDecodesNilWhenNoRowMatches() async throws {
    let fixture = SQLFixture(responses: [.json("[]")])

    let todo: Todo? = try await fixture.sql.from("todos").select().eq("id", value: 3)
      .maybeSingle().execute().value

    XCTAssertNil(todo)
  }

  func testTheNullBodyOfAFunctionDecodesAsNil() async throws {
    let fixture = SQLFixture(responses: [.json("null")])

    let value: Int? = try await fixture.sql.rpc("find_id").execute().value

    XCTAssertNil(value)
  }

  func testAWriteWithoutSelectReturnsTheResponseWithoutBody() async throws {
    let fixture = SQLFixture(responses: [.status(201)])

    let result = try await fixture.sql.from("todos").insert(NewTodo(title: "a", done: false))
      .execute()

    XCTAssertEqual(result.status, 201)
    XCTAssertTrue(result.data.isEmpty)
    XCTAssertNil(result.count)
    XCTAssertEqual(result.response?.statusCode, 201)
  }

  func testMaybeSinglePreservesExactDecimalPrecision() async throws {
    let exactAmount = try XCTUnwrap(Decimal(string: "12345678901234567890.123456789"))
    let fixture = SQLFixture(responses: [
      .json(#"[{"id": 1, "amount": 12345678901234567890.123456789}]"#),
    ])

    let item: PricedItem? = try await fixture.sql.from("items").select().eq("id", value: 1)
      .maybeSingle().execute().value

    XCTAssertEqual(item, PricedItem(id: 1, amount: exactAmount))
  }

  func testDecodingAResponseWithoutBodyThrowsADecodingError() async throws {
    let fixture = SQLFixture(responses: [.status(201)])

    let error = await thrownError {
      let _: OperationResult<[Todo]> = try await fixture.sql.from("todos")
        .insert(NewTodo(title: "a", done: false))
        .execute()
    }

    guard case let DecodingError.dataCorrupted(context)? = error as? DecodingError else {
      return XCTFail("\(String(describing: error))")
    }
    XCTAssertTrue(context.codingPath.isEmpty)
    XCTAssertTrue(
      context.debugDescription.hasPrefix(
        "The response has no body to decode as Array<Todo>. A write returns rows only when " +
          "select() follows it"
      ),
      context.debugDescription
    )
  }

  func testAHeadRequestReturnsOnlyTheCount() async throws {
    let fixture = SQLFixture(responses: [
      .status(200, headers: ["Content-Range": "*/42"]), .status(200),
    ])
    let builder = fixture.sql.from("todos").select(head: true, count: .exact)

    let count = try await builder.execute().count
    let error = await thrownError {
      let _: OperationResult<[Todo]> = try await builder.execute()
    }

    XCTAssertEqual(count, 42)
    XCTAssertTrue(error is DecodingError, "\(String(describing: error))")
  }

  func testTheErrorOfTheDecoderIsThrownAsItIs() async throws {
    let fixture = SQLFixture(responses: [.json(#"[{"id":"one","title":"a","done":false}]"#)])

    let error = await thrownError {
      let _: OperationResult<[Todo]> = try await fixture.sql.from("todos").select().execute()
    }

    guard case DecodingError.typeMismatch? = error as? DecodingError else {
      return XCTFail("\(String(describing: error))")
    }
  }

  func testTheDefaultDecoderReadsTheDatesOfPostgres() async throws {
    let fixture = SQLFixture(responses: [.json(
      #"[{"name":"Launch","startsAt":"2001-09-09T01:46:40.25+00:00"},"# +
        #"{"name":"Party","startsAt":"2001-09-09"}]"#
    )])

    let events: [Event] = try await fixture.sql.from("events").select().execute().value

    XCTAssertEqual(events, [
      Event(name: "Launch", startsAt: Date(timeIntervalSince1970: 1_000_000_000.25)),
      Event(name: "Party", startsAt: Date(timeIntervalSince1970: 999_993_600)),
    ])
  }

  func testTheDefaultDecoderKeepsThePropertyNames() async throws {
    let fixture = SQLFixture(responses: [.json(#"[{"is_done":true}]"#)])

    let error = await thrownError {
      let _: OperationResult<[Chore]> = try await fixture.sql.from("chores").select().execute()
    }

    guard case DecodingError.keyNotFound? = error as? DecodingError else {
      return XCTFail("\(String(describing: error))")
    }
  }

  func testTheGivenDecoderDecodesTheBody() async throws {
    let fixture = SQLFixture(responses: [.json(#"[{"is_done":true}]"#)])
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase

    let result: OperationResult<[Chore]> = try await fixture.sql.from("chores").select()
      .execute(decoder: decoder)

    XCTAssertEqual(result.value, [Chore(isDone: true)])
  }

  func testStringReturnsTheBodyAsText() async throws {
    let fixture = SQLFixture(responses: [
      FakeResponse(body: Data("héllo".utf8)), FakeResponse(body: Data([0xFF, 0xFE, 0xFD])),
      FakeResponse(body: Data("abc".utf16BigEndianBytes)),
    ])

    let utf8 = try await fixture.sql.from("t").select().execute()
    let invalid = try await fixture.sql.from("t").select().execute()
    let utf16 = try await fixture.sql.from("t").select().execute()

    XCTAssertEqual(utf8.string(), "héllo")
    XCTAssertNil(invalid.string())
    XCTAssertEqual(utf16.string(encoding: .utf16BigEndian), "abc")
  }

  func testTheResponseKeepsItsHeaders() async throws {
    let fixture = SQLFixture(responses: [
      .json("[]", headers: ["Preference-Applied": "count=exact", "X-Request-Id": "abc"]),
    ])

    let result = try await fixture.sql.from("todos").select(count: .exact).execute()

    XCTAssertEqual(result.response?.value(forHTTPHeaderField: "preference-applied"),
                   "count=exact")
    XCTAssertEqual(result.response?.value(forHTTPHeaderField: "x-request-id"), "abc")
  }
}

private extension String {
  /// The UTF-16 big-endian bytes of the string, without a byte order mark.
  var utf16BigEndianBytes: [UInt8] {
    utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
  }
}
