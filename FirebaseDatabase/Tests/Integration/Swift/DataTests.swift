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

/// Tests of reading and writing data, priorities, references, and argument validation. Ported from
/// the first part of `FData.m`, up to `testSettingNull`; `DataTests2` has the rest.
final class DataTests: DatabaseTestCase {
  /// The URL of the root of the databases, the equivalent of `FTestBase`'s `databaseURL`. With the
  /// emulator, it's the emulator's address.
  private var databaseURL: String {
    let (host, port) = DatabaseTestBackend.emulatorHost
    return "http://\(host):\(port)"
  }

  /// The database that the Objective-C tests get from `FTestHelpers.defaultDatabase` or
  /// `FIRDatabase.database`.
  private var defaultDatabase: Database {
    return DatabaseTestCase.sharedDatabase(0)
  }

  func testGetNode() {
    _ = randomNode()
  }

  func testWriteData() {
    let node = randomNode()
    assertNoException("Properly write to node without throwing error") {
      node.setValue(42)
    }
  }

  func testWriteDataWithDebugLogging() {
    Database.setLoggingEnabled(true)
    defer { Database.setLoggingEnabled(false) }
    let node = randomNode()
    assertNoException("Properly write to node without throwing error") {
      node.setValue(42)
    }
  }

  func testWriteAndReadData() {
    let node = randomNode()
    node.setValue(42)

    let snapshot = self.snapshot(of: node)
    assertEqualValues(snapshot?.value, 42, "Properly saw correct value")
  }

  func testNamespaceCaseInsensitivityWithinARepo() {
    let ref1 = defaultDatabase.reference(fromURL: databaseURL.uppercased())
    let ref2 = defaultDatabase.reference(fromURL: databaseURL.lowercased())

    XCTAssertEqual(ref1.description(), ref2.description(), "Descriptions should match")
  }

  func testRootProperty() {
    let node = randomNode()
    let root = node.root
    XCTAssertEqual(root.description(), databaseURL, "Root is actually the root")
  }

  func testValReturnsCompoundObjectWithChildren() {
    let node = randomNode()

    node.setValue(["foo": ["bar": 5]])

    let snapshot = self.snapshot(of: node)
    let foo = (snapshot?.value as? [String: Any])?["foo"] as? [String: Any]
    assertEqualValues(foo?["bar"], 5, "Properly saw compound object")
  }

  func testWriteDataAndWaitForServerConfirmation() {
    let node = randomNode()

    XCTAssertNil(waitForSet(42, at: node))
  }

  func testWriteABunchOfDataAndRead() {
    let (writeNode, readNode) = randomNodePair()

    var done = false

    writeNode.child("a").child("b").child("c").setValue(1)
    writeNode.child("a").child("d").child("e").setValue(2)
    writeNode.child("a").child("d").child("f").setValue(3)
    writeNode.child("g").setValue(4) { _, _ in done = true }

    // Writes from one client reach the server in order, so all of them have been acknowledged.
    waitUntil { done }

    let snapshot = self.snapshot(of: readNode)
    assertEqualValues(snapshot?.childSnapshot(forPath: "a/b/c").value, 1, "Proper child value")
    assertEqualValues(snapshot?.childSnapshot(forPath: "a/d/e").value, 2, "Proper child value")
    assertEqualValues(snapshot?.childSnapshot(forPath: "a/d/f").value, 3, "Proper child value")
    assertEqualValues(snapshot?.childSnapshot(forPath: "g").value, 4, "Proper child value")
  }

  func testWriteABunchOfDataWithLeadingZeroesAndRead() {
    let (writeNode, readNode) = randomNodePair()

    waitForSet(1, at: writeNode.child("1"))
    waitForSet(2, at: writeNode.child("01"))
    waitForSet(3, at: writeNode.child("001"))
    waitForSet(4, at: writeNode.child("0001"))

    let snapshot = self.snapshot(of: readNode)
    assertEqualValues(snapshot?.childSnapshot(forPath: "1").value, 1, "Proper child value")
    assertEqualValues(snapshot?.childSnapshot(forPath: "01").value, 2, "Proper child value")
    assertEqualValues(snapshot?.childSnapshot(forPath: "001").value, 3, "Proper child value")
    assertEqualValues(snapshot?.childSnapshot(forPath: "0001").value, 4, "Proper child value")
  }

