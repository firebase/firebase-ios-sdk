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

import FirebaseDatabase
import Foundation
import XCTest

/// Tests of queries and `getData`. Ported from the last part of `FIRDatabaseQueryTests.m`, from
/// `testHandlesOnceCalledOnNodeWithDefaultListenerAndNonCompleteLimit` to the end. `QueryTests`
/// and `QueryTests2` port the earlier parts.
final class QueryTests3: DatabaseTestCase {
  /// The failure reason of a `getData` that can't reach the server, `kPersistentConnectionOffline`
  /// in the SDK.
  private static let offlineFailureReason = "Client is offline."

  /// The data that the integer key tests write: keys that sort differently as strings and as
  /// numbers.
  private static let integerKeys: [String: Any] = [
    "1": true, "50": true, "550": true, "6": true, "600": true, "70": true, "8": true, "80": true,
  ]

  /// Runs `getData` on `query` and waits for it to complete. Returns the error and the snapshot it
  /// completed with.
  @discardableResult
  private func getData(_ query: DatabaseQuery, file: StaticString = #filePath,
                       line: UInt = #line) -> (error: Error?, snapshot: DataSnapshot?) {
    var done = false
    var result: (error: Error?, snapshot: DataSnapshot?) = (nil, nil)
    query.getData { error, snapshot in
      result = (error, snapshot)
      done = true
    }
    waitUntil(file: file, line: line) { done }
    return result
  }

  /// Returns two databases of their own, the second with persistence enabled, and references to
  /// the same new location in each. The equivalent of the Objective-C tests'
  /// `databaseForURL:name:` with new app names.
  private func makeWriterAndPersistentReader() -> (writeRef: DatabaseReference,
                                                   readRef: DatabaseReference) {
    let db = makeDatabase()
    let db2 = makeDatabase(persistence: true)
    let uuidPath = UUID().uuidString
    return (db.reference(withPath: uuidPath), db2.reference(withPath: uuidPath))
  }

  func testHandlesOnceCalledOnNodeWithDefaultListenerAndNonCompleteLimit() {
    let ref = randomNode()

    waitForSet(["a": 1, "b": 2, "c": 3], at: ref)

    // Do the first listen.
    var ready = false
    ref.observe(.value) { _ in ready = true }
    waitUntil { ready }

    let snap = snapshot(of: ref.queryLimited(toLast: 5))
    assertEqualValues(snap?.value, ["a": 1, "b": 2, "c": 3], "Got once response")
  }

  func testRemoveTriggersRemoteEvents() {
    let (writer, reader) = randomNodePair()

    waitForSet(["a": "a", "b": "b", "c": "c", "d": "d", "e": "e"], at: writer)

    var ready = false
    var count = 0
    reader.queryLimited(toLast: 5).observe(.value) { snapshot in
      count += 1
      if count == 1 {
        assertEqualValues(snapshot.value, ["a": "a", "b": "b", "c": "c", "d": "d", "e": "e"],
                          "First callback, expect all the data")
        writer.child("c").removeValue()
      } else {
        XCTAssertEqual(count, 2, "Should only get called twice")
        assertEqualValues(snapshot.value, ["a": "a", "b": "b", "d": "d", "e": "e"],
                          "Second callback, expect all the remaining data")
        ready = true
      }
    }

    waitUntil { ready }
  }

  func testEndingAtNameReturnsCorrectChildren() {
    let ref = randomNode()

    waitForSet(["a": "a", "b": "b", "c": "c", "d": "d", "e": "e", "f": "f", "g": "g", "h": "h"],
               at: ref)

    var snap: Any?
    var done = false
    let query = ref.queryOrderedByPriority().queryEnding(atValue: nil, childKey: "f")
      .queryLimited(toLast: 5)
    query.observe(.value) { snapshot in
      snap = snapshot.value
      done = true
    }

    waitUntil { done }

    assertEqualValues(snap, ["b": "b", "c": "c", "d": "d", "e": "e", "f": "f"],
                      "Expected 5 elements, ending at f")
  }

