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

extension DatabaseTestCase {
  /// For a value and priority set to `ServerValue.timestamp()` by a writer and observed by a
  /// reader, waits until the writer's latest snapshot matches the reader's, then checks the
  /// writer's events. `writeSnaps` and `readSnaps` return the non-null snapshots that each one
  /// has received so far.
  func waitForServerTimestampEvents(writeSnaps: () -> [DataSnapshot],
                                    readSnaps: () -> [DataSnapshot],
                                    file: StaticString = #filePath, line: UInt = #line) {
    waitUntil(file: file, line: line) {
      guard let lastWriteSnap = writeSnaps().last, let readSnap = readSnaps().first else {
        return false
      }
      return isEqualValue(lastWriteSnap.value, readSnap.value) &&
        isEqualValue(lastWriteSnap.priority, readSnap.priority)
    }

    let writes = writeSnaps()
    let reads = readSnaps()
    guard let firstWriteSnap = writes.first, let readSnap = reads.first else {
      XCTFail("Writer received \(writes.count) snapshots and reader \(reads.count)",
              file: file, line: line)
      return
    }
    XCTAssertEqual(reads.count, 1, "Should have received one snapshot on reader",
                   file: file, line: line)
    assertEqualValues(writes.last?.value, readSnap.value,
                      "Eventual reader and writer values should be equal", file: file, line: line)
    assertEqualValues(writes.last?.priority, readSnap.priority,
                      "Eventual reader and writer priorities should be equal",
                      file: file, line: line)

    // The writer first raises a local event with its estimate of the server's time, then an event
    // with the timestamp the server wrote. If the estimate was exact to the millisecond, the
    // server's write doesn't change the data and there's no second event. That's common when the
    // client and the emulator run on the same machine.
    let estimateWasExact = isEqualValue(firstWriteSnap.value, readSnap.value)
    XCTAssertEqual(writes.count, estimateWasExact ? 1 : 2,
                   "Should have received a local event, then a server event if the values differ",
                   file: file, line: line)

    // Compare with the writer's estimate of the server's current time, so a skewed device clock
    // doesn't matter, and check both directions so a timestamp in the future fails.
    let now = (DatabaseTestSupport.serverTime(for: firstWriteSnap.ref) * 1000).rounded()
    let localValue = (firstWriteSnap.value as? NSNumber)?.doubleValue ?? 0
    let serverValue = (readSnap.value as? NSNumber)?.doubleValue ?? 0
    XCTAssertLessThan(abs(now - localValue), 3000,
                      "Should have received a local event with a value close to timestamp",
                      file: file, line: line)
    assertEqualValues(firstWriteSnap.priority, firstWriteSnap.value,
                      "Local event priority should match its value", file: file, line: line)
    XCTAssertLessThan(abs(now - serverValue), 3000,
                      "Should have received a server event with a value close to timestamp",
                      file: file, line: line)
    assertEqualValues(readSnap.priority, readSnap.value,
                      "Server event priority should match its value", file: file, line: line)
  }
}
