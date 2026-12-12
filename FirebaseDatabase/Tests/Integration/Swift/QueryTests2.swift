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

import DatabaseIntegrationSupport
import FirebaseDatabase
import Foundation
import XCTest

/// Tests of queries: ranges with priorities and names, `equalTo`, previous sibling keys, limits,
/// listen deduplication, and queries on overlapping locations. Ported from the middle part of
/// `FIRDatabaseQueryTests.m`, from `testStartAtPriorityAndEndBeforePriorityWorkWithServerData`
/// through `testHandlesOnceCalledOnNodeWithDefaultListener`. `QueryTests` and `QueryTests3` port
/// the rest.
final class QueryTests2: DatabaseTestCase {
  /// Four children with string priorities in the reverse order of their keys.
  private let reversedStringPriorities: [String: Any] = [
    "a": [".value": 1, ".priority": "z"],
    "b": [".value": 2, ".priority": "y"],
    "c": [".value": 3, ".priority": "x"],
    "d": [".value": 4, ".priority": "w"],
  ]

  /// Four children, two with priority 1 and two with priority 2.
  private let pairedPriorities: [String: Any] = [
    "a": [".value": 1, ".priority": 1],
    "b": [".value": 2, ".priority": 1],
    "c": [".value": 3, ".priority": 2],
    "d": [".value": 4, ".priority": 2],
  ]

  /// Four children, two with priority 1 and two with priority 2, where the keys with the lower
  /// priority sort after the others.
  private let pairedPriorities2: [String: Any] = [
    "c": [".value": 3, ".priority": 1],
    "d": [".value": 4, ".priority": 1],
    "a": [".value": 1, ".priority": 2],
    "b": [".value": 2, ".priority": 2],
  ]

  /// Children without priorities (which sort first), with numeric priorities, and with a string
  /// priority. A dictionary can't hold nil, so the children without priorities leave it out.
  private let mixedPriorities: [String: Any] = [
    "a": 0,
    "b": 1,
    "c": [".priority": 2, ".value": 2],
    "d": [".priority": 3, ".value": 3],
    "e": [".priority": "hi", ".value": 4],
  ]

  /// Scores with matching priorities, except for Fred, who has no priority.
  private let scores: [String: Any] = [
    "Vikrum": [".priority": 1000, "score": 1000, "name": "Vikrum"],
    "Mike": [".priority": 500, "score": 500, "name": "Mike"],
    "Andrew": [".priority": 50, "score": 50, "name": "Andrew"],
    "James": [".priority": 7, "score": 7, "name": "James"],
    "Sally": [".priority": -7, "score": -7, "name": "Sally"],
    "Fred": ["score": 0, "name": "Fred"],
  ]

  // MARK: - Ranges with priorities and names

  func testStartAtPriorityAndEndBeforePriorityWorkWithServerData() {
    let ref = randomNode()
    waitForSet(reversedStringPriorities, at: ref)

    let expectations = QueryExpectations()
    expectations.add(ref.queryOrderedByPriority().queryStarting(atValue: "w")
      .queryEnding(beforeValue: "y"), expecting: ["c": 3, "d": 4])
    expectations.add(ref.queryOrderedByPriority().queryStarting(atValue: "x")
      .queryEnding(beforeValue: "z"), expecting: ["b": 2, "c": 3])
    expectations.add(ref.queryOrderedByPriority().queryStarting(atValue: "z")
      .queryEnding(beforeValue: "z"), expecting: [:])
    expectations.add(ref.queryOrderedByPriority().queryStarting(atValue: "w")
      .queryEnding(beforeValue: "w"), expecting: [:])

    var nullSnap: Any? = "dummy"
    ref.queryOrderedByPriority().queryStarting(atValue: "a").queryEnding(beforeValue: "c")
      .observe(.value) { nullSnap = $0.value }

    waitUntil { expectations.isReady && nullSnap is NSNull }
    expectations.validate()
  }

  func testStartAtAndEndAtPriorityAndNameWork() {
    let ref = randomNode()
    let expectations = QueryExpectations()

    var query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "a")
      .queryEnding(atValue: 2, childKey: "d")
    expectations.add(query, expecting: ["a": 1, "b": 2, "c": 3, "d": 4])