  func testEndingBeforeNameReturnsCorrectChildren() {
    let ref = randomNode()

    waitForSet(["a": "a", "b": "b", "c": "c", "d": "d", "e": "e", "f": "f", "g": "g", "h": "h"],
               at: ref)

    var snap: Any?
    var done = false
    let query = ref.queryOrderedByPriority().queryEnding(beforeValue: nil, childKey: "f")
      .queryLimited(toLast: 5)
    query.observe(.value) { snapshot in
      snap = snapshot.value
      done = true
    }

    waitUntil { done }

    assertEqualValues(snap, ["a": "a", "b": "b", "c": "c", "d": "d", "e": "e"],
                      "Expected 5 elements, ending at e")
  }

  func testListenForChildAddedWithLimitEnsureEventsFireProperly() {
    let (writer, reader) = randomNodePair()

    let toSet: [String: Any] = ["a": 1, "b": "b", "c": ["deep": "path", "of": ["stuff": true]]]
    waitForSet(toSet, at: writer)

    var count = 0
    reader.queryLimited(toLast: 3).observe(.childAdded) { snapshot in
      count += 1
      if count == 1 {
        XCTAssertEqual(snapshot.key, "a", "Got first child")
        assertEqualValues(snapshot.value, 1, "Got correct value")
      } else if count == 2 {
        XCTAssertEqual(snapshot.key, "b", "Got second child")
        assertEqualValues(snapshot.value, "b", "got correct value")
      } else if count == 3 {
        XCTAssertEqual(snapshot.key, "c", "Got third child")
        assertEqualValues(snapshot.value, ["deep": "path", "of": ["stuff": true]],
                          "Got deep object")
      } else {
        XCTFail("wrong event count")
      }
    }

    waitUntil { count == 3 }
  }

  func testListenForChildChangedWithLimitEnsureEventsFireProperly() {
    let (writer, reader) = randomNodePair()

    waitForSet(["a": "something", "b": "we'll", "c": "overwrite"], at: writer)

    var count = 0
    reader.observe(.childChanged) { snapshot in
      count += 1
      if count == 1 {
        XCTAssertEqual(snapshot.key, "a", "Got first child")
        assertEqualValues(snapshot.value, 1, "Got correct value")
      } else if count == 2 {
        XCTAssertEqual(snapshot.key, "b", "Got second child")
        assertEqualValues(snapshot.value, "b", "got correct value")
      } else if count == 3 {
        XCTAssertEqual(snapshot.key, "c", "Got third child")
        assertEqualValues(snapshot.value, ["deep": "path", "of": ["stuff": true]],
                          "Got deep object")
      } else {
        XCTFail("wrong event count")
      }
    }
    // Wait until the reader has the first value, so that the next write changes its children
    // rather than being part of its initial data.
    waitForValue(of: reader, toBe: ["a": "something", "b": "we'll", "c": "overwrite"])

    writer.setValue(["a": 1, "b": "b", "c": ["deep": "path", "of": ["stuff": true]]])

    waitUntil { count == 3 }
  }

  func testListenForChildRemovedWithLimitEnsureEventsFireProperly() {
    let (writer, reader) = randomNodePair()

    let toSet: [String: Any] = ["a": 1, "b": "b", "c": ["deep": "path", "of": ["stuff": true]]]
    waitForSet(toSet, at: writer)

    var count = 0
    reader.observe(.childRemoved) { snapshot in
      count += 1
      if count == 1 {
        XCTAssertEqual(snapshot.key, "a", "Got first child")
        assertEqualValues(snapshot.value, 1, "Got correct value")
      } else if count == 2 {
        XCTAssertEqual(snapshot.key, "b", "Got second child")
        assertEqualValues(snapshot.value, "b", "got correct value")
      } else if count == 3 {
        XCTAssertEqual(snapshot.key, "c", "Got third child")
        assertEqualValues(snapshot.value, ["deep": "path", "of": ["stuff": true]],
                          "Got deep object")
      } else {
        XCTFail("wrong event count")
      }
    }

    // Load the data first.
    var done = false
    reader.observe(.value) { snapshot in
      done = isEqualValue(snapshot.value, toSet)
    }

    waitUntil { done }

    // Now do the removes.
    writer.child("a").removeValue()
    writer.child("b").removeValue()
    writer.child("c").removeValue()

    waitUntil { count == 3 }
  }

