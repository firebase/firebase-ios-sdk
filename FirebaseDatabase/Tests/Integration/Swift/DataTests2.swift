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

/// Tests of reading and writing data. Ported from the second part of `FData.m`, from
/// `testSettingNull` to the end. `DataTests` has the first part.
final class DataTests2: DatabaseTestCase {
  func testSettingNull() {
    let ref = randomNode()

    assertNoException("Should not throw") { ref.setValue(nil) }
    assertNoException("Should not throw") { ref.setValue(NSNull()) }
  }

  func testSettingNaN() {
    let ref = randomNode()
    assertThrowsException("Should throw") { ref.setValue(NSDecimalNumber.notANumber) }
  }

  func testSettingInvalidPriority() {
    let ref = randomNode()
    assertThrowsException("Should throw") {
      ref.setValue("3", andPriority: NSDecimalNumber.notANumber)
    }
    assertThrowsException("Should throw") { ref.setValue("4", andPriority: [String: Any]()) }
    assertThrowsException("Should throw") { ref.setValue("5", andPriority: [Any]()) }
  }

  func testRemoveFromOnMobileGraffitiBugAtAngelHack() {
    let node = randomNode()

    var done = false

    node.observe(.childAdded) { snapshot in
      node.child(snapshot.key).removeValue { _, _ in
        done = true
      }
    }

    node.childByAutoId().setValue("moo")

    waitUntil { done }

    XCTAssertTrue(done, "Properly finished")
  }

  func testSetANodeWithAQuotedKey() {
    let node = randomNode()

    var done = false
    var snap: DataSnapshot?

    node.observe(.value) { snapshot in
      snap = snapshot
    }

    node.setValue(["\"herp\"": 1234]) { _, _ in
      done = true
      assertEqualValues(snap?.childSnapshot(forPath: "\"herp\"").value, 1234, "Got it back")
    }

    waitUntil { done }

    XCTAssertTrue(done, "Properly finished")
  }

  func testSetANodeWithASingleQuoteKey() {
    let node = randomNode()

    var done = false
    var snap: DataSnapshot?

    node.observe(.value) { snapshot in
      snap = snapshot
    }

    node.setValue(["\"": 1234]) { _, _ in
      done = true
      assertEqualValues(snap?.childSnapshot(forPath: "\"").value, 1234, "Got it back")
    }

    waitUntil { done }

    XCTAssertTrue(done, "Properly finished")
  }

  func testEmptyChildGetValueEventBeforeParent() {
    let node = randomNode()

    let eventTester = EventTester(self)
    eventTester.addExpectedEvents([
      (node.child("a/aa/aaa"), .value, nil),
      (node.child("a/aa"), .value, nil),
      (node.child("a"), .value, nil),
    ])

    node.setValue(["b": 5])

    eventTester.wait()
  }

  // iOS behavior is different from what the recursive set test looks for. We don't raise events
  // synchronously.

  func testOnAfterSetWaitsForLatestData() {
    // We test here that we don't cache sets, but they would be persisted so make sure we are
    // running
    // without persistence.
    let (node1, node2) = randomNodePair(persistence: false)

    waitForSet(5, at: node1)
    waitForSet(42, at: node2)

    var ready = false
    node1.observe(.value) { snapshot in
      XCTAssertEqual(snapshot.value as? Int, 42, "Should not have cached earlier set")
      ready = true
    }

    waitUntil { ready }
  }

  func testOnceWaitsForLatestData() {
    // Can't tolerate stale data; so disable persistence. Use databases of its own: a listener that
    // another test left at an ancestor of node1 on a shared database would answer the single event
    // from its cache, which can be older than node2's acknowledged write.
    let key = randomNode().key!
    let node1 = makeDatabase().reference(withPath: key)
    let node2 = makeDatabase().reference(withPath: key)

    XCTAssertTrue(snapshot(of: node1)?.value is NSNull, "First value should be null")

    waitForSet(5, at: node2)
    XCTAssertEqual(snapshot(of: node1)?.value as? Int, 5, "Should get first value")

    waitForSet(42, at: node2)
    XCTAssertEqual(snapshot(of: node1)?.value as? Int, 42, "Got second number")
  }

