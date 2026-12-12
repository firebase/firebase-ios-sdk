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

/// Tests of the `.info` locations. Ported from `FDotInfo.m`.
final class DotInfoTests: DatabaseTestCase {
  func testCanGetReferenceToInfoNodes() {
    let ref = randomNode()
    assertNoException {
      _ = ref.root.child(".info")
      _ = ref.root.child(".info/foo")
    }
  }

  func testCantWriteToInfo() {
    let ref = randomNode().root.child(".info")
    assertThrowsException("Cannot write to path at /.info") { ref.setValue("hi") }
    assertThrowsException("Cannot write to path at /.info") {
      ref.setValue("hi", andPriority: 5)
    }
    assertThrowsException("Cannot write to path at /.info") { ref.setPriority("hi") }
    assertThrowsException("Cannot write to path at /.info") {
      ref.runTransactionBlock { TransactionResult.success(withValue: $0) }
    }
    assertThrowsException("Cannot write to path at /.info") { ref.removeValue() }
    assertThrowsException("Cannot write to path at /.info") {
      ref.child("test").setValue("hi")
    }
  }

  func testCanWatchInfoConnected() {
    let rootRef = randomNode().root
    var done = false
    rootRef.child(".info/connected").observe(.value) { snapshot in
      if (snapshot.value as? Bool) == true {
        done = true
      }
    }
    waitUntil { done }
  }

  func testInfoConnectedGoesToFalseOnDisconnect() {
    let database = makeDatabase()
    let rootRef = database.reference()
    var everConnected = false
    var connectedHistory: [Bool] = []
    rootRef.child(".info/connected").observe(.value) { snapshot in
      let connected = (snapshot.value as? Bool) ?? false
      if connected {
        everConnected = true
      }
      if everConnected {
        connectedHistory.append(connected)
      }
    }
    waitUntil { everConnected }

    database.goOffline()
    database.goOnline()

    waitUntil("history is \(connectedHistory)") { connectedHistory == [true, false, true] }
  }

  func testInfoServerTimeOffset() {
    let ref = makeDatabase().reference()

    // Make sure childByAutoId works.
    _ = ref.childByAutoId()

    var offsets: [Any] = []
    ref.child(".info/serverTimeOffset").observe(.value) { snapshot in
      offsets.append(snapshot.value as Any)
    }
    waitUntil { offsets.count == 1 }

    XCTAssertTrue(offsets.first is NSNumber, "Offset should be a number, in milliseconds")

    // Make sure childByAutoId still works.
    _ = ref.childByAutoId()
  }

  func testManualConnectionManagement() {
    let ref = makeDatabase().reference()
    let refAlt = makeDatabase().reference()

    // Wait until both databases are connected.
    waitUntilConnected(ref)
    waitUntilConnected(refAlt)

    // Take every database offline. Bring them back online even if the test fails, since the shared
    // databases are offline too.
    DatabaseReference.goOffline()
    addTeardownBlock {
      DatabaseReference.goOnline()
    }

    // Both databases are disconnected.
    for reference in [ref, refAlt] {
      let snapshot = self.snapshot(of: reference.child(".info/connected"))
      XCTAssertEqual(snapshot?.value as? Bool, false, ".info/connected should be false")
    }

    // A new reference to an offline database doesn't reconnect it.
    let refDup = refAlt.database.reference()
    refDup.child(".info/connected").observe(.value) { snapshot in
      if (snapshot.value as? Bool) == true {
        XCTFail(".info/connected should remain false")
      }
    }
    // Wait 1.5 seconds to make sure .info/connected stays false.
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 1.5))
    refDup.child(".info/connected").removeAllObservers()

    DatabaseReference.goOnline()

    // Both databases reconnect.
    waitUntilConnected(ref)
    waitUntilConnected(refAlt)
  }
}
