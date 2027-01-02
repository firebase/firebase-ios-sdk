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

@preconcurrency import FirebaseCore
import FirebaseSQL
import Foundation
import XCTest

/// The Firebase SQL service that the integration tests call, which the
/// `Resources/GoogleService-Info.plist` file of this target describes.
///
/// As for Firestore, the committed file is a placeholder, and the tests skip while it is. To run
/// the tests, overwrite it with the `GoogleService-Info.plist` of an iOS app in the project of the
/// service, with two more keys: `FIREBASE_SQL_SERVICE_ID` and `FIREBASE_SQL_LOCATION`. CI decrypts
/// the real file over the placeholder. See `README.md`.
///
/// The project ID, the project number, the app ID, the service ID, and the location are private:
/// the logs of CI are public, so the tests never print them, and ``masking(_:)`` removes them from
/// the errors that the tests report.
struct LiveService: Sendable {
  /// The project of the service.
  let projectID: String

  /// The number of the project, the `GCM_SENDER_ID` of the plist.
  let projectNumber: String

  /// The ID of the iOS app, which FirebaseCore requires, and which the SDK sends in the
  /// `x-firebase-gmpid` header while the app allows data collection.
  let googleAppID: String

  /// The ID of the Firebase SQL service.
  let serviceID: String

  /// The region of the service.
  let location: String

  /// The service of the plist, or the reason why the tests can't run.
  static let current: Result<LiveService, LiveServiceUnavailable> = load()

  /// The name of the `FirebaseApp` that the tests configure with the options of the plist.
  static let appName = "firebase-sql-integration"

  /// The project ID of the placeholder, the same as in the placeholder of Firestore.
  private static let placeholderProjectID = "abc-xyz-123"

  /// Serializes the configuration of the apps.
  private static let appLock = NSLock()

  /// Returns the service of the plist.
  ///
  /// - Throws: `XCTSkip` when the plist is the placeholder, or lacks a value. When the environment
  ///   variable `FIREBASE_SQL_REQUIRE_LIVE_TESTS` is `1`, as on CI, a ``LiveServiceUnavailable``
  ///   instead, so that a missing file fails the tests rather than skipping them.
  static func require() throws -> LiveService {
    switch current {
    case let .success(service):
      return service
    case let .failure(reason):
      if ProcessInfo.processInfo.environment["FIREBASE_SQL_REQUIRE_LIVE_TESTS"] == "1" {
        throw reason
      }
      throw XCTSkip(reason.message)
    }
  }

  /// Returns the app named `name` for the project of the service, and configures it on the first
  /// call.
  func app(named name: String = LiveService.appName) -> FirebaseApp {
    Self.appLock.lock()
    defer { Self.appLock.unlock() }
    if let app = FirebaseApp.app(name: name) {
      return app
    }
    // Only the options that FirebaseCore and the SDK need. With the bundle ID of the plist,
    // FirebaseCore would log it, since it differs from the one of the test runner.
    let options = FirebaseOptions(googleAppID: googleAppID, gcmSenderID: projectNumber)
    options.projectID = projectID
    FirebaseApp.configure(name: name, options: options)
    return FirebaseApp.app(name: name)!
  }

  /// Returns the config of the service, with `schemaName`. A `nil` schema sends no schema header,
  /// so the service uses its own schema.
  func config(schemaName: String? = nil) -> ServiceConfig {
    ServiceConfig(serviceID: serviceID, location: location, schemaName: schemaName)
  }

  /// Returns the instance of the service for the app of the tests, like `SQL.sql(app:config:)`
  /// in an app.
  func sql(schemaName: String? = nil) -> SQL {
    SQL.sql(app: app(), config: config(schemaName: schemaName))
  }

  /// Returns `text` with the private values of the service replaced with their names.
  func masked(_ text: String) -> String {
    let values = [
      (googleAppID, "<GOOGLE_APP_ID>"),
      (projectID, "<PROJECT_ID>"),
      (projectNumber, "<PROJECT_NUMBER>"),
      (serviceID, "<FIREBASE_SQL_SERVICE_ID>"),
      (location, "<FIREBASE_SQL_LOCATION>"),
    ]
    // The app ID contains the project number, so the longest values are replaced first.
    return values.sorted { $0.0.count > $1.0.count }.reduce(text) { text, value in
      text.replacingOccurrences(of: value.0, with: value.1)
    }
  }

