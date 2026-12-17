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
import Foundation
import XCTest

/// Tests of the low-level connection to the server. Ported from `FConnectionTest.m`.
final class ConnectionTests: DatabaseTestCase {
  func testObtainSessionId() {
    // Connect to the same backend as the other integration tests: the emulator.
    let emulator = DatabaseTestBackend.emulatorHost
    let namespace = "\(DatabaseTestBackend.projectID)-default-rtdb"
    let connection = TestConnection(url: "http://\(emulator.host):\(emulator.port)?ns=\(namespace)")
    let queue = DatabaseTestSupport.workQueue()

    connection.onDisconnect = { [unowned connection] reason in
      if reason == .serverReset {
        // A production server can redirect the first connection to the database's designated
        // host. FConnection then updates the repo info and closes, so reconnect to the new host
        // before 'onReady' is invoked.
        connection.open()
      }
    }
    var ready = false
    var sessionID: String?
    connection.onReady = { id in
      DispatchQueue.main.async {
        sessionID = id
        ready = true
      }
    }

    queue.async { connection.open() }
    waitUntil { ready }

    XCTAssertNotNil(sessionID)
    XCTAssertGreaterThan(sessionID?.count ?? 0, 0)

    queue.sync {
      connection.onDisconnect = nil
      connection.close()
    }
  }
}
