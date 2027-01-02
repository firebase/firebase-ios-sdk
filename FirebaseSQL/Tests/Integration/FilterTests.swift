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

/// The filters against the live service: each one matches exactly the expected rows.
final class FilterTests: LiveServiceTestCase {
  /// Each comparison operator matches exactly the expected rows, and excludes the others.
  func testComparisonOperatorsMatchExactlyTheExpectedRows() async throws {
    let ids = try await insertProducts(product("A_Product"), product("B_Product"),
                                       product("C_Product"))
    let (a, b, c) = (ids[0], ids[1], ids[2])

    try await assertIDs([a], among: ids, "eq id") { $0.eq("id", value: a) }
    try await assertIDs([b, c], among: ids, "neq id") { $0.neq("id", value: a) }
    try await assertIDs([b], among: ids, "eq name") { $0.eq("name", value: "B_Product") }
    try await assertIDs([a, c], among: ids, "neq name") { $0.neq("name", value: "B_Product") }
    try await assertIDs([b, c], among: ids, "gt") { $0.gt("name", value: "A_Product") }
    try await assertIDs([b, c], among: ids, "gte") { $0.gte("name", value: "B_Product") }
    try await assertIDs([a, b], among: ids, "lt") { $0.lt("name", value: "C_Product") }
    try await assertIDs([a, b], among: ids, "lte") { $0.lte("name", value: "B_Product") }
  }

  /// `like` is case sensitive and `ilike` is not.
  func testLikeAndIlike() async throws {
    let ids = try await insertProducts(product("HelloWorld"), product("Other"))

    try await assertIDs([ids[0]], among: ids, "like") { $0.like("name", pattern: "%World") }
    try await assertIDs([], among: ids, "like lowercase") { $0.like("name", pattern: "%world") }
    try await assertIDs([ids[0]], among: ids, "ilike") { $0.ilike("name", pattern: "%world") }
  }

  /// `is` uses the PostgREST `is` operator for true, false, and null.
  func testIsMatchesBooleansAndNull() async throws {
    let ids = try await insertProducts(
      product("Is True", ["is_active": true]),
      product("Is Null", ["is_active": Bool?.none]),
      product("Is False", ["is_active": false])
    )

    try await assertIDs([ids[0]], among: ids, "is true") { $0.is("is_active", value: true) }
    try await assertIDs([ids[1]], among: ids, "is null") { $0.is("is_active", value: nil) }
    try await assertIDs([ids[2]], among: ids, "is false") { $0.is("is_active", value: false) }
  }

  /// `in`, `notIn`, and `filter` and `not` with ``FilterOperator/in`` match plain values and values
  /// that contain a comma or parentheses. PostgREST splits a list on every comma outside double
  /// quotes, so `in.(Doe, John)` holds the two values `Doe` and ` John`, and the wrong row comes
  /// back without an error. Such values must be sent quoted, as `in.("Doe, John")`.
  func testInAndNotInMatchPlainAndQuotedValues() async throws {
    let ids = try await insertProducts(
      product("Doe, John"),
      product("Doe"),
      product("In (Paren)"),
      product("In Plain")
    )
    let (comma, doe, paren, plain) = (ids[0], ids[1], ids[2], ids[3])
    let quoted = ["Doe, John", "In (Paren)"]

    try await assertIDs([comma, doe], among: ids, "in plain") {
      $0.in("id", values: [comma, doe])
    }
    try await assertIDs([doe, paren, plain], among: ids, "notIn plain") {
      $0.notIn("id", values: [comma])
    }
    try await assertIDs([comma, plain], among: ids, "filter in plain") {
      $0.filter("id", operator: .in, value: [comma, plain])
    }
    try await assertIDs([doe, paren], among: ids, "not in plain") {
      $0.not("id", operator: .in, value: [comma, plain])
    }
    try await assertIDs([comma, paren], among: ids, "in quoted") {
      $0.in("name", values: quoted)
    }
    try await assertIDs([comma], among: ids, "in comma only") {
      $0.in("name", values: ["Doe, John"])
    }
    try await assertIDs([doe, plain], among: ids, "notIn quoted") {
      $0.notIn("name", values: quoted)
    }
    try await assertIDs([doe, paren, plain], among: ids, "notIn comma only") {
      $0.notIn("name", values: ["Doe, John"])
    }
    try await assertIDs([comma, paren], among: ids, "filter in quoted") {
      $0.filter("name", operator: .in, value: quoted)
    }
    try await assertIDs([doe, plain], among: ids, "not in quoted") {
      $0.not("name", operator: .in, value: quoted)
    }
    try await assertIDs([comma, paren, plain], among: ids, "not eq") {
      $0.not("name", operator: .eq, value: "Doe")
    }
  }

