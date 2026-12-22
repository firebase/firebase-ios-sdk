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

/// Chooses the operation of a request on a table or a view: ``select(_:head:count:)``, or one of
/// the writes: ``insert(_:returning:count:defaultToNull:encoder:)``,
/// ``upsert(_:onConflict:returning:count:ignoreDuplicates:defaultToNull:encoder:)``,
/// ``update(_:returning:count:encoder:)``, and ``delete(returning:count:)``.
///
/// Get a `QueryBuilder` with ``SQL/from(_:)``. Each operation returns a ``FilterBuilder``, on which
/// filters and modifiers follow, and which sends the request with `execute()`.
///
/// Builders are immutable values: each call returns a new builder, and nothing is sent before
/// `execute()`. A builder can be kept, executed again, and shared between tasks.
///
/// ```swift
/// struct Todo: Codable, Sendable {
///   let id: Int
///   let title: String
///   let done: Bool
/// }
///
/// // GET /todos?select=*&done=eq.false&order=id.asc&limit=10
/// let todos: [Todo] = try await sql.from("todos")
///   .select()
///   .eq("done", value: false)
///   .order("id")
///   .limit(10)
///   .execute()
///   .value
///
/// // POST /todos, and get the new row back.
/// let added: Todo = try await sql.from("todos")
///   .insert(["title": "Buy milk", "done": false])
///   .select()
///   .single()
///   .execute()
///   .value
/// ```
public struct QueryBuilder: Sendable {
  let sql: SQL
  let state: RequestState

  init(sql: SQL, table: String) {
    var state = RequestState(pathSegments: [table], isFunctionCall: false)
    if let message = SQL.pathSegmentError(table, kind: "table") {
      state.reject(message)
    }
    self.sql = sql
    self.state = state
  }

  // MARK: - Reading rows

  /// Reads rows: the given columns of the rows that the filters match.
  ///
  /// PostgREST: `GET /<table>?select=<columns>`, or `HEAD` when `head` is `true`.
  ///
  /// ```swift
  /// // The columns of each todo, with the name of the user that it is assigned to, through the
  /// // foreign key `user_id`.
  /// let todos: [TodoWithUser] = try await sql.from("todos")
  ///   .select("id, title, users(name)")
  ///   .execute()
  ///   .value
  ///
  /// // The number of open todos, without reading them.
  /// let open = try await sql.from("todos")
  ///   .select(head: true, count: .exact)
  ///   .eq("done", value: false)
  ///   .execute()
  ///   .count
  /// ```
  ///
  /// - Parameters:
  ///   - columns: The columns to read, separated by commas, for example `"id, title"`: column
  ///     names, renamed columns (`"name:title"`), casts (`"price::text"`), JSON paths, and embedded
  ///     resources (`"users(name)"`). `"*"`, the default, reads every column.
  ///   - head: Whether to send a `HEAD` request, whose response has no body, to get only the
  ///     ``OperationResult/count``. `false` by default.
  ///   - count: The algorithm with which PostgREST counts the matching rows, or `nil`, the
  ///     default, to count nothing.
  /// - Returns: A ``FilterBuilder`` for the request.
  public func select(_ columns: String = "*", head: Bool = false,
                     count: CountOption? = nil) -> FilterBuilder {
    var state = state
    state.select(columns, head: head, count: count)
    return FilterBuilder(sql: sql, state: state)
  }

  // MARK: - Inserting rows

  /// Inserts a row, or an array of rows, encoded with `JSONEncoder`.
  ///
  /// PostgREST: `POST /<table>`, with `columns=<keys>` for an array.
  ///
  /// A property that the encoder leaves out, such as an optional property that is `nil`, lets the
  /// database fill the column, for example with an identity. Without
  /// ``FilterBuilder/select(_:)`` or `returning: .representation`, the response has no body.
  ///
  /// ```swift
  /// struct NewTodo: Encodable {
  ///   let title: String
  ///   let done: Bool
  /// }
  ///
  /// try await sql.from("todos").insert(NewTodo(title: "Buy milk", done: false)).execute()
  /// ```
  ///
  /// - Parameters:
  ///   - values: A value that encodes to a JSON object, or an array of them.
  ///   - returning: What the response returns, sent as `Prefer: return=<value>`, or `nil`, the
  ///     default, to let PostgREST return no rows.
  ///   - count: The algorithm with which PostgREST counts the inserted rows, or `nil`.
  ///   - defaultToNull: Whether a column that an object leaves out, among the keys of the other
  ///     objects of the array, gets `NULL` (`true`, the default) or its default value (`false`,
  ///     sent as `Prefer: missing=default`).
  ///   - encoder: The encoder of `values`, or `nil`, the default, for `JSONEncoder.firebaseSQL()`,
  ///     which writes dates as ISO 8601 timestamps, and `Data` in the hex format of a `bytea`. To
  ///     change a setting, start from that encoder.
  /// - Returns: A ``FilterBuilder`` for the request.
  /// - Throws: The `EncodingError` of the encoder, or a ``FirebaseSQLError`` with the code
  ///   `INVALID_ARGUMENT` when `values` doesn't encode to an object or an array of objects.
  public func insert(_ values: some Encodable,
                     returning: ReturningOption? = nil,
                     count: CountOption? = nil,
                     defaultToNull: Bool = true,
                     encoder: JSONEncoder? = nil) throws -> FilterBuilder {
    let body = try SQLJSONCoding.encode(values, encoder: encoder)
    let rows = try JSONRows(body: body)
    var state = state
    state.insert(body: body, rows: rows, returning: returning, count: count,
                 defaultToNull: defaultToNull)
    return FilterBuilder(sql: sql, state: state)
  }

