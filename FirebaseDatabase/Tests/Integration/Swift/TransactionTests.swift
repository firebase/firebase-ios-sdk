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

/// Tests of `runTransactionBlock`. Ported from `FTransactionTest.m`.
final class TransactionTests: DatabaseTestCase {
  func testNewValueIsImmediatelyVisible() {
    let node = randomNode()

    var runOnce = false
    node.child("foo").runTransactionBlock { currentValue in
      runOnce = true
      currentValue.value = 42
      return TransactionResult.success(withValue: currentValue)
    }

    waitUntil { runOnce }

    var ready = false
    node.child("foo").observe(.value) { snapshot in
      if !ready {
        assertEqualValues(snapshot.value, 42, "Got value set in transaction")
        ready = true
      }
    }

    waitUntil { ready }
  }

  func testNonAbortedTransactionSetsCommittedToTrueInCallback() {
    let node = randomNode()

    var done = false
    node.child("foo").runTransactionBlock({ currentValue in
      currentValue.value = 42
      return TransactionResult.success(withValue: currentValue)
    }, andCompletionBlock: { _, committed, _ in
      XCTAssertTrue(committed, "Should not have aborted")
      done = true
    })

    waitUntil { done }
  }

  func testAbortedTransactionSetsCommittedToFalseInCallback() {
    let node = randomNode()

    var done = false
    node.child("foo").runTransactionBlock({ _ in
      TransactionResult.abort()
    }, andCompletionBlock: { _, committed, _ in
      XCTAssertFalse(committed, "Should have aborted")
      done = true
    })

    waitUntil { done }
  }

  func testBugTestSetDataReconnectDoTransactionThatAbortsOnceDataArrivesVerifyCorrectEvents() {
    let (reader, writer) = randomNodePair()

    waitForSet(42, at: reader.child("foo"))

    var eventsReceived = 0
    writer.child("foo").observe(.value) { snapshot in
      if eventsReceived == 0 {
        assertEqualValues(snapshot.value, "temp value", "Got initial transaction value")
      } else if eventsReceived == 1 {
        assertEqualValues(snapshot.value, 42, "Got hidden original value")
      } else {
        XCTFail("Too many events")
      }
      eventsReceived += 1
    }

    writer.child("foo").runTransactionBlock({ currentData in
      if currentData.value is NSNull {
        currentData.value = "temp value"
        return TransactionResult.success(withValue: currentData)
      } else {
        return TransactionResult.abort()
      }
    }, andCompletionBlock: { error, committed, _ in
      XCTAssertFalse(committed, "This transaction should never commit")
      XCTAssertNil(error, "This transaction should not have an error")
    })

    waitUntil { eventsReceived == 2 }
  }