  func testQueriesBehaveProperlyAfterOnceCall() {
    let (writer, reader) = randomNodePair()

    waitForSet(["a": 1, "b": 2, "c": 3, "d": 4], at: writer)

    snapshot(of: reader)

    // Now do some queries.
    var startCount = 0
    var defaultCount = 0
    reader.queryOrderedByPriority().queryStarting(atValue: nil, childKey: "d")
      .observe(.childAdded) { _ in startCount += 1 }

    reader.observe(.childAdded) { _ in defaultCount += 1 }

    reader.observe(.childRemoved) { _ in XCTFail("Should not remove any children") }

    waitUntil { startCount == 1 && defaultCount == 4 }
  }

  func testIntegerKeysBehaveNumerically1() {
    let ref = randomNode()
    waitForSet(QueryTests3.integerKeys, at: ref)
    let snap = snapshot(of: ref.queryOrderedByPriority().queryStarting(atValue: nil,
                                                                       childKey: "80"))
    assertEqualValues(snap?.value, ["80": true, "550": true, "600": true], "Got correct result.")
  }

  func testIntegerKeysBehaveNumericallyWithStartAfter() {
    let ref = randomNode()
    waitForSet(QueryTests3.integerKeys, at: ref)
    let snap = snapshot(of: ref.queryOrderedByPriority().queryStarting(afterValue: nil,
                                                                       childKey: "80"))
    assertEqualValues(snap?.value, ["550": true, "600": true], "Got correct result.")
  }

  func testIntegerKeysBehaveNumericallyWithStartAfterOverflow() {
    let ref = randomNode()
    var toSet = QueryTests3.integerKeys
    toSet["a"] = true
    waitForSet(toSet, at: ref)
    let snap = snapshot(of: ref.queryOrderedByPriority()
      .queryStarting(afterValue: nil, childKey: String(Int32.max)))
    assertEqualValues(snap?.value, ["a": true], "Got correct result.")
  }

  func testIntegerKeysBehaveNumericallyWithEndBefore() {
    let ref = randomNode()
    waitForSet(QueryTests3.integerKeys, at: ref)
    let snap = snapshot(of: ref.queryOrderedByPriority().queryEnding(beforeValue: nil,
                                                                     childKey: "80"))
    assertEqualValues(snap?.value, ["1": true, "6": true, "8": true, "50": true, "70": true],
                      "Got correct result.")
  }

  func testIntegerKeysBehaveNumericallyWithEndBeforeWithUnderflow() {
    let ref = randomNode()
    waitForSet(["1": true], at: ref)
    let snap = snapshot(of: ref.queryOrderedByPriority()
      .queryEnding(beforeValue: nil, childKey: String(Int32.min)))
    XCTAssertTrue(snap?.value is NSNull, "\(String(describing: snap?.value)) should be NSNull")
  }

  func testIntegerKeysBehaveNumerically2() {
    let ref = randomNode()
    waitForSet(QueryTests3.integerKeys, at: ref)
    let snap = snapshot(of: ref.queryOrderedByPriority().queryEnding(atValue: nil,
                                                                     childKey: "50"))
    assertEqualValues(snap?.value, ["1": true, "6": true, "8": true, "50": true],
                      "Got correct result.")
  }

  func testIntegerKeysBehaveNumerically3() {
    let ref = randomNode()
    waitForSet(QueryTests3.integerKeys, at: ref)
    let snap = snapshot(of: ref.queryOrderedByPriority()
      .queryStarting(atValue: nil, childKey: "50")
      .queryEnding(atValue: nil, childKey: "80"))
    assertEqualValues(snap?.value, ["50": true, "70": true, "80": true], "Got correct result.")
  }

