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

@testable import FirebaseSQL

private import FirebaseCoreInternal

/// A response that ``TransportFake`` returns.
struct FakeResponse: Sendable {
  var status: Int
  var body: Data
  var headers: [String: String]

  init(status: Int = 200, body: Data = Data(), headers: [String: String] = [:]) {
    self.status = status
    self.body = body
    self.headers = headers
  }

  /// A response with a JSON body.
  static func json(_ text: String, status: Int = 200,
                   headers: [String: String] = [:]) -> FakeResponse {
    var headers = headers
    headers["Content-Type"] = headers["Content-Type"] ?? "application/json"
    return FakeResponse(status: status, body: Data(text.utf8), headers: headers)
  }

  /// A response with a text body, empty by default.
  static func status(_ status: Int, body: String = "",
                     headers: [String: String] = [:]) -> FakeResponse {
    FakeResponse(status: status, body: Data(body.utf8), headers: headers)
  }

  /// The `401` that the Google API layer answers for a token that it rejects.
  static let unauthenticated = FakeResponse.json(
    #"{"error":{"code":401,"message":"The token is not valid.","status":"UNAUTHENTICATED"}}"#,
    status: 401
  )

  /// A `503` without body, after which a read is sent again.
  static let unavailable = FakeResponse.status(503)
}

/// An `HTTPTransport` that records the requests, and answers them with the responses or errors that
/// a test queued, with a handler, or with a default response.
///
/// The conformance names the module, because FirebaseCoreInternal, which this file imports for
/// `UnfairLock`, has an `HTTPTransport` of its own.
final class TransportFake: FirebaseSQL.HTTPTransport {
  /// Answers the request with the given index, from 0.
  typealias Handler = @Sendable (URLRequest, Int) async throws -> FakeResponse

  private struct State {
    var requests: [URLRequest] = []
    var outcomes: [Result<FakeResponse, any Error>] = []
  }

  private let state: UnfairLock<State>
  private let handler: Handler?
  private let defaultResponse: FakeResponse

  /// Creates a transport that answers with `outcomes`, in order, and then with `defaultResponse`.
  init(_ outcomes: [Result<FakeResponse, any Error>] = [],
       defaultResponse: FakeResponse = .json("[]")) {
    state = UnfairLock(State(outcomes: outcomes))
    handler = nil
    self.defaultResponse = defaultResponse
  }

  /// Creates a transport that answers with `responses`, in order, and then with `defaultResponse`.
  convenience init(responses: [FakeResponse], defaultResponse: FakeResponse = .json("[]")) {
    self.init(responses.map { .success($0) }, defaultResponse: defaultResponse)
  }

  /// Creates a transport whose `handler` answers every request.
  init(handler: @escaping Handler) {
    state = UnfairLock(State())
    self.handler = handler
    defaultResponse = .json("[]")
  }

  /// The requests that the transport received, in order.
  var requests: [URLRequest] {
    state.withLock { $0.requests }
  }

  /// Queues a response.
  func enqueue(_ response: FakeResponse) {
    state.withLock { $0.outcomes.append(.success(response)) }
  }

  /// Queues an error.
  func enqueue(error: any Error) {
    state.withLock { $0.outcomes.append(.failure(error)) }
  }

  func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let (index, outcome) = state.withLock { state -> (Int, Result<FakeResponse, any Error>?) in
      state.requests.append(request)
      let outcome = state.outcomes.isEmpty ? nil : state.outcomes.removeFirst()
      return (state.requests.count - 1, outcome)
    }
    let response: FakeResponse
    if let handler {
      response = try await handler(request, index)
    } else if let outcome {
      response = try outcome.get()
    } else {
      response = defaultResponse
    }
    let url = request.url ?? URL(string: "https://example.com")!
    let httpResponse = HTTPURLResponse(url: url, statusCode: response.status,
                                       httpVersion: "HTTP/1.1",
                                       headerFields: response.headers)!
    return (response.body, httpResponse)
  }
}