  func testMemoryFreeingOnUnlistenDoesNotCorruptData() {
    // Can't tolerate stale data; so disable persistence.
    let (one, two) = randomNodePair(persistence: false)
    let node2 = one.root.childByAutoId()

    var hasRun = false
    var ready = false
    let handle1 = one.observe(.value) { snapshot in
      if !hasRun {
        hasRun = true
        XCTAssertTrue(snapshot.value is NSNull, "First time should be null")
        one.setValue("test") { _, _ in
          ready = true
        }
      }
    }

    waitUntil { ready }

    one.removeObserver(withHandle: handle1)

    waitForSet("hello", at: node2)
    XCTAssertEqual(snapshot(of: one)?.value as? String, "test", "Get back the value we set above")
    XCTAssertEqual(snapshot(of: two)?.value as? String, "test", "Get back the value we set above")

    // write {x: 1, y : {t: 2, u: 3}}
    // Listen at /. Then listen at /x/t
    // unlisten at /y/t. Off at /. Once at /. Ensure data is still all there.
    // Once at /y. Ensure data is still all there.
    let (refOne, _) = randomNodePair(persistence: false)

    ready = false
    var deepListen: DatabaseHandle = 0
    var slashListen: DatabaseHandle = 0
    refOne.setValue(["x": 1, "y": ["t": 2, "u": 3]]) { _, _ in
      slashListen = refOne.observe(.value) { _ in
        deepListen = refOne.child("y/t").observe(.value) { _ in
          refOne.child("y/t").removeObserver(withHandle: deepListen)
          refOne.removeObserver(withHandle: slashListen)
          ready = true
        }
      }
    }

    waitUntil { ready }

    waitForSet("test", at: refOne.child("x"))
    assertEqualValues(snapshot(of: refOne)?.value, ["x": "test", "y": ["t": 2, "u": 3]],
                      "Got the final value")
  }

  func testUpdateRaisesCorrectLocalEvents() {
    let node = randomNode()

    node.observeSingleEvent(of: .value) { _ in }

    waitForSet(["a": 1, "b": 2, "c": 3, "d": 4], at: node)

    let eventTester = EventTester(self)
    eventTester.addExpectedEvents([
      (node.child("a"), .value, nil),
      (node.child("d"), .value, nil),
      (node, .childChanged, "a"),
      (node, .childChanged, "d"),
      (node, .value, nil),
    ])

    eventTester.waitForInitialization()

    node.updateChildValues(["a": 4, "d": 1])

    eventTester.wait()
  }

  func testUpdateRaisesCorrectRemoteEvents() {
    let (reader, writer) = randomNodePair()

    waitForSet(["a": 1, "b": 2, "c": 3, "d": 4], at: writer)

    let eventTester = EventTester(self)
    eventTester.addExpectedEvents([
      (reader.child("a"), .value, nil),
      (reader.child("d"), .value, nil),
      (reader, .childChanged, "a"),
      (reader, .childChanged, "d"),
      (reader, .value, nil),
    ])

    eventTester.waitForInitialization()

    writer.updateChildValues(["a": 4, "d": 1])

    eventTester.wait()

    assertEqualValues(snapshot(of: reader)?.value, ["a": 4, "b": 2, "c": 3, "d": 1],
                      "Got expected results")
  }

  func testUpdateChangesAreStoredCorrectlyByTheServer() {
    let (reader, writer) = randomNodePair()

    waitForSet(["a": 1, "b": 2, "c": 3, "d": 4], at: writer)

    waitForUpdate(["a": 42], at: writer)

    assertEqualValues(snapshot(of: reader)?.value, ["a": 42, "b": 2, "c": 3, "d": 4],
                      "Expected updated value")
  }

  func testUpdateDoesntAffectPriorityLocally() {
    let ref = randomNode()

    var snap: DataSnapshot?
    ref.observe(.value) { snapshot in
      snap = snapshot
    }

    ref.setValue(["a": 1, "b": 2, "c": 3], andPriority: "testpri")

    waitUntil { snap != nil }

    XCTAssertEqual(snap?.priority as? String, "testpri", "Got initial priority")
    snap = nil

    ref.updateChildValues(["a": 4])
    waitUntil { snap != nil }

    XCTAssertEqual(snap?.priority as? String, "testpri", "Got initial priority")
  }

  func testUpdateDoesntAffectPriorityRemotely() {
    let (reader, writer) = randomNodePair()

    waitForSet(["a": 1, "b": 2, "c": 3], at: writer, priority: "testpri")

    XCTAssertEqual(snapshot(of: reader)?.priority as? String, "testpri",
                   "Expected initial priority")

    waitForUpdate(["a": 4], at: writer)

    XCTAssertEqual(snapshot(of: reader)?.priority as? String, "testpri",
                   "Expected initial priority")
  }

