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
//   C++:     Firestore/core/src/core/firestore_client.{h,cc} (GetDocumentFromLocalCache,
//            GetDocumentFromRemote, GetDocumentsFromLocalCache, GetDocumentsFromRemote)
//   Android: firebase-firestore/.../core/FirestoreClient.java
//   Web:     packages/firestore/src/api/database.ts (getDoc, getDocs)
// Swift divergence: one-shot document and query reads run as an extension on actor
// `FirestoreClient`,
// offering both `async throws` entry points and FIFO callback-initiation entry points
// (`startGet*`).

import FirestoreTransport
import Foundation

extension FirestoreClient {
  // MARK: - One-Shot Document & Query Reads (Default / Server / Cache)

  public func getDocument(key: DocumentKey,
                          source: GetSource = .default) async throws -> (
    document: MutableDocument,
    isFromCache: Bool,
    hasPendingWrites: Bool
  ) {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    if source == .cache || (source == .default && !remoteStore.networkEnabled) {
      return try readLocalOneShotDocument(key: key, source: source)
    }
    if source == .server, !remoteStore.networkEnabled {
      throw GRPCStatus(
        code: .unavailable,
        message: "Failed to get document from server because the client is offline."
      )
    }
    let snap = try await getOneShotSnapshot(
      query: Query(path: key.path),
      source: source,
      isDocumentQuery: true
    )
    return try resolveOneShotDocument(key: key, snap: snap)
  }

  public func startGetDocument(
    key: DocumentKey,
    source: GetSource = .default,
    completion: @escaping @Sendable (Result<
      (document: MutableDocument, isFromCache: Bool, hasPendingWrites: Bool),
      any Error
    >) -> Void
  ) async {
    guard !isTerminated else {
      completion(.failure(EngineError.failedPrecondition("Engine terminated")))
      return
    }
    if source == .cache || (source == .default && !remoteStore.networkEnabled) {
      do {
        try completion(.success(readLocalOneShotDocument(key: key, source: source)))
      } catch {
        completion(.failure(error))
      }
      return
    }
    if source == .server, !remoteStore.networkEnabled {
      completion(.failure(GRPCStatus(
        code: .unavailable,
        message: "Failed to get document from server because the client is offline."
      )))
      return
    }
    await startOneShotSnapshot(
      query: Query(path: key.path),
      source: source,
      isDocumentQuery: true
    ) { [weak self] result in
      switch result {
      case let .failure(error):
        completion(.failure(error))
      case let .success(snap):
        if let found = snap.documents.first(where: { $0.key == key }) {
          completion(.success((found, snap.isFromCache, snap.mutatedKeys.contains(key))))
        } else if snap.isFromCache {
          Task { [weak self] in
            guard let self else {
              completion(.failure(EngineError.failedPrecondition("Engine terminated")))
              return
            }
            let resolved = await self.resolveCachedMissingDocument(key: key)
            completion(resolved)
          }
        } else {
          completion(.success((
            MutableDocument(key: key, state: .noDocument, version: .zero),
            false,
            false
          )))
        }
      }
    }
  }

  private func readLocalOneShotDocument(key: DocumentKey,
                                        source: GetSource) throws -> (
    document: MutableDocument,
    isFromCache: Bool,
    hasPendingWrites: Bool
  ) {
    let doc = try localStore.localDocuments.getDocument(key)
    if source == .cache {
      if doc.state == .invalid || doc.state == .unknownDocument {
        throw GRPCStatus(
          code: .unavailable,
          message:
          "Failed to get document from cache. (However, this document may exist on the server. Run again without setting 'source' to 'cache' to attempt to retrieve the document from the server.)"
        )
      }
      return (doc, true, doc.isFoundDocument && doc.hasLocalMutations)
    }
    // TODO: (b/112267729) Align strictly with legacy C++ `DocumentReference::GetDocument` and
    // Android/Web SDKs, which fail offline `source: .default` reads with `UNAVAILABLE` whenever
    // the cached document does not exist (including cached `.noDocument` tombstones and locally
    // deleted documents). Revisit this legacy constraint once cross-SDK semantics change.
    if doc.state != .found {
      throw GRPCStatus(
        code: .unavailable,
        message: "Failed to get document because the client is offline."
      )
    }
    return (doc, true, doc.hasLocalMutations)
  }