  func testUseTransactionToCreateANodeMakeSureExactlyOneEventIsReceived() {
    let node = randomNode()

    var events = 0
    var done = false

    node.child("a").observe(.value) { _ in
      events += 1
      if events > 1 {
        XCTFail("Too many events")
      }
    }

    node.child("a").runTransactionBlock({ currentData in
      currentData.value = 42
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { _, _, _ in
      done = true
    })

    waitUntil { done && events == 1 }
  }

  func testUseTransactionToUpdateTwoExistingChildNodesMakeSureEventsAreOnlyRaisedForChangedNode() {
    let (ref1, ref2) = randomNodePair()
    let node1 = ref1.child("foo")
    let node2 = ref2.child("foo")

    // The writes from one client reach the server in order, so the second one's acknowledgement
    // means both are there.
    node1.child("a").setValue(42)
    waitForSet(42, at: node1.child("b"))

    let eventTester = EventTester(self)
    eventTester.addExpectedEvents([
      (node2.child("a"), .value, nil),
      (node2.child("b"), .value, nil),
    ])
    eventTester.wait()

    eventTester.addExpectedEvents([(node2.child("b"), .value, nil)])

    var ready = false
    node2.runTransactionBlock({ currentData in
      currentData.value = ["a": 42, "b": 87]
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { _, _, _ in
      ready = true
    })

    waitUntil { ready }

    eventTester.wait()
  }

  func testTransactionOnlyCalledOnceWhenInitializingAnEmptyNode() {
    let node = randomNode()

    var updateCalled = false
    node.runTransactionBlock { currentData in
      XCTAssertTrue(currentData.value is NSNull, "Should be no value here to start with")
      if updateCalled {
        XCTFail("Should not be called again")
      }
      updateCalled = true
      currentData.value = ["a": 5, "b": 6]
      return TransactionResult.success(withValue: currentData)
    }

    waitUntil { updateCalled }
  }

  func testSecondTransactionGetsRunImmediatelyOnPreviousOutputAndOnlyRunsOnce() {
    let (ref1, ref2) = randomNodePair()

    var firstRun = false
    var firstDone = false
    var secondRun = false
    var secondDone = false

    ref1.runTransactionBlock({ currentData in
      XCTAssertFalse(firstRun, "Should not be run twice")
      firstRun = true
      currentData.value = 42
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { _, committed, _ in
      XCTAssertTrue(committed, "Should not fail")
      firstDone = true
    })

    waitUntil { firstRun }

    ref1.runTransactionBlock({ currentData in
      XCTAssertFalse(secondRun, "Should only run once")
      secondRun = true
      assertEqualValues(currentData.value, 42, "Should see result of last transaction")
      currentData.value = 84
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { _, committed, _ in
      XCTAssertTrue(committed, "Should not fail")
      secondDone = true
    })

    waitUntil { secondRun }

    assertEqualValues(snapshot(of: ref1)?.value, 84, "Should get updated value")

    waitUntil { firstDone && secondDone }

    assertEqualValues(snapshot(of: ref2)?.value, 84, "Should get updated value")
  }

  // The js test, "Set() cancels pending transactions and re-runs affected transactions.", does not
  // cleanly port to ios due to everything being asynchronous. Rather than attempt to mitigate the
  // various race conditions inherent in a port, these tests cover the specific behaviors wrapped up
  // in that one test.

  func testSetCancelsPendingTransaction() {
    let node = randomNode()

    var nodeSnap: DataSnapshot?
    var nodeFooSnap: DataSnapshot?

    node.observe(.value) { nodeSnap = $0 }
    node.child("foo").observe(.value) { nodeFooSnap = $0 }

    var firstDone = false
    var secondDone = false
    var firstRun = false

    node.child("foo").runTransactionBlock({ currentData in
      XCTAssertFalse(firstRun, "Should only run once")
      firstRun = true
      currentData.value = 42
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { _, committed, _ in
      XCTAssertTrue(committed, "Should not fail")
      firstDone = true
    })

    waitUntil { nodeFooSnap != nil }

    assertEqualValues(nodeFooSnap?.value, 42, "Got first value")

    node.runTransactionBlock({ currentData in
      currentData.value = ["foo": 84, "bar": 1]
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { _, committed, _ in
      XCTAssertFalse(committed, "This should not ever be committed")
      secondDone = true
    })

    waitUntil { nodeSnap != nil }

    node.child("foo").setValue(0)

    // The Objective-C test ends here. Wait for both transactions to finish, so their completion
    // blocks check their results during this test.
    waitUntil { firstDone && secondDone }
  }

  // testSetRerunsAffectedTransactions is commented out in the Objective-C tests: it's difficult to
  // force a transaction re-run on iOS, since everything is async.

  func testTransactionSetSetWorks() {
    let ref = randomNode()

    var done = false
    ref.runTransactionBlock({ currentData in
      XCTAssertTrue(currentData.value is NSNull, "Initial data should be null")
      currentData.value = "hi!"
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, committed, _ in
      XCTAssertNil(error, "Should not be an error")
      XCTAssertTrue(committed, "Should commit")
      done = true
    })

    ref.setValue("foo")
    ref.setValue("bar")

    waitUntil { done }
  }

  func testPriorityIsNotPreservedWhenSettingData() {
    let ref = randomNode()

    var snap: DataSnapshot?
    ref.observe(.value) { snap = $0 }

    ref.setValue("test", andPriority: 5)

    var ready = false
    ref.runTransactionBlock({ currentData in
      currentData.value = "new value"
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { _, _, _ in
      ready = true
    })

    waitUntil { ready }

    XCTAssertTrue(snap?.priority is NSNull, "Got priority")
    assertEqualValues(snap?.value, "new value", "Get new value")
  }

  // Skipping test with nested transactions. Everything is async on ios, so new transactions just
  // get placed in a queue.

  func testResultSnapshotIsPassedToOnComplete() {
    let (ref1, ref2) = randomNodePair()

    let setHelloIfEmpty: (MutableData) -> TransactionResult = { currentData in
      if currentData.value is NSNull {
        currentData.value = "hello!"
        return TransactionResult.success(withValue: currentData)
      } else {
        return TransactionResult.abort()
      }
    }

    var done = false
    ref1.runTransactionBlock(setHelloIfEmpty) { _, committed, snapshot in
      XCTAssertTrue(committed, "Should commit")
      assertEqualValues(snapshot?.value, "hello!", "Got correct snapshot")
      done = true
    }

    waitUntil { done }

    // Do it again for the aborted case.
    done = false
    ref1.runTransactionBlock(setHelloIfEmpty) { _, committed, snapshot in
      XCTAssertFalse(committed, "Should not commit")
      assertEqualValues(snapshot?.value, "hello!", "Got correct snapshot")
      done = true
    }

    waitUntil { done }

    // Do it again on a fresh connection, for the aborted case.
    done = false
    ref2.runTransactionBlock(setHelloIfEmpty) { _, committed, snapshot in
      XCTAssertFalse(committed, "Should not commit")
      assertEqualValues(snapshot?.value, "hello!", "Got correct snapshot")
      done = true
    }

    waitUntil { done }
  }

  func testTransactionAbortsAfter25Retries() {
    let ref = randomNode()

    startHijackingHash(for: ref)

    var tries = 0
    var done = false
    ref.runTransactionBlock({ currentData in
      XCTAssertLessThan(tries, 25, "Should not be more than 25 tries")
      tries += 1
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, committed, _ in
      XCTAssertNotNil(error, "Should fail, too many retries")
      XCTAssertFalse(committed, "Should not commit")
      done = true
    })

    waitUntil { done }

    DatabaseTestSupport.setHijackHash(false, for: ref)
  }

  func testSetShouldCancelSentTransactionsThatComeBackAsDatastale() {
    let (ref1, ref2) = randomNodePair()

    waitForSet(5, at: ref1)

    var ready = false
    ref2.runTransactionBlock({ currentData in
      XCTAssertTrue(currentData.value is NSNull, "No current value")
      currentData.value = 72
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, committed, _ in
      XCTAssertNotNil(error, "Should abort")
      XCTAssertFalse(committed, "Should not commit")
      ready = true
    })

    ref2.setValue(32)

    waitUntil { ready }
  }

  func testUpdateShouldNotCancelUnrelatedTransactions() {
    let ref = randomNode()

    var fooTransactionDone = false
    var barTransactionDone = false

    waitForSet("oldValue", at: ref.child("foo"))

    startHijackingHash(for: ref)

    // This transaction should get cancelled as we update "foo" later on.
    ref.child("foo").runTransactionBlock({ currentData in
      currentData.value = 72
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, committed, _ in
      XCTAssertNotNil(error, "Should abort")
      XCTAssertFalse(committed, "Should not commit")
      fooTransactionDone = true
    })

    // This transaction should not get cancelled since we don't update "bar".
    ref.child("bar").runTransactionBlock({ currentData in
      currentData.value = 72
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, committed, _ in
      // Note: In rare cases, this might get aborted since failed transactions (forced by
      // setHijackHash) are only retried 25 times. If we hit this limit before we stop hijacking
      // the hash below, this test will flake.
      XCTAssertNil(error, "Should not abort")
      XCTAssertTrue(committed, "Should commit")
      barTransactionDone = true
    })

    let updateData: [AnyHashable: Any] = [
      "foo": "newValue",
      "boo": "newValue",
      "doo/foo": "newValue",
      "loo": ["doo": ["boo": "newValue"]],
    ]

    waitForUpdate(updateData, at: ref)
    XCTAssertTrue(fooTransactionDone, "Should have gotten cancelled before the update")
    XCTAssertFalse(barTransactionDone, "Should run after the update")
    DatabaseTestSupport.setHijackHash(false, for: ref)

    waitUntil { barTransactionDone }
  }

  func testTransactionOnWackyUnicode() {
    let (ref1, ref2) = randomNodePair()

    waitForSet("♜♞♝♛♚♝♞♜", at: ref1)

    var ready = false
    ref2.runTransactionBlock({ currentData in
      if !(currentData.value is NSNull) {
        assertEqualValues(currentData.value, "♜♞♝♛♚♝♞♜", "Got crazy unicode")
      }
      currentData.value = "♖♘♗♕♔♗♘♖"
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, committed, _ in
      XCTAssertNil(error, "Should not abort")
      XCTAssertTrue(committed, "Should commit")
      ready = true
    })

    waitUntil { ready }
  }

  func testImmediatelyAbortedTransactions() {
    let ref = randomNode()

    ref.runTransactionBlock { _ in TransactionResult.abort() }

    var ready = false
    ref.runTransactionBlock({ _ in
      TransactionResult.abort()
    }, andCompletionBlock: { error, committed, _ in
      XCTAssertNil(error, "No error occurred, we just aborted")
      XCTAssertFalse(committed, "Should not commit")
      ready = true
    })

    waitUntil { ready }
  }

  func testAddingToAnArrayWithATransaction() {
    let ref = randomNode()

    waitForSet(["cat", "horse"], at: ref)

    var done = false
    ref.runTransactionBlock({ currentData in
      if let array = currentData.value as? [Any] {
        currentData.value = array + ["dog"]
      } else {
        currentData.value = ["dog"]
      }
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { _, committed, snapshot in
      XCTAssertTrue(committed, "Should commit")
      assertEqualValues(snapshot?.value, ["cat", "horse", "dog"], "Got whole array")
      done = true
    })

    waitUntil { done }
  }

  func testMergedTransactionsHaveCorrectSnapshotInOnComplete() {
    let (node1, node2) = randomNodePair()

    waitForSet(["a": 0], at: node1)

    var transaction1Done = false
    var transaction2Done = false

    node2.runTransactionBlock({ currentData in
      if !(currentData.value is NSNull) {
        assertEqualValues(currentData.value, ["a": 0], "Got initial data")
      }
      currentData.value = ["a": 1]
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { _, committed, snapshot in
      XCTAssertTrue(committed, "Should commit")
      XCTAssertEqual(snapshot?.key, node2.key, "Correct snapshot name")
      // Per new behavior, will include the accepted value of the transaction, if it was
      // successful.
      assertEqualValues(snapshot?.value, ["a": 1], "Got final result")
      transaction1Done = true
    })

    node2.child("a").runTransactionBlock({ currentData in
      if !(currentData.value is NSNull) {
        assertEqualValues(currentData.value, 1, "Got initial data")
      }
      currentData.value = 2
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { _, committed, snapshot in
      XCTAssertTrue(committed, "Should commit")
      XCTAssertEqual(snapshot?.key, "a", "Correct snapshot name")
      assertEqualValues(snapshot?.value, 2, "Got final result")
      transaction2Done = true
    })

    waitUntil { transaction1Done && transaction2Done }
  }

  // Skipping two tests on nested calls. Since iOS uses a work queue, nested calls don't actually
  // happen synchronously, so they aren't problematic.

  func testPendingTransactionsAreCancelledOnDisconnect() {
    let database = makeDatabase()
    let ref = database.reference().childByAutoId()

    waitForSet("initial", at: ref.child("a"))

    var done = false
    ref.child("b").runTransactionBlock({ currentData in
      currentData.value = "new"
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, committed, _ in
      XCTAssertFalse(committed, "Should not commit")
      XCTAssertNotNil(error, "Should be an error")
      done = true
    })

    database.goOffline()

    waitUntil { done }
  }

  func testTransactionWithoutLocalEvents1() {
    let ref = randomNode()
    var values: [Any] = []
    ref.observe(.value) { values.append($0.value as Any) }

    // Get the initial data.
    waitUntil { !values.isEmpty }

    var done = false
    ref.runTransactionBlock({ currentData in
      currentData.value = "hello!"
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, committed, snapshot in
      XCTAssertNil(error, "Should not be an error")
      XCTAssertTrue(committed, "Committed")
      assertEqualValues(snapshot?.value, "hello!", "got correct snapshot")
      done = true
    }, withLocalEvents: false)

    assertEqualValues(values, [NSNull()], "Should not have gotten any values yet")

    waitUntil { done }

    assertEqualValues(values, [NSNull(), "hello!"] as [Any], "Should have the new value now")
  }

  func testTransactionWithoutLocalEvents2() {
    let (ref1, ref2) = randomNodePair()
    let sets = 4

    startHijackingHash(for: ref1)

    var events: [Any] = []
    // Wait for the server to acknowledge the first write, since writes from two clients may reach
    // the server in any order.
    waitForSet(0, at: ref1)
    ref1.observe(.value) { events.append($0.value as Any) }

    waitUntil { !events.isEmpty }

    assertEqualValues(events, [0], "Got initial set")

    var retries = 0
    var done = false
    ref1.runTransactionBlock({ currentData in
      retries += 1
      let eventCount = (currentData.value as? NSNumber)?.intValue ?? 0
      if eventCount == sets - 1 {
        // Transaction blocks run on the SDK's work queue.
        DatabaseTestSupport.setHijackHashOnWorkQueue(false, for: ref1)
      }

      currentData.value = "txn result"
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, committed, snapshot in
      XCTAssertNil(error, "Should not be an error")
      XCTAssertTrue(committed, "Committed")
      assertEqualValues(snapshot?.value, "txn result", "got correct snapshot")
      done = true
    }, withLocalEvents: false)

    // Meanwhile, do sets from the second connection.
    for i in 0 ..< sets {
      waitForSet(i, at: ref2)
    }

    waitUntil { done }

    XCTAssertGreaterThan(retries, 0, "Transaction should have retried")
    assertEqualValues(events.last, "txn result", "Final value matches expected value from txn")
  }

  // Skipping test of calling transaction from value callback. Since all api calls are async on iOS,
  // nested calls are not a problem.

  func testTransactionRevertsDataWhenAddADeeperListen() {
    let (ref1, ref2) = randomNodePair()

    var done = false
    ref1.child("y").setValue("test") { _, _ in
      ref2.runTransactionBlock { currentData in
        if currentData.value is NSNull {
          currentData.childData(byAppendingPath: "x").value = 5
          return TransactionResult.success(withValue: currentData)
        } else {
          return TransactionResult.abort()
        }
      }

      ref2.child("y").observe(.value) { snapshot in
        if isEqualValue(snapshot.value, "test") {
          done = true
        }
      }
    }

    waitUntil { done }
  }

  func testTransactionWithIntegerKeys() {
    let ref = randomNode()
    var done = false
    let toSet = ["1": 1, "5": 5, "10": 10, "20": 20]
    ref.setValue(toSet) { _, ref in
      ref.runTransactionBlock({ currentData in
        currentData.value = 42
        return TransactionResult.success(withValue: currentData)
      }, andCompletionBlock: { error, committed, _ in
        XCTAssertNil(error, "Error should be nil.")
        XCTAssertTrue(committed, "Transaction should have committed.")
        done = true
      })
    }

    waitUntil { done }
  }

  // https://app.asana.com/0/5673976843758/9259161251948
  func testBubbleAppTransactionBug() {
    let ref = randomNode()
    var done = false
    ref.child("a").runTransactionBlock({ currentData in
      currentData.value = 1
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { _, _, _ in })

    ref.child("a").runTransactionBlock({ currentData in
      let value = (currentData.value as? NSNumber)?.intValue ?? 0
      currentData.value = value + 42
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { _, _, _ in })

    ref.child("b").runTransactionBlock({ currentData in
      currentData.value = 7
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { _, _, _ in })

    ref.runTransactionBlock({ currentData in
      let a = (currentData.childData(byAppendingPath: "a").value as? NSNumber)?.intValue ?? 0
      let b = (currentData.childData(byAppendingPath: "b").value as? NSNumber)?.intValue ?? 0
      currentData.value = a + b
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, committed, snapshot in
      XCTAssertNil(error, "Error should be nil.")
      XCTAssertTrue(committed, "Committed should be true.")
      assertEqualValues(snapshot?.value, 50, "Result should be 50.")
      done = true
    })

    waitUntil { done }
  }

  // If we have cached data, transactions shouldn't run on null.
  func testTransactionsAreRunInitiallyOnCurrentlyCachedData() {
    let ref = randomNode()
    let initialData = ["a": "a-val", "b": "b-val"]
    var done = false
    ref.setValue(initialData) { [weak ref] _, _ in
      ref?.observe(.value) { _ in
        ref?.runTransactionBlock { currentData in
          assertEqualValues(currentData.value, initialData, "Should be initial data.")
          done = true
          return TransactionResult.abort()
        }
      }
    }

    waitUntil { done }
  }

  func testMultipleLevels() {
    let ref = randomNode()
    var done = false

    ref.runTransactionBlock { TransactionResult.success(withValue: $0) }
    ref.child("a").runTransactionBlock { TransactionResult.success(withValue: $0) }
    ref.child("b").runTransactionBlock { TransactionResult.success(withValue: $0) }
    ref.runTransactionBlock({ TransactionResult.success(withValue: $0) },
                            andCompletionBlock: { _, _, _ in done = true })

    waitUntil { done }
  }

  func testLocalServerValuesEventuallyButNotImmediatelyMatchServerWithTxns() {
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

    writer.runTransactionBlock({ currentData in
      currentData.value = ServerValue.timestamp()
      currentData.priority = ServerValue.timestamp()
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { _, _, _ in })

    waitForServerTimestampEvents(writeSnaps: { writeSnaps }, readSnaps: { readSnaps })
  }

  func testTransactionWithQueryListen() {
    let ref = randomNode()
    var done = false

    ref.setValue(["a": 1, "b": 2]) { _, ref in
      ref.queryLimited(toFirst: 1).observe(.childAdded, andPreviousSiblingKeyWith: { _, _ in },
                                           withCancel: { _ in })

      ref.child("a").runTransactionBlock({ currentData in
        TransactionResult.success(withValue: currentData)
      }, andCompletionBlock: { error, committed, snapshot in
        XCTAssertNil(error, "This transaction should not have an error")
        XCTAssertTrue(committed, "Should not have aborted")
        assertEqualValues(snapshot?.value, 1, "Transaction value should match initial set")
        done = true
      })
    }

    waitUntil { done }
  }

  func testTransactionDoesNotPickUpCachedDataFromPreviousOnce() {
    let (me, other) = randomNodePair()

    waitForSet("not null", at: me)

    snapshot(of: me)

    waitForSet(NSNull(), at: other)

    var done = false
    me.runTransactionBlock({ currentData in
      if currentData.value is NSNull {
        currentData.value = "it was null!"
      } else {
        currentData.value = "it was not null!"
      }
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, committed, snapshot in
      XCTAssertNil(error, "This transaction should not have an error")
      XCTAssertTrue(committed, "Should not have aborted")
      assertEqualValues(snapshot?.value, "it was null!",
                        "Transaction value should match remote null set")
      done = true
    })

    waitUntil { done }
  }

  func testTransactionDoesNotPickUpCachedDataFromPreviousTransaction() {
    let (me, other) = randomNodePair()
    var done = false

    me.runTransactionBlock({ currentData in
      currentData.value = "not null"
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, committed, _ in
      XCTAssertNil(error, "This transaction should not have an error")
      XCTAssertTrue(committed, "Should not have aborted")
      done = true
    })

    waitUntil { done }

    waitForSet(NSNull(), at: other)

    done = false
    me.runTransactionBlock({ currentData in
      if currentData.value is NSNull {
        currentData.value = "it was null!"
      } else {
        currentData.value = "it was not null!"
      }
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, committed, snapshot in
      XCTAssertNil(error, "This transaction should not have an error")
      XCTAssertTrue(committed, "Should not have aborted")
      assertEqualValues(snapshot?.value, "it was null!",
                        "Transaction value should match remote null set")
      done = true
    })

    waitUntil { done }
  }

  func testTransactionOnQueriedLocationDoesntRunInitiallyOnNull() {
    let ref = randomNode()
    var txnDone = false

    waitForSet(["a": 1, "b": 2], at: ref.childByAutoId())

    ref.queryLimited(toFirst: 1).observe(.childAdded) { snapshot in
      snapshot.ref.runTransactionBlock({ currentData in
        assertEqualValues(currentData.value, ["a": 1, "b": 2])
        currentData.value = NSNull()
        return TransactionResult.success(withValue: currentData)
      }, andCompletionBlock: { error, committed, snapshot in
        XCTAssertNil(error)
        XCTAssertTrue(committed)
        XCTAssertTrue(snapshot?.value is NSNull)
        txnDone = true
      })
    }

    waitUntil { txnDone }
  }

  func testTransactionsRaiseCorrectChildChangedEventsOnQueries() {
    let ref = randomNode()
    var txnDone = false
    var snapshots: [DataSnapshot] = []

    waitForSet(["foo": ["value": 1]], at: ref)

    let query = ref.queryEnding(atValue: Double.leastNormalMagnitude)

    query.observe(.childAdded) { snapshots.append($0) }
    query.observe(.childChanged) { snapshots.append($0) }

    ref.child("foo").runTransactionBlock({ currentData in
      currentData.childData(byAppendingPath: "value").value = 2
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, committed, _ in
      XCTAssertNil(error)
      XCTAssertTrue(committed)
      txnDone = true
    }, withLocalEvents: false)

    waitUntil { txnDone }

    XCTAssertEqual(snapshots.count, 2)
    guard snapshots.count == 2 else {
      return
    }
    let addedSnapshot = snapshots[0]
    XCTAssertEqual(addedSnapshot.key, "foo")
    assertEqualValues(addedSnapshot.value, ["value": 1])

    let changedSnapshot = snapshots[1]
    XCTAssertEqual(changedSnapshot.key, "foo")
    assertEqualValues(changedSnapshot.value, ["value": 2])
  }

  func testTransactionsUseLocalMerges() {
    let ref = randomNode()
    var txnDone = false
    ref.updateChildValues(["foo": "bar"])

    ref.child("foo").runTransactionBlock({ currentData in
      assertEqualValues(currentData.value, "bar", "Transaction value matches local updates")
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, committed, _ in
      XCTAssertNil(error)
      XCTAssertTrue(committed)
      txnDone = true
    })

    waitUntil { txnDone }
  }

  // See https://app.asana.com/0/15566422264127/23303789496881
  func testOutOfOrderRemoveWritesAreHandledCorrectly() {
    let ref = randomNode()
    ref.setValue(["foo": "bar"])
    ref.runTransactionBlock { currentData in
      currentData.value = "transaction-1"
      return TransactionResult.success(withValue: currentData)
    }
    ref.runTransactionBlock { currentData in
      currentData.value = "transaction-2"
      return TransactionResult.success(withValue: currentData)
    }
    // This will trigger an abort of the transaction which should not cause the client to crash.
    let error = waitForUpdate(["qux": "quu"], at: ref)
    XCTAssertNil(error)
  }

  func testUnsentTransactionsAreNotCancelledOnDisconnect() {
    // Hack: To trigger us to disconnect before restoring state, we inject a bad auth token.
    // In real-world usage the much more common case is that we get redirected to a different
    // server, but that's harder to manufacture from a test.
    let database = makeDatabase { DatabaseTestSupport.useOneBadAuthToken(for: $0) }

    // Queue a transaction offline.
    let root = database.reference()
    database.goOffline()
    var done = false
    root.childByAutoId().runTransactionBlock({ currentData in
      currentData.value = 0
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, committed, _ in
      XCTAssertNil(error)
      XCTAssertTrue(committed)
      done = true
    })

    database.goOnline()
    waitUntil { done }

    // Make sure the test did what it intends: the server rejected the bad token.
    XCTAssertTrue(DatabaseTestSupport.badAuthTokenWasRejected(for: database))
  }

  // MARK: - Helpers

  /// Sets whether `ref`'s database sends a wrong hash with transactions, and stops at the end of
  /// the test, since the databases are shared.
  private func startHijackingHash(for ref: DatabaseReference) {
    DatabaseTestSupport.setHijackHash(true, for: ref)
    addTeardownBlock {
      DatabaseTestSupport.setHijackHash(false, for: ref)
    }
  }
}
