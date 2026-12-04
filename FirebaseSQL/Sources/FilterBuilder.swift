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

/// Adds filters and modifiers to a request, and sends it with ``execute(options:)`` or
/// ``execute(options:decoder:)``.
///
/// ``QueryBuilder/select(_:head:count:)`` and the writes of ``QueryBuilder``, and
/// ``SQL/rpc(_:head:get:count:)``
/// return a `FilterBuilder`. Each filter adds one condition to the query string, for example
/// `eq("done", value: false)` adds `done=eq.false`, and the conditions all apply. The modifiers
/// after which a filter can still follow, such as
/// ``order(_:ascending:nullsFirst:referencedTable:)``
/// and ``limit(_:referencedTable:)``, return a `FilterBuilder` too. ``single()``,
/// ``maybeSingle()``,
/// ``csv()``, ``geojson()``, and ``explain(analyze:verbose:settings:buffers:wal:format:)`` change
/// the type of the response, so they return a ``TransformBuilder``, on which no filter follows.
///
/// Builders are immutable values: each call returns a new builder.
///
/// ```swift
/// // GET /todos?select=*&done=eq.false&priority=gte.2&order=priority.desc
/// let urgent: [Todo] = try await sql.from("todos")
///   .select()
///   .eq("done", value: false)
///   .gte("priority", value: 2)
///   .order("priority", ascending: false)
///   .execute()
///   .value
/// ```
public struct FilterBuilder: Sendable {
  let sql: SQL
  let state: RequestState

  init(sql: SQL, state: RequestState) {
    self.sql = sql
    self.state = state
  }

  private func with(_ change: (inout RequestState) -> Void) -> FilterBuilder {
    var state = state
    change(&state)
    return FilterBuilder(sql: sql, state: state)
  }

  private func transform(_ change: (inout RequestState) -> Void) -> TransformBuilder {
    var state = state
    change(&state)
    return TransformBuilder(sql: sql, state: state)
  }

  // MARK: - Comparison filters

  /// Keeps the rows where `column` is equal to `value`: `<column>=eq.<value>`.
  ///
  /// To compare with `null`, use ``is(_:value:)``.
  public func eq(_ column: String, value: any FilterValue) -> FilterBuilder {
    with { $0.filter(column, "eq.\(value.filterValue)") }
  }

  /// Keeps the rows where `column` is not equal to `value`: `<column>=neq.<value>`.
  ///
  /// Like the `<>` of SQL, it doesn't keep the rows where `column` is `null`; use
  /// ``isDistinct(_:value:)`` to keep them.
  public func neq(_ column: String, value: any FilterValue) -> FilterBuilder {
    with { $0.filter(column, "neq.\(value.filterValue)") }
  }

  /// Keeps the rows where `column` is greater than `value`: `<column>=gt.<value>`.
  public func gt(_ column: String, value: any FilterValue) -> FilterBuilder {
    with { $0.filter(column, "gt.\(value.filterValue)") }
  }

  /// Keeps the rows where `column` is greater than or equal to `value`: `<column>=gte.<value>`.
  public func gte(_ column: String, value: any FilterValue) -> FilterBuilder {
    with { $0.filter(column, "gte.\(value.filterValue)") }
  }

  /// Keeps the rows where `column` is less than `value`: `<column>=lt.<value>`.
  public func lt(_ column: String, value: any FilterValue) -> FilterBuilder {
    with { $0.filter(column, "lt.\(value.filterValue)") }
  }

  /// Keeps the rows where `column` is less than or equal to `value`: `<column>=lte.<value>`.
  public func lte(_ column: String, value: any FilterValue) -> FilterBuilder {
    with { $0.filter(column, "lte.\(value.filterValue)") }
  }

  /// Keeps the rows where `column` is `null` (`nil`), `true`, or `false`: `<column>=is.<value>`.
  public func `is`(_ column: String, value: Bool?) -> FilterBuilder {
    with { $0.filter(column, "is.\(value.map { $0 ? "true" : "false" } ?? "null")") }
  }

  /// Keeps the rows where `column` is distinct from `value`, which, unlike
  /// ``neq(_:value:)``, keeps the rows where `column` is `null`:
  /// `<column>=isdistinct.<value>`.
  public func isDistinct(_ column: String, value: any FilterValue) -> FilterBuilder {
    with { $0.filter(column, "isdistinct.\(value.filterValue)") }
  }

