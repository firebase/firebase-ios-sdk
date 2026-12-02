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

/// Tests of queries ordered by child, key, and value. Ported from `FOrderByTests.m`.
final class OrderByTests: DatabaseTestCase {
  func testCanDefineAndUseAnIndex() {
    let ref = randomNode()

    let users: [[String: Any]] = [
      ["name": "Andrew", "nuggets": 35],
      ["name": "Rob", "nuggets": 40],
      ["name": "Greg", "nuggets": 38],
    ]

    var setCount = 0
    for user in users {
      ref.childByAutoId().setValue(user) { _, _ in
        setCount += 1
      }
    }

    waitUntil { setCount == users.count }

    var byNuggets: [String] = []
    ref.queryOrdered(byChild: "nuggets").observe(.childAdded) { snapshot in
      let user = snapshot.value as? [String: Any]
      byNuggets.append(user?["name"] as? String ?? "")
    }

    waitUntil { byNuggets.count == users.count }

    XCTAssertEqual(byNuggets, ["Andrew", "Greg", "Rob"], "Correct by-nugget ordering.")
  }

  func testCanDefineAndUseDeepIndex() {
    let ref = randomNode()

    let users: [[String: Any]] = [
      ["name": "Andrew", "deep": ["nuggets": 35]],
      ["name": "Rob", "deep": ["nuggets": 40]],
      ["name": "Greg", "deep": ["nuggets": 38]],
    ]

    var setCount = 0
    for user in users {
      ref.childByAutoId().setValue(user) { _, _ in
        setCount += 1
      }
    }

    waitUntil { setCount == users.count }

    var byNuggets: [String] = []
    ref.queryOrdered(byChild: "deep/nuggets").observe(.childAdded) { snapshot in
      let user = snapshot.value as? [String: Any]
      byNuggets.append(user?["name"] as? String ?? "")
    }

    waitUntil { byNuggets.count == users.count }

    XCTAssertEqual(byNuggets, ["Andrew", "Greg", "Rob"], "Correct by-nugget ordering.")
  }

  func testCanUsaAFallbackThenDefineTheSpecifiedIndex() {
    let (reader, writer) = randomNodePair()

    let foo1: [String: Any] = [
      "a": ["order": 2, "foo": 1],
      "b": ["order": 0],
      "c": ["order": 1, "foo": false],
      "d": ["order": 3, "foo": "hello"],
    ]

    let fooE: [String: Any] = ["order": 1.5, "foo": true]
    let fooF: [String: Any] = ["order": 4, "foo": ["bar": "baz"]]

    waitForSet(foo1, at: writer)

    var snaps: [Any?] = []
    reader.queryOrdered(byChild: "order").queryLimited(toLast: 2).observe(.value) { snapshot in
      snaps.append(snapshot.value)
    }
    waitUntil { snaps.count == 1 }

    var expected: [String: Any] = [
      "d": ["order": 3, "foo": "hello"],
      "a": ["order": 2, "foo": 1],
    ]
    assertEqualValues(snaps.first ?? nil, expected, "Got correct result")

    waitForSet(fooE, at: writer.child("e"))

    waitForRoundTrip(reader)
    XCTAssertEqual(snaps.count, 1, "Should still have one event.")

    waitForSet(fooF, at: writer.child("f"))

    waitForRoundTrip(reader)
    XCTAssertEqual(snaps.count, 2, "Should have gotten another event.")
    expected = ["f": fooF, "d": ["order": 3, "foo": "hello"]]
    if snaps.count >= 2 {
      assertEqualValues(snaps[1], expected, "Correct event.")
    }
  }

  func testSnapshotsAreIteratedInOrder() {
    let ref = randomNode()

    let initial: [String: Any] = [
      "alex": ["nuggets": 60],
      "rob": ["nuggets": 56],
      "vassili": ["nuggets": 55.5],
      "tony": ["nuggets": 52],
      "greg": ["nuggets": 52],
    ]

    let expectedOrder = ["greg", "tony", "vassili", "rob", "alex"]
    let expectedPrevNames: [String?] = [nil, "greg", "tony", "vassili", "rob"]

    checkOrder(of: ref.queryOrdered(byChild: "nuggets"), at: ref, afterSetting: initial,
               expectedOrder: expectedOrder, expectedPrevNames: expectedPrevNames)
  }

  func testSnapshotsAreIteratedInOrderForValueIndex() {
    let ref = randomNode()

    let initial: [String: Any] = [
      "alex": 60, "rob": 56, "vassili": 55.5, "tony": 52, "greg": 52,
    ]

    let expectedOrder = ["greg", "tony", "vassili", "rob", "alex"]
    let expectedPrevNames: [String?] = [nil, "greg", "tony", "vassili", "rob"]

    checkOrder(of: ref.queryOrderedByValue(), at: ref, afterSetting: initial,
               expectedOrder: expectedOrder, expectedPrevNames: expectedPrevNames)
  }

