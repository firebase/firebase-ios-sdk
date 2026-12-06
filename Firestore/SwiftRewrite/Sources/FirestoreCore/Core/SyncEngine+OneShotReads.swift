// Cross-SDK provenance:
//   C++:     Firestore/core/src/core/firestore_client.{h,cc} (GetDocumentFromLocalCache,
//            GetDocumentFromRemote, GetDocumentsFromLocalCache, GetDocumentsFromRemote)
//   Android: firebase-firestore/.../core/FirestoreClient.java
//   Web:     packages/firestore/src/api/database.ts (getDoc, getDocs)
// Swift divergence: one-shot document and query reads run as an extension on actor `FirestoreClient`,
// offering both `async throws` entry points and FIFO callback-initiation entry points (`startGet*`).

import FirestoreTransport
import Foundation

extension FirestoreClient {
  // MARK: - One-Shot Document & Query Reads (Default / Server / Cache)

  public func getDocument(
    key: DocumentKey,
    source: GetSource = .default
  ) async throws -> (document: MutableDocument, isFromCache: Bool, hasPendingWrites: Bool) {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    if source == .cache || (source == .default && !networkEnabled) {
      return try readLocalOneShotDocument(key: key, source: source)
    }
    if source == .server && !networkEnabled {
      throw GRPCStatus(code: .unavailable, message: "Failed to get document from server because the client is offline.")
    }
    let snap = try await getOneShotSnapshot(query: Query(path: key.path), source: source)
    return try resolveOneShotDocument(key: key, snap: snap)
  }

  public func startGetDocument(
    key: DocumentKey,
    source: GetSource = .default,
    completion: @escaping @Sendable (Result<(document: MutableDocument, isFromCache: Bool, hasPendingWrites: Bool), any Error>) -> Void
  ) async {
    guard !isTerminated else {
      completion(.failure(EngineError.failedPrecondition("Engine terminated")))
      return
    }
    if source == .cache || (source == .default && !networkEnabled) {
      do {
        completion(.success(try readLocalOneShotDocument(key: key, source: source)))
      } catch {
        completion(.failure(error))
      }
      return
    }
    if source == .server && !networkEnabled {
      completion(.failure(GRPCStatus(code: .unavailable, message: "Failed to get document from server because the client is offline.")))
      return
    }
    await startOneShotSnapshot(query: Query(path: key.path), source: source) { [weak self] result in
      switch result {
      case .failure(let error):
        completion(.failure(error))
      case .success(let snap):
        if let found = snap.documents.first(where: { $0.key == key }) {
          completion(.success((found, snap.isFromCache, snap.mutatedKeys.contains(key))))
        } else if snap.isFromCache {
          Task { [weak self] in
            guard let self else { return }
            let resolved = await self.resolveCachedMissingDocument(key: key)
            completion(resolved)
          }
        } else {
          completion(.success((MutableDocument(key: key, state: .noDocument, version: .zero), false, false)))
        }
      }
    }
  }

  private func readLocalOneShotDocument(
    key: DocumentKey,
    source: GetSource
  ) throws -> (document: MutableDocument, isFromCache: Bool, hasPendingWrites: Bool) {
    let doc = try localStore.localDocuments.getDocument(key)
    if doc.state == .invalid || doc.state == .unknownDocument {
      throw GRPCStatus(
        code: .unavailable,
        message: source == .cache
          ? "Failed to get document from cache. (However, this document may exist on the server. Run again without setting 'source' to 'cache' to attempt to retrieve the document from the server.)"
          : "Failed to get document because the client is offline."
      )
    }
    return (doc, true, doc.isFoundDocument && doc.hasLocalMutations)
  }

  private func resolveOneShotDocument(
    key: DocumentKey,
    snap: ViewSnapshot
  ) throws -> (document: MutableDocument, isFromCache: Bool, hasPendingWrites: Bool) {
    if let found = snap.documents.first(where: { $0.key == key }) {
      return (found, snap.isFromCache, snap.mutatedKeys.contains(key))
    }
    if snap.isFromCache {
      let local = try localStore.localDocuments.getDocument(key)
      if local.state == .noDocument {
        return (local, true, false)
      }
      throw GRPCStatus(code: .unavailable, message: "Failed to get document because the client is offline.")
    }
    return (MutableDocument(key: key, state: .noDocument, version: .zero), false, false)
  }

