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

/// The base of the integration tests, which run the SDK against a real Firebase SQL service: the
/// PostgREST server and the PostgreSQL database of the service of ``LiveService``.
///
/// The tests are a port of `CloudSqlEndToEndTest` of the Android SDK, and use the same service and
/// tables: the tables and functions of `e2e_schema.sql` in the Android repository. Every test uses
/// IDs from ``generateID()``, which are unique to the run, and `tearDown()` deletes the rows with
/// these IDs, so the tests don't depend on each other, on rows left by earlier runs, or on runs of
/// the Android tests against the same database.
///
/// `setUp()` skips the test when `Resources/GoogleService-Info.plist` is the placeholder.
class LiveServiceTestCase: XCTestCase {
  /// The most IDs in the `id=in.(...)` filter of a cleanup delete.
  private static let maxIDsPerDelete = 100

  /// The IDs that this test generated.
  private let createdIDs = CreatedIDs()

  /// The service of the plist. `setUp()` skips the test when the plist describes none.
  var service: LiveService {
    // `setUp()` checked that the plist describes a service.
    try! LiveService.current.get()
  }

  /// The instance of the service, for its default schema.
  var sql: SQL {
    service.sql()
  }

  override func setUp() async throws {
    try await super.setUp()
    _ = try LiveService.require()
    await Self.leftoverRowsDeletion.value
  }

  override func tearDown() async throws {
    if case let .success(service) = LiveService.current {
      await Self.deleteRows(withIDs: createdIDs.all, of: service.sql())
    }
    try await super.tearDown()
  }

  // MARK: - Rows

  /// Returns a new ID, and remembers it so that `tearDown()` deletes the rows with this ID.
  func generateID() -> Int64 {
    let id = RowIDs.shared.next()
    createdIDs.record(id)
    return id
  }

  /// Returns a product row with a new ID from ``generateID()``, `name`, and the other `columns`.
  func product(_ name: String,
               _ columns: [String: any Encodable] = [:]) -> [String: any Encodable] {
    var row: [String: any Encodable] = ["id": generateID(), "name": name]
    row.merge(columns) { _, column in column }
    return row
  }

  /// Inserts `rows` into `products`, and returns their IDs, in order. The IDs must come from
  /// ``generateID()`` so that `tearDown()` deletes the rows.
  @discardableResult
  func insertProducts(_ rows: [String: any Encodable]...) async throws -> [Int64] {
    try await sql.from("products").insert(rows).executeOrFail()
    return rows.map { $0["id"] as! Int64 }
  }

  /// Inserts a category named `name` with a new ID, and returns the ID.
  func insertCategory(_ name: String) async throws -> Int64 {
    let id = generateID()
    try await sql.from("categories").insert(["id": id, "name": name]).executeOrFail()
    return id
  }

  /// Reads back one product as a dictionary of `columns`, or `nil` when there is no such product.
  func readProduct(_ id: Int64, columns: String = "id, name") async throws -> [String: JSONValue]? {
    let found = try await rows(of: sql.from("products").select(columns).eq("id", value: id)
      .executeOrFail())
    return found.count == 1 ? found[0] : nil
  }

  // MARK: - Filters

  /// Returns the IDs of the products among `candidates` that `filter` matches.
  func idsMatching(_ candidates: [Int64],
                   _ filter: (FilterBuilder) -> FilterBuilder) async throws -> [Int64] {
    try await ids(of: filter(
      sql.from("products").select("id").in("id", values: candidates)
    ).executeOrFail())
  }

  /// Returns the names of the products among `candidates` that `filter` matches, ordered by name.
  func namesMatching(_ candidates: [Int64],
                     _ filter: (FilterBuilder) -> FilterBuilder) async throws -> [JSONValue] {
    try await names(of: filter(sql.from("products").select("name").in("id", values: candidates))
      .order("name")
      .executeOrFail())
  }

  /// Asserts that `filter` matches exactly the products `expected` among `candidates`, in any
  /// order.
  func assertIDs(_ expected: [Int64], among candidates: [Int64], _ message: String = "",
                 file: StaticString = #filePath, line: UInt = #line,
                 _ filter: (FilterBuilder) -> FilterBuilder) async throws {
    let actual = try await idsMatching(candidates, filter)
    XCTAssertEqual(actual.sorted(), expected.sorted(), message, file: file, line: line)
  }

  /// Asserts that `filter` matches the products named `expected` among `candidates`, ordered by
  /// name.
  func assertNames(_ expected: [JSONValue], among candidates: [Int64], _ message: String = "",
                   file: StaticString = #filePath, line: UInt = #line,
                   _ filter: (FilterBuilder) -> FilterBuilder) async throws {
    let actual = try await namesMatching(candidates, filter)
    XCTAssertEqual(actual, expected, message, file: file, line: line)
  }

  // MARK: - Cleanup