  func testFiresChildMovedEvents() {
    let ref = randomNode()

    let initial: [String: Any] = [
      "alex": ["nuggets": 60],
      "rob": ["nuggets": 56],
      "vassili": ["nuggets": 55.5],
      "tony": ["nuggets": 52],
      "greg": ["nuggets": 52],
    ]

    let orderedRef = ref.queryOrdered(byChild: "nuggets")

    var moved = false
    orderedRef.observe(.childMoved, andPreviousSiblingKeyWith: { snapshot, prevName in
      moved = true
      XCTAssertEqual(snapshot.key, "greg")
      XCTAssertEqual(prevName, "rob")
      assertEqualValues(snapshot.value, ["nuggets": 57])
    })

    ref.setValue(initial)
    ref.child("greg/nuggets").setValue(57)
    waitUntil { moved }
  }

  func testDefineMultipleIndexesAtALocation() {
    let (reader, writer) = randomNodePair()

    let foo1: [String: Any] = [
      "a": ["order": 2, "foo": 2],
      "b": ["order": 0],
      "c": ["order": 1, "foo": false],
      "d": ["order": 3, "foo": "hello"],
    ]

    waitForSet(foo1, at: writer)

    let fooOrder = reader.queryOrdered(byChild: "foo")
    let orderOrder = reader.queryOrdered(byChild: "order")
    var fooSnaps: [Any?] = []
    var orderSnaps: [Any?] = []

    fooOrder.queryStarting(atValue: nil).queryEnding(atValue: 1).observe(.value) { snapshot in
      fooSnaps.append(snapshot.value)
    }

    orderOrder.queryLimited(toLast: 2).observe(.value) { snapshot in
      orderSnaps.append(snapshot.value)
    }

    waitUntil { fooSnaps.count == 1 && orderSnaps.count == 1 }

    var expected: [String: Any] = ["b": ["order": 0], "c": ["order": 1, "foo": false]]
    assertEqualValues(fooSnaps.first ?? nil, expected)

    expected = [
      "d": ["order": 3, "foo": "hello"],
      "a": ["order": 2, "foo": 2],
    ]
    assertEqualValues(orderSnaps.first ?? nil, expected)

    writer.child("a").setValue(["order": -1, "foo": 1])

    let updated = waitUntil { fooSnaps.count == 2 && orderSnaps.count == 2 }
    guard updated else {
      return
    }

    expected = [
      "a": ["order": -1, "foo": 1],
      "b": ["order": 0],
      "c": ["order": 1, "foo": false],
    ]
    assertEqualValues(fooSnaps[1], expected)

    expected = ["d": ["order": 3, "foo": "hello"], "c": ["order": 1, "foo": false]]
    assertEqualValues(orderSnaps[1], expected)
  }

  func testCallbackRemovalWorks() {
    let ref = randomNode()

    var reads = 0
    let fooHandle = ref.queryOrdered(byChild: "foo").observe(.value) { _ in
      reads += 1
    }

    ref.queryOrdered(byChild: "bar").observe(.value) { _ in
      reads += 1
    }

    let bazHandle = ref.queryOrdered(byChild: "baz").observe(.value) { _ in
      reads += 1
    }

    ref.observe(.value) { _ in
      reads += 1
    }

    waitForSet(1, at: ref)

    XCTAssertEqual(reads, 4)

    ref.removeObserver(withHandle: fooHandle)
    waitForSet(2, at: ref)
    XCTAssertEqual(reads, 7)

    // Should be a no-op, resulting in 3 more reads.
    ref.queryOrdered(byChild: "foo").removeObserver(withHandle: bazHandle)
    waitForSet(3, at: ref)
    XCTAssertEqual(reads, 10)

    ref.queryOrdered(byChild: "bar").removeAllObservers()
    waitForSet(4, at: ref)
    XCTAssertEqual(reads, 12)

    // Now, remove everything.
    ref.removeAllObservers()
    waitForSet(5, at: ref)
    XCTAssertEqual(reads, 12)
  }

  func testChildAddedEventsAreInTheCorrectOrder() {
    let ref = randomNode()

    let initial: [String: Any] = ["a": ["value": 5], "c": ["value": 3]]

    var added: [String] = []
    ref.queryOrdered(byChild: "value").observe(.childAdded) { snapshot in
      added.append(snapshot.key)
    }
    ref.setValue(initial)

    waitUntil { added.count == 2 }
    XCTAssertEqual(added, ["c", "a"])

    ref.updateChildValues(["b": ["value": 4], "d": ["value": 2]])

    waitUntil { added.count == 4 }
    XCTAssertEqual(added, ["c", "a", "d", "b"])
  }