  func testIntegerKeysBehaveNumericallyWithStartAfterEndAt() {
    let ref = randomNode()
    waitForSet(QueryTests3.integerKeys, at: ref)
    let snap = snapshot(of: ref.queryOrderedByPriority()
      .queryStarting(afterValue: nil, childKey: "50")
      .queryEnding(atValue: nil, childKey: "80"))
    assertEqualValues(snap?.value, ["70": true, "80": true], "Got correct result.")
  }

  func testItemsPulledIntoLimitCorrectly() {
    let ref = randomNode()

    var snaps: [Any] = []

    // Just so everything is cached locally.
    ref.observe(.value) { _ in }

    ref.queryLimited(toLast: 2).observe(.value) { snapshot in
      snaps.append(snapshot.value ?? NSNull())
    }

    ref.setValue([
      "a": [".value": 1, ".priority": 1],
      "b": [".value": 2, ".priority": 2],
      "c": [".value": 3, ".priority": 3],
    ])

    waitForSet(nil, at: ref.child("b"))

    assertEqualValues(snaps, [["b": 2, "c": 3], ["a": 1, "c": 3]], "Incorrect snapshots.")
  }

  func testChildChangedCausesChildRemovedEvent() {
    let ref = randomNode()
    ref.child("l/a").setValue("1", andPriority: "a")
    ref.child("l/b").setValue("2", andPriority: "b")
    let query = ref.child("l").queryOrderedByPriority().queryStarting(atValue: "b")
      .queryEnding(atValue: "d")
    var removed = false
    query.observe(.childRemoved) { snapshot in
      assertEqualValues(snapshot.value, "2", "Incorrect snapshot")
      removed = true
    }

    ref.child("l/b").setValue("4", andPriority: "a")

    waitUntil { removed }
  }

  func testChildChangedCausesChildRemovedEventWithStartAfter() {
    let ref = randomNode()
    ref.child("l/a").setValue("1", andPriority: "a")
    ref.child("l/b").setValue("2", andPriority: "b")
    let query = ref.child("l").queryOrderedByPriority().queryStarting(afterValue: "a")
      .queryEnding(atValue: "d")
    var removed = false
    query.observe(.childRemoved) { snapshot in
      assertEqualValues(snapshot.value, "2", "Incorrect snapshot")
      removed = true
    }

    ref.child("l/b").setValue("4", andPriority: "a")

    waitUntil { removed }
  }

  func testQueryHasRef() {
    let ref = randomNode()
    let query = ref.queryOrderedByKey()
    XCTAssertEqual(query.ref.url, ref.url, "Should have same path")
  }

  func testQuerySnapshotChildrenRespectDefaultOrdering() {
    let (writer, reader) = randomNodePair()

    let list: [String: Any] = [
      "a": [
        "thisvaluefirst": [".value": true, ".priority": 1],
        "name": [".value": "Michael", ".priority": 2],
        "thisvaluelast": [".value": true, ".priority": 3],
      ],
      "b": [
        "thisvaluefirst": [".value": true],
        "name": [".value": "Rob", ".priority": 2],
        "thisvaluelast": [".value": true, ".priority": 3],
      ],
      "c": [
        "thisvaluefirst": [".value": true, ".priority": 1],
        "name": [".value": "Jonny", ".priority": 2],
        "thisvaluelast": [".value": true, ".priority": "somestring"],
      ],
    ]

    waitForSet(list, at: writer)

    guard let snapshot = snapshot(of: reader.queryOrdered(byChild: "name")) else {
      return
    }
    let expectedKeys = ["thisvaluefirst", "name", "thisvaluelast"]
    let expectedNames = ["Jonny", "Michael", "Rob"]

    // Validate that snap.child() resets order to default for child snaps.
    var orderedKeys = children(of: snapshot.childSnapshot(forPath: "b")).map(\.key)
    XCTAssertEqual(expectedKeys, orderedKeys, "Should have matching ordered lists of keys")

    // Validate that snap.forEach() resets ordering to default for child snaps.
    var orderedNames: [Any] = []
    for childSnap in children(of: snapshot) {
      orderedNames.append(childSnap.childSnapshot(forPath: "name").value ?? NSNull())
      orderedKeys = children(of: childSnap).map(\.key)
      XCTAssertEqual(expectedKeys, orderedKeys, "Should have matching ordered lists of keys")
    }
    assertEqualValues(orderedNames, expectedNames, "Should have matching ordered lists of names")
  }

