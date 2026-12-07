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

#if canImport(SwiftUI) && canImport(FirebaseCore)
  /// Query predicates that can be used to filter, order, and limit results fetched by
  /// `FirestoreQuery`.
  public enum QueryPredicate {
    /// Matches documents where `field` equals `value`.
    case isEqualTo(_ field: String, _ value: Any)

    /// Matches documents where `field` equals any value in `values`.
    case isIn(_ field: String, _ values: [Any])

    /// Matches documents where `field` does not equal any value in `values`.
    case isNotIn(_ field: String, _ values: [Any])

    /// Matches documents where array `field` contains `value`.
    case arrayContains(_ field: String, _ value: Any)

    /// Matches documents where array `field` contains any value in `values`.
    case arrayContainsAny(_ field: String, _ values: [Any])

    /// Matches documents where `field` is less than `value`.
    case isLessThan(_ field: String, _ value: Any)

    /// Matches documents where `field` is greater than `value`.
    case isGreaterThan(_ field: String, _ value: Any)

    /// Matches documents where `field` is less than or equal to `value`.
    case isLessThanOrEqualTo(_ field: String, _ value: Any)

    /// Matches documents where `field` is greater than or equal to `value`.
    case isGreaterThanOrEqualTo(_ field: String, _ value: Any)

    /// Orders query results by `field`, ascending (`false`) or descending (`true`).
    case orderBy(_ field: String, _ value: Bool)

    /// Limits query results to the first `value` matching documents.
    case limitTo(_ value: Int)

    /// Limits query results to the last `value` matching documents.
    case limitToLast(_ value: Int)

    // MARK: Factory Methods

    /// Creates a predicate matching documents where `field` is equal to `value`.
    public static func whereField(_ field: String, isEqualTo value: Any) -> QueryPredicate {
      .isEqualTo(field, value)
    }

    /// Creates a predicate matching documents where `field` equals any element in `values`.
    public static func whereField(_ field: String, isIn values: [Any]) -> QueryPredicate {
      .isIn(field, values)
    }

    /// Creates a predicate matching documents where `field` does not equal any element in `values`.
    public static func whereField(_ field: String, isNotIn values: [Any]) -> QueryPredicate {
      .isNotIn(field, values)
    }

    /// Creates a predicate matching documents where array `field` contains `value`.
    public static func whereField(_ field: String, arrayContains value: Any) -> QueryPredicate {
      .arrayContains(field, value)
    }

    /// Creates a predicate matching documents where array `field` contains any element in `values`.
    public static func whereField(_ field: String,
                                  arrayContainsAny values: [Any]) -> QueryPredicate {
      .arrayContainsAny(field, values)
    }

    /// Creates a predicate matching documents where `field` is less than `value`.
    public static func whereField(_ field: String, isLessThan value: Any) -> QueryPredicate {
      .isLessThan(field, value)
    }

    /// Creates a predicate matching documents where `field` is greater than `value`.
    public static func whereField(_ field: String, isGreaterThan value: Any) -> QueryPredicate {
      .isGreaterThan(field, value)
    }

    /// Creates a predicate matching documents where `field` is less than or equal to `value`.
    public static func whereField(_ field: String,
                                  isLessThanOrEqualTo value: Any) -> QueryPredicate {
      .isLessThanOrEqualTo(field, value)
    }

    /// Creates a predicate matching documents where `field` is greater than or equal to `value`.
    public static func whereField(_ field: String,
                                  isGreaterThanOrEqualTo value: Any) -> QueryPredicate {
      .isGreaterThanOrEqualTo(field, value)
    }

    /// Creates a predicate ordering results by `field` in ascending or descending order.
    public static func order(by field: String, descending value: Bool = false) -> QueryPredicate {
      .orderBy(field, value)
    }

    /// Creates a predicate limiting results to the first `value` matching documents.
    public static func limit(to value: Int) -> QueryPredicate {
      .limitTo(value)
    }

    /// Creates a predicate limiting results to the last `value` matching documents.
    public static func limit(toLast value: Int) -> QueryPredicate {
      .limitToLast(value)
    }

    // MARK: Alternate Naming

    /// Creates a predicate matching documents where `name` is equal to `value`.
    public static func `where`(_ name: String, isEqualTo value: Any) -> QueryPredicate {
      .isEqualTo(name, value)
    }

    /// Creates a predicate matching documents where `name` equals any element in `values`.
    public static func `where`(_ name: String, isIn values: [Any]) -> QueryPredicate {
      .isIn(name, values)
    }

    /// Creates a predicate matching documents where `name` does not equal any element in `values`.
    public static func `where`(_ name: String, isNotIn values: [Any]) -> QueryPredicate {
      .isNotIn(name, values)
    }

    /// Creates a predicate matching documents where array `name` contains `value`.
    public static func `where`(field name: String, arrayContains value: Any) -> QueryPredicate {
      .arrayContains(name, value)
    }

    /// Creates a predicate matching documents where array `name` contains any element in `values`.
    public static func `where`(_ name: String,
                               arrayContainsAny values: [Any]) -> QueryPredicate {
      .arrayContainsAny(name, values)
    }

    /// Creates a predicate matching documents where `name` is less than `value`.
    public static func `where`(_ name: String, isLessThan value: Any) -> QueryPredicate {
      .isLessThan(name, value)
    }

    /// Creates a predicate matching documents where `name` is greater than `value`.
    public static func `where`(_ name: String, isGreaterThan value: Any) -> QueryPredicate {
      .isGreaterThan(name, value)
    }

    /// Creates a predicate matching documents where `name` is less than or equal to `value`.
    public static func `where`(_ name: String,
                               isLessThanOrEqualTo value: Any) -> QueryPredicate {
      .isLessThanOrEqualTo(name, value)
    }

    /// Creates a predicate matching documents where `name` is greater than or equal to `value`.
    public static func `where`(_ name: String,
                               isGreaterThanOrEqualTo value: Any) -> QueryPredicate {
      .isGreaterThanOrEqualTo(name, value)
    }
  }
#endif
