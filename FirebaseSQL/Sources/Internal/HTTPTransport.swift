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

private import FirebaseCoreInternal

/// Sends an HTTP request, and returns the response, or throws the error of a request that got no
/// HTTP response.
protocol HTTPTransport: Sendable {
  func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// An ``HTTPTransport`` that sends the requests with a `URLSession`.
///
/// Cancelling the task that calls ``send(_:)`` cancels the data task.
struct URLSessionTransport: HTTPTransport {
  /// The session of every instance: ephemeral, so that it keeps no cookies and caches no
  /// responses, because a cached response could return the rows of another user.
  static let shared = URLSessionTransport(session: URLSession(configuration: {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    return configuration
  }()))

  let session: URLSession

  func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let dataTask = CancellableDataTask()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let task = session.dataTask(with: request) { data, response, error in
          if let error {
            continuation.resume(throwing: error)
          } else if let response = response as? HTTPURLResponse {
            continuation.resume(returning: (data ?? Data(), response))
          } else {
            continuation.resume(throwing: URLError(.badServerResponse))
          }
        }
        dataTask.start(task)
      }
    } onCancel: {
      dataTask.cancel()
    }
  }
}

/// A data task that can be cancelled before or after it starts.
private final class CancellableDataTask: Sendable {
  private struct State {
    var task: URLSessionDataTask?
    var isCancelled = false
  }

  private let state = UnfairLock(State())

  /// Starts `task`, or, if ``cancel()`` was called first, cancels it without starting it, so that
  /// the request never reaches the network. Either way, the task calls its completion handler: a
  /// task that is cancelled before it starts completes with `URLError.cancelled`.
  func start(_ task: URLSessionDataTask) {
    let isCancelled = state.withLock { state in
      state.task = task
      return state.isCancelled
    }
    if isCancelled {
      task.cancel()
    } else {
      task.resume()
    }
  }

  func cancel() {
    let task = state.withLock { state in
      state.isCancelled = true
      return state.task
    }
    task?.cancel()
  }
}