  func testLeadingZeroesTurnIntoDictionary() {
    let ref = randomNode()
    waitForSet(1, at: ref.child("1"))
    waitForSet(2, at: ref.child("01"))

    var snap: DataSnapshot?
    ref.observe(.value) { snap = $0 }

    waitUntil { snap != nil }

    let value = snap?.value as? [String: Any]
    XCTAssertNotNil(value, "Should be dictionary")
    assertEqualValues(value?["1"], 1, "Proper child value")
    assertEqualValues(value?["01"], 2, "Proper child value")
  }

  func testLeadingZerosDontCollapseLocally() {
    let ref = randomNode()

    var done = false
    var snap: DataSnapshot?
    ref.observe(.value) { snapshot in
      snap = snapshot
      done = snapshot.childrenCount == 2
    }

    ref.child("3").setValue(true)
    ref.child("03").setValue(false)

    waitUntil { done }

    assertEqualValues(snap?.childSnapshot(forPath: "3").value, true, "Proper child value")
    assertEqualValues(snap?.childSnapshot(forPath: "03").value, false, "Proper child value")
  }

  func testSnapshotRef() {
    let ref = randomNode()

    var done = false
    ref.observe(.value) { snapshot in
      snapshot.ref.observeSingleEvent(of: .value) { _ in done = true }
    }
    waitUntil { done }
  }

  func testWriteLeafNodeOverwriteAtParentVerifyExpectedEvents() {
    let node = randomNode()

    waitUntilConnected(node)

    let lookingFor: [(DatabaseReference, DataEventType, String?)] = [
      (node.child("a/aa"), .value, nil),
      (node.child("a"), .childAdded, "aa"),
      (node.child("a/aa"), .value, nil),
      (node.child("a"), .childChanged, "aa"),
      (node.child("a"), .value, nil),
    ]

    // Going offline ensures that local events get queued up before server events.
    goOffline(node)
    let eventTester = EventTester(self)
    eventTester.addExpectedEvents(lookingFor)

    node.child("a/aa").setValue(1)
    node.child("a").setValue(["aa": 2])

    goOnline(node)
    eventTester.wait()
  }

  func testWriteLeafNodeOverwriteAtParentMultipleTimesVerifyExpectedEvents() {
    let node = randomNode()

    let lookingFor: [(DatabaseReference, DataEventType, String?)] = [
      (node.child("a/aa"), .value, nil),
      (node.child("a"), .childAdded, "aa"),
      (node.child("a/aa"), .value, nil),
      (node.child("a/bb"), .value, nil),
      (node.child("a"), .childChanged, "aa"),
      (node.child("a"), .value, nil),
      (node.child("a/aa"), .value, nil),
      (node.child("a"), .childChanged, "aa"),
      (node.child("a"), .value, nil),
    ]

    // Going offline ensures that local events get queued up before server events.
    goOffline(node)
    let eventTester = EventTester(self)
    eventTester.addExpectedEvents(lookingFor)

    node.child("a/aa").setValue(1)
    node.child("a").setValue(["aa": 2])
    node.child("a").setValue(["aa": 3])
    node.child("a").setValue(["aa": 3])

    goOnline(node)
    eventTester.wait()
  }

  func testWriteParentNodeOverwriteAtLeafVerifyExpectedEvents() {
    let node = randomNode()

    let lookingFor: [(DatabaseReference, DataEventType, String?)] = [
      (node.child("a/aa"), .value, nil),
      (node.child("a"), .childAdded, "aa"),
      (node.child("a"), .value, nil),
      (node.child("a/aa"), .value, nil),
      (node.child("a"), .childChanged, "aa"),
      (node.child("a"), .value, nil),
    ]

    // Going offline ensures that local events get queued up before server events.
    goOffline(node)
    let eventTester = EventTester(self)
    eventTester.addExpectedEvents(lookingFor)

    node.child("a").setValue(["aa": 2])
    node.child("a/aa").setValue(1)

    goOnline(node)
    eventTester.wait()
  }

  func testWriteLeafNodeRemoveParentNodeVerifyExpectedEvents() {
    checkWriteLeafThenRemove(path: "a")
  }

  func testWriteLeafNodeRemoveLeafVerifyExpectedEvents() {
    // Remove just the leaf.
    checkWriteLeafThenRemove(path: "a/aa")
  }