  /// The children of `snapshot`, in the snapshot's order.
  private func children(of snapshot: DataSnapshot) -> [DataSnapshot] {
    return snapshot.children.allObjects.compactMap { $0 as? DataSnapshot }
  }

  func testAddingListensForTheSamePathDoesNotCheckFail() {
    // This bug manifests itself if there's a hierarchy of query listener, default listener and
    // one-time listener underneath. In Java implementation, during one-time listener registration,
    // sync-tree traversal stopped as soon as it found a complete server cache (this is the case for
    // not indexed query view). The problem is that the same traversal was looking for a ancestor
    // default view, and the early exit prevented from finding the default listener above the
    // one-time listener. Event removal code path wasn't removing the listener because it stopped
    // as soon as it found the default view. This left the zombie one-time listener and check
    // failed on the second attempt to create a listener for the same path (asana#61028598952586).

    let ref = randomNode()

    var done = false

    ref.child("child").setValue(["name": "John"])
    ref.queryOrdered(byChild: "name").queryEqual(toValue: "John").observe(.value) { _ in
      done = true
    }
    waitUntil { done }

    snapshot(of: ref.child("child").child("favoriteToy"))

    snapshot(of: ref.child("child").child("favoriteToy"))
  }

  func testGetForEmptyNodeReturnsNull() {
    let ref = randomNode()

    let (_, snapshot) = getData(ref)
    XCTAssertTrue(snapshot?.value is NSNull)
  }

  func testGetInvokesCallbacksOnMainThread() {
    let ref = randomNode()

    var done = false

    ref.getData { _, _ in
      XCTAssertTrue(Thread.isMainThread)
      done = true
    }

    waitUntil { done }
  }

  func testGetForNodeReturnsCorrectValue() {
    let ref = randomNode()

    XCTAssertNil(waitForSet(1, at: ref))

    let (error, snapshot) = getData(ref)
    XCTAssertNil(error)
    assertEqualValues(snapshot?.value, 1)
  }

  func testGetForChildReturnsCorrectValue() {
    let ref = randomNode()

    XCTAssertNil(waitForSet(["a": 1, "b": 2], at: ref))

    let (error, snapshot) = getData(ref.child("a"))
    XCTAssertNil(error)
    assertEqualValues(snapshot?.value, 1)
  }

  func testGetForParentReturnsCorrectValue() {
    let ref = randomNode()

    XCTAssertNil(waitForSet(1, at: ref.child("a")))

    let (error, snapshot) = getData(ref)
    XCTAssertNil(error)
    assertEqualValues(snapshot?.value, ["a": 1])
  }

  func testGetForChildOfObservedNodeReturnsChildValue() {
    let ref = randomNode()

    XCTAssertNil(waitForSet(["a": ["name": "Test"], "b": ["name": "Test2"]], at: ref))

    var observed = false
    ref.observe(.value) { _ in observed = true }

    waitUntil { observed }

    let (error, snapshot) = getData(ref.child("a"))
    XCTAssertNil(error)
    assertEqualValues(snapshot?.value, ["name": "Test"])

    ref.removeAllObservers()
  }

  func testGetForChildOfKeptSyncedNodeReturnsChildValue() {
    let ref = randomNode()

    XCTAssertNil(waitForSet(["a": ["name": "Test"], "b": ["name": "Test2"]], at: ref))

    ref.keepSynced(true)
    // Wait for the synced data to load. The observer is then removed, so only keepSynced keeps the
    // data of ref in memory.
    snapshot(of: ref)

    let (error, snapshot) = getData(ref.child("a"))
    XCTAssertNil(error)
    assertEqualValues(snapshot?.value, ["name": "Test"])

    ref.keepSynced(false)
  }

