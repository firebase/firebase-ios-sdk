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

/// Everything that the calls of a builder add to its PostgREST request.
///
/// The builders are immutable values: each call returns a builder with a changed copy of this
/// state, so a builder can be the base of several requests, be executed more than once, and be
/// shared between tasks.
///
/// A call with an argument that Firebase SQL rejects doesn't throw, so that the builders can be
/// chained: it records the error in ``invalidArgument``, and `execute()` throws it without sending
/// the request.
struct RequestState: Sendable {
  enum Method: String, Sendable {
    case get = "GET"
    case head = "HEAD"
    case post = "POST"
    case patch = "PATCH"
    case delete = "DELETE"
  }

  /// The media type of the response. The last call of a format modifier wins.
  enum ResponseFormat: Sendable {
    case standard
    case single
    case maybeSingle
    case csv
    case geojson
  }

  /// A query parameter, in the order in which it is sent.
  struct Parameter: Sendable, Equatable {
    let name: String
    let value: String
  }

  /// A value that applies to the top-level table (`table == nil`) or to an embedded resource.
  struct Scoped<Value: Sendable & Equatable>: Sendable, Equatable {
    let table: String?
    let value: Value
  }

  /// The table, or `rpc` and the function, each sent as one segment of the URL path.
  let pathSegments: [String]

  /// `true` for a call of a PostgreSQL function.
  let isFunctionCall: Bool

  var method: Method = .get
  var body: Data?
  var selectColumns: String?
  var columns: String?
  var onConflict: String?
  /// The filters, after the arguments of a function that is called with GET or HEAD.
  var filters: [Parameter] = []
  var limits: [Scoped<Int>] = []
  var offsets: [Scoped<Int>] = []
  var orders: [Scoped<String>] = []
  var responseFormat: ResponseFormat = .standard
  var stripNulls = false
  var explainFormat: String?
  var explainOptions: [String] = []
  var returning: ReturningOption?
  var count: CountOption?
  var missingDefault = false
  var resolution: String?
  var txRollback = false
  var maxAffected: Int?
  var retryEnabled = true
  /// The longest time that each attempt waits for data from the server, or `nil` for the default.
  var timeout: TimeInterval?
  /// The headers of `setHeader(name:value:)`, without two names that differ only in case.
  var customHeaders: [HTTPHeader] = []
  /// The first argument that Firebase SQL rejected, which `execute()` throws.
  var invalidArgument: FirebaseSQLError?

  init(pathSegments: [String], isFunctionCall: Bool) {
    self.pathSegments = pathSegments
    self.isFunctionCall = isFunctionCall
  }

  /// `true` for a GET or HEAD request, which changes nothing.
  var isRead: Bool {
    method == .get || method == .head
  }

  /// `true` for an update or a delete, whose rows a top-level limit does not limit.
  var isUpdateOrDelete: Bool {
    method == .patch || method == .delete
  }

  /// `true` when the response is the plan of `explain(...)` instead of the rows.
  var isExplain: Bool {
    explainFormat != nil
  }

  /// Records `error`, unless an earlier call recorded one.
  mutating func reject(_ error: FirebaseSQLError) {
    if invalidArgument == nil {
      invalidArgument = error
    }
  }

  /// Records `message` as an invalid argument, unless an earlier call recorded one.
  mutating func reject(_ message: String) {
    reject(.invalidArgument(message))
  }

  // MARK: - Operations

  mutating func select(_ columns: String, head: Bool, count: CountOption?) {
    selectColumns = PostgrestSyntax.cleanSelect(columns)
    method = head ? .head : .get
    self.count = count
  }

  mutating func insert(body: Data, rows: JSONRows, returning: ReturningOption?,
                       count: CountOption?, defaultToNull: Bool) {
    method = .post
    self.body = body
    // PostgREST rejects a list of objects with different keys unless `columns` lists them.
    columns = rows.columns.map(PostgrestSyntax.columns)
    self.returning = returning
    self.count = count
    missingDefault = !defaultToNull
  }