  func testUpdateReplacesChildrenAndIsNotRecursive() {
    let (reader, writer) = randomNodePair()

    var localSnap: DataSnapshot?

    writer.observe(.value) { snapshot in
      localSnap = snapshot
    }

    writer.setValue(["a": ["aa": 1, "ab": 2]])
    waitForUpdate(["a": ["aa": 1]], at: writer)

    let expected = ["a": ["aa": 1]]
    assertEqualValues(snapshot(of: reader)?.value, expected, "Should get new value")

    waitUntil { isEqualValue(localSnap?.value, expected) }
  }

  func testDeepUpdatesWork() {
    let (reader, writer) = randomNodePair()

    var localSnap: DataSnapshot?

    writer.observe(.value) { snapshot in
      localSnap = snapshot
    }

    writer.setValue(["a": ["aa": 1, "ab": 2]])
    waitForUpdate([
      "a/aa": 10,
      ".priority": 3.0,
      "a/ab": [".priority": 2.0, ".value": 20],
    ], at: writer)

    let expected = ["a": ["aa": 10, "ab": 20]]
    assertEqualValues(snapshot(of: reader)?.value, expected, "Should get new value")

    waitUntil { isEqualValue(localSnap?.value, expected) }
  }

  // Type signature means we don't need a test for updating scalars. They wouldn't compile.

  func testEmptyUpdateWorks() {
    let ref = randomNode()

    let error = waitForUpdate([:], at: ref)
    XCTAssertNil(error, "Should not be an error")
  }

  // XXX update stress test

  func testUpdateFiresCorrectEventWhenAChildIsDeleted() {
    let (reader, writer) = randomNodePair()

    var localSnap: DataSnapshot?
    var remoteSnap: DataSnapshot?

    waitForSet(["a": 12, "b": 6], at: writer)
    writer.observe(.value) { snapshot in
      localSnap = snapshot
    }

    reader.observe(.value) { snapshot in
      remoteSnap = snapshot
    }

    waitUntil { localSnap != nil && remoteSnap != nil }

    localSnap = nil
    remoteSnap = nil

    writer.updateChildValues(["a": NSNull()])

    waitUntil { localSnap != nil && remoteSnap != nil }

    let expected = ["b": 6]
    assertEqualValues(remoteSnap?.value, expected, "Removed child")
    assertEqualValues(localSnap?.value, expected, "Removed child")
  }

  func testUpdateFiresCorrectEventOnNewChildren() {
    let (reader, writer) = randomNodePair()

    var localSnap: DataSnapshot?
    var remoteSnap: DataSnapshot?

    writer.child("a").observe(.value) { snapshot in
      localSnap = snapshot
    }

    reader.child("a").observe(.value) { snapshot in
      remoteSnap = snapshot
    }

    waitUntil { localSnap != nil && remoteSnap != nil }

    localSnap = nil
    remoteSnap = nil

    writer.updateChildValues(["a": 42])

    waitUntil { localSnap != nil && remoteSnap != nil }

    XCTAssertEqual(remoteSnap?.value as? Int, 42, "Added child")
    XCTAssertEqual(localSnap?.value as? Int, 42, "Added child")
  }

  func testUpdateFiresCorrectEventOnDeletedChildren() {
    let (reader, writer) = randomNodePair()

    var localSnap: DataSnapshot?
    var remoteSnap: DataSnapshot?
    waitForSet(["a": 12], at: writer)
    writer.child("a").observe(.value) { snapshot in
      localSnap = snapshot
    }

    reader.child("a").observe(.value) { snapshot in
      remoteSnap = snapshot
    }

    waitUntil { localSnap != nil && remoteSnap != nil }

    localSnap = nil
    remoteSnap = nil

    writer.updateChildValues(["a": NSNull()])

    waitUntil { localSnap != nil && remoteSnap != nil }

    XCTAssertTrue(remoteSnap?.value is NSNull, "Removed child")
    XCTAssertTrue(localSnap?.value is NSNull, "Removed child")
  }