  /// Keeps the rows where `column` is one of `values`: `<column>=in.(<values>)`.
  ///
  /// An empty list keeps no row. A value that contains a comma, a parenthesis, a double quote, or a
  /// backslash is quoted.
  public func `in`(_ column: String, values: [any FilterValue]) -> FilterBuilder {
    with { $0.inFilter(column, values: values, negated: false) }
  }

  /// Keeps the rows where `column` is none of `values`: `<column>=not.in.(<values>)`.
  ///
  /// An empty list keeps every row, except the rows where `column` is `null`.
  public func notIn(_ column: String, values: [any FilterValue]) -> FilterBuilder {
    with { $0.inFilter(column, values: values, negated: true) }
  }

  // MARK: - Pattern filters

  /// Keeps the rows where `column` matches the case-sensitive `LIKE` pattern `pattern`, in which
  /// `%` (or `*`) matches any characters and `_` one character: `<column>=like.<pattern>`.
  public func like(_ column: String, pattern: String) -> FilterBuilder {
    with { $0.filter(column, "like.\(pattern)") }
  }

  /// Keeps the rows where `column` matches every one of the `LIKE` patterns:
  /// `<column>=like(all).{<patterns>}`.
  public func likeAllOf(_ column: String, patterns: [String]) -> FilterBuilder {
    with { $0.filter(column, "like(all).\(patterns.filterValue)") }
  }

  /// Keeps the rows where `column` matches at least one of the `LIKE` patterns:
  /// `<column>=like(any).{<patterns>}`.
  public func likeAnyOf(_ column: String, patterns: [String]) -> FilterBuilder {
    with { $0.filter(column, "like(any).\(patterns.filterValue)") }
  }

  /// Keeps the rows where `column` matches the case-insensitive `ILIKE` pattern `pattern`:
  /// `<column>=ilike.<pattern>`.
  public func ilike(_ column: String, pattern: String) -> FilterBuilder {
    with { $0.filter(column, "ilike.\(pattern)") }
  }

  /// Keeps the rows where `column` matches every one of the `ILIKE` patterns:
  /// `<column>=ilike(all).{<patterns>}`.
  public func iLikeAllOf(_ column: String, patterns: [String]) -> FilterBuilder {
    with { $0.filter(column, "ilike(all).\(patterns.filterValue)") }
  }

  /// Keeps the rows where `column` matches at least one of the `ILIKE` patterns:
  /// `<column>=ilike(any).{<patterns>}`.
  public func iLikeAnyOf(_ column: String, patterns: [String]) -> FilterBuilder {
    with { $0.filter(column, "ilike(any).\(patterns.filterValue)") }
  }

  /// Keeps the rows where `column` matches the case-sensitive POSIX regular expression `pattern`
  /// (`~`): `<column>=match.<pattern>`.
  public func match(_ column: String, pattern: String) -> FilterBuilder {
    with { $0.filter(column, "match.\(pattern)") }
  }

  /// Keeps the rows where `column` matches the case-insensitive POSIX regular expression
  /// `pattern` (`~*`): `<column>=imatch.<pattern>`.
  public func imatch(_ column: String, pattern: String) -> FilterBuilder {
    with { $0.filter(column, "imatch.\(pattern)") }
  }

  /// Keeps the rows where each column of `query` is equal to its value: one `eq` filter for each
  /// entry, in the order of the column names.
  ///
  /// An empty dictionary adds no filter.
  public func match(_ query: [String: any FilterValue]) -> FilterBuilder {
    with { state in
      for (column, value) in query.sorted(by: { $0.key < $1.key }) {
        state.filter(column, "eq.\(value.filterValue)")
      }
    }
  }

  // MARK: - Array, JSON, and range filters

  /// Keeps the rows where `column`, an array, a range, or a `jsonb` value, contains `value`:
  /// `<column>=cs.<value>`. An array is sent as an array literal, such as `{a,b}`; pass a range or
  /// a JSON object as text, such as `"[1,5)"` or `"{\"tags\":[\"a\"]}"`.
  public func contains(_ column: String, value: any FilterValue) -> FilterBuilder {
    with { $0.filter(column, "cs.\(value.filterValue)") }
  }