  private func resolveOneShotDocument(key: DocumentKey,
                                      snap: ViewSnapshot) throws -> (
    document: MutableDocument,
    isFromCache: Bool,
    hasPendingWrites: Bool
  ) {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("Engine terminated")
    }
    if let found = snap.documents.first(where: { $0.key == key }) {
      return (found, snap.isFromCache, snap.mutatedKeys.contains(key))
    }
    if snap.isFromCache {
      // TODO: (b/112267729) Match legacy C++ `DocumentReference::GetDocument` by failing offline
      // `source: .default` reads with `UNAVAILABLE` whenever a cached snapshot has no document,
      // even when a `.noDocument` tombstone exists locally.
      throw GRPCStatus(
        code: .unavailable,
        message: "Failed to get document because the client is offline."
      )
    }
    return (MutableDocument(key: key, state: .noDocument, version: .zero), false, false)
  }

  private func resolveCachedMissingDocument(key: DocumentKey) -> Result<(
    document: MutableDocument,
    isFromCache: Bool,
    hasPendingWrites: Bool
  ), any Error> {
    guard !isTerminated else {
      return .failure(EngineError.failedPrecondition("Engine terminated"))
    }
    // TODO: (b/112267729) Match legacy C++ `DocumentReference::GetDocument` by failing offline
    // `source: .default` reads with `UNAVAILABLE` when a cached document is missing or deleted.
    return .failure(GRPCStatus(
      code: .unavailable,
      message: "Failed to get document because the client is offline."
    ))
  }

  public func getDocuments(query: Query,
                           source: GetSource = .default) async throws -> ViewSnapshot {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    if source == .cache || (source == .default && !remoteStore.networkEnabled) {
      return try readLocalOneShotDocuments(query: query)
    }
    if source == .server && !remoteStore.networkEnabled {
      throw GRPCStatus(
        code: .unavailable,
        message: "Failed to get documents from server because the client is offline."
      )
    }
    let snap = try await getOneShotSnapshot(
      query: query,
      source: source,
      isDocumentQuery: false
    )
    return Self.wrapOneShotQuerySnapshot(snap)
  }

  public func startGetDocuments(
    query: Query,
    source: GetSource = .default,
    completion: @escaping @Sendable (Result<ViewSnapshot, any Error>) -> Void
  ) async {
    guard !isTerminated else {
      completion(.failure(EngineError.failedPrecondition("Engine terminated")))
      return
    }
    if source == .cache || (source == .default && !remoteStore.networkEnabled) {
      do {
        try completion(.success(readLocalOneShotDocuments(query: query)))
      } catch {
        completion(.failure(error))
      }
      return
    }
    if source == .server, !remoteStore.networkEnabled {
      completion(.failure(GRPCStatus(
        code: .unavailable,
        message: "Failed to get documents from server because the client is offline."
      )))
      return
    }
    await startOneShotSnapshot(query: query, source: source, isDocumentQuery: false) { result in
      completion(result.map(Self.wrapOneShotQuerySnapshot))
    }
  }

  private func readLocalOneShotDocuments(query: Query) throws -> ViewSnapshot {
    let activeTD = activeTargetData(for: query.toTarget())
    let docs = try localStore.executeQuery(
      query,
      usePreviousResults: true,
      activeTargetData: activeTD
    )
    var mutated: Set<DocumentKey> = []
    for doc in docs where doc.hasLocalMutations {
      mutated.insert(doc.key)
    }
    return ViewSnapshot(
      query: query,
      documents: docs,
      documentChanges: [],
      isFromCache: true,
      hasPendingWrites: !mutated.isEmpty,
      syncStateChanged: true,
      hasCachedResults: !docs.isEmpty,
      mutatedKeys: mutated,
      synthesizeInitialAddedChanges: true
    )
  }

  private static func wrapOneShotQuerySnapshot(_ snap: ViewSnapshot) -> ViewSnapshot {
    ViewSnapshot(
      query: snap.query,
      documents: snap.documents,
      documentChanges: [],
      isFromCache: snap.isFromCache,
      hasPendingWrites: snap.hasPendingWrites,
      syncStateChanged: true,
      hasCachedResults: snap.hasCachedResults,
      mutatedKeys: snap.mutatedKeys,
      synthesizeInitialAddedChanges: true
    )
  }

  private func getOneShotSnapshot(query: Query,
                                  source: GetSource,
                                  isDocumentQuery: Bool) async throws -> ViewSnapshot {
    try Task.checkCancellation()
    let readID = syncEngine.nextListenerToken
    syncEngine.nextListenerToken += 1
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        if isTerminated {
          cont.resume(throwing: EngineError.failedPrecondition("Engine terminated"))
          return
        }
        if Task.isCancelled {
          cont.resume(throwing: CancellationError())
          return
        }
        syncEngine.oneShotPendingMeta[readID] = SyncEngine.OneShotPendingMeta(
          source: source,
          isDocumentQuery: isDocumentQuery
        )
        syncEngine.oneShotPendingCallbacks[readID] = { result in
          cont.resume(with: result)
        }
        Task {
          await self.runPendingOneShotSnapshot(
            readID: readID,
            query: query,
            source: source,
            isDocumentQuery: isDocumentQuery
          )
        }
      }
    } onCancel: {
      Task {
        await self.cancelOneShotSnapshot(readID: readID)
      }
    }
  }

  private func startOneShotSnapshot(
    query: Query,
    source: GetSource,
    isDocumentQuery: Bool,
    onComplete: @escaping @Sendable (Result<ViewSnapshot, any Error>) -> Void
  ) async {
    let readID = syncEngine.nextListenerToken
    syncEngine.nextListenerToken += 1
    syncEngine.oneShotPendingMeta[readID] = SyncEngine.OneShotPendingMeta(
      source: source,
      isDocumentQuery: isDocumentQuery
    )
    syncEngine.oneShotPendingCallbacks[readID] = onComplete
    await runPendingOneShotSnapshot(
      readID: readID,
      query: query,
      source: source,
      isDocumentQuery: isDocumentQuery
    )
  }

  private func runPendingOneShotSnapshot(
    readID: Int32,
    query: Query,
    source: GetSource,
    isDocumentQuery: Bool
  ) async {
    guard syncEngine.oneShotPendingMeta[readID] != nil else { return }
    // INVARIANT: `listenInternal(...)` may suspend across Watch stream setup and fire
    // `handleOneShotSnapshot` before returning; `earlyOneShotResults` captures any resolution
    // that arrives before `oneShotReads` is registered.
    let token: Int32
    do {
      token = try await listenInternal(
        to: query,
        includeMetadataChanges: true,
        source: .default,
        waitForSyncWhenOnline: true
      ) { [weak self] result in
        Task {
          await self?.handleOneShotSnapshot(readID: readID, result: result)
        }
      }
    } catch {
      syncEngine.oneShotPendingMeta.removeValue(forKey: readID)
      syncEngine.earlyOneShotResults.removeValue(forKey: readID)
      if let callback = syncEngine.oneShotPendingCallbacks.removeValue(forKey: readID) {
        callback(.failure(error))
      }
      return
    }

    guard let callback = syncEngine.oneShotPendingCallbacks.removeValue(forKey: readID) else {
      // Cancelled or terminated while `listenInternal` was suspended.
      syncEngine.oneShotPendingMeta.removeValue(forKey: readID)
      syncEngine.earlyOneShotResults.removeValue(forKey: readID)
      let work = detachOneShotListenerLocally(token: token)
      Task { await self.flushDetachedWatchWork(work) }
      return
    }
    if let early = syncEngine.earlyOneShotResults.removeValue(forKey: readID) {
      syncEngine.oneShotPendingMeta.removeValue(forKey: readID)
      let work = detachOneShotListenerLocally(token: token)
      Task { await self.flushDetachedWatchWork(work) }
      callback(early)
      return
    }
    if isTerminated {
      syncEngine.oneShotPendingMeta.removeValue(forKey: readID)
      let work = detachOneShotListenerLocally(token: token)
      Task { await self.flushDetachedWatchWork(work) }
      callback(.failure(EngineError.failedPrecondition("Engine terminated")))
      return
    }
    syncEngine.oneShotReads[readID] = SyncEngine.OneShotRead(
      source: source,
      isDocumentQuery: isDocumentQuery,
      token: token,
      onComplete: callback
    )
  }

  private func cancelOneShotSnapshot(readID: Int32) async {
    if let entry = syncEngine.oneShotReads.removeValue(forKey: readID) {
      syncEngine.oneShotPendingMeta.removeValue(forKey: readID)
      syncEngine.earlyOneShotResults.removeValue(forKey: readID)
      let work = detachOneShotListenerLocally(token: entry.token)
      entry.onComplete(.failure(CancellationError()))
      await flushDetachedWatchWork(work)
      return
    }
    if let callback = syncEngine.oneShotPendingCallbacks.removeValue(forKey: readID) {
      syncEngine.oneShotPendingMeta.removeValue(forKey: readID)
      syncEngine.earlyOneShotResults.removeValue(forKey: readID)
      callback(.failure(CancellationError()))
    }
  }

  private func handleOneShotSnapshot(readID: Int32, result: Result<ViewSnapshot, GRPCStatus>) {
    let source: GetSource
    let isDocumentQuery: Bool
    if let active = syncEngine.oneShotReads[readID] {
      source = active.source
      isDocumentQuery = active.isDocumentQuery
    } else if let pending = syncEngine.oneShotPendingMeta[readID] {
      source = pending.source
      isDocumentQuery = pending.isDocumentQuery
    } else {
      return
    }

    // Because one-shot listeners register with `waitForSyncWhenOnline = true`, any cached
    // snapshot delivered here was raised specifically due to `OnlineState.offline`.
    let resolved: Result<ViewSnapshot, any Error>
    switch result {
    case let .failure(status):
      resolved = .failure(status)
    case let .success(snap):
      if !snap.isFromCache {
        resolved = .success(snap)
      } else if source == .server {
        let msg = isDocumentQuery
          ? "Failed to get document from server because the client is offline."
          : "Failed to get documents from server because the client is offline."
        resolved = .failure(GRPCStatus(code: .unavailable, message: msg))
      } else {
        resolved = .success(snap)
      }
    }

    if let entry = syncEngine.oneShotReads.removeValue(forKey: readID) {
      syncEngine.oneShotPendingMeta.removeValue(forKey: readID)
      let work = detachOneShotListenerLocally(token: entry.token)
      Task { await self.flushDetachedWatchWork(work) }
      entry.onComplete(resolved)
    } else if syncEngine.earlyOneShotResults[readID] == nil {
      syncEngine.earlyOneShotResults[readID] = resolved
    }
  }
}
