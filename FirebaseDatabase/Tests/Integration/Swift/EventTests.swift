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

/// Tests of the events that observers receive. Ported from `FEventTests.m`.
final class EventTests: DatabaseTestCase {
  func testInvalidEventType() {
    let f = randomNode()
    assertThrowsException("Invalid event type properly throws an error") {
      f.observe(DataEventType(rawValue: -4)!) { _ in }
    }
  }

  func testWriteLeafExpectValueChanged() {
    let (writeNode, readNode) = randomNodePair()

    waitForSet(1234, at: writeNode)

    let snapshot = snapshot(of: readNode)
    assertEqualValues(snapshot?.value, 1234, "Proper value in snapshot")
  }

  func testWRiteLeafNodeThenExpectValueEvent() {
    let writeNode = randomNode()
    writeNode.setValue(42)

    let snapshot = snapshot(of: writeNode)
    assertEqualValues(snapshot?.value, 42, "Proper value in snapshot")
  }

  func testWriteLeafNodeThenExpectChildAddedEventThenValueEvent() {
    let writeNode = randomNode()

    writeNode.child("foo").setValue(878_787)

    let tester = EventTester(self)
    tester.addExpectedEvents([
      (writeNode, .childAdded, "foo"),
      (writeNode, .value, nil),
    ])
    tester.wait()

    let snapshot = snapshot(of: writeNode)
    assertEqualValues(snapshot?.childSnapshot(forPath: "foo").value, 878_787, "Got proper value")
  }

  func testSetMultipleEventListenersOnSameNode() {
    let (writeNode, readNode) = randomNodePair()

    // Wait for the server to acknowledge the write, so the read node's first value is final and
    // its testers don't see a second event.
    waitForSet(42, at: writeNode)

    // Two testers on the write node.
    var tester = EventTester(self)
    tester.addExpectedEvents([(writeNode, .value, nil)])
    tester.wait()

    tester = EventTester(self)
    tester.addExpectedEvents([(writeNode, .value, nil)])
    tester.wait()

    // Two testers on the read node.
    tester = EventTester(self)
    tester.addExpectedEvents([(readNode, .value, nil)])
    tester.wait()

    tester = EventTester(self)
    tester.addExpectedEvents([(readNode, .value, nil)])
    tester.wait()
  }

  func testUnsubscribeEventsAndConfirmThatEventsNoLongerFire() {
    let node = randomNode()
    var numValueCB = 0

    let handle = node.observe(.value) { _ in
      numValueCB += 1
    }

    // Set.
    for i in 0 ..< 3 {
      node.setValue(i)
    }

    // Bye.
    node.removeObserver(withHandle: handle)

    // Set again.
    for i in 10 ..< 15 {
      node.setValue(i)
    }

    for i in 20 ..< 25 {
      node.setValue(i)
    }

    // Should just be 3.
    waitUntil { numValueCB == 3 }
    waitForRoundTrip(node)
    waitForEvents(node)
    XCTAssertEqual(numValueCB, 3, "No events after the observer is removed")
  }

  func testCanWriteACompoundObjectAndGetMoreGranularEventsForIndividualChanges() {
    let (writeNode, readNode) = randomNodePair()

    waitForSet(["a": 10, "b": 20], at: writeNode)

    let writeTester = EventTester(self)
    writeTester.addExpectedEvents([
      (writeNode.child("a"), .value, nil),
      (writeNode.child("b"), .value, nil),
    ])
    writeTester.wait()

    // The read node listens at each child separately, and the server can answer the two listens in
    // either order, so check each child's events with a tester of its own.
    let readTesterA = EventTester(self)
    readTesterA.addExpectedEvents([(readNode.child("a"), .value, nil)])
    let readTesterB = EventTester(self)
    readTesterB.addExpectedEvents([(readNode.child("b"), .value, nil)])
    readTesterA.wait()
    readTesterB.wait()

    // Modify the compound object but change only one of its children.
    writeTester.addExpectedEvents([(writeNode.child("b"), .value, nil)])
    readTesterB.addExpectedEvents([(readNode.child("b"), .value, nil)])

    writeNode.setValue(["a": 10, "b": 30])

    writeTester.wait()
    readTesterB.wait()
    // Check that "a" got no event, after the server has sent the read node everything about the
    // write.
    waitForRoundTrip(readNode)
    readTesterA.wait()
  }

