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

/// Tests of URL parsing, host caching, and onDisconnect operations. Ported from `FRealtime.m`.
final class RealtimeTests: DatabaseTestCase {
  func testUrlParsing() {
    var parsed = DatabaseTestSupport.parseURL("http://www.example.com:9000")
    XCTAssertEqual(parsed.path, "/", "Got correct path")
    XCTAssertEqual(parsed.repoInfo.host, "www.example.com:9000", "Got correct host")
    XCTAssertEqual(parsed.repoInfo.internalHost, "www.example.com:9000", "Got correct host")
    XCTAssertFalse(parsed.repoInfo.secure, "Should not be secure, there's a port")

    parsed = DatabaseTestSupport.parseURL("http://www.firebaseio.com/foo/bar")
    XCTAssertEqual(parsed.path, "/foo/bar", "Got correct path")
    XCTAssertEqual(parsed.repoInfo.host, "www.firebaseio.com", "Got correct host")
    XCTAssertEqual(parsed.repoInfo.internalHost, "www.firebaseio.com", "Got correct host")
    XCTAssertTrue(parsed.repoInfo.secure, "Should be secure, there's no port")
  }

  func testCachingRedirects() {
    let host = "host.example.com"
    let host2 = "host2.example.com"
    let internalHost = "internal.example.com"
    let internalHost2 = "internal2.example.com"

    // Set host on first repo info
    let repoInfo = TestRepoInfo(host: host, isSecure: true, namespace: host)
    XCTAssertEqual(repoInfo.host, host, "Got correct host")
    XCTAssertEqual(repoInfo.internalHost, host, "Got correct host")

    // Set internal host on first repo info
    repoInfo.internalHost = internalHost
    XCTAssertEqual(repoInfo.host, host, "Got correct host")
    XCTAssertEqual(repoInfo.internalHost, internalHost, "Got correct host")

    // Set up a second unrelated repo info to make sure caching is keyspaced properly
    let repoInfo2 = TestRepoInfo(host: host2, isSecure: true, namespace: host2)
    XCTAssertEqual(repoInfo2.host, host2, "Got correct host")
    XCTAssertEqual(repoInfo2.internalHost, host2, "Got correct host")

    repoInfo2.internalHost = internalHost2
    XCTAssertEqual(repoInfo2.internalHost, internalHost2, "Got correct host")

    // Setting host on this repo info should also set the right internal host
    let repoInfoCached = TestRepoInfo(host: host, isSecure: true, namespace: host)
    XCTAssertEqual(repoInfoCached.host, host, "Got correct host")
    XCTAssertEqual(repoInfoCached.internalHost, internalHost, "Got correct host")

    repoInfo.clearInternalHostCache()
    repoInfo2.clearInternalHostCache()
    repoInfoCached.clearInternalHostCache()

    XCTAssertEqual(repoInfo.internalHost, host, "Got correct host")
    XCTAssertEqual(repoInfo2.internalHost, host2, "Got correct host")
    XCTAssertEqual(repoInfoCached.internalHost, host, "Got correct host")
  }

  func testOnDisconnectSetWorks() {
    let (writer, reader) = makeWriterAndReader()

    var readValue: Any = 0
    var writeValue: Any = 0
    reader.child("disconnected").observe(.value) { snapshot in
      if !isNull(snapshot.value) {
        readValue = snapshot.value!
      }
    }
    writer.child("disconnected").observe(.value) { snapshot in
      if !isNull(snapshot.value) {
        writeValue = snapshot.value!
      }
    }

    waitForCompletion {
      writer.child("disconnected").onDisconnectSetValue(1, withCompletionBlock: $0)
    }
    // A second onDisconnect set at the same location replaces the first.
    waitForCompletion {
      writer.child("disconnected").onDisconnectSetValue(2, withCompletionBlock: $0)
    }

    writer.database.goOffline()

    waitUntil { isEqualValue(readValue, 2) && isEqualValue(writeValue, 2) }
  }

  func testOnDisconnectSetWithPriorityWorks() {
    let (writer, reader) = makeWriterAndReader()

    var sawNewValue = false
    var writerSawNewValue = false
    reader.child("disconnected").observe(.value) { snapshot in
      if !isNull(snapshot.value), !isNull(snapshot.priority) {
        sawNewValue = (snapshot.value as? Bool) == true && (snapshot.priority as? String) == "abcd"
      }
    }
    writer.child("disconnected").observe(.value) { snapshot in
      if !isNull(snapshot.value), !isNull(snapshot.priority) {
        writerSawNewValue = (snapshot.value as? Bool) == true &&
          (snapshot.priority as? String) == "abcd"
      }
    }

    waitForCompletion {
      writer.child("disconnected").onDisconnectSetValue(true, andPriority: "abcd",
                                                        withCompletionBlock: $0)
    }

    writer.database.goOffline()

    waitUntil { sawNewValue && writerSawNewValue }
  }