  /// Keeps the rows where `column`, an array, a range, or a `jsonb` value, is contained in
  /// `value`: `<column>=cd.<value>`.
  public func containedBy(_ column: String, value: any FilterValue) -> FilterBuilder {
    with { $0.filter(column, "cd.\(value.filterValue)") }
  }

  /// Keeps the rows where `column`, an array or a range, has an element in common with `value`:
  /// `<column>=ov.<value>`.
  public func overlaps(_ column: String, value: any FilterValue) -> FilterBuilder {
    with { $0.filter(column, "ov.\(value.filterValue)") }
  }

  /// Keeps the rows where the range in `column` is strictly left of `range`, such as `"[1,5)"`:
  /// `<column>=sl.<range>`.
  public func rangeLt(_ column: String, range: String) -> FilterBuilder {
    with { $0.filter(column, "sl.\(range)") }
  }

  /// Keeps the rows where the range in `column` is strictly right of `range`:
  /// `<column>=sr.<range>`.
  public func rangeGt(_ column: String, range: String) -> FilterBuilder {
    with { $0.filter(column, "sr.\(range)") }
  }

  /// Keeps the rows where the range in `column` doesn't extend to the left of `range`:
  /// `<column>=nxl.<range>`.
  public func rangeGte(_ column: String, range: String) -> FilterBuilder {
    with { $0.filter(column, "nxl.\(range)") }
  }

  /// Keeps the rows where the range in `column` doesn't extend to the right of `range`:
  /// `<column>=nxr.<range>`.
  public func rangeLte(_ column: String, range: String) -> FilterBuilder {
    with { $0.filter(column, "nxr.\(range)") }
  }

  /// Keeps the rows where the range in `column` is adjacent to `range`: `<column>=adj.<range>`.
  public func rangeAdjacent(_ column: String, range: String) -> FilterBuilder {
    with { $0.filter(column, "adj.\(range)") }
  }

  // MARK: - Full-text search

  /// Keeps the rows where the `tsvector` in `column` matches `query`.
  ///
  /// PostgREST: `<column>=fts.<query>` without a type, or `plfts`, `phfts`, or `wfts`, with the
  /// configuration in parentheses, for example `body=wfts(english).swift`.
  ///
  /// - Parameters:
  ///   - column: The column, a `tsvector`.
  ///   - query: The query.
  ///   - config: The text search configuration, for example `"english"`, or `nil` for the default
  ///     configuration of the database.
  ///   - type: How `query` is parsed, or `nil` to parse it with `to_tsquery`.
  public func textSearch(_ column: String, query: String, config: String? = nil,
                         type: TextSearchType? = nil) -> FilterBuilder {
    with {
      $0.textSearch(column, query: query, config: config,
                    operator: type?.rawValue ?? FilterOperator.fts.rawValue)
    }
  }

  /// Keeps the rows where the `tsvector` in `column` matches the `to_tsquery` query `query`:
  /// `<column>=fts.<query>`. The same as ``textSearch(_:query:config:type:)`` without a type.
  public func fts(_ column: String, query: String, config: String? = nil) -> FilterBuilder {
    textSearch(column, query: query, config: config, type: nil)
  }

  // MARK: - Logical and generic filters

  /// Keeps the rows that match at least one of the PostgREST filters in `filters`:
  /// `or=(<filters>)`, or `<referencedTable>.or=(<filters>)`.
  ///
  /// ```swift
  /// // GET /todos?select=*&or=(priority.gte.3,done.is.false)
  /// let todos: [Todo] = try await sql.from("todos")
  ///   .select()
  ///   .or("priority.gte.3,done.is.false")
  ///   .execute()
  ///   .value
  /// ```
  ///
  /// - Parameters:
  ///   - filters: The filters in PostgREST syntax, separated by commas, such as
  ///     `"priority.gte.3,done.is.false"`, or nested with `and(...)`. Values that contain a comma
  ///     or a parenthesis must be double-quoted.
  ///   - referencedTable: The embedded resource whose rows to filter, or `nil` for the rows of the
  ///     table.
  public func or(_ filters: String, referencedTable: String? = nil) -> FilterBuilder {
    with { $0.appendParameter(referencedTable.map { "\($0).or" } ?? "or", "(\(filters))") }
  }

