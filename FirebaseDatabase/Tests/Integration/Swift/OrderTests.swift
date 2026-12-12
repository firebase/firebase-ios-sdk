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

/// Tests of the order of children, by key and by priority. Ported from `FOrder.m`.
final class OrderTests: DatabaseTestCase {
  func testPushEnumerateAndCheckCorrectOrder() {
    let node = randomNode()
    for i in 0 ..< 10 {
      node.childByAutoId().setValue(i)
    }

    let snapshot = snapshot(of: node)
    let values = childValues(of: snapshot)
    for (expected, value) in values.enumerated() {
      assertEqualValues(value, expected, "Expects values match.")
    }
    XCTAssertEqual(values.count, 10, "Should get all of the children")
    XCTAssertEqual(snapshot?.childrenCount, 10, "Snapshot should report correct count")
  }

  func testPushEnumerateManyPathsWriteAndCheckOrder() {
    let node = randomNode()
    let paths = (0 ..< 20).map { _ in node.childByAutoId() }

    for (i, path) in paths.enumerated() {
      path.setValue(i)
    }

    let snapshot = snapshot(of: node)
    let values = childValues(of: snapshot)
    for (expected, value) in values.enumerated() {
      assertEqualValues(value, expected, "Expects values match.")
    }
    XCTAssertEqual(values.count, 20, "Should get all of the children")
    XCTAssertEqual(snapshot?.childrenCount, 20, "Snapshot should report correct count")
  }

  func testPushDataReconnectReadBackAndVerifyOrder() {
    let (node, otherNode) = randomNodePair()

    var nodesSet = 0
    for i in 0 ..< 10 {
      node.childByAutoId().setValue(i) { _, _ in
        nodesSet += 1
      }
    }

    waitUntil { nodesSet == 10 }

    for (expected, value) in childValues(of: snapshot(of: node)).enumerated() {
      assertEqualValues(value, expected, "Expected child value")
    }

    XCTAssertEqual(nodesSet, 10, "All of the nodes have been set")

    let values = childValues(of: snapshot(of: otherNode))
    for (expected, value) in values.enumerated() {
      assertEqualValues(value, expected, "Expected child value")
    }
    XCTAssertEqual(values.count, 10, "Saw the expected number of children")
  }

  func testPushDataWithPrioritiesReconnectReadBackAndVerifyOrder() {
    let (node, otherNode) = randomNodePair()

    var nodesSet = 0
    for i in 0 ..< 10 {
      node.childByAutoId().setValue(i, andPriority: 10 - i) { _, _ in
        nodesSet += 1
      }
    }

    checkReversedValues(snapshot(of: node))

    waitUntil { nodesSet == 10 }

    XCTAssertEqual(nodesSet, 10, "All of the nodes have been set")

    checkReversedValues(snapshot(of: otherNode))
  }

  func testPushDataWithExponentialPrioritiesReconnectReadBackAndVerifyOrder() {
    let (node, otherNode) = randomNodePair()

    var nodesSet = 0
    for i in 0 ..< 10 {
      let priority = 111_111_111_111_111_111_111_111_111_111.0 / pow(10, Double(i))
      node.childByAutoId().setValue(i, andPriority: priority) { _, _ in
        nodesSet += 1
      }
    }

    checkReversedValues(snapshot(of: node))

    waitUntil { nodesSet == 10 }

    checkReversedValues(snapshot(of: otherNode))
  }

  func testThatNodesWithoutValuesAreNotEnumerated() {
    let node = randomNode()
    _ = node.child("foo")
    node.child("bar").setValue("test")

    let snapshot = snapshot(of: node)
    let keys = childKeys(of: snapshot)
    for key in keys {
      XCTAssertEqual(key, "bar", "Saw the child which had a value set and not the empty one")
    }
    XCTAssertEqual(keys.count, 1, "Saw only the one that was actually set.")
  }

