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

internal import FirestoreCore
import Foundation

/// The results of executing an `AggregateQuery`.
// SAFETY: Immutable `query` and `results` map populated at initialization.
@objc(FIRAggregateQuerySnapshot)
public final class AggregateQuerySnapshot: NSObject, @unchecked Sendable {
  /// The `AggregateQuery` that produced this snapshot.
  @objc public let query: AggregateQuery
  private let coreSnapshot: FirestoreCore.AggregateQuerySnapshot
  private let aliasByKind: [AggregateField.Kind: String]

  init(query: AggregateQuery,
       coreSnapshot: FirestoreCore.AggregateQuerySnapshot,
       aliasByKind: [AggregateField.Kind: String]) {
    self.query = query
    self.coreSnapshot = coreSnapshot
    self.aliasByKind = aliasByKind
    super.init()
  }

  /// The number of documents in the result set of the underlying query.
  @objc public var count: NSNumber {
    guard let alias = aliasByKind[.count] else {
      throwInvalidArgument("'count()' was not requested in the aggregation query.")
    }
    if case let .integer(n) = coreSnapshot.results[alias] {
      return NSNumber(value: n)
    }
    return NSNumber(value: 0)
  }

  /// Returns the aggregated value for `aggregateField`.
  @objc(valueForAggregateField:)
  public func get(_ aggregateField: AggregateField) -> Any {
    guard let alias = aliasByKind[aggregateField.kind] else {
      throwInvalidArgument(
        "'\(aggregateField.displayLabel)' was not requested in the aggregation query."
      )
    }
    guard let raw = coreSnapshot.results[alias] else {
      return NSNull()
    }
    return UserDataConverter.toSwiftValue(raw, firestore: query.query.firestore)
  }

  /// Returns the aggregated value for `aggregateField`.
  public func value(forField aggregateField: AggregateField) -> Any {
    get(aggregateField)
  }

  /// Returns whether `object` is an `AggregateQuerySnapshot` with equal query and results.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? AggregateQuerySnapshot else { return false }
    return query.isEqual(other.query) && coreSnapshot == other.coreSnapshot
  }

  /// A hash value derived from the query and aggregated values.
  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(query.hash)
    for key in coreSnapshot.results.keys.sorted() {
      hasher.combine(key)
      hasher.combine(String(describing: coreSnapshot.results[key]))
    }
    return hasher.finalize()
  }
}

// MARK: - LoadBundleTaskProgress & LoadBundleTask