  private func resolveCachedMissingDocument(
    key: DocumentKey
  ) -> Result<(document: MutableDocument, isFromCache: Bool, hasPendingWrites: Bool), any Error> {
    do {
      let local = try localStore.localDocuments.getDocument(key)
      if local.state == .noDocument {
        return .success((local, true, false))
      }
      return .failure(GRPCStatus(code: .unavailable, message: "Failed to get document because the client is offline."))
    } catch {
      return .failure(error)
    }
  }

  public func getDocuments(
    query: Query,
    source: GetSource = .default
  ) async throws -> ViewSnapshot {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    if source == .cache || (source == .default && !networkEnabled) {
      return try readLocalOneShotDocuments(query: query)
    }
    if source == .server && !networkEnabled {
      throw GRPCStatus(code: .unavailable, message: "Failed to get documents from server because the client is offline.")
    }
    let snap = try await getOneShotSnapshot(query: query, source: source)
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
    if source == .cache || (source == .default && !networkEnabled) {
      do {
        completion(.success(try readLocalOneShotDocuments(query: query)))
      } catch {
        completion(.failure(error))
      }
      return
    }
    if source == .server && !networkEnabled {
      completion(.failure(GRPCStatus(code: .unavailable, message: "Failed to get documents from server because the client is offline.")))
      return
    }
    await startOneShotSnapshot(query: query, source: source) { result in
      completion(result.map(Self.wrapOneShotQuerySnapshot))
    }
  }

  private func readLocalOneShotDocuments(query: Query) throws -> ViewSnapshot {
    let docs = try localStore.executeQuery(query)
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

  private func getOneShotSnapshot(query: Query, source: GetSource) async throws -> ViewSnapshot {
    try await withCheckedThrowingContinuation { cont in
      Task {
        await self.startOneShotSnapshot(query: query, source: source) { result in
          cont.resume(with: result)
        }
      }
    }
  }

  private func startOneShotSnapshot(
    query: Query,
    source: GetSource,
    onComplete: @escaping @Sendable (Result<ViewSnapshot, any Error>) -> Void
  ) async {
    let readID = nextListenerToken
    nextListenerToken += 1
    oneShotPendingMeta[readID] = (source: source, token: nil)
    // INVARIANT: `listen(...)` may suspend across Watch stream setup and fire `handleOneShotSnapshot`
    // before returning; `earlyOneShotResults` captures any resolution that arrives before `oneShotReads`
    // is registered.
    let token: Int32
    do {
      token = try await listen(to: query, includeMetadataChanges: true, source: .default) { [weak self] result in
        Task {
          await self?.handleOneShotSnapshot(readID: readID, result: result)
        }
      }
    } catch {
      oneShotPendingMeta.removeValue(forKey: readID)
      earlyOneShotResults.removeValue(forKey: readID)
      onComplete(.failure(error))
      return
    }
    if var meta = oneShotPendingMeta[readID] {
      meta.token = token
      oneShotPendingMeta[readID] = meta
    }
    if let early = earlyOneShotResults.removeValue(forKey: readID) {
      oneShotPendingMeta.removeValue(forKey: readID)
      Task { try? await self.unlisten(token: token) }
      onComplete(early)
      return
    }
    if isTerminated {
      oneShotPendingMeta.removeValue(forKey: readID)
      Task { try? await self.unlisten(token: token) }
      onComplete(.failure(EngineError.failedPrecondition("Engine terminated")))
      return
    }
    oneShotReads[readID] = OneShotRead(source: source, token: token, onComplete: onComplete)
  }

  private func handleOneShotSnapshot(readID: Int32, result: Result<ViewSnapshot, GRPCStatus>) {
    let source = oneShotReads[readID]?.source ?? oneShotPendingMeta[readID]?.source
    guard let source else { return }

    let resolved: Result<ViewSnapshot, any Error>?
    switch result {
    case .failure(let status):
      resolved = .failure(status)
    case .success(let snap):
      if !snap.isFromCache {
        resolved = .success(snap)
      } else if onlineStateTracker.state == .offline {
        if source == .server {
          resolved = .failure(
            GRPCStatus(code: .unavailable, message: "Failed to get document from server because the client is offline.")
          )
        } else {
          resolved = .success(snap)
        }
      } else {
        resolved = nil
      }
    }

    guard let resolved else { return }

    if let entry = oneShotReads.removeValue(forKey: readID) {
      oneShotPendingMeta.removeValue(forKey: readID)
      Task { try? await self.unlisten(token: entry.token) }
      entry.onComplete(resolved)
    } else {
      earlyOneShotResults[readID] = resolved
    }
  }
}
