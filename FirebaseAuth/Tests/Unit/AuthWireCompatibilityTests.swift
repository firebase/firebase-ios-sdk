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
import FirebaseCoreInternal
import Foundation
import XCTest

@testable import FirebaseAuth
#if SWIFT_PACKAGE
  import FirebaseWireCompatibilityTestingSupport
#endif

// Custom `URLProtocol` classes can't intercept `URLSession` traffic on watchOS. `HTTPWireRecorder`
// lives in FirebaseTestingSupport, which only the SwiftPM and CocoaPods builds include.
#if (COCOAPODS || SWIFT_PACKAGE) && !os(watchOS)

  /// Pins the HTTP behavior of `AuthBackendRPCIssuer`: what it sends, and the `(Data?, Error?)`
  /// contract that `AuthBackend` relies on to decode responses and errors.
  ///
  /// Most expectations were recorded against the GTMSessionFetcher-based implementation, and the
  /// `FirebaseHTTPClient`-based implementation keeps meeting them. The cross-origin redirect test
  /// pins `FirebaseHTTPClient`'s redirect policy. An intentional behavior change must update its
  /// expectation and explain why.
  class AuthWireCompatibilityTests: XCTestCase {
    private let apiKey = "FAKE_API_KEY"
    private let appID = "1:123456789:ios:abcdef"
    private let projectConfigURL =
      "https://www.googleapis.com/identitytoolkit/v3/relyingparty/getProjectConfig?key=FAKE_API_KEY"

    override func setUp() {
      super.setUp()
      HTTPWireRecorder.reset()
    }

    override func tearDown() {
      HTTPWireRecorder.reset()
      super.tearDown()
    }

    // MARK: - Request format

    func testRequestWithBodyIsAPOST() async throws {
      HTTPWireRecorder.reset(replies: [.json(status: 200, "{}")])
      let configuration = makeConfiguration()
      configuration.languageCode = "fr"
      let body = Data(#"{"returnSecureToken":true}"#.utf8)

      _ = await call(configuration: configuration, body: body)

      let request = try HTTPWireRecorder.singleRequest()
      XCTAssertEqual(request.method, "POST")
      XCTAssertEqual(request.url.absoluteString, projectConfigURL)
      XCTAssertEqual(request.body, body)
      let expectedHeaders = [
        "Content-Type": "application/json",
        "User-Agent": expectedUserAgent,
        "X-Client-Version": "iOS/FirebaseSDK/\(FirebaseVersion())/FirebaseCore-iOS",
        "X-Firebase-GMPID": appID,
        "X-Firebase-Locale": "fr",
        "X-Ios-Bundle-Identifier": Bundle.main.bundleIdentifier,
        "Accept-Language": Bundle.main.preferredLocalizations.first,
      ]
      for (name, value) in expectedHeaders {
        XCTAssertEqual(request.header(name), value, "\(name) header")
      }
    }

    func testRequestWithoutBodyIsAGET() async throws {
      HTTPWireRecorder.reset(replies: [.json(status: 200, "{}")])

      _ = await call(body: nil)

      let request = try HTTPWireRecorder.singleRequest()
      XCTAssertEqual(request.method, "GET")
      XCTAssertEqual(request.url.absoluteString, projectConfigURL)
      XCTAssertTrue(request.body.isEmpty)
      XCTAssertEqual(request.header("User-Agent"), expectedUserAgent)
    }

    // MARK: - Response contract

    func testSuccessReturnsTheBodyWithoutAnError() async throws {
      let body = #"{"projectId":"my-project"}"#
      HTTPWireRecorder.reset(replies: [.json(status: 200, body)])

      let (data, error) = await call()

      XCTAssertEqual(data, Data(body.utf8))
      XCTAssertNil(error)
    }

    /// A successful response with an empty body produces empty data, not `nil`.
    func testSuccessWithAnEmptyBodyReturnsEmptyData() async throws {
      HTTPWireRecorder.reset(replies: [.http(status: 200)])

      let (data, error) = await call()

      XCTAssertEqual(data, Data())
      XCTAssertNil(error)
    }

    /// An HTTP error returns both the response body, which `AuthBackend` decodes for the server's
    /// error message, and an `NSError` in the `com.google.HTTPStatus` domain.
    func testHTTPErrorReturnsTheBodyAndAStatusError() async throws {
      let body = #"{"error":{"code":400,"message":"INVALID_EMAIL"}}"#
      HTTPWireRecorder.reset(replies: [.json(status: 400, body)])

      let (data, error) = await call()

      XCTAssertEqual(data, Data(body.utf8))
      let statusError = try XCTUnwrap(error as NSError?)
      XCTAssertEqual(statusError.domain, "com.google.HTTPStatus")
      XCTAssertEqual(statusError.code, 400)
      XCTAssertEqual(statusError.userInfo["data"] as? Data, Data(body.utf8))
      XCTAssertEqual(
        statusError.userInfo["data_content_type"] as? String, "application/json; charset=UTF-8"
      )
    }

    /// An HTTP error with an empty body returns no data, which `AuthBackend` reports as a network
    /// error.
    func testHTTPErrorWithAnEmptyBodyReturnsNoData() async throws {
      HTTPWireRecorder.reset(replies: [.http(status: 503)])

      let (data, error) = await call()

      XCTAssertNil(data)
      let statusError = try XCTUnwrap(error as NSError?)
      XCTAssertEqual(statusError.domain, "com.google.HTTPStatus")
      XCTAssertEqual(statusError.code, 503)
      XCTAssertNil(statusError.userInfo["data"])
      XCTAssertNil(statusError.userInfo["data_content_type"])
      XCTAssertEqual(HTTPWireRecorder.requests.count, 1, "Auth requests are never retried")
    }

    func testTransportErrorReturnsTheURLErrorWithoutData() async throws {
      HTTPWireRecorder.reset(replies: [.failure(.notConnectedToInternet)])

      let (data, error) = await call()

      XCTAssertNil(data)
      let transportError = try XCTUnwrap(error as NSError?)
      XCTAssertEqual(transportError.domain, NSURLErrorDomain)
      XCTAssertEqual(transportError.code, NSURLErrorNotConnectedToInternet)
      XCTAssertEqual(HTTPWireRecorder.requests.count, 1, "Auth requests are never retried")
    }

    // MARK: - Emulator and redirects

    func testEmulatorRequestUsesHTTP() async throws {
      HTTPWireRecorder.reset(replies: [.json(status: 200, "{}")])
      let configuration = makeConfiguration()
      configuration.emulatorHostAndPort = "localhost:9099"

      let (_, error) = await call(configuration: configuration)

      XCTAssertNil(error)
      XCTAssertEqual(
        try HTTPWireRecorder.singleRequest().url.absoluteString,
        "http://localhost:9099/www.googleapis.com/identitytoolkit/v3/relyingparty/" +
          "getProjectConfig?key=FAKE_API_KEY"
      )
    }

    /// A redirect to the same host replays the original method, body, and headers, and keeps the
    /// original scheme instead of downgrading to HTTP.
    func testSameHostRedirectReplaysTheRequestWithoutDowngradingTheScheme() async throws {
      stubRedirect(to: URL(string: "http://www.googleapis.com/identitytoolkit/v3/moved")!)

      let (_, error) = await call(body: sampleBody)

      XCTAssertNil(error)
      let requests = HTTPWireRecorder.requests
      XCTAssertEqual(requests.count, 2)
      let replayed = try XCTUnwrap(requests.last)
      XCTAssertEqual(
        replayed.url.absoluteString, "https://www.googleapis.com/identitytoolkit/v3/moved"
      )
      XCTAssertEqual(replayed.method, "POST")
      XCTAssertEqual(replayed.body, sampleBody)
      XCTAssertEqual(replayed.header("X-Firebase-GMPID"), appID)
      XCTAssertEqual(replayed.header("User-Agent"), expectedUserAgent)
    }

    /// After a redirect to a different origin, credentials such as the App Check token are only
    /// sent to a trusted Google host. Other targets still get the request, without them.
    func testCrossOriginRedirectSendsCredentialsOnlyToGoogleHosts() async throws {
      for (target, keepsCredentials) in [
        ("https://identitytoolkit.googleapis.com/v1/moved", true),
        ("https://example.com/moved", false),
      ] {
        let targetURL = try XCTUnwrap(URL(string: target))
        stubRedirect(to: targetURL)
        let configuration = AuthRequestConfiguration(apiKey: apiKey, appID: appID,
                                                     appCheck: FakeAppCheck())

        let (_, error) = await call(configuration: configuration, body: sampleBody)

        XCTAssertNil(error, target)
        let requests = HTTPWireRecorder.requests
        XCTAssertEqual(requests.count, 2, target)
        XCTAssertEqual(requests.first?.header("X-Firebase-AppCheck"), "fakeAppCheckToken", target)
        let replayed = try XCTUnwrap(requests.last)
        XCTAssertEqual(replayed.url, targetURL)
        XCTAssertEqual(replayed.method, "POST", target)
        XCTAssertEqual(replayed.body, sampleBody, target)
        XCTAssertEqual(replayed.header("X-Firebase-GMPID"), appID, target)
        XCTAssertEqual(replayed.header("X-Firebase-AppCheck") != nil, keepsCredentials,
                       "App Check token sent to \(target)")
      }
    }

    /// Pins the User-Agent shape independently of `HTTPUserAgent.standard`:
    /// `FirebaseAuth.iOS/<FirebaseVersion> <app>[/<version>] <system>`.
    func testUserAgentShape() async throws {
      HTTPWireRecorder.reset(replies: [.json(status: 200, "{}")])

      _ = await call()

      let userAgent = try XCTUnwrap(HTTPWireRecorder.singleRequest().header("User-Agent"))
      let parts = userAgent.split(separator: " ")
      XCTAssertEqual(parts.first, Substring("FirebaseAuth.iOS/\(FirebaseVersion())"))
      #if os(iOS) || os(tvOS) || os(watchOS)
        XCTAssertEqual(parts.count, 4, "Unexpected User-Agent: \(userAgent)")
        XCTAssertTrue(parts[2].contains("/"), "Expected <device>/<version>: \(userAgent)")
        XCTAssertTrue(parts[3].hasPrefix("hw/"), "Expected hw/<model>: \(userAgent)")
      #elseif os(macOS)
        XCTAssertEqual(parts.count, 3, "Unexpected User-Agent: \(userAgent)")
        XCTAssertTrue(parts[2].hasPrefix("MacOSX/"), "Expected MacOSX/<version>: \(userAgent)")
      #else
        XCTAssertEqual(parts.count, 3, "Unexpected User-Agent: \(userAgent)")
        XCTAssertTrue(parts[2].contains("/"), "Expected <kernel>/<release>: \(userAgent)")
      #endif
    }

    /// Records the `HTTPRequestPolicy` directly, independent of `NSAllowsArbitraryLoads`, for both
    /// default and non-loopback emulator requests.
    func testRequestPolicyMatchesEmulatorConfiguration() async throws {
      let transport = RecordingTransport()
      let issuer = AuthBackendRPCIssuer(httpClient: FirebaseHTTPClient(transport: transport))

      let defaultRequest = GetProjectConfigRequest(requestConfiguration: makeConfiguration())
      let (_, defaultError) = await issuer.asyncCallToURL(
        with: defaultRequest, body: nil, contentType: "application/json"
      )
      XCTAssertNil(defaultError)
      let defaultPolicy = try XCTUnwrap(transport.lastPolicy)
      XCTAssertFalse(defaultPolicy.allowsInsecureHTTP)
      XCTAssertFalse(defaultPolicy.allowsLoopbackHTTP)
      XCTAssertEqual(defaultPolicy.trustedRedirectHosts,
                     HTTPRequestPolicy.defaultTrustedRedirectHosts)

      let emulatorConfiguration = makeConfiguration()
      emulatorConfiguration.emulatorHostAndPort = "10.0.0.1:9099"
      let emulatorRequest = GetProjectConfigRequest(requestConfiguration: emulatorConfiguration)
      let (_, emulatorError) = await issuer.asyncCallToURL(
        with: emulatorRequest, body: nil, contentType: "application/json"
      )
      XCTAssertNil(emulatorError)
      let emulatorPolicy = try XCTUnwrap(transport.lastPolicy)
      XCTAssertTrue(emulatorPolicy.allowsInsecureHTTP)
      XCTAssertFalse(emulatorPolicy.allowsLoopbackHTTP)
    }

    /// Auth requests run to completion even if the calling task is cancelled before or during the
    /// request.
    func testCancelledTaskStillCompletesRequest() async throws {
      let body = #"{"projectId":"my-project"}"#
      HTTPWireRecorder.reset(replies: [.json(status: 200, body)])
      let issuer = makeIssuer()
      let configuration = makeConfiguration()

      let alreadyCancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        let request = GetProjectConfigRequest(requestConfiguration: configuration)
        return await issuer.asyncCallToURL(with: request, body: nil,
                                           contentType: "application/json")
      }
      let (data1, error1) = await alreadyCancelled.value
      XCTAssertEqual(data1, Data(body.utf8))
      XCTAssertNil(error1)

      let (startedStream, startedContinuation) = AsyncStream.makeStream(of: Void.self)
      let (proceedStream, proceedContinuation) = AsyncStream.makeStream(of: Void.self)
      let holdingTransport = RecordingTransport { request in
        startedContinuation.yield()
        startedContinuation.finish()
        for await _ in proceedStream {}
        try Task.checkCancellation()
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        return (Data(body.utf8), response)
      }
      let holdingIssuer = AuthBackendRPCIssuer(
        httpClient: FirebaseHTTPClient(transport: holdingTransport)
      )
      let inFlight = Task {
        let request = GetProjectConfigRequest(requestConfiguration: configuration)
        return await holdingIssuer.asyncCallToURL(with: request, body: nil,
                                                  contentType: "application/json")
      }
      for await _ in startedStream {}
      inFlight.cancel()
      proceedContinuation.finish()

      let (data2, error2) = await inFlight.value
      XCTAssertEqual(data2, Data(body.utf8))
      XCTAssertNil(error2)
    }

    // MARK: - Helpers

    private let sampleBody = Data(#"{"returnSecureToken":true}"#.utf8)

    private func stubRedirect(to targetURL: URL) {
      HTTPWireRecorder.reset { request in
        if request.url.path.hasSuffix("/getProjectConfig") {
          return .redirect(status: 302, location: targetURL)
        }
        return .json(status: 200, "{}")
      }
    }

    /// Auth's prefix followed by the standard User-Agent. The Storage wire tests check that
    /// `HTTPUserAgent.standard` is the User-Agent that GTMSessionFetcher sends.
    private var expectedUserAgent: String {
      "FirebaseAuth.iOS/\(FirebaseVersion()) \(HTTPUserAgent.standard)"
    }

    private func makeConfiguration() -> AuthRequestConfiguration {
      AuthRequestConfiguration(apiKey: apiKey, appID: appID)
    }

    private func call(configuration: AuthRequestConfiguration? = nil,
                      body: Data? = nil) async -> (Data?, Error?) {
      let request = GetProjectConfigRequest(
        requestConfiguration: configuration ?? makeConfiguration()
      )
      return await makeIssuer().asyncCallToURL(
        with: request, body: body, contentType: "application/json"
      )
    }

    /// Returns an issuer whose HTTP traffic goes through `HTTPWireRecorder`.
    private func makeIssuer() -> AuthBackendRPCIssuer {
      let transport = URLSessionTransport { HTTPWireRecorder.install(in: $0) }
      return AuthBackendRPCIssuer(httpClient: FirebaseHTTPClient(transport: transport))
    }
  }

  /// Records the `HTTPRequestPolicy` passed to `FirebaseHTTPClient` and answers each request.
  private final class RecordingTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let lock = NSLock()
    private var _lastPolicy: HTTPRequestPolicy?
    private let handler: Handler?

    var lastPolicy: HTTPRequestPolicy? {
      lock.withLock { _lastPolicy }
    }

    init(handler: Handler? = nil) {
      self.handler = handler
    }

    func data(for request: URLRequest,
              policy: HTTPRequestPolicy) async throws -> (Data, HTTPURLResponse) {
      lock.withLock { _lastPolicy = policy }
      if let handler {
        return try await handler(request)
      }
      let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                     headerFields: ["Content-Type": "application/json"])!
      return (Data("{}".utf8), response)
    }
  }

#endif // (COCOAPODS || SWIFT_PACKAGE) && !os(watchOS)