  mutating func upsert(body: Data, rows: JSONRows, onConflict: String?, returning: ReturningOption?,
                       count: CountOption?, ignoreDuplicates: Bool, defaultToNull: Bool) {
    insert(body: body, rows: rows, returning: returning, count: count,
           defaultToNull: defaultToNull)
    // Without `on_conflict`, PostgREST resolves the conflicts on the primary key. A blank
    // `on_conflict` is sent as it is, and PostgREST rejects it with `PGRST100`.
    self.onConflict = onConflict
    resolution = ignoreDuplicates ? "ignore-duplicates" : "merge-duplicates"
  }

  mutating func update(body: Data, returning: ReturningOption?, count: CountOption?) {
    method = .patch
    self.body = body
    self.returning = returning
    self.count = count
  }

  mutating func delete(returning: ReturningOption?, count: CountOption?) {
    method = .delete
    body = nil
    self.returning = returning
    self.count = count
  }

  /// Applies execution-time `FetchOptions` (`head` and `count`).
  mutating func apply(_ options: FetchOptions) {
    if options.head {
      if isRead {
        method = .head
      } else {
        reject("FetchOptions(head: true) can only be used on a read request, such as select() " +
          "or rpc(..., get: true), not on a \(method.rawValue) request.")
      }
    }
    if let count = options.count {
      self.count = count
    }
  }

  // MARK: - Filters

  /// Adds the filter `operator.value` on `column`, which is quoted when PostgREST would read it as
  /// a parameter.
  mutating func filter(_ column: String, _ expression: String) {
    filters.append(Parameter(name: PostgrestSyntax.filterKey(column), value: expression))
  }

  /// Adds a parameter that is not a filter on a column, such as `or`.
  mutating func appendParameter(_ name: String, _ value: String) {
    filters.append(Parameter(name: name, value: value))
  }

  /// Adds the filter `in.(...)` or `not.in.(...)` on `column`.
  mutating func inFilter(_ column: String, values: [any FilterValue], negated: Bool) {
    let prefix = negated ? "not." : ""
    // PostgREST reads `in.("")` as an empty list, which matches no row, so a single empty value is
    // compared with `eq` instead.
    if values.count == 1, values[0].filterValue.isEmpty {
      filter(column, prefix + "eq.")
    } else {
      filter(column, prefix + "in." + PostgrestSyntax.list(values))
    }
  }

  mutating func textSearch(_ column: String, query: String, config: String?, operator op: String) {
    var configSuffix = ""
    if let config {
      if Self.isIdentifier(config) {
        configSuffix = "(\(config))"
      } else {
        reject("The text search configuration must be a name made of letters, digits, and " +
          "underscores, for example \"english\", but is \"\(config)\".")
      }
    }
    filter(column, "\(op)\(configSuffix).\(query)")
  }

  // MARK: - Modifiers

  mutating func returnSelect(_ columns: String) {
    selectColumns = PostgrestSyntax.cleanSelect(columns)
    // Selecting the columns of a write returns the written rows.
    if !isRead {
      returning = .representation
    }
  }

  mutating func order(_ column: String, ascending: Bool, nullsFirst: Bool?,
                      referencedTable: String?) {
    // Without a position, PostgreSQL puts the nulls last in ascending order and first in descending
    // order, which a default index can return without sorting.
    let nulls: String
    switch nullsFirst {
    case .none: nulls = ""
    case .some(true): nulls = ".nullsfirst"
    case .some(false): nulls = ".nullslast"
    }
    orders.append(Scoped(table: referencedTable,
                         value: "\(column).\(ascending ? "asc" : "desc")\(nulls)"))
  }

  mutating func limit(_ count: Int, referencedTable: String?) {
    guard count >= 0 else {
      reject("limit() needs a count of 0 or more, but the count is \(count).")
      return
    }
    guard checkLimitOfWrite("limit()", referencedTable: referencedTable) else { return }
    Self.replace(&limits, with: Scoped(table: referencedTable, value: count))
  }

