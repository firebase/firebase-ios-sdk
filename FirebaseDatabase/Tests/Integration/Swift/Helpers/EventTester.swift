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

/// An event that `EventTester` expects or received: an event type at a location, with the child
/// key for child events.
struct ExpectedEvent: Equatable, CustomStringConvertible {
  let location: String
  let type: DataEventType
  let childKey: String?

  init(_ ref: DatabaseReference, _ type: DataEventType, _ childKey: String? = nil) {
    location = ref.description()
    self.type = type
    self.childKey = childKey
  }

  var description: String {
    let name: String
    switch type {
    case .childAdded: name = "childAdded"
    case .childRemoved: name = "childRemoved"
    case .childChanged: name = "childChanged"
    case .childMoved: name = "childMoved"
    case .value: name = "value"
    @unknown default: name = "unknown(\(type.rawValue))"
    }
    return "\(location) \(childKey ?? "-") \(name)"
  }
}

/// Listens for all event types at a set of locations and checks that the events arrive in the
/// expected order. The equivalent of the Objective-C tests' `FEventTester`.
final class EventTester {
  private unowned let testCase: DatabaseTestCase
  private var expected: [ExpectedEvent] = []
  private(set) var received: [ExpectedEvent] = []
  private var listening: [String: (DatabaseReference, [DatabaseHandle])] = [:]
  private var initialized: Set<String> = []
  private var initializationEvents = 0

  init(_ testCase: DatabaseTestCase) {
    self.testCase = testCase
  }

  /// Adds events to expect, in order, and listens at their locations. Locations are listened to
  /// from the shortest path to the longest.
  func addExpectedEvents(_ events: [ExpectedEvent], refs: [DatabaseReference]) {
    expected.append(contentsOf: events)
    for ref in refs.sorted(by: { $0.description().count < $1.description().count }) {
      let location = ref.description()
      if listening[location] == nil {
        listening[location] = (ref, listen(ref))
      }
    }
  }

  /// Adds events to expect, in order, and listens at their locations.
  func addExpectedEvents(_ events: [(DatabaseReference, DataEventType, String?)]) {
    var seen = Set<String>()
    var refs: [DatabaseReference] = []
    for (ref, _, _) in events where seen.insert(ref.description()).inserted {
      refs.append(ref)
    }
    addExpectedEvents(events.map { ExpectedEvent($0.0, $0.1, $0.2) }, refs: refs)
  }

  private func listen(_ ref: DatabaseReference) -> [DatabaseHandle] {
    let types: [DataEventType] = [.childRemoved, .childAdded, .childMoved, .childChanged, .value]
    return types.map { type in
      ref.observe(type) { [weak self] snapshot in
        self?.record(snapshot, type)
      }
    }
  }

  private func record(_ snapshot: DataSnapshot, _ type: DataEventType) {
    let ref = type == .value ? snapshot.ref : snapshot.ref.parent!
    let event = ExpectedEvent(ref, type, type == .value ? nil : snapshot.key)
    received.append(event)
    let location = ref.description()
    if listening[location] != nil, !initialized.contains(location) {
      initializationEvents += 1
      if type == .value {
        initialized.insert(location)
      }
    }
  }

  /// Waits for as many events as expected, then checks them.
  func wait(file: StaticString = #filePath, line: UInt = #line) {
    testCase.waitUntil("received \(received), expected \(expected)", file: file, line: line) {
      self.received.count >= self.expected.count
    }
    guard received.count >= expected.count else {
      return
    }
    for (index, event) in expected.enumerated() {
      XCTAssertEqual(received[index], event, "Event \(index)", file: file, line: line)
    }
    if received.count > expected.count {
      XCTFail("Received too many events: \(received)", file: file, line: line)
    }
  }

  /// Waits for the initial value event at every location, then discards the events received so
  /// far.
  func waitForInitialization(file: StaticString = #filePath, line: UInt = #line) {
    testCase.waitUntil(file: file, line: line) {
      self.initialized.count == self.listening.count
    }
    received.removeFirst(min(initializationEvents, received.count))
  }

  /// Stops listening.
  func unregister() {
    for (ref, handles) in listening.values {
      handles.forEach { ref.removeObserver(withHandle: $0) }
    }
    listening.removeAll()
    expected.removeAll()
  }
}
