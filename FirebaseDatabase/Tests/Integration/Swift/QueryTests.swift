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

/// Records the keys of the children added to and removed from a query.
private final class ChildKeyRecorder {
  var added: [String] = []
  var removed: [String] = []

  init(_ query: DatabaseQuery) {
    query.observe(.childAdded) { [weak self] snapshot in
      self?.added.append(snapshot.key)
    }
    query.observe(.childRemoved) { [weak self] snapshot in
      self?.removed.append(snapshot.key)
    }
  }
}

/// Tests of queries: creating them, limits, and start and end bounds. Ported from the first part
/// of `FIRDatabaseQueryTests.m`, up to `testStartAtPriorityAndEndBeforePriorityWorkWithServerData`.
/// `QueryTests2` and `QueryTests3` port the rest.
final class QueryTests: DatabaseTestCase {
  /// Children "a" to "d" with priorities "z" to "w", in export format.
  private static let prioritizedChildren: [String: Any] = [
    "a": [".value": 1, ".priority": "z"],
    "b": [".value": 2, ".priority": "y"],
    "c": [".value": 3, ".priority": "x"],
    "d": [".value": 4, ".priority": "w"],
  ]

  /// Removes the value at `ref` and waits for the server to respond.
  private func waitForRemoval(of ref: DatabaseReference, file: StaticString = #filePath,
                              line: UInt = #line) {
    var done = false
    ref.removeValue { _, _ in done = true }
    waitUntil(file: file, line: line) { done }
  }

  func testCanCreateBasicQueries() {
    // Just make sure none of these throw anything
    let ref = randomNode()

    assertNoException {
      _ = ref.queryLimited(toFirst: 10)
      _ = ref.queryLimited(toLast: 10)

      _ = ref.queryOrderedByKey().queryStarting(atValue: "foo")
      _ = ref.queryOrderedByKey().queryStarting(afterValue: "foo")
      _ = ref.queryOrderedByKey().queryEnding(atValue: "foo")
      _ = ref.queryOrderedByKey().queryEnding(beforeValue: "foo")
      _ = ref.queryOrderedByKey().queryEqual(toValue: "foo")

      _ = ref.queryOrdered(byChild: "index").queryStarting(atValue: true)
      _ = ref.queryOrdered(byChild: "index").queryStarting(atValue: 1)
      _ = ref.queryOrdered(byChild: "index").queryStarting(atValue: "foo")
      _ = ref.queryOrdered(byChild: "index").queryStarting(atValue: nil)
      _ = ref.queryOrdered(byChild: "index").queryStarting(afterValue: true)
      _ = ref.queryOrdered(byChild: "index").queryStarting(afterValue: 1)
      _ = ref.queryOrdered(byChild: "index").queryStarting(afterValue: "foo")
      _ = ref.queryOrdered(byChild: "index").queryStarting(afterValue: nil)
      _ = ref.queryOrdered(byChild: "index").queryEnding(atValue: true)
      _ = ref.queryOrdered(byChild: "index").queryEnding(atValue: 1)
      _ = ref.queryOrdered(byChild: "index").queryEnding(atValue: "foo")
      _ = ref.queryOrdered(byChild: "index").queryEnding(atValue: nil)
      _ = ref.queryOrdered(byChild: "index").queryEnding(beforeValue: true)
      _ = ref.queryOrdered(byChild: "index").queryEnding(beforeValue: 1)
      _ = ref.queryOrdered(byChild: "index").queryEnding(beforeValue: "foo")
      _ = ref.queryOrdered(byChild: "index").queryEnding(beforeValue: nil)
      _ = ref.queryOrdered(byChild: "index").queryEqual(toValue: true)
      _ = ref.queryOrdered(byChild: "index").queryEqual(toValue: 1)
      _ = ref.queryOrdered(byChild: "index").queryEqual(toValue: "foo")
      _ = ref.queryOrdered(byChild: "index").queryEqual(toValue: nil)

      _ = ref.queryOrderedByPriority().queryStarting(atValue: 1)
      _ = ref.queryOrderedByPriority().queryStarting(atValue: "foo")
      _ = ref.queryOrderedByPriority().queryStarting(atValue: nil)
      _ = ref.queryOrderedByPriority().queryStarting(afterValue: 1)
      _ = ref.queryOrderedByPriority().queryStarting(afterValue: "foo")
      _ = ref.queryOrderedByPriority().queryStarting(afterValue: nil)
      _ = ref.queryOrderedByPriority().queryEnding(atValue: 1)
      _ = ref.queryOrderedByPriority().queryEnding(atValue: "foo")
      _ = ref.queryOrderedByPriority().queryEnding(atValue: nil)
      _ = ref.queryOrderedByPriority().queryEnding(beforeValue: 1)
      _ = ref.queryOrderedByPriority().queryEnding(beforeValue: "foo")
      _ = ref.queryOrderedByPriority().queryEnding(beforeValue: nil)
      _ = ref.queryOrderedByPriority().queryEqual(toValue: 1)
      _ = ref.queryOrderedByPriority().queryEqual(toValue: "foo")
      _ = ref.queryOrderedByPriority().queryEqual(toValue: nil)
    }
  }

