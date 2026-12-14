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

/// Tests the instances of `SQL`: the cache, the headers of `setHeaders(_:)`, the termination, and
/// the config.
final class SQLTests: XCTestCase {
  private static let productionURL = "https://firebasedataconnect.googleapis.com/v1/projects/p/" +
    "locations/l/services/s/postgrest"

  // MARK: - The cache of instances

  func testTheInstanceKeepsTheAppTheURLAndTheSchema() {
    let app = SQLTestValues.configureApp(deletedAfter: self)
    let config = ServiceConfig(serviceID: "s", location: "l", schemaName: "api")

    let sql = SQL.sql(app: app, config: config)

    XCTAssertTrue(sql.app === app)
    XCTAssertEqual(
      sql.restURL.absoluteString,
      "https://firebasedataconnect.googleapis.com/v1/projects/test-project/locations/l/" +
        "services/s/postgrest"
    )
    XCTAssertEqual(sql.schemaName, "api")
    XCTAssertEqual(sql.executor.serviceURL, sql.restURL)
  }

  func testTheDefaultSchemaIsNil() {
    let sql = SQL.sql(app: SQLTestValues.configureApp(deletedAfter: self),
                      config: SQLTestValues.config)

    XCTAssertNil(sql.schemaName)
  }

  func testEqualConfigsShareAnInstance() {
    let app = SQLTestValues.configureApp(deletedAfter: self)

    let first = SQL.sql(app: app, config: ServiceConfig(serviceID: "s", location: "l"))
    let second = SQL.sql(app: app, config: ServiceConfig(serviceID: "s", location: "l"))

    XCTAssertTrue(first === second)
  }

  func testConfigsThatDifferGiveDifferentInstances() throws {
    let app = SQLTestValues.configureApp(deletedAfter: self)
    let configs = [
      ServiceConfig(serviceID: "s", location: "l"),
      ServiceConfig(serviceID: "s2", location: "l"),
      ServiceConfig(serviceID: "s", location: "l2"),
      ServiceConfig(serviceID: "s", location: "l", schemaName: "public"),
      ServiceConfig(serviceID: "s", location: "l", schemaName: "api"),
      ServiceConfig(serviceID: "s", location: "l", host: "example.com"),
      ServiceConfig(serviceID: "s", location: "l", port: 8443),
      ServiceConfig(serviceID: "s", location: "l", host: "example.com", isSSLEnabled: false),
    ]

    let instances = configs.map { SQL.sql(app: app, config: $0) }

    XCTAssertEqual(Set(instances.map { ObjectIdentifier($0) }).count, configs.count)
    for (instance, config) in zip(instances, configs) {
      let url = try config.serviceURL(projectID: SQLTestValues.projectID).get()
      XCTAssertEqual(instance.restURL, url)
      XCTAssertEqual(instance.schemaName, config.schemaName)
    }
  }

  func testEachAppHasItsOwnInstances() {
    let firstApp = SQLTestValues.configureApp(deletedAfter: self)
    let secondApp = SQLTestValues.configureApp(deletedAfter: self)

    let first = SQL.sql(app: firstApp, config: SQLTestValues.config)
    let second = SQL.sql(app: secondApp, config: SQLTestValues.config)

    XCTAssertFalse(first === second)
    XCTAssertTrue(first.app === firstApp)
    XCTAssertTrue(second.app === secondApp)
  }

  func testAnAppConfiguredAgainWithTheSameNameGetsNewInstances() async throws {
    let name = SQLTestValues.uniqueAppName()
    FirebaseApp.configure(name: name, options: SQLTestValues.options())
    let first = try SQL.sql(app: XCTUnwrap(FirebaseApp.app(name: name)),
                            config: SQLTestValues.config)
    let deleted = await first.app.delete()
    XCTAssertTrue(deleted)
    let app = SQLTestValues.configureApp(name: name, deletedAfter: self)

    let second = SQL.sql(app: app, config: SQLTestValues.config)

    XCTAssertFalse(first === second)
    XCTAssertTrue(second.app === app)
    XCTAssertTrue(SQL.sql(app: app, config: SQLTestValues.config) === second)
  }

