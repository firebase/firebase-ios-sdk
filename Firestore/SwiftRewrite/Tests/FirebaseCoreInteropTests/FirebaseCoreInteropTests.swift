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

import FirebaseAppCheckInterop
import FirebaseAuthInterop
import FirebaseCore
import FirebaseCoreExtension
@testable import FirebaseFirestore
import Foundation
import Network
import ObjectiveC
import XCTest

private struct InteropUncheckedBox<T>: @unchecked Sendable {
  let value: T
}

private final class LockedValues<T>: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [T] = []

  func append(_ item: T) {
    lock.lock()
    items.append(item)
    lock.unlock()
  }

  func snapshot() -> [T] {
    lock.lock()
    defer { lock.unlock() }
    return items
  }
}

/// Controllable `AuthInterop` test double supporting custom per-call `getToken` hooks.
private final class ControllableAuthInterop: NSObject, AuthInterop, @unchecked Sendable {
  typealias TokenHandler = @Sendable (_ callIndex: Int, _ forceRefresh: Bool) -> (
    String?,
    (any Error)?
  )

  private let lock = NSLock()
  private var uid: String?
  private var callCount: Int = 0
  private var handler: TokenHandler

  init(uid: String?, handler: @escaping TokenHandler) {
    self.uid = uid
    self.handler = handler
    super.init()
  }

  func setUID(_ nextUID: String?) {
    lock.lock()
    uid = nextUID
    lock.unlock()
  }

  func getToken(forcingRefresh forceRefresh: Bool,
                completion: @escaping (String?, (any Error)?) -> Void) {
    let (idx, currentHandler): (Int, TokenHandler) = {
      lock.lock()
      defer { lock.unlock() }
      let i = callCount
      callCount += 1
      return (i, handler)
    }()
    let (tok, err) = currentHandler(idx, forceRefresh)
    completion(tok, err)
  }

  func getUserID() -> String? {
    lock.lock()
    defer { lock.unlock() }
    return uid
  }
}

private final class InteropAppCheckTokenResult: NSObject, FIRAppCheckTokenResultInterop {
  let token: String
  let error: (any Error)?

  init(token: String, error: (any Error)? = nil) {
    self.token = token
    self.error = error
    super.init()
  }
}

/// `AppCheckInterop` test double that records whether `tokenDidChangeNotificationName()` is
/// observed.
private final class ObservingMockAppCheckInterop: NSObject, AppCheckInterop, @unchecked Sendable {
  private let lock = NSLock()
  private var tokenValue: String
  private var notificationNameQueryCount = 0
  private let notificationName: String

  init(token: String, notificationName: String = "FIRAppCheckAppCheckTokenDidChangeNotification") {
    tokenValue = token
    self.notificationName = notificationName
    super.init()
  }

  var tokenDidChangeNameQueryCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return notificationNameQueryCount
  }

  func getToken(forcingRefresh: Bool, completion: @escaping AppCheckTokenHandlerInterop) {
    let tok: String = {
      lock.lock()
      defer { lock.unlock() }
      return tokenValue
    }()
    completion(InteropAppCheckTokenResult(token: tok))
  }

  func tokenDidChangeNotificationName() -> String {
    lock.lock()
    notificationNameQueryCount += 1
    lock.unlock()
    return notificationName
  }

  func notificationTokenKey() -> String { "FIRAppCheckTokenNotificationKey" }
  func notificationAppNameKey() -> String { "FIRAppCheckAppNameNotificationKey" }
}

/// `AppCheckInterop` test double that records every `forcingRefresh` argument passed to `getToken`.
private final class RecordingAppCheckInterop: NSObject, AppCheckInterop, @unchecked Sendable {
  private let lock = NSLock()
  private var tokenValue: String
  private var forceRefreshFlags: [Bool] = []
  private let notificationName: String

  init(token: String, notificationName: String) {
    tokenValue = token
    self.notificationName = notificationName
    super.init()
  }

  func recordedForceRefreshFlags() -> [Bool] {
    lock.lock()
    defer { lock.unlock() }
    return forceRefreshFlags
  }

  func getToken(forcingRefresh: Bool, completion: @escaping AppCheckTokenHandlerInterop) {
    let tok: String = {
      lock.lock()
      defer { lock.unlock() }
      forceRefreshFlags.append(forcingRefresh)
      return tokenValue
    }()
    completion(InteropAppCheckTokenResult(token: tok))
  }

  func tokenDidChangeNotificationName() -> String { notificationName }
  func notificationTokenKey() -> String { "FIRAppCheckTokenNotificationKey" }
  func notificationAppNameKey() -> String { "FIRAppCheckAppNameNotificationKey" }
}

/// `AuthInterop` test double whose first `getToken` call suspends until explicitly resumed.
private final class SuspendingAuthInterop: NSObject, AuthInterop, @unchecked Sendable {
  private let lock = NSLock()
  private let uid: String?
  private var callCount = 0
  private var firstCallStarted = false
  private var startWaiter: CheckedContinuation<Void, Never>?
  private var pendingCompletion: ((String?, (any Error)?) -> Void)?

  init(uid: String?) {
    self.uid = uid
    super.init()
  }

  var totalCalls: Int {
    lock.lock()
    defer { lock.unlock() }
    return callCount
  }

  private func registerStartWaiter(_ cont: CheckedContinuation<Void, Never>) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if firstCallStarted {
      return true
    }
    startWaiter = cont
    return false
  }

  func waitForFirstCall() async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      if registerStartWaiter(cont) {
        cont.resume()
      }
    }
  }

  func resumeFirstCall(token: String?, error: (any Error)?) {
    let completion: ((String?, (any Error)?) -> Void)? = {
      lock.lock()
      defer { lock.unlock() }
      let cb = pendingCompletion
      pendingCompletion = nil
      return cb
    }()
    completion?(token, error)
  }

  func getToken(forcingRefresh forceRefresh: Bool,
                completion: @escaping (String?, (any Error)?) -> Void) {
    let (index, waiter): (Int, CheckedContinuation<Void, Never>?) = {
      lock.lock()
      defer { lock.unlock() }
      let idx = callCount
      callCount += 1
      if idx == 0 {
        pendingCompletion = completion
        firstCallStarted = true
        let w = startWaiter
        startWaiter = nil
        return (idx, w)
      }
      return (idx, nil)
    }()
    waiter?.resume()
    if index == 0 {
      return
    }
    // Complete any unexpected retry immediately so unfixed code cannot hang.
    completion("unexpected-retry-token-\(index)", nil)
  }

  func getUserID() -> String? {
    uid
  }
}

