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
//   C++:     Firestore/core/src/core/event_manager.{h,cc}, query_listener.{h,cc}
//   Android: firebase-firestore/.../core/EventManager.java, QueryListener.java
//   Web:     packages/firestore/src/core/event_manager.ts

import FirestoreTransport
import Foundation

/// Per-listener state machine mirroring `core/query_listener.cc` and Android `QueryListener.java`.
struct QueryListener {
  let token: Int32
  let query: Query
  let options: ListenOptions
  var raisedInitialEvent: Bool = false
  var lastSnapshot: ViewSnapshot?
  let onSnapshot: @Sendable (Result<ViewSnapshot, GRPCStatus>) -> Void

  init(token: Int32,
       query: Query,
       options: ListenOptions,
       onSnapshot: @escaping @Sendable (Result<ViewSnapshot, GRPCStatus>) -> Void) {
    self.token = token
    self.query = query
    self.options = options
    self.onSnapshot = onSnapshot
  }

  var listensToRemoteStore: Bool { options.source != .cache }

  func shouldRaiseInitialEvent(snapshot: ViewSnapshot, onlineState: OnlineState) -> Bool {
    if !snapshot.isFromCache { return true }
    if !listensToRemoteStore { return true }
    if options.waitForSyncWhenOnline && onlineState != .offline { return false }
    return !snapshot.documents.isEmpty || snapshot.hasCachedResults || onlineState == .offline
  }

  func shouldRaiseEvent(snapshot: ViewSnapshot) -> Bool {
    if !snapshot.documentChanges.isEmpty { return true }
    let hasPendingChanged = (lastSnapshot?.hasPendingWrites != snapshot.hasPendingWrites)
    if snapshot.syncStateChanged || hasPendingChanged {
      return options.includeQueryMetadataChanges
    }
    return false
  }