  /// The events at `root`, `root/a`, and `root/a/aa` when `root/a/aa` is the only data and it's
  /// added or removed.
  private func leafEvents(_ root: DatabaseReference, _ childEvent: DataEventType)
    -> [(DatabaseReference, DataEventType, String?)] {
    return [
      (root.child("a/aa"), .value, nil),
      (root.child("a"), childEvent, "aa"),
      (root.child("a"), .value, nil),
      (root, childEvent, "a"),
      (root, .value, nil),
    ]
  }

  /// Writes a leaf at `a/aa`, removes the data at `path`, which leaves no data, and checks the
  /// events on the writer and on a reader. Then checks that both see a new value at `a/aa`.
  private func checkWriteLeafThenRemove(path: String,
                                        file: StaticString = #filePath, line: UInt = #line) {
    let (writer, reader) = randomNodePair()

    let writerEvents = EventTester(self)
    writerEvents.addExpectedEvents(leafEvents(writer, .childAdded))

    var writeAcked = false
    writer.child("a/aa").setValue(42) { _, _ in writeAcked = true }

    // The local events.
    writerEvents.wait(file: file, line: line)

    // Wait for the server to acknowledge the write before the reader listens. Otherwise the reader
    // can get an initial null snapshot followed by the write, instead of the write in one snapshot.
    waitUntil(file: file, line: line) { writeAcked }

    // The reader should get all of the events intermingled.
    let readerEvents = EventTester(self)
    readerEvents.addExpectedEvents(leafEvents(reader, .childAdded))
    readerEvents.wait(file: file, line: line)

    readerEvents.addExpectedEvents(leafEvents(reader, .childRemoved))
    writerEvents.addExpectedEvents(leafEvents(writer, .childRemoved))

    writer.child(path).removeValue()

    writerEvents.wait(file: file, line: line)
    readerEvents.wait(file: file, line: line)

    writerEvents.unregister()
    readerEvents.unregister()

    // Ensure we can write a new value.
    var readValue = 0.0
    var writeValue = 0.0

    reader.child("a/aa").observe(.value) { snapshot in
      if let value = snapshot.value as? NSNumber {
        readValue = value.doubleValue
      }
    }
    writer.child("a/aa").observe(.value) { snapshot in
      if let value = snapshot.value as? NSNumber {
        writeValue = value.doubleValue
      }
    }

    writer.child("a/aa").setValue(3.1415)

    waitUntil("read \(readValue), wrote \(writeValue)", file: file, line: line) {
      abs(readValue - 3.1415) < 0.001 && abs(writeValue - 3.1415) < 0.001
    }
  }

  func testVerifyNodeNamesCantStartWithADot() {
    let ref = randomNode()

    assertThrowsException("not a valid .prefix") { _ = ref.child(".foo") }
    assertThrowsException("not a valid path") { _ = ref.child("foo/.foo") }
    assertNoException { _ = ref.parent!.child(".info") }
  }

  func testVerifyWritingToDotLengthAndDotKeysThrows() {
    let ref = randomNode()

    assertThrowsException("not a valid .prefix") { ref.child(".keys").setValue(42) }
    assertThrowsException("not a valid path") { ref.child(".length").setValue(42) }
  }

  func testNumericKeysGetTurnedIntoArrays() {
    let ref = randomNode()
    ref.child("0").setValue("alpha")
    ref.child("1").setValue("bravo")
    ref.child("2").setValue("charlie")
    ref.child("3").setValue("delta")
    ref.child("4").setValue("echo")

    var ready = false
    ref.observe(.value) { snapshot in
      XCTAssertTrue(snapshot.value is NSArray, "Expected an array")
      assertEqualValues(snapshot.value, ["alpha", "bravo", "charlie", "delta", "echo"],
                        "Did not get the correct array")
      ready = true
    }

    waitUntil { ready }
  }

  // This was an issue on 64-bit.
  func testLargeNumericKeysDontGetTurnedIntoArrays() {
    let ref = randomNode()
    ref.child("100003354884401").setValue("alpha")

    var ready = false
    ref.observeSingleEvent(of: .value) { snapshot in
      XCTAssertTrue(snapshot.value is NSDictionary, "Expected a dictionary.")
      ready = true
    }

    waitUntil { ready }
  }