  func testOnDisconnectRemoveWorks() {
    let (writer, reader) = makeWriterAndReader()

    waitForSet("bar", at: writer.child("foo"))

    var sawRemove = false
    var writerSawRemove = false
    reader.child("foo").observe(.value) { snapshot in
      sawRemove = snapshot.value is NSNull
    }
    writer.child("foo").observe(.value) { snapshot in
      writerSawRemove = snapshot.value is NSNull
    }

    waitForCompletion { writer.child("foo").onDisconnectRemoveValue(completionBlock: $0) }

    writer.database.goOffline()

    waitUntil { sawRemove && writerSawRemove }
  }

  func testOnDisconnectUpdateWorks() {
    let (writer, reader) = makeWriterAndReader()

    waitForSet(["bar": "a", "baz": "b"], at: writer.child("foo"))

    let expected = ["bar": "a", "baz": "c", "bat": "d"]
    var sawNewValue = false
    var writerSawNewValue = false
    reader.child("foo").observe(.value) { snapshot in
      sawNewValue = isEqualValue(snapshot.value, expected)
    }
    writer.child("foo").observe(.value) { snapshot in
      writerSawNewValue = isEqualValue(snapshot.value, expected)
    }

    waitForCompletion {
      writer.child("foo").onDisconnectUpdateChildValues(["baz": "c", "bat": "d"],
                                                        withCompletionBlock: $0)
    }

    writer.database.goOffline()

    waitUntil { sawNewValue && writerSawNewValue }
  }

  func testOnDisconnectTriggersSingleLocalValueEventForWriter() {
    let writer = makeDatabase().reference().childByAutoId()

    var calls = 0
    writer.observe(.value) { snapshot in
      calls += 1
      if calls == 2 {
        // second call, verify the data
        assertEqualValues(snapshot.value, ["foo": ["bar": "a", "bam": "c"]],
                          "Got all of the updates in one")
      } else if calls > 2 {
        XCTFail("Extra calls")
      }
    }

    waitUntil { calls == 1 }

    setUpOnDisconnectOperations(at: writer.child("foo"))

    writer.database.goOffline()

    waitUntil { calls == 2 }
  }

  func testOnDisconnectTriggersSingleLocalValueEventForReader() {
    let reader = randomNode()
    let writer = makeDatabase().reference().child(reader.key!)
    // The reader's database is shared, so remove its observer when the test ends.
    addTeardownBlock { reader.removeAllObservers() }

    var calls = 0
    reader.observe(.value) { snapshot in
      calls += 1
      if calls == 2 {
        // second call, verify the data
        assertEqualValues(snapshot.value, ["foo": ["bar": "a", "bam": "c"]],
                          "Got all of the updates in one")
      } else if calls > 2 {
        XCTFail("Extra calls")
      }
    }

    waitUntil { calls == 1 }

    setUpOnDisconnectOperations(at: writer.child("foo"))

    writer.database.goOffline()

    waitUntil { calls == 2 }
  }

  func testOnDisconnectTriggersSingleLocalValueEventForWriterWithQuery() {
    let writer = makeDatabase().reference().childByAutoId()

    var calls = 0
    writer.child("foo").queryLimited(toLast: 2).observe(.value) { snapshot in
      calls += 1
      if calls == 2 {
        // second call, verify the data
        assertEqualValues(snapshot.value, ["bar": "a", "bam": "c"],
                          "Got all of the updates in one")
      } else if calls > 2 {
        XCTFail("Extra calls")
      }
    }

    waitUntil { calls == 1 }

    setUpOnDisconnectOperations(at: writer.child("foo"))

    writer.database.goOffline()

    waitUntil { calls == 2 }
  }

  func testOnDisconnectTriggersSingleLocalValueEventForReaderWithQuery() {
    let reader = randomNode()
    let writer = makeDatabase().reference().child(reader.key!)
    let query = reader.child("foo").queryLimited(toLast: 2)
    addTeardownBlock { query.removeAllObservers() }

    var calls = 0
    query.observe(.value) { snapshot in
      calls += 1
      XCTAssertEqual(snapshot.key, "foo", "Got the right snapshot")
      if calls == 2 {
        // second call, verify the data
        assertEqualValues(snapshot.value, ["bar": "a", "bam": "c"],
                          "Got all of the updates in one")
      } else if calls > 2 {
        XCTFail("Extra calls")
      }
    }

    waitUntil { calls == 1 }

    setUpOnDisconnectOperations(at: writer.child("foo"))

    writer.database.goOffline()

    waitUntil { calls == 2 }
  }

  func testOnDisconnectDeepMergeTriggersOnlyOneValueEventForReaderWithQuery() {
    let reader = randomNode()
    let writer = makeDatabase().reference().child(reader.key!)
    let query = reader.queryLimited(toLast: 3)
    addTeardownBlock { query.removeAllObservers() }

    let toSet: [String: Any] = ["a": 1, "b": ["c": true, "d": "scalar", "e": ["f": "hooray"]]]
    writer.setValue(toSet)
    writer.child("a").onDisconnectSetValue(2)
    // The server acknowledges the writes in order, so the set is done when this completes.
    waitForCompletion { writer.child("b/d").onDisconnectRemoveValue(completionBlock: $0) }

    var count = 0
    query.observe(.value) { snapshot in
      count += 1
      if count == 1 {
        // Loaded the data, kill the writer connection
        writer.database.goOffline()
      } else if count == 2 {
        let expected: [String: Any] = ["a": 2, "b": ["c": true, "e": ["f": "hooray"]]]
        assertEqualValues(snapshot.value, expected, "Should see complete new snapshot")
      } else {
        XCTFail("Too many calls")
      }
    }

    waitUntil { count == 2 }
  }

