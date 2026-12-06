// Cross-SDK provenance:
//   C++:     Firestore/core/src/core/event_manager.{h,cc}, query_listener.{h,cc}, view_snapshot.{h,cc}
//   Android: firebase-firestore/.../core/EventManager.java, QueryListener.java, ViewSnapshot.java
//   Web:     packages/firestore/src/core/event_manager.ts, view_snapshot.ts
// Swift divergence: value-type `ViewSnapshot` and `QueryRegistration` stored inside
// `FirestoreClient`'s actor-isolated query map.

import FirestoreTransport
import Foundation

public struct ViewSnapshot: Sendable, Equatable {
  public let query: Query
  public let documents: [MutableDocument]
  public let documentChanges: [DocumentChange]
  public let isFromCache: Bool
  public let hasPendingWrites: Bool
  public let syncStateChanged: Bool
  public let hasCachedResults: Bool
  public let mutatedKeys: Set<DocumentKey>
  public let synthesizeInitialAddedChanges: Bool

  public init(
    query: Query,
    documents: [MutableDocument],
    documentChanges: [DocumentChange] = [],
    isFromCache: Bool,
    hasPendingWrites: Bool,
    syncStateChanged: Bool,
    hasCachedResults: Bool = false,
    mutatedKeys: Set<DocumentKey> = [],
    synthesizeInitialAddedChanges: Bool = false
  ) {
    self.query = query
    self.documents = documents
    self.documentChanges = documentChanges
    self.isFromCache = isFromCache
    self.hasPendingWrites = hasPendingWrites
    self.syncStateChanged = syncStateChanged
    self.hasCachedResults = hasCachedResults
    self.mutatedKeys = mutatedKeys
    self.synthesizeInitialAddedChanges = synthesizeInitialAddedChanges
  }
}

/// Per-listener registration state machine mirroring `core/query_listener.cc`.
struct QueryRegistration {
  let token: Int32
  let query: Query
  let targetID: Int32?  // nil when source == .cache
  let includeMetadataChanges: Bool
  let source: ListenSource
  var raisedInitialEvent: Bool = false
  var lastSnapshot: ViewSnapshot? = nil
  let onSnapshot: @Sendable (Result<ViewSnapshot, GRPCStatus>) -> Void

  var listensToRemoteStore: Bool { source != .cache }

  func shouldRaiseInitialEvent(snapshot: ViewSnapshot, onlineState: OnlineState) -> Bool {
    if !snapshot.isFromCache { return true }
    if !listensToRemoteStore { return true }
    return !snapshot.documents.isEmpty || snapshot.hasCachedResults || onlineState == .offline
  }

  func shouldRaiseEvent(snapshot: ViewSnapshot) -> Bool {
    if !snapshot.documentChanges.isEmpty { return true }
    let hasPendingChanged = (lastSnapshot?.hasPendingWrites != snapshot.hasPendingWrites)
    if snapshot.syncStateChanged || hasPendingChanged {
      return includeMetadataChanges
    }
    return false
  }

  mutating func onViewSnapshot(_ snapshot: ViewSnapshot, onlineState: OnlineState) -> Bool {
    var effective = snapshot
    if !includeMetadataChanges {
      let filtered = snapshot.documentChanges.filter { $0.type != .metadata }
      effective = ViewSnapshot(
        query: snapshot.query,
        documents: snapshot.documents,
        documentChanges: filtered,
        isFromCache: snapshot.isFromCache,
        hasPendingWrites: snapshot.hasPendingWrites,
        syncStateChanged: snapshot.syncStateChanged,
        hasCachedResults: snapshot.hasCachedResults,
        mutatedKeys: snapshot.mutatedKeys
      )
    }
    var raised = false
    if !raisedInitialEvent {
      if shouldRaiseInitialEvent(snapshot: effective, onlineState: onlineState) {
        raisedInitialEvent = true
        let initialSnap = makeInitialSnapshot(from: effective)
        onSnapshot(.success(initialSnap))
        raised = true
      }
    } else if shouldRaiseEvent(snapshot: effective) {
      onSnapshot(.success(effective))
      raised = true
    }
    lastSnapshot = effective
    return raised
  }

  mutating func onOnlineStateChanged(_ onlineState: OnlineState) -> Bool {
    guard let snap = lastSnapshot, !raisedInitialEvent else { return false }
    if shouldRaiseInitialEvent(snapshot: snap, onlineState: onlineState) {
      raisedInitialEvent = true
      onSnapshot(.success(makeInitialSnapshot(from: snap)))
      return true
    }
    return false
  }

  private func makeInitialSnapshot(from snap: ViewSnapshot) -> ViewSnapshot {
    ViewSnapshot(
      query: snap.query,
      documents: snap.documents,
      documentChanges: snap.documents.enumerated().map {
        DocumentChange(type: .added, document: $0.element, oldIndex: nil, newIndex: $0.offset)
      },
      isFromCache: snap.isFromCache,
      hasPendingWrites: snap.hasPendingWrites,
      syncStateChanged: true,
      hasCachedResults: snap.hasCachedResults,
      mutatedKeys: snap.mutatedKeys
    )
  }
}

struct ActiveQueryView {
  let queryCanonicalID: String
  var targetID: Int32?  // nil if only cache-source listeners are attached
  let view: View
  var registrations: [Int32: QueryRegistration]
}

struct LimboResolution {
  let key: DocumentKey
  var documentReceived: Bool = false
}
