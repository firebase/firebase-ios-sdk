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

/// Inserts, upserts, updates, deletes, and reads against the live service.
final class ReadWriteTests: LiveServiceTestCase {
  /// A row is read back with two filters, `single()`, and a `Decodable` value.
  func testInsertedRowIsReadBackWithFiltersAndSingle() async throws {
    let ids = try await insertProducts(
      product("Inactive Product", ["description": "Multiple", "is_active": false]),
      product("Active Product", ["description": "Multiple", "is_active": true])
    )

    let result = try await sql.from("products")
      .select("id, name")
      .in("id", values: ids)
      .eq("description", value: "Multiple")
      .eq("is_active", value: false)
      .single()
      .executeOrFail(as: TestProduct.self)

    XCTAssertEqual(result.value, TestProduct(id: ids[0], name: "Inactive Product"))
  }

  /// An insert returns no body, and with `select()` it returns the inserted row.
  func testInsertReturnsTheRowOnlyWithSelect() async throws {
    let minimalID = generateID()
    let minimal = try await sql.from("products")
      .insert(["id": minimalID, "name": "Min Product"])
      .executeOrFail()
    XCTAssertTrue(minimal.data.isEmpty)
    let minimalRow = try await readProduct(minimalID)
    XCTAssertEqual(minimalRow?["name"], "Min Product")

    let representationID = generateID()
    let representation = try await sql.from("products")
      .insert(["id": representationID, "name": "Rep Product"])
      .select()
      .executeOrFail()
    XCTAssertEqual(try ids(of: representation), [representationID])
    XCTAssertEqual(try names(of: representation), ["Rep Product"])
  }

  /// An array body inserts every row, and the rows decode into an array.
  func testInsertOfAListInsertsEveryRow() async throws {
    let id1 = generateID()
    let id2 = generateID()
    let inserted = try await sql.from("products")
      .insert([
        ["id": id1, "name": "List Product 1", "is_active": false],
        ["id": id2, "name": "List Product 2", "is_active": true],
      ])
      .select()
      .executeOrFail()
    XCTAssertEqual(try names(of: inserted).sortedByDescription(),
                   ["List Product 1", "List Product 2"])

    let read = try await sql.from("products")
      .select("id, name")
      .in("id", values: [id1, id2])
      .order("name")
      .executeOrFail(as: [TestProduct].self)
    XCTAssertEqual(read.value, [
      TestProduct(id: id1, name: "List Product 1"),
      TestProduct(id: id2, name: "List Product 2"),
    ])
  }

  /// A bulk insert whose objects have different keys succeeds, and the missing columns become
  /// NULL. PostgREST rejects such a body with PGRST102 ("All object keys must match") unless the
  /// `columns` parameter lists the columns to insert.
  func testInsertOfAListWithDifferentKeysFillsTheMissingColumnsWithNull() async throws {
    let id1 = generateID()
    let id2 = generateID()
    try await sql.from("products")
      .insert([
        ["id": id1, "name": "Bulk Full", "description": "Has description"],
        ["id": id2, "name": "Bulk Partial"],
      ])
      .executeOrFail()

    let full = try await readProduct(id1, columns: "name, description")
    let partial = try await readProduct(id2, columns: "name, description")
    XCTAssertEqual(full, ["name": "Bulk Full", "description": "Has description"])
    XCTAssertEqual(partial, ["name": "Bulk Partial", "description": nil])
  }

  /// A JSON tree body, here a `JSONValue`, is sent as the JSON object that it holds.
  func testInsertOfAJSONObjectBody() async throws {
    let id = generateID()
    try await sql.from("products")
      .insert(JSONValue.object(["id": JSONValue(id), "name": "Json Body Product"]))
      .executeOrFail()

    let row = try await readProduct(id)
    XCTAssertEqual(row?["name"], "Json Body Product")
  }