  func testTheProjectIDComesFromTheApp() {
    let app = SQLTestValues.configureApp(projectID: "other-project", deletedAfter: self)

    let sql = SQL.sql(app: app, config: SQLTestValues.config)

    XCTAssertEqual(
      sql.restURL.absoluteString,
      "https://firebasedataconnect.googleapis.com/v1/projects/other-project/" +
        "locations/us-central1/services/my-service/postgrest"
    )
  }

  func testTheDefaultAppIsUsedWithoutAnApp() throws {
    SQLTestValues.configureDefaultApp()
    let app = try XCTUnwrap(FirebaseApp.app())
    let config = ServiceConfig(serviceID: "default-app-service", location: "l")

    let sql = SQL.sql(config: config)

    XCTAssertTrue(sql.app === app)
    XCTAssertTrue(sql === SQL.sql(app: app, config: config))
  }

  func testConcurrentCallsWithTheSameConfigGetOneInstance() {
    let app = UncheckedSendable(value: SQLTestValues.configureApp(deletedAfter: self))
    let instances = Recorder<ObjectIdentifier>()

    DispatchQueue.concurrentPerform(iterations: 64) { _ in
      instances.append(ObjectIdentifier(SQL.sql(app: app.value, config: SQLTestValues.config)))
    }

    XCTAssertEqual(instances.values.count, 64)
    XCTAssertEqual(Set(instances.values).count, 1)
  }

  func testHostsThatDifferOnlyInCaseShareAnInstance() {
    let app = SQLTestValues.configureApp(deletedAfter: self)

    let upper = SQL.sql(app: app, config: ServiceConfig(
      serviceID: "s", location: "l", host: "LocalHost", port: 9399, isSSLEnabled: false
    ))
    let lower = SQL.sql(app: app, config: ServiceConfig(
      serviceID: "s", location: "l", host: "localhost", port: 9399, isSSLEnabled: false
    ))

    XCTAssertTrue(lower === upper)
    XCTAssertEqual(upper.restURL.host, "localhost")
  }

  func testIDsThatDifferOnlyInCaseGiveDifferentInstances() {
    let app = SQLTestValues.configureApp(deletedAfter: self)
    let configs = [
      ServiceConfig(serviceID: "service", location: "us-central1", schemaName: "api"),
      ServiceConfig(serviceID: "Service", location: "us-central1", schemaName: "api"),
      ServiceConfig(serviceID: "service", location: "US-CENTRAL1", schemaName: "api"),
      ServiceConfig(serviceID: "service", location: "us-central1", schemaName: "API"),
    ]

    let instances = configs.map { SQL.sql(app: app, config: $0) }

    XCTAssertEqual(Set(instances.map { ObjectIdentifier($0) }).count, configs.count)
  }

  // MARK: - terminate()

  func testTerminateRemovesTheInstanceFromTheCache() async throws {
    let app = SQLTestValues.configureApp(deletedAfter: self)
    let first = SQL.sql(app: app, config: SQLTestValues.config)

    await first.terminate()
    let second = SQL.sql(app: app, config: SQLTestValues.config)

    XCTAssertFalse(first === second)
    XCTAssertTrue(first.executor.isTerminated)
    XCTAssertFalse(second.executor.isTerminated)
    XCTAssertNoThrow(try second.setHeaders(["X-Request-Source": "sync"]))
  }

  func testTerminatingAnOldInstanceAgainKeepsItsReplacement() async {
    let app = SQLTestValues.configureApp(deletedAfter: self)
    let first = SQL.sql(app: app, config: SQLTestValues.config)
    await first.terminate()
    let second = SQL.sql(app: app, config: SQLTestValues.config)

    await first.terminate()

    XCTAssertTrue(SQL.sql(app: app, config: SQLTestValues.config) === second)
    XCTAssertFalse(second.executor.isTerminated)
  }