  func testCanUseKeyIndex() {
    let ref = randomNode()

    let data: [String: Any] = [
      "a": [".priority": 10, ".value": "a"],
      "b": [".priority": 5, ".value": "b"],
      "c": [".priority": 20, ".value": "c"],
      "d": [".priority": 7, ".value": "d"],
      "e": [".priority": 30, ".value": "e"],
      "f": [".priority": 8, ".value": "f"],
    ]

    waitForSet(data, at: ref)

    let snapshot = snapshot(of: ref.queryOrderedByKey().queryStarting(atValue: "c"))
    XCTAssertEqual(childKeys(of: snapshot), ["c", "d", "e", "f"])

    var keys: [String] = []
    ref.queryOrderedByKey().queryLimited(toLast: 5).observe(.value) { snapshot in
      keys.append(contentsOf: childKeys(of: snapshot))
    }

    waitUntil { keys.count == 5 }
    XCTAssertEqual(keys, ["b", "c", "d", "e", "f"])
  }

  func testQueriesWorkOnLeafNodes() {
    let ref = randomNode()

    waitForSet("leaf-node", at: ref)

    let snapshot = snapshot(of: ref.queryOrdered(byChild: "foo").queryLimited(toLast: 1))
    XCTAssertTrue(snapshot?.value is NSNull)
  }

  func testUpdatesForUnindexedQuery() {
    let (reader, writer) = randomNodePair()

    let value: [String: Any] = [
      "one": ["index": 1, "value": "one"],
      "two": ["index": 2, "value": "two"],
      "three": ["index": 3, "value": "three"],
    ]
    waitForSet(value, at: writer)

    var done = false

    var snapshots: [Any?] = []

    reader.queryOrdered(byChild: "index").queryLimited(toLast: 2).observe(.value) { snapshot in
      snapshots.append(snapshot.value)
      done = true
    }

    waitUntil { done }

    var expected: [String: Any] = [
      "two": ["index": 2, "value": "two"],
      "three": ["index": 3, "value": "three"],
    ]

    XCTAssertEqual(snapshots.count, 1)
    assertEqualValues(snapshots.first ?? nil, expected)

    done = false
    writer.child("one/index").setValue(4)

    waitUntil { done }

    expected = [
      "one": ["index": 4, "value": "one"],
      "three": ["index": 3, "value": "three"],
    ]
    XCTAssertEqual(snapshots.count, 2)
    if snapshots.count >= 2 {
      assertEqualValues(snapshots[1], expected)
    }
  }

  func testServerRespectsKeyIndex() {
    let (writer, reader) = randomNodePair()

    let initial: [String: Any] = ["a": 1, "b": 2, "c": 3]

    // If the server doesn't respect the index, it will send down limited data, but with no offset,
    // so the expected and actual data don't match.
    let query = reader.queryOrderedByKey().queryStarting(atValue: "b").queryLimited(toFirst: 2)

    checkChildren(of: query, afterSetting: initial, at: writer, expectedChildren: ["b", "c"])
  }

  func testServerRespectsValueIndex() {
    let (writer, reader) = randomNodePair()

    let initial: [String: Any] = ["a": 1, "c": 2, "b": 3]

    // If the server doesn't respect the index, it will send down limited data, but with no offset,
    // so the expected and actual data don't match.
    let query = reader.queryOrderedByValue().queryStarting(atValue: 2).queryLimited(toFirst: 2)

    checkChildren(of: query, afterSetting: initial, at: writer, expectedChildren: ["c", "b"])
  }

  func testDeepUpdatesWorkWithQueries() {
    let (writer, reader) = randomNodePair()

    let initial: [String: Any] = [
      "a": ["data": "foo", "idx": true],
      "b": ["data": "bar", "idx": true],
      "c": ["data": "baz", "idx": false],
    ]
    waitForSet(initial, at: writer)

    let query = reader.queryOrdered(byChild: "idx").queryEqual(toValue: true)

    var expected: [String: Any] = [
      "a": ["data": "foo", "idx": true],
      "b": ["data": "bar", "idx": true],
    ]

    waitForExportValueOf(query, toBe: expected)

    let update: [String: Any] = ["a/idx": false, "b/data": "blah", "c/idx": true]
    waitForUpdate(update, at: writer)

    expected = [
      "b": ["data": "blah", "idx": true],
      "c": ["data": "baz", "idx": true],
    ]
    waitForExportValueOf(query, toBe: expected)
  }

