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
import FirebaseCore
import FirebaseDatabase
import Foundation
import XCTest

/// Where the integration tests connect.
///
/// The tests run against the Realtime Database emulator at `127.0.0.1:9000`, or at the
/// `host:port` in the `FIREBASE_DATABASE_EMULATOR_HOST` environment variable. When running tests
/// with `xcodebuild` on a simulator, pass it as `TEST_RUNNER_FIREBASE_DATABASE_EMULATOR_HOST`.
enum DatabaseTestBackend {
  static let projectID = "rtdb-swift-integration"

  /// The database URL the apps are configured with. With the emulator, the SDK keeps the
  /// namespace from this URL and replaces the host.
  static let databaseURL = "https://\(projectID)-default-rtdb.firebaseio.com"

  static let emulatorHost: (host: String, port: Int) = {
    let value = ProcessInfo.processInfo.environment["FIREBASE_DATABASE_EMULATOR_HOST"]
    if let value, let separator = value.lastIndex(of: ":"),
       let port = Int(value[value.index(after: separator)...]) {
      return (String(value[..<separator]), port)
    }
    // Not "localhost": the emulator listens on IPv4 only, and a connection to "localhost" tries
    // "::1" first. On CI, tests that opened new connections sometimes timed out.
    return ("127.0.0.1", 9000)
  }()

  static func options() -> FirebaseOptions {
    let options = FirebaseOptions(googleAppID: "1:123456789012:ios:0123456789abcdef",
                                  gcmSenderID: "123456789012")
    options.projectID = projectID
    options.apiKey = "AIzaSyDummyKeyForRealtimeDatabaseTests00"
    options.databaseURL = databaseURL
    return options
  }

  /// Returns the app named `name`, configuring it if needed.
  static func app(named name: String) -> FirebaseApp {
    if let app = FirebaseApp.app(name: name) {
      return app
    }
    FirebaseApp.configure(name: name, options: options())
    return FirebaseApp.app(name: name)!
  }

  /// Returns a new database for the app named `name`, connected to the emulator. `configure` runs
  /// before anything uses the database, so it can change settings such as persistence.
  static func makeDatabase(appName name: String, url: String? = nil, persistence: Bool,
                           configure: ((Database) -> Void)? = nil) -> Database {
    let app = app(named: name)
    let database = url.map { Database.database(app: app, url: $0) } ?? Database.database(app: app)
    database.isPersistenceEnabled = persistence
    configure?(database)
    database.useEmulator(withHost: emulatorHost.host, port: emulatorHost.port)
    return database
  }
}

/// Base class for the Realtime Database integration tests. It provides the equivalents of the
/// Objective-C integration tests' `FTestBase` and `FTestHelpers`.
class DatabaseTestCase: XCTestCase {
  /// How long the `wait` helpers wait before failing the test.
  static let timeout: TimeInterval = 10

  /// Whether to run the performance tests, which are off by default as in the Objective-C tests.
  /// Set `DATABASE_RUN_PERF_TESTS` in the test environment to run them (with `xcodebuild`, as
  /// `TEST_RUNNER_DATABASE_RUN_PERF_TESTS`).
  static let runPerfTests = ProcessInfo.processInfo.environment["DATABASE_RUN_PERF_TESTS"] != nil

  // MARK: - Databases and references

  private static var sharedDatabases: [String: Database] = [:]

  /// Returns the shared database with the given index. Like the Objective-C tests' repos, shared
  /// databases stay open across tests, so tests should work under random children (see
  /// `randomNode()`) and leave them online.
  static func sharedDatabase(_ index: Int, persistence: Bool = true) -> Database {
    let name = "shared-\(persistence ? "" : "no-")persistence-\(index)"
    if let database = sharedDatabases[name] {
      return database
    }
    let database = DatabaseTestBackend.makeDatabase(appName: name, persistence: persistence)
    sharedDatabases[name] = database
    return database
  }

  /// Returns a new database on a new app that's deleted when the test ends. Use it for tests that
  /// change settings, need a connection of their own, or leave the database offline.
  func makeDatabase(persistence: Bool = false, url: String? = nil,
                    configure: ((Database) -> Void)? = nil) -> Database {
    let name = "test-\(UUID().uuidString)"
    let database = DatabaseTestBackend.makeDatabase(appName: name, url: url,
                                                    persistence: persistence,
                                                    configure: configure)
    addTeardownBlock { [weak self] in
      self?.deleteApp(named: name)
    }
    return database
  }

