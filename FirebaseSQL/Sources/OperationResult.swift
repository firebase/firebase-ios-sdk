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

/// The response of a successful request: the body, its decoded ``value``, the HTTP status, and the
/// number of rows when the request asked for a count.
///
/// `execute()` returns an `OperationResult` only when the request succeeded; otherwise it throws.
/// The type of ``value`` is the type that the call site asks for:
///
/// ```swift
/// // The rows, decoded into an array of a `Decodable` type.
/// let todos: [Todo] = try await sql.from("todos").select().execute().value
///
/// // The response without decoding it, for example after a write without `select()`.
/// let result = try await sql.from("todos").delete().eq("id", value: 42).execute()
/// print(result.status) // 204
/// ```
public struct OperationResult<T> {
  /// The body of the response:
  /// - a JSON array of rows, by default;
  /// - one JSON object after `single()` or `maybeSingle()`, or the JSON `null` when `maybeSingle()`
  ///   finds no row;
  /// - CSV, GeoJSON, or a query plan after `csv()`, `geojson()`, or `explain(...)`;
  /// - empty when the response has no body, for example after an `insert(...)` without
  ///   `select(_:)`.
  public let data: Data

  /// The HTTP response that the data came from, with its headers, or `nil` for a result that
  /// didn't come from the network. Every result has a response today; the property is optional so
  /// that a later local cache can return results without one.
  public let response: HTTPURLResponse?

  /// The total number of rows, from the `Content-Range` header, when the request asked for a
  /// count, for example with `select(count: .exact)`; otherwise `nil`.
  public let count: Int?

  /// The body, decoded into `T`.
  public let value: T

  /// The HTTP status of the response that the data came from, for example `200` for a read, `201`
  /// for an insert, or `204` for a write without `select(_:)`. `maybeSingle()` gives `200` when a
  /// write matches no row. A result without a ``response``, such as one from a later local cache,
  /// keeps the status of the response that it was cached from, so `status` is always an HTTP
  /// status.
  public let status: Int

  init(data: Data, response: HTTPURLResponse?, count: Int?, value: T, status: Int) {
    self.data = data
    self.response = response
    self.count = count
    self.value = value
    self.status = status
  }

  /// Returns the body as text, for example the CSV of `csv()`.
  ///
  /// - Parameter encoding: The encoding of the body; UTF-8 by default.
  /// - Returns: The text, or `nil` when the body is not valid in `encoding`.
  public func string(encoding: String.Encoding = .utf8) -> String? {
    String(data: data, encoding: encoding)
  }
}

extension OperationResult: Sendable where T: Sendable {}

extension OperationResult {
  /// Returns a result for `response` whose value is `value`.
  init(_ response: ExecutedResponse, value: T) {
    self.init(data: response.data, response: response.response, count: response.count,
              value: value, status: response.status)
  }
}