  /// `or(_:)` combines with the other filters as `AND (… OR …)`.
  func testOrCombinesWithTheOtherFilters() async throws {
    let ids = try await insertProducts(
      product("Cheap Active", ["is_active": true, "description": "Group A"]),
      product("Expensive Inactive", ["is_active": false, "description": "Group B"]),
      product("Cheap Inactive", ["is_active": false, "description": "Group A"]),
      // Only the `or` excludes this row.
      product("Pricey Active", ["is_active": true, "description": "Group A"])
    )

    // description == 'Group A' AND (is_active == false OR name == 'Cheap Active')
    let result = try await sql.from("products")
      .select("name")
      .in("id", values: ids)
      .eq("description", value: "Group A")
      .or("is_active.eq.false,name.eq.Cheap Active")
      .order("name")
      .executeOrFail()

    XCTAssertEqual(try names(of: result), ["Cheap Active", "Cheap Inactive"])
  }

  /// `or(_:referencedTable:)` filters the embedded resource: the embedded category is null when it
  /// doesn't match the conditions.
  func testOrOnAReferencedTableFiltersTheEmbeddedResource() async throws {
    let categoryID = try await insertCategory("Or Category")
    let ids = try await insertProducts(product("Or Product", ["category_id": categoryID]))

    func read(_ conditions: String) async throws -> [[String: JSONValue]] {
      try await rows(of: sql.from("products")
        .select("name, categories(name)")
        .eq("id", value: ids[0])
        .or(conditions, referencedTable: "categories")
        .executeOrFail())
    }

    let noMatch = try await read("name.eq.Nope,name.eq.Other")
    let match = try await read("name.eq.Nope,name.eq.Or Category")
    XCTAssertEqual(noMatch, [["name": "Or Product", "categories": nil]])
    XCTAssertEqual(match, [["name": "Or Product", "categories": ["name": "Or Category"]]])
  }

  /// Array and range filters on plain values, with a range literal that contains a space.
  func testArrayAndRangeFiltersOnPlainValues() async throws {
    let ids = try await insertProducts(
      product("Advanced 1", ["tags": ["sale", "winter"], "price_range": "[10, 50)"]),
      product("Advanced 2", ["tags": ["clearance", "summer"], "price_range": "[50, 100)"])
    )

    try await assertNames(["Advanced 1"], among: ids, "contains") {
      $0.contains("tags", value: ["winter"])
    }
    try await assertNames(["Advanced 2"], among: ids, "overlaps") {
      $0.overlaps("tags", value: ["summer", "spring"])
    }
    // [10, 50) is strictly left of [50, 100).
    try await assertNames(["Advanced 1"], among: ids, "rangeLt") {
      $0.rangeLt("price_range", range: "[50, 100)")
    }
  }

  /// Array filter values that contain a comma or a space are quoted in the PostgreSQL array
  /// literal. Unquoted, `{a,b}` is the array of `a` and `b`.
  func testArrayFiltersWithCommaAndSpaceInValues() async throws {
    let ids = try await insertProducts(
      product("Array A", ["tags": ["a,b", "c d"]]),
      product("Array B", ["tags": ["a", "b"]])
    )

    try await assertNames(["Array A"], among: ids, "contains") {
      $0.contains("tags", value: ["a,b"])
    }
    try await assertNames(["Array A"], among: ids, "containedBy") {
      $0.containedBy("tags", value: ["a,b", "c d", "e"])
    }
    try await assertNames(["Array A"], among: ids, "overlaps") {
      $0.overlaps("tags", value: ["c d", "x"])
    }
    try await assertNames(["Array B"], among: ids, "contains a and b") {
      $0.contains("tags", value: ["a", "b"])
    }
  }

  /// The range filters use the PostgreSQL range operators.
  func testRangeFilters() async throws {
    let ids = try await insertProducts(
      product("Range A", ["price_range": "[10,50)"]),
      product("Range B", ["price_range": "[50,100)"])
    )

    try await assertNames(["Range A", "Range B"], among: ids, "rangeGt") {
      $0.rangeGt("price_range", range: "[1,5)")
    }
    try await assertNames(["Range A"], among: ids, "rangeLt") {
      $0.rangeLt("price_range", range: "[50,100)")
    }
    try await assertNames(["Range A", "Range B"], among: ids, "rangeGte") {
      $0.rangeGte("price_range", range: "[10,20)")
    }
    try await assertNames(["Range A"], among: ids, "rangeLte") {
      $0.rangeLte("price_range", range: "[40,60)")
    }
    try await assertNames(["Range A"], among: ids, "rangeAdjacent") {
      $0.rangeAdjacent("price_range", range: "[50,60)")
    }
    try await assertNames(["Range A", "Range B"], among: ids, "ov") {
      $0.filter("price_range", operator: .ov, value: "[40,60)")
    }
  }

