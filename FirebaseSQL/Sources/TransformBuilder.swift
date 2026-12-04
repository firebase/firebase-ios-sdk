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

/// Adds modifiers to a request whose response format is chosen, and sends it with
/// ``execute(options:)`` or ``execute(options:decoder:)``.
///
/// ``FilterBuilder/single()``, ``FilterBuilder/maybeSingle()``, ``FilterBuilder/csv()``,
/// ``FilterBuilder/geojson()``, and
/// ``FilterBuilder/explain(analyze:verbose:settings:buffers:wal:format:)``
/// return a `TransformBuilder`: they change the type of the response, so no filter follows them.
/// The modifiers behave as on ``FilterBuilder``.
///
/// Builders are immutable values: each call returns a new builder.
public struct TransformBuilder: Sendable {
  let sql: SQL
  let state: RequestState

  init(sql: SQL, state: RequestState) {
    self.sql = sql
    self.state = state
  }

  private func with(_ change: (inout RequestState) -> Void) -> TransformBuilder {
    var state = state
    change(&state)
    return TransformBuilder(sql: sql, state: state)
  }

  // MARK: - Modifiers

  /// Selects the columns of the response. See ``FilterBuilder/select(_:)``.
  public func select(_ columns: String = "*") -> TransformBuilder {
    with { $0.returnSelect(columns) }
  }

  /// Orders the rows by `column`. See
  /// ``FilterBuilder/order(_:ascending:nullsFirst:referencedTable:)``.
  public func order(_ column: String, ascending: Bool = true, nullsFirst: Bool? = nil,
                    referencedTable: String? = nil) -> TransformBuilder {
    with {
      $0.order(column, ascending: ascending, nullsFirst: nullsFirst,
               referencedTable: referencedTable)
    }
  }

  /// Returns at most `count` rows. See ``FilterBuilder/limit(_:referencedTable:)``.
  public func limit(_ count: Int, referencedTable: String? = nil) -> TransformBuilder {
    with { $0.limit(count, referencedTable: referencedTable) }
  }

  /// Returns the rows from the position `from` to the position `to`, both included. See
  /// ``FilterBuilder/range(from:to:referencedTable:)``.
  public func range(from: Int, to: Int, referencedTable: String? = nil) -> TransformBuilder {
    with { $0.range(from: from, to: to, referencedTable: referencedTable) }
  }

  /// Leaves the `null` values out of the JSON response. See ``FilterBuilder/stripNulls()``.
  public func stripNulls() -> TransformBuilder {
    with { $0.setStripNulls() }
  }

  /// Fails a write that would change more than `value` rows. See
  /// ``FilterBuilder/maxAffected(_:)``.
  public func maxAffected(_ value: Int) -> TransformBuilder {
    with { $0.setMaxAffected(value) }
  }

  /// Runs the request in a transaction that the server rolls back. See ``FilterBuilder/dryRun()``.
  public func dryRun() -> TransformBuilder {
    with { $0.txRollback = true }
  }

  /// Turns the retries of a GET or HEAD request on or off. See ``FilterBuilder/retry(enabled:)``.
  public func retry(enabled: Bool) -> TransformBuilder {
    with { $0.retryEnabled = enabled }
  }

  /// Sets the longest time that each attempt of this request waits for data from the server. See
  /// ``FilterBuilder/timeout(_:)``.
  public func timeout(_ interval: TimeInterval) -> TransformBuilder {
    with { $0.setTimeout(interval) }
  }

  /// Sets the header `name` of this request. See ``FilterBuilder/setHeader(name:value:)``.
  public func setHeader(name: String, value: String) -> TransformBuilder {
    with { $0.setHeader(name: name, value: value) }
  }

  // MARK: - Response formats

  /// Returns the only row as a JSON object. See ``FilterBuilder/single()``.
  public func single() -> TransformBuilder {
    with { $0.setResponseFormat(.single) }
  }

  /// Returns the only row as a JSON object, or `null`. See ``FilterBuilder/maybeSingle()``.
  public func maybeSingle() -> TransformBuilder {
    with { $0.setResponseFormat(.maybeSingle) }
  }

  /// Returns the rows as CSV. See ``FilterBuilder/csv()``.
  public func csv() -> TransformBuilder {
    with { $0.setResponseFormat(.csv) }
  }

  /// Returns the rows as GeoJSON. See ``FilterBuilder/geojson()``.
  public func geojson() -> TransformBuilder {
    with { $0.setResponseFormat(.geojson) }
  }

  /// Returns the query plan of PostgreSQL instead of the rows. See
  /// ``FilterBuilder/explain(analyze:verbose:settings:buffers:wal:format:)``.
  public func explain(analyze: Bool = false, verbose: Bool = false, settings: Bool = false,
                      buffers: Bool = false, wal: Bool = false,
                      format: ExplainFormat = .text) -> TransformBuilder {
    with {
      $0.explain(analyze: analyze, verbose: verbose, settings: settings, buffers: buffers,
                 wal: wal, format: format)
    }
  }

  // MARK: - Sending the request

  /// Sends the request, and returns its response without decoding it. See
  /// ``FilterBuilder/execute(options:)``.
  @discardableResult
  public func execute(options: FetchOptions = FetchOptions()) async throws
    -> OperationResult<Void> {
    var state = state
    state.apply(options)
    return try await sql.execute(state)
  }

  /// Sends the request, and decodes the body of its response into `T`. See
  /// ``FilterBuilder/execute(options:decoder:)``.
  @discardableResult
  public func execute<T: Decodable>(options: FetchOptions = FetchOptions(),
                                    decoder: JSONDecoder? = nil) async throws
    -> OperationResult<T> {
    var state = state
    state.apply(options)
    return try await sql.execute(state, as: T.self, decoder: decoder)
  }
}