  /// An enum and a JSON tree inside a dictionary body are sent as a string and an array.
  func testInsertOfADictionaryWithEnumAndJSONArrayValues() async throws {
    let id = generateID()
    try await sql.from("products")
      .insert([
        "id": id,
        "name": "Enum And Json Values",
        "description": Season.winter,
        "tags": JSONValue.array(["sale", "winter"]),
      ])
      .executeOrFail()

    let row = try await readProduct(id, columns: "description, tags")
    XCTAssertEqual(row, ["description": "WINTER", "tags": ["sale", "winter"]])
  }

  /// An update changes only the rows that its filter matches.
  func testUpdateChangesOnlyTheMatchedRow() async throws {
    let ids = try await insertProducts(product("Before Update"), product("Untouched"))

    try await sql.from("products")
      .update(["name": "After Update"])
      .eq("id", value: ids[0])
      .executeOrFail()

    let updated = try await readProduct(ids[0])
    let untouched = try await readProduct(ids[1])
    XCTAssertEqual(updated?["name"], "After Update")
    XCTAssertEqual(untouched?["name"], "Untouched")
  }

  /// An update with a JSON tree body sets the values that the object holds.
  func testUpdateWithAJSONObjectBody() async throws {
    let ids = try await insertProducts(product("Before Json Update"))

    try await sql.from("products")
      .update(JSONValue.object(["name": "After Json Update"]))
      .eq("id", value: ids[0])
      .executeOrFail()

    let row = try await readProduct(ids[0])
    XCTAssertEqual(row?["name"], "After Json Update")
  }

  /// An upsert inserts a new row, then overwrites it.
  func testUpsertInsertsThenUpdatesTheRow() async throws {
    let id = generateID()
    try await sql.from("products")
      .upsert(["id": id, "name": "Upsert 1", "is_active": false], onConflict: "id")
      .executeOrFail()
    let inserted = try await readProduct(id, columns: "name, is_active")
    XCTAssertEqual(inserted, ["name": "Upsert 1", "is_active": false])

    try await sql.from("products")
      .upsert(["id": id, "name": "Upsert 2", "is_active": true], onConflict: "id")
      .executeOrFail()
    let updated = try await readProduct(id, columns: "name, is_active")
    XCTAssertEqual(updated, ["name": "Upsert 2", "is_active": true])
  }

  /// An upsert without `onConflict` resolves conflicts on the primary key, which PostgREST does
  /// when the request has no `on_conflict` parameter. An empty `on_conflict=` fails to parse
  /// (PGRST100).
  func testUpsertWithoutOnConflictUsesThePrimaryKey() async throws {
    let id = generateID()
    try await sql.from("products").upsert(["id": id, "name": "Upsert Default 1"]).executeOrFail()
    try await sql.from("products").upsert(["id": id, "name": "Upsert Default 2"]).executeOrFail()

    let row = try await readProduct(id)
    XCTAssertEqual(row?["name"], "Upsert Default 2")
  }

  /// `ignoreDuplicates` keeps the existing row, and returns no row for it.
  func testUpsertWithIgnoreDuplicatesKeepsTheExistingRow() async throws {
    let ids = try await insertProducts(product("Original Product"))

    let result = try await sql.from("products")
      .upsert(["id": ids[0], "name": "Ignored Product", "is_active": true],
              onConflict: "id",
              ignoreDuplicates: true)
      .select()
      .executeOrFail()

    // ON CONFLICT DO NOTHING returns no row for the ignored duplicate.
    XCTAssertEqual(result.string(), "[]")
    let row = try await readProduct(ids[0])
    XCTAssertEqual(row?["name"], "Original Product")
  }

