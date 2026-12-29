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

/// The JSON encoder and decoder that Firebase SQL uses when the app doesn't pass its own: the
/// coders of `JSONEncoder.firebaseSQL()` and `JSONDecoder.firebaseSQL()`.
///
/// Both keep the property names as they are, so a property maps to the column with the same name;
/// use `CodingKeys` to map other names, for example `isDone` to `is_done`. Dates are written as ISO
/// 8601 timestamps in UTC with microseconds, and read from the formats that PostgreSQL returns for
/// `timestamptz`, `timestamp`, and `date`. Like `JSONEncoder` with a number that isn't finite, the
/// encoder throws for a date that isn't finite. `Data` is written in the hex format of a PostgreSQL
/// `bytea`, such as `\x0102ff`, and read from that format or from base64.
enum SQLJSONCoding {
  /// Returns a new encoder with the defaults of Firebase SQL.
  static func makeEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .custom { date, encoder in
      guard date.timeIntervalSince1970.isFinite else {
        throw EncodingError.invalidValue(date, EncodingError.Context(
          codingPath: encoder.codingPath,
          debugDescription: "A date must be finite, but its time interval since 1970 is " +
            "\(date.timeIntervalSince1970)."
        ))
      }
      var container = encoder.singleValueContainer()
      try container.encode(SQLDateFormatting.string(from: date))
    }
    // PostgreSQL reads base64 text as the escape format of `bytea`, and would store its characters
    // instead of the bytes, so the bytes are sent in the hex format.
    encoder.dataEncodingStrategy = .custom { data, encoder in
      var container = encoder.singleValueContainer()
      try container.encode(SQLByteaFormatting.string(from: data))
    }
    return encoder
  }

  /// Returns a new decoder with the defaults of Firebase SQL.
  static func makeDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { decoder in
      let container = try decoder.singleValueContainer()
      let text = try container.decode(String.self)
      guard let date = SQLDateFormatting.date(from: text) else {
        throw DecodingError.dataCorruptedError(
          in: container,
          debugDescription: "The date \"\(text)\" is not in a format of PostgreSQL, such as " +
            "2026-10-19T15:30:00.123456+00:00, 2026-10-19T15:30:00, or 2026-10-19."
        )
      }
      return date
    }
    // PostgREST returns a `bytea` in the hex format. Base64 text, such as a `text` column that
    // holds it, is read too.
    decoder.dataDecodingStrategy = .custom { decoder in
      let container = try decoder.singleValueContainer()
      let text = try container.decode(String.self)
      guard let data = SQLByteaFormatting.data(from: text) else {
        throw DecodingError.dataCorruptedError(
          in: container,
          debugDescription: "The bytes \"\(text)\" are neither in the hex format of a PostgreSQL " +
            "bytea, such as \\x0102ff, nor in base64."
        )
      }
      return data
    }
    return decoder
  }

  /// Encodes `value` to JSON with `encoder`, or with the default encoder.
  static func encode(_ value: some Encodable, encoder: JSONEncoder?) throws -> Data {
    try (encoder ?? makeEncoder()).encode(value)
  }
}

/// Encodes the values of a dictionary whose values have different types, such as
/// `["title": "Buy milk", "done": false]`.
struct AnyEncodableValue: Encodable {
  let value: any Encodable

  func encode(to encoder: any Encoder) throws {
    // Through a container, so that the encoder applies its strategies, such as its
    // `dateEncodingStrategy`, which it skips for `value.encode(to: encoder)`.
    var container = encoder.singleValueContainer()
    try container.encode(value)
  }
}

/// Formats and parses the dates of Firebase SQL.
enum SQLDateFormatting {
  private static let utc = TimeZone(secondsFromGMT: 0)!

