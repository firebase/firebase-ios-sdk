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
internal import FirestoreTransport
import Foundation

// MARK: - Query Execution, Listeners & AsyncSequence

extension Query {
  func validateLimitToLastOrThrow() {
    if coreQuery.limit != nil, coreQuery.limitType == .last, coreQuery.orderBy.isEmpty {
      throwInvalidArgument(
        "limit(toLast:) queries require specifying at least one OrderBy() clause."
      )
    }
  }

  func getDocumentsDirect(source: FirestoreSource) async throws -> QuerySnapshot {
    do {
      let engine = try firestore.ensureEngine()
      let viewSnap = try await engine.getDocuments(query: coreQuery, source: source.coreSource)
      return QuerySnapshot(
        firestore: firestore,
        query: self,
        snapshot: viewSnap,
        excludesMetadataChanges: false
      )
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }
}

public extension Query {
  /// Objective-C bridge for `getDocuments(completion:)` using the default source.
  @available(swift, obsoleted: 1.0)
  @objc(getDocumentsWithCompletion:)
  func _objcGetDocuments(completion: @escaping (QuerySnapshot?, Error?) -> Void) {
    getDocuments(source: .default, completion: completion)
  }

  /// Attaches a listener for `QuerySnapshot` events.
  @discardableResult
  @objc(addSnapshotListener:)
  dynamic func addSnapshotListener(_ listener: @escaping (QuerySnapshot?, Error?) -> Void)
    -> any ListenerRegistration {
    addSnapshotListener(includeMetadataChanges: false, listener: listener)
  }

  /// Attaches a listener for `QuerySnapshot` events, optionally including metadata-only changes.
  @discardableResult
  @objc(addSnapshotListenerWithIncludeMetadataChanges:listener:)
  dynamic func addSnapshotListener(includeMetadataChanges: Bool,
                                   listener: @escaping (QuerySnapshot?, Error?) -> Void)
    -> any ListenerRegistration {
    addSnapshotListener(
      options: SnapshotListenOptions(
        includeMetadataChanges: includeMetadataChanges,
        source: .default
      ),
      listener: listener
    )
  }

  /// Attaches a listener for `QuerySnapshot` events configured with `options`.
  @discardableResult
  @objc(addSnapshotListenerWithOptions:listener:)
  dynamic func addSnapshotListener(options: SnapshotListenOptions,
                                   listener: @escaping (QuerySnapshot?, Error?) -> Void)
    -> any ListenerRegistration {
    validateLimitToLastOrThrow()
    firestore.verifyNotTerminated()
    let fs = firestore
    let q = self
    let core = coreQuery
    let box = ListenerTokenBox()
    let listenerBox = UncheckedSendableBox(value: listener)
    let includeMetadataChanges = options.includeMetadataChanges
    let listenSource = options.source.coreSource
    fs.enqueueOperation {
      if box.isRemoved || fs.isTerminated { return }
      do {
        let engine = try fs.ensureEngine()
        let token = try await engine.listen(
          to: core,
          includeMetadataChanges: includeMetadataChanges,
          source: listenSource
        ) { result in
          if fs.isTerminated { return }
          switch result {
          case let .failure(status):
            let mapped = FirestoreErrorMapper.map(status)
            fs.dispatchUserCallback {
              if fs.isTerminated { return }
              box.invokeIfActive {
                listenerBox.value(nil, mapped)
              }
            }
          case let .success(viewSnap):
            let snap = QuerySnapshot(
              firestore: fs,
              query: q,
              snapshot: viewSnap,
              excludesMetadataChanges: !includeMetadataChanges
            )
            fs.dispatchUserCallback {
              if fs.isTerminated { return }
              box.invokeIfActive {
                listenerBox.value(snap, nil)
              }
            }
          }
        }
        if box.setTokenOrAlreadyRemoved(token) {
          try? await engine.unlisten(token: token)
        }
      } catch {
        if fs.isTerminated { return }
        let mapped = FirestoreErrorMapper.map(error)
        fs.dispatchUserCallback {
          if fs.isTerminated { return }
          box.invokeIfActive {
            listenerBox.value(nil, mapped)
          }
        }
      }
    }
    return TokenListenerRegistration(box: box) {
      let maybeToken = box.markRemoved()
      if let token = maybeToken {
        fs.enqueueOperation {
          if let engine = fs.existingEngineIfActive() {
            try? await engine.unlisten(token: token)
          }
        }
      }
    }
  }

  /// An asynchronous sequence of query snapshots that attaches a listener lazily upon iteration.
  // TODO: Lower this availability floor to iOS 15 / macOS 11 once alignment with the legacy
  // C++/Swift SDK availability constraint is revisited separately.
  @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
  var snapshots: QuerySnapshotsSequence {
    snapshots(includeMetadataChanges: false)
  }

  /// Returns an asynchronous sequence of query snapshots that attaches a listener lazily upon
  /// iteration.
  // TODO: Lower this availability floor to iOS 15 / macOS 11 once alignment with the legacy
  // C++/Swift SDK availability constraint is revisited separately.
  @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
  func snapshots(includeMetadataChanges: Bool) -> QuerySnapshotsSequence {
    QuerySnapshotsSequence(self, includeMetadataChanges: includeMetadataChanges)
  }

  /// An `AsyncSequence` that emits `QuerySnapshot` values whenever query results change.
  @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
  struct QuerySnapshotsSequence: AsyncSequence, Sendable {
    /// The snapshot element type produced by this sequence.
    public typealias Element = QuerySnapshot
    /// The iterator type produced by this sequence.
    public typealias AsyncIterator = Iterator

    let query: Query
    let includeMetadataChanges: Bool

    /// Creates a lazy sequence for monitoring snapshots of `query`.
    public init(_ query: Query, includeMetadataChanges: Bool) {
      self.query = query
      self.includeMetadataChanges = includeMetadataChanges
    }

    /// Creates and returns an iterator that attaches the underlying snapshot listener.
    public func makeAsyncIterator() -> Iterator {
      Iterator(query: query, includeMetadataChanges: includeMetadataChanges)
    }

    /// The asynchronous iterator for `QuerySnapshotsSequence`.
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    public struct Iterator: AsyncIteratorProtocol {
      /// The snapshot element type produced by this iterator.
      public typealias Element = QuerySnapshot
      let stream: AsyncThrowingStream<QuerySnapshot, Error>
      var streamIterator: AsyncThrowingStream<QuerySnapshot, Error>.Iterator

      init(query: Query, includeMetadataChanges: Bool) {
        stream = AsyncThrowingStream { continuation in
          let listener = query.addSnapshotListener(
            includeMetadataChanges: includeMetadataChanges
          ) { snapshot, error in
            if let error {
              continuation.finish(throwing: error)
            } else if let snapshot {
              continuation.yield(snapshot)
            }
          }
          let regBox = UncheckedSendableBox<any ListenerRegistration>(value: listener)
          continuation.onTermination = { @Sendable _ in
            regBox.value.remove()
          }
        }
        streamIterator = stream.makeAsyncIterator()
      }

      /// Produces the next `QuerySnapshot` in the sequence, or `nil` when terminated.
      public mutating func next() async throws -> Element? {
        try await streamIterator.next()
      }
    }
  }
}

@available(*, unavailable)
extension Query.QuerySnapshotsSequence.Iterator: Sendable {}
