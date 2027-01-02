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
import Foundation
import XCTest

@testable import FirebaseSQL

// Gives access to `FirebaseApp(instanceWithName:options:)`.
internal import FirebaseCoreExtension
private import FirebaseCoreInternal

// MARK: - Apps and instances

enum SQLTestValues {
  static let projectID = "test-project"
  static let appID = "0:0000000000000:ios:0000000000000000"
  static let gcmSenderID = "00000000000000000-00000000000-000000000"
  static let config = ServiceConfig(serviceID: "my-service", location: "us-central1")
  static let serviceURL = "https://firebasedataconnect.googleapis.com/v1/projects/test-project/" +
    "locations/us-central1/services/my-service/postgrest"

  /// Returns a name that no other app of the test process has.
  static func uniqueAppName(_ prefix: String = "sqltest") -> String {
    "\(prefix)-\(UUID().uuidString)"
  }

  /// Returns options with `projectID` and `appID`.
  static func options(projectID: String? = projectID, appID: String = appID) -> FirebaseOptions {
    let options = FirebaseOptions(googleAppID: appID, gcmSenderID: gcmSenderID)
    options.projectID = projectID
    return options
  }

  /// Returns an app that is not registered with `FirebaseApp.configure()`, for an `SQLFixture`.
  /// ``SQL/sql(app:config:)`` rejects it as deleted: use
  /// ``configureApp(name:projectID:deletedAfter:)`` there.
  static func makeApp(name: String = uniqueAppName(), projectID: String? = projectID,
                      appID: String = appID) -> FirebaseApp {
    FirebaseApp(instanceWithName: name, options: options(projectID: projectID, appID: appID))
  }

  /// Returns an app that `FirebaseApp.configure(name:options:)` registers, as
  /// ``SQL/sql(app:config:)`` requires, and deletes it when `test` ends.
  static func configureApp(name: String = uniqueAppName(), projectID: String? = projectID,
                           deletedAfter test: XCTestCase) -> FirebaseApp {
    FirebaseApp.configure(name: name, options: options(projectID: projectID))
    let app = UncheckedSendable(value: FirebaseApp.app(name: name)!)
    test.addTeardownBlock {
      _ = await app.value.delete()
    }
    return app.value
  }

  /// Configures the default app, unless it exists.
  static func configureDefaultApp() {
    if FirebaseApp.app() == nil {
      FirebaseApp.configure(options: options())
    }
  }
}

/// An instance of `SQL` whose requests go to a ``TransportFake``.
struct SQLFixture: Sendable {
  let transport: TransportFake
  let sql: SQL

  init(transport: TransportFake = TransportFake(),
       config: ServiceConfig = SQLTestValues.config,
       settings: SQLSettings = SQLSettings(),
       app: FirebaseApp? = nil,
       auth: AuthInteropFake? = nil,
       appCheck: AppCheckInteropFake? = nil,
       retryDelay: @escaping RequestExecutor.RetryDelay = { _ in 0 }) {
    let app = app ?? SQLTestValues.makeApp()
    let serviceURL = try! config.serviceURL(projectID: app.options.projectID ?? "").get()
    self.transport = transport
    sql = SQL(app: app, config: config, serviceURL: serviceURL, settings: settings, auth: auth,
              appCheck: appCheck, transport: transport, retryDelay: retryDelay)
  }

  /// Creates a fixture whose transport answers with `responses`, in order.
  init(responses: [FakeResponse], config: ServiceConfig = SQLTestValues.config) {
    self.init(transport: TransportFake(responses: responses), config: config)
  }

  /// Sends the request of `builder`, and returns it.
  func send(_ builder: some ExecutableBuilder,
            options: FetchOptions = FetchOptions(),
            file: StaticString = #filePath, line: UInt = #line) async throws -> URLRequest {
    let count = transport.requests.count
    try await builder.execute(options: options)
    let requests = transport.requests
    XCTAssertEqual(requests.count, count + 1, "The number of requests", file: file, line: line)
    return try XCTUnwrap(requests.last, file: file, line: line)
  }

  /// Executes `builder`, which must fail with the client `code` (`INVALID_ARGUMENT` by default)
  /// without sending a request, and returns the error.
  @discardableResult
  func rejection(_ builder: some ExecutableBuilder,
                 options: FetchOptions = FetchOptions(),
                 code: String = FirebaseSQLError.Code.invalidArgument,
                 file: StaticString = #filePath,
                 line: UInt = #line) async -> FirebaseSQLError? {
    let count = transport.requests.count
    let error = await sqlError { try await builder.execute(options: options) }
    XCTAssertEqual(transport.requests.count, count, "The request was sent", file: file, line: line)
    XCTAssertEqual(error?.code, code, file: file, line: line)
    XCTAssertEqual(error?.category, .client, file: file, line: line)
    XCTAssertNil(error?.status, file: file, line: line)
    return error
  }
}

/// A builder that sends its request with `execute(options:)`.
protocol ExecutableBuilder: Sendable {
  @discardableResult
  func execute(options: FetchOptions) async throws -> OperationResult<Void>
}

extension ExecutableBuilder {
  @discardableResult
  func execute() async throws -> OperationResult<Void> {
    try await execute(options: FetchOptions())
  }
}

