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

final class QueryBuilderTests: XCTestCase {
  private static let invalidRows = "The data of an insert or an upsert must be an object or an " +
    "array of objects, like a struct or a dictionary, but is "

  // MARK: - select

  func testSelectReadsEveryColumnByDefault() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.from("todos").select())

    XCTAssertEqual(request.httpMethod, "GET")
    XCTAssertEqual(request.url?.absoluteString, SQLTestValues.serviceURL + "/todos?select=%2A")
    XCTAssertNil(request.httpBody)
    XCTAssertNil(request.header("Prefer"))
    XCTAssertNil(request.header("Accept"))
    XCTAssertNil(request.header("Content-Type"))
    XCTAssertNil(request.header("Accept-Profile"))
    XCTAssertNil(request.header("Content-Profile"))
  }

  func testSelectSendsTheColumnsAsTheyAre() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").select("id, title, name:users(name), price::text")
    )

    XCTAssertEqual(request.query, ["select=id, title, name:users(name), price::text"])
    XCTAssertEqual(
      request.relativeURL,
      "/todos?select=id%2C%20title%2C%20name%3Ausers%28name%29%2C%20price%3A%3Atext"
    )
  }

  func testSelectReplacesTheLineBreaksOutsideQuotedNamesWithSpaces() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").select("\n  id,\n\ttitle,\r\n\"first\nname\"  \n")
    )

    XCTAssertEqual(request.query, ["select=id, \ttitle, \"first\nname\""])
  }

  func testSelectWithHeadSendsAHeadRequestThatCountsTheRows() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").select(head: true, count: .exact).eq("done", value: false)
    )

    XCTAssertEqual(request.httpMethod, "HEAD")
    XCTAssertEqual(request.query, ["select=*", "done=eq.false"])
    XCTAssertEqual(request.header("Prefer"), "count=exact")
    XCTAssertNil(request.httpBody)
  }

  func testSelectSendsEachCountAlgorithm() async throws {
    let fixture = SQLFixture()
    let counts: [(CountOption, String)] = [
      (.exact, "count=exact"), (.planned, "count=planned"), (.estimated, "count=estimated"),
    ]

    for (count, preference) in counts {
      let request = try await fixture.send(fixture.sql.from("todos").select(count: count))

      XCTAssertEqual(request.httpMethod, "GET")
      XCTAssertEqual(request.header("Prefer"), preference)
    }
  }

  // MARK: - Table names

  func testTheTableNameIsSentAsOnePathSegment() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.from("my table/ü?#%").select())
    let dotted = try await fixture.send(fixture.sql.from("a.b").select())

    XCTAssertEqual(request.relativePath, "/my%20table%2F%C3%BC%3F%23%25")
    XCTAssertEqual(dotted.relativePath, "/a.b")
  }

  func testEmptyAndDotTableNamesAreRejected() async throws {
    let fixture = SQLFixture()

    for name in ["", ".", ".."] {
      let error = await fixture.rejection(fixture.sql.from(name).select())

      XCTAssertEqual(
        error?.message,
        "The table name must not be empty, \".\", or \"..\", but is \"\(name)\"."
      )
      await fixture.rejection(fixture.sql.from(name).delete())
    }
  }

  // MARK: - insert

  func testInsertSendsTheRowAsTheBody() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").insert(["title": "Buy milk", "done": false])
    )

    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.relativeURL, "/todos")
    XCTAssertJSONEqual(request.httpBody, #"{"title": "Buy milk", "done": false}"#)
    XCTAssertEqual(request.header("Content-Type"), "application/json")
    XCTAssertNil(request.header("Prefer"))
    XCTAssertNil(request.header("Accept"))
  }

  func testInsertLeavesOutTheNilPropertiesOfAStruct() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").insert(NewTodo(title: "Buy milk", done: false))
    )

    XCTAssertJSONEqual(request.httpBody, #"{"title": "Buy milk", "done": false}"#)
    XCTAssertEqual(request.query, [])
  }

  func testInsertOfAnArraySendsTheKeysOfEveryRowAsColumns() async throws {
    let fixture = SQLFixture()
    let rows: [[String: any Encodable]] = [
      ["title": "Buy milk", "done": false],
      ["title": "Call Mom", "priority": 2],
    ]

    let request = try await fixture.send(fixture.sql.from("todos").insert(rows))

    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.query, ["columns=done,priority,title"])
    XCTAssertJSONEqual(
      request.httpBody,
      #"[{"title": "Buy milk", "done": false}, {"title": "Call Mom", "priority": 2}]"#
    )
  }

  func testInsertOfAnArrayOfStructsSendsColumns() async throws {
    let fixture = SQLFixture()
    let rows = [
      NewTodo(title: "Buy milk", done: false, note: "2%"),
      NewTodo(title: "Call Mom", done: true),
    ]

    let request = try await fixture.send(fixture.sql.from("todos").insert(rows))

    XCTAssertEqual(request.query, ["columns=done,note,title"])
  }

  func testInsertQuotesTheColumnsThatAreNotPlainNames() async throws {
    let fixture = SQLFixture()
    let rows: [[String: any Encodable]] = [
      ["id": 1, "first name": "Ada"],
      ["a\"b": true, "$x": 2],
    ]

    let request = try await fixture.send(fixture.sql.from("people").insert(rows))

    XCTAssertEqual(request.query, [#"columns=$x,"a\"b","first name",id"#])
  }

  func testTheColumnsOfAnInsertSkipTheValuesOfItsRows() async throws {
    let fixture = SQLFixture()
    let rows: [[String: any Encodable]] = [
      ["note": #"},{"a":1}],["#, "tags": ["x,y", "]"], "meta": ["deep": [["k": 1]]]],
      ["caf\u{e9}": 0.1, "id": 2],
    ]

    let request = try await fixture.send(fixture.sql.from("todos").insert(rows))

    XCTAssertEqual(request.query, ["columns=\"caf\u{e9}\",id,meta,note,tags"])
  }

  func testInsertOfAnEmptyArraySendsNoColumns() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.from("todos").insert([[String: Int]]()))

    XCTAssertEqual(request.query, [])
    XCTAssertEqual(request.bodyText, "[]")
  }

  func testInsertSendsTheReturningCountAndMissingPreferences() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.from("todos").insert(
      NewTodo(title: "Buy milk", done: false),
      returning: .representation,
      count: .exact,
      defaultToNull: false
    ))
    let minimal = try await fixture.send(
      fixture.sql.from("todos").insert(NewTodo(title: "Buy milk", done: false),
                                       returning: .minimal)
    )

    XCTAssertEqual(request.header("Prefer"), "return=representation,count=exact,missing=default")
    XCTAssertEqual(minimal.header("Prefer"), "return=minimal")
  }

  func testSelectAfterAnInsertReturnsTheWrittenRows() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").insert(NewTodo(title: "Buy milk", done: false))
        .select(" id,\ntitle ")
    )

    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.query, ["select=id, title"])
    XCTAssertEqual(request.header("Prefer"), "return=representation")
  }

  func testInsertRejectsValuesThatAreNotRows() {
    let sql = SQLFixture().sql

    let string = syncSQLError { try sql.from("todos").insert("Buy milk") }
    let number = syncSQLError { try sql.from("todos").insert(42) }
    let null = syncSQLError { try sql.from("todos").insert(Int?.none) }
    let numbers = syncSQLError { try sql.from("todos").insert([1, 2]) }
    let strings = syncSQLError { try sql.from("todos").upsert(["a", "b"]) }

    XCTAssertEqual(string?.message, Self.invalidRows + "a single value.")
    XCTAssertEqual(string?.code, FirebaseSQLError.Code.invalidArgument)
    XCTAssertEqual(string?.category, .client)
    XCTAssertEqual(number?.message, Self.invalidRows + "a single value.")
    XCTAssertEqual(null?.message, Self.invalidRows + "a single value.")
    XCTAssertEqual(numbers?.message, Self.invalidRows + "an array of other values.")
    XCTAssertEqual(strings?.message, Self.invalidRows + "an array of other values.")
  }

  func testInsertUsesTheGivenEncoder() async throws {
    let fixture = SQLFixture()
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase

    let request = try await fixture.send(
      fixture.sql.from("chores").insert(Chore(isDone: true), encoder: encoder)
    )

    XCTAssertJSONEqual(request.httpBody, #"{"is_done": true}"#)
  }

  func testInsertWritesDatesAsTimestampsByDefault() async throws {
    let fixture = SQLFixture()
    let event = Event(name: "Launch", startsAt: Date(timeIntervalSince1970: 1_000_000_000.25))

    let request = try await fixture.send(fixture.sql.from("events").insert(event))

    XCTAssertJSONEqual(
      request.httpBody,
      #"{"name": "Launch", "startsAt": "2001-09-09T01:46:40.250000Z"}"#
    )
  }

  func testInsertThrowsTheErrorOfTheEncoder() {
    let sql = SQLFixture().sql

    XCTAssertThrowsError(try sql.from("todos").insert(["value": Double.nan])) { error in
      XCTAssertTrue(error is EncodingError, "\(error)")
    }
  }

  func testTheValuesOfADictionaryAreEncodedWithTheStrategiesOfTheEncoder() async throws {
    let fixture = SQLFixture()
    let values: [String: any Encodable] = try [
      "name": "Launch",
      "startsAt": Date(timeIntervalSince1970: 1_000_000_000.25),
      "price": XCTUnwrap(Decimal(string: "9.99")),
      "site": XCTUnwrap(URL(string: "https://example.com/a")),
      "logo": Data([1, 2, 3]),
      "tags": ["swift", "sql"],
      "meta": ["min": 1, "max": 5],
      "note": String?.none,
    ]
    let expected =
      #"{"name": "Launch", "startsAt": "2001-09-09T01:46:40.250000Z", "price": 9.99, "# +
      #""site": "https://example.com/a", "logo": "\\x010203", "tags": ["swift", "sql"], "# +
      #""meta": {"min": 1, "max": 5}, "note": null}"#

    let insert = try await fixture.send(fixture.sql.from("events").insert(values))
    let insertRows = try await fixture.send(fixture.sql.from("events").insert([values]))
    let upsert = try await fixture.send(fixture.sql.from("events").upsert(values))
    let upsertRows = try await fixture.send(fixture.sql.from("events").upsert([values]))
    let update = try await fixture.send(fixture.sql.from("events").update(values))
    let call = try await fixture.send(fixture.sql.rpc("add_event", params: values))

    for request in [insert, upsert, update, call] {
      XCTAssertJSONEqual(request.httpBody, expected)
    }
    for request in [insertRows, upsertRows] {
      XCTAssertJSONEqual(request.httpBody, "[\(expected)]")
    }
  }

  func testTheValuesOfADictionaryAreEncodedWithTheGivenEncoder() async throws {
    let fixture = SQLFixture()
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970

    let request = try await fixture.send(fixture.sql.from("events").insert(
      ["name": "Launch", "startsAt": Date(timeIntervalSince1970: 100)], encoder: encoder
    ))

    XCTAssertJSONEqual(request.httpBody, #"{"name": "Launch", "startsAt": 100}"#)
  }

  // MARK: - upsert

  func testUpsertMergesTheDuplicatesOfThePrimaryKey() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").upsert(["id": 42, "title": "Buy oat milk"])
    )

    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.query, [])
    XCTAssertEqual(request.header("Prefer"), "resolution=merge-duplicates")
    XCTAssertJSONEqual(request.httpBody, #"{"id": 42, "title": "Buy oat milk"}"#)
  }

  func testUpsertWithOnConflictCanIgnoreTheDuplicates() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.from("users").upsert(
      ["email": "ada@example.com", "name": "Ada"], onConflict: "email", ignoreDuplicates: true
    ))

    XCTAssertEqual(request.query, ["on_conflict=email"])
    XCTAssertEqual(request.header("Prefer"), "resolution=ignore-duplicates")
  }

  func testUpsertOfAnArraySendsTheColumnsBeforeOnConflict() async throws {
    let fixture = SQLFixture()
    let rows: [[String: any Encodable]] = [["id": 1, "title": "a"], ["id": 2, "done": true]]

    let request = try await fixture.send(
      fixture.sql.from("todos").upsert(rows, onConflict: "id").select()
    )

    XCTAssertEqual(request.query, ["select=*", "columns=done,id,title", "on_conflict=id"])
    XCTAssertEqual(request.header("Prefer"), "return=representation,resolution=merge-duplicates")
  }

  func testUpsertSendsEveryPreferenceInAFixedOrder() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.from("todos").upsert(
      NewTodo(title: "Buy milk", done: false),
      returning: .representation,
      count: .planned,
      ignoreDuplicates: true,
      defaultToNull: false
    ))

    XCTAssertEqual(
      request.header("Prefer"),
      "return=representation,count=planned,missing=default,resolution=ignore-duplicates"
    )
  }

  func testUpsertLeavesABlankOnConflictToTheServer() async throws {
    let fixture = SQLFixture()

    for onConflict in ["", "  ", "\n", " \r\n\t"] {
      let request = try await fixture.send(
        fixture.sql.from("todos").upsert(NewTodo(title: "Buy milk", done: false),
                                         onConflict: onConflict)
      )

      XCTAssertEqual(request.query, ["on_conflict=\(onConflict)"])
    }
  }

  // MARK: - update

  func testUpdateSendsAPatchWithTheValuesAndTheFilters() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").update(["done": true]).eq("id", value: 42)
    )

    XCTAssertEqual(request.httpMethod, "PATCH")
    XCTAssertEqual(request.relativeURL, "/todos?id=eq.42")
    XCTAssertJSONEqual(request.httpBody, #"{"done": true}"#)
    XCTAssertEqual(request.header("Content-Type"), "application/json")
    XCTAssertNil(request.header("Prefer"))
  }

  func testUpdateSendsTheReturningAndCountPreferences() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.from("chores").update(
      Chore(isDone: true), returning: .representation, count: .exact
    ))

    XCTAssertEqual(request.header("Prefer"), "return=representation,count=exact")
    XCTAssertJSONEqual(request.httpBody, #"{"isDone": true}"#)
  }

  func testUpdateOfADictionaryWithValuesOfDifferentTypes() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").update(["done": true, "priority": 2, "note": "now"])
    )

    XCTAssertJSONEqual(request.httpBody, #"{"done": true, "priority": 2, "note": "now"}"#)
  }

  func testUpdateRejectsValuesThatAreNotAnObject() {
    let sql = SQLFixture().sql

    let errors = [
      syncSQLError { try sql.from("todos").update([1, 2]) },
      syncSQLError { try sql.from("todos").update("done") },
      syncSQLError { try sql.from("todos").update([["done": true]]) },
    ]

    for error in errors {
      XCTAssertEqual(error?.code, FirebaseSQLError.Code.invalidArgument)
      XCTAssertEqual(
        error?.message,
        "The data of an update must be an object, like a struct or a dictionary."
      )
    }
  }

  // MARK: - delete

  func testDeleteSendsADeleteWithoutBody() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.from("todos").delete().eq("id", value: 42))

    XCTAssertEqual(request.httpMethod, "DELETE")
    XCTAssertEqual(request.relativeURL, "/todos?id=eq.42")
    XCTAssertNil(request.httpBody)
    XCTAssertEqual(request.header("Content-Type"), "application/json")
    XCTAssertNil(request.header("Prefer"))
  }

  func testDeleteSendsTheReturningAndCountPreferences() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").delete(returning: .representation, count: .estimated)
    )

    XCTAssertEqual(request.header("Prefer"), "return=representation,count=estimated")
  }

  // MARK: - Schema

  func testTheSchemaIsSentInTheProfileHeaderOfTheMethod() async throws {
    let fixture = SQLFixture(config: ServiceConfig(serviceID: "my-service",
                                                   location: "us-central1",
                                                   schemaName: "inventory"))
    let builders: [(String, any ExecutableBuilder)] = try [
      ("GET", fixture.sql.from("items").select()),
      ("HEAD", fixture.sql.from("items").select(head: true)),
      ("POST", fixture.sql.from("items").insert(["name": "box"])),
      ("POST", fixture.sql.from("items").upsert(["name": "box"])),
      ("PATCH", fixture.sql.from("items").update(["name": "box"])),
      ("DELETE", fixture.sql.from("items").delete()),
    ]

    for (method, builder) in builders {
      let request = try await fixture.send(builder)

      let isRead = method == "GET" || method == "HEAD"
      XCTAssertEqual(request.httpMethod, method)
      XCTAssertEqual(request.header("Accept-Profile"), isRead ? "inventory" : nil, method)
      XCTAssertEqual(request.header("Content-Profile"), isRead ? nil : "inventory", method)
    }
  }

  func testNoSchemaSendsNoProfileHeader() async throws {
    let fixture = SQLFixture()

    let read = try await fixture.send(fixture.sql.from("items").select())
    let write = try await fixture.send(fixture.sql.from("items").delete())

    for request in [read, write] {
      XCTAssertNil(request.header("Accept-Profile"))
      XCTAssertNil(request.header("Content-Profile"))
    }
  }

  // MARK: - Immutability

  func testAQueryBuilderCanStartSeveralRequests() async throws {
    let fixture = SQLFixture()
    let todos = fixture.sql.from("todos")

    let read = try await fixture.send(todos.select())
    let delete = try await fixture.send(todos.delete().eq("id", value: 1))
    let insert = try await fixture.send(todos.insert(NewTodo(title: "Buy milk", done: false)))

    XCTAssertEqual(read.httpMethod, "GET")
    XCTAssertEqual(read.relativeURL, "/todos?select=%2A")
    XCTAssertEqual(delete.httpMethod, "DELETE")
    XCTAssertEqual(delete.relativeURL, "/todos?id=eq.1")
    XCTAssertEqual(insert.httpMethod, "POST")
    XCTAssertEqual(insert.relativeURL, "/todos")
  }

  func testFiltersAndModifiersDoNotChangeTheBuilderTheyAreCalledOn() async throws {
    let fixture = SQLFixture()
    let base = fixture.sql.from("todos").select()

    _ = base.eq("done", value: false).order("id").limit(5).setHeader(name: "X-A", value: "1")
    _ = base.single().stripNulls()
    _ = base.maxAffected(1)
    let request = try await fixture.send(base)

    XCTAssertEqual(request.query, ["select=*"])
    XCTAssertNil(request.header("Accept"))
    XCTAssertNil(request.header("X-A"))
  }

  func testAWriteBuilderCanBeTheBaseOfSeveralRequests() async throws {
    let fixture = SQLFixture()
    let update = try fixture.sql.from("todos").update(["done": true])

    let first = try await fixture.send(update.eq("id", value: 1))
    let second = try await fixture.send(update.eq("id", value: 2).select())

    XCTAssertEqual(first.query, ["id=eq.1"])
    XCTAssertNil(first.header("Prefer"))
    XCTAssertEqual(second.query, ["select=*", "id=eq.2"])
    XCTAssertEqual(second.header("Prefer"), "return=representation")
  }

  func testABuilderCanBeExecutedMoreThanOnce() async throws {
    let fixture = SQLFixture()
    let builder = fixture.sql.from("todos").select().eq("id", value: 1)

    let first = try await fixture.send(builder)
    let second = try await fixture.send(builder)

    XCTAssertEqual(first.url, second.url)
    XCTAssertEqual(first.allHTTPHeaderFields, second.allHTTPHeaderFields)
  }

  func testABuilderCanBeSharedBetweenTasks() async throws {
    let fixture = SQLFixture()
    let builder = fixture.sql.from("todos").select().eq("done", value: false)

    try await withThrowingTaskGroup(of: Void.self) { group in
      for _ in 0 ..< 20 {
        group.addTask { _ = try await builder.execute() }
      }
      try await group.waitForAll()
    }

    let urls = fixture.transport.requests.compactMap { $0.url?.absoluteString }
    XCTAssertEqual(urls.count, 20)
    XCTAssertEqual(Set(urls), [SQLTestValues.serviceURL + "/todos?select=%2A&done=eq.false"])
  }

  // MARK: - Filters of a write

  func testAFilterOfTheTableAfterAnInsertOrAnUpsertIsRejected() async throws {
    let fixture = SQLFixture()
    let row = NewTodo(title: "a", done: false)
    let insert = try fixture.sql.from("todos").insert(row).eq("owner_id", value: "u1")
    let upsert = try fixture.sql.from("todos").upsert(row).or("done.is.false,priority.gt.1")

    let insertError = await fixture.rejection(insert)
    await fixture.rejection(upsert)

    XCTAssertEqual(
      insertError?.message,
      "The filter \"owner_id\" can't follow insert() or upsert(): PostgREST ignores the " +
        "filters of the table in a POST request, so every row of the body would be written. " +
        "Only a filter of an embedded resource of select(), such as \"items.done\", can follow " +
        "them."
    )
  }

  func testAFilterOfAnEmbeddedResourceCanFollowAnInsert() async throws {
    let fixture = SQLFixture()
    let builder = try fixture.sql.from("todos").insert(NewTodo(title: "a", done: false))
      .select("id, items(*)").eq("items.done", value: false)
      .or("name.eq.a,name.eq.b", referencedTable: "items")

    let request = try await fixture.send(builder)

    XCTAssertEqual(request.filters, ["items.done=eq.false", "items.or=(name.eq.a,name.eq.b)"])
  }

  func testAFilterOfAnEmbeddedResourceOnAnUpdateOrADeleteIsRejected() async throws {
    let fixture = SQLFixture()
    let update = try fixture.sql.from("countries").update(["visited": true])
      .select("id, cities(name)").eq("cities.name", value: "Paris")
    let delete = fixture.sql.from("countries").delete().eq("id", value: 1)
      .or("name.eq.Paris", referencedTable: "cities")

    let updateError = await fixture.rejection(update)
    await fixture.rejection(delete)

    XCTAssertEqual(
      updateError?.message,
      "The filter \"cities.name\" of an embedded resource doesn't restrict the rows that an " +
        "update() or a delete() changes: PostgREST applies it only to the embedded rows of the " +
        "response. Filter on the columns of the table instead."
    )
  }

  func testJSONPathFiltersAndTheFiltersOfAFunctionAreNotEmbedded() async throws {
    let fixture = SQLFixture()

    let update = try await fixture.send(
      fixture.sql.from("docs").update(["done": true]).eq("data->>a.b", value: 1)
        .eq("order", value: 2)
    )
    let rpc = try await fixture.send(fixture.sql.rpc("f").eq("id", value: 1))

    XCTAssertEqual(update.filters, ["data->>a.b=eq.1", #""order"=eq.2"#])
    XCTAssertEqual(rpc.filters, ["id=eq.1"])
  }
}