  mutating func range(from: Int, to: Int, referencedTable: String?) {
    guard from >= 0, to >= from else {
      reject("range() needs 0 <= from <= to, but from is \(from) and to is \(to).")
      return
    }
    guard to - from < Int.max else {
      reject("range() returns at most Int.max rows, but from is \(from) and to is \(to).")
      return
    }
    guard checkLimitOfWrite("range()", referencedTable: referencedTable) else { return }
    Self.replace(&offsets, with: Scoped(table: referencedTable, value: from))
    Self.replace(&limits, with: Scoped(table: referencedTable, value: to - from + 1))
  }

  mutating func setResponseFormat(_ format: ResponseFormat) {
    if format == .csv, stripNulls {
      reject(Self.stripNullsWithCSV)
      return
    }
    responseFormat = format
  }

  mutating func setStripNulls() {
    if responseFormat == .csv {
      reject(Self.stripNullsWithCSV)
      return
    }
    stripNulls = true
  }

  mutating func explain(analyze: Bool, verbose: Bool, settings: Bool, buffers: Bool, wal: Bool,
                        format: ExplainFormat) {
    var options: [String] = []
    if analyze { options.append("analyze") }
    if verbose { options.append("verbose") }
    if settings { options.append("settings") }
    if buffers { options.append("buffers") }
    if wal { options.append("wal") }
    explainFormat = format.rawValue
    explainOptions = options
  }

  mutating func setMaxAffected(_ value: Int) {
    guard value >= 0 else {
      reject("maxAffected() needs a count of 0 or more, but the count is \(value).")
      return
    }
    guard isUpdateOrDelete || isFunctionCall else {
      reject("maxAffected() works only with update(), delete(), and rpc(): PostgREST ignores it " +
        "for other requests, so it would not limit the rows that they change.")
      return
    }
    maxAffected = value
  }

  mutating func setTimeout(_ interval: TimeInterval) {
    guard interval.isFinite, interval > 0 else {
      reject("timeout() needs a positive number of seconds, but is \(interval).")
      return
    }
    timeout = interval
  }

  mutating func setHeader(name: String, value: String) {
    if let error = HTTPHeaders.validationError(name: name, value: value, source: "setHeader()") {
      reject(error)
      return
    }
    customHeaders.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    customHeaders.append(HTTPHeader(name: name, value: value))
  }

  // MARK: - The request

  /// The query parameters, in a fixed order: `select`, `columns`, `on_conflict`, the filters,
  /// `limit`, `offset`, and `order`.
  ///
  /// - Throws: An `INVALID_ARGUMENT` client error for a parameter whose name starts
  ///   with `$`, which the server drops: a filter on such a column would be lost without an error,
  ///   and an update or a delete could then change every row.
  func queryParameters() throws -> [Parameter] {
    var parameters: [Parameter] = []
    if let selectColumns { parameters.append(Parameter(name: "select", value: selectColumns)) }
    if let columns { parameters.append(Parameter(name: "columns", value: columns)) }
    if let onConflict { parameters.append(Parameter(name: "on_conflict", value: onConflict)) }
    parameters.append(contentsOf: filters)
    for limit in limits {
      parameters.append(Parameter(name: Self.scopedName("limit", limit.table),
                                  value: String(limit.value)))
    }
    for offset in offsets {
      parameters.append(Parameter(name: Self.scopedName("offset", offset.table),
                                  value: String(offset.value)))
    }
    // PostgREST reads only the first `order` parameter of a table, so the terms are joined.
    var orderTables: [String?] = []
    for order in orders where !orderTables.contains(order.table) {
      orderTables.append(order.table)
    }
    for table in orderTables {
      let terms = orders.filter { $0.table == table }.map(\.value)
      parameters.append(Parameter(name: Self.scopedName("order", table),
                                  value: terms.joined(separator: ",")))
    }
    if let parameter = parameters.first(where: { $0.name.hasPrefix("$") }) {
      throw FirebaseSQLError.invalidArgument(
        "The query parameter \"\(parameter.name)\" starts with \"$\", which the server ignores, " +
          "so the request would run without it."
      )
    }
    return parameters
  }

