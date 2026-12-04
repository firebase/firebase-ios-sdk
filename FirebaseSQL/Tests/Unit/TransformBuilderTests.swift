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

/// Tests the modifiers, on `FilterBuilder` and on `TransformBuilder`.
final class TransformBuilderTests: XCTestCase {
  private static let object = "application/vnd.pgrst.object+json"
  private static let strippedArray = "application/vnd.pgrst.array+json;nulls=stripped"
  private static let strippedObject = "application/vnd.pgrst.object+json;nulls=stripped"

  // MARK: - order

  func testOrderSendsTheColumnTheDirectionAndThePositionOfTheNulls() async throws {
    let fixture = SQLFixture()
    let todos = fixture.sql.from("todos").select()

    let ascending = try await fixture.send(todos.order("id"))
    let descending = try await fixture.send(todos.order("id", ascending: false))
    let nullsFirst = try await fixture.send(todos.order("id", nullsFirst: true))
    let nullsLast = try await fixture.send(todos.order("id", ascending: false, nullsFirst: false))

    XCTAssertEqual(ascending.filters, ["order=id.asc"])
    XCTAssertEqual(descending.filters, ["order=id.desc"])
    XCTAssertEqual(nullsFirst.filters, ["order=id.asc.nullsfirst"])
    XCTAssertEqual(nullsLast.filters, ["order=id.desc.nullslast"])
  }