  func testGetForNodeWithPendingWritesReturnsCorrectValue() {
    let ref = randomNode()

    goOffline(ref)
    ref.setValue(42)

    let (error, snapshot) = getData(ref)
    XCTAssertNil(error)
    assertEqualValues(snapshot?.value, 42)
  }

  func testGetForChildOfPendingWritesReturnsCorrectValue() {
    let ref = randomNode()

    goOffline(ref)
    ref.setValue(["foo": "bar"])

    let (error, snapshot) = getData(ref.child("foo"))
    XCTAssertNil(error)
    assertEqualValues(snapshot?.value, "bar")
  }

  func testGetReturnsErrorForUnknownNodeWhenOffline() {
    let ref = randomNode()

    goOffline(ref)

    let (error, _) = getData(ref)
    XCTAssertNotNil(error)
    XCTAssertEqual((error as NSError?)?.localizedFailureReason, QueryTests3.offlineFailureReason)
  }

  func testGetProbesInMemoryCacheForActiveListenerWhenOffline() {
    let ref = randomNode()

    var done = false

    ref.observe(.value) { snapshot in
      if isEqualValue(snapshot.value, 42) {
        done = true
      }
    }

    ref.setValue(42)

    waitUntil { done }

    goOffline(ref)

    let (error, snapshot) = getData(ref)
    XCTAssertNil(error)
    assertEqualValues(snapshot?.value, 42)

    ref.removeAllObservers()
  }

  func testGetReturnsPersistenceCachedValueWhenOffline() {
    let (writeRef, readRef) = makeWriterAndPersistentReader()

    XCTAssertNil(waitForSet(42, at: writeRef))

    var done = false
    readRef.observe(.value) { snapshot in
      assertEqualValues(snapshot.value, 42)
      done = true
    }

    waitUntil { done }

    readRef.removeAllObservers()

    readRef.database.goOffline()
    let (error, snapshot) = getData(readRef)
    XCTAssertNil(error)
    assertEqualValues(snapshot?.value, 42)
  }

  func testGetThrowsExceptionNewNodeWhenOfflineWithPersistenceEnabled() {
    let db = makeDatabase(persistence: true)

    let readRef = db.reference(withPath: UUID().uuidString)

    db.goOffline()
    let (error, _) = getData(readRef)
    XCTAssertNotNil(error)
    XCTAssertEqual((error as NSError?)?.localizedFailureReason, QueryTests3.offlineFailureReason)
  }

  func testGetUpdatesPersistenceCacheWhenEnabled() {
    let (writeRef, readRef) = makeWriterAndPersistentReader()

    XCTAssertNil(waitForSet(42, at: writeRef))

    let (error, snapshot) = getData(readRef)
    XCTAssertNil(error)
    assertEqualValues(snapshot?.value, 42)

    readRef.database.goOffline()

    var done = false
    readRef.observe(.value) { snapshot in
      assertEqualValues(snapshot.value, 42)
      done = true
    }

    waitUntil { done }
  }

  func testGetSkipsPersistenceCacheWhenOnline() {
    let (writeRef, readRef) = makeWriterAndPersistentReader()

    // Wait for the server to acknowledge the write, so that the reader doesn't see the location
    // before it.
    XCTAssertNil(waitForSet(42, at: writeRef))

    var done = false
    readRef.observe(.value) { snapshot in
      assertEqualValues(snapshot.value, 42)
      done = true
    }

    waitUntil { done }

    readRef.removeAllObservers()

    XCTAssertNil(waitForSet(43, at: writeRef))

    let (error, snapshot) = getData(readRef)
    XCTAssertNil(error)
    assertEqualValues(snapshot?.value, 43)
  }