  func testChildMovedEventWhenPriorityChanges() {
    let node = randomNode()

    let tester = EventTester(self)
    tester.addExpectedEvents([
      (node, .childAdded, "a"),
      (node, .value, nil),
      (node, .childAdded, "b"),
      (node, .value, nil),
      (node, .childAdded, "c"),
      (node, .value, nil),
      (node, .childMoved, "a"),
      (node, .childChanged, "a"),
      (node, .value, nil),
    ])

    tester.waitForInitialization()

    node.child("a").setValue("first", andPriority: 1)
    node.child("b").setValue("second", andPriority: 2)
    node.child("c").setValue("third", andPriority: 3)

    node.child("a").setPriority(15)

    tester.wait()
  }

  func testCanResetPriorityToNull() {
    let node = randomNode()

    node.child("a").setValue("a", andPriority: 1)
    node.child("b").setValue("b", andPriority: 2)

    let tester = EventTester(self)
    tester.addExpectedEvents([
      (node, .childAdded, "a"),
      (node, .childAdded, "b"),
      (node, .value, nil),
    ])

    tester.wait()

    tester.addExpectedEvents([
      (node, .childMoved, "b"),
      (node, .childChanged, "b"),
      (node, .value, nil),
    ])

    node.child("b").setPriority(nil)

    tester.wait()

    let snapshot = snapshot(of: node.child("b"))
    XCTAssertTrue(snapshot?.priority is NSNull, "Should be null")
  }

  func testInsertingANodeUnderALeafPreservesItsPriority() {
    let node = randomNode()

    var snapshot: DataSnapshot?
    node.observe(.value) { snapshot = $0 }

    node.setValue("a", andPriority: 10)
    node.child("deeper").setValue("deeper")

    waitUntil {
      snapshot?.value is [String: Any] && isEqualValue(snapshot?.value, ["deeper": "deeper"])
    }

    assertEqualValues(snapshot?.priority, 10, "Proper value")
  }

  func testVerifyOrderOfMixedNumbersStringNoPriorities() {
    let (one, two) = randomNodePair()

    let nodesAndPriorities: [(String, Any)] = [
      ("alpha42", "zed"), ("noPriorityC", NSNull()), ("num41", 500),
      ("noPriorityB", NSNull()), ("num80", 4000.1), ("num50", 4000),
      ("num10", 24), ("alpha41", "zed"), ("alpha20", "horse"),
      ("num20", 123), ("num70", 4000.01), ("noPriorityA", NSNull()),
      ("alpha30", "tree"), ("num30", 300), ("num60", 4000.001),
      ("alpha10", "0horse"), ("num42", 500), ("alpha40", "zed"),
      ("num40", 500),
    ]

    var setsCompleted = 0

    for (key, priority) in nodesAndPriorities {
      one.child(key).setValue(1, andPriority: priority) { _, _ in
        setsCompleted += 1
      }
    }

    let expected =
      "noPriorityA, noPriorityB, noPriorityC, num10, num20, num30, num40, num41, num42, num50, " +
      "num60, num70, num80, alpha10, alpha20, alpha30, alpha40, alpha41, alpha42, "

    XCTAssertEqual(keyList(snapshot(of: one)), expected, "Proper order")

    waitUntil { setsCompleted == nodesAndPriorities.count }

    XCTAssertEqual(keyList(snapshot(of: two)), expected, "Proper order")
  }

  func testVerifyOrderOfIntegerNames() {
    let ref = randomNode()

    let keys = ["foo", "bar", "03", "0", "100", "20", "5", "3", "003", "9"]

    var setsCompleted = 0

    for key in keys {
      ref.child(key).setValue(1) { _, _ in
        setsCompleted += 1
      }
    }

    let expected = "0, 3, 03, 003, 5, 9, 20, 100, bar, foo, "

    XCTAssertEqual(keyList(snapshot(of: ref)), expected, "Proper order")

    waitUntil { setsCompleted == keys.count }
  }

