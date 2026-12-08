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

// Cross-SDK provenance:
//   C++:     Firestore/core/src/model/aggregate_field.{h,cc}
//   Android: firebase-firestore/.../AggregateField.java
//   Web:     packages/firestore/src/core/aggregate.ts

import Foundation

/// Aggregation field specification for `RunAggregationQuery` (`count`, `sum`, `avg`).
public enum AggregateField: Sendable, Equatable, Hashable {
  case count(alias: String, upTo: Int64? = nil)
  case sum(field: FieldPath, alias: String)
  case average(field: FieldPath, alias: String)

  public var alias: String {
    switch self {
    case let .count(a, _), let .sum(_, a), let .average(_, a): return a
    }
  }
}

/// Result of `FirestoreClient.runAggregationQuery`.
public struct AggregateQuerySnapshot: Sendable, Equatable {
  public let query: Query
  public let results: [String: FirestoreValue]

  public init(query: Query, results: [String: FirestoreValue]) {
    self.query = query
    self.results = results
  }
}
