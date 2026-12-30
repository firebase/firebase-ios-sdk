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

/// Execution-time options controlling whether a read uses HTTP `HEAD` and whether PostgREST counts
/// the total matching rows.
///
/// ```swift
/// let count = try await sql.from("todos")
///   .select()
///   .eq("done", value: false)
///   .execute(options: FetchOptions(head: true, count: .exact))
///   .count
/// ```
public struct FetchOptions: Sendable, Hashable {
  /// When `true`, sends a `HEAD` request so the response body is omitted (valid on read requests).
  public let head: Bool

  /// The row-count algorithm sent in `Prefer: count=<option>`, or `nil` to skip counting.
  public let count: CountOption?

  /// Creates execution options.
  public init(head: Bool = false, count: CountOption? = nil) {
    self.head = head
    self.count = count
  }
}

/// The algorithm with which PostgREST counts the rows of a request, sent in the `Prefer` header,
/// for example `Prefer: count=exact`.
///
/// The total is in ``OperationResult/count``.
///
/// ```swift
/// let page: OperationResult<[Todo]> = try await sql.from("todos")
///   .select(count: .exact)
///   .range(from: 0, to: 19)
///   .execute()
/// let total = page.count // Every matching row, not only the first 20.
/// ```
public struct CountOption: Sendable, Hashable, CustomStringConvertible {
  /// Counts every matching row with `COUNT(*)`, which is exact but can be slow on large tables.
  public static let exact = CountOption(rawValue: "exact")

  /// Uses the row count that the PostgreSQL planner estimates, which is fast but approximate.
  public static let planned = CountOption(rawValue: "planned")

  /// Counts exactly up to a limit that the server sets, and uses the planner's estimate above it.
  public static let estimated = CountOption(rawValue: "estimated")

  /// The value that the SDK sends, for example `exact`.
  public let rawValue: String

  private init(rawValue: String) {
    self.rawValue = rawValue
  }

  public var description: String {
    rawValue
  }
}

/// What a write returns, sent in the `Prefer` header, for example `Prefer: return=representation`.
///
/// Without a value, PostgREST returns no rows for a write. Calling `select(_:)` after the write
/// returns the written rows, like ``representation``.
public struct ReturningOption: Sendable, Hashable, CustomStringConvertible {
  /// Returns no rows: `Prefer: return=minimal`.
  public static let minimal = ReturningOption(rawValue: "minimal")

  /// Returns the written rows: `Prefer: return=representation`.
  public static let representation = ReturningOption(rawValue: "representation")

  /// The value that the SDK sends, for example `minimal`.
  public let rawValue: String

  private init(rawValue: String) {
    self.rawValue = rawValue
  }

  public var description: String {
    rawValue
  }
}

/// How a full-text search parses its query: the PostgreSQL function that turns the query into a
/// `tsquery`.
public struct TextSearchType: Sendable, Hashable, CustomStringConvertible {
  /// `plainto_tsquery`: the words of the query, all required (`plfts`).
  public static let plain = TextSearchType(rawValue: "plfts")

  /// `phraseto_tsquery`: the words of the query, in order (`phfts`).
  public static let phrase = TextSearchType(rawValue: "phfts")

  /// `websearch_to_tsquery`: the syntax of web search engines, with quotes, `or`, and `-` (`wfts`).
  public static let websearch = TextSearchType(rawValue: "wfts")

  /// The PostgREST operator that the SDK sends, for example `plfts`.
  public let rawValue: String

  private init(rawValue: String) {
    self.rawValue = rawValue
  }

  public var description: String {
    rawValue
  }
}

/// The format of the query plan that `explain(...)` returns.
public struct ExplainFormat: Sendable, Hashable, CustomStringConvertible {
  /// The plan as text: `Accept: application/vnd.pgrst.plan+text`.
  public static let text = ExplainFormat(rawValue: "text")

  /// The plan as JSON: `Accept: application/vnd.pgrst.plan+json`.
  public static let json = ExplainFormat(rawValue: "json")

  /// The value that the SDK sends, for example `text`.
  public let rawValue: String

  private init(rawValue: String) {
    self.rawValue = rawValue
  }

  public var description: String {
    rawValue
  }
}

