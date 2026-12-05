import FirebaseCore
import FirebaseFirestore
import Foundation
import XCTest

/// Verifies the real `FirebaseCore` + `FirebaseAuthInterop` + `FirebaseAppCheckInterop`
/// integration path when `firebase-ios-sdk` is built with `FIREBASE_SWIFT_FIRESTORE=1`.
final class FirebaseCoreInteropTests: XCTestCase {
  func testFirebaseAppConfigureAndFirestoreInstanceCaching() async throws {
    let appName = "swift-fs-core-\(UUID().uuidString.prefix(8).lowercased())"
    let projectID = "demo-core-\(UUID().uuidString.prefix(8).lowercased())"
    let options = FirebaseOptions(googleAppID: "1:123456789012:ios:1234567890abcdef", gcmSenderID: "123456789012")
    options.projectID = projectID
    options.apiKey = "fake-api-key"

    FirebaseApp.configure(name: appName, options: options)
    let app = try XCTUnwrap(FirebaseApp.app(name: appName))
    defer {
      app.delete { _ in }
    }

    let fs1 = Firestore.firestore(app: app)
    let fs2 = Firestore.firestore(app: app, database: "(default)")
    let fsOther = Firestore.firestore(app: app, database: "analytics")

    XCTAssertTrue(fs1 === fs2, "Same (app, database) must return cached Firestore instance")
    XCTAssertFalse(fs1 === fsOther, "Different database IDs must return distinct Firestore instances")
    XCTAssertEqual(fs1.databaseID.projectID, projectID)
    XCTAssertEqual(fs1.databaseID.databaseID, "(default)")
    XCTAssertEqual(fsOther.databaseID.databaseID, "analytics")

    if let raw = ProcessInfo.processInfo.environment["FIRESTORE_EMULATOR_HOST"], !raw.isEmpty {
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
  }
}
