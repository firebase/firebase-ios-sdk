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

@preconcurrency import FirebaseCore
import FirebaseSQL
import Foundation
import XCTest

/// Several instances, the errors of the server, and concurrent requests against the live service.
final class InstanceTests: LiveServiceTestCase {
  /// The number of concurrent inserts, and then of concurrent reads. `URLSession` sends them
  /// all at once over HTTP/2, and at 50 the database of the test service runs out of
  /// connections and fails some inserts with `PGRST000` (503). 8 is enough to test concurrent
  /// requests, below the 10 connections of the default pool of PostgREST, so that the test
  /// doesn't depend on the size of the pool, or on the other test runs that share the database.
  private static let concurrentRequests = 8

  /// Two apps get two instances, which read the rows that the other wrote.
  func testTwoAppsReadTheRowsThatTheOtherWrote() async throws {
    let name = "\(LiveService.appName)-\(UUID().uuidString)"
    let other = SQL.sql(app: service.app(named: name), config: service.config())
    addTeardownBlock {
      _ = await FirebaseApp.app(name: name)?.delete()
    }
    XCTAssertFalse(other === sql)
    let id1 = generateID()
    let id2 = generateID()

    try await sql.from("products")
      .insert(["id": id1, "name": "Instance 1", "is_active": true])
      .executeOrFail()
    try await other.from("products")
      .insert(["id": id2, "name": "Instance 2", "is_active": false])
      .executeOrFail()

    // Each instance reads the row of the other.
    let readByOther = try await other.from("products").select("name").eq("id", value: id1)
      .single().executeOrFail()
    let readByFirst = try await sql.from("products").select("name").eq("id", value: id2)
      .single().executeOrFail()
    XCTAssertEqual(try names(of: readByOther), ["Instance 1"])
    XCTAssertEqual(try names(of: readByFirst), ["Instance 2"])
  }

  /// Each instance uses its own host: an instance for a host where nothing listens fails with the
  /// `URLError` of the network, while the instance of the service works.
  func testEachInstanceUsesItsOwnHost() async throws {
    // Nothing listens on port 1, so the connection is refused right away.
    let unreachable = SQL.sql(app: service.app(), config: ServiceConfig(
      serviceID: service.serviceID,
      location: service.location,
      host: "127.0.0.1",
      port: 1,
      isSSLEnabled: false
    ))

    let ids = try await insertProducts(product("DB 1 Product", ["is_active": true]))
    let row = try await readProduct(ids[0])
    XCTAssertEqual(row?["name"], "DB 1 Product")

    do {
      try await unreachable.from("products").select().eq("id", value: ids[0])
        .retry(enabled: false)
        .execute()
      XCTFail("The request to a host where nothing listens succeeded.")
    } catch is URLError {
      // Expected.
    } catch {
      XCTFail("Expected a URLError: \(LiveService.masking(error))")
    }
  }

  /// PostgREST reads the schema from the `Accept-Profile` header of reads and from the
  /// `Content-Profile` header of writes, and rejects a schema that is not in its `db-schemas`
  /// with PGRST106.
  func testSchemaThatTheServerDoesNotExposeFails() async throws {
    let hidden = service.sql(schemaName: "not_exposed")
    let id = generateID()

    let read = try await hidden.from("products").select().eq("id", value: id).executeAndGetError()
    let write = try await hidden.from("products").insert(["id": id, "name": "Hidden"])
      .executeAndGetError()

    for (label, error) in [("read", read), ("write", write)] {
      XCTAssertEqual(error.status, 406, label)
      XCTAssertEqual(error.code, "PGRST106", label)
    }
    let row = try await readProduct(id)
    XCTAssertNil(row)
  }

  /// A filter on an unknown column fails with 400 and the PostgreSQL code 42703.
  func testFilterOnAnUnknownColumnFails() async throws {
    let error = try await sql.from("products").select().eq("invalid_col", value: "val")
      .executeAndGetError()

    XCTAssertEqual(error.status, 400)
    XCTAssertEqual(error.code, "42703")
  }

  /// Concurrent requests all succeed: the instance doesn't deadlock or run out of connections.
  func testConcurrentInsertsAndReadsAllSucceed() async throws {
    let ids = (0 ..< Self.concurrentRequests).map { _ in generateID() }
    let sql = sql

    try await withThrowingTaskGroup(of: Void.self) { group in
      for id in ids {
        group.addTask {
          try await sql.from("products")
            .insert(["id": id, "name": "Concurrent \(id)", "is_active": true])
            .executeOrFail()
        }
      }
      try await group.waitForAll()
    }

    let namesByID = try await withThrowingTaskGroup(of: (Int64, [JSONValue]).self) { group in
      for id in ids {
        group.addTask {
          let result = try await sql.from("products").select("name").eq("id", value: id)
            .single().executeOrFail()
          return try (id, names(of: result))
        }
      }
      var collected: [Int64: [JSONValue]] = [:]
      for try await (id, rowNames) in group {
        collected[id] = rowNames
      }
      return collected
    }
    for id in ids {
      XCTAssertEqual(namesByID[id], [.string("Concurrent \(id)")], "The row \(id)")
    }
  }
}