  func testGetForFilteredQueryDoesNotChangeFilteredListenerAtSameLocation() {
    let ref = randomNode()

    XCTAssertNil(waitForSet(["a": 1, "b": 2, "c": 3, "d": 4, "e": 5,
                             "f": 6, "g": 7, "h": 8, "i": 9, "j": 10], at: ref))

    // Listen to the children from "f" on, like the newest messages of a chat.
    var listening = false
    var listenerChildCounts: [UInt] = []
    let listenQuery = ref.queryOrderedByKey().queryStarting(atValue: "f")
    listenQuery.observe(.value) { snapshot in
      listenerChildCounts.append(snapshot.childrenCount)
      listening = true
    }

    waitUntil { listening }

    // Get the three children before "f", like a page of older messages.
    let getQuery = ref.queryOrderedByKey().queryEnding(beforeValue: "f").queryLimited(toLast: 3)
    let (error, snapshot) = getData(getQuery)
    XCTAssertNil(error)
    assertEqualValues(snapshot?.value, ["c": 3, "d": 4, "e": 5])

    // Any events that the get causes are raised before its completion block runs.
    XCTAssertEqual(listenerChildCounts, [5])
    listenQuery.removeAllObservers()
  }

  // https://github.com/firebase/firebase-ios-sdk/issues/8286
  func testGetForFilteredQueryDoesNotChangeDefaultListenerAtSameLocation() {
    // Without persistence, so that the listener doesn't start with cached data.
    let ref = randomNode(persistence: false)

    XCTAssertNil(waitForSet(["child1": ["name": "child1"], "child2": ["name": "child2"]], at: ref))

    // Start the get before the listener has data, so that the get isn't answered from it. The
    // issue used queryOrdered(byChild:), which the emulator rejects for a get without an index.
    var listening = false
    var done = false
    var listenerChildCounts: [UInt] = []
    ref.observe(.value) { snapshot in
      listenerChildCounts.append(snapshot.childrenCount)
      listening = true
    }
    ref.queryOrderedByKey().queryEqual(toValue: "child2").getData { error, snapshot in
      XCTAssertNil(error)
      assertEqualValues(snapshot?.value, ["child2": ["name": "child2"]])
      done = true
    }

    waitUntil { listening && done }
    XCTAssertEqual(listenerChildCounts, [2])
    ref.removeAllObservers()
  }

  func testGetForFilteredQueryDoesNotChangeListenerBelowLocation() {
    let ref = randomNode()

    XCTAssertNil(waitForSet(["a": 1, "b": 2, "c": 3, "d": 4], at: ref))

    var listening = false
    var listenerValues: [Any] = []
    let childRef = ref.child("a")
    childRef.observe(.value) { snapshot in
      listenerValues.append(snapshot.value ?? NSNull())
      listening = true
    }

    waitUntil { listening }

    // The result of the get doesn't include the observed child.
    let (error, snapshot) = getData(ref.queryOrderedByKey().queryLimited(toLast: 2))
    XCTAssertNil(error)
    assertEqualValues(snapshot?.value, ["c": 3, "d": 4])

    assertEqualValues(listenerValues, [1])
    childRef.removeAllObservers()
  }

  func testGetForFilteredQueryDoesNotOverwritePersistenceCache() {
    let (writeRef, readRef) = makeWriterAndPersistentReader()
    let value: [String: Any] = ["a": 1, "b": 2, "c": 3, "d": 4]

    XCTAssertNil(waitForSet(value, at: writeRef))

    // Caches the whole value of the location.
    var (error, snapshot) = getData(readRef)
    XCTAssertNil(error)
    assertEqualValues(snapshot?.value, value)

    (error, snapshot) = getData(readRef.queryOrderedByKey().queryLimited(toLast: 2))
    XCTAssertNil(error)
    assertEqualValues(snapshot?.value, ["c": 3, "d": 4])

    readRef.database.goOffline()

    // While offline, the value comes from the persistence cache.
    let offlineSnapshot = self.snapshot(of: readRef)
    assertEqualValues(offlineSnapshot?.value, value)
  }
}