  func testValueEventIsFiredForEmptyNode() {
    let node = randomNode()
    var valueFired = false

    node.observe(.value) { snapshot in
      XCTAssertTrue(snapshot.value is NSNull, "Value is properly nil")
      valueFired = true
    }

    waitUntil { valueFired }
  }

  func testCorrectEventsRaisedWhenLeafTurnsIntoInternalNode() {
    let node = randomNode()
    var eventString = ""

    node.observe(.value) { snapshot in
      if snapshot.hasChildren() {
        eventString += ", got children"
      } else {
        eventString += ", value \(String(describing: snapshot.value ?? NSNull()))"
      }
    }

    node.observe(.childAdded) { snapshot in
      eventString += ", child_added \(snapshot.key)"
    }

    node.setValue(42)
    node.setValue(["a": 2])
    node.setValue(84)
    waitForSet(nil, at: node)

    XCTAssertEqual(eventString, ", value 42, child_added a, got children, value 84, value <null>",
                   "Proper order seen")
  }

  func testRegisteringCallbackMultipleTimesAndUnregistering() {
    let node = randomNode()
    var changes = 0

    let callback: (DataSnapshot) -> Void = { _ in
      changes += 1
    }

    let handle1 = node.observe(.value, with: callback)
    let handle2 = node.observe(.value, with: callback)
    let handle3 = node.observe(.value, with: callback)

    waitForSet(42, at: node)
    XCTAssertEqual(changes, 3, "Saw 3 callback events")

    node.removeObserver(withHandle: handle1)
    waitForSet(84, at: node)
    XCTAssertEqual(changes, 5, "Saw 5 callback events")

    node.removeObserver(withHandle: handle2)
    waitForSet(168, at: node)
    XCTAssertEqual(changes, 6, "Saw 6 callback events")

    node.removeObserver(withHandle: handle3)
    waitForSet(376, at: node)
    XCTAssertEqual(changes, 6, "Saw 6 callback events")
  }

  func testUnregisteringTheSameCallbackTooManyTimesDoesNothing() {
    let node = randomNode()

    assertNoException("Properly reached end of test without throwing errors.") {
      let handle1 = node.observe(.value) { _ in }
      node.removeObserver(withHandle: handle1)
      node.removeObserver(withHandle: handle1)
    }
  }

  func testOnceValueFiresExactlyOnce() {
    let path = randomNode()
    var firstCall = true

    path.observeSingleEvent(of: .value) { snapshot in
      XCTAssertTrue(firstCall, "Properly saw first call")
      firstCall = false
      assertEqualValues(snapshot.value, 42, "Properly saw node value")
    }

    path.setValue(42)
    path.setValue(84)

    waitForSet(nil, at: path)
  }

  func testOnceChildAddedFiresExactlyOnce() {
    for _ in 0 ..< 100 {
      let path = randomNode()
      var firstCall = true
      var done = false

      path.observeSingleEvent(of: .childAdded) { snapshot in
        XCTAssertTrue(firstCall, "Properly saw first call")
        firstCall = false
        assertEqualValues(snapshot.value, 42, "Properly saw node value")
        XCTAssertEqual(snapshot.key, "foo", "Properly saw the first node")
        done = true
      }

      path.child("foo").setValue(42)
      path.child("bar").setValue(84)
      path.child("foo").setValue(168)

      waitUntil { done }
    }
  }