  func testTheOrdersOfATableAreJoinedIntoOneParameter() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").select().order("priority", ascending: false).order("id")
    )

    XCTAssertEqual(request.filters, ["order=priority.desc,id.asc"])
  }

  func testOrderOnAReferencedTableUsesAPrefixedParameter() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("countries").select("name, cities(name)").order("name")
        .order("name", ascending: false, referencedTable: "cities").order("id")
    )

    XCTAssertEqual(request.filters, ["order=name.asc,id.asc", "cities.order=name.desc"])
  }

  // MARK: - limit and range

  func testLimitAppliesToTheTableOrToAReferencedTable() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("countries").select().limit(10).limit(2, referencedTable: "cities")
    )

    XCTAssertEqual(request.filters, ["limit=10", "cities.limit=2"])
  }

  func testTheLastLimitWins() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.from("todos").select().limit(5).limit(10))

    XCTAssertEqual(request.filters, ["limit=10"])
  }

  func testRangeSendsTheNumberOfRowsAndTheOffset() async throws {
    let fixture = SQLFixture()

    let page = try await fixture.send(fixture.sql.from("todos").select().range(from: 20, to: 39))
    let embedded = try await fixture.send(
      fixture.sql.from("countries").select().range(from: 0, to: 9)
        .range(from: 5, to: 5, referencedTable: "cities")
    )

    XCTAssertEqual(page.filters, ["limit=20", "offset=20"])
    XCTAssertEqual(embedded.filters, ["limit=10", "cities.limit=1", "offset=0", "cities.offset=5"])
  }

  func testRangeReplacesAnEarlierLimitAndALaterLimitKeepsTheOffset() async throws {
    let fixture = SQLFixture()

    let range = try await fixture.send(
      fixture.sql.from("todos").select().limit(100).range(from: 0, to: 9)
    )
    let limit = try await fixture.send(
      fixture.sql.from("todos").select().range(from: 10, to: 19).limit(5)
    )

    XCTAssertEqual(range.filters, ["limit=10", "offset=0"])
    XCTAssertEqual(limit.filters, ["limit=5", "offset=10"])
  }

  func testLimitAndRangeRejectInvalidValues() async throws {
    let fixture = SQLFixture()
    let todos = fixture.sql.from("todos").select()

    let limit = await fixture.rejection(todos.limit(-1))
    let negative = await fixture.rejection(todos.range(from: -1, to: 2))
    let reversed = await fixture.rejection(todos.range(from: 5, to: 4))
    let tooMany = await fixture.rejection(todos.range(from: 0, to: .max))
    let largest = try await fixture.send(todos.range(from: 1, to: .max))

    XCTAssertEqual(limit?.message, "limit() needs a count of 0 or more, but the count is -1.")
    XCTAssertEqual(negative?.message, "range() needs 0 <= from <= to, but from is -1 and to is 2.")
    XCTAssertEqual(reversed?.message, "range() needs 0 <= from <= to, but from is 5 and to is 4.")
    XCTAssertEqual(
      tooMany?.message,
      "range() returns at most Int.max rows, but from is 0 and to is \(Int.max)."
    )
    XCTAssertEqual(largest.filters, ["limit=\(Int.max)", "offset=1"])
  }

  func testATopLevelLimitOrRangeIsRejectedOnAnUpdateOrADelete() async throws {
    let fixture = SQLFixture()
    let update = try fixture.sql.from("todos").update(["done": true])
    let delete = fixture.sql.from("todos").delete()

    let limit = await fixture.rejection(update.limit(1))
    let range = await fixture.rejection(delete.range(from: 0, to: 1))
    let embedded = try await fixture.send(
      delete.select("id, tags(name)").limit(1, referencedTable: "tags")
    )

    XCTAssertEqual(
      limit?.message,
      "limit() does not limit the rows that an update() or a delete() changes: every row that " +
        "the filters match would still change. Use maxAffected() to limit them, or pass a " +
        "referencedTable to limit the embedded rows that select() returns."
    )
    XCTAssertTrue(range?.message.hasPrefix("range() does not limit the rows") ?? false)
    XCTAssertEqual(embedded.filters, ["tags.limit=1"])
  }

  func testTheQueryParametersFollowAFixedOrder() async throws {
    let fixture = SQLFixture()
    let rows: [[String: any Encodable]] = [["id": 1, "title": "a"], ["id": 2, "done": true]]

    let request = try await fixture.send(
      fixture.sql.from("todos").upsert(rows, onConflict: "id").order("id").limit(5)
        .eq("tags.name", value: "home").select("id, tags(name)")
    )

    XCTAssertEqual(request.query, [
      "select=id, tags(name)", "columns=done,id,title", "on_conflict=id", "tags.name=eq.home",
      "limit=5", "order=id.asc",
    ])
  }

  func testTheFirstRejectedArgumentIsThrown() async throws {
    let fixture = SQLFixture()

    let error = await fixture.rejection(
      fixture.sql.from("todos").select().limit(-1).range(from: 5, to: 1).maxAffected(1)
    )

    XCTAssertEqual(error?.message, "limit() needs a count of 0 or more, but the count is -1.")
  }

  // MARK: - Response formats

  func testSingleRequestsAnObject() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.from("todos").select().single())

    XCTAssertEqual(request.header("Accept"), Self.object)
  }

  func testMaybeSingleRequestsJSONForAReadAndAnObjectForAWrite() async throws {
    let fixture = SQLFixture()

    let read = try await fixture.send(fixture.sql.from("todos").select().maybeSingle())
    let write = try await fixture.send(
      fixture.sql.from("todos").insert(NewTodo(title: "a", done: false)).select().maybeSingle()
    )

    XCTAssertEqual(read.header("Accept"), "application/json")
    XCTAssertEqual(write.header("Accept"), Self.object)
  }

  func testCsvAndGeojsonRequestTheirMediaTypes() async throws {
    let fixture = SQLFixture()

    let csv = try await fixture.send(fixture.sql.from("todos").select().csv())
    let geojson = try await fixture.send(fixture.sql.from("places").select().geojson())

    XCTAssertEqual(csv.header("Accept"), "text/csv")
    XCTAssertEqual(geojson.header("Accept"), "application/geo+json")
  }

  func testTheLastResponseFormatWins() async throws {
    let fixture = SQLFixture()
    let todos = fixture.sql.from("todos").select()

    let single = try await fixture.send(todos.csv().single())
    let csv = try await fixture.send(todos.single().csv())
    let geojson = try await fixture.send(todos.maybeSingle().geojson())
    let maybeSingle = try await fixture.send(todos.geojson().maybeSingle())

    XCTAssertEqual(single.header("Accept"), Self.object)
    XCTAssertEqual(csv.header("Accept"), "text/csv")
    XCTAssertEqual(geojson.header("Accept"), "application/geo+json")
    XCTAssertEqual(maybeSingle.header("Accept"), "application/json")
  }

  func testStripNullsRequestsAStrippedArrayOrObjectInAnyOrder() async throws {
    let fixture = SQLFixture()
    let todos = fixture.sql.from("todos").select()
    let insert = try fixture.sql.from("todos").insert(NewTodo(title: "a", done: false)).select()

    let array = try await fixture.send(todos.stripNulls())
    let objectAfter = try await fixture.send(todos.stripNulls().single())
    let objectBefore = try await fixture.send(todos.single().stripNulls())
    let maybeSingleRead = try await fixture.send(todos.maybeSingle().stripNulls())
    let maybeSingleWrite = try await fixture.send(insert.stripNulls().maybeSingle())

    XCTAssertEqual(array.header("Accept"), Self.strippedArray)
    XCTAssertEqual(objectAfter.header("Accept"), Self.strippedObject)
    XCTAssertEqual(objectBefore.header("Accept"), Self.strippedObject)
    XCTAssertEqual(maybeSingleRead.header("Accept"), Self.strippedArray)
    XCTAssertEqual(maybeSingleWrite.header("Accept"), Self.strippedObject)
  }

  func testStripNullsCannotBeCombinedWithCsvInAnyOrder() async throws {
    let fixture = SQLFixture()
    let todos = fixture.sql.from("todos").select()

    let after = await fixture.rejection(todos.stripNulls().csv())
    let before = await fixture.rejection(todos.csv().stripNulls())
    let replaced = try await fixture.send(todos.csv().single().stripNulls())

    let message =
      "stripNulls() cannot be combined with csv(): PostgREST strips nulls only from JSON."
    XCTAssertEqual(after?.message, message)
    XCTAssertEqual(before?.message, message)
    XCTAssertEqual(replaced.header("Accept"), Self.strippedObject)
  }

  func testStripNullsDoesNotChangeGeojson() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.from("places").select().stripNulls().geojson())

    XCTAssertEqual(request.header("Accept"), "application/geo+json")
  }

  func testExplainRequestsThePlanOfTheResponse() async throws {
    let fixture = SQLFixture()
    let todos = fixture.sql.from("todos").select()

    let text = try await fixture.send(todos.explain())
    let json = try await fixture.send(
      todos.explain(analyze: true, verbose: true, settings: true, buffers: true, wal: true,
                    format: .json)
    )
    let some = try await fixture.send(todos.explain(analyze: true, buffers: true))

    XCTAssertEqual(text.header("Accept"),
                   #"application/vnd.pgrst.plan+text; for="application/json""#)
    XCTAssertEqual(
      json.header("Accept"),
      #"application/vnd.pgrst.plan+json; for="application/json"; "# +
        "options=analyze|verbose|settings|buffers|wal"
    )
    XCTAssertEqual(
      some.header("Accept"),
      #"application/vnd.pgrst.plan+text; for="application/json"; options=analyze|buffers"#
    )
  }

  func testExplainKeepsTheResponseFormatInAnyOrder() async throws {
    let fixture = SQLFixture()
    let todos = fixture.sql.from("todos").select()

    let single = try await fixture.send(todos.single().explain())
    let csv = try await fixture.send(todos.explain().csv())
    let stripped = try await fixture.send(todos.stripNulls().explain(format: .json))

    XCTAssertEqual(
      single.header("Accept"),
      #"application/vnd.pgrst.plan+text; for="application/vnd.pgrst.object+json""#
    )
    XCTAssertEqual(csv.header("Accept"), #"application/vnd.pgrst.plan+text; for="text/csv""#)
    XCTAssertEqual(
      stripped.header("Accept"),
      #"application/vnd.pgrst.plan+json; for="application/vnd.pgrst.array+json;nulls=stripped""#
    )
  }

  // MARK: - Preferences

  func testMaxAffectedSendsStrictHandling() async throws {
    let fixture = SQLFixture()

    let update = try await fixture.send(
      fixture.sql.from("todos").update(["done": true]).eq("list", value: 1).maxAffected(5)
    )
    let delete = try await fixture.send(fixture.sql.from("todos").delete().maxAffected(0))

    XCTAssertEqual(update.header("Prefer"), "handling=strict,max-affected=5")
    XCTAssertEqual(delete.header("Prefer"), "handling=strict,max-affected=0")
  }

  func testMaxAffectedWorksOnlyWithAnUpdateADeleteOrAFunctionCall() async throws {
    let fixture = SQLFixture()

    let select = await fixture.rejection(fixture.sql.from("todos").select().maxAffected(1))
    try await fixture.rejection(
      fixture.sql.from("todos").insert(NewTodo(title: "a", done: false)).maxAffected(1)
    )
    try await fixture.rejection(
      fixture.sql.from("todos").upsert(NewTodo(title: "a", done: false)).maxAffected(1)
    )
    let negative = await fixture.rejection(fixture.sql.from("todos").delete().maxAffected(-1))

    XCTAssertEqual(
      select?.message,
      "maxAffected() works only with update(), delete(), and rpc(): PostgREST ignores it for " +
        "other requests, so it would not limit the rows that they change."
    )
    XCTAssertEqual(
      negative?.message,
      "maxAffected() needs a count of 0 or more, but the count is -1."
    )
  }

  func testDryRunRollsBackTheTransaction() async throws {
    let fixture = SQLFixture(responses: [
      .status(201, headers: ["Preference-Applied": "tx=rollback"]),
    ])

    let request = try await fixture.send(
      fixture.sql.from("todos").insert(NewTodo(title: "a", done: false)).dryRun()
    )

    XCTAssertEqual(request.header("Prefer"), "tx=rollback,handling=strict")
  }

  func testThePreferencesFollowAFixedOrder() async throws {
    let fixture = SQLFixture(responses: [
      .status(200, headers: ["Preference-Applied": "tx=rollback"]),
    ])

    let request = try await fixture.send(
      fixture.sql.from("todos").update(["done": true], returning: .representation, count: .exact)
        .maxAffected(2).dryRun()
    )

    XCTAssertEqual(
      request.header("Prefer"),
      "tx=rollback,handling=strict,max-affected=2,return=representation,count=exact"
    )
  }

  // MARK: - Headers

  func testSetHeaderAddsAHeader() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").select().setHeader(name: "X-Trace-Id", value: "abc 123")
    )

    XCTAssertEqual(request.header("x-trace-id"), "abc 123")
  }

  func testSetHeaderReplacesTheComputedAcceptInAnyCase() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").select().single().setHeader(name: "accept", value: "text/plain")
    )

    XCTAssertEqual(request.header("Accept"), "text/plain")
    XCTAssertEqual(request.headerNames.filter { $0 == "accept" }.count, 1)
  }

  func testSetHeaderReplacesAnEarlierValueInAnyCase() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").select().setHeader(name: "X-A", value: "1")
        .setHeader(name: "x-a", value: "2")
    )

    XCTAssertEqual(request.header("X-A"), "2")
    XCTAssertEqual(request.headerNames.filter { $0 == "x-a" }.count, 1)
  }

  func testACustomPreferIsMergedBeforeTheComputedPreferences() async throws {
    let fixture = SQLFixture()
    let insert = try fixture.sql.from("todos").insert(NewTodo(title: "a", done: false))

    let merged = try await fixture.send(
      insert.select().setHeader(name: "prefer", value: "timezone=UTC")
    )
    let alone = try await fixture.send(insert.setHeader(name: "Prefer", value: "timezone=UTC"))

    XCTAssertEqual(merged.header("Prefer"), "timezone=UTC,return=representation")
    XCTAssertEqual(alone.header("Prefer"), "timezone=UTC")
  }

  func testACustomPreferCannotOverrideTheSafetyPreferences() async throws {
    let fixture = SQLFixture(responses: [
      .status(204, headers: ["Preference-Applied": "tx=rollback"]),
    ])

    let request = try await fixture.send(
      fixture.sql.from("todos").delete(returning: .minimal).eq("id", value: 1).maxAffected(1)
        .dryRun().setHeader(name: "Prefer", value: "tx=commit,handling=lenient,max-affected=9")
    )

    // PostgREST uses the first value of each preference.
    XCTAssertEqual(
      request.header("Prefer"),
      "tx=rollback,handling=strict,max-affected=1,tx=commit,handling=lenient,max-affected=9," +
        "return=minimal"
    )
  }

  func testSetHeaderRejectsTheReservedHeadersInAnyCase() async throws {
    let fixture = SQLFixture()
    let names = [
      "x-firebase-auth-token", "Authorization", "X-FIREBASE-APPCHECK", "x-goog-api-client",
      "X-Client-Version", "x-firebase-gmpid", "Accept-Profile", "content-profile",
      "X-Retry-Count", "x-firebase-sqlconnect-affinity", "x-goog-request-params",
      "X-Firebase-Client", "x-firebase-client-log-type",
    ]

    for name in names {
      let error = await fixture.rejection(
        fixture.sql.from("todos").select().setHeader(name: name, value: "value"),
        code: FirebaseSQLError.Code.reservedHeader
      )

      XCTAssertTrue(
        error?.message.hasPrefix(
          "The header \"\(name)\" is reserved by Firebase SQL and cannot be set with setHeader()."
        ) ?? false,
        error?.message ?? ""
      )
    }
    XCTAssertEqual(Set(names.map { $0.lowercased() }), HTTPHeaders.reserved)
  }

  func testTheErrorOfAProfileHeaderNamesSchemaName() async throws {
    let fixture = SQLFixture()

    let error = await fixture.rejection(
      fixture.sql.from("todos").select().setHeader(name: "Accept-Profile", value: "api"),
      code: FirebaseSQLError.Code.reservedHeader
    )

    XCTAssertTrue(
      error?.message.hasSuffix(" Use ServiceConfig.schemaName to choose the schema.") ?? false
    )
  }

  func testSetHeaderRejectsInvalidNamesAndValues() async throws {
    let fixture = SQLFixture()
    let todos = fixture.sql.from("todos").select()

    for name in ["", "Bad Name", "X:Y", "X-é", " Authorization", "Authorization "] {
      let error = await fixture.rejection(todos.setHeader(name: name, value: "v"))

      XCTAssertEqual(
        error?.message,
        "The header name \"\(name)\" passed to setHeader() is not a valid HTTP header name."
      )
    }
    for value in ["a\nb", "a\rb", "a\r\nb", "a\u{0}b"] {
      let error = await fixture.rejection(todos.setHeader(name: "X-A", value: value))

      XCTAssertEqual(
        error?.message,
        "The value of the header \"X-A\" passed to setHeader() contains a line break or a null " +
          "character."
      )
    }
  }

  // MARK: - TransformBuilder

  func testTheModifiersOfATransformBuilderBehaveLikeThoseOfAFilterBuilder() async throws {
    let fixture = SQLFixture(responses: [.json("{}")])

    let request = try await fixture.send(
      fixture.sql.from("todos").select().single().select("id, title")
        .order("id", ascending: false, nullsFirst: true).order("title")
        .limit(3, referencedTable: "users").range(from: 0, to: 9).stripNulls()
        .retry(enabled: false).setHeader(name: "X-Trace", value: "t")
    )

    XCTAssertEqual(request.query, [
      "select=id, title", "users.limit=3", "limit=10", "offset=0",
      "order=id.desc.nullsfirst,title.asc",
    ])
    XCTAssertEqual(request.header("Accept"), Self.strippedObject)
    XCTAssertEqual(request.header("X-Trace"), "t")
  }

  func testTheWriteModifiersOfATransformBuilder() async throws {
    let fixture = SQLFixture(responses: [
      .json("{}", headers: ["Preference-Applied": "tx=rollback"]),
    ])

    let request = try await fixture.send(
      fixture.sql.from("todos").update(["done": true]).eq("id", value: 1).single()
        .maxAffected(1).dryRun().select("id")
    )

    XCTAssertEqual(request.query, ["select=id", "id=eq.1"])
    XCTAssertEqual(
      request.header("Prefer"),
      "tx=rollback,handling=strict,max-affected=1,return=representation"
    )
    XCTAssertEqual(request.header("Accept"), Self.object)
  }

  func testTheFormatsOfATransformBuilder() async throws {
    let fixture = SQLFixture()
    let single = fixture.sql.from("todos").select().single()

    let maybeSingle = try await fixture.send(single.maybeSingle())
    let csv = try await fixture.send(single.csv())
    let geojson = try await fixture.send(single.geojson())
    let explain = try await fixture.send(single.geojson().explain(verbose: true, format: .json))
    let again = try await fixture.send(single.csv().single())

    XCTAssertEqual(maybeSingle.header("Accept"), "application/json")
    XCTAssertEqual(csv.header("Accept"), "text/csv")
    XCTAssertEqual(geojson.header("Accept"), "application/geo+json")
    XCTAssertEqual(
      explain.header("Accept"),
      #"application/vnd.pgrst.plan+json; for="application/geo+json"; options=verbose"#
    )
    XCTAssertEqual(again.header("Accept"), Self.object)
  }

  func testTheRejectionsOfATransformBuilder() async throws {
    let fixture = SQLFixture()
    let single = fixture.sql.from("todos").select().single()

    await fixture.rejection(single.limit(-1))
    await fixture.rejection(single.range(from: 2, to: 1))
    await fixture.rejection(single.maxAffected(1))
    await fixture.rejection(single.csv().stripNulls())
    await fixture.rejection(
      single.setHeader(name: "Authorization", value: "Bearer x"),
      code: FirebaseSQLError.Code.reservedHeader
    )
  }
}
