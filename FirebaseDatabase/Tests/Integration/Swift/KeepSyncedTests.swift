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

/// Tests of `keepSynced(_:)`. Ported from `FKeepSyncedTest.m`.
final class KeepSyncedTests: DatabaseTestCase {
  /// Makes each value written by the assertions unique.
  private static var counter = 0

  override func setUp() {
    super.setUp()
    // The assertions take every database offline. Bring them back online even if the test fails,
    // since the shared databases are offline too.
    addTeardownBlock {
      DatabaseReference.goOnline()
    }
  }

  private func assertIsKeptSynced(_ query: DatabaseQuery, file: StaticString = #filePath,
                                  line: UInt = #line) {
    let ref = query.ref

    // First set a unique value to the value of child.
    KeepSyncedTests.counter += 1
    let currentValue = KeepSyncedTests.counter
    XCTAssertNil(waitForSet(["child": currentValue], at: ref, file: file, line: line),
                 file: file, line: line)

    // Next go offline. If it's kept synced we should have kept the value; after going offline
    // there's no way to get the value except from the cache.
    DatabaseReference.goOffline()

    var done = false
    query.observeSingleEvent(of: .value) { snapshot in
      // We should receive an event.
      assertEqualValues(snapshot.value, ["child": currentValue], file: file, line: line)
      done = true
    }

    waitUntil(file: file, line: line) { done }
    // All good, go back online.
    DatabaseReference.goOnline()
  }

  private func assertNotKeptSynced(_ query: DatabaseQuery, file: StaticString = #filePath,
                                   line: UInt = #line) {
    let ref = query.ref

    // First set a unique value to the value of child.
    KeepSyncedTests.counter += 1
    let currentValue = KeepSyncedTests.counter
    KeepSyncedTests.counter += 1
    let newValue = KeepSyncedTests.counter
    XCTAssertNil(waitForSet(["child": currentValue], at: ref, file: file, line: line),
                 file: file, line: line)

    // Next go offline. If it's kept synced we should have kept the value; after going offline
    // there's no way to get the value except from the cache.
    DatabaseReference.goOffline()

    var done = false
    query.observeSingleEvent(of: .value) { snapshot in
      // We should receive an event.
      assertEqualValues(snapshot.value, ["child": newValue], file: file, line: line)
      done = true
    }

    // By now, if we had it synced we should have gotten an event with the wrong value. Write a new
    // value so the value event listener will be triggered.
    ref.setValue(["child": newValue])
    waitUntil(file: file, line: line) { done }

    // All good, go back online.
    DatabaseReference.goOnline()
  }

  func testKeepSynced() {
    let ref = randomNode(persistence: false)

    ref.keepSynced(true)
    assertIsKeptSynced(ref)

    ref.keepSynced(false)
    assertNotKeptSynced(ref)
  }

  func testManyKeepSyncedCallsDontAccumulate() {
    let ref = randomNode(persistence: false)

    ref.keepSynced(true)
    ref.keepSynced(true)
    ref.keepSynced(true)
    assertIsKeptSynced(ref)

    // If it were balanced, this would not be enough.
    ref.keepSynced(false)
    ref.keepSynced(false)
    assertNotKeptSynced(ref)

    // If it were balanced, this would not be enough.
    ref.keepSynced(true)
    assertIsKeptSynced(ref)

    // Clean up.
    ref.keepSynced(false)
  }

  func testRemoveAllObserversDoesNotAffectKeepSynced() {
    let ref = randomNode(persistence: false)

    ref.keepSynced(true)
    assertIsKeptSynced(ref)

    ref.removeAllObservers()
    assertIsKeptSynced(ref)

    // Clean up.
    ref.keepSynced(false)
  }

  func testRemoveSingleObserverDoesNotAffectKeepSynced() {
    let ref = randomNode(persistence: false)

    ref.keepSynced(true)
    assertIsKeptSynced(ref)

    var done = false
    let handle = ref.observe(.value) { _ in
      done = true
    }

    waitUntil { done }
    ref.removeObserver(withHandle: handle)

    assertIsKeptSynced(ref)

    // Clean up.
    ref.keepSynced(false)
  }

  func testKeepSyncedFalseDoesNotAffectExistingObserver() {
    let ref = randomNode(persistence: false)

    ref.keepSynced(true)
    assertIsKeptSynced(ref)

    var done = false
    let handle = ref.observe(.value) { snapshot in
      done = isEqualValue(snapshot.value, "done")
    }

    // Clean up.
    ref.keepSynced(false)

    ref.setValue("done")

    waitUntil { done }
    ref.removeObserver(withHandle: handle)
  }

  func testDifferentQueriesAreIndependent() {
    let ref = randomNode(persistence: false)
    let query1 = ref.queryLimited(toFirst: 1)
    let query2 = ref.queryLimited(toFirst: 2)

    query1.keepSynced(true)
    assertIsKeptSynced(query1)
    assertNotKeptSynced(query2)

    query2.keepSynced(true)
    assertIsKeptSynced(query1)
    assertIsKeptSynced(query2)

    query1.keepSynced(false)
    assertIsKeptSynced(query2)
    assertNotKeptSynced(query1)

    query2.keepSynced(false)
    assertNotKeptSynced(query1)
    assertNotKeptSynced(query2)
  }

  func testChildIsKeptSynced() {
    let ref = randomNode(persistence: false)
    let child = ref.child("random-child")

    ref.keepSynced(true)
    assertIsKeptSynced(child)

    // Clean up.
    ref.keepSynced(false)
  }

  func testRootIsKeptSynced() {
    // Use a namespace of its own, so keeping the root synced doesn't download the data of every
    // other test.
    let ref =
      makeDatabase(url: "https://keep-synced-\(UUID().uuidString.lowercased()).firebaseio.com")
        .reference()

    ref.keepSynced(true)
    // Run on a random child to make sure writes from this test don't interfere with any other
    // tests.
    assertIsKeptSynced(ref.childByAutoId())

    // Clean up.
    ref.keepSynced(false)
  }

  // TODO[offline]: Cancel listens for keep synced....
}