/// Minimal in-process `AuthInterop` test double to verify
/// `FIRAuthStateDidChangeInternalNotification`
/// and initial `getUserID()` isolation without depending on full `FirebaseAuth`.
private final class MockAuthInterop: NSObject, AuthInterop, @unchecked Sendable {
  private let lock = NSLock()
  private var uid: String?
  private var tokenValue: String?

  init(uid: String?, token: String?) {
    self.uid = uid
    tokenValue = token
    super.init()
  }

  func setUser(uid: String?, token: String?) {
    lock.lock()
    self.uid = uid
    tokenValue = token
    lock.unlock()
  }

  func getToken(forcingRefresh forceRefresh: Bool,
                completion: @escaping (String?, (any Error)?) -> Void) {
    let tok: String? = {
      lock.lock()
      defer { lock.unlock() }
      return tokenValue
    }()
    completion(tok, nil)
  }

  func getUserID() -> String? {
    lock.lock()
    defer { lock.unlock() }
    return uid
  }
}

/// Verifies `FirebaseCore` + `FirebaseAuthInterop` + Phase R1 acceptance criteria when
/// `firebase-ios-sdk` is built with `FIREBASE_SWIFT_FIRESTORE=1`.
final class FirebaseCoreInteropTests: XCTestCase {
  private func makeOptions(projectID: String) -> FirebaseOptions {
    let options = FirebaseOptions(
      googleAppID: "1:123456789012:ios:1234567890abcdef",
      gcmSenderID: "123456789012"
    )
    options.projectID = projectID
    options.apiKey = "fake-api-key"
    return options
  }