  func testUpdateFiresCorrectEventOnChangedChildren() {
    let (reader, writer) = randomNodePair()

    waitForSet(["a": 12], at: writer)

    var localSnap: DataSnapshot?
    var remoteSnap: DataSnapshot?

    writer.child("a").observe(.value) { snapshot in
      localSnap = snapshot
    }

    reader.child("a").observe(.value) { snapshot in
      remoteSnap = snapshot
    }

    waitUntil { localSnap != nil && remoteSnap != nil }

    localSnap = nil
    remoteSnap = nil

    waitForUpdate(["a": 11], at: writer)

    waitUntil { localSnap != nil && remoteSnap != nil }

    XCTAssertEqual(remoteSnap?.value as? Int, 11, "Changed child")
    XCTAssertEqual(localSnap?.value as? Int, 11, "Changed child")
  }

  func testUpdateOfPriorityWorks() {
    let (reader, writer) = randomNodePair()

    writer.setValue(["a": 5, ".priority": "pri1"])
    waitForUpdate([
      "a": 6,
      ".priority": "pri2",
      "b": [".priority": "pri3", "c": 10],
    ], at: writer)

    let snapshot = self.snapshot(of: reader)
    assertEqualValues(snapshot?.childSnapshot(forPath: "a").value, 6,
                      "Should match write values")
    XCTAssertEqual(snapshot?.priority as? String, "pri2", "Should get updated priority")
    XCTAssertEqual(snapshot?.childSnapshot(forPath: "b").priority as? String, "pri3",
                   "Should get updated priority")
    assertEqualValues(snapshot?.childSnapshot(forPath: "b/c").value, 10,
                      "Should match write values")
  }

  func testSetWithCircularReferenceFails() {
    let ref = randomNode()

    let toSet = NSMutableDictionary()
    let lol: NSDictionary = ["foo": "bar", "circular": toSet]
    toSet["lol"] = lol

    assertThrowsException("Should not be able to set circular dictionary") {
      ref.setValue(toSet)
    }
  }

  func testLargeNumbers() {
    let ref = randomNode()

    let jsMaxInt = 9_007_199_254_740_992
    let jsMaxIntPlusOne = jsMaxInt + 1
    var toSet = NSNumber(value: jsMaxIntPlusOne)
    ref.setValue(toSet)

    var snap: DataSnapshot?
    ref.observe(.value) { snapshot in
      snap = snapshot
    }

    waitUntil { snap != nil }

    XCTAssertEqual(snap?.value as? NSNumber, toSet, "Should get back same number")

    toSet = NSNumber(value: Int.max)
    snap = nil

    ref.setValue(toSet)

    waitUntil { snap != nil }

    XCTAssertEqual(snap?.value as? NSNumber, toSet, "Should get back same number")

    snap = nil
    toSet = NSNumber(value: Double.greatestFiniteMagnitude)
    ref.setValue(toSet)

    waitUntil { snap != nil }

    XCTAssertEqual(snap?.value as? NSNumber, toSet, "Should get back same number")
  }

  func testParentDeleteShadowsChildListeners() {
    let (writer, deleter) = randomNodePair()

    let childName = writer.childByAutoId().key!

    var called = false
    deleter.child(childName).observe(.value) { snapshot in
      XCTAssertFalse(called, "Should only be hit once")
      called = true
      XCTAssertTrue(snapshot.value is NSNull, "Value should be null")
    }

    waitUntil { called }

    // Take the deleter offline so that the server applies the writer's set before the deleter's
    // remove, and the deleter learns about the set only while its remove is still pending.
    // Otherwise the remove can reach the server first, and the set then legitimately raises an
    // event for "foo".
    goOffline(deleter)
    waitForSet("foo", at: writer.child(childName))

    var done = false
    deleter.removeValue { _, _ in
      done = true
    }
    goOnline(deleter)

    waitUntil { done }
    waitForEvents(deleter)
    deleter.child(childName).removeAllObservers()
  }