  func testWriteCompoundObjectAndGetItBack() {
    let node = randomNode()

    let data: [String: Any] = [
      "a": ["aa": 5, "ab": 3],
      "b": ["ba": "hey there!", "bb": ["bba": false]],
      "c": [0, ["c_1": 4], "hey", true, false, "dude"],
    ]

    // Listen while writing, as the Objective-C test does.
    node.observe(.value) { _ in }

    var done = false
    node.setValue(data) { _, _ in done = true }

    waitUntil { done }

    let snapshot = self.snapshot(of: node)
    let c = (snapshot?.value as? [String: Any])?["c"] as? [Any]
    XCTAssertEqual(c?.count, 6)
    if let c, c.count > 3 {
      XCTAssertEqual(c[3] as? Bool, true, "Got proper boolean")
    }
  }

  func testCanPassValueToPush() {
    let node = randomNode()

    let pushA = node.childByAutoId()
    pushA.setValue(5)

    assertEqualValues(snapshot(of: pushA)?.value, 5, "Got proper value")

    let pushB = node.childByAutoId()
    pushB.setValue(["a": 5, "b": 6])

    let value = snapshot(of: pushB)?.value as? [String: Any]
    assertEqualValues(value?["a"], 5, "Got proper value")
    assertEqualValues(value?["b"], 6, "Got proper value")
  }

  func testRemoveCallbackHit() {
    let node = randomNode()
    var removeDone = false
    var readDone = false

    waitForSet(42, at: node)

    node.observe(.value) { snapshot in
      if snapshot.value is NSNull {
        readDone = true
      }
    }

    node.removeValue { error, _ in
      XCTAssertNil(error, "Should not be an error removing")
      removeDone = true
    }

    waitUntil { readDone && removeDone }
  }

  func testRemoveCallbackIsHitForNodesThatAreAlreadyRemoved() {
    let node = randomNode()

    var removes = 0

    node.removeValue { _, _ in removes += 1 }
    node.removeValue { _, _ in removes += 1 }

    waitUntil { removes == 2 }
  }

  func testUsingNumbersAsKeysDoesntCreateHugeSparseArrays() {
    let ref = randomNode()

    ref.child("3024").setValue(5)

    var ready = false
    ref.observe(.value) { snapshot in
      XCTAssertFalse(snapshot.value is NSArray, "Should not be an array")
      ready = true
    }

    waitUntil { ready }
  }

  func testOnceWithACallbackHitsServer() {
    let (writeNode, readNode, readNodeB) = randomNodeTriple()

    var initialReadDone = false

    readNode.observeSingleEvent(of: .value) { snapshot in
      XCTAssertTrue(snapshot.value is NSNull, "First callback is null")
      initialReadDone = true
    }

    waitUntil { initialReadDone }

    waitForSet(42, at: writeNode)

    var readDone = false

    readNodeB.observeSingleEvent(of: .value) { snapshot in
      assertEqualValues(snapshot.value, 42, "Proper second read")
      readDone = true
    }

    waitUntil { readDone }
  }

  func testSetAndThenListenForValueEventsAreCorrect() {
    let node = randomNode()

    var setDone = false

    node.setValue("moo") { _, _ in setDone = true }

    var calls = 0

    node.observe(.value) { snapshot in
      calls += 1
      XCTAssertEqual(calls, 1, "Only called once")
      assertEqualValues(snapshot.value, "moo", "Proper snapshot value")
    }

    waitUntil { setDone && calls == 1 }

    node.removeAllObservers()
  }

  func testHasChildrenWorksCorrectly() {
    let node = randomNode()

    node.setValue(["one": 42, "two": ["a": 5], "three": ["a": 5, "b": 6]])

    var removedTwo = false
    var done = false

    node.observe(.value) { snapshot in
      if !removedTwo {
        XCTAssertFalse(snapshot.childSnapshot(forPath: "one").hasChildren(), "nope")
        XCTAssertTrue(snapshot.childSnapshot(forPath: "two").hasChildren(), "nope")
        XCTAssertTrue(snapshot.childSnapshot(forPath: "three").hasChildren(), "nope")
        XCTAssertFalse(snapshot.childSnapshot(forPath: "four").hasChildren(), "nope")

        removedTwo = true
        node.child("two").removeValue()
      } else {
        XCTAssertFalse(snapshot.childSnapshot(forPath: "two").hasChildren(), "Second time around")
        done = true
      }
    }

    waitUntil { done }
  }