  private static let gregorian: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = utc
    return calendar
  }()

  /// Formats `date` as an ISO 8601 timestamp in UTC with microseconds, for example
  /// `2026-10-19T15:30:00.000000Z`.
  ///
  /// A date that isn't finite gives the text of PostgreSQL for it: `infinity` or `-infinity`, or
  /// `NaN`, which PostgreSQL rejects, so that a request fails instead of the app.
  static func string(from date: Date) -> String {
    let interval = date.timeIntervalSince1970
    guard interval.isFinite else {
      return interval.isNaN ? "NaN" : (interval > 0 ? "infinity" : "-infinity")
    }
    let totalMicroseconds = (interval * 1_000_000).rounded()
    let seconds = (totalMicroseconds / 1_000_000).rounded(.down)
    // From 0 to 999_999, except for dates so far from 1970 that a `Double` no longer holds their
    // microseconds, or overflows when it counts them.
    let fraction = totalMicroseconds - seconds * 1_000_000
    let microseconds = fraction.isFinite ? Int(min(max(fraction, 0), 999_999)) : 0
    let components = gregorian.dateComponents(
      [.year, .month, .day, .hour, .minute, .second],
      from: Date(timeIntervalSince1970: seconds.isFinite ? seconds : interval)
    )
    return String(
      format: "%04d-%02d-%02dT%02d:%02d:%02d.%06dZ",
      components.year ?? 0, components.month ?? 0, components.day ?? 0,
      components.hour ?? 0, components.minute ?? 0, components.second ?? 0, microseconds
    )
  }

  /// Parses a date in a format that PostgreSQL returns: a `timestamptz` such as
  /// `2026-10-19T15:30:00.123456+00:00` or `2026-10-19T15:30:00Z`, a `timestamp` such as
  /// `2026-10-19T15:30:00`, which is read as UTC, or a `date` such as `2026-10-19`, which is read
  /// as midnight UTC. A space can replace the `T`.
  static func date(from text: String) -> Date? {
    var scanner = DateTextScanner(text)
    guard let year = scanner.integer(digits: 4), scanner.skip("-"),
          let month = scanner.integer(digits: 2), scanner.skip("-"),
          let day = scanner.integer(digits: 2) else {
      return nil
    }
    var components = DateComponents(year: year, month: month, day: day, hour: 0, minute: 0,
                                    second: 0)
    var fraction = 0.0
    var offsetSeconds = 0
    if !scanner.isAtEnd {
      guard scanner.skip("T") || scanner.skip("t") || scanner.skip(" "),
            let hour = scanner.integer(digits: 2), scanner.skip(":"),
            let minute = scanner.integer(digits: 2) else {
        return nil
      }
      components.hour = hour
      components.minute = minute
      if scanner.skip(":") {
        guard let second = scanner.integer(digits: 2) else { return nil }
        components.second = second
        if scanner.skip(".") || scanner.skip(",") {
          guard let digits = scanner.digits(), !digits.isEmpty else { return nil }
          fraction = Double("0." + digits) ?? 0
        }
      }
      if scanner.skip("Z") || scanner.skip("z") {
        offsetSeconds = 0
      } else if let sign = scanner.sign() {
        guard let offsetHours = scanner.integer(digits: 2), offsetHours < 24 else { return nil }
        var offsetMinutes = 0
        if scanner.skip(":") {
          guard let minutes = scanner.integer(digits: 2) else { return nil }
          offsetMinutes = minutes
        } else if let minutes = scanner.integer(digits: 2) {
          offsetMinutes = minutes
        }
        guard offsetMinutes < 60 else { return nil }
        offsetSeconds = sign * (offsetHours * 3600 + offsetMinutes * 60)
      }
    }
    // Calendar.date(from:) normalizes invalid dates such as February 30 into a different month.
    guard scanner.isAtEnd, components.isValidDate(in: gregorian),
          let date = gregorian.date(from: components) else {
      return nil
    }
    return date.addingTimeInterval(fraction - TimeInterval(offsetSeconds))
  }
}

/// Formats and parses the bytes of a PostgreSQL `bytea`.
enum SQLByteaFormatting {
  private static let hexDigits = Array("0123456789abcdef".utf8)

  /// Formats `data` in the hex format of PostgreSQL: `\x` followed by two lowercase hex digits for
  /// each byte, for example `\x0102ff`.
  static func string(from data: Data) -> String {
    var text: [UInt8] = [UInt8(ascii: "\\"), UInt8(ascii: "x")]
    text.reserveCapacity(2 + 2 * data.count)
    for byte in data {
      text.append(hexDigits[Int(byte >> 4)])
      text.append(hexDigits[Int(byte & 0x0F)])
    }
    return String(decoding: text, as: UTF8.self)
  }

  /// Parses bytes in the hex format of PostgreSQL, such as `\x0102ff`, or in base64, or returns
  /// `nil` for other text.
  static func data(from text: String) -> Data? {
    guard text.hasPrefix("\\x") else {
      return Data(base64Encoded: text)
    }
    let digits = Array(text.utf8.dropFirst(2))
    guard digits.count.isMultiple(of: 2) else { return nil }
    var data = Data(capacity: digits.count / 2)
    var index = 0
    while index < digits.count {
      guard let high = hexValue(digits[index]), let low = hexValue(digits[index + 1]) else {
        return nil
      }
      data.append(high << 4 | low)
      index += 2
    }
    return data
  }

  private static func hexValue(_ digit: UInt8) -> UInt8? {
    switch digit {
    case UInt8(ascii: "0") ... UInt8(ascii: "9"):
      return digit - UInt8(ascii: "0")
    case UInt8(ascii: "a") ... UInt8(ascii: "f"):
      return digit - UInt8(ascii: "a") + 10
    case UInt8(ascii: "A") ... UInt8(ascii: "F"):
      return digit - UInt8(ascii: "A") + 10
    default:
      return nil
    }
  }
}

/// Reads the parts of a date in text, one character at a time.
private struct DateTextScanner {
  private let characters: [Character]
  private var index = 0

  init(_ text: String) {
    characters = Array(text.trimmingCharacters(in: .whitespaces))
  }

  var isAtEnd: Bool {
    index >= characters.count
  }

  mutating func skip(_ character: Character) -> Bool {
    guard !isAtEnd, characters[index] == character else { return false }
    index += 1
    return true
  }

  mutating func integer(digits count: Int) -> Int? {
    guard index + count <= characters.count else { return nil }
    let slice = characters[index ..< index + count]
    guard slice.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(String(slice)) else {
      return nil
    }
    index += count
    return value
  }

  mutating func digits() -> String? {
    let start = index
    while !isAtEnd, characters[index].isASCII, characters[index].isNumber {
      index += 1
    }
    return String(characters[start ..< index])
  }

  mutating func sign() -> Int? {
    if skip("+") { return 1 }
    if skip("-") { return -1 }
    return nil
  }
}