  func testParentDeleteShadowsChildListenersWithNonDefaultQuery() {
    let (writer, deleter) = randomNodePair()

    let childName = writer.childByAutoId().key!

    var queryCalled = false
    var deepChildCalled = false
    let query = deleter.child(childName).queryOrderedByPriority()
      .queryStarting(atValue: nil, childKey: "b")
    query.observe(.value) { snapshot in
      XCTAssertFalse(queryCalled, "Should only be hit once")
      queryCalled = true
      XCTAssertTrue(snapshot.value is NSNull, "Value should be null")
    }

    deleter.child(childName).child("a").observe(.value) { snapshot in
      XCTAssertFalse(deepChildCalled, "Should only be hit once")
      deepChildCalled = true
      XCTAssertTrue(snapshot.value is NSNull, "Value should be null")
    }

    waitUntil { deepChildCalled && queryCalled }

    var done = false
    writer.child(childName).setValue("foo")
    deleter.removeValue { _, _ in
      done = true
    }

    waitUntil { done }
    waitForEvents(deleter)
    query.removeAllObservers()
    deleter.child(childName).child("a").removeAllObservers()
  }

  func testLocalServerTimestampEventuallyButNotImmediatelyMatchServer() {
    let (writer, reader) = randomNodePair()

    var readSnaps: [DataSnapshot] = []
    var writeSnaps: [DataSnapshot] = []

    reader.observe(.value) { snapshot in
      if !(snapshot.value is NSNull) {
        readSnaps.append(snapshot)
      }
    }

    writer.observe(.value) { snapshot in
      if !(snapshot.value is NSNull) {
        writeSnaps.append(snapshot)
      }
    }

    writer.setValue(ServerValue.timestamp(), andPriority: ServerValue.timestamp())

    waitForServerTimestampEvents(writeSnaps: { writeSnaps }, readSnaps: { readSnaps })
  }

  func testServerTimestampSetWithPriorityRemoteEvents() {
    let (writer, reader) = randomNodePair()

    let data: [String: Any] = [
      "a": ServerValue.timestamp(),
      "b": [".value": ServerValue.timestamp(), ".priority": ServerValue.timestamp()],
    ]

    waitForSet(data, at: writer, priority: ServerValue.timestamp())

    let snapshot = self.snapshot(of: reader)
    let value = snapshot?.value as? [String: Any]
    assertRecentTimestamp(snapshot?.priority, in: snapshot)
    assertEqualValues(snapshot?.priority, value?["a"],
                      "Should get back matching ServerValue.TIMESTAMP")
    assertEqualValues(snapshot?.priority, value?["b"],
                      "Should get back matching ServerValue.TIMESTAMP")
    assertEqualValues(snapshot?.priority, snapshot?.childSnapshot(forPath: "b").priority,
                      "Should get back matching ServerValue.TIMESTAMP")
  }

  func testServerTimestampSetPriorityRemoteEvents() {
    let (writer, reader) = randomNodePair()

    var snap: DataSnapshot?
    reader.observe(.childMoved) { snapshot in
      snap = snapshot
    }

    waitForSet(1, at: writer.child("a"))
    waitForSet(1, at: writer.child("b"), priority: 1)
    // Wait until the reader has both children, so that changing the priority of "a" moves it
    // after "b".
    waitForValue(of: reader, toBe: ["a": 1, "b": 1])

    var done = false
    writer.child("a").setPriority(ServerValue.timestamp()) { _, _ in
      done = true
    }

    waitUntil { done && snap != nil }

    assertRecentTimestamp(snap?.priority, in: snap)
  }

  func testServerTimestampUpdateRemoteEvents() {
    let (writer, reader) = randomNodePair()

    var snap: DataSnapshot?
    var done = false
    reader.observe(.value) { snapshot in
      snap = snapshot
      if snapshot.childSnapshot(forPath: "a/b/d").exists() {
        done = true
      }
    }

    writer.child("a/b/c").setValue(1)
    writer.child("a").updateChildValues(["b": ["c": ServerValue.timestamp(), "d": 1]])

    waitUntil { done }

    assertRecentTimestamp(snap?.childSnapshot(forPath: "a/b/c").value, in: snap)
  }

  func testServerTimestampSetWithPriorityLocalEvents() {
    let node = randomNode()

    let data: [String: Any] = [
      "a": ServerValue.timestamp(),
      "b": [".value": ServerValue.timestamp(), ".priority": ServerValue.timestamp()],
    ]

    node.observe(.value) { _ in }

    waitForSet(data, at: node, priority: ServerValue.timestamp())

    let snapshot = self.snapshot(of: node)
    let value = snapshot?.value as? [String: Any]
    assertRecentTimestamp(snapshot?.priority, in: snapshot)
    assertEqualValues(snapshot?.priority, value?["a"],
                      "Should get back matching ServerValue.TIMESTAMP")
    assertEqualValues(snapshot?.priority, value?["b"],
                      "Should get back matching ServerValue.TIMESTAMP")
    assertEqualValues(snapshot?.priority, snapshot?.childSnapshot(forPath: "b").priority,
                      "Should get back matching ServerValue.TIMESTAMP")
  }

