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

@testable import FirestoreCore
@testable import FirestoreTransport
import Foundation
import XCTest

final class EventManagerTests: XCTestCase {
  private func makeDoc(_ path: String, version: Int64) -> MutableDocument {
    let ts = Timestamp(seconds: version, nanoseconds: 0)
    return MutableDocument(
      key: DocumentKey(canonical: path),
      state: .found,
      version: ts,
      readTime: ts,
      data: ObjectValue(stringKeyed: ["v": .integer(version)])
    )
  }

  func testListenerDeduplicationRemoteInterestAndRemoval() {
    let manager = EventManager()
    let query = Query(path: ResourcePath(["items"]))
    let doc = makeDoc("items/a", version: 1)
    let initialSnap = ViewSnapshot.fromInitialDocuments(
      query: query,
      documents: [doc],
      mutatedKeys: [],
      isFromCache: true,
      excludesMetadataChanges: true,
      hasCachedResults: true
    )

    let remoteEvents = TestLockedBox<[Result<ViewSnapshot, GRPCStatus>]>([])
    let cacheEvents = TestLockedBox<[Result<ViewSnapshot, GRPCStatus>]>([])

    let remoteListener = QueryListener(
      token: 1,
      query: query,
      options: ListenOptions(
        includeDocumentMetadataChanges: false,
        includeQueryMetadataChanges: false
      )
    ) { event in remoteEvents.mutate { $0.append(event) } }

    let cacheListener = QueryListener(
      token: 2,
      query: query,
      options: ListenOptions(source: .cache)
    ) { event in cacheEvents.mutate { $0.append(event) } }

    XCTAssertTrue(manager.addQueryListener(
      remoteListener,
      initialSnapshot: initialSnap,
      onlineState: .unknown
    ))
    XCTAssertTrue(manager.addQueryListener(
      cacheListener,
      initialSnapshot: initialSnap,
      onlineState: .unknown
    ))
    XCTAssertEqual(remoteEvents.value.count, 1)
    XCTAssertEqual(cacheEvents.value.count, 1)

    // Removing the remote listener leaves the cache-only listener, dropping remote-store interest.
    let res1 = manager.removeQueryListener(token: 1)
    XCTAssertEqual(res1?.query, query)
    XCTAssertEqual(res1?.hasRemainingListeners, true)
    XCTAssertEqual(res1?.stillNeedsRemoteStore, false)

    // Removing the final listener clears the query entry completely.
    let res2 = manager.removeQueryListener(token: 2)
    XCTAssertEqual(res2?.query, query)
    XCTAssertEqual(res2?.hasRemainingListeners, false)
    XCTAssertEqual(res2?.stillNeedsRemoteStore, false)
    XCTAssertNil(manager.queries[query])
  }

  func testWaitForSyncWhenOnlineBuffersUntilOfflineOrSynced() {
    let manager = EventManager()
    let query = Query(path: ResourcePath(["items"]))
    let cachedEmpty = ViewSnapshot.fromInitialDocuments(
      query: query,
      documents: [],
      mutatedKeys: [],
      isFromCache: true,
      excludesMetadataChanges: true,
      hasCachedResults: true
    )

    let events = TestLockedBox<[Result<ViewSnapshot, GRPCStatus>]>([])
    let listener = QueryListener(
      token: 10,
      query: query,
      options: ListenOptions(waitForSyncWhenOnline: true)
    ) { event in events.mutate { $0.append(event) } }

    // While `.online`, a cached snapshot is suppressed when `waitForSyncWhenOnline` is set.
    XCTAssertFalse(manager.addQueryListener(
      listener,
      initialSnapshot: cachedEmpty,
      onlineState: .online
    ))
    XCTAssertTrue(events.value.isEmpty)

    // Transitioning to `.offline` releases the buffered initial snapshot.
    XCTAssertTrue(manager.handleOnlineStateChange(.offline))
    XCTAssertEqual(events.value.count, 1)

    // Subsequent offline transitions do not re-emit the initial snapshot.
    XCTAssertFalse(manager.handleOnlineStateChange(.offline))
    XCTAssertEqual(events.value.count, 1)
  }

  func testMetadataChangesFilteringErrorDeliveryAndSnapshotsInSync() {
    let manager = EventManager()
    let query = Query(path: ResourcePath(["items"]))
    let doc = makeDoc("items/a", version: 1)
    let initial = ViewSnapshot.fromInitialDocuments(
      query: query,
      documents: [doc],
      mutatedKeys: [],
      isFromCache: true,
      excludesMetadataChanges: false,
      hasCachedResults: true
    )

    let noMetaEvents = TestLockedBox<[Result<ViewSnapshot, GRPCStatus>]>([])
    let withMetaEvents = TestLockedBox<[Result<ViewSnapshot, GRPCStatus>]>([])

    manager.addQueryListener(
      QueryListener(
        token: 1,
        query: query,
        options: ListenOptions(
          includeDocumentMetadataChanges: false,
          includeQueryMetadataChanges: false
        )
      ) { event in noMetaEvents.mutate { $0.append(event) } },
      initialSnapshot: initial,
      onlineState: .online
    )
    manager.addQueryListener(
      QueryListener(
        token: 2,
        query: query,
        options: ListenOptions(
          includeDocumentMetadataChanges: true,
          includeQueryMetadataChanges: true
        )
      ) { event in withMetaEvents.mutate { $0.append(event) } },
      initialSnapshot: initial,
      onlineState: .online
    )

    // A metadata-only sync-state change fires only for the metadata-subscribed listener.
    let metaSnap = ViewSnapshot(
      query: query,
      documents: [doc],
      documentChanges: [DocumentChange(type: .metadata, document: doc, oldIndex: 0, newIndex: 0)],
      isFromCache: false,
      hasPendingWrites: false,
      syncStateChanged: true,
      hasCachedResults: true,
      mutatedKeys: []
    )
    XCTAssertTrue(manager.onViewSnapshot(metaSnap, onlineState: .online))
    XCTAssertEqual(noMetaEvents.value.count, 1)
    XCTAssertEqual(withMetaEvents.value.count, 2)

    // Snapshots-in-sync fires immediately on add and on every `notifySnapshotsInSync()`.
    let syncTicks = TestLockedBox<[Int]>([])
    manager.addSnapshotsInSyncListener(token: 99) { syncTicks.mutate { $0.append(1) } }
    manager.notifySnapshotsInSync()
    manager.removeSnapshotsInSyncListener(token: 99)
    manager.notifySnapshotsInSync()
    XCTAssertEqual(syncTicks.value.count, 2)

    // Terminal error removes all listeners for the query and notifies them.
    manager.onError(for: query, status: GRPCStatus(code: .permissionDenied, message: "denied"))
    XCTAssertNil(manager.queries[query])
    XCTAssertEqual(noMetaEvents.value.count, 2)
    if case let .failure(status) = noMetaEvents.value.last {
      XCTAssertEqual(status.code, .permissionDenied)
    } else {
      XCTFail("Expected terminal failure event")
    }
  }
}