  /// Deletes the app named `name`, which disposes of its databases, and waits for it to finish.
  func deleteApp(named name: String, file: StaticString = #filePath, line: UInt = #line) {
    guard let app = FirebaseApp.app(name: name) else {
      return
    }
    var deleted = false
    app.delete { _ in
      deleted = true
    }
    waitUntil(file: file, line: line) { deleted }
  }

  /// Returns references to the same new random location in `count` shared databases, so each one
  /// acts as a separate client.
  func randomNodes(_ count: Int, persistence: Bool = true) -> [DatabaseReference] {
    let roots = (0 ..< count).map {
      DatabaseTestCase.sharedDatabase($0, persistence: persistence).reference()
    }
    let key = roots[0].childByAutoId().key!
    return roots.map { $0.child(key) }
  }

  /// Returns a reference to a new random location in a shared database.
  func randomNode(persistence: Bool = true) -> DatabaseReference {
    return randomNodes(1, persistence: persistence)[0]
  }

  /// Returns references to the same new random location from two clients.
  func randomNodePair(persistence: Bool = true) -> (DatabaseReference, DatabaseReference) {
    let refs = randomNodes(2, persistence: persistence)
    return (refs[0], refs[1])
  }

  /// Returns references to the same new random location from three clients.
  func randomNodeTriple(persistence: Bool = true)
    -> (DatabaseReference, DatabaseReference, DatabaseReference) {
    let refs = randomNodes(3, persistence: persistence)
    return (refs[0], refs[1], refs[2])
  }

  // MARK: - Waiting

  /// Runs the main run loop, which delivers the SDK's events, until `predicate` returns true.
  /// Fails the test and returns false if that takes longer than `timeout`.
  @discardableResult
  func waitUntil(timeout: TimeInterval = DatabaseTestCase.timeout,
                 _ message: @autoclosure () -> String = "",
                 file: StaticString = #filePath, line: UInt = #line,
                 _ predicate: () -> Bool) -> Bool {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while !predicate() {
      if Date() > deadline {
        let details = message()
        XCTFail("Timed out" + (details.isEmpty ? "" : ": \(details)"), file: file, line: line)
        return false
      }
      RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
    }
    return true
  }

  /// Returns the first value snapshot of `query`.
  @discardableResult
  func snapshot(of query: DatabaseQuery, file: StaticString = #filePath,
                line: UInt = #line) -> DataSnapshot? {
    var snapshot: DataSnapshot?
    query.observeSingleEvent(of: .value) { snapshot = $0 }
    waitUntil(file: file, line: line) { snapshot != nil }
    return snapshot
  }

  /// Sets `value`, and `priority` if given, at `ref` and waits for the server to respond. Returns
  /// the error the write completed with.
  @discardableResult
  func waitForSet(_ value: Any?, at ref: DatabaseReference, priority: Any? = nil,
                  file: StaticString = #filePath, line: UInt = #line) -> Error? {
    var done = false
    var result: Error?
    let completion: (Error?, DatabaseReference) -> Void = { error, _ in
      result = error
      done = true
    }
    if let priority {
      ref.setValue(value, andPriority: priority, withCompletionBlock: completion)
    } else {
      ref.setValue(value, withCompletionBlock: completion)
    }
    waitUntil(file: file, line: line) { done }
    return result
  }

  /// Updates `values` at `ref` and waits for the server to respond. Returns the error the update
  /// completed with.
  @discardableResult
  func waitForUpdate(_ values: [AnyHashable: Any], at ref: DatabaseReference,
                     file: StaticString = #filePath, line: UInt = #line) -> Error? {
    var done = false
    var result: Error?
    ref.updateChildValues(values) { error, _ in
      result = error
      done = true
    }
    waitUntil(file: file, line: line) { done }
    return result
  }

  /// Waits until `query`'s value is `expected`. Use `nil` or `NSNull()` for no data.
  func waitForValue(of query: DatabaseQuery, toBe expected: Any?,
                    file: StaticString = #filePath, line: UInt = #line) {
    var value: Any?
    let handle = query.observe(.value) { value = $0.value }
    waitUntil("value is \(String(describing: value)), expected \(String(describing: expected))",
              file: file, line: line) { isEqualValue(value, expected) }
    query.removeObserver(withHandle: handle)
  }

