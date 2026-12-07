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
#if canImport(SwiftUI)
  import SwiftUI
#endif
import XCTest

private final class CoverageAppCheckTokenResult: NSObject, FIRAppCheckTokenResultInterop {
  let token: String
  let error: (any Error)?

  init(token: String, error: (any Error)? = nil) {
    self.token = token
    self.error = error
    super.init()
  }
}

private final class CoverageAppCheckInterop: NSObject, AppCheckInterop, @unchecked Sendable {
  private let lock = NSLock()
  private var forceRefreshHistory: [Bool] = []
  private var tokenValue: String

  init(token: String) {
    tokenValue = token
    super.init()
  }

  func history() -> [Bool] {
    lock.lock()
    defer { lock.unlock() }
    return forceRefreshHistory
  }

  func getToken(forcingRefresh: Bool, completion: @escaping AppCheckTokenHandlerInterop) {
    let tok: String = {
      lock.lock()
      defer { lock.unlock() }
      forceRefreshHistory.append(forcingRefresh)
      return tokenValue
    }()
    completion(CoverageAppCheckTokenResult(token: tok))
  }

  func tokenDidChangeNotificationName() -> String { "FIRAppCheckAppCheckTokenDidChangeNotification"
  }

  func notificationTokenKey() -> String { "FIRAppCheckTokenNotificationKey" }
  func notificationAppNameKey() -> String { "FIRAppCheckAppNameNotificationKey" }
}

private final class CoverageAuthInterop: NSObject, AuthInterop, @unchecked Sendable {
  private let lock = NSLock()
  private var uid: String?
  private var tokenValue: String?
  private var nextError: (any Error)?
  private var forceRefreshHistory: [Bool] = []

  init(uid: String?, token: String?) {
    self.uid = uid
    tokenValue = token
    super.init()
  }

  func setError(_ err: (any Error)?) {
    lock.lock()
    nextError = err
    lock.unlock()
  }

  func history() -> [Bool] {
    lock.lock()
    defer { lock.unlock() }
    return forceRefreshHistory
  }

  func getToken(forcingRefresh forceRefresh: Bool,
                completion: @escaping (String?, (any Error)?) -> Void) {
    let (tok, err): (String?, (any Error)?) = {
      lock.lock()
      defer { lock.unlock() }
      forceRefreshHistory.append(forceRefresh)
      let e = nextError
      nextError = nil
      return (tokenValue, e)
    }()
    completion(tok, err)
  }

  func getUserID() -> String? {
    lock.lock()
    defer { lock.unlock() }
    return uid
  }
}