  func testInvalidQueryParams() {
    let ref = randomNode()

    assertThrowsException { _ = ref.queryLimited(toFirst: 100).queryLimited(toFirst: 100) }
    assertThrowsException { _ = ref.queryLimited(toFirst: 100).queryLimited(toLast: 100) }
    assertThrowsException { _ = ref.queryLimited(toLast: 100).queryLimited(toFirst: 100) }
    assertThrowsException { _ = ref.queryLimited(toLast: 100).queryLimited(toLast: 100) }
    assertThrowsException { _ = ref.queryOrderedByPriority().queryOrderedByPriority() }
    assertThrowsException { _ = ref.queryOrderedByPriority().queryOrderedByKey() }
    assertThrowsException { _ = ref.queryOrderedByPriority().queryOrdered(byChild: "foo") }
    assertThrowsException { _ = ref.queryOrderedByPriority().queryOrderedByValue() }
    assertThrowsException { _ = ref.queryOrderedByKey().queryOrderedByPriority() }
    assertThrowsException { _ = ref.queryOrderedByKey().queryOrderedByKey() }
    assertThrowsException { _ = ref.queryOrderedByKey().queryOrdered(byChild: "foo") }
    assertThrowsException { _ = ref.queryOrderedByKey().queryOrderedByValue() }
    assertThrowsException { _ = ref.queryOrdered(byChild: "foo").queryOrderedByPriority() }
    assertThrowsException { _ = ref.queryOrdered(byChild: "foo").queryOrderedByKey() }
    assertThrowsException { _ = ref.queryOrdered(byChild: "foo").queryOrdered(byChild: "foo") }
    assertThrowsException { _ = ref.queryOrdered(byChild: "foo").queryOrderedByValue() }
    assertThrowsException { _ = ref.queryOrderedByValue().queryOrderedByPriority() }
    assertThrowsException { _ = ref.queryOrderedByValue().queryOrderedByKey() }
    assertThrowsException { _ = ref.queryOrderedByValue().queryOrdered(byChild: "foo") }
    assertThrowsException { _ = ref.queryOrderedByValue().queryOrderedByValue() }
    assertThrowsException { _ = ref.queryStarting(atValue: "foo").queryStarting(atValue: "foo") }
    assertThrowsException {
      _ = ref.queryStarting(atValue: "foo").queryStarting(afterValue: "foo")
    }
    assertThrowsException { _ = ref.queryStarting(atValue: "foo").queryEqual(toValue: "foo") }
    assertThrowsException {
      _ = ref.queryStarting(afterValue: "foo").queryStarting(atValue: "foo")
    }
    assertThrowsException { _ = ref.queryStarting(afterValue: "foo").queryEqual(toValue: "foo") }
    assertThrowsException { _ = ref.queryEnding(atValue: "foo").queryEnding(atValue: "foo") }
    assertThrowsException { _ = ref.queryEnding(atValue: "foo").queryEnding(beforeValue: "foo") }
    assertThrowsException { _ = ref.queryEnding(atValue: "foo").queryEqual(toValue: "foo") }
    assertThrowsException { _ = ref.queryEnding(beforeValue: "foo").queryEnding(atValue: "foo") }
    assertThrowsException { _ = ref.queryEnding(beforeValue: "foo").queryEqual(toValue: "foo") }
    assertThrowsException { _ = ref.queryEqual(toValue: "foo").queryStarting(atValue: "foo") }
    assertThrowsException { _ = ref.queryEqual(toValue: "foo").queryStarting(afterValue: "foo") }
    assertThrowsException { _ = ref.queryEqual(toValue: "foo").queryEnding(atValue: "foo") }
    assertThrowsException { _ = ref.queryEqual(toValue: "foo").queryEnding(beforeValue: "foo") }
    assertThrowsException { _ = ref.queryEqual(toValue: "foo").queryEqual(toValue: "foo") }
    assertThrowsException {
      _ = ref.queryOrderedByKey().queryStarting(atValue: "foo", childKey: "foo")
    }
    assertThrowsException {
      _ = ref.queryOrderedByKey().queryStarting(afterValue: "foo", childKey: "foo")
    }
    assertThrowsException {
      _ = ref.queryOrderedByKey().queryEnding(atValue: "foo", childKey: "foo")
    }
    assertThrowsException {
      _ = ref.queryOrderedByKey().queryEnding(beforeValue: "foo", childKey: "foo")
    }
    assertThrowsException {
      _ = ref.queryOrderedByKey().queryEqual(toValue: "foo", childKey: "foo")
    }
    assertThrowsException {
      _ = ref.queryOrderedByKey().queryStarting(atValue: 1, childKey: "foo")
    }
    assertThrowsException {
      _ = ref.queryOrderedByKey().queryStarting(afterValue: 1, childKey: "foo")
    }
    assertThrowsException { _ = ref.queryOrderedByKey().queryStarting(atValue: true) }
    assertThrowsException { _ = ref.queryOrderedByKey().queryStarting(afterValue: true) }
    assertThrowsException { _ = ref.queryOrderedByKey().queryEnding(atValue: 1) }
    assertThrowsException { _ = ref.queryOrderedByKey().queryEnding(atValue: true) }
    assertThrowsException { _ = ref.queryOrderedByKey().queryEnding(beforeValue: 1) }
    assertThrowsException { _ = ref.queryOrderedByKey().queryEnding(beforeValue: true) }
    assertThrowsException { _ = ref.queryOrderedByKey().queryStarting(atValue: nil) }
    assertThrowsException { _ = ref.queryOrderedByKey().queryStarting(afterValue: nil) }
    assertThrowsException { _ = ref.queryOrderedByKey().queryEnding(atValue: nil) }
    assertThrowsException { _ = ref.queryOrderedByKey().queryEnding(beforeValue: nil) }
    assertThrowsException { _ = ref.queryOrderedByKey().queryEqual(toValue: nil) }
    assertThrowsException {
      _ = ref.queryStarting(atValue: "foo", childKey: "foo").queryOrderedByKey()
    }
    assertThrowsException {
      _ = ref.queryStarting(afterValue: "foo", childKey: "foo").queryOrderedByKey()
    }
    assertThrowsException {
      _ = ref.queryEnding(atValue: "foo", childKey: "foo").queryOrderedByKey()
    }
    assertThrowsException {
      _ = ref.queryEnding(beforeValue: "foo", childKey: "foo").queryOrderedByKey()
    }
    assertThrowsException {
      _ = ref.queryEqual(toValue: "foo", childKey: "foo").queryOrderedByKey()
    }
    assertThrowsException { _ = ref.queryStarting(atValue: 1).queryOrderedByKey() }
    assertThrowsException { _ = ref.queryStarting(afterValue: 1).queryOrderedByKey() }
    assertThrowsException { _ = ref.queryStarting(atValue: true).queryOrderedByKey() }
    assertThrowsException { _ = ref.queryStarting(afterValue: true).queryOrderedByKey() }
    assertThrowsException { _ = ref.queryEnding(atValue: 1).queryOrderedByKey() }
    assertThrowsException { _ = ref.queryEnding(beforeValue: 1).queryOrderedByKey() }
    assertThrowsException { _ = ref.queryEnding(beforeValue: true).queryOrderedByKey() }
    assertThrowsException { _ = ref.queryStarting(atValue: [Any]()) }
    assertThrowsException { _ = ref.queryStarting(atValue: [String: Any]()) }
    assertThrowsException { _ = ref.queryStarting(afterValue: [Any]()) }
    assertThrowsException { _ = ref.queryStarting(afterValue: [String: Any]()) }
    assertThrowsException { _ = ref.queryEnding(atValue: [Any]()) }
    assertThrowsException { _ = ref.queryEnding(atValue: [String: Any]()) }
    assertThrowsException { _ = ref.queryEnding(beforeValue: [Any]()) }
    assertThrowsException { _ = ref.queryEnding(beforeValue: [String: Any]()) }
    assertThrowsException { _ = ref.queryEqual(toValue: [Any]()) }
    assertThrowsException { _ = ref.queryEqual(toValue: [String: Any]()) }

    assertThrowsException("Cannot call orderBy multiple times") {
      _ = ref.queryOrderedByKey().queryOrderedByPriority()
    }
    assertThrowsException("Cannot call orderBy multiple times") {
      _ = ref.queryOrdered(byChild: "foo").queryOrderedByPriority()
    }
    assertThrowsException("Cannot call orderBy multiple times") {
      _ = ref.queryOrderedByKey().queryOrderedByKey()
    }
    assertThrowsException("Cannot call orderBy multiple times") {
      _ = ref.queryOrdered(byChild: "foo").queryOrderedByKey()
    }
    assertThrowsException("Cannot call orderBy multiple times") {
      _ = ref.queryOrderedByKey().queryOrdered(byChild: "foo")
    }
    assertThrowsException("Cannot call orderBy multiple times") {
      _ = ref.queryOrdered(byChild: "foo").queryOrdered(byChild: "foo")
    }

    assertThrowsException("Cannot specify starting child name when ordering by key.") {
      _ = ref.queryOrderedByKey().queryStarting(atValue: "a", childKey: "b")
    }
    assertThrowsException("Cannot specify starting child name when ordering by key.") {
      _ = ref.queryOrderedByKey().queryStarting(afterValue: "a", childKey: "b")
    }
    assertThrowsException("Cannot specify ending child name when ordering by key.") {
      _ = ref.queryOrderedByKey().queryEnding(atValue: "a", childKey: "b")
    }
    assertThrowsException("Cannot specify ending child name when ordering by key.") {
      _ = ref.queryOrderedByKey().queryEnding(beforeValue: "a", childKey: "b")
    }
    assertThrowsException("Cannot specify equalTo child name when ordering by key.") {
      _ = ref.queryOrderedByKey().queryEqual(toValue: "a", childKey: "b")
    }

    assertThrowsException("Can't pass booleans as start/end when using priority index.") {
      _ = ref.queryOrderedByPriority().queryStarting(atValue: true)
    }
    assertThrowsException("Can't pass booleans as start/end when using priority index.") {
      _ = ref.queryOrderedByPriority().queryStarting(afterValue: true)
    }
    assertThrowsException("Can't pass booleans as start/end when using priority index.") {
      _ = ref.queryOrderedByPriority().queryEnding(atValue: false)
    }
    assertThrowsException("Can't pass booleans as start/end when using priority index.") {
      _ = ref.queryOrderedByPriority().queryEnding(beforeValue: false)
    }
    assertThrowsException("Can't pass booleans as start/end when using priority index.") {
      _ = ref.queryOrderedByPriority().queryEqual(toValue: true)
    }
  }