  /// Inserts a row whose columns have values of different types, such as
  /// `["title": "Buy milk", "done": false]`.
  ///
  /// See ``insert(_:returning:count:defaultToNull:encoder:)`` for the parameters.
  public func insert(_ values: [String: any Encodable],
                     returning: ReturningOption? = nil,
                     count: CountOption? = nil,
                     defaultToNull: Bool = true,
                     encoder: JSONEncoder? = nil) throws -> FilterBuilder {
    try insert(values.mapValues(AnyEncodableValue.init), returning: returning, count: count,
               defaultToNull: defaultToNull, encoder: encoder)
  }

  /// Inserts rows whose columns have values of different types, such as
  /// `[["title": "Buy milk", "done": false], ["title": "Call Mom", "done": true]]`.
  ///
  /// See ``insert(_:returning:count:defaultToNull:encoder:)`` for the parameters.
  public func insert(_ values: [[String: any Encodable]],
                     returning: ReturningOption? = nil,
                     count: CountOption? = nil,
                     defaultToNull: Bool = true,
                     encoder: JSONEncoder? = nil) throws -> FilterBuilder {
    try insert(values.map { $0.mapValues(AnyEncodableValue.init) }, returning: returning,
               count: count, defaultToNull: defaultToNull, encoder: encoder)
  }

  // MARK: - Upserting rows

  /// Inserts a row, or an array of rows, and updates the existing rows that have the same key.
  ///
  /// PostgREST: `POST /<table>?on_conflict=<columns>` with
  /// `Prefer: resolution=merge-duplicates`, or `resolution=ignore-duplicates` when
  /// `ignoreDuplicates` is `true`.
  ///
  /// ```swift
  /// try await sql.from("todos")
  ///   .upsert(["id": 42, "title": "Buy oat milk", "done": false])
  ///   .execute()
  /// ```
  ///
  /// - Parameters:
  ///   - values: A value that encodes to a JSON object, or an array of them.
  ///   - onConflict: The columns of a unique constraint, separated by commas, that decide whether
  ///     a row exists, or `nil`, the default, for the primary key.
  ///   - returning: What the response returns, or `nil`, the default, to return no rows.
  ///   - count: The algorithm with which PostgREST counts the rows, or `nil`.
  ///   - ignoreDuplicates: Whether to keep the existing rows unchanged instead of updating them.
  ///     `false` by default.
  ///   - defaultToNull: Whether a missing column gets `NULL` (`true`, the default) or its default
  ///     value (`false`).
  ///   - encoder: The encoder of `values`, or `nil` for `JSONEncoder.firebaseSQL()`.
  /// - Returns: A ``FilterBuilder`` for the request.
  /// - Throws: The `EncodingError` of the encoder, or a ``FirebaseSQLError`` with the code
  ///   `INVALID_ARGUMENT` when `values` doesn't encode to an object or an array of objects.
  public func upsert(_ values: some Encodable,
                     onConflict: String? = nil,
                     returning: ReturningOption? = nil,
                     count: CountOption? = nil,
                     ignoreDuplicates: Bool = false,
                     defaultToNull: Bool = true,
                     encoder: JSONEncoder? = nil) throws -> FilterBuilder {
    let body = try SQLJSONCoding.encode(values, encoder: encoder)
    let rows = try JSONRows(body: body)
    var state = state
    state.upsert(body: body, rows: rows, onConflict: onConflict, returning: returning,
                 count: count, ignoreDuplicates: ignoreDuplicates, defaultToNull: defaultToNull)
    return FilterBuilder(sql: sql, state: state)
  }

