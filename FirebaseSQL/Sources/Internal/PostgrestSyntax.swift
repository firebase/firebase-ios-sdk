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

/// Formats the parts of the query string of a request, following how PostgREST parses each part.
enum PostgrestSyntax {
  /// The names that PostgREST reads as parameters, not as filters, as the last part of a name.
  private static let reservedParameters: Set<String> = [
    "select", "columns", "on_conflict", "order", "limit", "offset", "and", "or",
  ]

  /// The system parameters of Google APIs, which the front end of the service can read itself
  /// when one is the whole name of a parameter: a filter with such a name could be dropped, or,
  /// for `key`, read as an API key.
  private static let systemParameters: Set<String> = [
    "key", "fields", "alt", "callback", "prettyPrint", "quotaUser", "access_token", "uploadType",
    "upload_protocol",
  ]

  /// A name that the `columns` parameter can carry without quotes.
  private static let plainIdentifierCharacters = CharacterSet(
    charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_$"
  )

  /// Returns the query parameter name of a filter on `column`.
  ///
  /// PostgREST reads the parameters `select`, `columns`, and `on_conflict`, and the parameters that
  /// end in `order`, `limit`, `offset`, `and`, or `or`, as something other than a filter, so a
  /// column with one of these names is double-quoted, for example `"order"` or `cities."limit"`.
  /// A column of the table named like a system parameter of Google APIs, such as `key` or
  /// `fields`, is double-quoted too, so that it reaches PostgREST.
  static func filterKey(_ column: String) -> String {
    if systemParameters.contains(column) {
      return "\"\(column)\""
    }
    let name = column.split(separator: ".", omittingEmptySubsequences: false).last.map(String.init)
      ?? column
    guard reservedParameters.contains(name) else { return column }
    return String(column.dropLast(name.count)) + "\"\(name)\""
  }

  /// Formats `values` as a PostgREST list for the `in` operator, for example `(1,"Doe, John")`.
  ///
  /// PostgREST splits the list on commas and ends it at `)`, so a value that contains a comma, a
  /// parenthesis, a double quote, or a backslash is double-quoted, and `"` and `\` are escaped. An
  /// empty value and a value that starts or ends with whitespace are quoted too.
  static func list(_ values: [any FilterValue]) -> String {
    "(" + values.map { listElement($0.filterValue) }.joined(separator: ",") + ")"
  }

  /// Formats `values` as a PostgreSQL array literal, for example `{1,"a b"}`, for the array
  /// operators (`cs`, `cd`, `ov`) and the quantified operators, such as `like(any)`.
  ///
  /// PostgreSQL parses the literal, so an element that is empty, that contains a brace, a comma, a
  /// double quote, a backslash, or whitespace, or that is the word `NULL` in any case is
  /// double-quoted, and `"` and `\` are escaped. A nested array is sent as a nested array literal.
  static func arrayLiteral(_ values: [any FilterValue]) -> String {
    "{" + values.map(arrayElement).joined(separator: ",") + "}"
  }

  /// Formats the names of the `columns` query parameter. A name that is not made only of letters,
  /// digits, `_`, and `$` is double-quoted, and `"` and `\` are escaped.
  static func columns(_ names: [String]) -> String {
    names.map { name in
      let isPlain = !name.isEmpty
        && name.unicodeScalars.allSatisfy { plainIdentifierCharacters.contains($0) }
      return isPlain ? name : quote(name)
    }.joined(separator: ",")
  }