  func testOnDisconnectCancelWorks() {
    let (writer, reader) = makeWriterAndReader()

    waitForSet(["bar": "a", "baz": "b"], at: writer.child("foo"))

    let expected = ["bar": "a", "baz": "b", "bat": "d"]
    var sawNewValue = false
    var writerSawNewValue = false
    reader.child("foo").observe(.value) { snapshot in
      sawNewValue = isEqualValue(snapshot.value, expected)
    }
    writer.child("foo").observe(.value) { snapshot in
      writerSawNewValue = isEqualValue(snapshot.value, expected)
    }

    writer.child("foo").onDisconnectUpdateChildValues(["baz": "c", "bat": "d"])
    waitForCompletion {
      writer.child("foo/baz").cancelDisconnectOperations(completionBlock: $0)
    }

    writer.database.goOffline()

    waitUntil { sawNewValue && writerSawNewValue }
  }

  func testOnDisconnectWithServerValuesWithLocalEvents() {
    let node = makeDatabase().reference().childByAutoId()

    var snap: DataSnapshot?
    node.observe(.value) { snap = $0 }

    let data: [String: Any] = [
      "a": 1,
      "b": [".value": ServerValue.timestamp(), ".priority": ServerValue.timestamp()],
    ]

    waitForCompletion {
      node.onDisconnectSetValue(data, andPriority: ServerValue.timestamp(),
                                withCompletionBlock: $0)
    }

    waitForCompletion {
      node.onDisconnectUpdateChildValues(["a": ServerValue.timestamp(),
                                          "c": ServerValue.timestamp()],
                                         withCompletionBlock: $0)
    }

    node.database.goOffline()

    waitUntil {
      guard let value = snap?.value as? [String: Any] else {
        return false
      }
      return value["a"] != nil && value["b"] != nil && value["c"] != nil
    }

    guard let snap else {
      return
    }
    let value = snap.value as? [String: Any]
    // Compare with the client's estimate of the server's time, so a skewed device clock doesn't
    // matter, and check both directions so a timestamp in the future fails.
    let now = (DatabaseTestSupport.serverTime(for: node) * 1000).rounded()
    XCTAssertTrue(snap.priority is NSNumber, "Should get back number")
    let timestamp = (snap.priority as? NSNumber)?.doubleValue ?? 0
    XCTAssertLessThan(abs(now - timestamp), 2000, "Number should be close to now")
    assertEqualValues(snap.priority, value?["a"], "Should get back matching ServerValue.TIMESTAMP")
    assertEqualValues(snap.priority, value?["b"], "Should get back matching ServerValue.TIMESTAMP")
    assertEqualValues(snap.priority, snap.childSnapshot(forPath: "b").priority,
                      "Should get back matching ServerValue.TIMESTAMP")
    assertEqualValues(snap.childSnapshot(forPath: "d").value, NSNull(),
                      "Should get null for cancelled child")
  }

  // MARK: - Helpers

  /// Returns a reference to a new random location in a database of its own, and a reference to the
  /// same location in another database. The test takes the writer's database offline to make the
  /// server run its onDisconnect operations. Both databases are deleted when the test ends.
  private func makeWriterAndReader() -> (writer: DatabaseReference, reader: DatabaseReference) {
    let writer = makeDatabase().reference().childByAutoId()
    let reader = makeDatabase().reference().child(writer.key!)
    return (writer, reader)
  }

  /// Sets up onDisconnect operations at `child` that, when they run, leave it with
  /// `["bar": "a", "bam": "c"]`, and waits for the server to acknowledge them.
  private func setUpOnDisconnectOperations(at child: DatabaseReference,
                                           file: StaticString = #filePath, line: UInt = #line) {
    child.onDisconnectSetValue(["bar": "a", "baz": "b"])
    child.onDisconnectUpdateChildValues(["bam": "c"])
    waitForCompletion(file: file, line: line) {
      child.child("baz").onDisconnectRemoveValue(completionBlock: $0)
    }
  }

  /// Starts an operation that calls the completion block it's given, such as an onDisconnect
  /// operation, and waits for the server to respond. Returns the error it completed with.
  @discardableResult
  private func waitForCompletion(file: StaticString = #filePath, line: UInt = #line,
                                 _ operation: (@escaping (Error?, DatabaseReference) -> Void)
                                   -> Void) -> Error? {
    var done = false
    var result: Error?
    operation { error, _ in
      result = error
      done = true
    }
    waitUntil(file: file, line: line) { done }
    return result
  }
}

/// Returns whether a snapshot's value or priority is empty.
private func isNull(_ value: Any?) -> Bool {
  return value == nil || value is NSNull
}
