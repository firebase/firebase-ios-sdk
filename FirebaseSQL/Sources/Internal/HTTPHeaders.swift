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

/// An HTTP header.
struct HTTPHeader: Sendable, Equatable {
  let name: String
  let value: String
}

/// HTTP headers whose names are compared ignoring case, in the order in which they were first set.
struct HTTPHeaders: Sendable, Sequence {
  private(set) var headers: [HTTPHeader] = []

  init() {}

  init(_ dictionary: [String: String]) {
    // Sort so the same value always wins when names differ only in case.
    for (name, value) in dictionary.sorted(by: { $0.key < $1.key }) {
      self[name] = value
    }
  }

  /// The value of the header named `name`, ignoring case. Setting a value replaces the header with
  /// the same name in any case, and setting `nil` removes it.
  subscript(name: String) -> String? {
    get {
      headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
    set {
      if let index = headers.firstIndex(where: {
        $0.name.caseInsensitiveCompare(name) == .orderedSame
      }) {
        if let newValue {
          headers[index] = HTTPHeader(name: name, value: newValue)
        } else {
          headers.remove(at: index)
        }
      } else if let newValue {
        headers.append(HTTPHeader(name: name, value: newValue))
      }
    }
  }

  var isEmpty: Bool {
    headers.isEmpty
  }

  func makeIterator() -> IndexingIterator<[HTTPHeader]> {
    headers.makeIterator()
  }

  // MARK: - Names

  /// The headers that the SDK reserves, in lowercase: the headers that it sets itself,
  /// `Authorization`, which the server also reads as a credential, `X-Firebase-Auth-Impersonate`,
  /// with which the Admin SDKs run a request as another user, the routing and heartbeat headers
  /// that Firebase reserves, and the headers of the PostgREST options, which the methods of the
  /// builders control. An app can't set them, so that the tokens and the schema of a request always
  /// come from the app and the config, the server records the real versions and app ID, a request
  /// reaches the service of its URL, and PostgREST applies the options that the methods of the
  /// request set.
  static let reserved: Set<String> = [
    "x-firebase-auth-token",
    // The server rejects a request with both this header and the token of a signed-in user, and
    // reads an OAuth token in it as an administrator.
    "authorization",
    // Only the Admin SDKs set it, to run a request as another user; the server rejects it from
    // other callers.
    "x-firebase-auth-impersonate",
    "x-firebase-appcheck",
    "x-goog-api-client",
    "x-client-version",
    "x-firebase-gmpid",
    "accept-profile",
    "content-profile",
    // The SDK numbers the retries itself.
    "x-retry-count",
    // PostgREST reads these headers for the options that calls such as `count`, `single()`,
    // `csv()`, and `range(from:to:)` set, so a custom value would conflict with them.
    "prefer",
    "accept",
    "content-type",
    "range",
    "range-unit",
    // The SDK sends none of these headers: the load balancer reads the service from the path of the
    // URL instead of the routing headers, and the heartbeat headers are for the Firebase platform.
    "x-firebase-sqlconnect-affinity",
    "x-goog-request-params",
    "x-firebase-client",
    "x-firebase-client-log-type",
  ]

  /// The characters of a header name: the `token` of RFC 9110.
  private static let tokenCharacters = CharacterSet(
    charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
  )

  /// Checks values for both custom headers and the schema headers set by the SDK.
  static func isValidValue(_ value: String) -> Bool {
    // Check scalars because "\r\n" is a single Character.
    !value.unicodeScalars.contains { $0 == "\r" || $0 == "\n" || $0 == "\0" }
  }

  /// Returns why a custom header can't be set, or `nil` when it can.
  ///
  /// - Parameter source: Where the header comes from, for the message of an invalid name or value,
  ///   for example `setHeader()`.
  static func validationError(name: String, value: String, source: String) -> FirebaseSQLError? {
    if name.isEmpty || !name.unicodeScalars.allSatisfy({ tokenCharacters.contains($0) }) {
      return .invalidArgument(
        "The header name \"\(name)\" passed to \(source) is not a valid HTTP header name."
      )
    }
    if reserved.contains(name.lowercased()) {
      return .client(
        FirebaseSQLError.Code.reservedHeader,
        "The header '\(name)' is reserved by the SDK."
      )
    }
    if !isValidValue(value) {
      return .invalidArgument(
        "The value of the header \"\(name)\" passed to \(source) contains a line break or " +
          "a null character."
      )
    }
    return nil
  }
}