  func testNumChildrenWorksCorrectly() {
    let node = randomNode()

    node.setValue(["one": 42, "two": ["a": 5], "three": ["a": 5, "b": 6]])

    var removedTwo = false
    var done = false

    node.observe(.value) { snapshot in
      if !removedTwo {
        XCTAssertEqual(snapshot.childrenCount, 3, "Total children")
        XCTAssertEqual(snapshot.childSnapshot(forPath: "one").childrenCount, 0, "One's children")
        XCTAssertEqual(snapshot.childSnapshot(forPath: "two").childrenCount, 1, "Two's children")
        XCTAssertEqual(snapshot.childSnapshot(forPath: "three").childrenCount, 2,
                       "Three's children")
        XCTAssertEqual(snapshot.childSnapshot(forPath: "four").childrenCount, 0,
                       "Four's children")

        removedTwo = true
        node.child("two").removeValue()
      } else {
        XCTAssertEqual(snapshot.childrenCount, 2, "Total children")
        XCTAssertEqual(snapshot.childSnapshot(forPath: "two").childrenCount, 0, "Two's children")
        done = true
      }
    }

    waitUntil { done }
  }

  func testSettingANodeWithChildrenToAPrimitiveAndBack() {
    // Can't tolerate stale data, so disable persistence.
    let (writeNode, readNode) = randomNodePair(persistence: false)

    let compound = ["a": 5, "b": 6]
    let number = 76

    /// Checks that `snapshot` is `compound`.
    func checkCompound(_ snapshot: DataSnapshot?, line: UInt = #line) {
      XCTAssertEqual(snapshot?.hasChildren(), true, "Has children", line: line)
      assertEqualValues(snapshot?.childSnapshot(forPath: "a").value, 5, "First child",
                        line: line)
      assertEqualValues(snapshot?.childSnapshot(forPath: "b").value, 6, "Second child",
                        line: line)
    }

    waitForSet(compound, at: writeNode)

    checkCompound(snapshot(of: writeNode))
    checkCompound(snapshot(of: readNode))

    waitForSet(number, at: writeNode)

    let primitive = snapshot(of: readNode)
    XCTAssertEqual(primitive?.hasChildren(), false, "No more children")
    assertEqualValues(primitive?.value, number, "Proper non compound value")

    waitForSet(compound, at: writeNode)

    checkCompound(snapshot(of: readNode))
  }

  func testWriteLeafRemoveLeafAddChildToRemovedNode() {
    let (writer, reader) = randomNodePair()

    writer.setValue(5)
    writer.removeValue()
    // Writes from one client reach the server in order, so all of them have been acknowledged when
    // the last one is.
    waitForSet(5, at: writer.child("abc"))

    var readValue: Any?
    reader.observe(.value) { readValue = $0.value }

    waitUntil { readValue != nil }

    assertEqualValues((readValue as? [String: Any])?["abc"], 5, "Should get 5")
  }

  func testListenForValueAndThenWriteOnANodeWithExistingData() {
    let (writer, reader) = randomNodePair()

    waitForSet(["a": 5, "b": 2], at: writer)

    var calls = 0
    reader.observe(.value) { snapshot in
      calls += 1
      if calls == 1 {
        assertEqualValues(snapshot.value, ["a": 10, "b": 2], "Got the correct value")
      } else {
        XCTFail("Should only be called once")
      }
    }

    reader.child("a").setValue(10)
    waitUntil { calls == 1 }
    reader.removeAllObservers()
  }

  func testSetPriorityOnNonexistentNodeFails() {
    let ref = randomNode()

    var ready = false
    ref.setPriority(5) { error, _ in
      XCTAssertNotNil(error, "This should not succeed")
      ready = true
    }

    waitUntil { ready }
  }

  func testSetPriorityOnExistentNodeSucceeds() {
    let ref = randomNode()

    var ready = false
    ref.setValue("hello!")
    ref.setPriority(5) { error, _ in
      XCTAssertNil(error, "This should succeed")
      ready = true
    }

    waitUntil { ready }
  }

  func testSetWithPrioritySetsValueAndPriority() {
    let (writer, reader) = randomNodePair()

    waitForSet("hello", at: writer, priority: 5)

    var writeSnap: DataSnapshot?
    var readSnap: DataSnapshot?
    writer.observe(.value) { writeSnap = $0 }
    reader.observe(.value) { readSnap = $0 }

    waitUntil { readSnap != nil && writeSnap != nil }

    assertEqualValues(readSnap?.value, "hello", "Got the value on the reader")
    assertEqualValues(writeSnap?.value, "hello", "Got the value on the writer")
    assertEqualValues(readSnap?.priority, 5, "Got the priority on the reader")
    assertEqualValues(writeSnap?.priority, 5, "Got the priority on the writer")
  }

