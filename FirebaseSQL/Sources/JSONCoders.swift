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

public extension JSONEncoder {
  /// Returns a new encoder that writes values the way Firebase SQL does when you don't pass an
  /// encoder.
  ///
  /// It writes a `Date` as an ISO 8601 timestamp in UTC with microseconds, for example
  /// `2026-10-19T15:30:00.123456Z`, which PostgreSQL reads into `timestamptz`, `timestamp`, and
  /// `date` columns, and throws for a date that isn't finite. It writes `Data` in the hex format of
  /// a PostgreSQL `bytea`, such as `\x0102ff`: PostgreSQL would store the characters of base64
  /// text instead of the bytes. Other settings keep their Foundation defaults.
  ///
  /// To change a setting, start from this encoder, so that dates and bytes are still written the
  /// same way:
  ///
  /// ```swift
  /// let encoder = JSONEncoder.firebaseSQL()
  /// encoder.keyEncodingStrategy = .convertToSnakeCase
  /// try await sql.from("todos").insert(todo, encoder: encoder).execute()
  /// ```
  ///
  /// Each call returns a new encoder, so a change to one encoder doesn't reach another.
  static func firebaseSQL() -> JSONEncoder {
    SQLJSONCoding.makeEncoder()
  }
}

public extension JSONDecoder {
  /// Returns a new decoder that reads values the way Firebase SQL does when you don't pass a
  /// decoder.
  ///
  /// It reads a `Date` from the formats that PostgreSQL returns for `timestamptz`, `timestamp`,
  /// and `date` columns, and `Data` from the hex format of a `bytea`, such as `\x0102ff`, or from
  /// base64. Other settings keep their Foundation defaults, so it can't read the special values of
  /// PostgreSQL: the `"NaN"`, `"Infinity"`, and `"-Infinity"` of a floating-point column, which
  /// PostgREST returns as strings, and the `"infinity"` and `"-infinity"` of a timestamp. Decode
  /// such a column as a `String`, or set `nonConformingFloatDecodingStrategy` on this decoder.
  ///
  /// To change a setting, start from this decoder, so that dates and bytes are still read the same
  /// way:
  ///
  /// ```swift
  /// let decoder = JSONDecoder.firebaseSQL()
  /// decoder.keyDecodingStrategy = .convertFromSnakeCase
  /// let todos: [Todo] = try await sql.from("todos").select().execute(decoder: decoder).value
  /// ```
  ///
  /// Each call returns a new decoder, so a change to one decoder doesn't reach another.
  static func firebaseSQL() -> JSONDecoder {
    SQLJSONCoding.makeDecoder()
  }
}