/// A PostgREST filter operator, for `filter(_:operator:value:)` and `not(_:operator:value:)`.
///
/// Each operator holds the name that PostgREST reads in the query string, for example `gte` in
/// `price=gte.10`. Later versions can add operators.
public struct FilterOperator: Sendable, Hashable, CustomStringConvertible {
  /// Equal to (`=`).
  public static let eq = FilterOperator(rawValue: "eq")
  /// Not equal to (`<>`).
  public static let neq = FilterOperator(rawValue: "neq")
  /// Greater than (`>`).
  public static let gt = FilterOperator(rawValue: "gt")
  /// Greater than or equal to (`>=`).
  public static let gte = FilterOperator(rawValue: "gte")
  /// Less than (`<`).
  public static let lt = FilterOperator(rawValue: "lt")
  /// Less than or equal to (`<=`).
  public static let lte = FilterOperator(rawValue: "lte")
  /// Matches a case-sensitive `LIKE` pattern.
  public static let like = FilterOperator(rawValue: "like")
  /// Matches a case-insensitive `ILIKE` pattern.
  public static let ilike = FilterOperator(rawValue: "ilike")
  /// Matches a case-sensitive POSIX regular expression (`~`).
  public static let match = FilterOperator(rawValue: "match")
  /// Matches a case-insensitive POSIX regular expression (`~*`).
  public static let imatch = FilterOperator(rawValue: "imatch")
  /// `IS`, for `null`, `true`, `false`, and `unknown`.
  public static let `is` = FilterOperator(rawValue: "is")
  /// `IS DISTINCT FROM`.
  public static let isdistinct = FilterOperator(rawValue: "isdistinct")
  /// One of a list of values (`IN`).
  public static let `in` = FilterOperator(rawValue: "in")
  /// Contains (`@>`), for arrays, ranges, and `jsonb`.
  public static let cs = FilterOperator(rawValue: "cs")
  /// Contained in (`<@`), for arrays, ranges, and `jsonb`.
  public static let cd = FilterOperator(rawValue: "cd")
  /// Strictly left of (`<<`), for ranges.
  public static let sl = FilterOperator(rawValue: "sl")
  /// Strictly right of (`>>`), for ranges.
  public static let sr = FilterOperator(rawValue: "sr")
  /// Does not extend to the right of (`&<`), for ranges.
  public static let nxr = FilterOperator(rawValue: "nxr")
  /// Does not extend to the left of (`&>`), for ranges.
  public static let nxl = FilterOperator(rawValue: "nxl")
  /// Adjacent to (`-|-`), for ranges.
  public static let adj = FilterOperator(rawValue: "adj")
  /// Overlaps (`&&`), for arrays and ranges.
  public static let ov = FilterOperator(rawValue: "ov")
  /// Full-text search with `to_tsquery`.
  public static let fts = FilterOperator(rawValue: "fts")
  /// Full-text search with `plainto_tsquery`.
  public static let plfts = FilterOperator(rawValue: "plfts")
  /// Full-text search with `phraseto_tsquery`.
  public static let phfts = FilterOperator(rawValue: "phfts")
  /// Full-text search with `websearch_to_tsquery`.
  public static let wfts = FilterOperator(rawValue: "wfts")

  /// The name of the operator in the query string, for example `gte`.
  public let rawValue: String

  private init(rawValue: String) {
    self.rawValue = rawValue
  }

  public var description: String {
    rawValue
  }
}

// MARK: - supabase-swift compatibility type aliases

/// Compatibility alias of ``FilterValue`` for migrating from `supabase-swift`.
public typealias PostgrestFilterValue = FilterValue

/// Compatibility alias of ``FilterOperator`` for migrating from `supabase-swift`.
public typealias PostgrestOperator = FilterOperator

/// Compatibility alias of ``ReturningOption`` for migrating from `supabase-swift`.
public typealias PostgrestReturningOptions = ReturningOption

/// Compatibility alias of ``QueryBuilder`` for migrating from `supabase-swift`.
public typealias PostgrestQueryBuilder = QueryBuilder

/// Compatibility alias of ``FilterBuilder`` for migrating from `supabase-swift`.
public typealias PostgrestFilterBuilder = FilterBuilder

/// Compatibility alias of ``TransformBuilder`` for migrating from `supabase-swift`.
public typealias PostgrestTransformBuilder = TransformBuilder

/// Compatibility alias of ``OperationResult`` for migrating from `supabase-swift`.
public typealias PostgrestResponse<T> = OperationResult<T>