extension FilterBuilder: ExecutableBuilder {}
extension TransformBuilder: ExecutableBuilder {}

/// A value that is `Sendable` in the tests only, such as a `FirebaseApp`.
struct UncheckedSendable<Value>: @unchecked Sendable {
  let value: Value
}

// MARK: - Errors

/// Returns the error that `body` throws, or `nil` after a failure when it doesn't throw.
func thrownError<T>(_ body: () async throws -> T, file: StaticString = #filePath,
                    line: UInt = #line) async -> (any Error)? {
  do {
    _ = try await body()
    XCTFail("No error was thrown", file: file, line: line)
    return nil
  } catch {
    return error
  }
}

/// Returns the ``FirebaseSQLError`` that `body` throws, or `nil` after a failure.
func sqlError<T>(_ body: () async throws -> T, file: StaticString = #filePath,
                 line: UInt = #line) async -> FirebaseSQLError? {
  let error = await thrownError(body, file: file, line: line)
  guard let error else { return nil }
  guard let sqlError = error as? FirebaseSQLError else {
    XCTFail("The error is not a FirebaseSQLError: \(error)", file: file, line: line)
    return nil
  }
  return sqlError
}

/// Returns the ``FirebaseSQLError`` that `body` throws synchronously, or `nil` after a failure.
func syncSQLError<T>(_ body: () throws -> T, file: StaticString = #filePath,
                     line: UInt = #line) -> FirebaseSQLError? {
  do {
    _ = try body()
    XCTFail("No error was thrown", file: file, line: line)
    return nil
  } catch let error as FirebaseSQLError {
    return error
  } catch {
    XCTFail("The error is not a FirebaseSQLError: \(error)", file: file, line: line)
    return nil
  }
}

// MARK: - Requests

extension URLRequest {
  /// The value of the header `name`, ignoring case.
  func header(_ name: String) -> String? {
    value(forHTTPHeaderField: name)
  }

  /// The names of the headers, in lowercase and sorted.
  var headerNames: [String] {
    (allHTTPHeaderFields ?? [:]).keys.map { $0.lowercased() }.sorted()
  }

  /// The URL after the URL of the service: the percent-encoded path and query, for example
  /// `/todos?select=%2A`.
  var relativeURL: String {
    let text = url?.absoluteString ?? ""
    guard let range = text.range(of: "/postgrest") else { return text }
    return String(text[range.upperBound...])
  }

  /// The percent-encoded path after the URL of the service, for example `/rpc/my%20function`.
  var relativePath: String {
    let text = relativeURL
    return String(text.prefix { $0 != "?" })
  }

  /// The decoded query parameters, each as `name=value`, in order.
  var query: [String] {
    guard let url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return []
    }
    return (components.queryItems ?? []).map { "\($0.name)=\($0.value ?? "")" }
  }

  /// The decoded query parameters after `select`, each as `name=value`, in order.
  var filters: [String] {
    query.filter { !$0.hasPrefix("select=") }
  }

  /// The body as text.
  var bodyText: String? {
    httpBody.flatMap { String(data: $0, encoding: .utf8) }
  }
}

// MARK: - JSON

/// Returns `data` as JSON text with sorted keys, so that two JSON values can be compared as text.
func normalizedJSON(_ data: Data?) -> String? {
  guard let data,
        let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
        let normalized = try? JSONSerialization.data(
          withJSONObject: object,
          options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]
        ) else {
    return nil
  }
  return String(data: normalized, encoding: .utf8)
}

/// Asserts that `data` is the JSON value of `expected`, ignoring the order of the keys and the
/// whitespace.
func XCTAssertJSONEqual(_ data: Data?, _ expected: String, file: StaticString = #filePath,
                        line: UInt = #line) {
  guard let actual = normalizedJSON(data) else {
    XCTFail("Not JSON: \(data.map { String(decoding: $0, as: UTF8.self) } ?? "nil")",
            file: file, line: line)
    return
  }
  XCTAssertEqual(actual, normalizedJSON(Data(expected.utf8)), file: file, line: line)
}

// MARK: - Concurrency

/// A one-time event that tasks can wait for.
final class AsyncEvent: Sendable {
  private let state = UnfairLock(false)

  /// Whether ``signal()`` was called.
  var isSignaled: Bool {
    state.withLock { $0 }
  }

  /// Signals the event.
  func signal() {
    state.withLock { $0 = true }
  }

  /// Waits for the event, at most `timeout` seconds, and returns whether it was signaled.
  @discardableResult
  func wait(timeout: TimeInterval = 5) async -> Bool {
    await waitUntil(timeout: timeout) { self.isSignaled }
  }
}

/// Waits until `condition` is true, at most `timeout` seconds, and returns whether it became true.
func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
  let deadline = Date().addingTimeInterval(timeout)
  while !condition() {
    if Date() > deadline {
      return false
    }
    try? await Task.sleep(nanoseconds: 2_000_000)
  }
  return true
}

/// Records values from several tasks.
final class Recorder<Value: Sendable>: Sendable {
  private let state = UnfairLock<[Value]>([])

  func append(_ value: Value) {
    state.withLock { $0.append(value) }
  }

  var values: [Value] {
    state.withLock { $0 }
  }
}