  func testPrevNameIsCorrectOnChildAddedEvent() {
    let node = randomNode()

    node.setValue(["a": 1, "b": 2, "c": 3])

    var added = ""

    var count = 0
    node.observe(.childAdded, andPreviousSiblingKeyWith: { snapshot, prevName in
      added += "\(snapshot.key) \(prevName ?? "(null)"), "
      count += 1
    })

    waitUntil { count == 3 }

    XCTAssertEqual(added, "a (null), b a, c b, ", "Proper order and prevname")
  }

  func testPrevNameIsCorrectWhenAddingNewNodes() {
    let node = randomNode()

    node.setValue(["b": 2, "c": 3, "d": 4])

    var added = ""

    var count = 0
    node.observe(.childAdded, andPreviousSiblingKeyWith: { snapshot, prevName in
      added += "\(snapshot.key) \(prevName ?? "(null)"), "
      count += 1
    })

    waitUntil { count == 3 }

    XCTAssertEqual(added, "b (null), c b, d c, ", "Proper order and prevname")

    added = ""
    node.child("a").setValue(1)
    waitUntil { count == 4 }

    XCTAssertEqual(added, "a (null), ", "Proper insertion of new node")

    added = ""
    node.child("e").setValue(5)
    waitUntil { count == 5 }

    XCTAssertEqual(added, "e d, ", "Proper insertion of new node")
  }

  func testPrevNameIsCorrectWhenAddingNewNodesWithJSON() {
    let node = randomNode()

    node.setValue(["b": 2, "c": 3, "d": 4])

    var added = ""
    var count = 0
    node.observe(.childAdded, andPreviousSiblingKeyWith: { snapshot, prevName in
      added += "\(snapshot.key) \(prevName ?? "(null)"), "
      count += 1
    })

    waitUntil { count == 3 }

    XCTAssertEqual(added, "b (null), c b, d c, ", "Proper order and prevname")

    added = ""
    node.setValue(["a": 1, "b": 2, "c": 3, "d": 4])
    waitUntil { count == 4 }

    XCTAssertEqual(added, "a (null), ", "Proper insertion of new node")

    added = ""
    node.setValue(["a": 1, "b": 2, "c": 3, "d": 4, "e": 5])
    waitUntil { count == 5 }

    XCTAssertEqual(added, "e d, ", "Proper insertion of new node")
  }

  func testPrevNameIsCorrectWhenMovingNodes() {
    let node = randomNode()

    var moved = ""

    var count = 0
    node.observe(.childMoved, andPreviousSiblingKeyWith: { snapshot, prevName in
      moved += "\(snapshot.key) \(prevName ?? "(null)"), "
      count += 1
    })

    node.child("a").setValue("a", andPriority: 1)
    node.child("b").setValue("a", andPriority: 2)
    node.child("c").setValue("a", andPriority: 3)
    node.child("d").setValue("a", andPriority: 4)

    node.child("d").setPriority(0)
    waitUntil { count == 1 }

    XCTAssertEqual(moved, "d (null), ", "Got first move")

    moved = ""
    node.child("a").setPriority(4)
    waitUntil { count == 2 }

    XCTAssertEqual(moved, "a c, ", "Got second move")

    moved = ""
    node.child("c").setPriority(0.5)
    waitUntil { count == 3 }

    XCTAssertEqual(moved, "c d, ", "Got third move")
  }

