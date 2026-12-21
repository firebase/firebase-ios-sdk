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

/// Tests how requests are sent: the headers, the tokens, the retries, the errors, the termination,
/// and the cancellation.
final class ExecutorTests: XCTestCase {
  private static let notSingular =
    #"{"code":"PGRST116","message":"Cannot coerce the result to a single JSON object","#

  /// The `406` of PostgREST for a request with `Accept: application/vnd.pgrst.object+json` that
  /// returns `rows` rows.
  private static func notSingularResponse(rows: Int) -> FakeResponse {
    .json(notSingular + #""details":"The result contains \#(rows) rows","hint":null}"#,
          status: 406)
  }

  // MARK: - Headers

  func testARequestWithoutTokensCarriesOnlyTheTelemetryHeaders() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.from("todos").select())

    XCTAssertEqual(request.headerNames,
                   ["x-client-version", "x-firebase-gmpid", "x-goog-api-client"])
  }

  func testTheTelemetryHeadersNameTheVersionsAndTheApp() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.from("todos").select())

    let version = FirebaseVersion()
    XCTAssertEqual(request.header("x-goog-api-client"), SQLConstants.apiClientHeaderValue)
    XCTAssertTrue(SQLConstants.apiClientHeaderValue.hasPrefix("gl-swift/6."))
    XCTAssertTrue(SQLConstants.apiClientHeaderValue.hasSuffix(" fire/\(version)"))
    XCTAssertEqual(request.header("x-client-version"), "ios/\(version)")
    XCTAssertEqual(request.header("x-firebase-gmpid"), SQLTestValues.appID)
  }

  func testNoAppIDIsSentWithoutAnAppID() async throws {
    let fixture = SQLFixture(app: SQLTestValues.makeApp(appID: ""))

    let request = try await fixture.send(fixture.sql.from("todos").select())

    XCTAssertNil(request.header("x-firebase-gmpid"))
  }

  func testTheTelemetryHeadersAreNotSentWhileTheAppDisallowsDataCollection() async throws {
    let app = SQLTestValues.makeApp()
    app.isDataCollectionDefaultEnabled = false
    let fixture = SQLFixture(app: app, auth: AuthInteropFake(token: "auth-token"),
                             appCheck: AppCheckInteropFake(token: "app-check-token"))

    let request = try await fixture.send(fixture.sql.from("todos").select())

    // The tokens don't depend on data collection.
    XCTAssertEqual(request.headerNames, ["x-firebase-appcheck", "x-firebase-auth-token"])
  }

  func testEachRequestReadsWhetherTheAppAllowsDataCollection() async throws {
    let app = SQLTestValues.makeApp()
    let fixture = SQLFixture(app: app)

    app.isDataCollectionDefaultEnabled = false
    let disallowed = try await fixture.send(fixture.sql.from("todos").select())
    app.isDataCollectionDefaultEnabled = true
    let allowed = try await fixture.send(fixture.sql.from("todos").select())

    XCTAssertEqual(disallowed.headerNames, [])
    XCTAssertEqual(allowed.headerNames,
                   ["x-client-version", "x-firebase-gmpid", "x-goog-api-client"])
  }

  func testEachAttemptHasTheTimeoutAndIgnoresTheCache() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(fixture.sql.from("todos").select())

    XCTAssertEqual(request.timeoutInterval, 100)
    XCTAssertEqual(SQLConstants.attemptTimeout, 100)
    XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
  }

  // MARK: - Timeouts

  func testTimeoutSetsTheTimeoutOfEachAttempt() async throws {
    let transport = TransportFake(responses: [.unavailable])
    let fixture = SQLFixture(transport: transport)

    _ = try await fixture.sql.from("todos").select().timeout(10).execute()

    XCTAssertEqual(transport.requests.map(\.timeoutInterval), [10, 10])
  }

  func testTheLastTimeoutWinsOnAFilterBuilderAndOnATransformBuilder() async throws {
    let fixture = SQLFixture()

    let filter = try await fixture.send(
      fixture.sql.from("todos").select().timeout(5).timeout(7.5)
    )
    let transform = try await fixture.send(
      fixture.sql.from("todos").select().timeout(5).single().timeout(2.5)
    )
    let call = try await fixture.send(fixture.sql.rpc("f").timeout(30))

    XCTAssertEqual(filter.timeoutInterval, 7.5)
    XCTAssertEqual(transform.timeoutInterval, 2.5)
    XCTAssertEqual(call.timeoutInterval, 30)
  }

  func testTimeoutRejectsANumberOfSecondsThatIsNotPositive() async throws {
    let fixture = SQLFixture()
    let cases: [(TimeInterval, String)] = [
      (0, "0.0"), (-1, "-1.0"), (.nan, "nan"), (.infinity, "inf"), (-.infinity, "-inf"),
    ]

    for (interval, text) in cases {
      let filter = await fixture.rejection(fixture.sql.from("todos").select().timeout(interval))
      let transform = await fixture.rejection(
        fixture.sql.from("todos").select().single().timeout(interval)
      )

      let message = "timeout() needs a positive number of seconds, but is \(text)."
      XCTAssertEqual(filter?.message, message)
      XCTAssertEqual(transform?.message, message)
    }
  }

  func testContentTypeIsAddedToTheWritesOnly() async throws {
    let fixture = SQLFixture()
    let writes: [any ExecutableBuilder] = try [
      fixture.sql.from("todos").insert(NewTodo(title: "a", done: false)),
      fixture.sql.from("todos").update(["done": true]),
      fixture.sql.from("todos").delete(),
      fixture.sql.rpc("f"),
    ]
    let reads: [any ExecutableBuilder] = [
      fixture.sql.from("todos").select(),
      fixture.sql.from("todos").select(head: true),
      fixture.sql.rpc("f", get: true),
      fixture.sql.rpc("f", head: true),
    ]

    for write in writes {
      let request = try await fixture.send(write)
      XCTAssertEqual(request.header("Content-Type"), "application/json", request.httpMethod ?? "")
    }
    for read in reads {
      let request = try await fixture.send(read)
      XCTAssertNil(request.header("Content-Type"), request.httpMethod ?? "")
    }
  }

  func testTheContentTypeOfTheRequestIsKept() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").insert(NewTodo(title: "a", done: false))
        .setHeader(name: "content-type", value: "application/json; charset=utf-8")
    )

    XCTAssertEqual(request.header("Content-Type"), "application/json; charset=utf-8")
    XCTAssertEqual(request.headerNames.filter { $0 == "content-type" }.count, 1)
  }

  // MARK: - Headers of the instance

  func testTheHeadersOfTheInstanceAreSentWithEveryRequest() async throws {
    let fixture = SQLFixture(settings: SQLSettings(headers: [
      "X-Request-Source": "sync", "X-Tenant": "acme",
    ]))

    let read = try await fixture.send(fixture.sql.from("todos").select())
    let write = try await fixture.send(fixture.sql.from("todos").delete())
    let call = try await fixture.send(fixture.sql.rpc("f"))

    for request in [read, write, call] {
      XCTAssertEqual(request.header("X-Request-Source"), "sync")
      XCTAssertEqual(request.header("X-Tenant"), "acme")
    }
  }

  func testTheHeadersOfTheRequestWinOverThoseOfTheInstanceInAnyCase() async throws {
    let fixture = SQLFixture(settings: SQLSettings(headers: [
      "x-source": "instance", "X-Other": "kept",
    ]))

    let request = try await fixture.send(
      fixture.sql.from("todos").select().setHeader(name: "X-SOURCE", value: "request")
    )

    XCTAssertEqual(request.header("x-source"), "request")
    XCTAssertEqual(request.headerNames.filter { $0 == "x-source" }.count, 1)
    XCTAssertEqual(request.header("X-Other"), "kept")
  }

  func testThePreferencesOfTheInstanceComeAfterThoseOfTheRequest() async throws {
    let fixture = SQLFixture(settings: SQLSettings(headers: ["Prefer": "timezone=UTC"]))
    let insert = try fixture.sql.from("todos").insert(NewTodo(title: "a", done: false))

    let computed = try await fixture.send(insert.select())
    let custom = try await fixture.send(
      insert.select().setHeader(name: "prefer", value: "tx=commit")
    )
    let instanceOnly = try await fixture.send(fixture.sql.from("todos").select())

    XCTAssertEqual(computed.header("Prefer"), "return=representation,timezone=UTC")
    XCTAssertEqual(custom.header("Prefer"), "tx=commit,return=representation,timezone=UTC")
    XCTAssertEqual(instanceOnly.header("Prefer"), "timezone=UTC")
  }

  func testTheAcceptHeaderOfTheSDKWinsOverThatOfTheInstance() async throws {
    let fixture = SQLFixture(settings: SQLSettings(headers: [
      "Accept": "text/plain", "Content-Type": "text/csv",
    ]))

    let single = try await fixture.send(fixture.sql.from("todos").select().single())
    let plain = try await fixture.send(fixture.sql.from("todos").select())
    let insert = try await fixture.send(
      fixture.sql.from("todos").insert(NewTodo(title: "a", done: false))
    )

    XCTAssertEqual(single.header("Accept"), "application/vnd.pgrst.object+json")
    XCTAssertEqual(plain.header("Accept"), "text/plain")
    XCTAssertEqual(insert.header("Content-Type"), "text/csv")
  }

  // MARK: - Tokens

  func testTheTokensAreSentInTheirHeaders() async throws {
    let fixture = SQLFixture(auth: AuthInteropFake(token: "auth-token"),
                             appCheck: AppCheckInteropFake(token: "app-check-token"))

    let request = try await fixture.send(fixture.sql.from("todos").select())

    XCTAssertEqual(request.header("x-firebase-auth-token"), "auth-token")
    XCTAssertEqual(request.header("X-Firebase-AppCheck"), "app-check-token")
    XCTAssertNil(request.header("Authorization"))
  }

  func testARequestWithoutASignedInUserIsSentWithoutAnAuthToken() async throws {
    let auth = AuthInteropFake(token: nil)
    let fixture = SQLFixture(auth: auth)

    let request = try await fixture.send(fixture.sql.from("todos").select())

    XCTAssertNil(request.header("x-firebase-auth-token"))
    XCTAssertEqual(auth.calls, [false])
  }

  func testAnAuthErrorStopsTheRequest() async throws {
    let fixture = SQLFixture(auth: AuthInteropFake(token: "token", error: AuthErrorFake()))

    let error = await thrownError { try await fixture.sql.from("todos").select().execute() }

    XCTAssertEqual(error as? AuthErrorFake, AuthErrorFake(), "\(String(describing: error))")
    XCTAssertEqual(fixture.transport.requests.count, 0)
  }

  func testAnAppCheckErrorSendsThePlaceholderToken() async throws {
    let fixture = SQLFixture(appCheck: AppCheckInteropFake(error: AppCheckErrorFake()))

    let request = try await fixture.send(fixture.sql.from("todos").select())

    XCTAssertEqual(request.header("X-Firebase-AppCheck"), AppCheckInteropFake.placeholderToken)
  }

  func testEmptyTokensAreNotSent() async throws {
    let transport = TransportFake(defaultResponse: .unauthenticated)
    let fixture = SQLFixture(transport: transport, auth: AuthInteropFake(token: ""),
                             appCheck: AppCheckInteropFake(token: ""))

    let error = await sqlError { try await fixture.sql.from("todos").select().execute() }

    XCTAssertEqual(error?.status, 401)
    XCTAssertEqual(transport.requests.count, 1, "A request without tokens is not sent again")
    XCTAssertNil(transport.requests.first?.header("x-firebase-auth-token"))
    XCTAssertNil(transport.requests.first?.header("X-Firebase-AppCheck"))
  }

  func testTheTokensAreRefusedOverPlainHTTPToAHostThatIsNotALoopbackHost() async throws {
    for host in ["10.0.2.2", "dev.example.com"] {
      let config = ServiceConfig(serviceID: "s", location: "l", host: host, port: 9399,
                                 isSSLEnabled: false)
      let providers: [(AuthInteropFake?, AppCheckInteropFake?)] = [
        (AuthInteropFake(token: "auth-token"), nil),
        (nil, AppCheckInteropFake(token: "app-check-token")),
        (AuthInteropFake(token: nil), AppCheckInteropFake(token: "app-check-token")),
      ]

      for (auth, appCheck) in providers {
        let fixture = SQLFixture(config: config, auth: auth, appCheck: appCheck)

        let error = await sqlError { try await fixture.sql.from("todos").select().execute() }

        XCTAssertEqual(error, FirebaseSQLError(
          message: "Firebase SQL refuses to send the Firebase Authentication and App Check " +
            "tokens over plain HTTP to \(host), which is not a loopback host. Use HTTPS " +
            "(isSSLEnabled: true), or a loopback host such as localhost.",
          category: .client,
          code: FirebaseSQLError.Code.invalidArgument
        ))
        XCTAssertEqual(fixture.transport.requests.count, 0, host)
      }
    }
  }

  func testTheTokensAreSentOverPlainHTTPToALoopbackHost() async throws {
    for host in ["localhost", "LocalHost", "127.0.0.1", "[::1]"] {
      let config = ServiceConfig(serviceID: "s", location: "l", host: host, port: 9399,
                                 isSSLEnabled: false)
      let fixture = SQLFixture(config: config, auth: AuthInteropFake(token: "auth-token"),
                               appCheck: AppCheckInteropFake(token: "app-check-token"))

      let request = try await fixture.send(fixture.sql.from("todos").select())

      XCTAssertEqual(request.url?.scheme, "http", host)
      XCTAssertEqual(request.header("x-firebase-auth-token"), "auth-token", host)
      XCTAssertEqual(request.header("X-Firebase-AppCheck"), "app-check-token", host)
    }
  }

  func testARequestWithoutTokensIsSentOverPlainHTTPToAnyHost() async throws {
    let config = ServiceConfig(serviceID: "s", location: "l", host: "10.0.2.2", port: 9399,
                               isSSLEnabled: false)
    let fixture = SQLFixture(config: config, auth: AuthInteropFake(token: nil))

    let request = try await fixture.send(fixture.sql.from("todos").select())

    XCTAssertEqual(
      request.url?.absoluteString,
      "http://10.0.2.2:9399/v1/projects/test-project/locations/l/services/s/postgrest/todos?" +
        "select=%2A"
    )
    XCTAssertNil(request.header("x-firebase-auth-token"))
  }

  // MARK: - 401

  func testA401IsSentAgainWithARefreshedToken() async throws {
    let auth = AuthInteropFake(token: "old-token", refreshes: [.success("new-token")])
    let transport = TransportFake(responses: [.unauthenticated])
    let fixture = SQLFixture(transport: transport, auth: auth)

    let result = try await fixture.sql.from("todos").select().execute()

    XCTAssertEqual(result.status, 200)
    XCTAssertEqual(transport.requests.map { $0.header("x-firebase-auth-token") },
                   ["old-token", "new-token"])
    XCTAssertEqual(auth.calls, [false, true, false])
  }

  func testA401AfterTheRefreshIsThrown() async throws {
    let auth = AuthInteropFake(token: "old-token", refreshes: [.success("new-token")])
    let transport = TransportFake(defaultResponse: .unauthenticated)
    let fixture = SQLFixture(transport: transport, auth: auth)

    let error = await sqlError { try await fixture.sql.from("todos").select().execute() }

    XCTAssertEqual(error, FirebaseSQLError(message: "The token is not valid.", category: .platform,
                                           code: "UNAUTHENTICATED", status: 401,
                                           details: "Unauthorized"))
    XCTAssertEqual(transport.requests.count, 2)
  }

  func testA401WithoutATokenIsNotSentAgain() async throws {
    for auth in [nil, AuthInteropFake(token: nil)] {
      let transport = TransportFake(defaultResponse: .unauthenticated)
      let fixture = SQLFixture(transport: transport, auth: auth)

      let error = await sqlError { try await fixture.sql.from("todos").select().execute() }

      XCTAssertEqual(error?.status, 401)
      XCTAssertEqual(transport.requests.count, 1)
      XCTAssertEqual(auth?.forcedRefreshCount ?? 0, 0)
    }
  }

  func testA401ForADatabaseErrorIsNotSentAgain() async throws {
    let auth = AuthInteropFake(token: "token", refreshes: [.success("new-token")])
    let appCheck = AppCheckInteropFake(token: "app-check", refreshedTokens: ["new-app-check"])
    let transport = TransportFake(defaultResponse: .json(
      #"{"code":"42501","message":"permission denied for table todos","details":null,"hint":null}"#,
      status: 401
    ))
    let fixture = SQLFixture(transport: transport, auth: auth, appCheck: appCheck)

    let error = await sqlError { try await fixture.sql.from("todos").select().execute() }

    XCTAssertEqual(error, FirebaseSQLError(message: "permission denied for table todos",
                                           category: .postgrest, code: "42501", status: 401,
                                           details: "Unauthorized"))
    XCTAssertEqual(transport.requests.count, 1)
    XCTAssertEqual(auth.forcedRefreshCount, 0)
    XCTAssertEqual(appCheck.forcedRefreshCount, 0)
  }

  func testA401ForATokenErrorOfPostgrestRefreshesOnlyTheAuthToken() async throws {
    for code in ["PGRST301", "PGRST303"] {
      let auth = AuthInteropFake(token: "old-token", refreshes: [.success("new-token")])
      let appCheck = AppCheckInteropFake(token: "app-check-1", refreshedTokens: ["app-check-2"])
      let transport = TransportFake(responses: [
        .json(#"{"code":"\#(code)","message":"JWT expired"}"#, status: 401),
      ])
      let fixture = SQLFixture(transport: transport, auth: auth, appCheck: appCheck)

      let result = try await fixture.sql.from("todos").select().execute()

      XCTAssertEqual(result.status, 200, code)
      XCTAssertEqual(transport.requests.map { $0.header("x-firebase-auth-token") },
                     ["old-token", "new-token"], code)
      XCTAssertEqual(transport.requests.map { $0.header("X-Firebase-AppCheck") },
                     ["app-check-1", "app-check-1"], code)
      XCTAssertEqual(appCheck.forcedRefreshCount, 0, code)
    }
  }

  func testA401OfTheServiceRefreshesTheAppCheckTokenToo() async throws {
    let auth = AuthInteropFake(token: "old-token", refreshes: [.success("new-token")])
    let appCheck = AppCheckInteropFake(token: "app-check-1", refreshedTokens: ["app-check-2"])
    let transport = TransportFake(responses: [.unauthenticated])
    let fixture = SQLFixture(transport: transport, auth: auth, appCheck: appCheck)

    _ = try await fixture.sql.from("todos").select().execute()

    XCTAssertEqual(transport.requests.map { $0.header("x-firebase-auth-token") },
                   ["old-token", "new-token"])
    XCTAssertEqual(transport.requests.map { $0.header("X-Firebase-AppCheck") },
                   ["app-check-1", "app-check-2"])
    XCTAssertEqual(appCheck.calls, [false, true, false])
  }

  func testA401WhoseBodyIsNotAPostgrestErrorRefreshesBothTokens() async throws {
    // Without a string code, or with an OAuth-style error or a string status, the body doesn't
    // come from PostgREST, so the rejected token can be either of them.
    let bodies = [
      #"{"error":"invalid_token","code":"oauth_401"}"#,
      #"{"code":"oauth_401","status":"UNAUTHENTICATED"}"#,
      #"{"message":"Unauthorized"}"#,
    ]
    for body in bodies {
      let auth = AuthInteropFake(token: "old-token", refreshes: [.success("new-token")])
      let appCheck = AppCheckInteropFake(token: "app-check-1", refreshedTokens: ["app-check-2"])
      let transport = TransportFake(responses: [.json(body, status: 401)])
      let fixture = SQLFixture(transport: transport, auth: auth, appCheck: appCheck)

      let result = try await fixture.sql.from("todos").select().execute()

      XCTAssertEqual(result.status, 200, body)
      XCTAssertEqual(transport.requests.map { $0.header("x-firebase-auth-token") },
                     ["old-token", "new-token"], body)
      XCTAssertEqual(transport.requests.map { $0.header("X-Firebase-AppCheck") },
                     ["app-check-1", "app-check-2"], body)
    }
  }

  func testARequestWithOnlyAnAppCheckTokenIsSentAgainWithARefreshedOne() async throws {
    let appCheck = AppCheckInteropFake(token: "app-check-1", refreshedTokens: ["app-check-2"])
    let transport = TransportFake(responses: [.unauthenticated])
    let fixture = SQLFixture(transport: transport, appCheck: appCheck)

    let result = try await fixture.sql.from("todos").select().execute()

    XCTAssertEqual(result.status, 200)
    XCTAssertEqual(transport.requests.map { $0.header("X-Firebase-AppCheck") },
                   ["app-check-1", "app-check-2"])
    XCTAssertEqual(transport.requests.map { $0.header("x-firebase-auth-token") }, [nil, nil])
  }

  func testAWriteIsSentAgainAfterA401() async throws {
    let auth = AuthInteropFake(token: "old-token", refreshes: [.success("new-token")])
    let transport = TransportFake(responses: [.unauthenticated, .status(201)])
    let fixture = SQLFixture(transport: transport, auth: auth)

    let result = try await fixture.sql.from("todos").insert(NewTodo(title: "a", done: false))
      .execute()

    XCTAssertEqual(result.status, 201)
    XCTAssertEqual(transport.requests.map(\.httpMethod), ["POST", "POST"])
    XCTAssertEqual(transport.requests[0].httpBody, transport.requests[1].httpBody)
  }

  func testARequestSentAgainAfterA401KeepsTheNumberOfItsRetry() async throws {
    let auth = AuthInteropFake(token: "old-token", refreshes: [.success("new-token")])
    let transport = TransportFake(responses: [.unavailable, .unauthenticated])
    let fixture = SQLFixture(transport: transport, auth: auth)

    _ = try await fixture.sql.from("todos").select().execute()

    XCTAssertEqual(transport.requests.map { $0.header("X-Retry-Count") }, [nil, "1", "1"])
    XCTAssertEqual(transport.requests.map { $0.header("x-firebase-auth-token") },
                   ["old-token", "old-token", "new-token"])
  }

  func testThe401sOfRequestsThatSentTheSameTokenShareOneRefresh() async throws {
    let auth = AuthInteropFake(token: "old-token",
                               refreshes: [.success("new-token"), .success("newer-token")])
    let rejected = Recorder<Int>()
    let transport = TransportFake { request, index in
      guard request.header("x-firebase-auth-token") == "old-token" else { return .json("[]") }
      rejected.append(index)
      // Both requests carry the old token before the server rejects either of them.
      _ = await waitUntil { rejected.values.count >= 2 }
      return .unauthenticated
    }
    let fixture = SQLFixture(transport: transport, auth: auth)

    async let first = fixture.sql.from("todos").select().execute()
    async let second = fixture.sql.from("todos").select().execute()
    let statuses = try await [first.status, second.status]

    XCTAssertEqual(statuses, [200, 200])
    XCTAssertEqual(auth.forcedRefreshCount, 1)
    XCTAssertEqual(transport.requests.compactMap { $0.header("x-firebase-auth-token") }.sorted(),
                   ["new-token", "new-token", "old-token", "old-token"])
  }

  func testALater401RefreshesTheTokenAgain() async throws {
    let auth = AuthInteropFake(token: "old-token",
                               refreshes: [.success("new-token"), .success("newer-token")])
    let transport = TransportFake(responses: [
      .unauthenticated, .json("[]"), .unauthenticated, .json("[]"),
    ])
    let fixture = SQLFixture(transport: transport, auth: auth)

    _ = try await fixture.sql.from("todos").select().execute()
    _ = try await fixture.sql.from("todos").select().execute()

    XCTAssertEqual(auth.forcedRefreshCount, 2)
    XCTAssertEqual(transport.requests.map { $0.header("x-firebase-auth-token") },
                   ["old-token", "new-token", "new-token", "newer-token"])
  }

  func testAFailedRefreshIsForcedAgainByTheNextRequest() async throws {
    // The refresh after the 401 fails, for example without network, so the request fails with the
    // error of Firebase Authentication. The next request refreshes the token again, instead of
    // sending the token that the server rejected.
    let auth = AuthInteropFake(token: "cached-token",
                               refreshes: [.failure(AuthErrorFake()), .success("fresh-token")])
    let transport = TransportFake { request, _ in
      request.header("x-firebase-auth-token") == "cached-token" ? .unauthenticated : .json("[]")
    }
    let fixture = SQLFixture(transport: transport, auth: auth)

    let failed = await thrownError { try await fixture.sql.from("todos").select().execute() }
    let next = try await fixture.sql.from("todos").select().execute()

    XCTAssertEqual(failed as? AuthErrorFake, AuthErrorFake(), "\(String(describing: failed))")
    XCTAssertEqual(next.status, 200)
    XCTAssertEqual(auth.calls, [false, true, true, false])
    XCTAssertEqual(transport.requests.map { $0.header("x-firebase-auth-token") },
                   ["cached-token", "fresh-token"])
  }

  func testARequestIsNeverSentAgainWithoutATokenAfterAFailedRefresh() async throws {
    // Firebase Authentication signs the user out when the refresh fails because the token was
    // revoked, for example. The request fails with that error, rather than being sent again
    // without a token, with the permissions of a signed-out user.
    let signedOut = AsyncEvent()
    let auth = AuthInteropFake { forcingRefresh in
      if signedOut.isSignaled {
        return nil
      }
      guard forcingRefresh else { return "revoked-token" }
      signedOut.signal()
      throw AuthErrorFake(reason: "The token was revoked.")
    }
    let transport = TransportFake { request, _ in
      request.header("x-firebase-auth-token") == "revoked-token" ? .unauthenticated : .json("[]")
    }
    let fixture = SQLFixture(transport: transport, auth: auth)

    let error = await thrownError { try await fixture.sql.from("todos").select().execute() }

    XCTAssertEqual(error as? AuthErrorFake, AuthErrorFake(reason: "The token was revoked."))
    XCTAssertEqual(transport.requests.map { $0.header("x-firebase-auth-token") }, ["revoked-token"])

    // The next request refreshes the token again and finds no signed-in user, so it's sent without
    // a token, like any request of a signed-out user.
    let next = try await fixture.sql.from("todos").select().execute()

    XCTAssertEqual(next.status, 200)
    XCTAssertEqual(auth.calls, [false, true, true, false])
    XCTAssertEqual(transport.requests.map { $0.header("x-firebase-auth-token") },
                   ["revoked-token", nil])
  }

  func testARequestThatStartsDuringARefreshWaitsForItRatherThanSendTheRejectedToken() async throws {
    let refreshing = AsyncEvent()
    let refreshGate = AsyncEvent()
    let refreshed = AsyncEvent()
    let auth = AuthInteropFake { forcingRefresh in
      guard forcingRefresh else { return refreshed.isSignaled ? "new-token" : "old-token" }
      refreshing.signal()
      _ = await refreshGate.wait()
      refreshed.signal()
      return "new-token"
    }
    let transport = TransportFake { request, _ in
      request.header("x-firebase-auth-token") == "old-token" ? .unauthenticated : .json("[]")
    }
    let fixture = SQLFixture(transport: transport, auth: auth)
    let first = Task { try await fixture.sql.from("todos").select().execute() }
    let didRefresh = await refreshing.wait()
    XCTAssertTrue(didRefresh)

    let second = Task { try await fixture.sql.from("todos").select().execute() }
    // Leaves the second request the time to send the old token, which it must not do.
    try await Task.sleep(nanoseconds: 50_000_000)
    XCTAssertEqual(transport.requests.count, 1)
    refreshGate.signal()

    let statuses = try await [first.value.status, second.value.status]
    XCTAssertEqual(statuses, [200, 200])
    XCTAssertEqual(auth.forcedRefreshCount, 1)
    XCTAssertEqual(transport.requests.compactMap { $0.header("x-firebase-auth-token") },
                   ["old-token", "new-token", "new-token"])
  }

  func testAFailedRefreshOfTheAuthTokenStillRefreshesTheAppCheckToken() async throws {
    // Both tokens are refreshed, because the response doesn't say which one the server rejected.
    // The App Check token is refreshed even though the request fails, so the next request carries
    // the new one.
    let auth = AuthInteropFake(token: "cached-token",
                               refreshes: [.failure(AuthErrorFake()), .success("fresh-token")])
    let appCheck = AppCheckInteropFake(token: "app-check-1", refreshedTokens: ["app-check-2"])
    let transport = TransportFake { request, _ in
      request.header("X-Firebase-AppCheck") == "app-check-1" ? .unauthenticated : .json("[]")
    }
    let fixture = SQLFixture(transport: transport, auth: auth, appCheck: appCheck)

    let failed = await thrownError { try await fixture.sql.from("todos").select().execute() }
    let next = try await fixture.sql.from("todos").select().execute()

    XCTAssertEqual(failed as? AuthErrorFake, AuthErrorFake(), "\(String(describing: failed))")
    XCTAssertEqual(next.status, 200)
    XCTAssertEqual(transport.requests.map { $0.header("x-firebase-auth-token") },
                   ["cached-token", "fresh-token"])
    XCTAssertEqual(transport.requests.map { $0.header("X-Firebase-AppCheck") },
                   ["app-check-1", "app-check-2"])
    XCTAssertEqual(appCheck.calls, [false, true, false])
  }

  func testAnAppCheckErrorDuringARefreshSendsTheRequestAgainWithThePlaceholderToken() async throws {
    // Unlike Firebase Authentication, App Check doesn't fail: with an error, it returns the
    // placeholder token, so that the server decides whether App Check is enforced.
    let appCheck = AppCheckInteropFake(error: AppCheckErrorFake())
    let transport = TransportFake(responses: [.unauthenticated])
    let fixture = SQLFixture(transport: transport, appCheck: appCheck)

    let result = try await fixture.sql.from("todos").select().execute()

    XCTAssertEqual(result.status, 200)
    XCTAssertEqual(transport.requests.map { $0.header("X-Firebase-AppCheck") },
                   [AppCheckInteropFake.placeholderToken, AppCheckInteropFake.placeholderToken])
    XCTAssertEqual(appCheck.calls, [false, true, false])
  }

  func testARefreshThatReturnsTheSameTokenSendsTheRequestOnlyOnceMore() async throws {
    let auth = AuthInteropFake(token: "token", refreshes: [.success("token")])
    let transport = TransportFake(defaultResponse: .unauthenticated)
    let fixture = SQLFixture(transport: transport, auth: auth)

    let error = await sqlError { try await fixture.sql.from("todos").select().execute() }

    XCTAssertEqual(error?.status, 401)
    XCTAssertEqual(transport.requests.count, 2)
    XCTAssertEqual(auth.forcedRefreshCount, 1)
  }

  // MARK: - Retries

  func testReadsAreSentAgainAfterA502OrA503() async throws {
    let attempts = Recorder<Int>()
    let transport = TransportFake(responses: [.status(502), .status(503)])
    let fixture = SQLFixture(transport: transport, retryDelay: { attempt in
      attempts.append(attempt)
      return 0
    })

    let result = try await fixture.sql.from("todos").select().execute()

    XCTAssertEqual(result.status, 200)
    XCTAssertEqual(transport.requests.map { $0.header("X-Retry-Count") }, [nil, "1", "2"])
    XCTAssertEqual(attempts.values, [0, 1])
  }

  func testReadsAreSentAgainAfterATransientNetworkError() async throws {
    let codes: [URLError.Code] = [
      .backgroundSessionInUseByAnotherProcess, .backgroundSessionWasDisconnected,
      .badServerResponse, .callIsActive, .cannotConnectToHost, .cannotFindHost,
      .cannotLoadFromNetwork, .dataNotAllowed, .dnsLookupFailed,
      .downloadDecodingFailedMidStream, .downloadDecodingFailedToComplete,
      .internationalRoamingOff, .networkConnectionLost, .notConnectedToInternet,
      .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
      .timedOut,
    ]

    for code in codes {
      let transport = TransportFake([.failure(URLError(code))])
      let fixture = SQLFixture(transport: transport)

      let result = try await fixture.sql.from("todos").select().execute()

      XCTAssertEqual(result.status, 200, "\(code)")
      XCTAssertEqual(transport.requests.count, 2, "\(code)")
    }
  }

  func testHeadRequestsAndGetOrHeadFunctionCallsAreSentAgain() async throws {
    let builders: [(SQL) -> any ExecutableBuilder] = [
      { $0.from("todos").select(head: true, count: .exact) },
      { $0.rpc("f", get: true) },
      { $0.rpc("f", head: true) },
    ]

    for build in builders {
      let transport = TransportFake(responses: [.unavailable])
      let fixture = SQLFixture(transport: transport)

      _ = try await build(fixture.sql).execute()

      XCTAssertEqual(transport.requests.count, 2)
    }
  }

  func testWritesAreNeverSentAgain() async throws {
    let writes: [(SQL) throws -> any ExecutableBuilder] = [
      { try $0.from("todos").insert(NewTodo(title: "a", done: false)) },
      { try $0.from("todos").upsert(NewTodo(title: "a", done: false)) },
      { try $0.from("todos").update(["done": true]) },
      { $0.from("todos").delete() },
      { $0.rpc("f") },
    ]

    for write in writes {
      let transport = TransportFake([
        .success(.unavailable), .failure(URLError(.networkConnectionLost)),
      ])
      let fixture = SQLFixture(transport: transport)
      let builder = try write(fixture.sql)

      let error = await sqlError { try await builder.execute() }
      let networkError = await thrownError { try await builder.execute() }

      XCTAssertEqual(error?.status, 503)
      XCTAssertEqual((networkError as? URLError)?.code, .networkConnectionLost)
      XCTAssertEqual(transport.requests.count, 2)
    }
  }

  func testOtherStatusesAndErrorsAreNotSentAgain() async throws {
    // 520 is the status of Cloudflare for an unknown error, which the Google front end doesn't
    // return.
    for status in [400, 404, 429, 500, 504, 520] {
      let transport = TransportFake(responses: [.status(status)])
      let fixture = SQLFixture(transport: transport)

      let error = await sqlError { try await fixture.sql.from("todos").select().execute() }

      XCTAssertEqual(error?.status, status)
      XCTAssertEqual(transport.requests.count, 1, "\(status)")
    }
    for code in [URLError.Code.cancelled, .badURL, .serverCertificateUntrusted,
                 .cannotDecodeContentData] {
      let transport = TransportFake([.failure(URLError(code))])
      let fixture = SQLFixture(transport: transport)

      let error = await thrownError { try await fixture.sql.from("todos").select().execute() }

      XCTAssertEqual((error as? URLError)?.code, code)
      XCTAssertEqual(transport.requests.count, 1, "\(code)")
    }
  }

  func testTheRetriesStopAfterThreeRetries() async throws {
    let attempts = Recorder<Int>()
    let transport = TransportFake(defaultResponse: .unavailable)
    let fixture = SQLFixture(transport: transport, retryDelay: { attempt in
      attempts.append(attempt)
      return 0
    })

    let error = await sqlError { try await fixture.sql.from("todos").select().execute() }

    XCTAssertEqual(error, FirebaseSQLError(message: "HTTP 503", category: .platform,
                                           code: "UNAVAILABLE", status: 503,
                                           details: "Service Unavailable"))
    XCTAssertEqual(transport.requests.map { $0.header("X-Retry-Count") }, [nil, "1", "2", "3"])
    XCTAssertEqual(attempts.values, [0, 1, 2])
  }

  func testRetriesThatRunOutOnNetworkErrorsThrowTheLastError() async throws {
    let transport = TransportFake([
      .failure(URLError(.networkConnectionLost)), .failure(URLError(.networkConnectionLost)),
      .failure(URLError(.networkConnectionLost)), .failure(URLError(.cannotFindHost)),
    ])
    let fixture = SQLFixture(transport: transport)

    let error = await thrownError { try await fixture.sql.from("todos").select().execute() }

    XCTAssertEqual((error as? URLError)?.code, .cannotFindHost)
    XCTAssertEqual(transport.requests.count, 4)
  }

  func testRetriesCanBeTurnedOff() async throws {
    let builders: [(SQL) -> any ExecutableBuilder] = [
      { $0.from("todos").select().retry(enabled: false) },
      { $0.from("todos").select().single().retry(enabled: false) },
      { $0.rpc("f", get: true).retry(enabled: false) },
    ]

    for build in builders {
      let transport = TransportFake(defaultResponse: .unavailable)
      let fixture = SQLFixture(transport: transport)

      let error = await sqlError { try await build(fixture.sql).execute() }

      XCTAssertEqual(error?.status, 503)
      XCTAssertEqual(transport.requests.count, 1)
    }
    let transport = TransportFake(responses: [.unavailable])
    let fixture = SQLFixture(transport: transport)
    _ = try await fixture.sql.from("todos").select().retry(enabled: false).retry(enabled: true)
      .execute()
    XCTAssertEqual(transport.requests.count, 2)
  }

  func testTheDefaultWaitBeforeARetryBacksOffWithARandomPart() {
    let ranges: [(Int, ClosedRange<TimeInterval>)] = [
      (0, 0.75 ... 1.25), (1, 1.5 ... 2.5), (2, 3 ... 5), (3, 6 ... 10), (4, 12 ... 20),
      (5, 22.5 ... 30), (100, 22.5 ... 30),
    ]

    for (attempt, range) in ranges {
      var delays = Set<TimeInterval>()
      for _ in 0 ..< 100 {
        let delay = RequestExecutor.defaultRetryDelay(attempt: attempt)
        XCTAssertTrue(range.contains(delay), "attempt \(attempt): \(delay)")
        delays.insert(delay)
      }
      XCTAssertGreaterThan(delays.count, 1, "The wait after the attempt \(attempt) is random")
    }
  }

  // MARK: - Errors

  func testAnErrorResponseIsThrownWithItsFields() async throws {
    let fixture = SQLFixture(responses: [.json(
      #"{"code":"23505","message":"duplicate key value violates unique constraint","# +
        #""details":"Key (id)=(1) already exists.","hint":null}"#,
      status: 409
    )])

    let error = await sqlError {
      try await fixture.sql.from("todos").insert(["id": 1]).execute()
    }

    XCTAssertEqual(error, FirebaseSQLError(
      message: "duplicate key value violates unique constraint",
      category: .postgrest,
      code: "23505",
      status: 409,
      details: "Key (id)=(1) already exists."
    ))
  }

  func testTheErrorOfAHeadRequestComesFromTheProxyStatusHeader() async throws {
    let fixture = SQLFixture(responses: [
      .status(404, headers: ["Proxy-Status": "PostgREST; error=PGRST205"]),
    ])

    let error = await sqlError {
      try await fixture.sql.from("missing").select(head: true, count: .exact).execute()
    }

    XCTAssertEqual(error, FirebaseSQLError(message: "HTTP 404", category: .postgrest,
                                           code: "PGRST205", status: 404, details: "Not Found"))
  }

  // MARK: - Responses

  func testTheResultHasTheBodyTheStatusTheCountAndTheResponse() async throws {
    let body = #"[{"id":1,"title":"a","done":false},{"id":2,"title":"b","done":true}]"#
    let fixture = SQLFixture(responses: [
      .json(body, status: 206, headers: ["Content-Range": "0-1/10", "X-Custom": "1"]),
    ])

    let result: OperationResult<[Todo]> = try await fixture.sql.from("todos")
      .select(count: .exact)
      .range(from: 0, to: 1)
      .execute()

    XCTAssertEqual(result.status, 206)
    XCTAssertEqual(result.count, 10)
    XCTAssertEqual(result.data, Data(body.utf8))
    XCTAssertEqual(result.string(), body)
    XCTAssertEqual(result.value, [
      Todo(id: 1, title: "a", done: false), Todo(id: 2, title: "b", done: true),
    ])
    XCTAssertEqual(result.response?.statusCode, 206)
    XCTAssertEqual(result.response?.value(forHTTPHeaderField: "x-custom"), "1")
  }

  func testTheCountComesFromTheContentRangeHeader() async throws {
    let cases: [(String?, Int?)] = [
      ("0-9/100", 100), ("*/42", 42), ("*/0", 0), ("0-9/*", nil), ("garbage", nil), (nil, nil),
    ]

    for (contentRange, count) in cases {
      let headers = contentRange.map { ["Content-Range": $0] } ?? [:]
      let fixture = SQLFixture(responses: [.json("[]", headers: headers)])

      let result = try await fixture.sql.from("todos").select(count: .exact).execute()

      XCTAssertEqual(result.count, count, contentRange ?? "nil")
    }
  }

  func testAResponseWithoutBodyHasNoData() async throws {
    let fixture = SQLFixture(responses: [.status(204)])

    let result = try await fixture.sql.from("todos").delete().eq("id", value: 1).execute()

    XCTAssertEqual(result.status, 204)
    XCTAssertTrue(result.data.isEmpty)
    XCTAssertEqual(result.string(), "")
    XCTAssertNil(result.count)
  }

  func testCsvReturnsTheTextOfTheResponse() async throws {
    let csv = "id,title\n1,Buy milk\n"
    let fixture = SQLFixture(responses: [FakeResponse(body: Data(csv.utf8),
                                                      headers: ["Content-Type": "text/csv"])])

    let result = try await fixture.sql.from("todos").select("id,title").csv().execute()

    XCTAssertEqual(result.string(), csv)
  }

  // MARK: - maybeSingle and single

  func testMaybeSingleReturnsTheOnlyRow() async throws {
    let fixture = SQLFixture(responses: [.json(#"[{"id":1,"title":"a","done":false}]"#)])

    let result: OperationResult<Todo?> = try await fixture.sql.from("todos").select()
      .eq("id", value: 1).maybeSingle()
      .execute()

    XCTAssertEqual(result.value, Todo(id: 1, title: "a", done: false))
    XCTAssertJSONEqual(result.data, #"{"id":1,"title":"a","done":false}"#)
  }

  func testMaybeSingleReturnsNilWithoutARowAndKeepsTheCount() async throws {
    let fixture = SQLFixture(responses: [.json("[]", headers: ["Content-Range": "*/0"])])

    let result: OperationResult<Todo?> = try await fixture.sql.from("todos").select(count: .exact)
      .maybeSingle()
      .execute()

    XCTAssertNil(result.value)
    XCTAssertEqual(result.string(), "null")
    XCTAssertEqual(result.status, 200)
    XCTAssertEqual(result.count, 0)
  }

  func testMaybeSingleThrowsForMoreThanOneRow() async throws {
    let fixture = SQLFixture(responses: [.json(#"[{"id":1},{"id":2}]"#)])

    let error = await sqlError {
      try await fixture.sql.from("todos").select().maybeSingle().execute()
    }

    XCTAssertEqual(error, FirebaseSQLError(
      message: "Cannot coerce the result to a single JSON object",
      category: .postgrest,
      code: "PGRST116",
      status: 406,
      details: "The result contains 2 rows"
    ))
  }

  func testMaybeSingleTurnsTheNoRowsErrorOfAWriteIntoNil() async throws {
    let fixture = SQLFixture(responses: [Self.notSingularResponse(rows: 0)])

    let result: OperationResult<Todo?> = try await fixture.sql.from("todos").update(["done": true])
      .eq("id", value: 1)
      .select().maybeSingle().execute()

    XCTAssertNil(result.value)
    XCTAssertEqual(result.status, 200)
    XCTAssertEqual(result.string(), "null")
  }

  func testMaybeSingleKeepsTheErrorOfAWriteThatReturnsSeveralRows() async throws {
    for rows in [2, 10] {
      let fixture = SQLFixture(responses: [Self.notSingularResponse(rows: rows)])

      let error = await sqlError {
        try await fixture.sql.from("todos").update(["done": true]).select().maybeSingle()
          .execute()
      }

      XCTAssertEqual(error?.code, "PGRST116")
      XCTAssertEqual(error?.details, "The result contains \(rows) rows")
    }
  }

  func testSingleKeepsTheNoRowsError() async throws {
    let fixture = SQLFixture(responses: [Self.notSingularResponse(rows: 0)])

    let error = await sqlError {
      try await fixture.sql.from("todos").select().eq("id", value: 1).single().execute()
    }

    XCTAssertEqual(error?.code, "PGRST116")
    XCTAssertEqual(error?.status, 406)
  }

  func testMaybeSingleLeavesABodyThatIsNotAnArrayUnchanged() async throws {
    let fixture = SQLFixture(responses: [.json(#"{"id":1}"#)])

    let result = try await fixture.sql.from("todos").select().maybeSingle().execute()

    XCTAssertEqual(result.string(), #"{"id":1}"#)
  }

  func testMaybeSingleLeavesAPlanUnchanged() async throws {
    let plan = #"[{"Plan":{"Node Type":"Seq Scan"}},{"Planning Time":0.1}]"#
    let fixture = SQLFixture(responses: [.json(plan), Self.notSingularResponse(rows: 0)])
    let builder = fixture.sql.from("todos").select().maybeSingle().explain(format: .json)

    let result = try await builder.execute()
    let error = await sqlError { try await builder.execute() }

    XCTAssertEqual(result.string(), plan)
    XCTAssertEqual(error?.code, "PGRST116")
  }

  // MARK: - FetchOptions

  func testFetchOptionsCanSetHeadAndCountAtExecuteTime() async throws {
    let fixture = SQLFixture(responses: [
      .status(200, headers: ["Content-Range": "*/17"]),
      .json("[]", headers: ["Content-Range": "0-0/9"]),
      .status(204, headers: ["Content-Range": "*/3"]),
    ])

    let headRead = try await fixture.send(
      fixture.sql.from("todos").select().eq("done", value: false),
      options: FetchOptions(head: true, count: .exact)
    )
    let transformRead = try await fixture.send(
      fixture.sql.from("todos").select().maybeSingle(),
      options: FetchOptions(count: .planned)
    )
    let countedWrite = try await fixture.send(
      fixture.sql.from("todos").update(["done": true]).eq("done", value: false),
      options: FetchOptions(count: .estimated)
    )

    XCTAssertEqual(headRead.httpMethod, "HEAD")
    XCTAssertEqual(headRead.header("Prefer"), "count=exact")
    XCTAssertEqual(transformRead.httpMethod, "GET")
    XCTAssertEqual(transformRead.header("Prefer"), "count=planned")
    XCTAssertEqual(countedWrite.httpMethod, "PATCH")
    XCTAssertEqual(countedWrite.header("Prefer"), "count=estimated")
  }

  func testFetchOptionsHeadIsRejectedOnWriteRequests() async throws {
    let fixture = SQLFixture()
    let writes: [any ExecutableBuilder] = try [
      fixture.sql.from("todos").insert(NewTodo(title: "a", done: false)),
      fixture.sql.from("todos").upsert(NewTodo(title: "a", done: false)),
      fixture.sql.from("todos").update(["done": true]),
      fixture.sql.from("todos").delete(),
      fixture.sql.rpc("mutate_todos"),
      fixture.sql.from("todos").insert(NewTodo(title: "a", done: false)).select().single(),
    ]

    for write in writes {
      let error = await fixture.rejection(write, options: FetchOptions(head: true))
      XCTAssertTrue(
        error?.message.hasPrefix("FetchOptions(head: true) can only be used on a read request")
          ?? false,
        error?.message ?? ""
      )
    }
  }

  // MARK: - Termination

  func testARequestOfATerminatedInstanceThrowsWithoutBeingSent() async throws {
    let fixture = SQLFixture()
    let builder = fixture.sql.from("todos").select()

    await fixture.sql.terminate()
    let earlier = await sqlError { try await builder.execute() }
    let later = await sqlError { try await fixture.sql.from("todos").select().execute() }
    let invalid = await sqlError { try await fixture.sql.from("").select().execute() }

    XCTAssertEqual(earlier, FirebaseSQLError(message: SQLConstants.terminatedMessage,
                                             category: .client,
                                             code: FirebaseSQLError.Code.terminated))
    XCTAssertEqual(later?.code, FirebaseSQLError.Code.terminated)
    XCTAssertEqual(invalid?.code, FirebaseSQLError.Code.terminated)
    XCTAssertEqual(fixture.transport.requests.count, 0)
  }

  func testTerminateStopsARequestInFlightAndReturnsWhenItEnded() async throws {
    let started = AsyncEvent()
    let ended = AsyncEvent()
    let transport = TransportFake { _, _ in
      started.signal()
      defer { ended.signal() }
      try await Task.sleep(nanoseconds: 60_000_000_000)
      return .json("[]")
    }
    let fixture = SQLFixture(transport: transport)
    let task = Task { try await fixture.sql.from("todos").select().execute() }
    let didStart = await started.wait()
    XCTAssertTrue(didStart)

    await fixture.sql.terminate()

    XCTAssertTrue(ended.isSignaled, "terminate() returned before the request ended")
    let error = await sqlError { try await task.value }
    XCTAssertEqual(error?.code, FirebaseSQLError.Code.terminated)
  }

  func testTerminateDoesNotWaitForAnAuthTokenThatHasNotCome() async throws {
    let fetching = AsyncEvent()
    let tokenGate = AsyncEvent()
    let answered = AsyncEvent()
    let auth = AuthInteropFake { _ in
      fetching.signal()
      _ = await tokenGate.wait(timeout: 10)
      answered.signal()
      return "token"
    }
    let fixture = SQLFixture(auth: auth)
    let task = Task { try await fixture.sql.from("todos").select().execute() }
    let didFetch = await fetching.wait()
    XCTAssertTrue(didFetch)

    await fixture.sql.terminate()

    XCTAssertFalse(answered.isSignaled, "terminate() waited for Firebase Authentication")
    let error = await sqlError { try await task.value }
    XCTAssertEqual(error?.code, FirebaseSQLError.Code.terminated)
    XCTAssertEqual(fixture.transport.requests.count, 0)
    tokenGate.signal()
  }

  func testTerminateDoesNotWaitForAnAppCheckTokenThatHasNotCome() async throws {
    let fetching = AsyncEvent()
    let tokenGate = AsyncEvent()
    let answered = AsyncEvent()
    let appCheck = AppCheckInteropFake { _ in
      fetching.signal()
      _ = await tokenGate.wait(timeout: 10)
      answered.signal()
      return "app-check-token"
    }
    let fixture = SQLFixture(appCheck: appCheck)
    let task = Task { try await fixture.sql.from("todos").select().execute() }
    let didFetch = await fetching.wait()
    XCTAssertTrue(didFetch)

    await fixture.sql.terminate()

    XCTAssertFalse(answered.isSignaled, "terminate() waited for App Check")
    let error = await sqlError { try await task.value }
    XCTAssertEqual(error?.code, FirebaseSQLError.Code.terminated)
    XCTAssertEqual(fixture.transport.requests.count, 0)
    tokenGate.signal()
  }

  func testTerminateDuringTheWaitBeforeARetryStopsTheRetries() async throws {
    let waiting = AsyncEvent()
    let transport = TransportFake(defaultResponse: .unavailable)
    let fixture = SQLFixture(transport: transport, retryDelay: { _ in
      waiting.signal()
      return 60
    })
    let task = Task { try await fixture.sql.from("todos").select().execute() }
    let didWait = await waiting.wait()
    XCTAssertTrue(didWait)

    await fixture.sql.terminate()

    let error = await sqlError { try await task.value }
    XCTAssertEqual(error?.code, FirebaseSQLError.Code.terminated)
    XCTAssertEqual(transport.requests.count, 1)
  }

  func testTerminateCanBeCalledAgain() async throws {
    let fixture = SQLFixture()

    await fixture.sql.terminate()
    await fixture.sql.terminate()

    XCTAssertTrue(fixture.sql.executor.isTerminated)
  }

  func testTerminatingWithoutWaitingRefusesEveryCallAtOnceAndStopsARequestInFlight() async throws {
    let started = AsyncEvent()
    let transport = TransportFake { _, _ in
      started.signal()
      try await Task.sleep(nanoseconds: 60_000_000_000)
      return .json("[]")
    }
    let fixture = SQLFixture(transport: transport)
    let task = Task { try await fixture.sql.from("todos").select().execute() }
    let didStart = await started.wait()
    XCTAssertTrue(didStart)

    fixture.sql.terminateWithoutWaiting()

    XCTAssertTrue(fixture.sql.executor.isTerminated)
    let later = await sqlError { try await fixture.sql.from("todos").select().execute() }
    XCTAssertEqual(later?.code, FirebaseSQLError.Code.terminated)
    let error = await sqlError { try await task.value }
    XCTAssertEqual(error?.code, FirebaseSQLError.Code.terminated)
    XCTAssertEqual(transport.requests.count, 1)
  }

  // MARK: - Cancellation

  func testCancellingTheTaskOfARequestInFlightThrowsACancellationError() async throws {
    let started = AsyncEvent()
    let transport = TransportFake { _, _ in
      started.signal()
      do {
        try await Task.sleep(nanoseconds: 60_000_000_000)
      } catch {
        // Like a URLSession, the transport reports the cancellation with a URLError.
        throw URLError(.cancelled)
      }
      return .json("[]")
    }
    let fixture = SQLFixture(transport: transport)
    let task = Task { try await fixture.sql.from("todos").select().execute() }
    let didStart = await started.wait()
    XCTAssertTrue(didStart)

    task.cancel()

    let error = await thrownError { try await task.value }
    XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
    XCTAssertEqual(transport.requests.count, 1)
    XCTAssertFalse(fixture.sql.executor.isTerminated)
  }

  func testCancellingTheTaskDuringTheWaitBeforeARetryThrowsACancellationError() async throws {
    let waiting = AsyncEvent()
    let transport = TransportFake(defaultResponse: .unavailable)
    let fixture = SQLFixture(transport: transport, retryDelay: { _ in
      waiting.signal()
      return 60
    })
    let task = Task { try await fixture.sql.from("todos").select().execute() }
    let didWait = await waiting.wait()
    XCTAssertTrue(didWait)

    task.cancel()

    let error = await thrownError { try await task.value }
    XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
    XCTAssertEqual(transport.requests.count, 1)
  }

  func testCancellingTheTaskDuringTheAuthTokenFetchStopsTheRequestAtOnce() async throws {
    let fetching = AsyncEvent()
    let tokenGate = AsyncEvent()
    let answered = AsyncEvent()
    let auth = AuthInteropFake { _ in
      fetching.signal()
      _ = await tokenGate.wait(timeout: 10)
      answered.signal()
      return "token"
    }
    let fixture = SQLFixture(auth: auth)
    let task = Task { try await fixture.sql.from("todos").select().execute() }
    let didFetch = await fetching.wait()
    XCTAssertTrue(didFetch)

    task.cancel()

    let error = await thrownError { try await task.value }
    XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
    XCTAssertFalse(answered.isSignaled, "The request waited for Firebase Authentication")
    XCTAssertEqual(fixture.transport.requests.count, 0)
    tokenGate.signal()
  }

  func testCancellingTheTaskDuringTheAppCheckTokenFetchStopsTheRequestAtOnce() async throws {
    let fetching = AsyncEvent()
    let tokenGate = AsyncEvent()
    let answered = AsyncEvent()
    let appCheck = AppCheckInteropFake { _ in
      fetching.signal()
      _ = await tokenGate.wait(timeout: 10)
      answered.signal()
      return "app-check-token"
    }
    let fixture = SQLFixture(appCheck: appCheck)
    let task = Task { try await fixture.sql.from("todos").select().execute() }
    let didFetch = await fetching.wait()
    XCTAssertTrue(didFetch)

    task.cancel()

    let error = await thrownError { try await task.value }
    XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
    XCTAssertFalse(answered.isSignaled, "The request waited for App Check")
    XCTAssertEqual(fixture.transport.requests.count, 0)
    tokenGate.signal()
  }

  func testCancellingTheTaskDuringATokenRefreshStopsTheRequestAtOnce() async throws {
    let refreshing = AsyncEvent()
    let tokenGate = AsyncEvent()
    let answered = AsyncEvent()
    let auth = AuthInteropFake { forcingRefresh in
      guard forcingRefresh else { return "token" }
      refreshing.signal()
      _ = await tokenGate.wait(timeout: 10)
      answered.signal()
      return "new-token"
    }
    let transport = TransportFake(defaultResponse: .unauthenticated)
    let fixture = SQLFixture(transport: transport, auth: auth)
    let task = Task { try await fixture.sql.from("todos").select().execute() }
    let didRefresh = await refreshing.wait()
    XCTAssertTrue(didRefresh)

    task.cancel()

    let error = await thrownError { try await task.value }
    XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
    XCTAssertFalse(answered.isSignaled, "The request waited for the refresh")
    XCTAssertEqual(transport.requests.count, 1)
    tokenGate.signal()
  }

  func testATaskThatIsCancelledBeforeTheRequestThrowsACancellationError() async throws {
    let transport = TransportFake { _, _ in
      do {
        try await Task.sleep(nanoseconds: 10_000_000_000)
      } catch {
        throw URLError(.cancelled)
      }
      return .json("[]")
    }
    let fixture = SQLFixture(transport: transport)

    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await fixture.sql.from("todos").select().execute()
    }

    let error = await thrownError { try await task.value }
    XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
  }
}
