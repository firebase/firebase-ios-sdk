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

/// Tests of `Database`: getting instances for apps and URLs, references, settings, and purging
/// outstanding writes. Ported from `FIRDatabaseTests.m`.
final class DatabaseTests: DatabaseTestCase {
  /// The error code of writes that `purgeOutstandingWrites()` cancels.
  private static let writeCanceledErrorCode = 3
  private static let altNamespace = "https://foobar.firebaseio.com"

  /// The URL of the emulator, which is also the URL of references in databases connected to it.
  private let databaseURL =
    "http://\(DatabaseTestBackend.emulatorHost.host):\(DatabaseTestBackend.emulatorHost.port)"

  /// A database connected to the emulator, shared across tests.
  private var defaultDatabase: Database {
    return DatabaseTestCase.sharedDatabase(0)
  }

  /// Returns a new app, which is deleted when the test ends. Its options have `databaseURL` and,
  /// if given, `projectID`.
  private func makeApp(databaseURL: String?, projectID: String? = nil) -> FirebaseApp {
    let name = "test-\(UUID().uuidString)"
    let options = DatabaseTestBackend.options()
    options.databaseURL = databaseURL
    if let projectID {
      options.projectID = projectID
    }
    FirebaseApp.configure(name: name, options: options)
    addTeardownBlock { [weak self] in
      self?.deleteApp(named: name)
    }
    return FirebaseApp.app(name: name)!
  }