  func testTerminatingAnInstanceDoesNotTerminateTheOthers() async {
    let app = SQLTestValues.configureApp(deletedAfter: self)
    let first = SQL.sql(app: app, config: ServiceConfig(serviceID: "a", location: "l"))
    let second = SQL.sql(app: app, config: ServiceConfig(serviceID: "b", location: "l"))

    await first.terminate()

    XCTAssertFalse(second.executor.isTerminated)
    assertHeadersNotFrozen(second)
    XCTAssertTrue(SQL.sql(app: app, config: ServiceConfig(serviceID: "b", location: "l")) ===
      second)
  }

  func testDeletingTheAppTerminatesItsInstancesAtOnce() async throws {
    let name = SQLTestValues.uniqueAppName()
    FirebaseApp.configure(name: name, options: SQLTestValues.options())
    let app = try XCTUnwrap(FirebaseApp.app(name: name))
    let first = SQL.sql(app: app, config: SQLTestValues.config)
    let second = SQL.sql(app: app, config: ServiceConfig(serviceID: "other", location: "l"))
    let otherApp = SQL.sql(app: SQLTestValues.configureApp(deletedAfter: self),
                           config: SQLTestValues.config)

    let deleted = await app.delete()

    XCTAssertTrue(deleted)
    // The instances are terminated by the time the deletion returns.
    XCTAssertTrue(first.executor.isTerminated)
    XCTAssertTrue(second.executor.isTerminated)
    let headersError = syncSQLError { try first.setHeaders(["X-A": "1"]) }
    XCTAssertEqual(headersError?.code, FirebaseSQLError.Code.terminated)
    XCTAssertFalse(otherApp.executor.isTerminated)
    let error = await sqlError { try await first.from("todos").select().execute() }
    XCTAssertEqual(error?.code, FirebaseSQLError.Code.terminated)

    // The app that is configured again with the same name gets new instances.
    FirebaseApp.configure(name: name, options: SQLTestValues.options())
    let newApp = try XCTUnwrap(FirebaseApp.app(name: name))
    let replacement = SQL.sql(app: newApp, config: SQLTestValues.config)
    XCTAssertFalse(replacement === first)
    XCTAssertFalse(replacement.executor.isTerminated)
    _ = await newApp.delete()
  }

  func testADeletedAppIsRejected() async throws {
    let name = SQLTestValues.uniqueAppName()
    FirebaseApp.configure(name: name, options: SQLTestValues.options())
    let app = try XCTUnwrap(FirebaseApp.app(name: name))
    XCTAssertNil(SQL.deletedAppMessage(app))

    let deleted = await app.delete()

    XCTAssertTrue(deleted)
    XCTAssertEqual(SQL.deletedAppMessage(app), "The Firebase app named \"\(name)\" was deleted.")
    // The app configured again with that name is another app, and the deleted app stays deleted.
    let newApp = SQLTestValues.configureApp(name: name, deletedAfter: self)
    XCTAssertNil(SQL.deletedAppMessage(newApp))
    XCTAssertNotNil(SQL.deletedAppMessage(app))
    // An app that FirebaseCore never knew, which only tests can create, counts as deleted.
    XCTAssertNotNil(SQL.deletedAppMessage(SQLTestValues.makeApp()))
  }

  // MARK: - setHeaders(_:)

  /// Asserts that `sql` refuses other headers, because its headers are frozen.
  private func assertHeadersFrozen(_ sql: SQL, file: StaticString = #filePath,
                                   line: UInt = #line) {
    let error = syncSQLError({ try sql.setHeaders(["X-Frozen-Check": "1"]) }, file: file,
                             line: line)
    XCTAssertEqual(error?.code, FirebaseSQLError.Code.alreadyInitialized, file: file, line: line)
  }

  /// Asserts that `sql` accepts other headers, because its headers aren't frozen yet.
  private func assertHeadersNotFrozen(_ sql: SQL, file: StaticString = #filePath,
                                      line: UInt = #line) {
    XCTAssertNoThrow(try sql.setHeaders(["X-Frozen-Check": "1"]), file: file, line: line)
  }

