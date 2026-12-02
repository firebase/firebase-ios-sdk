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

/// Tests of persistence across app restarts. Ported from `FPersist.m`.
final class PersistenceTests: DatabaseTestCase {
  /// Whether to run the performance tests, which are off by default, as in `FPersist.m`.
  private static let runPerfTests = false

  func testSetIsResentAfterRestart() {
    let readerRef = randomNode()
    let device = TestDevice(self, path: readerRef.key!, online: false)
    // The reader's database is shared, so remove its observer when the test ends.
    addTeardownBlock { readerRef.removeAllObservers() }

    // Monitor the data at this location.
    var readSnapshot: DataSnapshot?
    readerRef.observe(.value) { readSnapshot = $0 }

    // Do some sets while offline and then "kill" the app, so it doesn't get sent to Firebase.
    device.run { ref in
      ref.setValue([
        "a": 42,
        "b": 3.1415,
        "c": "hello",
        "d": ["dd": "dd-val", ".priority": "d-pri"],
      ])
      ref.child("a").setValue("a-val")
      ref.child("c").setPriority("c-pri")
      ref.updateChildValues(["b": "b-val"])
    }

    // restart and wait for "idle" (so all pending puts should have been sent).
    device.restart(online: true)
    device.waitForIdle()

    // Pending sets should have gone through.
    let expected: [String: Any] = [
      "a": "a-val",
      "b": "b-val",
      "c": [".value": "hello", ".priority": "c-pri"],
      "d": ["dd": "dd-val", ".priority": "d-pri"],
    ]
    waitForExportedValue(of: readerRef, toBe: expected)

    // Set the value to something else (12).
    readerRef.setValue(12)

    // "restart" the app again and make sure it doesn't set it to 42 again.
    device.restart(online: true)
    device.waitForIdle()

    // Make sure data is still 12.
    waitForRoundTrip(readerRef)
    assertEqualValues(readSnapshot?.value, 12, "Read data should still be 12.")
    device.dispose()
  }

  func testSetIsReappliedAfterRestart() {
    let device = TestDevice(self, online: false)

    // Do some sets while offline and then "kill" the app, so it doesn't get sent to Firebase.
    device.run { ref in
      ref.setValue(["a": 42, "b": 3.1415, "c": "hello"])
      ref.child("a").setValue("a-val")
      ref.child("c").setPriority("c-pri")
      ref.updateChildValues(["b": "b-val"])
    }

    // restart the app offline and observe the data.
    device.restart(online: false)

    // Pending sets should be visible
    let expected: [String: Any] = [
      "a": "a-val",
      "b": "b-val",
      "c": [".value": "hello", ".priority": "c-pri"],
    ]
    device.run { ref in
      waitForExportedValue(of: ref, toBe: expected)
    }
    device.dispose()
  }

  func testServerDataCachedOffline1() {
    let writerRef = randomNode()
    let device = TestDevice(self, path: writerRef.key!)
    let data = ["a": 1, "b": 2]
    waitForSet(data, at: writerRef)

    // Wait for the data to get it cached.
    device.run { ref in
      waitForValue(of: ref, toBe: data)
    }

    // Should still be there after restart, offline.
    device.restart(online: false)
    device.run { ref in
      waitForValue(of: ref, toBe: data)
    }

    // Children should be there too.
    device.restart(online: false)
    device.run { ref in
      waitForValue(of: ref.child("a"), toBe: 1)
    }
    device.dispose()
  }

  func testServerDataCompleteness1() {
    let writerRef = randomNode()
    let device = TestDevice(self, path: writerRef.key!)
    let data: [String: Any] = ["child": ["a": 1, "b": 2], "other": "blah"]
    waitForSet(data, at: writerRef)

    // Wait for each child to get it cached (but not the parent).
    device.run { ref in
      waitForValue(of: ref.child("child/a"), toBe: 1)
      waitForValue(of: ref.child("child/b"), toBe: 2)
      waitForValue(of: ref.child("other"), toBe: "blah")
    }

    // Restart, offline, should get child_added events, but not value.
    device.restart(online: false)
    var gotA = false
    var gotB = false
    device.run { ref in
      let childRef = ref.child("child")
      childRef.observe(.childAdded) { snapshot in
        if snapshot.key == "a" {
          assertEqualValues(snapshot.value, 1, "Got a")
          gotA = true
        } else if snapshot.key == "b" {
          assertEqualValues(snapshot.value, 2, "Got a")
          gotB = true
        } else {
          XCTFail("Unexpected child event.")
        }
      }

      // Listen for value events (which we should *not* get).
      childRef.observe(.value) { _ in
        XCTFail("Got a value event with incomplete data!")
      }

      // Wait for another location just to make sure we wait long enough that we /would/ get a
      // value event if it was coming.
      waitForValue(of: ref.child("other"), toBe: "blah")
    }

    XCTAssertTrue(gotA && gotB, "Got a and b.")
    device.dispose()
  }

