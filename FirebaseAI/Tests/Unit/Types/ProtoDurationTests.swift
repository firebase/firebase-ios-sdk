// Copyright 2025 Google LLC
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

import XCTest

@testable import FirebaseAILogic

final class ProtoDurationTests: XCTestCase {
  let decoder = JSONDecoder()

  private func decodeProtoDuration(_ jsonString: String) throws -> ProtoDuration {
    let escapedString = "\"\(jsonString)\""
    let jsonData = try XCTUnwrap(escapedString.data(using: .utf8))

    return try decoder.decode(ProtoDuration.self, from: jsonData)
  }

  private func expectDecodeFailure(_ jsonString: String) throws -> DecodingError.Context? {
    do {
      let _ = try decodeProtoDuration(jsonString)
      XCTFail("Expected decoding to fail")
      return nil
    } catch {
      let decodingError = try XCTUnwrap(error as? DecodingError)
      guard case let .dataCorrupted(dataCorrupted) = decodingError else {
        XCTFail("Error was not a data corrupted error")
        return nil
      }

      return dataCorrupted
    }
  }

  func testDecodeProtoDuration_standardDuration() throws {
    let duration = try decodeProtoDuration("120.000000123s")
    XCTAssertEqual(duration.seconds, 120)
    XCTAssertEqual(duration.nanos, 123)

    XCTAssertEqual(duration.timeInterval, 120.000000123, accuracy: 1e-9)
  }

  func testDecodeProtoDuration_withoutNanoseconds() throws {
    let duration = try decodeProtoDuration("120s")
    XCTAssertEqual(duration.seconds, 120)
    XCTAssertEqual(duration.nanos, 0)

    XCTAssertEqual(duration.timeInterval, 120, accuracy: 1e-9)
  }

  func testDecodeProtoDuration_maxNanosecondDigits() throws {
    let duration = try decodeProtoDuration("15.123456789s")
    XCTAssertEqual(duration.seconds, 15)
    XCTAssertEqual(duration.nanos, 123_456_789)

    XCTAssertEqual(duration.timeInterval, 15.123456789, accuracy: 1e-9)
  }

  func testDecodeProtoDuration_withMilliseconds() throws {
    let duration = try decodeProtoDuration("15.123s")
    XCTAssertEqual(duration.seconds, 15)
    XCTAssertEqual(duration.nanos, 123_000_000)

    XCTAssertEqual(duration.timeInterval, 15.123, accuracy: 1e-9)
  }

  func testDecodeProtoDuration_invalidSeconds() throws {
    guard let error = try expectDecodeFailure("invalid.123s") else { return }
    XCTAssertContains(error.debugDescription, "Invalid proto duration seconds")
  }

  func testDecodeProtoDuration_invalidNanoseconds() throws {
    guard let error = try expectDecodeFailure("123.invalid") else { return }
    XCTAssertContains(error.debugDescription, "Invalid proto duration nanoseconds")
  }

  func testDecodeProtoDuration_tooManyDecimals() throws {
    guard let error = try expectDecodeFailure("123.45.67") else { return }
    XCTAssertContains(error.debugDescription, "Invalid proto duration string")
  }

  func testDecodeProtoDuration_withoutSuffix() throws {
    let duration = try decodeProtoDuration("123.456")
    XCTAssertEqual(duration.seconds, 123)
    XCTAssertEqual(duration.nanos, 456_000_000)

    XCTAssertEqual(duration.timeInterval, 123.456, accuracy: 1e-9)
  }

  func testDecodeProtoDuration_nonDigitNanoseconds() throws {
    // These fractional parts are accepted by `Double(_:)`; multiplying the resulting values by 1e9
    // would overflow `Int32`.
    for durationString in ["1.5e10s", "1.1E300s", "0.9e+10s"] {
      guard let error = try expectDecodeFailure(durationString) else { return }
      XCTAssertContains(error.debugDescription, "Invalid proto duration nanoseconds")
    }
  }

  func testDecodeProtoDuration_nonASCIIDigitNanoseconds() throws {
    // Arabic-Indic digit three, vulgar fraction one half, superscript two, and an ASCII digit
    // followed by a combining acute accent (a single `Character` that sorts within "0"..."9").
    for durationString in ["1.\u{0663}s", "1.\u{00BD}s", "1.\u{00B2}s", "1.1\u{0301}s"] {
      guard let error = try expectDecodeFailure(durationString) else { return }
      XCTAssertContains(error.debugDescription, "Invalid proto duration nanoseconds")
    }
  }

  func testEncodedString_validDurations() {
    XCTAssertEqual(ProtoDuration.encodedString(from: 0.0), "0.000000000s")
    XCTAssertEqual(ProtoDuration.encodedString(from: -0.0), "0.000000000s")
    XCTAssertEqual(ProtoDuration.encodedString(from: 0.16), "0.160000000s")
    XCTAssertEqual(ProtoDuration.encodedString(from: 120.000000123), "120.000000123s")
    XCTAssertEqual(ProtoDuration.encodedString(from: 0.999_999_999_9), "1.000000000s")
    XCTAssertEqual(
      ProtoDuration.encodedString(from: Double(ProtoDuration.maxSeconds)),
      "315576000000.000000000s"
    )
  }

  func testEncodedString_outOfBoundsAndInvalidValues_returnNil() {
    XCTAssertNil(ProtoDuration.encodedString(from: -0.001))
    XCTAssertNil(ProtoDuration.encodedString(from: -1.0))
    XCTAssertNil(ProtoDuration.encodedString(from: .nan))
    XCTAssertNil(ProtoDuration.encodedString(from: .infinity))
    XCTAssertNil(ProtoDuration.encodedString(from: -.infinity))
    XCTAssertNil(ProtoDuration.encodedString(from: Double(ProtoDuration.maxSeconds) + 1.0))
    XCTAssertNil(ProtoDuration.encodedString(from: Double(Int64.max)))
    XCTAssertNil(ProtoDuration.encodedString(from: Double.greatestFiniteMagnitude))
  }

  func testEquatableAndHashable() {
    let first = ProtoDuration(seconds: 1, nanos: 160_000_000)
    let equal = ProtoDuration(seconds: 1, nanos: 160_000_000)
    let different = ProtoDuration(seconds: 1, nanos: 480_000_000)

    XCTAssertEqual(first, equal)
    XCTAssertNotEqual(first, different)
    XCTAssertEqual(Set([first, equal, different]).count, 2)
  }
}