  /// Like patterns that contain a comma are quoted in the PostgreSQL array literal.
  func testQuantifiedLikeFilters() async throws {
    let ids = try await insertProducts(product("Doe, John"), product("Doe"))

    try await assertNames(["Doe, John"], among: ids, "likeAnyOf") {
      $0.likeAnyOf("name", patterns: ["%Doe, J%", "%xyz%"])
    }
    try await assertNames(["Doe, John"], among: ids, "likeAllOf") {
      $0.likeAllOf("name", patterns: ["Doe*", "*John"])
    }
    try await assertNames(["Doe"], among: ids, "iLikeAnyOf") {
      $0.iLikeAnyOf("name", patterns: ["doe", "%XYZ%"])
    }
    try await assertNames(["Doe, John"], among: ids, "iLikeAllOf") {
      $0.iLikeAllOf("name", patterns: ["doe%", "%, j%"])
    }
  }

  /// The `(any)` and `(all)` operators, which ``FilterOperator`` doesn't have, compare with each
  /// element of an array literal, sent with `filter(_:operator:value:)` and a string operator.
  func testQuantifiedFilterOperators() async throws {
    let ids = try await insertProducts(product("Alpha"), product("Bravo"), product("Charlie"))

    try await assertNames(["Alpha", "Charlie"], among: ids, "eq(any) id") {
      $0.filter("id", operator: "eq(any)", value: [ids[0], ids[2]].filterValue)
    }
    try await assertNames(["Bravo"], among: ids, "eq(any) name") {
      $0.filter("name", operator: "eq(any)", value: ["Bravo", "x"].filterValue)
    }
    try await assertNames(["Charlie"], among: ids, "gt(all)") {
      $0.filter("name", operator: "gt(all)", value: ["A", "Bravo"].filterValue)
    }
    try await assertNames(["Alpha"], among: ids, "lt(any)") {
      $0.filter("name", operator: "lt(any)", value: ["A", "Bravo"].filterValue)
    }
    try await assertNames(["Charlie"], among: ids, "match(all)") {
      $0.filter("name", operator: "match(all)", value: ["^C", "e$"].filterValue)
    }
    try await assertNames(["Alpha", "Bravo"], among: ids, "imatch(any)") {
      $0.filter("name", operator: "imatch(any)", value: ["^a", "^b"].filterValue)
    }
    try await assertNames(["Bravo"], among: ids, "not.eq(any)") {
      $0.filter("name", operator: "not.eq(any)", value: ["Alpha", "Charlie"].filterValue)
    }
  }

  /// `match` and `imatch` use the PostgreSQL `~` and `~*` operators.
  func testMatchAndImatch() async throws {
    let ids = try await insertProducts(product("Doe, John"), product("Doe"))

    try await assertNames(["Doe, John"], among: ids, "match") {
      $0.match("name", pattern: "^Doe, J[a-z]+$")
    }
    try await assertNames(["Doe"], among: ids, "imatch") {
      $0.imatch("name", pattern: "^doe$")
    }
  }

  /// `isDistinct` matches the rows whose value is different, including NULL values.
  func testIsDistinctMatchesNullValues() async throws {
    let ids = try await insertProducts(
      product("Distinct A", ["description": "same"]),
      product("Distinct B", ["description": String?.none])
    )

    try await assertNames(["Distinct B"], among: ids) {
      $0.isDistinct("description", value: "same")
    }
  }

  /// Each text search type uses its PostgREST operator.
  func testTextSearchTypes() async throws {
    let ids = try await insertProducts(
      product("Search Product", ["search_vector": "'quick':1 'fox':2"])
    )

    try await assertIDs(ids, among: ids, "fts") {
      $0.textSearch("search_vector", query: "fox")
    }
    try await assertIDs(ids, among: ids, "plfts") {
      $0.textSearch("search_vector", query: "quick fox", type: .plain)
    }
    try await assertIDs(ids, among: ids, "phfts") {
      $0.textSearch("search_vector", query: "quick fox", config: "english", type: .phrase)
    }
    try await assertIDs(ids, among: ids, "wfts") {
      $0.textSearch("search_vector", query: "quick fox", config: "english", type: .websearch)
    }
    try await assertIDs([], among: ids, "wfts with exclusion") {
      $0.textSearch("search_vector", query: "quick -fox", config: "english", type: .websearch)
    }
  }

  /// `&`, `=`, `+`, `%`, `#`, `?`, `/`, spaces, and non-ASCII characters must be percent-encoded in
  /// the query string. Otherwise PostgREST splits the parameter, decodes `+` as a space, or never
  /// receives the part after `#`, and the filter doesn't match the row.
  func testFilterValuesWithReservedCharactersAreEncoded() async throws {
    let weirdName = "Tom & Jerry ? 50% Off / clearance + exactly=true #1 café"
    let ids = try await insertProducts(product(weirdName, ["is_active": true]))

    // Filtering on the ID too keeps the test independent of rows left by earlier runs.
    let result = try await sql.from("products")
      .select("id, name")
      .eq("id", value: ids[0])
      .eq("name", value: weirdName)
      .single()
      .executeOrFail(as: TestProduct.self)

    XCTAssertEqual(result.value, TestProduct(id: ids[0], name: weirdName))
  }
}