  mutating func onViewSnapshot(_ snapshot: ViewSnapshot, onlineState: OnlineState) -> Bool {
    var effective = snapshot
    if !options.includeDocumentMetadataChanges {
      let filtered = snapshot.documentChanges.filter { $0.type != .metadata }
      effective = ViewSnapshot(
        query: snapshot.query,
        documents: snapshot.documents,
        documentChanges: filtered,
        isFromCache: snapshot.isFromCache,
        hasPendingWrites: snapshot.hasPendingWrites,
        syncStateChanged: snapshot.syncStateChanged,
        hasCachedResults: snapshot.hasCachedResults,
        mutatedKeys: snapshot.mutatedKeys,
        synthesizeInitialAddedChanges: snapshot.synthesizeInitialAddedChanges,
        excludesMetadataChanges: true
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
    ViewSnapshot.fromInitialDocuments(
      query: snap.query,
      documents: snap.documents,
      mutatedKeys: snap.mutatedKeys,
      isFromCache: snap.isFromCache,
      excludesMetadataChanges: !options.includeDocumentMetadataChanges,
      hasCachedResults: snap.hasCachedResults,
      synthesizeInitialAddedChanges: snap.synthesizeInitialAddedChanges
    )
  }
}

/// Manages active `QueryListener`s, snapshots-in-sync callbacks, and online-state event fan-out,
/// mirroring `core/event_manager.cc` and Android `EventManager.java`.
///
/// Owned strictly inside `FirestoreClient`'s serial actor isolation domain.
final class EventManager {
  struct QueryListenersInfo {
    var listeners: [Int32: QueryListener] = [:]
    var viewSnapshot: ViewSnapshot?

    var hasRemoteListeners: Bool {
      listeners.values.contains { $0.listensToRemoteStore }
    }
  }

  struct RemoveResult {
    let query: Query
    let hasRemainingListeners: Bool
    let stillNeedsRemoteStore: Bool
  }

  private(set) var queries: [Query: QueryListenersInfo] = [:]
  private(set) var queryByListenerToken: [Int32: Query] = [:]
  private var snapshotsInSyncListeners: [Int32: @Sendable () -> Void] = [:]
  private(set) var onlineState: OnlineState = .unknown

  /// Adds `listener` for its query, delivering `initialSnapshot` if eligible and returning
  /// whether an event was raised.
  @discardableResult
  func addQueryListener(_ listener: QueryListener,
                        initialSnapshot: ViewSnapshot,
                        onlineState: OnlineState) -> Bool {
    self.onlineState = onlineState
    var info = queries[listener.query] ?? QueryListenersInfo()
    var mutableListener = listener
    let raised = mutableListener.onViewSnapshot(initialSnapshot, onlineState: onlineState)
    info.listeners[listener.token] = mutableListener
    info.viewSnapshot = initialSnapshot
    queries[listener.query] = info
    queryByListenerToken[listener.token] = listener.query
    return raised
  }

  /// Removes the listener identified by `token`, returning whether the query still has listeners
  /// or remote-store interest.
  func removeQueryListener(token: Int32) -> RemoveResult? {
    guard let query = queryByListenerToken.removeValue(forKey: token),
          var info = queries[query]
    else {
      return nil
    }
    info.listeners.removeValue(forKey: token)
    if info.listeners.isEmpty {
      queries.removeValue(forKey: query)
      return RemoveResult(query: query, hasRemainingListeners: false, stillNeedsRemoteStore: false)
    }
    queries[query] = info
    return RemoveResult(
      query: query,
      hasRemainingListeners: true,
      stillNeedsRemoteStore: info.hasRemoteListeners
    )
  }

  /// Delivers a single `ViewSnapshot` to all listeners registered on `snapshot.query`.
  @discardableResult
  func onViewSnapshot(_ snapshot: ViewSnapshot, onlineState: OnlineState) -> Bool {
    self.onlineState = onlineState
    guard var info = queries[snapshot.query] else { return false }
    var raised = false
    for (tok, var listener) in info.listeners {
      if listener.onViewSnapshot(snapshot, onlineState: onlineState) {
        raised = true
      }
      info.listeners[tok] = listener
    }
    info.viewSnapshot = snapshot
    queries[snapshot.query] = info
    return raised
  }

  /// Delivers an error to all listeners registered on `query` without removing them (used for
  /// transient refill errors).
  func deliverError(for query: Query, status: GRPCStatus) {
    guard let info = queries[query] else { return }
    for listener in info.listeners.values {
      listener.onSnapshot(.failure(status))
    }
  }

  /// Delivers a terminal Watch error to all listeners registered on `query` and removes them.
  func onError(for query: Query, status: GRPCStatus) {
    guard let info = queries.removeValue(forKey: query) else { return }
    for listener in info.listeners.values {
      queryByListenerToken.removeValue(forKey: listener.token)
      listener.onSnapshot(.failure(status))
    }
  }

  /// Updates online state and raises any buffered initial events for listeners waiting on
  /// `.offline`.
  @discardableResult
  func handleOnlineStateChange(_ next: OnlineState) -> Bool {
    onlineState = next
    var raised = false
    for (query, var info) in queries {
      for (tok, var listener) in info.listeners {
        if listener.onOnlineStateChanged(next) {
          raised = true
        }
        info.listeners[tok] = listener
      }
      queries[query] = info
    }
    return raised
  }

  func addSnapshotsInSyncListener(token: Int32, handler: @escaping @Sendable () -> Void) {
    snapshotsInSyncListeners[token] = handler
    handler()
  }

  func removeSnapshotsInSyncListener(token: Int32) {
    snapshotsInSyncListeners.removeValue(forKey: token)
  }

  func notifySnapshotsInSync() {
    for cb in snapshotsInSyncListeners.values {
      cb()
    }
  }

  func clearAll() {
    queries.removeAll(keepingCapacity: false)
    queryByListenerToken.removeAll(keepingCapacity: false)
    snapshotsInSyncListeners.removeAll(keepingCapacity: false)
  }
}

/// SyncEngine's per-query view state (separated from `EventManager` listener registrations),
/// mirroring `core/query_view.h` and Android `QueryView.java`.
struct QueryView {
  let query: Query
  var targetID: Int32? // nil if only cache-source listeners are attached
  let view: View
}

struct LimboResolution {
  let key: DocumentKey
  var documentReceived: Bool = false
}