/// Closes LLVM coverage gaps across `FirebaseInteropShims.swift`, `QueryPredicate.swift`,
/// `FirestoreQuery.swift`, and `FirestoreQueryObservable.swift` under `FIREBASE_SWIFT_FIRESTORE=1`.
final class InteropAndSwiftUICoverageTests: XCTestCase {
  override func tearDown() async throws {
    if let defaultApp = FirebaseApp.app() {
      try? await Firestore.firestore(app: defaultApp).terminate()
      await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        defaultApp.delete { _ in cont.resume() }
      }
    }
    try await super.tearDown()
  }

  private func makeOptions(projectID: String) -> FirebaseOptions {
    let options = FirebaseOptions(
      googleAppID: "1:123456789012:ios:1234567890abcdef",
      gcmSenderID: "123456789012"
    )
    options.projectID = projectID
    options.apiKey = "fake-api-key"
    return options
  }

  func testAuthAppCheckAndMetadataAdaptersTokenRefreshInvalidationAndErrors() async throws {
    let appName = "cov-adapters-\(UUID().uuidString.prefix(8).lowercased())"
    FirebaseApp.configure(name: appName, options: makeOptions(projectID: "cov-adapters-proj"))
    let app = try XCTUnwrap(FirebaseApp.app(name: appName))
    defer { app.delete { _ in } }

    let auth = CoverageAuthInterop(uid: "u1", token: "tok-1")
    let authAdapter = FirebaseAuthTokenAdapter(app: app, auth: auth)
    XCTAssertEqual(authAdapter.initialUser.uid, "u1")

    let t1 = try await authAdapter.token(forceRefresh: false)
    XCTAssertEqual(t1, "tok-1")
    await authAdapter.invalidateToken()
    let t2 = try await authAdapter.token(forceRefresh: false)
    XCTAssertEqual(t2, "tok-1")
    XCTAssertEqual(auth.history(), [false, true])

    // Error propagation from auth provider (mapped to FIRFirestoreErrorDomain unknown per P2-38)
    auth.setError(NSError(domain: "AuthTest", code: 401))
    do {
      _ = try await authAdapter.token(forceRefresh: false)
      XCTFail("Expected auth error")
    } catch {
      let mapped = FirestoreErrorMapper.map(error)
      XCTAssertEqual(mapped.domain, FirestoreErrorDomain)
      XCTAssertEqual(mapped.code, FirestoreErrorCode.unknown.rawValue)
    }

    // Ignore notifications for a different app
    NotificationCenter.default.post(
      name: Notification.Name("FIRAuthStateDidChangeInternalNotification"),
      object: nil,
      userInfo: ["FIRAuthStateDidChangeInternalNotificationUIDKey": "other"]
    )
    authAdapter.stopObserving()

    // AppCheck adapter
    let appCheck = CoverageAppCheckInterop(token: "ac-tok-1")
    let acAdapter = FirebaseAppCheckTokenAdapter(appCheck: appCheck)
    let ac1 = try await acAdapter.token(forceRefresh: false)
    XCTAssertEqual(ac1, "ac-tok-1")
    await acAdapter.invalidateToken()
    let ac2 = try await acAdapter.token(forceRefresh: false)
    XCTAssertEqual(ac2, "ac-tok-1")
    XCTAssertEqual(appCheck.history(), [false, true])

    // Metadata provider headers
    let mdProvider = FirebaseMetadataProviderAdapter(app: app)
    let headers = mdProvider.metadataHeaders()
    XCTAssertTrue(headers
      .contains(where: {
        $0.0 == "x-firebase-gmpid" && $0.1 == "1:123456789012:ios:1234567890abcdef"
      }))
    XCTAssertTrue(headers.contains(where: { $0.0 == "x-firebase-client" && !$0.1.isEmpty }))
  }

  #if canImport(SwiftUI)
    private struct SwiftUIFruit: Codable, Equatable {
      var name: String
      var count: Int
    }

    private func ensureDefaultFirestore() -> Firestore {
      let newlyConfigured = FirebaseApp.app() == nil
      if newlyConfigured {
        FirebaseApp.configure(options: makeOptions(projectID: "demo-swiftui-cov"))
      }
      let fs = Firestore.firestore()
      if newlyConfigured {
        if let raw = ProcessInfo.processInfo.environment["FIRESTORE_EMULATOR_HOST"], !raw.isEmpty {
          let parts = raw.split(separator: ":")
          let host = String(parts[0])
          let port = parts.count == 2 ? (Int(parts[1]) ?? 8080) : 8080
          fs.useEmulator(withHost: host, port: port)
        } else {
          fs.disableNetwork { _ in }
        }
      }
      return fs
    }

    @MainActor
    func testQueryPredicateFactoriesAndFirestoreQueryConfiguration() {
      _ = ensureDefaultFirestore()

      // Exercise ALL 21 QueryPredicate static factory and alternate `where(...)` methods
      let allPredicates: [QueryPredicate] = [
        .whereField("a", isEqualTo: 1),
        .whereField("b", isIn: [1, 2]),
        .whereField("c", isNotIn: [3, 4]),
        .whereField("d", arrayContains: "x"),
        .whereField("e", arrayContainsAny: ["x", "y"]),
        .whereField("f", isLessThan: 10),
        .whereField("g", isGreaterThan: 0),
        .whereField("h", isLessThanOrEqualTo: 10),
        .whereField("i", isGreaterThanOrEqualTo: 0),
        .order(by: "name", descending: false),
        .order(by: "count", descending: true),
        .limit(to: 5),
        .limit(toLast: 5),
        .where("a", isEqualTo: 1),
        .where("b", isIn: [1, 2]),
        .where("c", isNotIn: [3, 4]),
        .where(field: "d", arrayContains: "x"),
        .where("e", arrayContainsAny: ["x", "y"]),
        .where("f", isLessThan: 10),
        .where("g", isGreaterThan: 0),
        .where("h", isLessThanOrEqualTo: 10),
        .where("i", isGreaterThanOrEqualTo: 0),
      ]
      XCTAssertEqual(allPredicates.count, 22)

      // Instantiate FirestoreQuery<[SwiftUIFruit]> and FirestoreQuery<Result<[SwiftUIFruit],
      // Error>>
      // and exercise wrappedValue + projectedValue getters/setters on MainActor
      let colPath = "swiftui_cov_\(UUID().uuidString.prefix(8).lowercased())"
      let qArray = FirestoreQuery<[SwiftUIFruit]>(
        collectionPath: colPath,
        predicates: [.whereField("count", isGreaterThan: 0), .order(by: "count"), .limit(to: 10)],
        decodingFailureStrategy: .ignore,
        animation: .default
      )
      let qResult = FirestoreQuery<Result<[SwiftUIFruit], Error>>(
        collectionPath: colPath,
        predicates: [.whereField("name", isEqualTo: "apple")],
        decodingFailureStrategy: .raise,
        animation: .easeIn
      )
      MainActor.assumeIsolated {
        XCTAssertEqual(qArray.wrappedValue, [])
        XCTAssertEqual(qArray.projectedValue.path, colPath)
        qArray.projectedValue.predicates = [
          .whereField("count", isGreaterThanOrEqualTo: 1),
          .order(by: "count", descending: false),
          .limit(toLast: 5),
        ]
        XCTAssertEqual(qArray.projectedValue.predicates.count, 3)
        if case let .success(items) = qResult.wrappedValue {
          XCTAssertEqual(items, [])
        } else {
          XCTFail("Expected initial .success([])")
        }
      }
    }

    @MainActor
    func testFirestoreQueryObservableDecodingStrategiesAndPredicates() async throws {
      let emulatorHost = ProcessInfo.processInfo.environment["FIRESTORE_EMULATOR_HOST"]
      try XCTSkipIf(
        emulatorHost?.isEmpty ?? true,
        "FIRESTORE_EMULATOR_HOST is not set; skipping live SwiftUI observable emulator test"
      )
      let fs = ensureDefaultFirestore()

      // Exercise all 12 predicate branches in createListener using valid individual queries
      let predCol = "swiftui_preds_\(UUID().uuidString.prefix(8).lowercased())"
      let validPredicateGroups: [[QueryPredicate]] = [
        [.isEqualTo("a", 1)],
        [.isIn("b", [1])],
        [.isNotIn("c", [2])],
        [.arrayContains("d", "x")],
        [.arrayContainsAny("e", ["x"])],
        [.isLessThan("f", 10), .isGreaterThan("f", 0)],
        [.isLessThanOrEqualTo("h", 10), .isGreaterThanOrEqualTo("h", 0)],
        [.orderBy("i", false), .limitTo(5)],
        [.orderBy("i", true), .limitToLast(5)],
      ]
      for group in validPredicateGroups {
        let cfg = FirestoreQuery<[SwiftUIFruit]>.Configuration(
          path: predCol,
          predicates: group,
          decodingFailureStrategy: .ignore,
          animation: nil
        )
        _ = FirestoreQueryObservable<[SwiftUIFruit]>(configuration: cfg)
      }

      // Write 1 valid document + 1 malformed document to exercise decoding branches
      let liveCol = "swiftui_live_\(UUID().uuidString.prefix(8).lowercased())"
      try await fs.collection(liveCol).document("valid").setData(["name": "apple", "count": 3])
      try await fs.collection(liveCol).document("malformed").setData(["name": "broken"])

      let obsIgnoreArr = FirestoreQueryObservable<[SwiftUIFruit]>(
        configuration: .init(
          path: liveCol,
          predicates: [],
          decodingFailureStrategy: .ignore,
          animation: .default
        )
      )
      let obsRaiseArr = FirestoreQueryObservable<[SwiftUIFruit]>(
        configuration: .init(
          path: liveCol,
          predicates: [],
          decodingFailureStrategy: .raise,
          animation: nil
        )
      )
      let obsIgnoreRes = FirestoreQueryObservable<Result<[SwiftUIFruit], Error>>(
        configuration: .init(
          path: liveCol,
          predicates: [],
          decodingFailureStrategy: .ignore,
          animation: .default
        )
      )
      let obsRaiseRes = FirestoreQueryObservable<Result<[SwiftUIFruit], Error>>(
        configuration: .init(
          path: liveCol,
          predicates: [],
          decodingFailureStrategy: .raise,
          animation: nil
        )
      )

      let deadline = Date().addingTimeInterval(3.0)
      while Date() < deadline {
        let arrDone = obsIgnoreArr.items.count == 1 && obsRaiseArr.configuration.error != nil
        let resDone: Bool = {
          if case let .success(items) = obsIgnoreRes.items, items.count == 1,
             case .failure = obsRaiseRes.items {
            return true
          }
          return false
        }()
        if arrDone && resDone { break }
        try await Task.sleep(nanoseconds: 50_000_000)
      }

      XCTAssertEqual(obsIgnoreArr.items, [SwiftUIFruit(name: "apple", count: 3)])
      XCTAssertNotNil(obsIgnoreArr.configuration.error)
      XCTAssertEqual(obsRaiseArr.items, [])
      XCTAssertNotNil(obsRaiseArr.configuration.error)
      if case let .success(items) = obsIgnoreRes.items {
        XCTAssertEqual(items, [SwiftUIFruit(name: "apple", count: 3)])
      } else {
        XCTFail("Expected .success with valid item under .ignore strategy")
      }
      if case .failure = obsRaiseRes.items {
        // Expected failure under .raise strategy
      } else {
        XCTFail("Expected .failure under .raise strategy")
      }

      // Reconfigure observable to a clean collection with only valid docs
      let cleanCol = "swiftui_clean_\(UUID().uuidString.prefix(8).lowercased())"
      try await fs.collection(cleanCol).document("ok").setData(["name": "pear", "count": 7])
      obsRaiseArr.configuration = .init(
        path: cleanCol,
        predicates: [],
        decodingFailureStrategy: .raise,
        animation: nil
      )
      obsRaiseRes.configuration = .init(
        path: cleanCol,
        predicates: [],
        decodingFailureStrategy: .raise,
        animation: nil
      )

      let deadline2 = Date().addingTimeInterval(3.0)
      while Date() < deadline2 {
        if obsRaiseArr.items.count == 1,
           case let .success(resItems) = obsRaiseRes.items, resItems.count == 1 {
          break
        }
        try await Task.sleep(nanoseconds: 50_000_000)
      }
      XCTAssertEqual(obsRaiseArr.items, [SwiftUIFruit(name: "pear", count: 7)])
      XCTAssertNil(obsRaiseArr.configuration.error)
      if case let .success(resItems) = obsRaiseRes.items {
        XCTAssertEqual(resItems, [SwiftUIFruit(name: "pear", count: 7)])
      } else {
        XCTFail("Expected clean .success")
      }
    }
  #endif
}