  /// Calls `Database.database(app:)` with a nil app, which Swift can't pass directly.
  private func databaseForNilApp() {
    _ = (Database.self as AnyObject).perform(#selector(Database.database(app:)), with: nil)
  }

  /// Calls `Database.database(app:url:)` with a nil URL, which Swift can't pass directly.
  private func databaseWithNilURL(app: FirebaseApp) {
    _ = (Database.self as AnyObject).perform(#selector(Database.database(app:url:)), with: app,
                                             with: nil)
  }

  /// The error code of a write's completion.
  private func code(_ error: Error?) -> Int? {
    return (error as NSError?)?.code
  }

  // MARK: - Instances

  func testFIRDatabaseForNilApp() {
    let exception = assertThrowsException { databaseForNilApp() }
    XCTAssertEqual(exception?.name.rawValue, "InvalidFIRApp")
  }

  func testDatabaseForApp() {
    let database = Database.database(app: makeApp(databaseURL: databaseURL))
    XCTAssertEqual(databaseURL, database.reference().url)
  }

  func testDatabaseForAppWithInvalidURLs() {
    let app = makeApp(databaseURL: "not-a-url")
    assertThrowsException { _ = Database.database(app: app) }
    let appWithPath = makeApp(databaseURL: "http://x.example.com/paths/are/bad")
    assertThrowsException { _ = Database.database(app: appWithPath) }
  }

  func testDatabaseForAppWithURL() {
    let app = makeApp(databaseURL: DatabaseTests.altNamespace)
    let database = Database.database(app: app, url: "http://foo.bar.com")
    XCTAssertEqual("https://foo.bar.com", database.reference().url)
  }

  func testDatabaseForAppWithURLAndPort() {
    let app = makeApp(databaseURL: DatabaseTests.altNamespace)
    let database = Database.database(app: app, url: "http://foo.bar.com:80")
    XCTAssertEqual("http://foo.bar.com:80", database.reference().url)
  }

  func testDatabaseForAppWithHttpsURL() {
    let app = makeApp(databaseURL: DatabaseTests.altNamespace)
    let database = Database.database(app: app, url: "https://foo.bar.com")
    XCTAssertEqual("https://foo.bar.com", database.reference().url)
  }

  func testDatabaseForAppWithProjectId() {
    let app = makeApp(databaseURL: nil, projectID: "fake-project-id")
    let database = Database.database(app: app)
    XCTAssertEqual("https://fake-project-id-default-rtdb.firebaseio.com", database.reference().url)
  }

  func testDifferentInstanceForAppWithURL() {
    let app = makeApp(databaseURL: DatabaseTests.altNamespace)
    let database1 = Database.database(app: app, url: "https://foo1.bar.com")
    let database2 = Database.database(app: app, url: "https://foo1.bar.com/")
    let database3 = Database.database(app: app, url: "https://foo2.bar.com")
    XCTAssertTrue(database1 === database2)
    XCTAssertFalse(database1 === database3)
  }

  func testDatabaseForAppWithInvalidCustomURLs() {
    let app = makeApp(databaseURL: DatabaseTests.altNamespace)
    assertThrowsException { databaseWithNilURL(app: app) }
    assertThrowsException { _ = Database.database(app: app, url: "not-a-url") }
    assertThrowsException {
      _ = Database.database(app: app, url: "http://x.fblocal.com:9000/paths/are/bad")
    }
  }

  func testDeleteDatabase() {
    // Set up a custom FirebaseApp with a custom database based on it.
    let options = DatabaseTestBackend.options()
    let customAppName = "MyCustomApp-\(UUID().uuidString)"
    FirebaseApp.configure(name: customAppName, options: options)
    let customApp = FirebaseApp.app(name: customAppName)!
    let customDatabase = Database.database(app: customApp)
    XCTAssertNotNil(customDatabase)

    // Delete the custom app and wait for it to be done.
    let customAppDeletedExpectation =
      expectation(description: "Deleting the custom app should be successful.")
    customApp.delete { _ in
      // The app shouldn't exist anymore, ensure that the databaseForApp throws.
      self.assertThrowsException {
        _ = (Database.self as AnyObject).perform(#selector(Database.database(app:)),
                                                 with: FirebaseApp.app(name: customAppName))
      }

      customAppDeletedExpectation.fulfill()
    }

    // Wait for the custom app to be deleted.
    wait(for: [customAppDeletedExpectation], timeout: DatabaseTestCase.timeout)

    // Configure the app again, then grab a reference to the database. Assert it's different.
    FirebaseApp.configure(name: customAppName, options: options)
    addTeardownBlock { [weak self] in
      self?.deleteApp(named: customAppName)
    }
    let secondCustomApp = FirebaseApp.app(name: customAppName)!
    let secondCustomDatabase = Database.database(app: secondCustomApp)
    XCTAssertNotNil(secondCustomDatabase)
    XCTAssertNotEqual(customDatabase, secondCustomDatabase)
  }

  // MARK: - References

  func testReferenceWithPath() {
    let db = defaultDatabase
    let expectedURL = "\(databaseURL)/foo"
    XCTAssertEqual(expectedURL, db.reference(withPath: "foo").url)
  }

  func testReferenceFromURLWithEmptyPath() {
    let ref = defaultDatabase.reference(fromURL: databaseURL)
    XCTAssertEqual(databaseURL, ref.url)
  }

  func testReferenceFromURLWithPath() {
    let url = "\(databaseURL)/foo/bar"
    let ref = defaultDatabase.reference(fromURL: url)
    XCTAssertEqual(url, ref.url)
  }

  func testReferenceFromURLWithWrongURL() {
    let url = "https://foobar.firebaseio.com/foo/bar"
    let db = defaultDatabase
    assertThrowsException { _ = db.reference(fromURL: url) }
  }

  func testReferenceEqualityForFIRDatabase() {
    let db1 = makeDatabase()
    let db2 = makeDatabase()
    let altDb = makeDatabase()
    let wrongHostDb = Database.database(app: makeApp(databaseURL: "http://tests.example.com"))

    let testRef1 = db1.reference()
    let testRef2 = db1.reference(withPath: "foo")
    let testRef3 = altDb.reference()
    let testRef4 = wrongHostDb.reference()
    let testRef5 = db2.reference()
    let testRef6 = db2.reference()

    // Referential equality
    XCTAssertTrue(testRef1.database === testRef2.database)
    XCTAssertFalse(testRef1.database === testRef3.database)
    XCTAssertFalse(testRef1.database === testRef4.database)
    XCTAssertFalse(testRef1.database === testRef5.database)
    XCTAssertFalse(testRef1.database === testRef6.database)

    // References from the same Database have identical .database references.
    XCTAssertTrue(testRef5.database === testRef6.database)

    db1.goOffline()
    db2.goOffline()
    altDb.goOffline()
    wrongHostDb.goOffline()
  }

  // MARK: - Purging outstanding writes

  // The Objective-C tests inject a mock storage engine and check how many writes it holds. These
  // tests use the real storage engine and check what it holds by restarting the app: persisted
  // writes are restored, and with the app online, they're sent to the server.

  func testPurgeWritesPurgesAllWrites() {
    let device = TestDevice(self, online: false)

    var keys: [String] = []
    device.run { ref in
      for index in 1 ... 4 {
        let child = ref.childByAutoId()
        keys.append(child.key!)
        child.setValue("test-value-\(index)")
      }
    }
    waitForEvents()

    // All four writes are persisted: they're restored after a restart.
    device.restart(online: false)
    device.run { ref in
      for (index, key) in keys.enumerated() {
        waitForValue(of: ref.child(key), toBe: "test-value-\(index + 1)")
      }

      ref.database.purgeOutstandingWrites()
    }
    waitForEvents()

    // No writes are persisted: none is restored after a restart, or sent to the server.
    device.restart(online: true)
    device.waitForIdle()
    device.run { ref in
      waitForValue(of: ref, toBe: nil)
    }
  }

  func testPurgeWritesAreCanceledInOrder() {
    let device = TestDevice(self, online: false)

    var order: [String] = []
    device.run { ref in
      for index in 1 ... 4 {
        ref.childByAutoId().setValue("test-value-\(index)") { error, _ in
          XCTAssertEqual(self.code(error), DatabaseTests.writeCanceledErrorCode)
          order.append("\(index)")
        }
      }
    }
    waitForEvents()
    XCTAssertEqual(order, [])

    device.run { ref in
      ref.database.purgeOutstandingWrites()
    }
    waitForEvents()
    XCTAssertEqual(order, ["1", "2", "3", "4"])

    // No writes are persisted: none is restored after a restart, or sent to the server.
    device.restart(online: true)
    device.waitForIdle()
    device.run { ref in
      waitForValue(of: ref, toBe: nil)
    }
  }

  func testPurgeWritesCancelsOnDisconnects() {
    let ref = makeDatabase(persistence: true).reference()
    let database = ref.database

    database.goOffline()

    var events: [String] = []

    ref.childByAutoId().onDisconnectSetValue("test-value-1") { error, _ in
      XCTAssertEqual(self.code(error), DatabaseTests.writeCanceledErrorCode)
      events.append("1")
    }

    ref.childByAutoId().onDisconnectSetValue("test-value-2") { error, _ in
      XCTAssertEqual(self.code(error), DatabaseTests.writeCanceledErrorCode)
      events.append("2")
    }

    waitForEvents(ref)

    database.purgeOutstandingWrites()

    waitForEvents(ref)

    XCTAssertEqual(events, ["1", "2"])
  }

  func testPurgeWritesReraisesEvents() {
    let ref = makeDatabase(persistence: true).reference().childByAutoId()
    let database = ref.database

    XCTAssertNil(waitForSet(["foo": "foo-value", "bar": ["qux": "qux-value"]], at: ref))

    var fooValues: [Any] = []
    var barQuuValues: [Any] = []
    var barQuxValues: [Any] = []
    var cancelOrder: [String] = []

    ref.child("foo").observe(.value) { snapshot in
      fooValues.append(snapshot.value ?? NSNull())
    }
    ref.child("bar/quu").observe(.value) { snapshot in
      barQuuValues.append(snapshot.value ?? NSNull())
    }
    ref.child("bar/qux").observe(.value) { snapshot in
      barQuxValues.append(snapshot.value ?? NSNull())
    }

    database.goOffline()

    ref.child("foo").setValue("new-foo-value") { error, _ in
      XCTAssertEqual(self.code(error), DatabaseTests.writeCanceledErrorCode)
      // This should be after we raised events.
      assertEqualValues(fooValues.last, "foo-value")
      cancelOrder.append("foo-1")
    }

    ref.child("bar").updateChildValues(["quu": "quu-value", "qux": "new-qux-value"]) { error, _ in
      XCTAssertEqual(self.code(error), DatabaseTests.writeCanceledErrorCode)
      // This should be after we raised events.
      assertEqualValues(barQuxValues.last, "qux-value")
      assertEqualValues(barQuuValues.last, NSNull())
      cancelOrder.append("bar")
    }

    ref.child("foo").setValue("newest-foo-value") { error, _ in
      XCTAssertEqual(self.code(error), DatabaseTests.writeCanceledErrorCode)
      // This should be after we raised events.
      assertEqualValues(fooValues.last, "foo-value")
      cancelOrder.append("foo-2")
    }

    database.purgeOutstandingWrites()

    waitForEvents(ref)

    let expectedFooValues = ["foo-value", "new-foo-value", "newest-foo-value", "foo-value"]
    let expectedBarQuuValues: [Any] = [NSNull(), "quu-value", NSNull()]
    let expectedBarQuxValues = ["qux-value", "new-qux-value", "qux-value"]

    XCTAssertEqual(cancelOrder, ["foo-1", "bar", "foo-2"])
    assertEqualValues(fooValues, expectedFooValues)
    assertEqualValues(barQuuValues, expectedBarQuuValues)
    assertEqualValues(barQuxValues, expectedBarQuxValues)

    database.goOnline()
    // Make sure we're back online and reconnected again.
    waitForRoundTrip(ref)

    // No events should be reraised.
    XCTAssertEqual(cancelOrder, ["foo-1", "bar", "foo-2"])
    assertEqualValues(fooValues, expectedFooValues)
    assertEqualValues(barQuuValues, expectedBarQuuValues)
    assertEqualValues(barQuxValues, expectedBarQuxValues)
  }

  func testPurgeWritesCancelsTransactions() {
    let ref = makeDatabase(persistence: true).reference().childByAutoId()
    let database = ref.database

    var events: [String] = []

    ref.observe(.value) { snapshot in
      events.append("value-\(String(describing: snapshot.value ?? NSNull()))")
    }

    // Make sure the first value event is fired.
    waitForRoundTrip(ref)

    database.goOffline()

    ref.runTransactionBlock({ currentData in
      currentData.value = "1"
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, _, _ in
      XCTAssertEqual(self.code(error), DatabaseTests.writeCanceledErrorCode)
      events.append("cancel-1")
    })

    ref.runTransactionBlock({ currentData in
      currentData.value = "2"
      return TransactionResult.success(withValue: currentData)
    }, andCompletionBlock: { error, _, _ in
      XCTAssertEqual(self.code(error), DatabaseTests.writeCanceledErrorCode)
      events.append("cancel-2")
    })

    database.purgeOutstandingWrites()

    waitForEvents(ref)

    // The order should really be cancel-1 then cancel-2, but meh, too difficult to implement
    // currently...
    XCTAssertEqual(events,
                   ["value-<null>", "value-1", "value-2", "value-<null>", "cancel-2", "cancel-1"])
  }

  // MARK: - Settings

  func testPersistenceEnabled() {
    let database = makeDatabase()
    database.isPersistenceEnabled = true
    XCTAssertTrue(database.isPersistenceEnabled)

    // Just do a dummy observe that should get null added to the persistent cache.
    let ref = database.reference().childByAutoId()
    waitForValue(of: ref, toBe: nil)

    // Now go offline and since null is cached offline, our observer should still complete.
    database.goOffline()
    waitForValue(of: ref, toBe: nil)
  }

  func testPersistenceCacheSizeBytes() {
    let database = makeDatabase()
    database.isPersistenceEnabled = true

    let oneMegabyte: UInt = 1 * 1024 * 1024

    assertThrowsException("Cache must be at least 1 MB.") {
      database.persistenceCacheSizeBytes = 1
    }
    assertThrowsException("Cache must be less than 100 MB.") {
      database.persistenceCacheSizeBytes = 101 * oneMegabyte
    }
    database.persistenceCacheSizeBytes = 2 * oneMegabyte
    XCTAssertEqual(2 * oneMegabyte, database.persistenceCacheSizeBytes)

    _ = database.reference() // Initialize database.

    assertThrowsException("Persistence can't be changed after initialization.") {
      database.persistenceCacheSizeBytes = 3 * oneMegabyte
    }
    XCTAssertEqual(2 * oneMegabyte, database.persistenceCacheSizeBytes)
  }

  func testCallbackQueue() {
    let database = makeDatabase()
    let callbackQueue = DispatchQueue(label: "testCallbackQueue")
    database.callbackQueue = callbackQueue
    XCTAssertTrue(callbackQueue === database.callbackQueue)

    var done = false
    database.reference().childByAutoId().observeSingleEvent(of: .value) { _ in
      dispatchPrecondition(condition: .onQueue(callbackQueue))
      DispatchQueue.main.async {
        done = true
      }
    }
    waitUntil { done }
    database.goOffline()
  }

  func testSetEmulatorSettingsCreatesEmulatedReferences() {
    let database = Database.database(app: makeApp(databaseURL: databaseURL))

    database.useEmulator(withHost: "localhost", port: 1111)
    let concatenatedHost = "localhost:1111"

    let reference = database.reference()

    let referenceURLString = reference.url

    XCTAssertTrue(referenceURLString.contains(concatenatedHost))
  }

  func testSetEmulatorSettingsThrowsAfterRepoInit() {
    let database = makeDatabase()

    _ = database.reference() // Initialize the database's repo.

    // The emulator can't be set after initialization of the database's repo.
    assertThrowsException { database.useEmulator(withHost: "a", port: 1) }
  }

  func testEmulatedDatabaseValidatesOnlyNonCustomURLs() {
    // Set a non-custom databaseURL.
    let databaseURL = "https://test.example.com"
    var database = Database.database(app: makeApp(databaseURL: databaseURL))

    // The reference should be retrievable without an exception being raised.
    var referenceURLString = databaseURL + "/path"
    var reference: DatabaseReference?
    assertNoException { reference = database.reference(fromURL: referenceURLString) }
    XCTAssertNotNil(reference)

    database = Database.database(app: makeApp(databaseURL: databaseURL))
    database.useEmulator(withHost: "localhost", port: 1111)

    // Expect a production URL to create a valid (emulated) reference.
    reference = nil
    assertNoException { reference = database.reference(fromURL: referenceURLString) }
    XCTAssertNotNil(reference)
    XCTAssertTrue(reference?.url.contains("localhost:1111") ?? false)

    // Test an emulated URL.
    referenceURLString = "http://localhost:1111/path"
    reference = nil
    assertNoException { reference = database.reference(fromURL: referenceURLString) }
    XCTAssertNotNil(reference)
    XCTAssertTrue(reference?.url.contains("localhost:1111") ?? false)

    // Test that a non-custom URL with a different host throws an exception.
    referenceURLString = "https://test.firebaseio.com/path"
    assertThrowsException { _ = database.reference(fromURL: referenceURLString) }
  }
}