  /// Keeps the rows that match every one of the PostgREST filters in `filters`:
  /// `and=(<filters>)`, or `<referencedTable>.and=(<filters>)`. Useful inside
  /// ``or(_:referencedTable:)``,
  /// or for an embedded resource.
  public func and(_ filters: String, referencedTable: String? = nil) -> FilterBuilder {
    with { $0.appendParameter(referencedTable.map { "\($0).and" } ?? "and", "(\(filters))") }
  }

  /// Keeps the rows that don't match the filter `operator` with `value`:
  /// `<column>=not.<operator>.<value>`. For ``FilterOperator/in``, an array is sent as a list, such
  /// as `(a,b)`, the same as ``notIn(_:values:)``.
  ///
  /// ```swift
  /// // GET /todos?select=*&title=not.like.*test*
  /// let todos: [Todo] = try await sql.from("todos")
  ///   .select()
  ///   .not("title", operator: .like, value: "*test*")
  ///   .execute()
  ///   .value
  /// ```
  public func not(_ column: String, operator op: FilterOperator,
                  value: any FilterValue) -> FilterBuilder {
    if op == .in, let list = value as? any PostgrestListValue {
      return with { $0.inFilter(column, values: list.postgrestListElements, negated: true) }
    }
    return with { $0.filter(column, "not.\(op.rawValue).\(value.filterValue)") }
  }

  /// Keeps the rows that match the filter `operator` with `value`: `<column>=<operator>.<value>`.
  ///
  /// For ``FilterOperator/in``, an array is sent as a list, such as `(a,b)`, the same as
  /// ``in(_:values:)``.
  public func filter(_ column: String, operator op: FilterOperator,
                     value: any FilterValue) -> FilterBuilder {
    if op == .in, let list = value as? any PostgrestListValue {
      return with { $0.inFilter(column, values: list.postgrestListElements, negated: false) }
    }
    return with { $0.filter(column, "\(op.rawValue).\(value.filterValue)") }
  }

  /// Keeps the rows that match a filter in PostgREST syntax, sent as it is:
  /// `<column>=<operator>.<value>`.
  ///
  /// Use it for the operators that ``FilterOperator`` doesn't have, for example
  /// `filter("price", operator: "gt(any)", value: "{10,20}")`.
  public func filter(_ column: String, operator op: String, value: String) -> FilterBuilder {
    with { $0.filter(column, "\(op).\(value)") }
  }

  // MARK: - Modifiers

  /// Selects the columns of the response: for a read, the columns to read; for a write, the
  /// columns of the written rows, which the response then returns
  /// (`Prefer: return=representation`).
  ///
  /// ```swift
  /// let added: [Todo] = try await sql.from("todos")
  ///   .insert(["title": "Buy milk", "done": false])
  ///   .select("id, title, done")
  ///   .execute()
  ///   .value
  /// ```
  public func select(_ columns: String = "*") -> FilterBuilder {
    with { $0.returnSelect(columns) }
  }

  /// Orders the rows by `column`: `order=<column>.asc` or `.desc`, followed by `.nullsfirst` or
  /// `.nullslast` when `nullsFirst` is set. Each call adds a column to the order.
  ///
  /// - Parameters:
  ///   - column: The column to order by.
  ///   - ascending: Whether to order from the lowest value to the highest. `true` by default.
  ///   - nullsFirst: Whether the rows where `column` is `null` come first or last, or `nil`, the
  ///     default, for the order of PostgreSQL: last in ascending order, first in descending order.
  ///   - referencedTable: The embedded resource whose rows to order, or `nil` for the rows of the
  ///     table.
  public func order(_ column: String, ascending: Bool = true, nullsFirst: Bool? = nil,
                    referencedTable: String? = nil) -> FilterBuilder {
    with {
      $0.order(column, ascending: ascending, nullsFirst: nullsFirst,
               referencedTable: referencedTable)
    }
  }

  /// Returns at most `count` rows: `limit=<count>`.
  ///
  /// A top-level limit doesn't limit the rows that an update or a delete changes, so it is rejected
  /// for them; use ``maxAffected(_:)``.
  ///
  /// - Parameters:
  ///   - count: The largest number of rows, 0 or more.
  ///   - referencedTable: The embedded resource whose rows to limit, or `nil` for the rows of the
  ///     table.
  public func limit(_ count: Int, referencedTable: String? = nil) -> FilterBuilder {
    with { $0.limit(count, referencedTable: referencedTable) }
  }