  func testEffectsOfSetPriorityIsImmediatelyEvident() {
    let ref = randomNode()

    var values: [Any] = []
    var priorities: [Any] = []

    ref.observeSingleEvent(of: .value) { snapshot in
      values.append(snapshot.value ?? NSNull())
      priorities.append(snapshot.priority ?? NSNull())
    }
    ref.setValue(5)
    ref.setPriority(10)
    var ready = false
    ref.observe(.value) { snapshot in
      values.append(snapshot.value ?? NSNull())
      priorities.append(snapshot.priority ?? NSNull())
      ready = true
    }

    waitUntil { ready }

    assertEqualValues(values, [5, 5], "Expected both listeners to get 5")
    assertEqualValues(priorities, [NSNull(), 10] as [Any],
                      "The first listener should have missed the priority")
  }

  func testSetOverwritesPriorityOfTopLevelNodeAndSubnodes() {
    let (writer, reader) = randomNodePair()

    writer.setValue(["a": 5])
    writer.setPriority(10)
    writer.child("a").setPriority(18)
    waitForSet(["a": 7], at: writer)

    var ready = false
    reader.observe(.value) { snapshot in
      assertEqualValues(snapshot.priority, nil, "Expected null priority")
      let child = snapshot.childSnapshot(forPath: "a")
      assertEqualValues(child.priority, nil, "Child priority should be null too")
      ready = true
    }

    waitUntil { ready }
  }

  func testSetPriorityOfLeafSavesCorrectly() {
    let (writer, reader) = randomNodePair()

    waitForSet("testleaf", at: writer, priority: 992)

    var ready = false
    reader.observe(.value) { snapshot in
      assertEqualValues(snapshot.priority, 992, "Expected non-null priority")
      ready = true
    }

    waitUntil { ready }
  }

  func testSetPriorityOfObjectSavesCorrectly() {
    let (writer, reader) = randomNodePair()

    waitForSet(["a": 5], at: writer, priority: 991)

    var ready = false
    reader.observe(.value) { snapshot in
      assertEqualValues(snapshot.priority, 991, "Expected non-null priority")
      ready = true
    }

    waitUntil { ready }
  }

  func testSetWithPriorityFollowedBySetClearsPriority() {
    let (writer, reader) = randomNodePair()

    waitForSet(["a": 5], at: writer, priority: 991)
    waitForSet(["a": 19], at: reader)

    var ready = false
    reader.observe(.value) { snapshot in
      assertEqualValues(snapshot.priority, nil, "Expected null priority")
      ready = true
    }

    waitUntil { ready }
  }

  func testGetPriorityReturnsCorrectType() {
    let ref = randomNode()
    var snap: DataSnapshot?

    ref.observe(.value) { snap = $0 }

    /// Sets `value`, with `priority` if given, and returns the next value snapshot.
    func set(_ value: Any, priority: Any? = nil) -> DataSnapshot? {
      snap = nil
      if let priority {
        ref.setValue(value, andPriority: priority)
      } else {
        ref.setValue(value)
      }
      waitUntil { snap != nil }
      return snap
    }

    XCTAssertTrue(set("a")?.priority is NSNull, "Expect null priority")
    XCTAssertEqual(set("b", priority: 5)?.priority as? NSNumber, 5, "Expect priority")
    XCTAssertEqual(set("c", priority: "6")?.priority as? String, "6", "Expect priority")
    XCTAssertEqual(set("d", priority: 7)?.priority as? NSNumber, 7, "Expect priority")
    XCTAssertEqual(set([".value": "e", ".priority": 8])?.priority as? NSNumber, 8,
                   "Expect priority")
    XCTAssertEqual(set([".value": "f", ".priority": "8"])?.priority as? String, "8",
                   "Expect priority")
    XCTAssertTrue(set([".value": "e", ".priority": NSNull()])?.priority is NSNull,
                  "Expect priority")
  }