  /// Deletes, once per run, before the first test, the rows that earlier runs left behind when
  /// they were cancelled before their `tearDown()`.
  private static let leftoverRowsDeletion = Task {
    if case let .success(service) = LiveService.current {
      await deleteLeftoverRows(of: service.sql())
    }
  }

  /// Deletes the rows of the runs of these tests that started more than an hour ago, which their
  /// IDs tell (see ``RowIDs``), and the rows of an earlier format of these IDs, which was random
  /// up to 2⁵², above the IDs of the next day. The rows of the runs in progress, including runs on
  /// other machines, are kept, and so are the rows of the Android tests, whose IDs are below 2³¹. A
  /// delete that fails is printed, masked, and doesn't change the result of the tests.
  private static func deleteLeftoverRows(of sql: SQL) async {
    let now = RowIDs.minute(of: Date())
    let hourAgo = RowIDs.base(minute: now - 60, slot: 0)
    let nextDay = RowIDs.base(minute: now + 24 * 60, slot: 0)
    let leftovers = "and(id.gte.\(RowIDs.lowestID),id.lt.\(hourAgo)),id.gte.\(nextDay)"
    // `products.category_id` references `categories`, so the products are deleted first.
    for table in ["products", "categories"] {
      do {
        try await sql.from(table).delete().or(leftovers).execute()
      } catch {
        print("Could not delete the leftover rows of \(table): \(LiveService.masking(error))")
      }
    }
  }

  /// Deletes the rows with `ids` from the tables of the tests, so that rows don't pile up in the
  /// shared database from one run to the next. Other rows are never deleted. A delete that fails is
  /// printed, masked, and doesn't change the result of the test.
  private static func deleteRows(withIDs ids: [Int64], of sql: SQL) async {
    // `products.category_id` references `categories`, so the products are deleted first.
    for table in ["products", "categories"] {
      for start in stride(from: 0, to: ids.count, by: maxIDsPerDelete) {
        let chunk = Array(ids[start ..< min(start + maxIDsPerDelete, ids.count)])
        do {
          try await sql.from(table).delete().in("id", values: chunk).execute()
        } catch {
          print("Could not delete the test rows of \(table): \(LiveService.masking(error))")
        }
      }
    }
  }
}

/// The IDs that one test generated, from any task.
private final class CreatedIDs: @unchecked Sendable {
  private let lock = NSLock()
  private var ids: [Int64] = []

  var all: [Int64] {
    lock.lock()
    defer { lock.unlock() }
    return ids
  }

  func record(_ id: Int64) {
    lock.lock()
    defer { lock.unlock() }
    ids.append(id)
  }
}

// MARK: - Sending requests

/// A request that the tests send: a `FilterBuilder` or a `TransformBuilder`.
protocol LiveRequest: Sendable {
  func execute(options: FetchOptions) async throws -> OperationResult<Void>

  func execute<T: Decodable>(options: FetchOptions,
                             decoder: JSONDecoder?) async throws -> OperationResult<T>
}

extension FilterBuilder: LiveRequest {}

extension TransformBuilder: LiveRequest {}

extension LiveRequest {
  /// Sends the request, and returns its response. When the request fails, throws its error with
  /// the private values of the service masked, so that the test fails with the cause, which the
  /// public logs of CI can show.
  @discardableResult
  func executeOrFail(options: FetchOptions = FetchOptions()) async throws
    -> OperationResult<Void> {
    do {
      return try await execute(options: options)
    } catch {
      throw LiveService.masking(error)
    }
  }

  /// Sends the request, decodes its body into `T`, and returns its response. Errors are masked as
  /// in ``executeOrFail(options:)``.
  func executeOrFail<T: Decodable>(as type: T.Type,
                                   decoder: JSONDecoder? = nil) async throws
    -> OperationResult<T> {
    do {
      return try await execute(options: FetchOptions(), decoder: decoder)
    } catch {
      throw LiveService.masking(error)
    }
  }

  /// Sends the request, which must fail with a `FirebaseSQLError`, and returns the error.
  func executeAndGetError() async throws -> FirebaseSQLError {
    let result: OperationResult<Void>
    do {
      result = try await execute(options: FetchOptions())
    } catch let error as FirebaseSQLError {
      return error
    } catch {
      throw LiveService.masking(error)
    }
    throw MaskedError(description: "The request succeeded with HTTP \(result.status).")
  }
}

// MARK: - Models

/// A product, written and read with `Codable`.
struct TestProduct: Codable, Equatable, Sendable {
  let id: Int64
  let name: String
}

/// The arguments of the `echo_text` function, with the snake-case name of its parameter.
struct EchoArgs: Encodable, Sendable {
  let inputText: String

  enum CodingKeys: String, CodingKey {
    case inputText = "input_text"
  }
}

/// An enum that encodes to its raw value.
enum Season: String, Encodable, Sendable {
  case winter = "WINTER"
}