  func testOnceValueFiresExactlyOnceEvenIfThereIsASetInsideCallback() {
    let path = randomNode()
    var firstCall = true
    var done = false

    path.observeSingleEvent(of: .value) { snapshot in
      XCTAssertTrue(firstCall, "Properly saw first call")
      if firstCall {
        firstCall = false
        assertEqualValues(snapshot.value, 42, "Properly saw node value")
        path.setValue(43)
        done = true
      } else {
        XCTFail("Callback got called more than once.")
      }
    }

    path.setValue(42)
    path.setValue(84)

    waitUntil { done }
  }

  func testOnceChildAddedFiresOnceEvenWithCompoundObject() {
    let path = randomNode()
    var firstCall = true

    path.observeSingleEvent(of: .childAdded) { snapshot in
      XCTAssertTrue(firstCall, "Properly saw first call")
      firstCall = false
      assertEqualValues(snapshot.value, 84, "Properly saw node value")
      XCTAssertEqual(snapshot.key, "bar", "Properly saw the first node")
    }

    path.setValue(["foo": 42, "bar": 84])

    waitForSet(nil, at: path)
  }

  func testOnEmptyChildFires() {
    let node = randomNode()
    var done = false

    node.observe(.value) { _ in }
    node.child("test").observe(.value) { snapshot in
      XCTAssertTrue(snapshot.value is NSNull, "Properly saw nil child node")
      done = true
    }

    waitUntil { done }
  }

  func testOnEmptyChildEvenAfterParentIsSynched() {
    let node = randomNode()
    var parentDone = false
    var done = false

    node.observe(.value) { _ in
      parentDone = true
    }

    waitUntil { parentDone }

    node.child("test").observe(.value) { snapshot in
      XCTAssertTrue(snapshot.value is NSNull, "Child is properly nil")
      done = true
    }

    // This test really isn't in the same spirit as the JS test; we can't currently make sure that
    // the event fires right away since the observe call and the callback are async.

    waitUntil { done }

    XCTAssertTrue(done, "Done fired.")
  }

  func testEventsAreRaisedChildRemovedChildAddedChildMoved() {
    let node = randomNode()

    var events: [String] = []

    node.observe(.childAdded) { snapshot in
      events.append("added \(snapshot.key)")
    }

    node.observe(.childRemoved) { snapshot in
      events.append("removed \(snapshot.key)")
    }

    node.observe(.childMoved) { snapshot in
      events.append("moved \(snapshot.key)")
    }

    waitForSet([
      "a": [".value": 1, ".priority": 0],
      "b": [".value": 1, ".priority": 1],
      "c": [".value": 1, ".priority": 2],
      "d": [".value": 1, ".priority": 3],
      "e": [".value": 1, ".priority": 4],
      "f": [".value": 1, ".priority": 5],
    ], at: node)

    events.removeAll()

    waitForSet([
      "a": [".value": 1, ".priority": 5],
      "aa": [".value": 1, ".priority": 0],
      "b": [".value": 1, ".priority": 1],
      "bb": [".value": 1, ".priority": 2],
      "d": [".value": 1, ".priority": 3],
      "e": [".value": 1, ".priority": 6],
    ], at: node)

    XCTAssertEqual(events.joined(separator: ", "),
                   "removed c, removed f, added aa, added bb, moved a, moved e",
                   "Got expected results")
  }

  func testIntegerToDoubleConversions() {
    let node = randomNode()

    var events: [String] = []

    node.observe(.value) { snapshot in
      events.append("value \(String(describing: snapshot.value ?? NSNull()))")
    }

    for number: NSNumber in [1, 1.0, 1, 1.1] {
      waitForSet(number, at: node)
    }

    XCTAssertEqual(events.joined(separator: ", "), "value 1, value 1.1", "Got expected results")
  }

  // `testEventsAreRaisedProperlyWithOnQueryLimits` isn't ported: it has no body in `FEventTests.m`.
}