  func testServerDataCompleteness2() {
    let writerRef = randomNode()
    let device = TestDevice(self, path: writerRef.key!)
    let data = ["a": 1, "b": 2]
    waitForSet(data, at: writerRef)

    // Wait for the children individually.
    device.run { ref in
      waitForValue(of: ref.child("a"), toBe: 1)
      waitForValue(of: ref.child("b"), toBe: 2)
    }

    // Should still be there after restart, offline.
    device.restart(online: false)
    device.run { ref in
      ref.observe(.value) { _ in
        // No-op.  Just triggering a listen at this location.
      }
      waitForValue(of: ref.child("a"), toBe: 1)
      waitForValue(of: ref.child("b"), toBe: 2)
    }
    device.dispose()
  }

  func testServerDataLimit() {
    let writerRef = randomNode()
    let device = TestDevice(self, path: writerRef.key!)
    waitForSet(["a": 1, "b": 2, "c": 3], at: writerRef)

    // Cache limit(2) of the data.
    device.run { ref in
      waitForValue(of: ref.queryLimited(toLast: 2), toBe: ["b": 2, "c": 3])
    }

    // We should be able to get limit(2) data offline, but not the whole node.
    device.restart(online: false)
    device.run { ref in
      ref.observeSingleEvent(of: .value) { _ in
        XCTFail("Got value event for whole node!")
      }

      waitForValue(of: ref.queryLimited(toLast: 2), toBe: ["b": 2, "c": 3])
    }
    device.dispose()
  }

  func testRemoveWhileOfflineAndRestart() {
    let writerRef = randomNode()
    let device = TestDevice(self, path: writerRef.key!)

    waitForSet("test", at: writerRef.child("test"))
    device.run { ref in
      // Cache this location.
      var value: Any?
      ref.observe(.value) { value = $0.value }
      waitUntil { isEqualValue(value, ["test": "test"]) }
    }
    device.restart(online: false)

    var done = false
    writerRef.removeValue { _, _ in done = true }
    waitUntil { done }

    device.goOnline()
    device.waitForIdle()
    device.run { ref in
      waitForValue(of: ref, toBe: NSNull())
    }
    device.dispose()
  }

  func testDeltaSyncAfterRestart() {
    let writerRef = randomNode()
    let device = TestDevice(self, path: writerRef.key!)

    // Wait for the server to have the data, so the device gets it in a single update.
    waitForSet("test", at: writerRef)

    device.run { ref in
      // Cache this location.
      var value: Any?
      ref.observe(.value) { value = $0.value }
      waitUntil { isEqualValue(value, "test") }
      XCTAssertEqual(DatabaseTestSupport.dataUpdateCount(for: ref), 1,
                     "Should have gotten one update.")
    }
    device.restart(online: true)

    device.waitForIdle()
    device.run { ref in
      waitForValue(of: ref, toBe: "test")
      XCTAssertEqual(DatabaseTestSupport.dataUpdateCount(for: ref), 0,
                     "Should have gotten no updates.")
    }
    device.dispose()
  }

  func testDeltaSyncWorksWithUnfilteredQuery() {
    let writerRef = randomNode()
    let device = TestDevice(self, path: writerRef.key!)

    // List must be large enough to trigger delta sync.
    var longList: [String: Any] = [:]
    for _ in 0 ..< 50 {
      let key = writerRef.childByAutoId().key!
      longList[key] = ["order": 1, "text": "This is an awesome message!"]
    }

    // Wait for the server to have the data, so the device gets it in a single update.
    waitForSet(longList, at: writerRef)

    device.run { ref in
      // Cache this location.
      waitForValue(of: ref.queryOrdered(byChild: "order"), toBe: longList)
      XCTAssertEqual(DatabaseTestSupport.dataUpdateCount(for: ref), 1,
                     "Should have gotten one update.")
    }
    device.restart(online: false)

    // Add a new child while the device is offline.
    let newChildRef = writerRef.childByAutoId()
    let newChild: [String: Any] = ["order": 50, "text": "This is a new appended child!"]

    waitForSet(newChild, at: newChildRef)
    longList[newChildRef.key!] = newChild

    device.goOnline()
    device.run { ref in
      // Wait for updated value with new child.
      waitForValue(of: ref.queryOrdered(byChild: "order"), toBe: longList)
      XCTAssertEqual(DatabaseTestSupport.rangeMergeUpdateCount(for: ref), 1,
                     "Should have gotten a range merge update.")
    }
    device.dispose()
  }