  /// Cleans the columns of the `select` query parameter. PostgREST only skips spaces and tabs
  /// between the items of `select`, so other whitespace outside of double-quoted names, such as
  /// line
  /// breaks, is replaced with spaces. Leading and trailing whitespace is removed.
  static func cleanSelect(_ columns: String) -> String {
    var cleaned = ""
    cleaned.reserveCapacity(columns.count)
    var quoted = false
    var escaped = false
    for character in columns {
      if escaped {
        escaped = false
      } else if quoted, character == "\\" {
        escaped = true
      } else if character == "\"" {
        quoted.toggle()
      }
      let keep = quoted || character == "\"" || !character.isWhitespace || character == " "
        || character == "\t"
      cleaned.append(keep ? character : " ")
    }
    return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Formats the value of a JSON argument of a function that is called with GET or HEAD, or `nil`
  /// to leave the argument out. PostgREST reads each argument from the query parameter with its
  /// name, and reads the whole value as the argument.
  ///
  /// A `null` argument is left out, so that the function uses the default value of the parameter. A
  /// list is sent as a PostgreSQL array literal, an object as its JSON text, and a string as it is.
  static func functionArgument(_ value: Any) -> String? {
    switch value {
    case is NSNull:
      return nil
    case let array as [Any]:
      return "{" + array.map(jsonArrayElement).joined(separator: ",") + "}"
    default:
      return jsonText(value)
    }
  }

  /// The text of a JSON value, without the quotes of a JSON string.
  static func jsonText(_ value: Any) -> String {
    if let string = value as? String {
      return string
    }
    if let number = value as? NSNumber {
      if CFGetTypeID(number) == CFBooleanGetTypeID() {
        return number.boolValue ? "true" : "false"
      }
      return number.stringValue
    }
    if value is NSNull {
      return "null"
    }
    let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes,
                                                     .fragmentsAllowed]
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: options),
          let text = String(data: data, encoding: .utf8) else {
      return "\(value)"
    }
    return text
  }

  // MARK: - Private

  // The scalars are checked rather than the characters: a delimiter followed by a combining mark is
  // one `Character`, but PostgREST and PostgreSQL still read the delimiter.

  private static func listElement(_ value: String) -> String {
    let scalars = value.unicodeScalars
    let needsQuotes = scalars.isEmpty
      || scalars.contains(where: { ",()\"\\".unicodeScalars.contains($0) })
      || scalars.first!.properties.isWhitespace
      || scalars.last!.properties.isWhitespace
    return needsQuotes ? quote(value) : value
  }

  private static func arrayElement(_ value: any FilterValue) -> String {
    if let element = value as? any PostgrestArrayLiteralElement {
      return element.postgrestArrayLiteralElement
    }
    return quotedArrayElement(value.filterValue)
  }

  private static func jsonArrayElement(_ value: Any) -> String {
    switch value {
    case is NSNull:
      return "NULL"
    case let array as [Any]:
      return "{" + array.map(jsonArrayElement).joined(separator: ",") + "}"
    case is [String: Any]:
      return quote(jsonText(value))
    default:
      return quotedArrayElement(jsonText(value))
    }
  }

  /// Quotes an element of an array literal when PostgreSQL would read it otherwise.
  static func quotedArrayElement(_ value: String) -> String {
    let needsQuotes = value.isEmpty
      || value.caseInsensitiveCompare("NULL") == .orderedSame
      || value.unicodeScalars.contains(where: {
        "{},\"\\".unicodeScalars.contains($0) || $0.properties.isWhitespace
      })
    return needsQuotes ? quote(value) : value
  }

  private static func quote(_ value: String) -> String {
    var quoted = "\""
    for scalar in value.unicodeScalars {
      if scalar == "\"" || scalar == "\\" {
        quoted.unicodeScalars.append("\\")
      }
      quoted.unicodeScalars.append(scalar)
    }
    quoted.append("\"")
    return quoted
  }
}

/// A filter value that formats itself as an element of a PostgreSQL array literal, instead of
/// being quoted like text: an array is sent as a nested array literal.
protocol PostgrestArrayLiteralElement {
  var postgrestArrayLiteralElement: String { get }
}

extension Array: PostgrestArrayLiteralElement where Element: FilterValue {
  var postgrestArrayLiteralElement: String { filterValue }
}
