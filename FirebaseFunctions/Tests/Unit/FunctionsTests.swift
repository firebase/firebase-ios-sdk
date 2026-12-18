// Copyright 2022 Google LLC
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

import Foundation

import FirebaseAppCheckInterop
import FirebaseCore
import FirebaseCoreInternal
@testable import FirebaseFunctions

import SharedTestUtilities
import XCTest

class FunctionsTests: XCTestCase {
  var functions: Functions?
  var functionsCustomDomain: Functions?
  private let transport = TestTransport()
  let appCheckFake = FIRAppCheckFake()

  override func setUp() {
    super.setUp()
    functions = Functions(
      projectID: "my-project",
      region: "my-region",
      customDomain: nil,
      auth: nil,
      messaging: nil,
      appCheck: appCheckFake,
      httpClient: FirebaseHTTPClient(transport: transport)
    )
    functionsCustomDomain = Functions(projectID: "my-project", region: "my-region",
                                      customDomain: "https://mydomain.com", auth: nil,
                                      messaging: nil, appCheck: nil,
                                      httpClient: FirebaseHTTPClient(transport: transport))
  }

  override func tearDown() {
    functions = nil
    functionsCustomDomain = nil
    transport.handler = nil
    transport.lastPolicy = nil
    super.tearDown()
  }

  func testFunctionsInstanceIsStablePerApp() throws {
    let options = FirebaseOptions(googleAppID: "0:0000000000000:ios:0000000000000000",
                                  gcmSenderID: "00000000000000000-00000000000-000000000")
    options.projectID = "myProjectID"
    FirebaseApp.configure(options: options)
    var functions1 = Functions.functions()
    var functions2 = Functions.functions(app: FirebaseApp.app()!)
    XCTAssertEqual(functions1, functions2)

    FirebaseApp.configure(name: "test", options: options)
    let app2 = try XCTUnwrap(FirebaseApp.app(name: "test"))
    functions2 = Functions.functions(app: app2, region: "us-central2")
    XCTAssertNotEqual(functions1, functions2)

    functions1 = Functions.functions(app: app2, region: "us-central2")
    XCTAssertEqual(functions1, functions2)

    functions1 = Functions.functions(customDomain: "test_domain")
    functions2 = Functions.functions(region: "us-central1")
    XCTAssertNotEqual(functions1, functions2)

    functions2 = Functions.functions(app: FirebaseApp.app()!, customDomain: "test_domain")
    XCTAssertEqual(functions1, functions2)
  }

  func testFunctionURLForName() throws {
    XCTAssertEqual(
      functions?.functionURL(for: "my-endpoint")?.absoluteString,
      "https://my-region-my-project.cloudfunctions.net/my-endpoint"
    )
  }

  func testFunctionURLForNameEmulator() throws {
    functionsCustomDomain?.useEmulator(withHost: "localhost", port: 5005)
    XCTAssertEqual(
      functionsCustomDomain?.functionURL(for: "my-endpoint")?.absoluteString,
      "http://localhost:5005/my-project/my-region/my-endpoint"
    )
  }

  func testFunctionURLForNameRegionWithEmulatorWithScheme() throws {
    functionsCustomDomain?.useEmulator(withHost: "http://localhost", port: 5005)
    XCTAssertEqual(
      functionsCustomDomain?.functionURL(for: "my-endpoint")?.absoluteString,
      "http://localhost:5005/my-project/my-region/my-endpoint"
    )
  }

  func testFunctionURLForNameCustomDomain() throws {
    XCTAssertEqual(
      functionsCustomDomain?.functionURL(for: "my-endpoint")?.absoluteString,
      "https://mydomain.com/my-endpoint"
    )
  }

  func testSetEmulatorSettings() throws {
    functions?.useEmulator(withHost: "localhost", port: 1000)
    XCTAssertEqual("http://localhost:1000", functions?.emulatorOrigin)
  }