  /// The headers of the request, without the headers that the executor adds: the `Accept` and
  /// `Prefer` headers that the calls compute, and the headers of `setHeader(name:value:)`, which
  /// win over the computed ones, except `Prefer`, whose preferences are merged.
  func requestHeaders() -> HTTPHeaders {
    var headers = HTTPHeaders()
    if let accept = acceptHeader() {
      headers["Accept"] = accept
    }
    var customPreferences: [String] = []
    for header in customHeaders {
      if HTTPHeaders.isPrefer(header.name) {
        if !header.value.isEmpty {
          customPreferences.append(header.value)
        }
      } else {
        headers[header.name] = header.value
      }
    }
    // PostgREST uses the first value of each preference. The preferences that keep a write safe go
    // first, so that a custom `Prefer` can't turn them off, and the custom preferences go next, so
    // that they win over the other preferences of the SDK.
    let preferences = safetyPreferences() + customPreferences + otherPreferences()
    if !preferences.isEmpty {
      headers["Prefer"] = preferences.joined(separator: ",")
    }
    return headers
  }

  /// Checks the combinations of calls that wouldn't do what they say, which `execute()` rejects
  /// without sending the request.
  ///
  /// - Throws: An `INVALID_ARGUMENT` client error for:
  ///   - a filter of the table after an insert or an upsert, which PostgREST ignores in a `POST`
  ///     request, so it would write every row of the body;
  ///   - a filter of an embedded resource on an update or a delete, which PostgREST applies only
  ///     to the embedded rows of the response, so it wouldn't restrict the rows that change;
  ///   - `dryRun()` with `explain(analyze: true)` on a write, which runs the write without
  ///     reporting whether the server rolled it back.
  func validate() throws {
    if !isFunctionCall {
      if method == .post, let filter = filters.first(where: { !Self.isEmbedded($0.name) }) {
        throw FirebaseSQLError.invalidArgument(
          "The filter \"\(filter.name)\" can't follow insert() or upsert(): PostgREST ignores " +
            "the filters of the table in a POST request, so every row of the body would be " +
            "written. Only a filter of an embedded resource of select(), such as " +
            "\"items.done\", can follow them."
        )
      }
      if isUpdateOrDelete, let filter = filters.first(where: { Self.isEmbedded($0.name) }) {
        throw FirebaseSQLError.invalidArgument(
          "The filter \"\(filter.name)\" of an embedded resource doesn't restrict the rows that " +
            "an update() or a delete() changes: PostgREST applies it only to the embedded rows " +
            "of the response. Filter on the columns of the table instead."
        )
      }
    }
    if txRollback, !isRead, explainOptions.contains("analyze") {
      throw FirebaseSQLError.invalidArgument(
        "dryRun() can't be combined with explain(analyze: true) on a write: the server runs the " +
          "write to analyze it, and doesn't report whether it rolled it back, so the changes " +
          "could be committed. Use explain() without analyze to see the plan of a write."
      )
    }
  }

  /// Whether the query parameter `name` of a filter applies to an embedded resource, such as
  /// `cities.name` or `cities.or`: it has a period outside double quotes, before any JSON
  /// operator (`->`).
  static func isEmbedded(_ name: String) -> Bool {
    var isQuoted = false
    var previous: Character?
    for character in name {
      if character == "\"" {
        isQuoted.toggle()
      } else if !isQuoted {
        if character == "." {
          return true
        }
        if previous == "-", character == ">" {
          return false
        }
      }
      previous = character
    }
    return false
  }

  // MARK: - Private

  private static let stripNullsWithCSV =
    "stripNulls() cannot be combined with csv(): PostgREST strips nulls only from JSON."

  private static let arrayMediaType = "application/vnd.pgrst.array+json"
  private static let objectMediaType = "application/vnd.pgrst.object+json"

  private func acceptHeader() -> String? {
    let mediaType = responseMediaType()
    guard let explainFormat else { return mediaType }
    let options = explainOptions.isEmpty ? "" : "; options=\(explainOptions.joined(separator: "|"))"
    return "application/vnd.pgrst.plan+\(explainFormat); " +
      "for=\"\(mediaType ?? "application/json")\"\(options)"
  }