  func testServerTimestampSetPriorityLocalEvents() {
    let node = randomNode()

    var snap: DataSnapshot?
    node.observe(.childMoved) { snapshot in
      snap = snapshot
    }

    var done = false

    node.child("a").setValue(1, andPriority: nil)
    node.child("b").setValue(1, andPriority: 1)
    node.child("a").setPriority(ServerValue.timestamp()) { _, _ in
      done = true
    }

    waitUntil { done }

    assertRecentTimestamp(snap?.priority, in: snap)
  }

  func testServerTimestampUpdateLocalEvents() {
    let node1 = randomNode()

    var snap1: DataSnapshot?
    node1.observe(.value) { snapshot in
      snap1 = snapshot
    }

    var snap2: DataSnapshot?
    node1.observe(.value) { snapshot in
      snap2 = snapshot
    }

    node1.runTransactionBlock { currentData in
      currentData.value = ServerValue.timestamp()
      return TransactionResult.success(withValue: currentData)
    }

    // Wait for the transaction's value. The Objective-C test compared the values with nil, which a
    // snapshot's value never is, so it waited only for the first events.
    waitUntil { snap1?.exists() == true && snap2?.exists() == true }

    assertRecentTimestamp(snap1?.value, in: snap1)
    assertRecentTimestamp(snap2?.value, in: snap2)
  }

  func testServerTimestampTransactionLocalEvents() {
    let node = randomNode()

    var snap: DataSnapshot?
    node.observe(.value) { snapshot in
      snap = snapshot
    }

    node.child("a/b/c").setValue(1)
    node.child("a").updateChildValues(["b": ["c": ServerValue.timestamp(), "d": 1]])

    // Wait for the update. The Objective-C test compared the value of "a/b/d" with nil, which a
    // snapshot's value never is, so it waited only for the first event, from the set.
    waitUntil { snap?.childSnapshot(forPath: "a/b/d").exists() == true }

    assertRecentTimestamp(snap?.childSnapshot(forPath: "a/b/c").value, in: snap)
  }

  func testServerIncrementOverwritesExistingDataOnline() {
    checkServerIncrementOverwritesExistingData(online: true)
  }

  func testServerIncrementOverwritesExistingDataOffline() {
    checkServerIncrementOverwritesExistingData(online: false)
  }

  private func checkServerIncrementOverwritesExistingData(online: Bool,
                                                          file: StaticString = #filePath,
                                                          line: UInt = #line) {
    let ref = randomNode()
    var found: [Any] = []
    var expected: [Any] = []
    ref.observe(.value) { snapshot in
      found.append(snapshot.value as Any)
    }

    // Going offline ensures that local events get queued up before server events.
    if !online {
      goOffline(ref)
    }

    // null + incr
    ref.setValue(ServerValue.increment(1))
    expected.append(1)

    // number + incr
    ref.setValue(5)
    ref.setValue(ServerValue.increment(1))
    expected.append(5)
    expected.append(6)

    // string + incr
    ref.setValue("hello")
    ref.setValue(ServerValue.increment(1))
    expected.append("hello")
    expected.append(1)

    // object + incr
    ref.setValue(["hello": "world"])
    ref.setValue(ServerValue.increment(1))
    expected.append(["hello": "world"])
    expected.append(1)

    waitUntil(file: file, line: line) { found.count == expected.count }
    assertEqualValues(found, expected, file: file, line: line)

    if !online {
      goOnline(ref)
    }
  }

  func testServerIncrementPriorityOnline() {
    checkServerIncrementPriority(online: true)
  }

  func testServerIncrementPriorityOffline() {
    checkServerIncrementPriority(online: false)
  }

  private func checkServerIncrementPriority(online: Bool, file: StaticString = #filePath,
                                            line: UInt = #line) {
    let ref = randomNode()
    // Going offline ensures that local events get queued up before server events.
    // Also necessary because increment may not be live yet in the server.
    if !online {
      goOffline(ref)
    }
    var found: [Any] = []
    var expected: [Any] = []
    ref.observe(.value) { snapshot in
      found.append(snapshot.priority as Any)
    }

    // null + incr
    ref.setValue(0, andPriority: ServerValue.increment(1))
    expected.append(1)
    ref.setValue(0, andPriority: ServerValue.increment(1.5))
    expected.append(2.5)

    waitUntil(file: file, line: line) { found.count == expected.count }
    assertEqualValues(found, expected, file: file, line: line)

    if !online {
      goOnline(ref)
    }
  }

