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

import Foundation
import XCTest

@testable import FirebaseSQL

/// Tests `URLSessionTransport` with a `URLProtocol` that answers without network.
///
/// Custom `URLProtocol` classes can't intercept `URLSession` traffic on watchOS, see
/// https://developer.apple.com/documentation/foundation/urlprotocol: the requests would reach the
/// network instead. On watchOS, the tests that need ``StubURLProtocol`` are skipped.
final class TransportTests: XCTestCase {
  /// The answer of ``StubURLProtocol`` to a request whose path doesn't end with `fail` or `hang`.
  private struct Echo: Decodable {
    let url: String
    let method: String
    let headers: [String: String]

    /// The value of the header `name`, ignoring case.
    func header(_ name: String) -> String? {
      headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
  }

  /// Returns a transport whose requests ``StubURLProtocol`` answers, or skips the test on watchOS.
  private static func makeTransport() throws -> URLSessionTransport {
    #if os(watchOS)
      throw XCTSkip("Custom URL protocols are unsupported in watchOS 2 and later.")
    #else
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [StubURLProtocol.self]
      return URLSessionTransport(session: URLSession(configuration: configuration))
    #endif
  }

  private static func request(_ path: String) -> URLRequest {
    URLRequest(url: URL(string: "https://stub.test/\(path)")!)
  }

  func testTheTransportReturnsTheBodyAndTheResponse() async throws {
    var request = Self.request("rows?select=%2A")
    request.setValue("value", forHTTPHeaderField: "X-Test")

    let (data, response) = try await Self.makeTransport().send(request)

    let echo = try JSONDecoder().decode(Echo.self, from: data)
    XCTAssertEqual(response.statusCode, 200)
    XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Range"), "0-0/1")
    XCTAssertEqual(echo.url, "https://stub.test/rows?select=%2A")
    XCTAssertEqual(echo.method, "GET")
    XCTAssertEqual(echo.header("X-Test"), "value")
  }

  func testTheTransportThrowsTheErrorOfARequestWithoutResponse() async throws {
    let transport = try Self.makeTransport()

    let error = await thrownError { try await transport.send(Self.request("fail")) }

    XCTAssertEqual((error as? URLError)?.code, .cannotFindHost)
  }

  func testCancellingTheTaskCancelsTheDataTask() async throws {
    let transport = try Self.makeTransport()
    let request = Self.request("hang")
    let task = Task { _ = try await transport.send(request) }
    try await Task.sleep(nanoseconds: 20_000_000)

    task.cancel()

    let error = await thrownError { try await task.value }
    XCTAssertEqual((error as? URLError)?.code, .cancelled)
  }

  func testATaskThatIsCancelledBeforeTheRequestCancelsTheDataTask() async throws {
    let transport = try Self.makeTransport()
    let request = Self.request("hang")

    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      _ = try await transport.send(request)
    }

    let error = await thrownError { try await task.value }
    XCTAssertEqual((error as? URLError)?.code, .cancelled)
  }

  func testARequestThatIsCancelledBeforeItStartsNeverReachesTheNetwork() async throws {
    let transport = try Self.makeTransport()

    // The data task used to start and then be cancelled, which let a few requests out of
    // thousands reach the network, so many requests are tried.
    for _ in 0 ..< 100 {
      let request = Self.request("unstarted-\(UUID().uuidString)/hang")
      let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        _ = try await transport.send(request)
      }

      let error = await thrownError { try await task.value }

      XCTAssertEqual((error as? URLError)?.code, .cancelled)
      XCTAssertFalse(StubURLProtocol.startedPaths(contains: request.url!.path),
                     "The cancelled request reached the URL protocol")
    }
  }

  func testTheSharedSessionKeepsNoCookiesAndCachesNoResponses() {
    let configuration = URLSessionTransport.shared.session.configuration

    XCTAssertNil(configuration.urlCache)
    XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
    XCTAssertNil(configuration.httpCookieStorage)
    XCTAssertFalse(configuration.httpShouldSetCookies)
  }

  func testARequestReachesTheURLSessionWithItsURLAndItsHeaders() async throws {
    let transport = try Self.makeTransport()
    let app = SQLTestValues.makeApp()
    let serviceURL = try SQLTestValues.config.serviceURL(projectID: SQLTestValues.projectID).get()
    let sql = SQL(app: app, config: SQLTestValues.config, serviceURL: serviceURL,
                  auth: AuthInteropFake(token: "auth-token"), appCheck: nil,
                  transport: transport, retryDelay: { _ in 0 })

    let result: OperationResult<Echo> = try await sql.from("todos").select("id,title")
      .eq("title", value: "a b+c;d")
      .setHeader(name: "X-Trace", value: "t").execute()

    XCTAssertEqual(
      result.value.url,
      SQLTestValues.serviceURL + "/todos?select=id%2Ctitle&title=eq.a%20b%2Bc%3Bd"
    )
    XCTAssertEqual(result.value.method, "GET")
    XCTAssertEqual(result.value.header("x-firebase-auth-token"), "auth-token")
    XCTAssertEqual(result.value.header("X-Trace"), "t")
    XCTAssertEqual(result.count, 1)
  }
}

/// Answers the requests of a `URLSession` without network, according to the last component of the
/// path of their URL: `fail` fails with `URLError.cannotFindHost`, `hang` never answers, and any
/// other path is answered with a JSON object with the URL, the method, and the headers of the
/// request. It records the path of each request that it starts.
private final class StubURLProtocol: URLProtocol {
  /// The paths of the requests that started, from any thread.
  private final class StartedPaths: @unchecked Sendable {
    private let lock = NSLock()
    private var paths = Set<String>()

    func insert(_ path: String) {
      lock.lock()
      defer { lock.unlock() }
      paths.insert(path)
    }

    func contains(_ path: String) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      return paths.contains(path)
    }
  }

  private static let started = StartedPaths()

  /// Whether a request with `path` started.
  static func startedPaths(contains path: String) -> Bool {
    started.contains(path)
  }

  override class func canInit(with request: URLRequest) -> Bool {
    true
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    guard let url = request.url else { return }
    Self.started.insert(url.path)
    switch url.lastPathComponent {
    case "fail":
      client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
    case "hang":
      // The URL session ends the request when its task is cancelled.
      break
    default:
      let echo: [String: Any] = [
        "url": url.absoluteString,
        "method": request.httpMethod ?? "",
        "headers": request.allHTTPHeaderFields ?? [:],
      ]
      let body = (try? JSONSerialization.data(withJSONObject: echo)) ?? Data()
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json", "Content-Range": "0-0/1"]
      )!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: body)
      client?.urlProtocolDidFinishLoading(self)
    }
  }

  override func stopLoading() {}
}