  func testLimitRanges() {
    let ref = randomNode()
    assertThrowsException("Can't pass zero as limit") { _ = ref.queryLimited(toLast: 0) }
    assertThrowsException("Can't pass zero as limit") { _ = ref.queryLimited(toFirst: 0) }
    assertThrowsException("Can't pass zero as limit") { _ = ref.queryLimited(toLast: 0) }
    let maxAllowedValue = UInt(Int32.max)
    assertNoException {
      _ = ref.queryLimited(toFirst: maxAllowedValue)
      _ = ref.queryLimited(toLast: maxAllowedValue)
    }
    assertThrowsException("Can't pass limits that don't fit into 32 bit signed integer range") {
      _ = ref.queryLimited(toFirst: maxAllowedValue + 1)
    }
    assertThrowsException("Can't pass limits that don't fit into 32 bit signed integer range") {
      _ = ref.queryLimited(toLast: maxAllowedValue + 1)
    }
  }

  func testInvalidKeys() {
    let ref = randomNode()
    let badKeys = [
      ".test",
      "test.",
      "fo$o",
      "[what",
      "ever]",
      "ha#sh",
      "/thing",
      "th/ing",
      "thing/",
    ]

    for badKey in badKeys {
      assertThrowsException("Setting bad key \(badKey)") {
        _ = ref.queryOrderedByPriority().queryStarting(atValue: nil, childKey: badKey)
      }
      assertThrowsException("Setting bad key \(badKey)") {
        _ = ref.queryOrderedByPriority().queryStarting(afterValue: nil, childKey: badKey)
      }
      assertThrowsException("Setting bad key \(badKey)") {
        _ = ref.queryOrderedByPriority().queryEnding(atValue: nil, childKey: badKey)
      }
      assertThrowsException("Setting bad key \(badKey)") {
        _ = ref.queryOrderedByPriority().queryEnding(beforeValue: nil, childKey: badKey)
      }
    }
  }