  /// Test that Functions instances get deallocated.
  func testFunctionsLifecycle() throws {
    weak var weakApp: FirebaseApp?
    weak var weakFunctions: Functions?
    try autoreleasepool {
      let options = FirebaseOptions(googleAppID: "0:0000000000000:ios:0000000000000000",
                                    gcmSenderID: "00000000000000000-00000000000-000000000")
      options.projectID = "myProjectID"
      let app1 = FirebaseApp(instanceWithName: "transitory app", options: options)
      weakApp = try XCTUnwrap(app1)
      let functions = Functions(app: app1, region: "transitory-region", customDomain: nil)
      weakFunctions = functions
      XCTAssertNotNil(weakFunctions)
    }
    XCTAssertNil(weakApp)
    XCTAssertNil(weakFunctions)
  }

  // MARK: - App Check Integration

  @MainActor func testCallFunctionWhenUsingLimitedUseAppCheckTokenThenTokenSuccess() {
    // Given
    // Stub returns of two different kinds of App Check tokens. Only the
    // limited use token should be present in Functions's request header.
    appCheckFake.tokenResult = FIRAppCheckTokenResultFake(token: "shared_valid_token", error: nil)
    appCheckFake.limitedUseTokenResult = FIRAppCheckTokenResultFake(
      token: "limited_use_valid_token",
      error: nil
    )

    let httpRequestExpectation = expectation(description: "HTTPRequestExpectation")
    transport.handler = { request in
      let appCheckTokenHeader = request.value(forHTTPHeaderField: "X-Firebase-AppCheck")
      // Assert that header contains limited use token.
      XCTAssertEqual(appCheckTokenHeader, "limited_use_valid_token")
      httpRequestExpectation.fulfill()
      return TestTransport.ok(#"{"data":"May the force be with you!"}"#, for: request)
    }

    // When
    let options = HTTPSCallableOptions(requireLimitedUseAppCheckTokens: true)

    // Then
    let completionExpectation = expectation(description: "completionExpectation")
    functions?
      .httpsCallable("fake_func", options: options)
      .call { result, error in
        guard let result = result else {
          return XCTFail("Unexpected error: \(error!).")
        }

        XCTAssertEqual(result.data as! String, "May the force be with you!")

        completionExpectation.fulfill()
      }

    waitForExpectations(timeout: 1.5)
  }

  @MainActor func testCallFunctionWhenLimitedUseAppCheckTokenDisabledThenCallWithoutToken() {
    // Given
    let limitedUseDummyToken = "limited use dummy token"
    appCheckFake.limitedUseTokenResult = FIRAppCheckTokenResultFake(
      token: limitedUseDummyToken,
      error: NSError(domain: #function, code: -1)
    )

    let httpRequestExpectation = expectation(description: "HTTPRequestExpectation")
    transport.handler = { request in
      // Assert that header does not contain an AppCheck token.
      request.allHTTPHeaderFields?.forEach { key, value in
        if key == "X-Firebase-AppCheck" {
          XCTAssertNotEqual(value, limitedUseDummyToken)
        }
      }

      httpRequestExpectation.fulfill()
      return TestTransport.ok(#"{"data":"May the force be with you!"}"#, for: request)
    }

    // When
    let options = HTTPSCallableOptions(requireLimitedUseAppCheckTokens: false)

    // Then
    let completionExpectation = expectation(description: "completionExpectation")
    functions?
      .httpsCallable("fake_func", options: options)
      .call { result, error in
        guard let result = result else {
          return XCTFail("Unexpected error: \(error!).")
        }

        XCTAssertEqual(result.data as! String, "May the force be with you!")

        completionExpectation.fulfill()
      }

    waitForExpectations(timeout: 1.5)
  }

  @MainActor func testCallFunctionWhenLimitedUseAppCheckTokenCannotBeGeneratedThenCallWithPlaceholderToken() {
    // Given
    appCheckFake.limitedUseTokenResult = FIRAppCheckTokenResultFake(
      token: "limited use token",
      error: NSError(domain: #function, code: -1)
    )
    let expectedToken = appCheckFake.limitedUseTokenResult.token

    let httpRequestExpectation = expectation(description: "HTTPRequestExpectation")
    transport.handler = { request in
      // Assert that header contains the placeholder token.
      XCTAssertEqual(request.allHTTPHeaderFields?["X-Firebase-AppCheck"], expectedToken)
      httpRequestExpectation.fulfill()
      return TestTransport.ok(#"{"data":"May the force be with you!"}"#, for: request)
    }

    // When
    let options = HTTPSCallableOptions(requireLimitedUseAppCheckTokens: true)

    // Then
    let completionExpectation = expectation(description: "completionExpectation")
    functions?
      .httpsCallable("fake_func", options: options)
      .call { result, error in
        guard let result = result else {
          return XCTFail("Unexpected error: \(error!).")
        }

        XCTAssertEqual(result.data as! String, "May the force be with you!")

        completionExpectation.fulfill()
      }

    waitForExpectations(timeout: 1.5)
  }

  @MainActor func testCallFunctionWhenAppCheckIsInstalledAndFACTokenSuccess() {
    // Stub returns of two different kinds of App Check tokens. Only the
    // shared use token should be present in Functions's request header.
    appCheckFake.tokenResult = FIRAppCheckTokenResultFake(token: "shared_valid_token", error: nil)
    appCheckFake.limitedUseTokenResult = FIRAppCheckTokenResultFake(
      token: "limited_use_valid_token",
      error: nil
    )

    let networkError = NSError(
      domain: "testCallFunctionWhenAppCheckIsInstalled",
      code: -1,
      userInfo: nil
    )

    let httpRequestExpectation = expectation(description: "HTTPRequestExpectation")
    transport.handler = { request in
      let appCheckTokenHeader = request.value(forHTTPHeaderField: "X-Firebase-AppCheck")
      XCTAssertEqual(appCheckTokenHeader, "shared_valid_token")
      httpRequestExpectation.fulfill()
      throw networkError
    }

    let completionExpectation = expectation(description: "completionExpectation")
    functions?
      .httpsCallable("fake_func")
      .call { result, error in
        guard let error = error else {
          return XCTFail("Unexpected success: \(result!).")
        }

        XCTAssertEqual(error as NSError, networkError)
        XCTAssert(Thread.isMainThread)
        completionExpectation.fulfill()
      }

    waitForExpectations(timeout: 1.5)
  }

  func testAsyncCallFunctionWhenAppCheckIsNotInstalled() async {
    let networkError = NSError(
      domain: "testCallFunctionWhenAppCheckIsInstalled",
      code: -1,
      userInfo: nil
    )

    let httpRequestExpectation = expectation(description: "HTTPRequestExpectation")
    transport.handler = { request in
      let appCheckTokenHeader = request.value(forHTTPHeaderField: "X-Firebase-AppCheck")
      XCTAssertNil(appCheckTokenHeader)
      httpRequestExpectation.fulfill()
      throw networkError
    }

    do {
      _ = try await functionsCustomDomain?
        .callFunction(
          at: URL(string: "https://example.com/fake_func")!,
          withObject: nil,
          options: nil,
          timeout: 10
        )
      XCTFail("Expected an error")
    } catch {
      XCTAssertEqual(error as NSError, networkError)
    }

    await fulfillment(of: [httpRequestExpectation], timeout: 1.5)
  }

  func testCallFunctionWhenAppCheckIsNotInstalled() async {
    let networkError = NSError(
      domain: "testCallFunctionWhenAppCheckIsInstalled",
      code: -1,
      userInfo: nil
    )

    transport.handler = { request in
      let appCheckTokenHeader = request.value(forHTTPHeaderField: "X-Firebase-AppCheck")
      XCTAssertNil(appCheckTokenHeader)
      throw networkError
    }

    do {
      _ = try await functionsCustomDomain?.callFunction(
        at: URL(string: "https://example.com/fake_func")!,
        withObject: nil,
        options: nil,
        timeout: 10
      )
      XCTFail("Unexpected success from functions?.callFunction")
    } catch {
      XCTAssertEqual(error as NSError, networkError)
    }
  }

  @MainActor func testCallFunctionOverHttpWithoutLocalhostFailsWhenTokensPresent() {
    let authFake = FIRAuthInteropFake(token: "fake_auth_token", userID: nil, error: nil)
    let functionsInsecure = Functions(
      projectID: "my-project",
      region: "my-region",
      customDomain: nil,
      auth: authFake,
      messaging: nil,
      appCheck: appCheckFake,
      httpClient: FirebaseHTTPClient(transport: transport)
    )
    functionsInsecure.useEmulator(withHost: "10.0.0.1", port: 5005)
    appCheckFake.tokenResult = FIRAppCheckTokenResultFake(token: "shared_valid_token", error: nil)

    let completionExpectation = expectation(description: "completionExpectation")
    functionsInsecure
      .httpsCallable("fake_func")
      .call { result, error in
        let nsError = error as NSError?
        XCTAssertEqual(nsError?.domain, FunctionsErrorDomain)
        XCTAssertEqual(nsError?.code, FunctionsErrorCode.unauthenticated.rawValue)
        completionExpectation.fulfill()
      }

    waitForExpectations(timeout: 1.5)
  }

  @MainActor func testCallFunctionOverHttpWithoutLocalhostSucceedsWhenNoTokensPresent() {
    let functionsInsecure = Functions(
      projectID: "my-project",
      region: "my-region",
      customDomain: nil,
      auth: nil,
      messaging: nil,
      appCheck: nil,
      httpClient: FirebaseHTTPClient(transport: transport)
    )
    functionsInsecure.useEmulator(withHost: "10.0.0.1", port: 5005)

    let httpRequestExpectation = expectation(description: "HTTPRequestExpectation")
    transport.handler = { request in
      XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
      XCTAssertNil(request.value(forHTTPHeaderField: "X-Firebase-AppCheck"))
      httpRequestExpectation.fulfill()
      return TestTransport.ok(#"{"data":"success"}"#, for: request)
    }

    let completionExpectation = expectation(description: "completionExpectation")
    functionsInsecure
      .httpsCallable("fake_func")
      .call { result, error in
        XCTAssertNil(error)
        completionExpectation.fulfill()
      }

    waitForExpectations(timeout: 1.5)
  }

  @MainActor func testCallFunctionOverHttpWithLocalhostDoesAttachTokens() {
    let authFake = FIRAuthInteropFake(token: "fake_auth_token", userID: nil, error: nil)
    let functionsLocal = Functions(
      projectID: "my-project",
      region: "my-region",
      customDomain: nil,
      auth: authFake,
      messaging: nil,
      appCheck: appCheckFake,
      httpClient: FirebaseHTTPClient(transport: transport)
    )
    functionsLocal.useEmulator(withHost: "localhost", port: 5005)
    appCheckFake.tokenResult = FIRAppCheckTokenResultFake(token: "shared_valid_token", error: nil)

    let httpRequestExpectation = expectation(description: "HTTPRequestExpectation")
    transport.handler = { request in
      XCTAssertEqual(
        request.value(forHTTPHeaderField: "Authorization"),
        "Bearer fake_auth_token"
      )
      XCTAssertEqual(
        request.value(forHTTPHeaderField: "X-Firebase-AppCheck"),
        "shared_valid_token"
      )
      httpRequestExpectation.fulfill()
      return TestTransport.ok(#"{"data":"success"}"#, for: request)
    }

    let completionExpectation = expectation(description: "completionExpectation")
    functionsLocal
      .httpsCallable("fake_func")
      .call { result, error in
        completionExpectation.fulfill()
      }

    waitForExpectations(timeout: 1.5)
  }

  func testDefaultRequestPolicy() async throws {
    transport.handler = { request in
      TestTransport.ok(#"{"data":"ok"}"#, for: request)
    }
    let functions = try XCTUnwrap(self.functions)

    _ = try await functions.httpsCallable("fake_func").call()

    let policy = try XCTUnwrap(transport.lastPolicy)
    XCTAssertFalse(policy.allowsInsecureHTTP)
    XCTAssertFalse(policy.allowsLoopbackHTTP)
    XCTAssertEqual(
      policy.trustedRedirectHosts,
      HTTPRequestPolicy.defaultTrustedRedirectHosts
        .union(["my-region-my-project.cloudfunctions.net"])
    )
  }

  func testEmulatorRequestPolicyAllowsInsecureHTTP() async throws {
    transport.handler = { request in
      TestTransport.ok(#"{"data":"ok"}"#, for: request)
    }
    let functions = try XCTUnwrap(self.functions)
    functions.useEmulator(withHost: "localhost", port: 5005)

    _ = try await functions.httpsCallable("fake_func").call()

    let policy = try XCTUnwrap(transport.lastPolicy)
    XCTAssertTrue(policy.allowsInsecureHTTP)
    XCTAssertFalse(policy.allowsLoopbackHTTP)
    XCTAssertEqual(
      policy.trustedRedirectHosts,
      HTTPRequestPolicy.defaultTrustedRedirectHosts
        .union(["my-region-my-project.cloudfunctions.net"])
    )
  }

  func testCancellingTheCallingTaskThrowsCancellationError() async throws {
    let requestStarted = expectation(description: "requestStarted")
    transport.handler = { _ in
      requestStarted.fulfill()
      // Wait for the calling task to be cancelled.
      try await Task.sleep(nanoseconds: 60 * NSEC_PER_SEC)
      throw URLError(.timedOut)
    }
    let functions = try XCTUnwrap(self.functions)

    let call = Task { _ = try await functions.httpsCallable("fake_func").call() }
    await fulfillment(of: [requestStarted], timeout: 1.5)
    call.cancel()

    do {
      try await call.value
      XCTFail("Expected the call to be cancelled")
    } catch {
      XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)")
    }
  }

  func testAlreadyCancelledTaskDoesNotFetchTokensOrSendRequest() async throws {
    let spyAppCheck = SpyAppCheckFake()
    let functions = Functions(
      projectID: "my-project",
      region: "my-region",
      customDomain: nil,
      auth: nil,
      messaging: nil,
      appCheck: spyAppCheck,
      httpClient: FirebaseHTTPClient(transport: transport)
    )
    let options = HTTPSCallableOptions(requireLimitedUseAppCheckTokens: true)

    let call = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      _ = try await functions.httpsCallable("fake_func", options: options).call()
    }

    do {
      try await call.value
      XCTFail("Expected the call to be cancelled")
    } catch {
      XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)")
    }
    XCTAssertEqual(spyAppCheck.tokenCallCount, 0)
    XCTAssertEqual(spyAppCheck.limitedUseTokenCallCount, 0)
  }

  func testTaskCancelledDuringTokenFetchThrowsCancellationError() async throws {
    let tokenFetchStarted = expectation(description: "tokenFetchStarted")
    let spyAppCheck = SpyAppCheckFake {
      tokenFetchStarted.fulfill()
    }
    let functions = Functions(
      projectID: "my-project",
      region: "my-region",
      customDomain: nil,
      auth: nil,
      messaging: nil,
      appCheck: spyAppCheck,
      httpClient: FirebaseHTTPClient(transport: transport)
    )
    // Non-loopback HTTP causes `makeRequest` to throw `FunctionsError.unauthenticated` if reached.
    functions.useEmulator(withHost: "10.0.0.1", port: 5005)
    let options = HTTPSCallableOptions(requireLimitedUseAppCheckTokens: true)

    let call = Task {
      _ = try await functions.httpsCallable("fake_func", options: options).call()
    }
    await fulfillment(of: [tokenFetchStarted], timeout: 1.5)
    call.cancel()
    spyAppCheck.completePendingLimitedUseTokenFetch()

    do {
      try await call.value
      XCTFail("Expected the call to be cancelled")
    } catch {
      XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)")
    }
    XCTAssertEqual(spyAppCheck.limitedUseTokenCallCount, 1)
  }

  func testTransportErrorThrowsUnavailableWithUnderlyingURLError() async throws {
    let functions = try XCTUnwrap(self.functions)
    for code in [
      URLError.Code.notConnectedToInternet,
      .cannotConnectToHost,
      .networkConnectionLost,
    ] {
      transport.handler = { _ in throw URLError(code) }

      do {
        _ = try await functions.httpsCallable("fake_func").call()
        XCTFail("Expected an error for \(code)")
      } catch {
        let functionsError = error as NSError
        XCTAssertEqual(functionsError.domain, FunctionsErrorDomain, "\(code)")
        XCTAssertEqual(functionsError.code, FunctionsErrorCode.unavailable.rawValue, "\(code)")
        XCTAssertEqual(functionsError.localizedDescription, "UNAVAILABLE", "\(code)")
        let underlying = try XCTUnwrap(
          functionsError.userInfo[NSUnderlyingErrorKey] as? URLError,
          "\(code)"
        )
        XCTAssertEqual(underlying.code, code)
      }
    }
  }

  func testTimedOutTransportErrorThrowsDeadlineExceeded() async throws {
    let functions = try XCTUnwrap(self.functions)
    transport.handler = { _ in throw URLError(.timedOut) }

    do {
      _ = try await functions.httpsCallable("fake_func").call()
      XCTFail("Expected an error")
    } catch {
      let functionsError = error as NSError
      XCTAssertEqual(functionsError.domain, FunctionsErrorDomain)
      XCTAssertEqual(functionsError.code, FunctionsErrorCode.deadlineExceeded.rawValue)
    }
  }

  func testCancelledTransportErrorIsThrownUnchanged() async throws {
    let functions = try XCTUnwrap(self.functions)
    transport.handler = { _ in throw URLError(.cancelled) }

    do {
      _ = try await functions.httpsCallable("fake_func").call()
      XCTFail("Expected an error")
    } catch {
      let transportError = error as NSError
      XCTAssertEqual(transportError.domain, NSURLErrorDomain)
      XCTAssertEqual(transportError.code, NSURLErrorCancelled)
    }
  }
}

/// Answers each request with `handler` instead of sending it.
private final class TestTransport: HTTPTransport, @unchecked Sendable {
  typealias Handler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

  private let lock = NSLock()
  private var _handler: Handler?
  private var _lastPolicy: HTTPRequestPolicy?

  var handler: Handler? {
    get { lock.withLock { _handler } }
    set { lock.withLock { _handler = newValue } }
  }

  var lastPolicy: HTTPRequestPolicy? {
    get { lock.withLock { _lastPolicy } }
    set { lock.withLock { _lastPolicy = newValue } }
  }

  /// A 200 response with a JSON body.
  static func ok(_ json: String, for request: URLRequest) -> (Data, HTTPURLResponse) {
    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
    return (Data(json.utf8), response)
  }

  func data(for request: URLRequest,
            policy: HTTPRequestPolicy) async throws -> (Data, HTTPURLResponse) {
    lastPolicy = policy
    guard let handler else {
      XCTFail("Unexpected request to \(request.url?.absoluteString ?? "nil")")
      throw URLError(.resourceUnavailable)
    }
    return try await handler(request)
  }
}

private final class SpyAppCheckFake: FIRAppCheckFake, @unchecked Sendable {
  private let lock = NSLock()
  private var _tokenCallCount = 0
  private var _limitedUseTokenCallCount = 0
  private let onLimitedUseTokenRequest: (@Sendable () -> Void)?
  private var _pendingLimitedUseCompletion: AppCheckTokenHandlerInterop?

  var tokenCallCount: Int { lock.withLock { _tokenCallCount } }
  var limitedUseTokenCallCount: Int { lock.withLock { _limitedUseTokenCallCount } }

  init(onLimitedUseTokenRequest: (@Sendable () -> Void)? = nil) {
    self.onLimitedUseTokenRequest = onLimitedUseTokenRequest
    super.init()
  }

  override func getToken(forcingRefresh: Bool,
                         completion handler: @escaping AppCheckTokenHandlerInterop) {
    lock.withLock { _tokenCallCount += 1 }
    super.getToken(forcingRefresh: forcingRefresh, completion: handler)
  }

  override func getLimitedUseToken(completion handler: @escaping AppCheckTokenHandlerInterop) {
    let shouldHold = lock.withLock { () -> Bool in
      _limitedUseTokenCallCount += 1
      if onLimitedUseTokenRequest != nil {
        _pendingLimitedUseCompletion = handler
        return true
      }
      return false
    }
    if shouldHold {
      onLimitedUseTokenRequest?()
    } else {
      super.getLimitedUseToken(completion: handler)
    }
  }

  func completePendingLimitedUseTokenFetch() {
    let completion = lock.withLock {
      let pending = _pendingLimitedUseCompletion
      _pendingLimitedUseCompletion = nil
      return pending
    }
    completion?(limitedUseTokenResult)
  }
}
