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

/// Represents an aggregation that can be performed by Firestore (`count`, `sum`, or `average`).
@objc(FIRAggregateField)
public final class AggregateField: NSObject, @unchecked Sendable {
  enum Kind: Hashable, Sendable {
    case count
    case sum(FirestoreCore.FieldPath)
    case average(FirestoreCore.FieldPath)
  }

  let kind: Kind

  init(_ kind: Kind) {
    self.kind = kind
    super.init()
  }

  /// Creates an `AggregateField` that counts the number of documents in the query result set.
  @objc(aggregateFieldForCount)
  public class func count() -> AggregateField {
    AggregateField(.count)
  }

  /// Creates an `AggregateField` that calculates the sum of the given dot-separated field path.
  @objc(aggregateFieldForSumOfField:)
  public class func sum(_ field: String) -> AggregateField {
    let fp: FirestoreCore.FieldPath
    do {
      fp = try UserDataConverter.parseDottedFieldPath(field)
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    return AggregateField(.sum(fp))
  }

  /// Creates an `AggregateField` that calculates the sum of the given `FieldPath`.
  @objc(aggregateFieldForSumOfFieldPath:)
  public class func sum(_ fieldPath: FieldPath) -> AggregateField {
    AggregateField(.sum(fieldPath.corePath))
  }

  /// Creates an `AggregateField` that calculates the average of the given dot-separated field path.
  @objc(aggregateFieldForAverageOfField:)
  public class func average(_ field: String) -> AggregateField {
    let fp: FirestoreCore.FieldPath
    do {
      fp = try UserDataConverter.parseDottedFieldPath(field)
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    return AggregateField(.average(fp))
  }

  /// Creates an `AggregateField` that calculates the average of the given `FieldPath`.
  @objc(aggregateFieldForAverageOfFieldPath:)
  public class func average(_ fieldPath: FieldPath) -> AggregateField {
    AggregateField(.average(fieldPath.corePath))
  }

  var displayLabel: String {
    switch kind {
    case .count:
      return "count()"
    case let .sum(fp):
      return "sum(\(fp.serverFormatString))"
    case let .average(fp):
      return "avg(\(fp.serverFormatString))"
    }
  }

  func toCoreField(alias: String) -> FirestoreCore.AggregateField {
    switch kind {
    case .count:
      return .count(alias: alias)
    case let .sum(fp):
      return .sum(field: fp, alias: alias)
    case let .average(fp):
      return .average(field: fp, alias: alias)
    }
  }

  /// Returns whether `object` is an `AggregateField` specifying the same aggregation.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? AggregateField else { return false }
    return kind == other.kind
  }

  /// A hash value representing this aggregation kind and field path.
  override public var hash: Int {
    kind.hashValue
  }
}

// SAFETY: Immutable `query` and `aggregateFields`; network execution delegates to the
// actor-isolated `FirestoreEngine`.