  /// Returns the rows from the position `from` to the position `to`, both included and counted
  /// from 0: `offset=<from>&limit=<to - from + 1>`.
  ///
  /// ```swift
  /// // The second page of 20 todos.
  /// let page: [Todo] = try await sql.from("todos")
  ///   .select()
  ///   .order("id")
  ///   .range(from: 20, to: 39)
  ///   .execute()
  ///   .value
  /// ```
  public func range(from: Int, to: Int, referencedTable: String? = nil) -> FilterBuilder {
    with { $0.range(from: from, to: to, referencedTable: referencedTable) }
  }

  /// Leaves the `null` values out of the JSON response:
  /// `Accept: application/vnd.pgrst.array+json;nulls=stripped`. It can't be combined with
  /// ``csv()``.
  public func stripNulls() -> FilterBuilder {
    with { $0.setStripNulls() }
  }

  /// Fails an update, a delete, or a function call that would change more than `value` rows, and
  /// rolls it back: `Prefer: handling=strict,max-affected=<value>`. PostgREST then answers with
  /// the code `PGRST124`.
  public func maxAffected(_ value: Int) -> FilterBuilder {
    with { $0.setMaxAffected(value) }
  }

  /// Runs the request in a transaction that the server rolls back:
  /// `Prefer: tx=rollback,handling=strict`.
  ///
  /// The server must allow it: a server that doesn't rejects the request with the code `PGRST122`
  /// instead of running it. When the server doesn't confirm the rollback in the
  /// `Preference-Applied` header, `execute()` throws a ``FirebaseSQLError`` with the code
  /// `DRY_RUN_NOT_APPLIED`, because the changes were committed. A write can't combine it with
  /// `explain(analyze: true)`, whose response doesn't confirm the rollback.
  public func dryRun() -> FilterBuilder {
    with { $0.txRollback = true }
  }

  /// Turns the retries of a GET or HEAD request after a transient failure on (the default) or off.
  public func retry(enabled: Bool) -> FilterBuilder {
    with { $0.retryEnabled = enabled }
  }

  /// Sets the longest time that each attempt of this request waits for data from the server,
  /// like the `timeoutInterval` of a `URLRequest`. An attempt that waits longer fails with
  /// `URLError.timedOut`. A GET or HEAD request is then sent again, up to 3 times, as after another
  /// transient network error, unless `retry(enabled: false)` turns the retries off. The default is
  /// 100 seconds, longer than the 90 seconds after which the server stops a request.
  ///
  /// ```swift
  /// let todos: [Todo] = try await sql.from("todos").select().timeout(10).execute().value
  /// ```
  ///
  /// - Parameter interval: The timeout in seconds; it must be positive.
  public func timeout(_ interval: TimeInterval) -> FilterBuilder {
    with { $0.setTimeout(interval) }
  }

  /// Sets the header `name` of this request. It wins over a header with the same name, in any
  /// case, of ``SQL/setHeaders(_:)`` or of the SDK, except `Prefer`, whose preferences are added
  /// before those of the SDK, after the preferences of ``dryRun()`` and ``maxAffected(_:)``, which
  /// it can't override.
  ///
  /// The headers that the SDK reserves, such as `Authorization`, `Accept-Profile`, and
  /// `x-firebase-auth-token`, are rejected: `execute()` throws a ``FirebaseSQLError`` with the code
  /// `RESERVED_HEADER`.
  public func setHeader(name: String, value: String) -> FilterBuilder {
    with { $0.setHeader(name: name, value: value) }
  }

  // MARK: - Response formats

  /// Returns the only row as a JSON object: `Accept: application/vnd.pgrst.object+json`. When the
  /// request matches no row or several rows, PostgREST answers with the code `PGRST116`.
  ///
  /// ```swift
  /// let todo: Todo = try await sql.from("todos")
  ///   .select()
  ///   .eq("id", value: 42)
  ///   .single()
  ///   .execute()
  ///   .value
  /// ```
  public func single() -> TransformBuilder {
    transform { $0.setResponseFormat(.single) }
  }

