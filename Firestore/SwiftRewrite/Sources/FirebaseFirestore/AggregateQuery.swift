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

/// A query that calculates aggregations over an underlying Firestore `Query`.
@objc(FIRAggregateQuery)
public final class AggregateQuery: NSObject, @unchecked Sendable {
  /// The underlying `Query` whose aggregations are calculated by this object.
  @objc public let query: Query
  let aggregateFields: [AggregateField]

  init(query: Query, aggregateFields: [AggregateField]) {
    self.query = query
    self.aggregateFields = aggregateFields
    super.init()
  }

  /// Executes this aggregate query asynchronously against `source`.
  public func getAggregation(source: AggregateSource) async throws -> AggregateQuerySnapshot {
    await query.firestore.drainPendingOperations()
    return try await runAggregationDirect(source: source)
  }

  func aggregation(source: AggregateSource = .server) async throws
    -> AggregateQuerySnapshot {
    try await getAggregation(source: source)
  }

  private func runAggregationDirect(source: AggregateSource) async throws
    -> AggregateQuerySnapshot {
    _ = source
    do {
      let engine = try query.firestore.ensureEngine()
      var coreFields: [FirestoreCore.AggregateField] = []
      var aliasByKind: [AggregateField.Kind: String] = [:]
      for field in aggregateFields {
        if aliasByKind[field.kind] != nil { continue }
        let alias = "field_\(coreFields.count)"
        aliasByKind[field.kind] = alias
        coreFields.append(field.toCoreField(alias: alias))
      }
      let coreSnap = try await engine.runAggregationQuery(
        query.coreQuery,
        aggregates: coreFields
      )
      return AggregateQuerySnapshot(
        query: self,
        coreSnapshot: coreSnap,
        aliasByKind: aliasByKind
      )
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  /// Executes this aggregate query and passes the result or error to `completion`.
  @objc(aggregationWithSource:completion:)
  public func getAggregation(source: AggregateSource,
                             completion: @escaping (AggregateQuerySnapshot?, Error?) -> Void) {
    query.firestore.verifyNotTerminated()
    let selfRef = self
    let fs = query.firestore
    let completionBox = UncheckedSendableBox(value: completion)
    // Serialize initiation on `operationQueue` so disableNetwork -> getAggregation -> enableNetwork
    // observes the offline state in FIFO order, then run the network RPC off-queue so a stalled
    // server never blocks subsequent local reads or writes.
    fs.enqueueOperation {
      do {
        let engine = try fs.ensureEngine()
        if await !engine.isNetworkEnabled {
          let err = FirestoreErrorCode.unavailable.makeNSError(
            description: "Failed to get aggregate query result because the client is offline."
          )
          fs.dispatchUserCallback {
            completionBox.value(nil, err)
          }
          return
        }
        Task {
          do {
            let snap = try await selfRef.runAggregationDirect(source: source)
            fs.dispatchUserCallback {
              completionBox.value(snap, nil)
            }
          } catch {
            if fs.isTerminated { return }
            let mapped = FirestoreErrorMapper.map(error)
            fs.dispatchUserCallback {
              completionBox.value(nil, mapped)
            }
          }
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        fs.dispatchUserCallback {
          completionBox.value(nil, mapped)
        }
      }
    }
  }

  /// Returns whether `object` is an `AggregateQuery` with equal underlying query and fields.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? AggregateQuery else { return false }
    return query.isEqual(other.query) && aggregateFields == other.aggregateFields
  }

  /// A hash value derived from the underlying query and requested aggregate fields.
  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(query.hash)
    for field in aggregateFields {
      hasher.combine(field.kind)
    }
    return hasher.finalize()
  }
}
