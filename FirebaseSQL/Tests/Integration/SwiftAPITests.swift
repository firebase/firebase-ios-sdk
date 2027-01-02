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

/// The parts of the Swift API that the Android tests don't cover, against the live service.
final class SwiftAPITests: LiveServiceTestCase {
  /// A product whose properties are in camel case, for the snake-case columns.
  private struct CamelCaseProduct: Codable, Equatable {
    let id: Int64
    let name: String
    let isActive: Bool?
  }

  /// `execute(options:decoder:)` decodes the rows with the decoder of the call.
  func testValueIsDecodedWithTheDecoderOfTheCall() async throws {
    let ids = try await insertProducts(
      product("Decoded A", ["is_active": true]),
      product("Decoded B", ["is_active": Bool?.none])
    )
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase

    let result = try await sql.from("products")
      .select("id, name, is_active")
      .in("id", values: ids)
      .order("id")
      .executeOrFail(as: [CamelCaseProduct].self, decoder: decoder)

    XCTAssertEqual(result.value, [
      CamelCaseProduct(id: ids[0], name: "Decoded A", isActive: true),
      CamelCaseProduct(id: ids[1], name: "Decoded B", isActive: nil),
    ])
  }

  /// `insert(_:encoder:)` encodes the row with the encoder of the call.
  func testValueIsEncodedWithTheEncoderOfTheCall() async throws {
    let id = generateID()
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase

    try await sql.from("products")
      .insert(CamelCaseProduct(id: id, name: "Encoded", isActive: true), encoder: encoder)
      .executeOrFail()

    let row = try await readProduct(id, columns: "name, is_active")
    XCTAssertEqual(row, ["name": "Encoded", "is_active": true])
  }

  /// `FetchOptions(head:count:)` sends a HEAD request with a count, like
  /// `select(head:count:)`.
  func testFetchOptionsSendAHeadRequestWithACount() async throws {
    let ids = try await insertProducts(product("Options A"), product("Options B"))

    let result = try await sql.from("products")
      .select()
      .in("id", values: ids)
      .executeOrFail(options: FetchOptions(head: true, count: .exact))

    XCTAssertTrue(result.data.isEmpty)
    XCTAssertEqual(result.count, 2)
  }

  /// A service that doesn't exist fails with an error of the Firebase SQL service, in the
  /// ``FirebaseSQLErrorCategory/platform`` category, which the SDK parses from the error body of
  /// the Google API layer, not from PostgREST.
  func testAServiceThatDoesNotExistFailsWithAPlatformError() async throws {
    let missing = SQL.sql(app: service.app(), config: ServiceConfig(
      serviceID: "missing-\(UUID().uuidString.lowercased())",
      location: service.location
    ))

    let error = try await missing.from("products").select().limit(1).executeAndGetError()

    XCTAssertEqual(error.category, .platform)
    XCTAssertTrue((400 ..< 500).contains(error.status ?? 0), "The status \(error.status ?? 0)")
    XCTAssertNotNil(error.code)
  }
}