  func testOffCanBeCalledOnDefault() {
    let ref = randomNode()

    var called = false
    let query = ref.queryLimited(toLast: 5)
    query.observe(.value) { _ in
      if called {
        XCTFail("Should not be called twice")
      } else {
        called = true
      }
    }

    ref.setValue(["a": 5, "b": 6])

    waitUntil { called }

    called = false

    ref.removeAllObservers()

    waitForSet(["a": 6, "b": 7], at: ref)

    XCTAssertFalse(called, "Should not have been called again")
  }

  func testOffCanBeCalledOnHandle() {
    let ref = randomNode()

    var called = false
    let query = ref.queryLimited(toLast: 5)
    let handle = query.observe(.value) { _ in
      if called {
        XCTFail("Should not be called twice")
      } else {
        called = true
      }
    }

    ref.setValue(["a": 5, "b": 6])

    waitUntil { called }

    called = false

    ref.removeObserver(withHandle: handle)

    waitForSet(["a": 6, "b": 7], at: ref)

    XCTAssertFalse(called, "Should not have been called again")
  }

  func testOffCanBeCalledOnSpecificQuery() {
    let ref = randomNode()

    var called = false
    let query = ref.queryLimited(toLast: 5)
    let handle = query.observe(.value) { _ in
      if called {
        XCTFail("Should not be called twice")
      } else {
        called = true
      }
    }

    ref.setValue(["a": 5, "b": 6])

    waitUntil { called }

    called = false

    query.removeObserver(withHandle: handle)

    waitForSet(["a": 6, "b": 7], at: ref)

    XCTAssertFalse(called, "Should not have been called again")
  }

  func testOffCanBeCalledOnMultipleQueries() {
    let query = randomNode().queryLimited(toFirst: 10)
    let handle1 = query.observe(.value) { _ in }
    let handle2 = query.observe(.value) { _ in }
    assertNoException {
      query.removeObserver(withHandle: handle1)
      query.removeObserver(withHandle: handle2)
    }
  }

  func testOffCanBeCalledWithoutHandle() {
    let ref = randomNode()

    var called1 = false
    var called2 = false
    let query = ref.queryLimited(toLast: 5)
    ref.observe(.value) { _ in
      called1 = true
    }
    query.observe(.value) { _ in
      called2 = true
    }

    ref.setValue(["a": 5, "b": 6])

    waitUntil { called1 && called2 }

    called1 = false
    called2 = false

    ref.removeAllObservers()

    waitForSet(["a": 6, "b": 7], at: ref)

    XCTAssertFalse(called1 || called2, "Should not have called either callback")
  }

  func testEnsureOnly5ItemsAreKept() {
    var snap: DataSnapshot?
    let ref = randomNode()

    let query = ref.queryLimited(toLast: 5)
    var count = 0
    query.observe(.value) { snapshot in
      snap = snapshot
      count += 1
    }

    ref.setValue(nil)
    for i in 0 ..< 10 {
      ref.childByAutoId().setValue(i)
    }

    // The initial set triggers the callback, so we need to wait for 11 events
    waitUntil("received \(count) events") { count == 11 }

    count = 5
    for case let child as DataSnapshot in snap?.children.allObjects ?? [] {
      XCTAssertEqual(child.value as? Int, count, "Expect children in order")
      count += 1
    }

    XCTAssertEqual(count, 10, "Expected 5 children")
  }

  func testOnlyLast5SentFromServer() {
    let ref = randomNode()
    var count = 0

    ref.setValue(nil)

    for i in 0 ..< 10 {
      ref.childByAutoId().setValue(i) { _, _ in
        count += 1
      }
    }

    waitUntil { count == 10 }

    let query = ref.queryLimited(toLast: 5)
    count = 5
    query.observe(.value) { snapshot in
      for case let child as DataSnapshot in snapshot.children.allObjects {
        XCTAssertEqual(child.value as? Int, count, "Expect children to be in order")
        count += 1
      }
    }

    waitUntil { count == 10 }
  }

  func testVariousLimits() {
    let ref = randomNode()
    let expectations = QueryExpectations()

    expectations.add(ref.queryLimited(toLast: 1), expecting: ["c": 3])
    expectations.add(ref.queryOrderedByPriority().queryEnding(atValue: nil).queryLimited(toLast: 1),
                     expecting: ["c": 3])
    expectations.add(ref.queryOrderedByPriority().queryEnding(atValue: nil).queryLimited(toLast: 2),
                     expecting: ["b": 2, "c": 3])
    expectations.add(ref.queryOrderedByPriority().queryEnding(atValue: nil).queryLimited(toLast: 3),
                     expecting: ["a": 1, "b": 2, "c": 3])
    expectations.add(ref.queryOrderedByPriority().queryEnding(atValue: nil).queryLimited(toLast: 4),
                     expecting: ["a": 1, "b": 2, "c": 3])

    waitForSet(["a": 1, "b": 2, "c": 3], at: ref)

    expectations.validate()
  }

