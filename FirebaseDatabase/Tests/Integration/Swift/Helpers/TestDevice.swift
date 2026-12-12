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

import FirebaseCore
import FirebaseDatabase
import Foundation
import XCTest

/// Simulates an app with persistence enabled that can restart, keeping its persisted data. The
/// equivalent of the Objective-C tests' `FDevice`.
///
/// Each device uses an app of its own. Restarting deletes the app, which disposes of its database
/// and closes the persistence store, then configures an app with the same name, which reopens it.
final class TestDevice {
  private unowned let testCase: DatabaseTestCase
  private let appName: String
  private let path: String
  private var database: Database?
  private var isOnline: Bool

  /// Creates a device whose references point at `path`, relative to the database root, or at a new
  /// random location if `path` is nil. If `online` is false, the device starts offline.
  init(_ testCase: DatabaseTestCase, path: String? = nil, online: Bool = true) {
    self.testCase = testCase
    appName = "device-\(UUID().uuidString)"
    self.path = path ?? testCase.randomNode().key!
    isOnline = online
    database = makeDatabase()
    testCase.addTeardownBlock { [weak self] in
      self?.dispose()
    }
  }

  private func makeDatabase() -> Database {
    let database = DatabaseTestBackend.makeDatabase(appName: appName, persistence: true)
    if !isOnline {
      database.goOffline()
    }
    return database
  }

  /// Runs `action` with a reference to the device's location.
  func run(_ action: (DatabaseReference) -> Void) {
    autoreleasepool {
      guard let database else {
        XCTFail("The device was disposed")
        return
      }
      action(database.reference(withPath: path))
    }
  }

  func goOffline() {
    isOnline = false
    database?.goOffline()
  }

  func goOnline() {
    isOnline = true
    database?.goOnline()
  }

  /// Restarts the app. The restarted app is online if `online` is true.
  func restart(online: Bool) {
    autoreleasepool {
      database = nil
      testCase.deleteApp(named: appName)
      isOnline = online
      database = makeDatabase()
    }
  }

  /// Waits until the device is connected, then does a round trip to the server so that it has
  /// finished restoring its state.
  func waitForIdle() {
    run { ref in
      testCase.waitUntilConnected(ref)
      testCase.waitForRoundTrip(ref)
    }
  }

  /// Deletes the device's app. Devices are disposed when the test ends.
  func dispose() {
    database = nil
    testCase.deleteApp(named: appName)
  }
}
