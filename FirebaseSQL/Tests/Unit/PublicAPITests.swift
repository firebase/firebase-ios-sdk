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

// Not `@testable`: this file uses only the public API, as an app does, so that a declaration that
// stops being public no longer compiles.
import FirebaseSQL
import Foundation
import XCTest

/// Tests the public API that apps use outside of requests: the errors and the coders.
final class PublicAPITests: XCTestCase {
  private struct Row: Codable, Equatable {
    let at: Date
    let bytes: Data
  }

  private struct Measure: Decodable {
    let value: Double
  }

  func testAnAppCanCreateAnErrorAndCompareItsCodeWithTheConstants() {
    let error = FirebaseSQLError(message: "The table name must not be empty.", category: .client,
                                 code: FirebaseSQLError.Code.invalidArgument)
    let duplicate = FirebaseSQLError(message: "duplicate key", category: .postgrest, code: "23505",
                                     status: 409, details: "Key (id)=(1) already exists.",
                                     hint: "Use upsert.")

    XCTAssertEqual(error.code, FirebaseSQLError.Code.invalidArgument)
    XCTAssertEqual(error.category, .client)
    XCTAssertNil(error.status)
    XCTAssertNil(error.details)
    XCTAssertNil(error.hint)
    XCTAssertEqual(error.localizedDescription, "The table name must not be empty.")
    XCTAssertEqual(duplicate.status, 409)
    XCTAssertEqual(duplicate.details, "Key (id)=(1) already exists.")
    XCTAssertEqual(duplicate.hint, "Use upsert.")
    XCTAssertEqual(
      [FirebaseSQLError.Code.invalidArgument, FirebaseSQLError.Code.reservedHeader,
       FirebaseSQLError.Code.alreadyInitialized, FirebaseSQLError.Code.terminated],
      ["INVALID_ARGUMENT", "RESERVED_HEADER", "ALREADY_INITIALIZED", "TERMINATED"]
    )
  }

  func testTheCodersOfFirebaseSQLWriteAndReadDatesAndBytes() throws {
    let row = Row(at: Date(timeIntervalSince1970: 1.5), bytes: Data([1, 2, 255]))
    // JSONEncoder doesn't keep the order of the properties.
    let encoder = JSONEncoder.firebaseSQL()
    encoder.outputFormatting = .sortedKeys

    let json = try encoder.encode(row)

    XCTAssertEqual(String(data: json, encoding: .utf8),
                   #"{"at":"1970-01-01T00:00:01.500000Z","bytes":"\\x0102ff"}"#)
    XCTAssertEqual(try JSONDecoder.firebaseSQL().decode(Row.self, from: json), row)
  }

  func testDecoderRejectsInvalidDatesTimesAndOffsets() throws {
    let decoder = JSONDecoder.firebaseSQL()
    for text in ["2026-02-30", "2025-02-29", "2026-13-01", "2026-01-01T25:00:00Z",
                 "2026-01-01T00:00:00+24:00", "2026-01-01T00:00:00-00:60",
                 "2026-01-01T00:00:00+99", "2026-01-01T00:00:00+0060"] {
      let json = try JSONEncoder().encode(text)
      XCTAssertThrowsError(try decoder.decode(Date.self, from: json), text) { error in
        guard case DecodingError.dataCorrupted = error else {
          return XCTFail("Unexpected error: \(error)")
        }
      }
    }
  }

  func testDecoderPreservesLeapDayAndMicroseconds() throws {
    let input = Data(#""2024-02-29T23:59:59.123456-01:00""#.utf8)
    let date = try JSONDecoder.firebaseSQL().decode(Date.self, from: input)
    let encoded = try JSONEncoder.firebaseSQL().encode(date)
    XCTAssertEqual(String(decoding: encoded, as: UTF8.self), #""2024-03-01T00:59:59.123456Z""#)
  }

  func testEachCallReturnsANewCoderThatAnAppCanChange() throws {
    let encoder = JSONEncoder.firebaseSQL()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    struct Item: Encodable {
      let createdAt: Date
    }

    let changed = try encoder.encode(Item(createdAt: Date(timeIntervalSince1970: 0)))
    let unchanged = try JSONEncoder.firebaseSQL()
      .encode(Item(createdAt: Date(timeIntervalSince1970: 0)))

    XCTAssertFalse(JSONEncoder.firebaseSQL() === JSONEncoder.firebaseSQL())
    XCTAssertFalse(JSONDecoder.firebaseSQL() === JSONDecoder.firebaseSQL())
    XCTAssertEqual(String(data: changed, encoding: .utf8),
                   #"{"created_at":"1970-01-01T00:00:00.000000Z"}"#)
    XCTAssertEqual(String(data: unchanged, encoding: .utf8),
                   #"{"createdAt":"1970-01-01T00:00:00.000000Z"}"#)
  }

  func testTheSpecialFloatsOfPostgreSQLNeedAStrategy() throws {
    let json = Data(#"{"value":"NaN"}"#.utf8)
    let decoder = JSONDecoder.firebaseSQL()
    decoder.nonConformingFloatDecodingStrategy = .convertFromString(
      positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN"
    )

    XCTAssertThrowsError(try JSONDecoder.firebaseSQL().decode(Measure.self, from: json))
    XCTAssertTrue(try decoder.decode(Measure.self, from: json).value.isNaN)
  }
}