    query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "b")
      .queryEnding(atValue: 2, childKey: "c")
    expectations.add(query, expecting: ["b": 2, "c": 3])

    query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "c")
      .queryEnding(atValue: 2)
    expectations.add(query, expecting: ["c": 3, "d": 4])

    ref.setValue(pairedPriorities)

    waitUntil { expectations.isReady }
    expectations.validate()
  }

  func testStartAfterAndEndAtPriorityAndNameWork() {
    let ref = randomNode()
    let expectations = QueryExpectations()

    var query = ref.queryOrderedByPriority().queryStarting(afterValue: 1, childKey: "a")
      .queryEnding(atValue: 2, childKey: "d")
    expectations.add(query, expecting: ["b": 2, "c": 3, "d": 4])

    query = ref.queryOrderedByPriority().queryStarting(afterValue: 1, childKey: "b")
      .queryEnding(atValue: 2, childKey: "c")
    expectations.add(query, expecting: ["c": 3])

    query = ref.queryOrderedByPriority().queryStarting(afterValue: 1, childKey: "c")
      .queryEnding(atValue: 2)
    expectations.add(query, expecting: ["c": 3, "d": 4])

    ref.setValue(pairedPriorities)

    waitUntil { expectations.isReady }
    expectations.validate()
  }

  func testStartAtAndEndBeforePriorityAndNameWork() {
    let ref = randomNode()
    let expectations = QueryExpectations()

    var query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "a")
      .queryEnding(beforeValue: 2, childKey: "d")
    expectations.add(query, expecting: ["a": 1, "b": 2, "c": 3])

    query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "b")
      .queryEnding(beforeValue: 2, childKey: "c")
    expectations.add(query, expecting: ["b": 2])

    query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "c")
      .queryEnding(beforeValue: 2)
    expectations.add(query, expecting: [:])

    ref.setValue(pairedPriorities)

    waitUntil { expectations.isReady }
    expectations.validate()
  }

  func testStartAtAndEndAtPriorityAndNameWorkWithServerData() {
    let ref = randomNode()
    waitForSet(pairedPriorities, at: ref)

    let expectations = QueryExpectations()

    var query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "a")
      .queryEnding(atValue: 2, childKey: "d")
    expectations.add(query, expecting: ["a": 1, "b": 2, "c": 3, "d": 4])

    query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "b")
      .queryEnding(atValue: 2, childKey: "c")
    expectations.add(query, expecting: ["b": 2, "c": 3])

    query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "c")
      .queryEnding(atValue: 2)
    expectations.add(query, expecting: ["c": 3, "d": 4])

    waitUntil { expectations.isReady }
    expectations.validate()
  }

  func testStartAfterAndEndAtPriorityAndNameWorkWithServerData() {
    let ref = randomNode()
    waitForSet(pairedPriorities, at: ref)

    let expectations = QueryExpectations()

    var query = ref.queryOrderedByPriority().queryStarting(afterValue: 1, childKey: "a")
      .queryEnding(atValue: 2, childKey: "d")
    expectations.add(query, expecting: ["b": 2, "c": 3, "d": 4])

    query = ref.queryOrderedByPriority().queryStarting(afterValue: 1, childKey: "b")
      .queryEnding(atValue: 2, childKey: "c")
    expectations.add(query, expecting: ["c": 3])

    query = ref.queryOrderedByPriority().queryStarting(afterValue: 1, childKey: "c")
      .queryEnding(atValue: 2)
    expectations.add(query, expecting: ["c": 3, "d": 4])

    waitUntil { expectations.isReady }
    expectations.validate()
  }

  func testStartAtAndEndBeforePriorityAndNameWorkWithServerData() {
    let ref = randomNode()
    waitForSet(pairedPriorities, at: ref)

    let expectations = QueryExpectations()

    var query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "a")
      .queryEnding(beforeValue: 2, childKey: "d")
    expectations.add(query, expecting: ["a": 1, "b": 2, "c": 3])

    query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "b")
      .queryEnding(beforeValue: 2, childKey: "c")
    expectations.add(query, expecting: ["b": 2])

    query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "c")
      .queryEnding(beforeValue: 2)
    expectations.add(query, expecting: [:])

    waitUntil { expectations.isReady }
    expectations.validate()
  }

  func testStartAtAndEndAtPriorityAndNameWork2() {
    let ref = randomNode()
    let expectations = QueryExpectations()

    var query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "c")
      .queryEnding(atValue: 2, childKey: "b")
    expectations.add(query, expecting: ["a": 1, "b": 2, "c": 3, "d": 4])

    query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "d")
      .queryEnding(atValue: 2, childKey: "a")
    expectations.add(query, expecting: ["d": 4, "a": 1])

    query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "e")
      .queryEnding(atValue: 2)
    expectations.add(query, expecting: ["a": 1, "b": 2])

    ref.setValue(pairedPriorities2)

    waitUntil { expectations.isReady }
    expectations.validate()
  }

  func testStartAtAndEndAtPriorityAndNameWorkWithServerData2() {
    let ref = randomNode()
    waitForSet(pairedPriorities2, at: ref)

    let expectations = QueryExpectations()

    var query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "c")
      .queryEnding(atValue: 2, childKey: "b")
    expectations.add(query, expecting: ["a": 1, "b": 2, "c": 3, "d": 4])

    query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "d")
      .queryEnding(atValue: 2, childKey: "a")
    expectations.add(query, expecting: ["d": 4, "a": 1])

    query = ref.queryOrderedByPriority().queryStarting(atValue: 1, childKey: "e")
      .queryEnding(atValue: 2)
    expectations.add(query, expecting: ["a": 1, "b": 2])

    waitUntil { expectations.isReady }
    expectations.validate()
  }

  // MARK: - equalTo

  func testEqualToPriorityWorks() {
    let ref = randomNode()
    let expectations = QueryExpectations()

    expectations.add(ref.queryOrderedByPriority().queryEqual(toValue: "w"), expecting: ["d": 4])

    var nullSnap: Any? = "dummy"
    ref.queryOrderedByPriority().queryEqual(toValue: "c").observe(.value) { nullSnap = $0.value }

    ref.setValue(reversedStringPriorities)

    waitUntil { expectations.isReady && nullSnap is NSNull }
    expectations.validate()
  }

  func testEqualToPriorityWorksWithServerData() {
    let ref = randomNode()
    waitForSet(reversedStringPriorities, at: ref)

    let expectations = QueryExpectations()

    expectations.add(ref.queryOrderedByPriority().queryEqual(toValue: "w"), expecting: ["d": 4])

    var nullSnap: Any? = "dummy"
    ref.queryOrderedByPriority().queryEqual(toValue: "c").observe(.value) { nullSnap = $0.value }

    waitUntil { expectations.isReady && nullSnap is NSNull }
    expectations.validate()
  }

  func testEqualToPriorityAndNameWorks() {
    let ref = randomNode()
    let expectations = QueryExpectations()

    let query = ref.queryOrderedByPriority().queryEqual(toValue: 1, childKey: "a")
    expectations.add(query, expecting: ["a": 1])

    var nullSnap: Any? = "dummy"
    ref.queryOrderedByPriority().queryEqual(toValue: "1", childKey: "z")
      .observe(.value) { nullSnap = $0.value }

    ref.setValue(pairedPriorities)

    waitUntil { expectations.isReady && nullSnap is NSNull }
    expectations.validate()
  }

  func testEqualToPriorityAndNameWorksWithServerData() {
    let ref = randomNode()
    waitForSet(pairedPriorities, at: ref)

    let expectations = QueryExpectations()

    let query = ref.queryOrderedByPriority().queryEqual(toValue: 1, childKey: "a")
    expectations.add(query, expecting: ["a": 1])

    var nullSnap: Any? = "dummy"
    ref.queryOrderedByPriority().queryEqual(toValue: "1", childKey: "z")
      .observe(.value) { nullSnap = $0.value }

    waitUntil { expectations.isReady && nullSnap is NSNull }
    expectations.validate()
  }

  // MARK: - Previous sibling keys

  func testPrevNameWorks() {
    let ref = randomNode()

    var added: [String] = []
    ref.queryLimited(toLast: 2).observe(.childAdded, andPreviousSiblingKeyWith: { snapshot, prev in
      added.append(snapshot.key)
      added.append(prev ?? "null")
    })

    ref.child("a").setValue(1)
    waitUntil("added is \(added)") { added == ["a", "null"] }

    added.removeAll()

    ref.child("c").setValue(3)
    waitUntil("added is \(added)") { added == ["c", "a"] }

    added.removeAll()

    ref.child("b").setValue(2)
    waitUntil("added is \(added)") { added == ["b", "null"] }

    added.removeAll()

    ref.child("d").setValue(3)
    waitUntil("added is \(added)") { added == ["d", "c"] }
  }

  // Dropping some of the server data tests here, around prevName. They don't really test anything
  // new, and mostly don't even test server data.

  func testPrevNameWorksWithMoves() {
    let ref = randomNode()

    var moved: [String] = []
    ref.queryLimited(toLast: 2).observe(.childMoved, andPreviousSiblingKeyWith: { snapshot, prev in
      moved.append(snapshot.key)
      moved.append(prev ?? "null")
    })

    ref.setValue([
      "a": [".value": "a", ".priority": 10],
      "b": [".value": "b", ".priority": 20],
      "c": [".value": "c", ".priority": 30],
      "d": [".value": "d", ".priority": 40],
    ])

    waitForSetPriority(50, at: ref.child("c"))
    XCTAssertEqual(moved, ["c", "d"], "Expected changed node and prevChild")

    moved.removeAll()
    waitForSetPriority(35, at: ref.child("c"))
    XCTAssertEqual(moved, ["c", "null"], "Expected changed node and prevChild")

    moved.removeAll()
    waitForSetPriority(33, at: ref.child("b"))
    XCTAssertEqual(moved, [], "Expected changed node and prevChild to be empty")
  }

  // MARK: - Limits

  func testLocalEvents() {
    let ref = randomNode()

    var events: [String] = []
    ref.queryLimited(toLast: 2).observe(.childAdded) { snapshot in
      events.append("\(snapshot.value ?? NSNull()) added")
    }
    ref.queryLimited(toLast: 2).observe(.childRemoved) { snapshot in
      events.append("\(snapshot.value ?? NSNull()) removed")
    }

    var ready = false
    for i in 0 ..< 5 {
      ref.childByAutoId().setValue(i) { _, _ in
        if i == 4 {
          ready = true
        }
      }
    }
    waitUntil { ready }

    let expected = [
      "0 added", "1 added", "0 removed", "2 added", "1 removed", "3 added", "2 removed", "4 added",
    ]
    XCTAssertEqual(events, expected, "Expecting window to stay at two nodes")
  }

  func testRemoteEvents() {
    let (writer, reader) = randomNodePair()

    var events: [String] = []
    reader.queryLimited(toLast: 2).observe(.childAdded) { snapshot in
      events.append("\(snapshot.value ?? NSNull()) added")
    }
    reader.queryLimited(toLast: 2).observe(.childRemoved) { snapshot in
      let oldEvent = "\(snapshot.value ?? NSNull()) added"
      events.removeAll { $0 == oldEvent }
    }

    for i in 0 ..< 5 {
      writer.childByAutoId().setValue(i)
    }

    waitUntil("events are \(events)") { events == ["3 added", "4 added"] }
  }

  func testLimitOnEmptyNodeFiresValue() {
    let ref = randomNode()

    var ready = false
    ref.queryLimited(toLast: 1).observe(.value) { _ in ready = true }

    waitUntil { ready }
  }

  func testFilteringToNullPriorities() {
    let ref = randomNode()
    ref.setValue(mixedPriorities)

    var ready = false
    ref.queryOrderedByPriority().queryStarting(atValue: nil).queryEnding(atValue: nil)
      .observe(.value) { snapshot in
        assertEqualValues(snapshot.value, ["a": 0, "b": 1], "Expected only null priority keys")
        ready = true
      }

    waitUntil { ready }
  }

  func testNullPrioritiesIncludedInEndAt() {
    let ref = randomNode()
    ref.setValue(mixedPriorities)

    var ready = false
    ref.queryOrderedByPriority().queryEnding(atValue: 2).observe(.value) { snapshot in
      assertEqualValues(snapshot.value, ["a": 0, "b": 1, "c": 2], "Expected up to priority 2")
      ready = true
    }

    waitUntil { ready }
  }

  func testNullPrioritiesIncludedInEndBefore() {
    let ref = randomNode()
    ref.setValue(mixedPriorities)

    var ready = false
    ref.queryOrderedByPriority().queryEnding(beforeValue: 2).observe(.value) { snapshot in
      assertEqualValues(snapshot.value, ["a": 0, "b": 1], "Expected up to priority 2")
      ready = true
    }

    waitUntil { ready }
  }

  // MARK: - Listen deduplication

  func testDedupesListensOnChild() {
    let ref = randomNode()
    XCTAssertEqual(listens(under: ref), [], "No Listens yet")

    ref.child("a").observe(.value) { _ in }
    XCTAssertEqual(listens(under: ref), [.defaultQuery(at: "/a")], "Expected child listener")

    ref.observe(.value) { _ in }
    XCTAssertEqual(listens(under: ref), [.defaultQuery(at: "/")], "Expected parent listener")

    ref.removeAllObservers()
    XCTAssertEqual(listens(under: ref), [.defaultQuery(at: "/a")],
                   "Child listener should be back")

    ref.child("a").removeAllObservers()
    XCTAssertEqual(listens(under: ref), [], "No more listeners")
  }

  func testDedupeListensOnGrandchild() {
    let ref = randomNode()
    XCTAssertEqual(listens(under: ref), [], "No Listens yet")

    ref.observe(.value) { _ in }
    XCTAssertEqual(listens(under: ref), [.defaultQuery(at: "/")], "Expected one listener")

    ref.child("a/aa").observe(.value) { _ in }
    XCTAssertEqual(listens(under: ref), [.defaultQuery(at: "/")],
                   "Expected parent listener to override")

    ref.removeAllObservers()
    ref.child("a/aa").removeAllObservers()
    XCTAssertEqual(listens(under: ref), [], "No more listeners")
  }

  func testListenOnGrandparentOfTwoChildren() {
    let ref = randomNode()
    XCTAssertEqual(listens(under: ref), [], "No Listens yet")

    ref.child("a/aa").observe(.value) { _ in }
    XCTAssertEqual(listens(under: ref), [.defaultQuery(at: "/a/aa")], "Expected grandchild")

    ref.child("a/bb").observe(.value) { _ in }
    XCTAssertEqual(listens(under: ref), [.defaultQuery(at: "/a/aa"), .defaultQuery(at: "/a/bb")],
                   "Expected two grandchildren")

    ref.observe(.value) { _ in }
    XCTAssertEqual(listens(under: ref), [.defaultQuery(at: "/")],
                   "Expected parent listener to override")

    ref.removeAllObservers()
    XCTAssertEqual(listens(under: ref), [.defaultQuery(at: "/a/aa"), .defaultQuery(at: "/a/bb")],
                   "Expected grandchild listeners to return")

    ref.child("a/aa").removeAllObservers()
    XCTAssertEqual(listens(under: ref), [.defaultQuery(at: "/a/bb")], "Expected one listener")

    ref.child("a/bb").removeAllObservers()
    XCTAssertEqual(listens(under: ref), [], "No more listeners")
  }

  func testDedupingMultipleListenQueries() {
    let ref = randomNode()
    XCTAssertEqual(listens(under: ref), [], "No Listens yet")

    let aLim1 = ref.child("a").queryLimited(toLast: 1)
    let handle1 = aLim1.observe(.value) { _ in }
    XCTAssertEqual(listens(under: ref), [.limit(1, at: "/a")], "Single query")

    let rootLim1 = ref.queryLimited(toLast: 1)
    let handle2 = rootLim1.observe(.value) { _ in }
    XCTAssertEqual(listens(under: ref), [.limit(1, at: "/"), .limit(1, at: "/a")], "Two queries")

    let aLim5 = ref.child("a").queryLimited(toLast: 5)
    let handle3 = aLim5.observe(.value) { _ in }
    XCTAssertEqual(listens(under: ref),
                   [.limit(1, at: "/"), .limit(1, at: "/a"), .limit(5, at: "/a")],
                   "Three queries")

    // Like the Objective-C test, remove the root query's observer through the reference.
    ref.removeObserver(withHandle: handle2)
    XCTAssertEqual(listens(under: ref), [.limit(1, at: "/a"), .limit(5, at: "/a")], "Two queries")

    aLim1.removeObserver(withHandle: handle1)
    aLim5.removeObserver(withHandle: handle3)
    XCTAssertEqual(listens(under: ref), [], "No more listeners")
  }

  func testListenOnParentOfQueriedChildren() {
    let ref = randomNode()
    XCTAssertEqual(listens(under: ref), [], "No Listens yet")

    let aLim1 = ref.child("a").queryLimited(toLast: 1)
    let handle1 = aLim1.observe(.value) { _ in }
    XCTAssertEqual(listens(under: ref), [.limit(1, at: "/a")], "Single query")

    let bLim1 = ref.child("b").queryLimited(toLast: 1)
    let handle2 = bLim1.observe(.value) { _ in }
    XCTAssertEqual(listens(under: ref), [.limit(1, at: "/a"), .limit(1, at: "/b")], "Two queries")

    let handle3 = ref.observe(.value) { _ in }
    XCTAssertEqual(listens(under: ref), [.defaultQuery(at: "/")], "Parent should override")

    // Remove in slightly random order.
    aLim1.removeObserver(withHandle: handle1)
    XCTAssertEqual(listens(under: ref), [.defaultQuery(at: "/")], "Parent should override")

    ref.removeObserver(withHandle: handle3)
    XCTAssertEqual(listens(under: ref), [.limit(1, at: "/b")], "Single query")

    bLim1.removeObserver(withHandle: handle2)
    XCTAssertEqual(listens(under: ref), [], "No more listeners")
  }

  // MARK: - Limits with null priorities

  func testLimitWithMixOfNullAndNonNullPriorities() {
    let ref = randomNode()

    var children: [String] = []
    ref.queryLimited(toLast: 5).observe(.childAdded) { children.append($0.key) }

    waitForSet(scores, at: ref)

    XCTAssertEqual(children, ["Sally", "James", "Andrew", "Mike", "Vikrum"],
                   "Null priority should be left out")
  }

  func testLimitWithMixOfNullAndNonNullPrioritiesOnServerData() {
    let ref = randomNode()
    waitForSet(scores, at: ref)

    var children: [String] = []
    ref.queryLimited(toLast: 5).observe(.childAdded) { children.append($0.key) }

    waitUntil { children.count == 5 }

    XCTAssertEqual(children, ["Sally", "James", "Andrew", "Mike", "Vikrum"],
                   "Null priority should be left out")
  }

  // Skipping context tests. Context is not implemented on iOS.

  // MARK: - Queries on overlapping locations

  func testHandlesAnOutOfViewQueryOnAChild() {
    let ref = randomNode()

    var parent: Any?
    ref.queryLimited(toLast: 1).observe(.value) { parent = $0.value }

    var child: Any?
    ref.child("a").observe(.value) { child = $0.value }

    waitForSet(["a": 1, "b": 2], at: ref)

    assertEqualValues(parent, ["b": 2], "Expected last element")
    assertEqualValues(child, 1, "Expected value of a")

    waitForUpdate(["c": 3], at: ref)

    assertEqualValues(parent, ["c": 3], "Expected last element")
    assertEqualValues(child, 1, "Expected value of a")
  }

  func testHandlesAChildQueryGoingOutOfViewOfTheParent() {
    let ref = randomNode()

    var parent: Any?
    ref.queryLimited(toLast: 1).observe(.value) { parent = $0.value }

    var child: Any?
    ref.child("a").observe(.value) { child = $0.value }

    waitForSet(["a": 1], at: ref)

    assertEqualValues(parent, ["a": 1], "Expected last element")
    assertEqualValues(child, 1, "Expected value of a")

    waitForSet(2, at: ref.child("b"))

    assertEqualValues(parent, ["b": 2], "Expected last element")
    assertEqualValues(child, 1, "Expected value of a")

    waitForRemove(ref.child("b"))

    assertEqualValues(parent, ["a": 1], "Expected last element")
    assertEqualValues(child, 1, "Expected value of a")
  }

  func testHandlesDivergingViews() {
    let ref = randomNode()

    var cVal: Any?
    var query = ref.queryOrderedByPriority().queryEnding(atValue: nil, childKey: "c")
      .queryLimited(toLast: 1)
    query.observe(.value) { cVal = $0.value }

    var dVal: Any?
    query = ref.queryOrderedByPriority().queryEnding(atValue: nil, childKey: "d")
      .queryLimited(toLast: 1)
    query.observe(.value) { dVal = $0.value }

    waitForSet(["a": 1, "b": 2, "c": 3], at: ref)

    assertEqualValues(cVal, ["c": 3], "should be c")
    assertEqualValues(dVal, ["c": 3], "should be c")

    waitForSet(4, at: ref.child("d"))

    assertEqualValues(cVal, ["c": 3], "should be c")
    assertEqualValues(dVal, ["d": 4], "should be d")
  }

  func testHandlesRemovingAQueriedElement() {
    let ref = randomNode()

    var val: Any?
    ref.queryLimited(toLast: 1).observe(.childAdded) { snapshot in
      if let newVal = snapshot.value {
        val = newVal
      }
    }

    waitForSet(["a": 1, "b": 2], at: ref)

    assertEqualValues(val, 2, "Expected last element in window")

    waitForRemove(ref.child("b"))

    assertEqualValues(val, 1, "Should now be the next element in the window")
  }

  func testStartAtAndLimit1Works() {
    let ref = randomNode()

    var val: Any?
    let query = ref.queryOrderedByPriority().queryStarting(atValue: nil).queryLimited(toFirst: 1)
    query.observe(.childAdded) { snapshot in
      if let newVal = snapshot.value {
        val = newVal
      }
    }

    waitForSet(["a": 1, "b": 2], at: ref)

    assertEqualValues(val, 1, "Expected first element in window")
  }

  // See case 1664.
  func testStartAtAndLimit1AndRemoveFirstChild() {
    let ref = randomNode()

    var val: Any?
    let query = ref.queryOrderedByPriority().queryStarting(atValue: nil).queryLimited(toFirst: 1)
    query.observe(.childAdded) { snapshot in
      if let newVal = snapshot.value {
        val = newVal
      }
    }

    waitForSet(["a": 1, "b": 2], at: ref)

    assertEqualValues(val, 1, "Expected first element in window")

    waitForRemove(ref.child("a"))

    assertEqualValues(val, 2, "Expected next element in window")
  }

  func testStartAfterAndLimit1AndRemoveFirstChild() {
    let ref = randomNode()

    var val: Any?
    let query = ref.queryOrderedByPriority().queryStarting(afterValue: nil, childKey: "a")
      .queryLimited(toFirst: 1)
    query.observe(.childAdded) { snapshot in
      if let newVal = snapshot.value {
        val = newVal
      }
    }

    waitForSet(["a": 1, "b": 2], at: ref)

    assertEqualValues(val, 2, "Expected first element in window")

    waitForRemove(ref.child("a"))

    assertEqualValues(val, 2, "Expected next element in window")
  }

  // See case 1169.
  func testStartAtWithTwoArgumentsWorks() {
    let ref = randomNode()

    waitForSet([
      "Walker": ["name": "Walker", "score": 20, ".priority": 20],
      "Michael": ["name": "Michael", "score": 100, ".priority": 100],
    ], at: ref)

    var ready = false
    var children: [String] = []
    let query = ref.queryOrderedByPriority().queryStarting(atValue: 20, childKey: "Walker")
      .queryLimited(toFirst: 2)
    query.observe(.value) { snapshot in
      for case let child as DataSnapshot in snapshot.children {
        children.append(child.key)
      }
      ready = true
    }

    waitUntil { ready }

    XCTAssertEqual(children, ["Walker", "Michael"], "Expected both children")
  }

  func testStartAfterWithTwoArgumentsWorks() {
    let ref = randomNode()

    waitForSet([
      "Walker": ["name": "Walker", "score": 20, ".priority": 20],
      "Michael": ["name": "Michael", "score": 100, ".priority": 100],
    ], at: ref)

    var ready = false
    var children: [String] = []
    let query = ref.queryOrderedByPriority().queryStarting(afterValue: 20, childKey: "Walker")
      .queryLimited(toFirst: 2)
    query.observe(.value) { snapshot in
      for case let child as DataSnapshot in snapshot.children {
        children.append(child.key)
      }
      ready = true
    }

    waitUntil { ready }

    XCTAssertEqual(children, ["Michael"], "Expected single child")
  }

  func testHandlesMultipleQueriesOnSameNode() {
    let ref = randomNode()

    waitForSet(["a": 1, "b": 2, "c": 3, "d": 4, "e": 5, "f": 6], at: ref)

    var ready = false
    var called = false
    ref.queryLimited(toLast: 2).observe(.value) { _ in
      // We got the initial data.
      XCTAssertFalse(called, "This should only get called once, we don't update data after this")
      called = true
      ready = true
    }

    waitUntil { ready }

    ready = false
    var snap: Any?
    // Now do nested once calls.
    ref.queryLimited(toLast: 1).observeSingleEvent(of: .value) { _ in
      ref.queryLimited(toLast: 1).observeSingleEvent(of: .value) { snapshot in
        snap = snapshot.value
        ready = true
      }
    }

    waitUntil { ready }

    assertEqualValues(snap, ["f": 6], "Expected the correct data")
  }

  func testHandlesOnceCalledOnNodeWithDefaultListener() {
    let ref = randomNode()

    waitForSet(["a": 1, "b": 2, "c": 3, "d": 4, "e": 5, "f": 6], at: ref)

    var ready = false
    ref.observe(.value) { _ in
      // We got the initial data.
      ready = true
    }

    waitUntil { ready }

    ready = false
    var snap: Any?
    ref.queryLimited(toLast: 1).observeSingleEvent(of: .childAdded) { snapshot in
      snap = snapshot.value
      ready = true
    }

    waitUntil { ready }

    assertEqualValues(snap, 6, "Got once response")
  }

  // MARK: - Helpers

  /// Sets the priority at `ref` and waits for the server to respond.
  private func waitForSetPriority(_ priority: Any, at ref: DatabaseReference,
                                  file: StaticString = #filePath, line: UInt = #line) {
    var done = false
    ref.setPriority(priority) { _, _ in done = true }
    waitUntil(file: file, line: line) { done }
  }

  /// Removes the value at `ref` and waits for the server to respond.
  private func waitForRemove(_ ref: DatabaseReference, file: StaticString = #filePath,
                             line: UInt = #line) {
    var done = false
    ref.removeValue { _, _ in done = true }
    waitUntil(file: file, line: line) { done }
  }

  /// The listens that `ref`'s database has at or under `ref`'s location, after the work already
  /// queued. The equivalent of the Objective-C tests' `dumpListensForRef:`.
  private func listens(under ref: DatabaseReference) -> Set<Listen> {
    return Set(DatabaseTestSupport.listens(under: ref).map { listen in
      Listen(path: listen[DatabaseTestSupport.listenPathKey] as! String,
             params: listen[DatabaseTestSupport.listenParamsKey] as! NSDictionary)
    })
  }
}

/// A listen that the SDK sends to the server: a path relative to the tested location and the
/// query parameters in the wire protocol format.
private struct Listen: Hashable, CustomStringConvertible {
  let path: String
  let params: NSDictionary

  /// A listen for all the data at `path`.
  static func defaultQuery(at path: String) -> Listen {
    return Listen(path: path, params: [:])
  }

  /// A listen for the last `limit` children at `path`, as the Objective-C tests'
  /// `[[FQueryParams alloc] init] limitTo:` builds. In the wire protocol, `l` is the limit and
  /// `vf: r` anchors it to the end.
  static func limit(_ limit: Int, at path: String) -> Listen {
    return Listen(path: path, params: ["l": limit, "vf": "r"])
  }

  var description: String {
    return "\(path) \(params)"
  }
}
