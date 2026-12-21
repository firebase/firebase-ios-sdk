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

/// A value that a filter can compare a column with, such as the `1` in `eq("id", value: 1)`.
///
/// Firebase SQL sends the ``filterValue`` of the value after the operator in the query string, for
/// example `id=eq.1`. PostgREST reads everything after the operator as the value, so a string is
/// sent as it is, without quotes.
///
/// `String`, `Substring`, `Bool`, the integer types, `Double`, `Float`, `Decimal`, `UUID`, and
/// `Date` conform, and so do arrays of conforming values: an array is sent as a PostgreSQL array
/// literal, such as `{1,2}`. `Optional` intentionally does not conform, so passing an optional to
/// `eq(_:value:)` fails at compile time instead of sending `eq.null`; use
/// ``FilterBuilder/is(_:value:)``
/// to match `NULL`.
///
/// To filter on a type of your own, conform it to this protocol. An enumeration whose `RawValue`
/// conforms to `FilterValue` (such as `String` or `Int`) conforms without code, and sends its raw
/// value:
///
/// ```swift
/// enum Status: String, FilterValue {
///   case active, archived
/// }
///
/// let active: [Todo] = try await sql.from("todos")
///   .select()
///   .eq("status", value: Status.active) // status=eq.active
///   .execute()
///   .value
/// ```
public protocol FilterValue: Sendable {
  /// The text that represents the value in the query string of a request.
  var filterValue: String { get }
}

public extension FilterValue where Self: RawRepresentable, RawValue: FilterValue {
  /// The filter text of the raw value.
  var filterValue: String { rawValue.filterValue }
}

extension String: FilterValue {
  /// The string, as it is.
  public var filterValue: String { self }
}

extension Substring: FilterValue {
  /// The substring, as it is.
  public var filterValue: String { String(self) }
}

extension Bool: FilterValue {
  /// `true` or `false`.
  public var filterValue: String { self ? "true" : "false" }
}

extension Int: FilterValue {
  /// The decimal digits of the number, for example `42`.
  public var filterValue: String { String(self) }
}

extension Int8: FilterValue {
  /// The decimal digits of the number, for example `42`.
  public var filterValue: String { String(self) }
}

extension Int16: FilterValue {
  /// The decimal digits of the number, for example `42`.
  public var filterValue: String { String(self) }
}

extension Int32: FilterValue {
  /// The decimal digits of the number, for example `42`.
  public var filterValue: String { String(self) }
}

extension Int64: FilterValue {
  /// The decimal digits of the number, for example `42`.
  public var filterValue: String { String(self) }
}

extension UInt: FilterValue {
  /// The decimal digits of the number, for example `42`.
  public var filterValue: String { String(self) }
}

extension UInt8: FilterValue {
  /// The decimal digits of the number, for example `42`.
  public var filterValue: String { String(self) }
}

extension UInt16: FilterValue {
  /// The decimal digits of the number, for example `42`.
  public var filterValue: String { String(self) }
}

extension UInt32: FilterValue {
  /// The decimal digits of the number, for example `42`.
  public var filterValue: String { String(self) }
}

extension UInt64: FilterValue {
  /// The decimal digits of the number, for example `42`.
  public var filterValue: String { String(self) }
}

extension Double: FilterValue {
  /// The shortest text that reads back as the same number, for example `9.99`. PostgreSQL reads
  /// `nan`, `inf`, and `-inf` as the special values of `double precision`.
  public var filterValue: String { String(self) }
}

extension Float: FilterValue {
  /// The shortest text that reads back as the same number, for example `9.99`.
  public var filterValue: String { String(self) }
}

extension Decimal: FilterValue {
  /// The decimal digits of the number, for example `9.99`, with a period as the separator.
  public var filterValue: String {
    var value = self
    return NSDecimalString(&value, Locale(identifier: "en_US_POSIX"))
  }
}

extension UUID: FilterValue {
  /// The `uuidString` of the UUID, in uppercase, for example
  /// `E621E1F8-C36C-495A-93FC-0C247A3E6E5F`: the text that `Codable` writes in the body of a
  /// request, and that supabase-swift sends. A `uuid` column compares UUIDs in any case; a `text`
  /// column compares the text exactly.
  public var filterValue: String { uuidString }
}

extension Date: FilterValue {
  /// The date as an ISO 8601 timestamp in UTC, with microseconds, for example
  /// `2026-10-19T15:30:00.000000Z`, which PostgreSQL reads as a `timestamptz`. An infinite date is
  /// `infinity` or `-infinity`, like in PostgreSQL. A NaN date is `NaN`, which PostgreSQL rejects.
  public var filterValue: String { SQLDateFormatting.string(from: self) }
}

extension Array: FilterValue where Element: FilterValue {
  /// The elements as a PostgreSQL array literal, for example `{1,2}` or `{"a b",c}`.
  public var filterValue: String {
    PostgrestSyntax.arrayLiteral(map { $0 as any FilterValue })
  }
}