  func testServerIncrementOverflowAndTypeCoercion() {
    let ref = randomNode()
    var found: [Any] = []
    var foundTypes: [String] = []
    var expected: [Any] = []
    var expectedTypes: [String] = []
    ref.observe(.value) { snapshot in
      found.append(snapshot.value as Any)
      foundTypes.append((snapshot.value as? NSNumber).map { String(cString: $0.objCType) } ?? "")
    }

    // Going offline ensures that local events get queued up before server events.
    // Also necessary because increment may not be live yet in the server.
    goOffline(ref)

    // Like `@1` in Objective-C, these numbers hold an `int`.
    let one = NSNumber(value: Int32(1))
    let minusOne = NSNumber(value: Int32(-1))
    let intType = "i" // @encode(int)
    let doubleType = "d" // @encode(double)

    // long + double = double
    ref.setValue(one)
    ref.setValue(ServerValue.increment(NSNumber(value: 1.0)))
    expected.append(one)
    expected.append(2.0)
    expectedTypes.append(intType)
    expectedTypes.append(doubleType)

    // double + long = double
    ref.setValue(1.5)
    ref.setValue(ServerValue.increment(one))
    expected.append(1.5)
    expected.append(2.5)
    expectedTypes.append(doubleType)
    expectedTypes.append(doubleType)

    // long overflow = double
    ref.setValue(one)
    ref.setValue(ServerValue.increment(NSNumber(value: Int.max)))
    expected.append(one)
    expected.append(Double(Int.max) + 1.0)
    expectedTypes.append(intType)
    expectedTypes.append(doubleType)

    // unsigned long long overflow = double
    ref.setValue(one)
    ref.setValue(ServerValue.increment(NSNumber(value: UInt64.max)))
    expected.append(one)
    expected.append(Double(UInt64.max) + 1)
    expectedTypes.append(intType)
    expectedTypes.append(doubleType)

    // long underflow = double
    ref.setValue(minusOne)
    ref.setValue(ServerValue.increment(NSNumber(value: Int.min)))
    expected.append(minusOne)
    expected.append(Double(Int.min) - 1.0)
    expectedTypes.append(intType)
    expectedTypes.append(doubleType)

    waitUntil { found.count == expected.count && foundTypes.count == expectedTypes.count }
    XCTAssertEqual(foundTypes, expectedTypes)
    assertEqualValues(found, expected)
    goOnline(ref)
  }

  func testUpdateAfterChildSet() {
    let node = randomNode()

    var done = false
    node.setValue(["a": "a"]) { _, _ in
      node.observe(.value) { snapshot in
        if snapshot.childrenCount == 3, snapshot.hasChild("a"), snapshot.hasChild("b"),
           snapshot.hasChild("c") {
          done = true
        }
      }

      node.child("b").setValue("b")

      node.updateChildValues(["c": "c"])
    }

    waitUntil { done }
  }

  func testDeltaSyncNoDataUpdatesAfterReconnect() {
    let ref = randomNode()
    let ref2 = makeDatabase().reference(withPath: ref.key!)
    let data: [String: Any] = ["a": 1, "b": 2, "c": [".priority": 3, ".value": 3], "d": 4]
    waitForSet(data, at: ref)

    var gotData = false
    ref2.observe(.value) { snapshot in
      XCTAssertFalse(gotData, "event triggered twice.")
      gotData = true
      assertEqualValues(snapshot.valueInExportFormat(), data, "Got wrong data.")
    }

    waitUntil { gotData }

    var done = false
    XCTAssertEqual(DatabaseTestSupport.dataUpdateCount(for: ref2), 1,
                   "Should have gotten one update.")

    // Bounce connection
    ref2.database.goOffline()
    ref2.database.goOnline()

    ref2.root.child(".info/connected").observe(.value) { snapshot in
      if (snapshot.value as? Bool) == true {
        // We're connected. Do one more round-trip to make sure all state restoration is done.
        ref2.root.child("foobar/empty/blah").setValue(nil) { _, _ in
          XCTAssertEqual(DatabaseTestSupport.dataUpdateCount(for: ref2), 1,
                         "Should have gotten one update.")
          done = true
        }
      }
    }

    waitUntil { done }

    // The database is deleted when the test ends.
  }