  private func deleteApp(_ app: FirebaseApp) async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      app.delete { _ in cont.resume() }
    }
  }

  private func installCachedComponent(_ instance: AnyObject,
                                      for proto: Protocol,
                                      in container: NSObject) throws {
    objc_sync_enter(container)
    defer { objc_sync_exit(container) }
    let cachedInstances = try XCTUnwrap(
      container.value(forKey: "cachedInstances") as? NSMutableDictionary,
      "FIRComponentContainer must expose mutable cachedInstances for interop testing"
    )
    cachedInstances[NSStringFromProtocol(proto)] = instance
  }

  func testFirebaseAppConfigureAndFirestoreInstanceCaching() async throws {
    let appName = "swift-fs-core-\(UUID().uuidString.prefix(8).lowercased())"
    let projectID = "demo-core-\(UUID().uuidString.prefix(8).lowercased())"
    FirebaseApp.configure(name: appName, options: makeOptions(projectID: projectID))
    let app = try XCTUnwrap(FirebaseApp.app(name: appName))
    defer {
      app.delete { _ in }
    }

    let fs1 = Firestore.firestore(app: app)
    let fs2 = Firestore.firestore(app: app, database: "(default)")
    let fsOther = Firestore.firestore(app: app, database: "analytics")

    XCTAssertTrue(fs1 === fs2, "Same (app, database) must return cached Firestore instance")
    XCTAssertFalse(
      fs1 === fsOther,
      "Different database IDs must return distinct Firestore instances"
    )
    XCTAssertEqual(fs1.databaseID.projectID, projectID)
    XCTAssertEqual(fs1.databaseID.databaseID, "(default)")
    XCTAssertEqual(fsOther.databaseID.databaseID, "analytics")
  }

  func testP2_45_FirebaseAppEmulatorRoundTrip() async throws {
    guard let raw = ProcessInfo.processInfo.environment["FIRESTORE_EMULATOR_HOST"],
          !raw.isEmpty else {
      throw XCTSkip(
        "FIRESTORE_EMULATOR_HOST is not set; skipping FirebaseApp emulator round-trip test."
      )
    }
    let appName = "swift-fs-emu-\(UUID().uuidString.prefix(8).lowercased())"
    let projectID = "demo-emu-\(UUID().uuidString.prefix(8).lowercased())"
    FirebaseApp.configure(name: appName, options: makeOptions(projectID: projectID))
    let app = try XCTUnwrap(FirebaseApp.app(name: appName))
    defer {
      app.delete { _ in }
    }

    let fs1 = Firestore.firestore(app: app)
    let parts = raw.split(separator: ":")
    let host = String(parts[0])
    let port = parts.count == 2 ? (Int(parts[1]) ?? 8088) : 8088
    let settings = FirestoreSettings()
    settings.isPersistenceEnabled = false
    fs1.settings = settings
    fs1.useEmulator(withHost: host, port: port)

    let doc = fs1.collection("core_interop").document("d1")
    try await doc.setData(["via": "FirebaseApp", "ok": true])
    let snap = try await doc.getDocument(source: .server)
    XCTAssertTrue(snap.exists)
    XCTAssertEqual(snap["via"] as? String, "FirebaseApp")
    XCTAssertEqual(snap["ok"] as? Bool, true)
    try await fs1.terminate()
  }

  // MARK: - R1.8: Swift `FirestoreErrorCode` runtime catching (all 3 idioms)

  func testR1_SwiftErrorCodeCatchSwitchAndCastMatching() {
    let rawError: Error = FirestoreErrorCode.permissionDenied.makeNSError(description: "denied")

    var catchEnumCase = false
    do {
      throw rawError
    } catch FirestoreErrorCode.permissionDenied {
      catchEnumCase = true
    } catch {}

    var switchEnumCase = false
    switch rawError {
    case FirestoreErrorCode.permissionDenied:
      switchEnumCase = true
    default:
      break
    }

    var catchAsFirestoreErrorCode = false
    do {
      throw rawError
    } catch let e as FirestoreErrorCode {
      catchAsFirestoreErrorCode = (e.code == .permissionDenied)
    } catch {}

    XCTAssertTrue(catchEnumCase, "catch FirestoreErrorCode.permissionDenied must match")
    XCTAssertTrue(switchEnumCase, "switch case FirestoreErrorCode.permissionDenied must match")
    XCTAssertTrue(catchAsFirestoreErrorCode, "catch let e as FirestoreErrorCode must match")
  }

  // MARK: - R1.4: FirebaseApp.delete() deallocates Firestore & reconfigure creates fresh instance

  func testR1_FirebaseAppDeleteDeallocatesFirestoreAndFreshReconfigure() async throws {
    let appName = "swift-fs-del-\(UUID().uuidString.prefix(8).lowercased())"
    let projectID = "demo-del-\(UUID().uuidString.prefix(8).lowercased())"
    FirebaseApp.configure(name: appName, options: makeOptions(projectID: projectID))

    weak var weakDB: Firestore?
    do {
      let app = try XCTUnwrap(FirebaseApp.app(name: appName))
      var db: Firestore? = Firestore.firestore(app: app)
      let s = FirestoreSettings()
      s.isPersistenceEnabled = false
      db?.settings = s
      weakDB = db
      // Start engine so delete exercises full engine shutdown too.
      try await db?.disableNetwork()
      db = nil
      await deleteApp(app)
    }
    // Give ARC / async teardown a brief moment to settle.
    for _ in 0 ..< 20 where weakDB != nil {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertNil(weakDB, "Firestore instance must deallocate when FirebaseApp.delete() runs")

    FirebaseApp.configure(name: appName, options: makeOptions(projectID: projectID))
    let app2 = try XCTUnwrap(FirebaseApp.app(name: appName))
    let db2 = Firestore.firestore(app: app2)
    // A fresh unstarted instance must not be terminated and must allow mutating settings.
    XCTAssertFalse(
      db2.isTerminated,
      "Reconfigured app must return a fresh unterminated Firestore instance"
    )
    let freshSettings = FirestoreSettings()
    freshSettings.isPersistenceEnabled = false
    db2.settings = freshSettings
    await deleteApp(app2)
  }

  // MARK: - R1.3: Auth state change prevents cross-user cache/pending-write leak

  func testR1_AuthUserSwitchIsolatesCacheAndPendingWrites() async throws {
    let appName = "swift-fs-auth-\(UUID().uuidString.prefix(8).lowercased())"
    let projectID = "demo-auth-\(UUID().uuidString.prefix(8).lowercased())"
    FirebaseApp.configure(name: appName, options: makeOptions(projectID: projectID))
    let app = try XCTUnwrap(FirebaseApp.app(name: appName))
    let mockAuth = MockAuthInterop(uid: "alice", token: "alice-token")

    // Wire mock AuthInterop directly via FirebaseAuthTokenAdapter on a Firestore instance.
    let authAdapter = FirebaseAuthTokenAdapter(app: app, auth: mockAuth)
    let settings = FirestoreSettings()
    settings.isPersistenceEnabled = false
    let db = Firestore(
      projectID: projectID,
      databaseID: "(default)",
      persistenceKey: app.name,
      initialUser: authAdapter.initialUser,
      settings: settings,
      authProvider: authAdapter
    )
    authAdapter.setChangeHandler { [weak db] nextUser in
      db?.handleAuthUserChange(nextUser)
    }
    db._detachExternalObservers = { [weak authAdapter] in
      authAdapter?.stopObserving()
    }

    try await db.disableNetwork()
    let secretDoc = db.collection("secrets").document("alice_note")
    secretDoc.setData(["owner": "alice", "secret": "42"], completion: nil)

    let aliceSnap = try await secretDoc.getDocument(source: .cache)
    XCTAssertTrue(aliceSnap.exists)
    XCTAssertEqual(aliceSnap["owner"] as? String, "alice")
    XCTAssertTrue(aliceSnap.metadata.hasPendingWrites)

    // Switch user to Bob via FIRAuthStateDidChangeInternalNotification
    mockAuth.setUser(uid: "bob", token: "bob-token")
    NotificationCenter.default.post(
      name: Notification.Name("FIRAuthStateDidChangeInternalNotification"),
      object: nil,
      userInfo: [
        "FIRAuthStateDidChangeInternalNotificationAppKey": app,
        "FIRAuthStateDidChangeInternalNotificationUIDKey": "bob",
      ]
    )

    // Bob MUST NOT see Alice's offline pending document in cache!
    do {
      let bobSnap = try await secretDoc.getDocument(source: .cache)
      XCTAssertFalse(bobSnap.exists, "Bob must never observe Alice's offline write")
    } catch FirestoreErrorCode.unavailable {
      // Cache miss (`unavailable`) is expected when Bob has no document or overlay.
    }

    try await db.terminate()
    await deleteApp(app)
  }

  // MARK: - R1.5: Default persistence uses Path 3A `Application Support/.../sqlite_beta/main.sqlite3`

  func testR1_DefaultPersistenceUsesPath3AAndExcludesFromBackup() async throws {
    let appName = "swift-fs-path3a-\(UUID().uuidString.prefix(8).lowercased())"
    let projectID = "demo-path3a-\(UUID().uuidString.prefix(8).lowercased())"
    FirebaseApp.configure(name: appName, options: makeOptions(projectID: projectID))
    let app = try XCTUnwrap(FirebaseApp.app(name: appName))

    let db = Firestore.firestore(app: app)
    try await db.disableNetwork()
    let doc = db.collection("items").document("i1")
    doc.setData(["v": 1], completion: nil)
    let snap = try await doc.getDocument(source: .cache)
    XCTAssertTrue(snap.exists)

    let appSupport = try XCTUnwrap(
      FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    )
    let betaDir = appSupport
      .appendingPathComponent("firestore", isDirectory: true)
      .appendingPathComponent(appName, isDirectory: true)
      .appendingPathComponent(projectID, isDirectory: true)
      .appendingPathComponent("(default)", isDirectory: true)
      .appendingPathComponent("sqlite_beta", isDirectory: true)
    let sqliteFile = betaDir.appendingPathComponent("main.sqlite3")

    XCTAssertTrue(
      FileManager.default.fileExists(atPath: sqliteFile.path),
      "Expected Path 3A SQLite file at \(sqliteFile.path)"
    )
    XCTAssertFalse(
      sqliteFile.path.hasPrefix(FileManager.default.temporaryDirectory.path),
      "Default SQLite persistence must not live in temporaryDirectory"
    )
    let dirVals = try betaDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
    XCTAssertEqual(dirVals.isExcludedFromBackup, true)

    try await db.terminate()
    await deleteApp(app)
    try? FileManager.default.removeItem(
      at: appSupport.appendingPathComponent("firestore/\(appName)", isDirectory: true)
    )
  }

  // MARK: - R1.2: FirestoreSettings.dispatchQueue routes all callbacks

  func testR1_SettingsDispatchQueueDeliversCallbacksOnConfiguredQueue() async throws {
    let customQueue = DispatchQueue(label: "com.example.firestore.custom.r12")
    let settings = FirestoreSettings()
    settings.isPersistenceEnabled = false
    settings.dispatchQueue = customQueue

    let db = Firestore(projectID: "demo-r12", settings: settings)
    try await db.disableNetwork()

    let expWrite = expectation(description: "cache write callback")
    let expRead = expectation(description: "cache read callback")
    let expListen = expectation(description: "listener callback")

    let doc = db.collection("qtest").document("d1")
    doc.setData(["k": "v"], completion: nil)
    doc.getDocument(source: .cache) { snap, err in
      dispatchPrecondition(condition: .onQueue(customQueue))
      XCTAssertNil(err)
      XCTAssertEqual(snap?["k"] as? String, "v")
      expRead.fulfill()
    }
    let reg = doc.addSnapshotListener { snap, err in
      dispatchPrecondition(condition: .onQueue(customQueue))
      XCTAssertNil(err)
      if snap?["k"] as? String == "v" {
        expListen.fulfill()
      }
    }
    db.disableNetwork { err in
      dispatchPrecondition(condition: .onQueue(customQueue))
      XCTAssertNil(err)
      expWrite.fulfill()
    }

    await fulfillment(of: [expWrite, expRead, expListen], timeout: 5.0)
    reg.remove()
    try await db.terminate()
  }

  // MARK: - R1.1: SerialTaskQueue does not freeze cache/writes/listeners during stalled .server read

  func testR1_SerialTaskQueueDoesNotFreezeCacheOnStalledServerRead() async throws {
    // Open a local blackhole TCP listener that accepts connections and never sends any bytes.
    let listener = try NWListener(using: .tcp, on: .any)
    let acceptedLock = NSLock()
    nonisolated(unsafe) var heldConnections: [NWConnection] = []
    let readySem = DispatchSemaphore(value: 0)
    listener.stateUpdateHandler = { state in
      if case .ready = state { readySem.signal() }
    }
    listener.newConnectionHandler = { conn in
      acceptedLock.lock()
      heldConnections.append(conn)
      acceptedLock.unlock()
      conn.start(queue: .global(qos: .utility))
    }
    listener.start(queue: .global(qos: .utility))
    let cleanup: @Sendable () -> Void = {
      listener.cancel()
      acceptedLock.lock()
      let conns = heldConnections
      heldConnections.removeAll()
      acceptedLock.unlock()
      for c in conns {
        c.cancel()
      }
    }
    defer { cleanup() }
    XCTAssertEqual(readySem.wait(timeout: .now() + 3.0), .success)
    let port = try XCTUnwrap(listener.port?.rawValue)

    let settings = FirestoreSettings()
    settings.isPersistenceEnabled = false
    settings.host = "127.0.0.1:\(port)"
    settings.isSSLEnabled = false
    let db = Firestore(projectID: "demo-hol", settings: settings)

    // Pre-populate a cached doc via local write (offline first so it doesn't dial yet).
    let doc = db.collection("hol").document("d1")
    try await db.disableNetwork()
    doc.setData(["v": 1], completion: nil)
    _ = try await doc.getDocument(source: .cache)
    try await db.enableNetwork()

    // Launch stalled `.server` read against the blackhole TCP socket.
    doc.getDocument(source: .server) { _, _ in }

    let start = DispatchTime.now().uptimeNanoseconds

    // Immediately issue `.cache` read, `setData`, and `addSnapshotListener`.
    let cacheExp = expectation(description: "cache read during stalled server read")
    doc.getDocument(source: .cache) { snap, err in
      XCTAssertNil(err)
      XCTAssertTrue(snap?.exists == true)
      cacheExp.fulfill()
    }

    doc.setData(["v": 2], completion: nil)

    let listenExp = expectation(description: "listener during stalled server read")
    let reg = doc.addSnapshotListener { snap, err in
      XCTAssertNil(err)
      if snap?["v"] as? Int64 == 2 {
        listenExp.fulfill()
      }
    }

    await fulfillment(of: [cacheExp, listenExp], timeout: 2.0)
    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0
    XCTAssertLessThan(
      elapsedMs,
      500.0,
      "Cache/write/listener must not block on stalled .server read"
    )
    reg.remove()
    try await db.terminate()
  }

  // MARK: - R1.11: 16 concurrent runTransaction calls stress check

  func testR1_ConcurrentTransactionsStress() async throws {
    guard let raw = ProcessInfo.processInfo.environment["FIRESTORE_EMULATOR_HOST"],
          !raw.isEmpty else {
      throw XCTSkip(
        "FIRESTORE_EMULATOR_HOST is not set; skipping concurrent transactions stress test."
      )
    }
    let parts = raw.split(separator: ":")
    let host = String(parts[0])
    let port = parts.count == 2 ? (Int(parts[1]) ?? 8088) : 8088

    let settings = FirestoreSettings()
    settings.isPersistenceEnabled = false
    let db = Firestore(
      projectID: "demo-txstress-\(UUID().uuidString.prefix(8).lowercased())",
      settings: settings
    )
    db.useEmulator(withHost: host, port: port)

    // Pre-create 16 distinct documents so all 16 concurrent transactions can commit without
    // contention.
    let col = db.collection("tx_stress")
    for i in 0 ..< 16 {
      try await col.document("d\(i)").setData(["n": i])
    }

    try await withThrowingTaskGroup(of: Int.self) { group in
      for i in 0 ..< 16 {
        let docRef = col.document("d\(i)")
        group.addTask {
          let res = try await db.runTransaction { tx, errPtr -> Any? in
            do {
              let snap = try tx.getDocument(docRef)
              let cur = (snap["n"] as? Int64) ?? 0
              tx.updateData(["n": cur + 100], forDocument: docRef)
              return Int(cur + 100)
            } catch {
              errPtr?.pointee = error as NSError
              return nil
            }
          }
          return (res as? Int) ?? -1
        }
      }
      var results: [Int] = []
      for try await val in group {
        results.append(val)
      }
      XCTAssertEqual(results.sorted(), (0 ..< 16).map { $0 + 100 })
    }
    try await db.terminate()
  }

  // MARK: - Audit Regression Tests (P0-26, P1-43, P1-47, P2-38)

  func testP0_26_ConcurrentFirestoreLookupAndAppDeleteDoesNotDeadlock() throws {
    let appName = "swift-fs-p026-\(UUID().uuidString.prefix(8).lowercased())"
    let projectID = "demo-p026-\(UUID().uuidString.prefix(8).lowercased())"
    FirebaseApp.configure(name: appName, options: makeOptions(projectID: projectID))
    let app = try XCTUnwrap(FirebaseApp.app(name: appName))

    // Resolve or construct the FSTFirestoreComponent bound to this app so we can exercise the
    // exact AB-BA lock order between `FSTFirestoreComponent.lock` and
    // `@synchronized(app.container)`
    // without locking global `@synchronized([FIRApp class])` if a deadlock occurs.
    let resolvedComponent = ComponentType<FSTFirestoreMultiDBProvider>.instance(
      for: FSTFirestoreMultiDBProvider.self,
      in: app.container
    ) as? FSTFirestoreComponent
    let component = resolvedComponent ?? FSTFirestoreComponent(app: app)
    _ = component.firestore(forDatabase: "(default)")

    let appBox = InteropUncheckedBox(value: app)
    let containerBox = InteropUncheckedBox(value: app.container)
    let componentBox = InteropUncheckedBox(value: component)

    let group = DispatchGroup()
    let containerLockedSem = DispatchSemaphore(value: 0)

    // Thread A holds `@synchronized(app.container)` (matching
    // `FIRComponentContainer.removeAllCachedInstances`)
    // and then invokes `appWillBeDeleted(_:)`, which acquires `FSTFirestoreComponent.lock`.
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      defer { group.leave() }
      objc_sync_enter(containerBox.value)
      defer { objc_sync_exit(containerBox.value) }
      containerLockedSem.signal()
      Thread.sleep(forTimeInterval: 0.05)
      componentBox.value.appWillBeDeleted(appBox.value)
    }

    // Thread B waits until Thread A holds `@synchronized(app.container)`, then looks up a new
    // database. If `firestore(forDatabase:)` holds `FSTFirestoreComponent.lock` while querying
    // `app.container` for AuthInterop/AppCheckInterop, both threads enter an AB-BA deadlock.
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      defer { group.leave() }
      _ = containerLockedSem.wait(timeout: .now() + 1.0)
      _ = componentBox.value.firestore(forDatabase: "db-deadlock-probe")
    }

    let waitResult = group.wait(timeout: .now() + 2.0)
    if waitResult == .timedOut {
      XCTFail(
        "AB-BA deadlock detected between FSTFirestoreComponent.lock and FIRComponentContainer @synchronized(self) during concurrent lookup and app deletion (P0-26)"
      )
      return
    }

    let cleanupSem = DispatchSemaphore(value: 0)
    app.delete { _ in cleanupSem.signal() }
    XCTAssertEqual(cleanupSem.wait(timeout: .now() + 2.0), .success)

    // Follow up with a bounded real concurrent stress loop of `Firestore.firestore(app:database:)`
    // racing against `app.delete(...)`.
    for iteration in 0 ..< 8 {
      let iterAppName =
        "swift-fs-p026-race-\(iteration)-\(UUID().uuidString.prefix(6).lowercased())"
      FirebaseApp.configure(name: iterAppName, options: makeOptions(projectID: projectID))
      let iterApp = try XCTUnwrap(FirebaseApp.app(name: iterAppName))
      _ = Firestore.firestore(app: iterApp)
      let iterAppBox = InteropUncheckedBox(value: iterApp)

      let raceGroup = DispatchGroup()
      raceGroup.enter()
      DispatchQueue.global(qos: .userInitiated).async {
        defer { raceGroup.leave() }
        for dbIdx in 0 ..< 12 {
          _ = Firestore.firestore(app: iterAppBox.value, database: "race-\(dbIdx)")
        }
      }

      raceGroup.enter()
      DispatchQueue.global(qos: .userInitiated).async {
        let delSem = DispatchSemaphore(value: 0)
        iterAppBox.value.delete { _ in
          delSem.signal()
        }
        _ = delSem.wait(timeout: .now() + 2.0)
        raceGroup.leave()
      }

      let raceWait = raceGroup.wait(timeout: .now() + 2.0)
      if raceWait == .timedOut {
        XCTFail(
          "Concurrent Firestore.firestore(app:database:) and app.delete() deadlocked on iteration \(iteration) (P0-26)"
        )
        return
      }
    }
  }

  func testP1_43_SwiftComponentRegisteredInFirebaseCore() async throws {
    let appName = "swift-fs-p143-\(UUID().uuidString.prefix(8).lowercased())"
    let projectID = "demo-p143-\(UUID().uuidString.prefix(8).lowercased())"
    FirebaseApp.configure(name: appName, options: makeOptions(projectID: projectID))
    let app = try XCTUnwrap(FirebaseApp.app(name: appName))
    defer {
      app.delete { _ in }
    }

    let userAgent = FirebaseApp.firebaseUserAgent()
    XCTAssertTrue(
      userAgent.contains("fire-fst/"),
      "FirebaseApp.firebaseUserAgent() must include fire-fst component registration (P1-43); got: \(userAgent)"
    )

    let provider = ComponentType<FSTFirestoreMultiDBProvider>.instance(
      for: FSTFirestoreMultiDBProvider.self,
      in: app.container
    )
    XCTAssertNotNil(
      provider,
      "FSTFirestoreComponent must be registered in FIRComponentContainer instead of falling back to FallbackFirestoreRegistry (P1-43)"
    )
    if let provider {
      let fromFacade = Firestore.firestore(app: app, database: "(default)")
      let fromContainer = provider.firestore(forDatabase: "(default)")
      XCTAssertTrue(
        fromFacade === fromContainer,
        "Firestore.firestore(app:database:) must return the instance managed by FSTFirestoreComponent (P1-43)"
      )
    }

    // Verify FirebaseCore registers FSTFirestoreComponent in FIRApp.m's `swiftComponents`
    // dictionary so dynamic frameworks and XCFrameworks do not silently drop `+load` registration.
    let firAppURL = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("FirebaseCore/Sources/FIRApp.m")
    let firAppSource = try String(contentsOf: firAppURL, encoding: .utf8)
    let regex = try NSRegularExpression(pattern: #"@"FSTFirestoreComponent"\s*:\s*@"fire-fst""#)
    let range = NSRange(firAppSource.startIndex ..< firAppSource.endIndex, in: firAppSource)
    XCTAssertNotNil(
      regex.firstMatch(in: firAppSource, range: range),
      "FirebaseCore/Sources/FIRApp.m swiftComponents must register FSTFirestoreComponent as fire-fst (P1-43)"
    )
  }

  func testP1_47_FirebaseAuthTokenAdapterConcurrencyAndSwitchExhaustion() async throws {
    let appName = "swift-fs-p147-\(UUID().uuidString.prefix(8).lowercased())"
    let projectID = "demo-p147-\(UUID().uuidString.prefix(8).lowercased())"
    FirebaseApp.configure(name: appName, options: makeOptions(projectID: projectID))
    let app = try XCTUnwrap(FirebaseApp.app(name: appName))
    defer {
      app.delete { _ in }
    }

    let appBox = InteropUncheckedBox(value: app)

    // 1. Five rapid user switches during in-flight `getToken` calls must not silently return nil
    //    (unauthenticated) for a signed-in user.
    let switchAuth = ControllableAuthInterop(uid: "u0") { callIndex, _ in
      if callIndex < 5 {
        let nextUID = "u\(callIndex + 1)"
        NotificationCenter.default.post(
          name: Notification.Name("FIRAuthStateDidChangeInternalNotification"),
          object: nil,
          userInfo: [
            "FIRAuthStateDidChangeInternalNotificationAppKey": appBox.value,
            "FIRAuthStateDidChangeInternalNotificationUIDKey": nextUID,
          ]
        )
        return ("stale-tok-\(callIndex)", nil)
      }
      return ("tok-u5", nil)
    }
    let switchAdapter = FirebaseAuthTokenAdapter(app: app, auth: switchAuth)
    defer { switchAdapter.stopObserving() }

    do {
      let token = try await switchAdapter.token(forceRefresh: false)
      XCTAssertNotNil(
        token,
        "FirebaseAuthTokenAdapter.token(forceRefresh:) must not silently return nil (unauthenticated) after 5 concurrent user switches (P1-47)"
      )
      XCTAssertEqual(token, "tok-u5")
    } catch {
      // Aborting/throwing an error on retry exhaustion is acceptable; degrading to nil is not.
    }

    // 2. When User A's in-flight `getToken` fails with an error after User B has already signed in,
    //    the adapter must retry for User B rather than propagating User A's stale error.
    let staleError = NSError(domain: "FIRAuthStaleUserError", code: 17020)
    let staleErrorAuth = ControllableAuthInterop(uid: "userA") { callIndex, _ in
      if callIndex == 0 {
        NotificationCenter.default.post(
          name: Notification.Name("FIRAuthStateDidChangeInternalNotification"),
          object: nil,
          userInfo: [
            "FIRAuthStateDidChangeInternalNotificationAppKey": appBox.value,
            "FIRAuthStateDidChangeInternalNotificationUIDKey": "userB",
          ]
        )
        return (nil, staleError)
      }
      return ("tok-userB", nil)
    }
    let staleAdapter = FirebaseAuthTokenAdapter(app: app, auth: staleErrorAuth)
    defer { staleAdapter.stopObserving() }

    do {
      let recoveredToken = try await staleAdapter.token(forceRefresh: false)
      XCTAssertEqual(
        recoveredToken,
        "tok-userB",
        "Stale-user getToken error after user switch must be retried for the new user (P1-47)"
      )
    } catch {
      XCTFail(
        "Stale-user getToken error after user switch must be retried instead of throwing \(error) (P1-47)"
      )
    }

    // 3. Startup notification race: an auth user switch posted between `init` and
    // `setChangeHandler`
    //    must not be dropped when `setChangeHandler` is installed.
    let startupAuth = MockAuthInterop(uid: "startup-initial", token: "tok-initial")
    let startupAdapter = FirebaseAuthTokenAdapter(app: app, auth: startupAuth)
    defer { startupAdapter.stopObserving() }

    startupAuth.setUser(uid: "startup-switched", token: "tok-switched")
    NotificationCenter.default.post(
      name: Notification.Name("FIRAuthStateDidChangeInternalNotification"),
      object: nil,
      userInfo: [
        "FIRAuthStateDidChangeInternalNotificationAppKey": app,
        "FIRAuthStateDidChangeInternalNotificationUIDKey": "startup-switched",
      ]
    )

    let observedUIDs = LockedValues<String?>()
    startupAdapter.setChangeHandler { nextUser in
      observedUIDs.append(nextUser.uid)
    }
    XCTAssertTrue(
      observedUIDs.snapshot().contains("startup-switched"),
      "setChangeHandler must deliver the latest user when an auth notification fired before installation (P1-47)"
    )
  }

  func testP2_38_AppCheckTokenChangeNotificationAndFallbackRegistryTermination() async throws {
    // 1. FirebaseAppCheckTokenAdapter must observe App Check's `tokenDidChangeNotificationName()`.
    let mockAppCheck = ObservingMockAppCheckInterop(token: "ac-tok-initial")
    let appCheckAdapter = FirebaseAppCheckTokenAdapter(appCheck: mockAppCheck)
    _ = try await appCheckAdapter.token(forceRefresh: false)
    XCTAssertGreaterThan(
      mockAppCheck.tokenDidChangeNameQueryCount,
      0,
      "FirebaseAppCheckTokenAdapter must observe AppCheckInterop.tokenDidChangeNotificationName() (P2-38)"
    )

    // 2. Displacing an existing entry in FallbackFirestoreRegistry must terminate the old instance.
    let appName = "swift-fs-p238-\(UUID().uuidString.prefix(8).lowercased())"
    let projectID = "demo-p238-\(UUID().uuidString.prefix(8).lowercased())"
    FirebaseApp.configure(name: appName, options: makeOptions(projectID: projectID))
    let app = try XCTUnwrap(FirebaseApp.app(name: appName))

    // Remove registered components from this isolated app's container so lookup routes through
    // FallbackFirestoreRegistry.
    let removeAllSel = NSSelectorFromString("removeAllComponents")
    XCTAssertTrue(app.container.responds(to: removeAllSel))
    _ = app.container.perform(removeAllSel)

    let fs1 = Firestore.firestore(app: app, database: "fallback-db")
    XCTAssertFalse(fs1.isTerminated)

    // Simulate a previous app instance under the same app name being replaced before
    // FIRAppDeleteNotification delivered, causing `existing._firebaseApp !== app`.
    let placeholderOwner = NSObject()
    fs1._firebaseApp = placeholderOwner

    let fs2 = Firestore.firestore(app: app, database: "fallback-db")
    XCTAssertFalse(
      fs1 === fs2,
      "FallbackFirestoreRegistry must create a fresh instance when app identity changed"
    )
    XCTAssertTrue(
      fs1.isTerminated,
      "FallbackFirestoreRegistry must terminate the displaced Firestore instance when overwriting an entry (P2-38)"
    )

    withExtendedLifetime(placeholderOwner) {}
    try await fs2.terminate()
    await deleteApp(app)
  }

  // MARK: - Pass 2 Audit Regression Tests (P1-30, P2-38)

  func testPass2_P1_30_DeletedFirebaseAppDoesNotResurrectOrLeakViaFallbackRegistry() async throws {
    let appName = "swift-fs-p130-\(UUID().uuidString.prefix(8).lowercased())"
    let projectID = "demo-p130-\(UUID().uuidString.prefix(8).lowercased())"

    weak var weakApp: FirebaseApp?
    weak var weakResurrectedDB: Firestore?
    var resurrectedWasTerminated = false

    try autoreleasepool {
      FirebaseApp.configure(name: appName, options: makeOptions(projectID: projectID))
      let appRef = try XCTUnwrap(FirebaseApp.app(name: appName))
      weakApp = appRef

      let deletedSem = DispatchSemaphore(value: 0)
      appRef.delete { _ in
        deletedSem.signal()
      }
      XCTAssertEqual(
        deletedSem.wait(timeout: .now() + 5.0),
        .success,
        "FirebaseApp.delete must complete within 5 seconds"
      )

      // Calling Firestore.firestore(app:) with a stale FirebaseApp handle after deletion must
      // neither resurrect an active Firestore instance nor cache appRef in
      // FallbackFirestoreRegistry.
      let resurrected = Firestore.firestore(app: appRef)
      weakResurrectedDB = resurrected
      resurrectedWasTerminated = resurrected.isTerminated
    }

    for _ in 0 ..< 20 where weakApp != nil || weakResurrectedDB != nil {
      try await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertTrue(
      resurrectedWasTerminated,
      "Deleted FirebaseApp must not resurrect an active, unterminated Firestore (P1-30 / FC-04)"
    )
    XCTAssertNil(
      weakResurrectedDB,
      "Deleted FirebaseApp must not cache a zombie Firestore in FallbackFirestoreRegistry (P1-30)"
    )
    XCTAssertNil(
      weakApp,
      "Deleted FirebaseApp must deallocate once local refs leave scope without leaking (P1-30)"
    )
  }

  func testPass2_P2_38_AppCheckNotificationIgnoresDifferentAppName() async throws {
    let appNameA = "swift-fs-p238-appa-\(UUID().uuidString.prefix(8).lowercased())"
    let projectID = "demo-p238-ac-\(UUID().uuidString.prefix(8).lowercased())"
    FirebaseApp.configure(name: appNameA, options: makeOptions(projectID: projectID))
    let appA = try XCTUnwrap(FirebaseApp.app(name: appNameA))
    defer {
      appA.delete { _ in }
    }

    let notifName = "FIRAppCheckTestDidChange-\(UUID().uuidString)"
    let mockAppCheck = RecordingAppCheckInterop(token: "ac-tok-appa", notificationName: notifName)
    try installCachedComponent(mockAppCheck, for: AppCheckInterop.self, in: appA.container)

    let resolvedAppCheck = try XCTUnwrap(
      ComponentType<AppCheckInterop>.instance(for: AppCheckInterop.self, in: appA.container)
    )
    XCTAssertTrue(resolvedAppCheck === mockAppCheck)

    let fsA = Firestore.firestore(app: appA)
    let rawProvider = try XCTUnwrap(
      fsA._appCheckProvider,
      "Firestore.firestore(app:) must wire an App Check provider when AppCheckInterop is present"
    )
    let appCheckAdapter = try XCTUnwrap(
      rawProvider as? FirebaseAppCheckTokenAdapter,
      "Firestore.firestore(app:) must wire FirebaseAppCheckTokenAdapter"
    )

    // Invalidate App A's token so forceNextRefresh == true, then post a token change for App B.
    await appCheckAdapter.invalidateToken()
    NotificationCenter.default.post(
      name: Notification.Name(notifName),
      object: nil,
      userInfo: [
        mockAppCheck.notificationAppNameKey(): "AppB",
        mockAppCheck.notificationTokenKey(): "ac-tok-appb",
      ]
    )

    _ = try await appCheckAdapter.token(forceRefresh: false)
    XCTAssertEqual(
      mockAppCheck.recordedForceRefreshFlags(),
      [true],
      "App Check notification for AppB must not clear App A's forceNextRefresh (P2-38 / FC-13)"
    )

    // A notification matching App A's own name should still clear forceNextRefresh.
    await appCheckAdapter.invalidateToken()
    NotificationCenter.default.post(
      name: Notification.Name(notifName),
      object: nil,
      userInfo: [
        mockAppCheck.notificationAppNameKey(): appA.name,
        mockAppCheck.notificationTokenKey(): "ac-tok-appa-refreshed",
      ]
    )

    _ = try await appCheckAdapter.token(forceRefresh: false)
    XCTAssertEqual(
      mockAppCheck.recordedForceRefreshFlags(),
      [true, false],
      "App Check notification matching App A's name must clear forceNextRefresh (P2-38 / FC-13)"
    )

    try await fsA.terminate()
  }

  func testPass2_P2_38_AuthTokenAdapterMapsNonFirestoreErrorsAndStopsAfterStopObserving()
    async throws {
    let appName = "swift-fs-p238-auth-\(UUID().uuidString.prefix(8).lowercased())"
    let projectID = "demo-p238-auth-\(UUID().uuidString.prefix(8).lowercased())"
    FirebaseApp.configure(name: appName, options: makeOptions(projectID: projectID))
    let app = try XCTUnwrap(FirebaseApp.app(name: appName))
    defer {
      app.delete { _ in }
    }

    // 1. Non-Firestore errors returned by AuthInterop.getToken must map to GRPCStatus(.unknown)
    //    instead of leaking raw FIRAuthErrorDomain errors.
    let authError = NSError(
      domain: "FIRAuthErrorDomain",
      code: 17020,
      userInfo: [NSLocalizedDescriptionKey: "Network error during token refresh"]
    )
    let errorAuth = ControllableAuthInterop(uid: "alice") { _, _ in
      (nil, authError)
    }
    let errorAdapter = FirebaseAuthTokenAdapter(app: app, auth: errorAuth)
    defer { errorAdapter.stopObserving() }

    do {
      _ = try await errorAdapter.token(forceRefresh: false)
      XCTFail("Expected FirebaseAuthTokenAdapter.token to throw when AuthInterop fails")
    } catch {
      let rawNS = error as NSError
      XCTAssertNotEqual(
        rawNS.domain,
        "FIRAuthErrorDomain",
        "FirebaseAuthTokenAdapter must not leak raw FIRAuthErrorDomain errors (P2-38 / FC-13)"
      )
      XCTAssertEqual(
        String(reflecting: type(of: error)),
        "FirestoreTransport.GRPCStatus",
        "AuthTokenAdapter must throw GRPCStatus for non-Firestore Auth errors (P2-38 / FC-13)"
      )
      let mapped = FirestoreErrorMapper.map(error)
      XCTAssertEqual(
        mapped.domain,
        FirestoreErrorDomain,
        "Mapped Auth error must bridge to FIRFirestoreErrorDomain (P2-38 / FC-13)"
      )
      XCTAssertEqual(
        mapped.code,
        FirestoreErrorCode.unknown.rawValue,
        "Non-Firestore Auth errors must map to GRPCStatus(.unknown) (P2-38 / FC-13)"
      )
    }

    // 2. Calling stopObserving() while token(forceRefresh:) is suspended inside auth.getToken
    //    must exit immediately with GRPCStatus(.cancelled) without issuing a second getToken call.
    let suspendingAuth = SuspendingAuthInterop(uid: "bob")
    let stopAdapter = FirebaseAuthTokenAdapter(app: app, auth: suspendingAuth)
    defer { stopAdapter.stopObserving() }

    let tokenTask = Task<String?, any Error> {
      try await stopAdapter.token(forceRefresh: false)
    }
    await suspendingAuth.waitForFirstCall()
    stopAdapter.stopObserving()
    suspendingAuth.resumeFirstCall(token: "in-flight-token", error: nil)

    let tokenResult = await tokenTask.result
    XCTAssertEqual(
      suspendingAuth.totalCalls,
      1,
      "stopObserving() during getToken must not loop for a second auth.getToken (P2-38 / FC-13)"
    )
    switch tokenResult {
    case let .success(token):
      XCTFail(
        "Expected GRPCStatus(.cancelled) after stopObserving(), got \(String(describing: token))"
      )
    case let .failure(error):
      XCTAssertEqual(
        String(reflecting: type(of: error)),
        "FirestoreTransport.GRPCStatus",
        "stopObserving() during getToken must throw GRPCStatus(.cancelled) (P2-38 / FC-13)"
      )
      let mapped = FirestoreErrorMapper.map(error)
      XCTAssertEqual(
        mapped.domain,
        FirestoreErrorDomain,
        "Mapped cancelled Auth error must bridge to FIRFirestoreErrorDomain (P2-38 / FC-13)"
      )
      XCTAssertEqual(
        mapped.code,
        FirestoreErrorCode.cancelled.rawValue,
        "stopObserving() during getToken must throw GRPCStatus(.cancelled) (P2-38 / FC-13)"
      )
    }
  }
}