  /// Waits until `query`'s value in export format (with priorities) is `expected`.
  func waitForExportValue(of query: DatabaseQuery, toBe expected: Any?,
                          file: StaticString = #filePath, line: UInt = #line) {
    var value: Any?
    let handle = query.observe(.value) { value = $0.valueInExportFormat() }
    waitUntil("value is \(String(describing: value)), expected \(String(describing: expected))",
              file: file, line: line) { isEqualValue(value, expected) }
    query.removeObserver(withHandle: handle)
  }

  /// Waits until the database that `ref` belongs to is connected.
  func waitUntilConnected(_ ref: DatabaseReference, file: StaticString = #filePath,
                          line: UInt = #line) {
    var connected = false
    let connectedRef = ref.root.child(".info/connected")
    let handle = connectedRef.observe(.value) { connected = ($0.value as? Bool) ?? false }
    waitUntil(file: file, line: line) { connected }
    connectedRef.removeObserver(withHandle: handle)
  }

  /// Waits for a round trip to the server, so it has processed everything sent before.
  func waitForRoundTrip(_ ref: DatabaseReference, file: StaticString = #filePath,
                        line: UInt = #line) {
    // Set a priority deep under a location without data, which the server rejects without
    // changing anything.
    var done = false
    ref.root.child("ENTOHTNUHOE/ONTEHNUHTOE").setPriority("blah") { _, _ in done = true }
    waitUntil(file: file, line: line) { done }
  }

  /// Waits until the SDK has done the work already queued and delivered the events it raised.
  func waitForEvents(_ ref: DatabaseReference? = nil, file: StaticString = #filePath,
                     line: UInt = #line) {
    DatabaseTestSupport.workQueue().sync {}
    var done = false
    DispatchQueue.main.async { done = true }
    waitUntil(file: file, line: line) { done }
  }

  // MARK: - Connection

  /// Takes the database that `ref` belongs to offline, after the work already queued. The database
  /// goes back online when the test ends, since tests share databases.
  func goOffline(_ ref: DatabaseReference) {
    let database = ref.database
    database.goOffline()
    addTeardownBlock {
      database.goOnline()
    }
  }

  /// Brings the database that `ref` belongs to back online.
  func goOnline(_ ref: DatabaseReference) {
    ref.database.goOnline()
  }

  // MARK: - Exceptions

  /// Asserts that `block` raises an Objective-C exception, which is how the SDK rejects invalid
  /// arguments, and returns it.
  @discardableResult
  func assertThrowsException(_ message: @autoclosure () -> String = "",
                             file: StaticString = #filePath, line: UInt = #line,
                             _ block: () -> Void) -> NSException? {
    let exception = DatabaseTestSupport.exception(from: block)
    if exception == nil {
      XCTFail("Expected an exception. \(message())", file: file, line: line)
    }
    return exception
  }

  /// Asserts that `block` doesn't raise an Objective-C exception.
  func assertNoException(_ message: @autoclosure () -> String = "",
                         file: StaticString = #filePath, line: UInt = #line,
                         _ block: () -> Void) {
    if let exception = DatabaseTestSupport.exception(from: block) {
      XCTFail("Unexpected exception \(exception.name.rawValue): \(exception.reason ?? ""). " +
        message(), file: file, line: line)
    }
  }
}

/// Compares Realtime Database values the way Foundation does, treating nil as `NSNull`. Values
/// such as `[String: Any]` bridge to their Foundation types.
func isEqualValue(_ lhs: Any?, _ rhs: Any?) -> Bool {
  let left = (lhs ?? NSNull()) as AnyObject
  let right = (rhs ?? NSNull()) as AnyObject
  return left.isEqual(right)
}

/// Asserts that two Realtime Database values are equal. See `isEqualValue(_:_:)`.
func assertEqualValues(_ actual: Any?, _ expected: Any?, _ message: @autoclosure () -> String = "",
                       file: StaticString = #filePath, line: UInt = #line) {
  if !isEqualValue(actual, expected) {
    XCTFail("\(String(describing: actual ?? NSNull())) is not equal to " +
      "\(String(describing: expected ?? NSNull())). \(message())", file: file, line: line)
  }
}