  func testVariousLimitsWithEndBefore() {
    let ref = randomNode()
    let expectations = QueryExpectations()
    let byPriority = ref.queryOrderedByPriority()

    expectations.add(byPriority.queryEnding(beforeValue: nil).queryLimited(toLast: 1),
                     expecting: [:])
    expectations.add(
      byPriority.queryEnding(beforeValue: nil, childKey: "d").queryLimited(toLast: 2),
      expecting: ["b": 2, "c": 3]
    )
    expectations.add(
      byPriority.queryEnding(beforeValue: nil, childKey: "c").queryLimited(toLast: 2),
      expecting: ["a": 1, "b": 2]
    )
    expectations.add(
      byPriority.queryEnding(beforeValue: nil, childKey: "b").queryLimited(toLast: 2),
      expecting: ["a": 1]
    )
    expectations.add(
      byPriority.queryEnding(beforeValue: nil, childKey: "a").queryLimited(toLast: 1),
      expecting: [:]
    )

    waitForSet(["a": 1, "b": 2, "c": 3, "d": 4], at: ref)

    expectations.validate()
  }

  func testSetLimitsWithStartAt() {
    let ref = randomNode()
    let expectations = QueryExpectations()
    let byPriority = ref.queryOrderedByPriority()

    expectations.add(byPriority.queryStarting(atValue: nil).queryLimited(toFirst: 1),
                     expecting: ["a": 1])
    expectations.add(byPriority.queryStarting(atValue: nil, childKey: "c").queryLimited(toFirst: 1),
                     expecting: ["c": 3])
    expectations.add(byPriority.queryStarting(atValue: nil, childKey: "b").queryLimited(toFirst: 1),
                     expecting: ["b": 2])
    expectations.add(byPriority.queryStarting(atValue: nil, childKey: "b").queryLimited(toFirst: 2),
                     expecting: ["b": 2, "c": 3])
    expectations.add(byPriority.queryStarting(atValue: nil, childKey: "b").queryLimited(toFirst: 3),
                     expecting: ["b": 2, "c": 3])

    waitForSet(["a": 1, "b": 2, "c": 3], at: ref)

    expectations.validate()
  }

  func testSetLimitsWithStartAfter() {
    let ref = randomNode()
    let expectations = QueryExpectations()
    let byPriority = ref.queryOrderedByPriority()

    expectations.add(byPriority.queryStarting(afterValue: nil).queryLimited(toFirst: 1),
                     expecting: [:])
    expectations.add(byPriority.queryStarting(afterValue: nil, childKey: "c")
      .queryLimited(toFirst: 1), expecting: ["d": 4])
    expectations.add(byPriority.queryStarting(afterValue: nil, childKey: "b")
      .queryLimited(toFirst: 1), expecting: ["c": 3])
    expectations.add(byPriority.queryStarting(afterValue: nil, childKey: "b")
      .queryLimited(toFirst: 2), expecting: ["c": 3, "d": 4])
    expectations.add(byPriority.queryStarting(afterValue: nil, childKey: "b")
      .queryLimited(toFirst: 3), expecting: ["c": 3, "d": 4])

    waitForSet(["a": 1, "b": 2, "c": 3, "d": 4], at: ref)

    expectations.validate()
  }

  func testLimitsAndStartAtWithServerData() {
    let ref = randomNode()

    waitForSet(["a": 1, "b": 2, "c": 3], at: ref)

    let expectations = QueryExpectations()

    expectations.add(ref.queryOrderedByPriority().queryStarting(atValue: nil)
      .queryLimited(toFirst: 1), expecting: ["a": 1])

    waitUntil { expectations.isReady }
    expectations.validate()
    ref.removeAllObservers()
  }

  func testLimitsAndStartAfterWithServerData() {
    let ref = randomNode()

    waitForSet(["a": 1, "b": 2, "c": 3, "d": 4], at: ref)

    let expectations = QueryExpectations()
    let byPriority = ref.queryOrderedByPriority()

    expectations.add(byPriority.queryStarting(afterValue: nil).queryLimited(toFirst: 1),
                     expecting: [:])

    expectations.add(byPriority.queryStarting(afterValue: nil, childKey: "c")
      .queryLimited(toFirst: 1), expecting: ["d": 4])
    expectations.add(byPriority.queryStarting(afterValue: nil, childKey: "b")
      .queryLimited(toFirst: 1), expecting: ["c": 3])
    expectations.add(byPriority.queryStarting(afterValue: nil, childKey: "b")
      .queryLimited(toFirst: 2), expecting: ["c": 3, "d": 4])
    expectations.add(byPriority.queryStarting(afterValue: nil, childKey: "b")
      .queryLimited(toFirst: 3), expecting: ["c": 3, "d": 4])

    waitUntil { expectations.isReady }
    expectations.validate()
    ref.removeAllObservers()
  }

  func testChildEventsAreFiredWhenLimitIsHit() {
    let ref = randomNode()

    let events = ChildKeyRecorder(ref.queryLimited(toLast: 2))

    waitForSet(["a": 1, "b": 2, "c": 3], at: ref)

    XCTAssertEqual(events.removed, [], "Nothing should be removed from our window")
    XCTAssertEqual(events.added, ["b", "c"], "Should have two items")

    events.added.removeAll()
    waitForSet(4, at: ref.child("d"))

    XCTAssertEqual(events.removed, ["b"], "Expected to remove b")
    XCTAssertEqual(events.added, ["d"], "Expected to add d")
    ref.removeAllObservers()
  }

  func testChildEventsAreFiredWhenLimitIsHitWithServerData() {
    let ref = randomNode()

    waitForSet(["a": 1, "b": 2, "c": 3], at: ref)

    let events = ChildKeyRecorder(ref.queryLimited(toLast: 2))

    waitUntil { events.added.count == 2 }

    XCTAssertEqual(events.removed, [], "Nothing should be removed from our window")
    XCTAssertEqual(events.added, ["b", "c"], "Should have two items")

    events.added.removeAll()
    waitForSet(4, at: ref.child("d"))

    XCTAssertEqual(events.removed, ["b"], "Expected to remove b")
    XCTAssertEqual(events.added, ["d"], "Expected to add d")
    ref.removeAllObservers()
  }