  /// Returns `error` with the private values of the service removed from its description, for
  /// example from the URL of a `URLError`, or from the message of a platform error.
  static func masking(_ error: any Error) -> any Error {
    guard case let .success(service) = current else {
      return error
    }
    return MaskedError(description: service.masked(String(describing: error)))
  }

  /// Reads the plist of the target.
  private static func load() -> Result<LiveService, LiveServiceUnavailable> {
    guard let url = Bundle.module.url(forResource: "GoogleService-Info", withExtension: "plist"),
          let plist = NSDictionary(contentsOf: url) as? [String: Any] else {
      return .failure(LiveServiceUnavailable(
        "The test target has no Resources/GoogleService-Info.plist file."
      ))
    }
    func value(_ key: String) -> String? {
      (plist[key] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
    guard let projectID = value("PROJECT_ID"), projectID != placeholderProjectID else {
      return .failure(LiveServiceUnavailable(
        "Resources/GoogleService-Info.plist is the placeholder."
      ))
    }
    guard let projectNumber = value("GCM_SENDER_ID"),
          let googleAppID = value("GOOGLE_APP_ID") else {
      return .failure(LiveServiceUnavailable(
        "Resources/GoogleService-Info.plist has no GOOGLE_APP_ID or GCM_SENDER_ID."
      ))
    }
    guard let serviceID = value("FIREBASE_SQL_SERVICE_ID"),
          let location = value("FIREBASE_SQL_LOCATION") else {
      return .failure(LiveServiceUnavailable(
        "Resources/GoogleService-Info.plist has no FIREBASE_SQL_SERVICE_ID or " +
          "FIREBASE_SQL_LOCATION."
      ))
    }
    return .success(LiveService(projectID: projectID, projectNumber: projectNumber,
                                googleAppID: googleAppID, serviceID: serviceID,
                                location: location))
  }
}

/// Why the integration tests can't run. Its message names no private value.
struct LiveServiceUnavailable: Error, Sendable, CustomStringConvertible {
  let message: String

  init(_ message: String) {
    self.message = message + " See FirebaseSQL/Tests/Integration/README.md."
  }

  var description: String {
    message
  }
}

/// An error whose description has the private values of the service masked.
struct MaskedError: Error, Sendable, CustomStringConvertible, LocalizedError {
  let description: String

  var errorDescription: String? {
    description
  }
}

/// Hands out the IDs of the rows that the tests write: a base, chosen once per test run, plus a
/// counter.
///
/// The tests share the tables of the Android tests, whose IDs are below 2³¹. The base is
/// `2⁴⁰ + minute × 2²⁸ + slot × 2¹⁶`, where `minute` counts the minutes from the start of 2026 to
/// the start of the run, and `slot` is random, from 0 to 4095. So the IDs of the two never
/// collide, even when both run at the same time; two runs that start in the same minute get
/// different slots, except with a chance of 1 in 4096; and a run can write 65,535 rows. The IDs
/// also tell when their run started, so that a later run can delete the rows that a cancelled run
/// left behind: see ``LiveServiceTestCase``.
final class RowIDs: @unchecked Sendable {
  static let shared = RowIDs()

  /// The lowest ID of these tests.
  static let lowestID = Int64(1) << 40

  /// The start of 2026, from which `minute` counts.
  private static let epoch = Date(timeIntervalSince1970: 1_767_225_600)

  private let base = RowIDs.base(minute: RowIDs.minute(of: Date()), slot: .random(in: 0 ..< 4096))
  private let lock = NSLock()
  private var count: Int64 = 0

  /// Returns the lowest ID of a run that started in `minute`, with `slot`.
  static func base(minute: Int64, slot: Int64) -> Int64 {
    lowestID + (minute << 28) + (slot << 16)
  }

  /// Returns the minute of `date`, counted from the start of 2026.
  static func minute(of date: Date) -> Int64 {
    Int64(date.timeIntervalSince(epoch) / 60)
  }

  /// Returns the next ID of this run.
  func next() -> Int64 {
    lock.lock()
    defer { lock.unlock() }
    count += 1
    return base + count
  }
}