  func testPutsAreRestoredInOrder() {
    let device = TestDevice(self, online: false)

    // Store puts which should have a putId with 10 which is lexiographical small than 9
    device.run { ref in
      for i in 0 ..< 11 {
        ref.setValue(i)
      }
    }

    // restart the app offline and observe the data.
    device.restart(online: false)

    // Make sure that the write with putId 10 wins, not 9
    device.run { ref in
      waitForExportedValue(of: ref, toBe: 10)
    }
    device.dispose()
  }

  func testStoreSetsPerf1() throws {
    try XCTSkipUnless(Self.runPerfTests, "Performance tests are off")
    let device = TestDevice(self)

    var done = false
    device.run { ref in
      let start = Date()
      writeChildren(of: ref, count: 1000, size: 100, waitForComplete: false)

      DatabaseTestSupport.workQueue().sync {}

      print("Elapsed: \(Date().timeIntervalSince(start))")
      done = true
    }

    waitUntil { done }
    device.dispose()
  }

  func testStoreListenPerf1() throws {
    try XCTSkipUnless(Self.runPerfTests, "Performance tests are off")

    // Write 1000 x 100-byte children, to read back.
    let count = 1000
    let writer = randomNode()
    writeChildren(of: writer, count: count, size: 100)

    let device = TestDevice(self, path: writer.key!)

    var done = false
    device.run { ref in
      let start = Date()
      ref.observeSingleEvent(of: .value) { snapshot in
        // Wait to make sure we're done persisting everything.
        DatabaseTestSupport.workQueue().sync {}
        XCTAssertEqual(Int(snapshot.childrenCount), count, "Got correct data.")
        print("Elapsed: \(Date().timeIntervalSince(start))")
        done = true
      }
    }

    waitUntil { done }
    device.dispose()
  }

  func testRestoreListenPerf1() throws {
    try XCTSkipUnless(Self.runPerfTests, "Performance tests are off")

    // NOTE: Since this is testing restoration of data from cache after restarting, it only works
    // with persistence on.

    // Write 1000 * 100-byte children, to read back.
    let count = 1000
    let writer = randomNode()
    writeChildren(of: writer, count: count, size: 100)

    let device = TestDevice(self, path: writer.key!)

    // Get the data cached.
    var done = false
    device.run { ref in
      ref.observeSingleEvent(of: .value) { snapshot in
        XCTAssertEqual(Int(snapshot.childrenCount), count, "Got correct data.")
        done = true
      }
    }
    waitUntil { done }

    // Restart offline and see how long it takes to restore the data from cache.
    device.restart(online: false)
    done = false
    device.run { ref in
      let start = Date()
      ref.observeSingleEvent(of: .value) { snapshot in
        // Wait to make sure we're done persisting everything.
        XCTAssertEqual(Int(snapshot.childrenCount), count, "Got correct data.")
        DatabaseTestSupport.workQueue().sync {}
        print("Elapsed: \(Date().timeIntervalSince(start))")
        done = true
      }
    }

    waitUntil { done }
    device.dispose()
  }

  // MARK: - Helpers

  /// Waits until `query`'s value in export format (with priorities) is `expected`.
  // TODO: Use `waitForExportValue(of:toBe:)` once it calls `valueInExportFormat()`, which is a
  // method in Swift.
  private func waitForExportedValue(of query: DatabaseQuery, toBe expected: Any?,
                                    file: StaticString = #filePath, line: UInt = #line) {
    var value: Any?
    let handle = query.observe(.value) { value = $0.valueInExportFormat() }
    waitUntil("value is \(String(describing: value)), expected \(String(describing: expected))",
              file: file, line: line) { isEqualValue(value, expected) }
    query.removeObserver(withHandle: handle)
  }

  /// Writes `count` children of `size` random characters each under `writer`, and waits for the
  /// server to acknowledge them if `waitForComplete` is true.
  private func writeChildren(of writer: DatabaseReference, count: Int, size: Int,
                             waitForComplete: Bool = true) {
    var done = false
    let data = randomString(length: size)
    for i in 0 ..< count {
      writer.childByAutoId().setValue(data) { _, _ in
        if i == count - 1 {
          done = true
        }
      }
    }
    if waitForComplete {
      waitUntil { done }
    }
  }

  private func randomString(length: Int) -> String {
    let letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    return String((0 ..< length).map { _ in letters.randomElement()! })
  }
}
