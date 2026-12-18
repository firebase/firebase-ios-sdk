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

import FirebaseSQL
import Foundation
import XCTest

/// The modifiers and the response formats against the live service.
final class ModifierTests: LiveServiceTestCase {
  /// `order`, `limit`, and `range` select exactly one row.
  func testLimitAndRangeSelectOneRowOfTheOrderedRows() async throws {
    let ids = try await insertProducts(product("Product A"), product("Product B"),
                                       product("Product C"))
    let ordered = sql.from("products")
      .select("id, name")
      .in("id", values: ids)
      .order("name", ascending: false)

    let first = try await ordered.limit(1).executeOrFail()
    let second = try await ordered.range(from: 1, to: 1).executeOrFail()

    XCTAssertEqual(try names(of: first), ["Product C"])
    XCTAssertEqual(try names(of: second), ["Product B"])
  }

  /// A filter after `order(_:)`, `limit(_:)`, and `setHeader(name:value:)` returns the same rows as
  /// before them: the database filters the rows before it sorts them and applies the limit.
  func testFiltersAfterModifiersReturnTheSameRowsAsBeforeThem() async throws {
    let ids = try await insertProducts(
      product("Order D", ["is_active": true]),
      product("Order C", ["is_active": false]),
      product("Order B", ["is_active": true]),
      product("Order A", ["is_active": true])
    )

    let filtersFirst = try await sql.from("products")
      .select("id, name")
      .in("id", values: ids)
      .eq("is_active", value: true)
      .order("name", ascending: false)
      .limit(2)
      .executeOrFail()
    let filtersLast = try await sql.from("products")
      .select("id, name")
      .order("name", ascending: false)
      .limit(2)
      .setHeader(name: "X-Request-Source", value: "e2e")
      .in("id", values: ids)
      .eq("is_active", value: true)
      .executeOrFail()

    // Filtering after the limit would leave only "Order D".
    XCTAssertEqual(try names(of: filtersFirst), ["Order D", "Order B"])
    XCTAssertEqual(try names(of: filtersLast), ["Order D", "Order B"])
  }

  /// A HEAD select returns only the count, which is 0 when no row matches.
  func testHeadWithCountReturnsOnlyTheCount() async throws {
    let ids = try await insertProducts(product("Head Product 1"), product("Head Product 2"))

    let result = try await sql.from("products")
      .select(head: true, count: .exact)
      .in("id", values: ids)
      .executeOrFail()
    XCTAssertTrue(result.data.isEmpty)
    XCTAssertEqual(result.count, 2)

    // PostgREST sends `Content-Range: */0` when no row matches.
    let empty = try await sql.from("products")
      .select(head: true, count: .exact)
      .eq("id", value: -1)
      .executeOrFail()
    XCTAssertEqual(empty.count, 0)
  }

  /// `maybeSingle()` on a read returns null for 0 rows, the row for 1 row, and fails for 2 rows.
  func testMaybeSingleReadReturnsNullOrTheRowAndFailsForSeveralRows() async throws {
    let missingID = generateID() // Not inserted.
    let one = try await insertProducts(product("Maybe Product"))
    let duplicates = try await insertProducts(product("Duplicate Name"),
                                              product("Duplicate Name"))

    func maybeSingle(_ ids: [Int64]) -> TransformBuilder {
      sql.from("products").select("id, name").in("id", values: ids).maybeSingle()
    }

    let none = try await maybeSingle([missingID]).executeOrFail()
    let row = try await maybeSingle(one).executeOrFail()
    let error = try await maybeSingle(duplicates).executeAndGetError()

    XCTAssertEqual(none.string(), "null")
    XCTAssertEqual(try rows(of: row), [["id": JSONValue(one[0]), "name": "Maybe Product"]])
    XCTAssertEqual(error.code, "PGRST116")
  }

  /// `maybeSingle()` on an update that matches no row returns null. For a write, the SDK asks
  /// PostgREST for a single object, and PostgREST answers 406 (PGRST116) when no row is affected.
  func testMaybeSingleUpdateWithoutMatchingRowReturnsNull() async throws {
    let result = try await sql.from("products")
      .update(["name": "Nobody"])
      .eq("id", value: -1)
      .select()
      .maybeSingle()
      .executeOrFail()

    XCTAssertEqual(result.string(), "null")
  }

  /// `maybeSingle()` on an update that matches more than one row fails, and PostgREST rolls the
  /// update back.
  func testMaybeSingleUpdateOfSeveralRowsFailsAndRollsBack() async throws {
    let ids = try await insertProducts(product("Maybe A"), product("Maybe B"))

    let error = try await sql.from("products")
      .update(["name": "Changed"])
      .in("id", values: ids)
      .select()
      .maybeSingle()
      .executeAndGetError()

    XCTAssertEqual(error.code, "PGRST116")
    XCTAssertEqual(error.details, "The result contains 2 rows")
    let first = try await readProduct(ids[0])
    let second = try await readProduct(ids[1])
    XCTAssertEqual(first?["name"], "Maybe A")
    XCTAssertEqual(second?["name"], "Maybe B")
  }