  func testExportValIncludesPriorities() {
    let ref = randomNode()
    let contents: [String: Any] = [
      "foo": ["bar": [".value": 5, ".priority": 7], ".priority": "hi"],
    ]
    var snap: DataSnapshot?
    ref.observe(.value) { snap = $0 }
    ref.setValue(contents)

    waitUntil { snap != nil }

    assertEqualValues(snap?.valueInExportFormat(), contents, "Expected priorities in snapshot")
  }

  func testPriorityIsOverwrittenByServer() {
    let (reader, writer) = randomNodePair()

    var event = 0
    var done = false
    reader.observe(.value) { snapshot in
      let priority = snapshot.priority
      if event == 0 {
        assertEqualValues(priority, 100, "Expect local priority")
      } else if event == 1 {
        assertEqualValues(priority, nil, "Expect remote priority")
      } else {
        XCTFail("Extra event")
      }
      event += 1
      if event == 2 {
        done = true
      }
    }

    writer.observe(.value) { snapshot in
      if let priority = snapshot.priority as? NSNumber, priority == 100 {
        writer.setValue("whatever")
      }
    }

    reader.setValue("hi", andPriority: 100)
    waitUntil { done }
  }

  func testLargeNumericPrioritiesWork() {
    let bigPriority: NSNumber = 1_356_721_306_842
    var ready = false
    let (reader, writer) = randomNodePair()

    waitForSet(5, at: writer, priority: bigPriority)

    var serverPriority: Any?
    reader.observe(.value) { snapshot in
      serverPriority = snapshot.priority
      ready = true
    }

    waitUntil { ready }

    assertEqualValues(serverPriority, bigPriority, "Expect big priority back")
  }

  func testToString() {
    let ref = randomNode()
    let parent = ref.parent!

    XCTAssertEqual(parent.description(), databaseURL)
    let child = parent.child("a/b/c")
    XCTAssertEqual(child.description(), "\(databaseURL)/a/b/c")
  }

  func testURLEncodingOfDescriptionAndURLDecodingOfNewFirebase() {
    var ready = false
    let test1 = "\(databaseURL)/a%b&c@d/space: /non-ascii_character:ø"
    let expected1 = "\(databaseURL)/a%25b%26c%40d/space%3A%20/non-ascii_character%3A%C3%B8"
    let ref = defaultDatabase.reference(fromURL: test1)
    XCTAssertEqual(ref.description(), expected1, "Encodes properly")

    let path = String(Int.random(in: 0 ..< 100_000_000))
    ref.child(path).setValue("testdata") { _, _ in
      let other = self.defaultDatabase.reference(fromURL: ref.description())
      other.child(path).observe(.value) { snapshot in
        assertEqualValues(snapshot.value, "testdata", "Expected to get testdata back")
        ready = true
      }
    }

    waitUntil { ready }
  }

  func testNameAtRootAndNonRootLocations() {
    let ref = defaultDatabase.reference(fromURL: databaseURL)
    XCTAssertNil(ref.key, "Root key should be nil")
    let child = ref.child("a")
    XCTAssertEqual(child.key, "a")
    let deeperChild = child.child("b/c")
    XCTAssertEqual(deeperChild.key, "c")
  }

  func testNameAndRefOnSnapshotsForRootAndNonRootLocations() {
    // This test writes at the root, so use a database with a namespace of its own instead of the
    // shared one, which other tests use at the same time.
    let namespace = "data-tests-\(UUID().uuidString.lowercased())"
    let ref = makeDatabase(url: "https://\(namespace).firebaseio.com").reference()

    var ready = false
    ref.removeValue { _, _ in ready = true }

    waitUntil { ready }

    ready = false
    ref.observe(.value) { snapshot in
      // `DataSnapshot.key` is nonnull in Swift, which would turn the root's nil key into an empty
      // string, so read it with key-value coding.
      XCTAssertNil(snapshot.value(forKey: "key"), "Root snap should not have a key")
      XCTAssertEqual(snapshot.ref.description(), ref.description(), "Refs should be equivalent")
      var childSnap = snapshot.childSnapshot(forPath: "a")
      XCTAssertEqual(childSnap.key, "a", "Properly keys children")
      var childRef = ref.child("a")
      XCTAssertEqual(childSnap.ref.description(), childRef.description(),
                     "Refs should be equivalent")
      childSnap = childSnap.childSnapshot(forPath: "b/c")
      childRef = childRef.child("b/c")
      XCTAssertEqual(childSnap.key, "c", "Properly keys children")
      XCTAssertEqual(childSnap.ref.description(), childRef.description(),
                     "Refs should be equivalent")
      ready = true
    }

    waitUntil { ready }

    ready = false
    // Generate a value event at the root.
    ref.setValue("foo")

    waitUntil { ready }
  }

