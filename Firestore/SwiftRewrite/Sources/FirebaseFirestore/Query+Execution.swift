internal import FirestoreCore
internal import FirestoreTransport
import Foundation

// MARK: - Query Execution, Listeners & AsyncSequence

extension Query {
  func validateLimitToLastOrThrow() {
    if coreQuery.limitType == .last, coreQuery.orderBy.isEmpty {
      throwInvalidArgument(
        "limit(toLast:) queries require specifying at least one OrderBy() clause."
      )
    }
  }
}

public extension Query {
  /// Reads the documents matching this query asynchronously from `source`.
  @discardableResult
  func getDocuments(source: FirestoreSource = .default) async throws -> QuerySnapshot {
    if coreQuery.limitType == .last && coreQuery.orderBy.isEmpty {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "limit(toLast:) queries require specifying at least one OrderBy() clause."
      )
    }
    await firestore.drainPendingOperations()
    return try await getDocumentsDirect(source: source)
  }

  private func getDocumentsDirect(source: FirestoreSource) async throws -> QuerySnapshot {
    let engine = try firestore.ensureEngine()
    do {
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
      if box.isRemoved { return }
      do {
        let engine = try fs.ensureEngine()
        let token = try await engine.listen(
          to: core,
          includeMetadataChanges: includeMetadataChanges,
          source: listenSource
        ) { result in
          switch result {
          case let .failure(status):
            let mapped = FirestoreErrorMapper.map(status)
            fs.dispatchUserCallback {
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
        let mapped = FirestoreErrorMapper.map(error)
        fs.dispatchUserCallback {
          box.invokeIfActive {
            listenerBox.value(nil, mapped)
          }
        }
      }
    }
    return TokenListenerRegistration {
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
  var snapshots: QuerySnapshotsSequence {
    snapshots(includeMetadataChanges: false)
  }

  /// Returns an asynchronous sequence of query snapshots that attaches a listener lazily upon
  /// iteration.
  func snapshots(includeMetadataChanges: Bool) -> QuerySnapshotsSequence {
    QuerySnapshotsSequence(self, includeMetadataChanges: includeMetadataChanges)
  }

  /// An `AsyncSequence` that emits `QuerySnapshot` values whenever query results change.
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