  func testServerRespectsDeepIndex() {
    let (writer, reader) = randomNodePair()

    let initial: [String: Any] = [
      "a": ["deep": ["index": 1]],
      "c": ["deep": ["index": 2]],
      "b": ["deep": ["index": 3]],
    ]

    // If the server doesn't respect the index, it will send down limited data, but with no offset,
    // so the expected and actual data don't match.
    let query = reader.queryOrdered(byChild: "deep/index").queryStarting(atValue: 2)
      .queryLimited(toFirst: 2)

    checkChildren(of: query, afterSetting: initial, at: writer, expectedChildren: ["c", "b"])
  }

  func testStartAtEndAtWorksWithValueIndex() {
    let ref = randomNode()

    let initial: [String: Any] = [
      "alex": 60, "rob": 56, "vassili": 55.5, "tony": 52, "greg": 52,
    ]

    let expectedOrder = ["tony", "vassili", "rob"]
    let expectedPrevNames: [String?] = [nil, "tony", "vassili"]

    let orderedRef = ref.queryOrderedByValue().queryStarting(atValue: 52, childKey: "tony")
      .queryEnding(atValue: 59)

    checkOrder(of: orderedRef, at: ref, afterSetting: initial,
               expectedOrder: expectedOrder, expectedPrevNames: expectedPrevNames)
  }

  func testRemovingDefaultListenerRemovesNonDefaultListenWithLoadsAllData() {
    let ref = randomNode()

    let initialData = ["key": "value"]
    waitForSet(initialData, at: ref)

    ref.queryOrderedByKey().observe(.value) { _ in }
    ref.observe(.value) { _ in }

    // Should remove both listeners and should remove the listen sent to the server.
    ref.removeAllObservers()

    // This used to crash because a listener for `ref.queryOrderedByKey()` existed already.
    let snapshot = snapshot(of: ref.queryOrderedByKey())
    assertEqualValues(snapshot?.value, initialData)
  }

  // MARK: - Helpers

  /// Waits until `query`'s value in export format (with priorities) is `expected`.
  ///
  /// The shared `waitForExportValue(of:toBe:)` reads `valueInExportFormat` without calling it, so
  /// it compares a method reference instead of the value.
  private func waitForExportValueOf(_ query: DatabaseQuery, toBe expected: Any?,
                                    file: StaticString = #filePath, line: UInt = #line) {
    var value: Any?
    let handle = query.observe(.value) { value = $0.valueInExportFormat() }
    waitUntil("value is \(String(describing: value)), expected \(String(describing: expected))",
              file: file, line: line) { isEqualValue(value, expected) }
    query.removeObserver(withHandle: handle)
  }

  /// Observes `query`'s value and child added events, sets `initial` at `ref`, and checks that the
  /// value's children and the child added events are in `expectedOrder`, with
  /// `expectedPrevNames` as the previous sibling keys.
  private func checkOrder(of query: DatabaseQuery, at ref: DatabaseReference,
                          afterSetting initial: [String: Any], expectedOrder: [String],
                          expectedPrevNames: [String?], file: StaticString = #filePath,
                          line: UInt = #line) {
    var valueOrder: [String] = []
    var addedOrder: [String] = []
    var addedPrevNames: [String?] = []

    query.observe(.value) { snapshot in
      valueOrder.append(contentsOf: childKeys(of: snapshot))
    }

    query.observe(.childAdded, andPreviousSiblingKeyWith: { snapshot, prevName in
      addedOrder.append(snapshot.key)
      addedPrevNames.append(prevName)
    })

    ref.setValue(initial)
    waitUntil(file: file, line: line) {
      addedOrder.count == expectedOrder.count && valueOrder.count == expectedOrder.count
    }

    XCTAssertEqual(addedOrder, expectedOrder, "child_added events in correct order.",
                   file: file, line: line)
    XCTAssertEqual(addedPrevNames, expectedPrevNames,
                   "Got correct prevnames for child_added events.", file: file, line: line)
    XCTAssertEqual(valueOrder, expectedOrder, "enumerated snapshot children in correct order.",
                   file: file, line: line)
  }

  /// Sets `initial` at `writer`, waits for the server to acknowledge it, and checks that the first
  /// value of `query` has `expectedChildren`, in order.
  private func checkChildren(of query: DatabaseQuery, afterSetting initial: [String: Any],
                             at writer: DatabaseReference, expectedChildren: [String],
                             file: StaticString = #filePath, line: UInt = #line) {
    waitForSet(initial, at: writer, file: file, line: line)

    var children: [String] = []

    var done = false
    query.observe(.value) { snapshot in
      children.append(contentsOf: childKeys(of: snapshot))
      done = true
    }

    waitUntil(file: file, line: line) { done }

    XCTAssertEqual(children, expectedChildren, "Got correct children", file: file, line: line)
  }
}

/// The keys of the snapshot's children, in order.
private func childKeys(of snapshot: DataSnapshot?) -> [String] {
  guard let snapshot else {
    return []
  }
  return snapshot.children.compactMap { ($0 as? DataSnapshot)?.key }
}