  private func responseMediaType() -> String? {
    // PostgREST strips nulls only for its own array and object media types.
    let arrayMediaType = stripNulls ? "\(Self.arrayMediaType);nulls=stripped" : nil
    let objectMediaType = stripNulls ? "\(Self.objectMediaType);nulls=stripped" : Self
      .objectMediaType
    switch responseFormat {
    case .standard:
      return arrayMediaType
    case .single:
      return objectMediaType
    case .maybeSingle:
      // A read asks for an array, which the SDK reduces to at most one row.
      return isRead ? arrayMediaType ?? "application/json" : objectMediaType
    case .csv:
      return "text/csv"
    case .geojson:
      return "application/geo+json"
    }
  }

  /// The preferences that keep a write safe: `tx=rollback` and `max-affected`, with
  /// `handling=strict`, so that a server that can't apply one rejects the request with `PGRST122`
  /// instead of running it.
  private func safetyPreferences() -> [String] {
    var preferences: [String] = []
    if txRollback { preferences.append("tx=rollback") }
    if txRollback || maxAffected != nil { preferences.append("handling=strict") }
    if let maxAffected { preferences.append("max-affected=\(maxAffected)") }
    return preferences
  }

  private func otherPreferences() -> [String] {
    var preferences: [String] = []
    if let returning { preferences.append("return=\(returning.rawValue)") }
    if let count { preferences.append("count=\(count.rawValue)") }
    if missingDefault { preferences.append("missing=default") }
    if let resolution { preferences.append("resolution=\(resolution)") }
    return preferences
  }

  /// Rejects a top-level limit on an update or a delete: PostgREST would apply it only to the rows
  /// that the response returns, and still change every row that the filters match.
  private mutating func checkLimitOfWrite(_ method: String, referencedTable: String?) -> Bool {
    guard referencedTable == nil, isUpdateOrDelete else { return true }
    reject("\(method) does not limit the rows that an update() or a delete() changes: every row " +
      "that the filters match would still change. Use maxAffected() to limit them, or pass a " +
      "referencedTable to limit the embedded rows that select() returns.")
    return false
  }

  private static func scopedName(_ name: String, _ table: String?) -> String {
    table.map { "\($0).\(name)" } ?? name
  }

  private static func replace<Value>(_ values: inout [Scoped<Value>], with value: Scoped<Value>) {
    if let index = values.firstIndex(where: { $0.table == value.table }) {
      values[index] = value
    } else {
      values.append(value)
    }
  }

  private static func isIdentifier(_ text: String) -> Bool {
    guard let first = text.unicodeScalars.first,
          first == "_" || (first.isASCII && CharacterSet.letters.contains(first)) else {
      return false
    }
    return text.unicodeScalars.allSatisfy {
      $0 == "_" || ($0.isASCII && CharacterSet.alphanumerics.contains($0))
    }
  }
}

/// The rows of the body of an insert or an upsert: one JSON object, or an array of objects.
struct JSONRows: Sendable {
  /// The keys of the objects of an array, in the order in which they first appear, for the
  /// `columns` parameter; `nil` for a single object.
  let columns: [String]?

  /// Checks that `body` is a JSON object or an array of objects.
  ///
  /// - Throws: An `INVALID_ARGUMENT` client error for another value, for example a
  ///   string, which PostgREST rejects.
  init(body: Data) throws {
    let json = try JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed])
    if json is [String: Any] {
      columns = nil
      return
    }
    guard let rows = json as? [Any], rows.allSatisfy({ $0 is [String: Any] }) else {
      let kind = json is [Any] ? "an array of other values" : "a single value"
      throw FirebaseSQLError.invalidArgument(
        "The data of an insert or an upsert must be an object or an array of objects, like a " +
          "struct or a dictionary, but is \(kind)."
      )
    }
    // A key that is missing from an object is inserted as `NULL`, or as the default value of the
    // column with `defaultToNull: false`. The keys are sorted, so that the request doesn't depend
    // on the order in which the encoder writes them.
    var names = Set<String>()
    for case let row as [String: Any] in rows {
      names.formUnion(row.keys)
    }
    columns = names.isEmpty ? nil : names.sorted()
  }
}