  func testPrevNameIsCorrectWhenSettingWholeJsonDict() {
    let node = randomNode()

    var moved = ""

    var count = 0
    node.observe(.childMoved, andPreviousSiblingKeyWith: { snapshot, prevName in
      moved += "\(snapshot.key) \(prevName ?? "(null)"), "
      count += 1
    })

    node.setValue([
      "a": [".value": "a", ".priority": 1],
      "b": [".value": "b", ".priority": 2],
      "c": [".value": "c", ".priority": 3],
      "d": [".value": "d", ".priority": 4],
    ])

    node.setValue([
      "d": [".value": "d", ".priority": 0],
      "a": [".value": "a", ".priority": 1],
      "b": [".value": "b", ".priority": 2],
      "c": [".value": "c", ".priority": 3],
    ])
    waitUntil { count == 1 }

    XCTAssertEqual(moved, "d (null), ", "Got move")

    moved = ""

    node.setValue([
      "d": [".value": "d", ".priority": 0],
      "b": [".value": "b", ".priority": 2],
      "c": [".value": "c", ".priority": 3],
      "a": [".value": "a", ".priority": 4],
    ])

    waitUntil { count == 2 }

    XCTAssertEqual(moved, "a c, ", "Got move")

    moved = ""

    node.setValue([
      "d": [".value": "d", ".priority": 0],
      "c": [".value": "c", ".priority": 0.5],
      "b": [".value": "b", ".priority": 2],
      "a": [".value": "a", ".priority": 4],
    ])

    waitUntil { count == 3 }

    XCTAssertEqual(moved, "c d, ", "Got move")
  }

  func testCase595NoChildMovedEventWhenDeletingPrioritizedGrandchild() {
    let node = randomNode()

    var moves = 0
    node.observe(.childMoved) { _ in
      moves += 1
    }

    var ready = false
    node.child("test/foo").setValue(42, andPriority: "5")
    node.child("test/foo2").setValue(42, andPriority: "10")
    node.child("test/foo").removeValue()
    node.child("test/foo").removeValue { _, _ in
      ready = true
    }

    waitUntil { ready }

    XCTAssertEqual(moves, 0, "Nothing should have moved")
  }

  func testCanSetAValueWithPriZero() {
    let node = randomNode()

    var snapshot: DataSnapshot?
    node.observe(.value) { snapshot = $0 }

    node.setValue("test", andPriority: 0)

    waitUntil { snapshot != nil }

    assertEqualValues(snapshot?.value, "test", "Proper value")
    assertEqualValues(snapshot?.priority, 0, "Proper value")
  }

  func testCanSetObjectWithPriZero() {
    let node = randomNode()

    var snapshot: DataSnapshot?
    node.observe(.value) { snapshot = $0 }

    node.setValue(["x": "test", "y": 7], andPriority: 0)

    waitUntil { snapshot != nil }

    let value = snapshot?.value as? [String: Any]
    assertEqualValues(value?["x"], "test", "Proper value")
    assertEqualValues(value?["y"], 7, "Proper value")
    assertEqualValues(snapshot?.priority, 0, "Proper value")
  }

  // MARK: - Helpers

  /// The snapshot's children, in order.
  private func children(of snapshot: DataSnapshot?) -> [DataSnapshot] {
    guard let snapshot else {
      return []
    }
    return snapshot.children.compactMap { $0 as? DataSnapshot }
  }

  /// The values of the snapshot's children, in order.
  private func childValues(of snapshot: DataSnapshot?) -> [Any?] {
    return children(of: snapshot).map(\.value)
  }

  /// The keys of the snapshot's children, in order.
  private func childKeys(of snapshot: DataSnapshot?) -> [String] {
    return children(of: snapshot).map(\.key)
  }

  /// The keys of the snapshot's children, in order, each followed by ", ".
  private func keyList(_ snapshot: DataSnapshot?) -> String {
    return childKeys(of: snapshot).map { "\($0), " }.joined()
  }

  /// Checks that the snapshot's children are the values 9 through 0, in that order.
  private func checkReversedValues(_ snapshot: DataSnapshot?, file: StaticString = #filePath,
                                   line: UInt = #line) {
    let values = childValues(of: snapshot)
    for (index, value) in values.enumerated() {
      assertEqualValues(value, 9 - index, "Expected child value as per priority",
                        file: file, line: line)
    }
    XCTAssertEqual(values.count, 10, "Saw the expected number of children", file: file, line: line)
  }
}