  func testServerTimestampEventualConsistencyBetweenLocalAndRemote() {
    let (writer, reader) = randomNodePair()

    var writerSnap: DataSnapshot?
    var readerSnap: DataSnapshot?

    reader.observe(.value) { snapshot in
      readerSnap = snapshot
    }

    writer.observe(.value) { snapshot in
      writerSnap = snapshot
    }

    writer.setValue(ServerValue.timestamp(), andPriority: ServerValue.timestamp())

    waitUntil {
      guard let readerValue = readerSnap?.value as? NSNumber,
            let writerValue = writerSnap?.value as? NSNumber else {
        return false
      }
      return readerValue.doubleValue == writerValue.doubleValue
    }
  }

  // Listens at a location and then creates a bunch of children, waiting for them all to complete.
  func testChildAddedPerf1() throws {
    try XCTSkipUnless(DatabaseTestCase.runPerfTests, "Performance tests are disabled")

    let ref = randomNode()
    ref.observe(.childAdded) { _ in }

    let start = Date()
    let count = 1000
    var finished: Date?
    for i in 0 ..< count {
      ref.childByAutoId().setValue("01234567890123456789012345678901234567890123456789") { _, _ in
        if i == count - 1 {
          finished = Date()
        }
      }
    }
    waitUntil(timeout: 300) { finished != nil }
    NSLog("Elapsed: %f", finished?.timeIntervalSince(start) ?? 0)
  }

  // Listens at a location, then adds a bunch of grandchildren under a single child.
  func testDeepChildAddedPerf1() throws {
    try XCTSkipUnless(DatabaseTestCase.runPerfTests, "Performance tests are disabled")

    let ref = randomNode()
    let childRef = ref.child("child")

    ref.observe(.childAdded) { _ in }

    let start = Date()
    let count = 1000
    var finished: Date?
    for i in 0 ..< count {
      childRef.childByAutoId()
        .setValue("01234567890123456789012345678901234567890123456789") { _, _ in
          if i == count - 1 {
            finished = Date()
          }
        }
    }
    waitUntil(timeout: 300) { finished != nil }

    NSLog("Elapsed: %f", finished?.timeIntervalSince(start) ?? 0)
  }

  // Listens at a location, then adds a bunch of grandchildren under a single child, but does it
  // with
  // merges. NOTE[2015-07-14]: This test is still pretty slow, because [FWriteTree removeWriteId]
  // ends
  // up rebuilding the tree after every ack.
  func testDeepChildAddedPerfViaMerge1() throws {
    try XCTSkipUnless(DatabaseTestCase.runPerfTests, "Performance tests are disabled")

    let ref = randomNode()
    let childRef = ref.child("child")

    ref.observe(.childAdded) { _ in }

    let start = Date()
    let count = 250
    var finished: Date?
    for i in 0 ..< count {
      let childName = childRef.childByAutoId().key!
      childRef.updateChildValues(
        [childName: "01234567890123456789012345678901234567890123456789"]
      ) { _, _ in
        if i == count - 1 {
          finished = Date()
        }
      }
    }
    waitUntil(timeout: 300) { finished != nil }

    NSLog("Elapsed: %f", finished?.timeIntervalSince(start) ?? 0)
  }

  // MARK: - Helpers

  /// Asserts that `value`, from `snapshot`, is a server timestamp within two seconds of now.
  /// "Now" is the client's estimate of the server's time, so a skewed device clock doesn't matter,
  /// and a timestamp in the future fails.
  private func assertRecentTimestamp(_ value: Any?, in snapshot: DataSnapshot?,
                                     file: StaticString = #filePath, line: UInt = #line) {
    guard let snapshot else {
      XCTFail("No snapshot", file: file, line: line)
      return
    }
    let now = (DatabaseTestSupport.serverTime(for: snapshot.ref) * 1000).rounded()
    let timestamp = value as? NSNumber
    XCTAssertNotNil(timestamp, "Should get back number", file: file, line: line)
    XCTAssertLessThan(abs(now - (timestamp?.doubleValue ?? 0)), 2000,
                      "Number should be close to now", file: file, line: line)
  }
}