  func testChildEventsAreFiredWhenLimitIsHitWithStart() {
    let ref = randomNode()

    let query = ref.queryOrderedByPriority().queryStarting(atValue: nil, childKey: "a")
      .queryLimited(toFirst: 2)
    let events = ChildKeyRecorder(query)

    waitForSet(["a": 1, "b": 2, "c": 3], at: ref)

    XCTAssertEqual(events.removed, [], "Nothing should be removed from our window")
    XCTAssertEqual(events.added, ["a", "b"], "Should have two items")

    events.added.removeAll()
    waitForSet(4, at: ref.child("aa"))

    XCTAssertEqual(events.removed, ["b"], "Expected to remove b")
    XCTAssertEqual(events.added, ["aa"], "Expected to add aa")
    ref.removeAllObservers()
  }

  func testChildEventsAreFiredWhenLimitIsHitWithStartAfter() {
    let ref = randomNode()

    let query = ref.queryOrderedByPriority().queryStarting(afterValue: nil, childKey: "a")
      .queryLimited(toFirst: 2)
    let events = ChildKeyRecorder(query)

    waitForSet(["a": 1, "b": 2, "c": 3], at: ref)

    XCTAssertEqual(events.removed, [], "Nothing should be removed from our window")
    XCTAssertEqual(events.added, ["b", "c"], "Should have two items")

    events.added.removeAll()
    waitForSet(4, at: ref.child("aa"))

    XCTAssertEqual(events.removed, ["c"], "Expected to remove c")
    XCTAssertEqual(events.added, ["aa"], "Expected to add aa")
    ref.removeAllObservers()
  }

  func testChildEventsAreFiredWhenLimitIsHitWithStartAndServerData() {
    let ref = randomNode()

    waitForSet(["a": 1, "b": 2, "c": 3], at: ref)

    let query = ref.queryOrderedByPriority().queryStarting(atValue: nil, childKey: "a")
      .queryLimited(toFirst: 2)
    let events = ChildKeyRecorder(query)

    waitUntil { events.added.count == 2 }

    XCTAssertEqual(events.removed, [], "Nothing should be removed from our window")
    XCTAssertEqual(events.added, ["a", "b"], "Should have two items")

    events.added.removeAll()
    waitForSet(4, at: ref.child("aa"))

    XCTAssertEqual(events.removed, ["b"], "Expected to remove b")
    XCTAssertEqual(events.added, ["aa"], "Expected to add aa")
    ref.removeAllObservers()
  }

  func testChildEventsAreFiredWhenLimitIsHitWithStartAfterAndServerData() {
    let ref = randomNode()

    waitForSet(["a": 1, "b": 2, "c": 3], at: ref)

    let query = ref.queryOrderedByPriority().queryStarting(afterValue: nil, childKey: "a")
      .queryLimited(toFirst: 2)
    let events = ChildKeyRecorder(query)

    waitUntil { events.added.count == 2 }

    XCTAssertEqual(events.removed, [], "Nothing should be removed from our window")
    XCTAssertEqual(events.added, ["b", "c"], "Should have two items")

    events.added.removeAll()
    waitForSet(4, at: ref.child("aa"))

    XCTAssertEqual(events.removed, ["c"], "Expected to remove c")
    XCTAssertEqual(events.added, ["aa"], "Expected to add aa")
    ref.removeAllObservers()
  }

  func testStartAndLimitWithIncompleteWindow() {
    let ref = randomNode()

    let query = ref.queryOrderedByPriority().queryStarting(atValue: nil, childKey: "a")
      .queryLimited(toFirst: 2)
    let events = ChildKeyRecorder(query)

    waitForSet(["c": 3], at: ref)
    waitUntil { events.added.count >= 1 }

    XCTAssertEqual(events.removed, [], "Nothing should be removed from our window")
    XCTAssertEqual(events.added, ["c"], "Should have one item")

    events.added.removeAll()
    waitForSet(4, at: ref.child("b"))

    XCTAssertEqual(events.removed, [], "Expected to remove nothing")
    XCTAssertEqual(events.added, ["b"], "Expected to add b")
    ref.removeAllObservers()
  }

  func testStartAfterAndLimitWithIncompleteWindow() {
    let ref = randomNode()

    let query = ref.queryOrderedByPriority().queryStarting(afterValue: nil, childKey: "a")
      .queryLimited(toFirst: 2)
    let events = ChildKeyRecorder(query)

    waitForSet(["c": 3], at: ref)
    waitUntil { events.added.count >= 1 }

    XCTAssertEqual(events.removed, [], "Nothing should be removed from our window")
    XCTAssertEqual(events.added, ["c"], "Should have one item")

    events.added.removeAll()
    waitForSet(4, at: ref.child("a"))

    XCTAssertEqual(events.removed, [], "Expected to remove nothing")
    XCTAssertEqual(events.added, [], "Expected _not_ to add a")
    ref.removeAllObservers()
  }

  func testStartAndLimitWithIncompleteWindowAndServerData() {
    let ref = randomNode()

    waitForSet(["c": 3], at: ref)

    let query = ref.queryOrderedByPriority().queryStarting(atValue: nil, childKey: "a")
      .queryLimited(toFirst: 2)
    let events = ChildKeyRecorder(query)

    waitUntil { events.added.count == 1 }

    XCTAssertEqual(events.removed, [], "Nothing should be removed from our window")
    XCTAssertEqual(events.added, ["c"], "Should have one item")

    events.added.removeAll()
    waitForSet(4, at: ref.child("b"))

    XCTAssertEqual(events.removed, [], "Expected to remove nothing")
    XCTAssertEqual(events.added, ["b"], "Expected to add b")
    ref.removeAllObservers()
  }