  /// Same as above for an upsert with `defaultToNull: false`. With `Prefer: missing=default`,
  /// PostgREST uses the column default for a missing key, which is NULL for these columns.
  func testUpsertOfAListWithDifferentKeysUsesTheColumnDefaults() async throws {
    let id1 = generateID()
    let id2 = generateID()
    try await sql.from("products")
      .upsert([
        ["id": id1, "name": "Bulk Upsert Full", "is_active": true],
        ["id": id2, "name": "Bulk Upsert Partial"],
      ], onConflict: "id", defaultToNull: false)
      .executeOrFail()

    let full = try await readProduct(id1, columns: "name, is_active")
    let partial = try await readProduct(id2, columns: "name, is_active")
    XCTAssertEqual(full, ["name": "Bulk Upsert Full", "is_active": true])
    XCTAssertEqual(partial, ["name": "Bulk Upsert Partial", "is_active": nil])
  }

  /// A delete removes the matched row, and returns it with `select()`.
  func testDeleteRemovesTheRowAndReturnsItWhenAsked() async throws {
    let ids = try await insertProducts(product("Delete Rep Product"), product("Delete Me"))

    let withRepresentation = try await sql.from("products")
      .delete()
      .eq("id", value: ids[0])
      .select()
      .executeOrFail()
    let withoutRepresentation = try await sql.from("products")
      .delete()
      .eq("id", value: ids[1])
      .executeOrFail()

    XCTAssertEqual(try names(of: withRepresentation), ["Delete Rep Product"])
    XCTAssertTrue(withoutRepresentation.data.isEmpty)
    let first = try await readProduct(ids[0])
    let second = try await readProduct(ids[1])
    XCTAssertNil(first)
    XCTAssertNil(second)
  }

  /// `insert`, `upsert`, and `update` write an `Encodable` value with its own encoding.
  func testEncodableValuesAreWrittenWithTheirEncoding() async throws {
    let id1 = generateID()
    let id2 = generateID()

    try await sql.from("products").insert(TestProduct(id: id1, name: "Typed Insert"))
      .executeOrFail()
    try await sql.from("products").insert([TestProduct(id: id2, name: "Typed List")])
      .executeOrFail()
    try await sql.from("products")
      .upsert(TestProduct(id: id1, name: "Typed Upsert"), onConflict: "id")
      .executeOrFail()
    try await sql.from("products")
      .update(TestProduct(id: id2, name: "Typed Update"))
      .eq("id", value: id2)
      .executeOrFail()

    let read = try await sql.from("products")
      .select("id, name")
      .in("id", values: [id1, id2])
      .order("id")
      .executeOrFail(as: [TestProduct].self)
    XCTAssertEqual(read.value, [
      TestProduct(id: id1, name: "Typed Upsert"),
      TestProduct(id: id2, name: "Typed Update"),
    ])
  }

  /// An embedded resource is read through the foreign key.
  func testSelectEmbedsTheReferencedRow() async throws {
    let categoryID = try await insertCategory("Electronics")
    let ids = try await insertProducts(product("Smartphone", ["category_id": categoryID]))

    let result = try await sql.from("products")
      .select("name, categories(name)")
      .eq("id", value: ids[0])
      .single()
      .executeOrFail()

    XCTAssertEqual(try rows(of: result), [
      ["name": "Smartphone", "categories": ["name": "Electronics"]],
    ])
  }

  /// A multi-line select string works. PostgREST only skips spaces and tabs in `select`: it
  /// ignores a select that starts with a line break (every column comes back and the embedded
  /// resource is missing), and rejects a line break after a comma with PGRST100.
  func testSelectWithMultilineColumns() async throws {
    let categoryID = try await insertCategory("Multiline Category")
    let ids = try await insertProducts(product("Multiline Product", ["category_id": categoryID]))

    let result = try await sql.from("products")
      .select("""

        name,
        categories(name)

      """)
      .eq("id", value: ids[0])
      .executeOrFail()

    XCTAssertEqual(try rows(of: result), [
      ["name": "Multiline Product", "categories": ["name": "Multiline Category"]],
    ])
  }
}

extension [JSONValue] {
  /// The values, sorted by their JSON text, to compare values that come back in any order.
  func sortedByDescription() -> [JSONValue] {
    sorted { $0.description < $1.description }
  }
}