  /// `stripNulls()` removes the null fields from arrays, from `single()` objects, and from
  /// `maybeSingle()` results, which the SDK reduces to one row on the client. PostgREST only
  /// strips nulls for the `application/vnd.pgrst.array+json` and
  /// `application/vnd.pgrst.object+json` media types, and ignores `nulls=stripped` on
  /// `application/json`.
  func testStripNullsRemovesNullFieldsFromEachResponseShape() async throws {
    let ids = try await insertProducts(product("Strip Nulls"))
    let query = sql.from("products").select("id, name, description").eq("id", value: ids[0])
    let shapes: [(String, any LiveRequest)] = [
      ("array", query.stripNulls()),
      ("single", query.single().stripNulls()),
      ("maybeSingle", query.maybeSingle().stripNulls()),
    ]

    for (shape, request) in shapes {
      let result = try await request.executeOrFail()

      XCTAssertEqual(try rows(of: result), [["id": JSONValue(ids[0]), "name": "Strip Nulls"]],
                     shape)
    }
  }

  /// `maxAffected(_:)` makes PostgREST reject and roll back a delete that affects more rows.
  func testMaxAffectedRejectsAndRollsBack() async throws {
    let ids = try await insertProducts(product("Max A"), product("Max B"))

    let error = try await sql.from("products")
      .delete()
      .in("id", values: ids)
      .maxAffected(1)
      .executeAndGetError()

    XCTAssertEqual(error.status, 400)
    XCTAssertEqual(error.code, "PGRST124")
    let first = try await readProduct(ids[0])
    let second = try await readProduct(ids[1])
    XCTAssertNotNil(first)
    XCTAssertNotNil(second)
  }

  /// The count of an update is read from the `Content-Range` header of the 204 response.
  func testUpdateWithCountReturnsTheNumberOfUpdatedRows() async throws {
    let ids = try await insertProducts(product("Count A"), product("Count B"))

    let result = try await sql.from("products")
      .update(["is_active": true], count: .exact)
      .in("id", values: ids)
      .executeOrFail()

    XCTAssertEqual(result.status, 204)
    XCTAssertEqual(result.count, 2)
  }

  /// A custom `Prefer` header is sent together with the preferences that the SDK computes, so
  /// PostgREST applies both the custom `tx=rollback` and the computed `return=representation`.
  /// Firebase SQL commits by default, so `e2e_setup.sql` sets `pgrst.db_tx_end` to
  /// `commit-allow-override` in `postgrest.pre_config()`.
  func testCustomPreferHeaderIsMergedWithTheComputedPreferences() async throws {
    let id = generateID()

    let result = try await sql.from("products")
      .insert(["id": id, "name": "Merged Prefer"])
      .select()
      .setHeader(name: "Prefer", value: "tx=rollback")
      .executeOrFail()

    XCTAssertEqual(try names(of: result), ["Merged Prefer"])
    let row = try await readProduct(id)
    XCTAssertNil(row)
  }

  /// `explain(...)` returns the PostgreSQL plan. Firebase SQL turns plans off by default and
  /// answers PGRST107, so `e2e_setup.sql` sets `pgrst.db_plan_enabled` to `true` in
  /// `postgrest.pre_config()`.
  func testExplainReturnsThePlan() async throws {
    let json = try await sql.from("products")
      .select()
      .eq("id", value: -1)
      .explain(format: .json)
      .executeOrFail()
    let text = try await sql.from("products")
      .select()
      .eq("id", value: -1)
      .single()
      .explain(verbose: true)
      .executeOrFail()

    XCTAssertTrue(json.string()?.contains("\"Plan\"") ?? false, "The JSON plan")
    XCTAssertTrue(text.string()?.contains("products") ?? false, "The text plan")
  }

  /// `csv()` returns a header line and one line per row, where PostgREST quotes text values.
  func testCSVReturnsAHeaderAndOneLinePerRow() async throws {
    let ids = try await insertProducts(product("CSV Product"))

    let result = try await sql.from("products")
      .select("id, name")
      .eq("id", value: ids[0])
      .csv()
      .executeOrFail()

    let lines = result.string()?.trimmingCharacters(in: .whitespacesAndNewlines)
      .components(separatedBy: "\n")
    XCTAssertEqual(lines, ["id,name", "\(ids[0]),\"CSV Product\""])
  }
}