  func testStartAfterAndLimitWithIncompleteWindowAndServerData() {
    let ref = randomNode()

    waitForSet(["c": 3], at: ref)

    let query = ref.queryOrderedByPriority().queryStarting(afterValue: nil, childKey: "a")
      .queryLimited(toFirst: 2)
    let events = ChildKeyRecorder(query)

    waitUntil { events.added.count == 1 }

    XCTAssertEqual(events.removed, [], "Nothing should be removed from our window")
    XCTAssertEqual(events.added, ["c"], "Should have one item")

    events.added.removeAll()
    waitForSet(4, at: ref.child("a"))

    XCTAssertEqual(events.removed, [], "Expected to remove nothing")
    XCTAssertEqual(events.added, [], "Expected _not_ to add a")
    ref.removeAllObservers()
  }

  func testChildEventsFiredWhenItemDeleted() {
    let ref = randomNode()

    let events = ChildKeyRecorder(ref.queryLimited(toLast: 2))

    waitForSet(["a": 1, "b": 2, "c": 3], at: ref)
    waitUntil { events.added.count >= 1 }

    XCTAssertEqual(events.removed, [], "Nothing should be removed from our window")
    XCTAssertEqual(events.added, ["b", "c"], "Should have two items")

    events.added.removeAll()
    waitForRemoval(of: ref.child("b"))

    XCTAssertEqual(events.removed, ["b"], "Expected to remove b")
    XCTAssertEqual(events.added, ["a"], "Expected to add a")
    ref.removeAllObservers()
  }

  func testChildEventsAreFiredWhenItemDeletedAtServer() {
    let ref = randomNode(persistence: false)

    waitForSet(["a": 1, "b": 2, "c": 3], at: ref)

    let events = ChildKeyRecorder(ref.queryLimited(toLast: 2))

    waitUntil { events.added.count == 2 }

    XCTAssertEqual(events.removed, [], "Nothing should be removed from our window")
    XCTAssertEqual(events.added, ["b", "c"], "Should have two items")

    events.added.removeAll()
    waitForRemoval(of: ref.child("b"))

    XCTAssertEqual(events.removed, ["b"], "Expected to remove b")
    XCTAssertEqual(events.added, ["a"], "Expected to add a")
    ref.removeAllObservers()
  }

  func testRemoveFiredWhenItemDeleted() {
    let ref = randomNode()

    let events = ChildKeyRecorder(ref.queryLimited(toLast: 2))

    waitForSet(["b": 2, "c": 3], at: ref)
    waitUntil { events.added.count >= 1 }

    XCTAssertEqual(events.removed, [], "Nothing should be removed from our window")
    XCTAssertEqual(events.added, ["b", "c"], "Should have two items")

    events.added.removeAll()
    waitForRemoval(of: ref.child("b"))

    XCTAssertEqual(events.removed, ["b"], "Expected to remove b")
    XCTAssertEqual(events.added, [], "Expected to add nothing")
    ref.removeAllObservers()
  }

  func testRemoveFiredWhenItemDeletedAtServer() {
    let ref = randomNode()

    waitForSet(["b": 2, "c": 3], at: ref)

    let events = ChildKeyRecorder(ref.queryLimited(toLast: 2))

    waitUntil { events.added.count == 2 }

    XCTAssertEqual(events.removed, [], "Nothing should be removed from our window")
    XCTAssertEqual(events.added, ["b", "c"], "Should have two items")

    events.added.removeAll()
    waitForRemoval(of: ref.child("b"))

    XCTAssertEqual(events.removed, ["b"], "Expected to remove b")
    XCTAssertEqual(events.added, [], "Expected to add nothing")
    ref.removeAllObservers()
  }

  func testStartAtPriorityAndEndAtPriorityWork() {
    let ref = randomNode()
    let expectations = QueryExpectations()
    let byPriority = ref.queryOrderedByPriority()

    expectations.add(byPriority.queryStarting(atValue: "w").queryEnding(atValue: "y"),
                     expecting: ["b": 2, "c": 3, "d": 4])
    expectations.add(byPriority.queryStarting(atValue: "w").queryEnding(atValue: "w"),
                     expecting: ["d": 4])

    var nullSnap: Any? = "dummy"
    byPriority.queryStarting(atValue: "a").queryEnding(atValue: "c").observe(.value) { snapshot in
      nullSnap = snapshot.value
    }

    ref.setValue(QueryTests.prioritizedChildren)

    waitUntil { expectations.isReady && nullSnap is NSNull }

    expectations.validate()
  }

  func testStartAfterWithOrderByKey() {
    let ref = randomNode()
    let childOne = ref.childByAutoId()
    let childTwo = ref.childByAutoId()

    waitForSet(1, at: childOne)
    waitForSet(2, at: childTwo)

    var done = false

    ref.queryOrderedByKey().queryStarting(afterValue: childOne.key).getData { _, snapshot in
      let data = snapshot?.value as? [String: Any]
      XCTAssertNotNil(data)
      XCTAssertEqual(data.map { Array($0.keys) }, [childTwo.key!])
      XCTAssertEqual(data.map { $0.values.compactMap { $0 as? Int } }, [2])
      done = true
    }

    waitUntil { done }
  }

  func testEndBeforeWithOrderByKey() {
    let ref = randomNode()
    let childOne = ref.childByAutoId()
    let childTwo = ref.childByAutoId()

    waitForSet(1, at: childOne)
    waitForSet(2, at: childTwo)

    var done = false

    ref.queryOrderedByKey().queryEnding(beforeValue: childTwo.key).getData { _, snapshot in
      let data = snapshot?.value as? [String: Any]
      XCTAssertNotNil(data)
      XCTAssertEqual(data.map { Array($0.keys) }, [childOne.key!])
      XCTAssertEqual(data.map { $0.values.compactMap { $0 as? Int } }, [1])
      done = true
    }

    waitUntil { done }
  }