  /// Upserts a row whose columns have values of different types.
  ///
  /// See ``upsert(_:onConflict:returning:count:ignoreDuplicates:defaultToNull:encoder:)`` for the
  /// parameters.
  public func upsert(_ values: [String: any Encodable],
                     onConflict: String? = nil,
                     returning: ReturningOption? = nil,
                     count: CountOption? = nil,
                     ignoreDuplicates: Bool = false,
                     defaultToNull: Bool = true,
                     encoder: JSONEncoder? = nil) throws -> FilterBuilder {
    try upsert(values.mapValues(AnyEncodableValue.init), onConflict: onConflict,
               returning: returning, count: count, ignoreDuplicates: ignoreDuplicates,
               defaultToNull: defaultToNull, encoder: encoder)
  }

  /// Upserts rows whose columns have values of different types.
  ///
  /// See ``upsert(_:onConflict:returning:count:ignoreDuplicates:defaultToNull:encoder:)`` for the
  /// parameters.
  public func upsert(_ values: [[String: any Encodable]],
                     onConflict: String? = nil,
                     returning: ReturningOption? = nil,
                     count: CountOption? = nil,
                     ignoreDuplicates: Bool = false,
                     defaultToNull: Bool = true,
                     encoder: JSONEncoder? = nil) throws -> FilterBuilder {
    try upsert(values.map { $0.mapValues(AnyEncodableValue.init) }, onConflict: onConflict,
               returning: returning, count: count, ignoreDuplicates: ignoreDuplicates,
               defaultToNull: defaultToNull, encoder: encoder)
  }

  // MARK: - Updating rows

  /// Sets the columns of `values` in the rows that the filters match.
  ///
  /// PostgREST: `PATCH /<table>?<filters>`.
  ///
  /// Without a filter, the update changes every row that the database lets the user change. To
  /// limit the number of rows, use ``FilterBuilder/maxAffected(_:)``.
  ///
  /// ```swift
  /// try await sql.from("todos").update(["done": true]).eq("id", value: 42).execute()
  /// ```
  ///
  /// - Parameters:
  ///   - values: A value that encodes to a JSON object, whose keys are the columns to set.
  ///   - returning: What the response returns, or `nil`, the default, to return no rows.
  ///   - count: The algorithm with which PostgREST counts the updated rows, or `nil`.
  ///   - encoder: The encoder of `values`, or `nil` for `JSONEncoder.firebaseSQL()`.
  /// - Returns: A ``FilterBuilder`` for the request.
  /// - Throws: The `EncodingError` of the encoder, or a ``FirebaseSQLError`` with the code
  ///   `INVALID_ARGUMENT` when `values` doesn't encode to a JSON object.
  public func update(_ values: some Encodable,
                     returning: ReturningOption? = nil,
                     count: CountOption? = nil,
                     encoder: JSONEncoder? = nil) throws -> FilterBuilder {
    let body = try SQLJSONCoding.encode(values, encoder: encoder)
    // PostgREST sets the columns of the object in the matched rows, and rejects other values. The
    // encoder wrote valid JSON, so its first byte tells an object from the other values.
    guard JSONText.firstByte(of: body) == UInt8(ascii: "{") else {
      throw FirebaseSQLError.invalidArgument(
        "The data of an update must be an object, like a struct or a dictionary."
      )
    }
    var state = state
    state.update(body: body, returning: returning, count: count)
    return FilterBuilder(sql: sql, state: state)
  }

  /// Sets columns with values of different types, such as `["done": true, "priority": 2]`.
  ///
  /// See ``update(_:returning:count:encoder:)`` for the parameters.
  public func update(_ values: [String: any Encodable],
                     returning: ReturningOption? = nil,
                     count: CountOption? = nil,
                     encoder: JSONEncoder? = nil) throws -> FilterBuilder {
    try update(values.mapValues(AnyEncodableValue.init), returning: returning, count: count,
               encoder: encoder)
  }

  // MARK: - Deleting rows

  /// Deletes the rows that the filters match.
  ///
  /// PostgREST: `DELETE /<table>?<filters>`.
  ///
  /// Without a filter, the delete removes every row that the database lets the user delete. To
  /// limit the number of rows, use ``FilterBuilder/maxAffected(_:)``.
  ///
  /// ```swift
  /// try await sql.from("todos").delete().eq("id", value: 42).execute()
  /// ```
  ///
  /// - Parameters:
  ///   - returning: What the response returns, or `nil`, the default, to return no rows.
  ///   - count: The algorithm with which PostgREST counts the deleted rows, or `nil`.
  /// - Returns: A ``FilterBuilder`` for the request.
  public func delete(returning: ReturningOption? = nil,
                     count: CountOption? = nil) -> FilterBuilder {
    var state = state
    state.delete(returning: returning, count: count)
    return FilterBuilder(sql: sql, state: state)
  }
}