  /// Returns the only row as a JSON object, or the JSON `null` when no row matches; several rows
  /// throw the error `PGRST116`. Decode the value as an optional:
  ///
  /// ```swift
  /// let todo: Todo? = try await sql.from("todos")
  ///   .select()
  ///   .eq("id", value: 42)
  ///   .maybeSingle()
  ///   .execute()
  ///   .value
  /// ```
  public func maybeSingle() -> TransformBuilder {
    transform { $0.setResponseFormat(.maybeSingle) }
  }

  /// Returns the rows as CSV: `Accept: text/csv`. Read the text with
  /// ``OperationResult/string(encoding:)``.
  public func csv() -> TransformBuilder {
    transform { $0.setResponseFormat(.csv) }
  }

  /// Returns the rows as GeoJSON: `Accept: application/geo+json`. The table needs a PostGIS
  /// geometry column.
  public func geojson() -> TransformBuilder {
    transform { $0.setResponseFormat(.geojson) }
  }

  /// Returns the query plan of PostgreSQL instead of the rows:
  /// `Accept: application/vnd.pgrst.plan+<format>`. The server must allow it.
  ///
  /// - Parameters:
  ///   - analyze: Whether to run the query, and report its actual times. `false` by default. A
  ///     write runs and is committed, and can't be combined with ``dryRun()``.
  ///   - verbose: Whether to report more details. `false` by default.
  ///   - settings: Whether to report the settings that differ from the defaults. `false` by
  ///     default.
  ///   - buffers: Whether to report the use of the buffers. `false` by default.
  ///   - wal: Whether to report the records of the write-ahead log. `false` by default.
  ///   - format: The format of the plan; ``ExplainFormat/text`` by default.
  public func explain(analyze: Bool = false, verbose: Bool = false, settings: Bool = false,
                      buffers: Bool = false, wal: Bool = false,
                      format: ExplainFormat = .text) -> TransformBuilder {
    transform {
      $0.explain(analyze: analyze, verbose: verbose, settings: settings, buffers: buffers,
                 wal: wal, format: format)
    }
  }

  // MARK: - Sending the request

  /// Sends the request, and returns its response without decoding it.
  ///
  /// - Parameter options: Controls whether to send HTTP `HEAD` and whether to request a row count.
  /// - Returns: The response of the request, whose ``OperationResult/value`` is `Void`.
  /// - Throws: A ``FirebaseSQLError`` when the server rejects the request, or when the SDK rejects
  ///   an argument of the request; a `URLError` when no response arrives; the error of Firebase
  ///   Authentication when the token of the signed-in user can't be retrieved; or a
  ///   `CancellationError`.
  @discardableResult
  public func execute(options: FetchOptions = FetchOptions()) async throws
    -> OperationResult<Void> {
    var state = state
    state.apply(options)
    return try await sql.execute(state)
  }

  /// Sends the request, and decodes the body of its response into `T`.
  ///
  /// ```swift
  /// let todos: [Todo] = try await sql.from("todos").select().execute().value
  /// let page: OperationResult<[Todo]> = try await sql.from("todos")
  ///   .select(count: .exact)
  ///   .execute()
  /// ```
  ///
  /// - Parameters:
  ///   - options: Controls whether to send HTTP `HEAD` and whether to request a row count.
  ///   - decoder: The decoder of the body, or `nil`, the default, for the decoder of Firebase SQL,
  ///     which reads the dates and the `bytea` values of PostgreSQL.
  /// - Returns: The response of the request, with the decoded ``OperationResult/value``.
  /// - Throws: The errors of ``execute(options:)``, or the `DecodingError` of the decoder.
  @discardableResult
  public func execute<T: Decodable>(options: FetchOptions = FetchOptions(),
                                    decoder: JSONDecoder? = nil) async throws
    -> OperationResult<T> {
    var state = state
    state.apply(options)
    return try await sql.execute(state, as: T.self, decoder: decoder)
  }
}

/// A filter value that is a list of values: an array, which `filter(_:operator:value:)` sends as a
/// list for the `in` operator.
protocol PostgrestListValue {
  var postgrestListElements: [any FilterValue] { get }
}

extension Array: PostgrestListValue where Element: FilterValue {
  var postgrestListElements: [any FilterValue] {
    map { $0 }
  }
}