  func testStartAfterWithOrderByKeyOverlappingListener() {
    let ref = randomNode()
    let childOne = ref.childByAutoId()
    let childTwo = ref.childByAutoId()

    waitForSet(1, at: childOne)
    waitForSet(2, at: childTwo)

    var done = false

    ref.observe(.value) { _ in
      done = true
    }

    waitUntil { done }
    done = false

    ref.queryOrderedByKey().queryStarting(afterValue: childOne.key).getData { _, snapshot in
      let data = snapshot?.value as? [String: Any]
      XCTAssertNotNil(data)
      XCTAssertEqual(data.map { Array($0.keys) }, [childTwo.key!])
      XCTAssertEqual(data.map { $0.values.compactMap { $0 as? Int } }, [2])
      done = true
    }

    waitUntil { done }
    ref.removeAllObservers()
  }

  func testEndBeforeWithOrderByKeyOverlappingListener() {
    let ref = randomNode()
    let childOne = ref.childByAutoId()
    let childTwo = ref.childByAutoId()

    waitForSet(1, at: childOne)
    waitForSet(2, at: childTwo)

    var done = false

    ref.observe(.value) { _ in
      done = true
    }

    waitUntil { done }
    done = false

    ref.queryOrderedByKey().queryEnding(beforeValue: childTwo.key).getData { _, snapshot in
      let data = snapshot?.value as? [String: Any]
      XCTAssertNotNil(data)
      XCTAssertEqual(data.map { Array($0.keys) }, [childOne.key!])
      XCTAssertEqual(data.map { $0.values.compactMap { $0 as? Int } }, [1])
      done = true
    }

    waitUntil { done }
    ref.removeAllObservers()
  }

  func testStartAfterPriorityAndEndAtPriorityWork() {
    let ref = randomNode()
    let expectations = QueryExpectations()
    let byPriority = ref.queryOrderedByPriority()

    expectations.add(byPriority.queryStarting(afterValue: "w").queryEnding(atValue: "y"),
                     expecting: ["b": 2, "c": 3])
    expectations.add(byPriority.queryStarting(afterValue: "w").queryEnding(atValue: "w"),
                     expecting: [:])
    expectations.add(byPriority.queryStarting(afterValue: "w").queryEnding(atValue: "x"),
                     expecting: ["c": 3])

    var nullSnap: Any? = "dummy"
    byPriority.queryStarting(afterValue: "a").queryEnding(atValue: "c")
      .observe(.value) { snapshot in
        nullSnap = snapshot.value
      }

    ref.setValue(QueryTests.prioritizedChildren)

    waitUntil { expectations.isReady && nullSnap is NSNull }

    expectations.validate()
  }

  func testStartAtPriorityAndEndBeforePriorityWork() {
    let ref = randomNode()
    let expectations = QueryExpectations()
    let byPriority = ref.queryOrderedByPriority()

    expectations.add(byPriority.queryStarting(atValue: "w").queryEnding(beforeValue: "y"),
                     expecting: ["c": 3, "d": 4])
    expectations.add(byPriority.queryStarting(atValue: "x").queryEnding(beforeValue: "z"),
                     expecting: ["b": 2, "c": 3])
    expectations.add(byPriority.queryStarting(atValue: "z").queryEnding(beforeValue: "z"),
                     expecting: [:])
    expectations.add(byPriority.queryStarting(atValue: "w").queryEnding(beforeValue: "w"),
                     expecting: [:])

    var nullSnap: Any? = "dummy"
    byPriority.queryStarting(atValue: "a").queryEnding(beforeValue: "c")
      .observe(.value) { snapshot in
        nullSnap = snapshot.value
      }

    ref.setValue(QueryTests.prioritizedChildren)

    waitUntil { expectations.isReady && nullSnap is NSNull }

    expectations.validate()
  }

  func testStartAtPriorityAndEndAtPriorityWorkWithServerData() {
    let ref = randomNode()

    waitForSet(QueryTests.prioritizedChildren, at: ref)

    let expectations = QueryExpectations()
    let byPriority = ref.queryOrderedByPriority()

    expectations.add(byPriority.queryStarting(atValue: "w").queryEnding(atValue: "y"),
                     expecting: ["b": 2, "c": 3, "d": 4])
    expectations.add(byPriority.queryStarting(atValue: "w").queryEnding(atValue: "w"),
                     expecting: ["d": 4])

    var nullSnap: Any? = "dummy"
    byPriority.queryStarting(atValue: "a").queryEnding(atValue: "c").observe(.value) { snapshot in
      nullSnap = snapshot.value
    }

    waitUntil { expectations.isReady && nullSnap is NSNull }

    expectations.validate()
  }

  func testStartAfterPriorityAndEndAtPriorityWorkWithServerData() {
    let ref = randomNode()

    waitForSet(QueryTests.prioritizedChildren, at: ref)

    let expectations = QueryExpectations()
    let byPriority = ref.queryOrderedByPriority()

    expectations.add(byPriority.queryStarting(afterValue: "w").queryEnding(atValue: "y"),
                     expecting: ["b": 2, "c": 3])
    expectations.add(byPriority.queryStarting(afterValue: "w").queryEnding(atValue: "w"),
                     expecting: [:])
    expectations.add(byPriority.queryStarting(afterValue: "w").queryEnding(atValue: "x"),
                     expecting: ["c": 3])

    var nullSnap: Any? = "dummy"
    byPriority.queryStarting(afterValue: "a").queryEnding(atValue: "c")
      .observe(.value) { snapshot in
        nullSnap = snapshot.value
      }

    waitUntil { expectations.isReady && nullSnap is NSNull }

    expectations.validate()
  }
}