  func testANewInstanceSendsNoCustomHeader() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.from("todos").select())

    XCTAssertEqual(request.headerNames,
                   ["x-client-version", "x-firebase-gmpid", "x-goog-api-client"])
  }

  func testSetHeadersReplacesTheHeadersOfTheEarlierCalls() async throws {
    let fixture = SQLFixture()

    try fixture.sql.setHeaders(["X-A": "1", "X-B": "2"])
    try fixture.sql.setHeaders(["X-C": "3"])
    let request = try await fixture.send(fixture.sql.from("todos").select())

    XCTAssertNil(request.header("X-A"))
    XCTAssertNil(request.header("X-B"))
    XCTAssertEqual(request.header("X-C"), "3")
  }

  func testSetHeadersWithAnEmptyDictionaryRemovesTheHeaders() async throws {
    let fixture = SQLFixture()

    try fixture.sql.setHeaders(["X-A": "1"])
    try fixture.sql.setHeaders([:])
    let request = try await fixture.send(fixture.sql.from("todos").select())

    XCTAssertNil(request.header("X-A"))
  }

  func testNamesThatDifferOnlyInCaseAreOneHeader() async throws {
    let fixture = SQLFixture()

    try fixture.sql.setHeaders(["X-A": "1", "x-a": "2"])
    let request = try await fixture.send(fixture.sql.from("todos").select())

    XCTAssertEqual(request.headerNames.filter { $0 == "x-a" }.count, 1)
    XCTAssertEqual(request.header("X-A"), "2")
  }

  func testSetHeadersRejectsTheReservedHeadersInAnyCase() {
    let sql = SQLFixture().sql
    let names = [
      "x-firebase-auth-token", "Authorization", "X-Firebase-AppCheck", "X-GOOG-API-CLIENT",
      "x-client-version", "X-Firebase-GMPID", "accept-profile", "Content-Profile",
      "x-retry-count", "X-Firebase-SqlConnect-Affinity", "x-goog-request-params",
      "x-firebase-client", "X-FIREBASE-CLIENT-LOG-TYPE",
    ]

    for name in names {
      let error = syncSQLError { try sql.setHeaders(["X-Allowed": "1", name: "value"]) }

      XCTAssertEqual(error?.code, FirebaseSQLError.Code.reservedHeader)
      XCTAssertEqual(error?.category, .client)
      XCTAssertTrue(
        error?.message.hasPrefix(
          "The header \"\(name)\" is reserved by Firebase SQL and cannot be set with " +
            "setHeaders(_:). The reserved headers, compared ignoring case, are accept-profile, " +
            "authorization, content-profile,"
        ) ?? false,
        error?.message ?? ""
      )
    }
    XCTAssertEqual(Set(names.map { $0.lowercased() }), HTTPHeaders.reserved)
    assertHeadersNotFrozen(sql)
  }

  func testSetHeadersRejectsInvalidNamesAndValues() {
    let sql = SQLFixture().sql

    for name in ["", "Bad Name", "X:Y", "X-é", "X\nY", " Authorization", "Authorization\t"] {
      let error = syncSQLError { try sql.setHeaders([name: "value"]) }

      XCTAssertEqual(
        error?.message,
        "The header name \"\(name)\" passed to setHeaders(_:) is not a valid HTTP header name."
      )
    }
    for value in ["a\nb", "a\r\nb", "a\u{0}b"] {
      let error = syncSQLError { try sql.setHeaders(["X-A": value]) }

      XCTAssertEqual(
        error?.message,
        "The value of the header \"X-A\" passed to setHeaders(_:) contains a line break or a " +
          "null character."
      )
    }
  }

  func testARejectedCallOfSetHeadersKeepsTheHeaders() async throws {
    let fixture = SQLFixture()
    try fixture.sql.setHeaders(["X-A": "1"])

    XCTAssertThrowsError(try fixture.sql.setHeaders(["X-A": "2", "Authorization": "Bearer x"]))
    let request = try await fixture.send(fixture.sql.from("todos").select())

    XCTAssertEqual(request.header("X-A"), "1")
    XCTAssertNil(request.header("Authorization"))
  }

  func testFromAndRpcFreezeTheHeaders() throws {
    let fromSQL = SQLFixture().sql
    let rpcSQL = SQLFixture().sql
    let rpcWithParamsSQL = SQLFixture().sql
    let invalidTableSQL = SQLFixture().sql

    _ = fromSQL.from("todos")
    _ = rpcSQL.rpc("f")
    _ = try rpcWithParamsSQL.rpc("f", params: ["a": 1])
    _ = invalidTableSQL.from("")

    assertHeadersFrozen(fromSQL)
    assertHeadersFrozen(rpcSQL)
    assertHeadersFrozen(rpcWithParamsSQL)
    assertHeadersFrozen(invalidTableSQL)
  }

  func testAFunctionCallWithInvalidArgumentsDoesNotFreezeTheHeaders() {
    let sql = SQLFixture().sql

    XCTAssertThrowsError(try sql.rpc("f", params: [1, 2]))
    XCTAssertThrowsError(try sql.rpc("f", params: ["x": Double.nan]))

    assertHeadersNotFrozen(sql)
  }

  func testSetHeadersOnATerminatedInstanceThrowsTerminated() async {
    let sql = SQLFixture().sql

    await sql.terminate()

    // Whatever the headers: other headers, the headers of the instance, which are empty, a
    // reserved header, and a header that HTTP does not allow.
    let allHeaders: [[String: String]] = [
      ["X-A": "1"], [:], ["Authorization": "Bearer x"], ["Bad Name": "value"],
    ]
    for headers in allHeaders {
      let error = syncSQLError { try sql.setHeaders(headers) }
      XCTAssertEqual(error?.code, FirebaseSQLError.Code.terminated, "\(headers)")
      XCTAssertEqual(error?.category, .client, "\(headers)")
      XCTAssertNil(error?.status, "\(headers)")
    }
  }

  func testOtherHeadersThrowOnceTheInstanceIsInUse() async throws {
    let fixture = SQLFixture()
    try fixture.sql.setHeaders(["X-A": "1"])
    _ = fixture.sql.from("todos")

    let error = syncSQLError { try fixture.sql.setHeaders(["X-A": "2"]) }
    let removal = syncSQLError { try fixture.sql.setHeaders([:]) }
    let request = try await fixture.send(fixture.sql.from("todos").select())

    XCTAssertEqual(error, FirebaseSQLError(
      message: "The headers of this SQL instance can no longer change, because the instance was " +
        "already used by from() or rpc(). Call setHeaders(_:) before the first call of " +
        "from() or rpc(), or set a header for one request with setHeader(name:value:).",
      category: .client,
      code: FirebaseSQLError.Code.alreadyInitialized
    ))
    XCTAssertEqual(removal?.code, FirebaseSQLError.Code.alreadyInitialized)
    XCTAssertEqual(request.header("X-A"), "1")
  }

  func testEqualHeadersHaveNoEffectOnceTheInstanceIsInUse() throws {
    let sql = SQLFixture().sql
    try sql.setHeaders(["X-Request-Source": "sync", "X-Tenant": "acme"])
    _ = sql.from("todos")

    XCTAssertNoThrow(try sql.setHeaders(["x-request-source": " sync ", "X-TENANT": "acme"]))
    assertHeadersFrozen(sql)

    let empty = SQLFixture().sql
    _ = empty.rpc("f")
    XCTAssertNoThrow(try empty.setHeaders([:]))
  }

  func testAReservedHeaderIsRejectedAlsoOnceTheInstanceIsInUse() {
    let sql = SQLFixture().sql
    _ = sql.from("todos")

    let error = syncSQLError { try sql.setHeaders(["Authorization": "Bearer x"]) }

    XCTAssertEqual(error?.code, FirebaseSQLError.Code.reservedHeader)
  }

  func testTheHeadersAreCaseInsensitiveAndKeepTheOrderOfTheirFirstSet() {
    var headers = HTTPHeaders()

    headers["Content-Type"] = "a"
    headers["X-B"] = "b"
    headers["content-type"] = "c"

    XCTAssertEqual(headers["CONTENT-TYPE"], "c")
    XCTAssertEqual(headers.map(\.name), ["content-type", "X-B"])
    headers["x-b"] = nil
    XCTAssertEqual(headers.map(\.name), ["content-type"])
    XCTAssertFalse(headers.isEmpty)
    XCTAssertEqual(HTTPHeaders(["X-A": " 1 ", "x-b": "2"]).normalized, ["x-a": "1", "x-b": "2"])
    XCTAssertTrue(HTTPHeaders.isPrefer("PREFER"))
    XCTAssertFalse(HTTPHeaders.isPrefer("Preference-Applied"))
  }

  // MARK: - ServiceConfig

  func testTheDefaultConfigNamesTheProductionService() throws {
    let config = ServiceConfig(serviceID: "s", location: "l")

    XCTAssertEqual(config.serviceID, "s")
    XCTAssertEqual(config.location, "l")
    XCTAssertNil(config.schemaName)
    XCTAssertEqual(config.host, "firebasedataconnect.googleapis.com")
    XCTAssertEqual(config.port, 443)
    XCTAssertTrue(config.isSSLEnabled)
    XCTAssertEqual(try config.serviceURL(projectID: "p").get().absoluteString, Self.productionURL)
  }

  func testTheHostThePortAndSslGiveTheURL() throws {
    let path = "/v1/projects/p/locations/l/services/s/postgrest"
    let cases: [(ServiceConfig, String)] = [
      (ServiceConfig(serviceID: "s", location: "l", host: "127.0.0.1", port: 9399,
                     isSSLEnabled: false), "http://127.0.0.1:9399" + path),
      (ServiceConfig(serviceID: "s", location: "l", host: "localhost", port: 80,
                     isSSLEnabled: false), "http://localhost" + path),
      (ServiceConfig(serviceID: "s", location: "l", host: "localhost", port: 443,
                     isSSLEnabled: false), "http://localhost:443" + path),
      (ServiceConfig(serviceID: "s", location: "l", host: "example.com", port: 80),
       "https://example.com:80" + path),
      (ServiceConfig(serviceID: "s", location: "l", host: "[::1]", port: 9399,
                     isSSLEnabled: false), "http://[::1]:9399" + path),
      (ServiceConfig(serviceID: "s", location: "l", host: "10.0.2.2", port: 65535,
                     isSSLEnabled: false), "http://10.0.2.2:65535" + path),
      (ServiceConfig(serviceID: "s", location: "l", host: "LocalHost", port: 9399,
                     isSSLEnabled: false), "http://localhost:9399" + path),
      (ServiceConfig(serviceID: "s", location: "l", host: "[::A]", port: 9399,
                     isSSLEnabled: false), "http://[::a]:9399" + path),
    ]

    for (config, url) in cases {
      XCTAssertEqual(try config.serviceURL(projectID: "p").get().absoluteString, url)
    }
  }

  func testTheIDsAreEncodedAsPathSegments() throws {
    let config = ServiceConfig(serviceID: "my service", location: "us/central")

    let url = try config.serviceURL(projectID: "p q").get()

    XCTAssertEqual(
      url.absoluteString,
      "https://firebasedataconnect.googleapis.com/v1/projects/p%20q/locations/us%2Fcentral/" +
        "services/my%20service/postgrest"
    )
  }

  func testWhitespaceInTheIDsIsKept() throws {
    let config = ServiceConfig(serviceID: " s ", location: "l")

    let url = try config.serviceURL(projectID: "p").get()

    XCTAssertTrue(url.absoluteString.hasSuffix("/services/%20s%20/postgrest"), url.absoluteString)
  }

  func testInvalidConfigsAreRejected() {
    let cases: [(ServiceConfig, String)] = [
      (ServiceConfig(serviceID: "", location: "l"),
       "ServiceConfig.serviceID must not be empty."),
      (ServiceConfig(serviceID: "s", location: ""),
       "ServiceConfig.location must not be empty."),
      (ServiceConfig(serviceID: "s", location: "l", schemaName: ""),
       "ServiceConfig.schemaName must not be empty; use nil for the default schema."),
      (ServiceConfig(serviceID: "s", location: "l", port: 0),
       "ServiceConfig.port must be from 1 to 65535, but is 0."),
      (ServiceConfig(serviceID: "s", location: "l", port: 65536),
       "ServiceConfig.port must be from 1 to 65535, but is 65536."),
      (ServiceConfig(serviceID: "s", location: "l", port: -1),
       "ServiceConfig.port must be from 1 to 65535, but is -1."),
      (ServiceConfig(serviceID: "s", location: "l", isSSLEnabled: false),
       "ServiceConfig.isSSLEnabled can be false only with a host other than " +
         "firebasedataconnect.googleapis.com, such as a local server."),
      (ServiceConfig(serviceID: "s", location: "l",
                     host: "FirebaseDataConnect.googleapis.com", isSSLEnabled: false),
       "ServiceConfig.isSSLEnabled can be false only with a host other than " +
         "firebasedataconnect.googleapis.com, such as a local server."),
    ]

    for (config, message) in cases {
      guard case let .failure(error) = config.serviceURL(projectID: "p") else {
        XCTFail("\(config) was accepted")
        continue
      }
      XCTAssertEqual(error, FirebaseSQLError(message: message, category: .client,
                                             code: FirebaseSQLError.Code.invalidArgument))
    }
  }

  func testTheHostMustBeAHostNameOrAnIPAddress() {
    let hosts = [
      "", "https://example.com", "example.com:443", "example.com/path", "two words",
      "example.com?x", "example.com#x", "user@example.com", "[::1", "exa\nmple.com",
    ]

    for host in hosts {
      let config = ServiceConfig(serviceID: "s", location: "l", host: host)
      guard case let .failure(error) = config.serviceURL(projectID: "p") else {
        XCTFail("The host \"\(host)\" was accepted")
        continue
      }
      XCTAssertEqual(error.code, FirebaseSQLError.Code.invalidArgument)
      XCTAssertTrue(
        error.message.hasPrefix("ServiceConfig.host must be a host name or an IP address"),
        error.message
      )
      XCTAssertTrue(error.message.contains("but is \"\(host)\""), error.message)
    }
  }

  func testConfigsWithEqualPropertiesAreEqual() {
    let config = ServiceConfig(serviceID: "s", location: "l", schemaName: "api",
                               host: "localhost", port: 9399, isSSLEnabled: false)
    let equal = ServiceConfig(serviceID: "s", location: "l", schemaName: "api",
                              host: "localhost", port: 9399, isSSLEnabled: false)
    let different = [
      ServiceConfig(serviceID: "t", location: "l", schemaName: "api", host: "localhost",
                    port: 9399, isSSLEnabled: false),
      ServiceConfig(serviceID: "s", location: "m", schemaName: "api", host: "localhost",
                    port: 9399, isSSLEnabled: false),
      ServiceConfig(serviceID: "s", location: "l", schemaName: nil, host: "localhost",
                    port: 9399, isSSLEnabled: false),
      ServiceConfig(serviceID: "s", location: "l", schemaName: "api", host: "127.0.0.1",
                    port: 9399, isSSLEnabled: false),
      ServiceConfig(serviceID: "s", location: "l", schemaName: "api", host: "localhost",
                    port: 9400, isSSLEnabled: false),
      ServiceConfig(serviceID: "s", location: "l", schemaName: "api", host: "localhost",
                    port: 9399, isSSLEnabled: true),
    ]

    XCTAssertEqual(config, equal)
    XCTAssertEqual(config.hashValue, equal.hashValue)
    for other in different {
      XCTAssertNotEqual(config, other)
    }
    XCTAssertEqual(Set([config, equal] + different).count, 1 + different.count)
  }
}