  func testParentForRootAndNonRootLocations() {
    let ref = defaultDatabase.reference()

    XCTAssertNil(ref.parent, "Parent of root should be nil")

    var child = ref.child("a")
    XCTAssertEqual(child.parent?.description(), ref.description(),
                   "Should be equivalent locations")
    child = ref.child("a/b/c")
    XCTAssertEqual(child.parent?.parent?.parent?.description(), ref.description(),
                   "Should be equivalent locations")
  }

  func testSettingNumericKeysConvertsToStrings() {
    let ref = randomNode()

    let toSet: NSDictionary = [4: "hi", 5: "test"]

    assertThrowsException("Keys must be strings") { ref.setValue(toSet) }
  }

  func testSetChildAndListenAtRootRegressionTest() {
    let (writer, reader) = randomNodePair()

    var ready = false
    writer.removeValue()
    writer.child("foo").setValue("hi") { _, _ in
      reader.observe(.value) { snapshot in
        assertEqualValues(snapshot.value, ["foo": "hi"], "Got child")
        ready = true
      }
    }

    waitUntil { ready }
  }

  func testAccessingInvalidPathsThrows() {
    let badPaths = [".test", "test.", "fo$o", "[what", "ever]", "ha#sh"]

    for key in badPaths {
      for url in ["\(databaseURL)/\(key)", "\(databaseURL)/TESTS/\(key)"] {
        assertThrowsException("should throw for \(url)") {
          let ref = defaultDatabase.reference(fromURL: url)
          XCTFail("Should not get here with ref: \(ref.description())")
        }
      }
    }

    var ready = false
    let ref = randomNode()
    ref.observe(.value) { snapshot in
      for key in badPaths {
        self.assertThrowsException("should throw for \(key)") {
          _ = snapshot.childSnapshot(forPath: key)
        }
        self.assertThrowsException("should throw for \(key)") { _ = snapshot.hasChild(key) }
      }
      ready = true
    }
    ref.setValue(nil)

    waitUntil { ready }
  }

  func testSettingObjectsAtInvalidKeysThrow() {
    let ref = randomNode()
    let badPaths = [
      ".test", "test.", "fo$o", "[what", "ever]", "ha#sh", "/thing", "th/ing", "thing/",
    ]
    var badObjects: [[String: Any]] = []
    for key in badPaths {
      badObjects.append([key: "test"])
      badObjects.append(["deeper": [key: "test"]])
    }

    for badObject in badObjects {
      assertThrowsException("Should throw for \(badObject)") { ref.setValue(badObject) }
      assertThrowsException("Should throw for \(badObject)") {
        ref.setValue(badObject, andPriority: 5)
      }
      assertThrowsException("Should throw for \(badObject)") {
        ref.onDisconnectSetValue(badObject)
      }
      assertThrowsException("Should throw for \(badObject)") {
        ref.onDisconnectSetValue(badObject, andPriority: 5)
      }
      // XXX transaction
    }
  }

  func testSettingInvalidObjectsThrow() {
    let ref = randomNode()

    assertThrowsException("Should throw") { ref.setValue(Date()) }

    assertThrowsException("Should throw") {
      ref.setValue(["invalid": "data", ".sv": "timestamp"])
    }

    assertThrowsException("Should throw") { ref.setValue([".value": [String: Any]()]) }
  }

  func testInvalidUpdateThrow() {
    let ref = randomNode()
    let badUpdates: [[AnyHashable: Any]] = [
      ["/": "t", "a": "t"], ["a": "t", "a/b": "t"], ["/a": "t", "a/b": "t"],
      ["/a/b": "t", "a": "t"], ["/a/b/.priority": "t", "/a/b": "t"],
      ["/a/b/.sv": "timestamp"], ["/a/b/.value": "t"], ["/a/b/.priority": ["x": "y"]],
    ]

    for update in badUpdates {
      assertThrowsException("Should throw for \(update)") { ref.updateChildValues(update) }
      assertThrowsException("Should throw for \(update)") {
        ref.onDisconnectUpdateChildValues(update)
      }
    }
  }
}
