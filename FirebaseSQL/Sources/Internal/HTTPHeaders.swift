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
struct HTTPHeaders: Sendable, Equatable, Sequence {
  private(set) var headers: [HTTPHeader] = []

  init() {}

  init(_ dictionary: [String: String]) {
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

  /// The headers with the names in lowercase and the values without the whitespace at their start
  /// and end, which HTTP ignores, to compare two sets of headers.
  var normalized: [String: String] {
    var normalized: [String: String] = [:]
    for header in headers {
      normalized[header.name.lowercased()] = header.value.trimmingCharacters(in: .whitespaces)
    }
    return normalized
  }

  // MARK: - Names

  /// Whether `name` is `Prefer`, ignoring case.
  static func isPrefer(_ name: String) -> Bool {
    name.caseInsensitiveCompare("Prefer") == .orderedSame
  }

  /// The headers that the SDK reserves, in lowercase: the headers that it sets itself,
  /// `Authorization`, which the server also reads as a credential, and the routing and heartbeat
  /// headers that Firebase reserves. An app can't set them, so that the tokens and the schema of a
  /// request always come from the app and the config, the server records the real versions and app
  /// ID, and a request reaches the service of its URL.
  static let reserved: Set<String> = [
    "x-firebase-auth-token",
    // The server rejects a request with both this header and the token of a signed-in user, and
    // reads an OAuth token in it as an administrator.
    "authorization",
    "x-firebase-appcheck",
    "x-goog-api-client",
    "x-client-version",
    "x-firebase-gmpid",
    "accept-profile",
    "content-profile",
    // The SDK numbers the retries itself.
    "x-retry-count",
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

  /// Returns why a header can't be set, or `nil` when it can: a name that is reserved or that is
  /// not a valid header name, or a value with a line break, which would start another header.
  ///
  /// - Parameter source: Where the header comes from, for the message, for example `setHeader()`.
  static func validationError(name: String, value: String, source: String) -> FirebaseSQLError? {
    let lowercaseName = name.lowercased()
    if reserved.contains(lowercaseName) {
      let schemaHint = lowercaseName.hasSuffix("-profile")
        ? " Use ServiceConfig.schemaName to choose the schema." : ""
      return .client(
        FirebaseSQLError.Code.reservedHeader,
        "The header \"\(name)\" is reserved by Firebase SQL and cannot be set with " +
          "\(source). The reserved headers, compared ignoring case, are " +
          "\(reserved.sorted().joined(separator: ", ")).\(schemaHint)"
      )
    }
    if name.isEmpty || !name.unicodeScalars.allSatisfy({ tokenCharacters.contains($0) }) {
      return .invalidArgument(
        "The header name \"\(name)\" passed to \(source) is not a valid HTTP header name."
      )
    }
    // The scalars, because "\r\n" is one `Character`, which is neither "\r" nor "\n".
    if value.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) {
      return .invalidArgument(
        "The value of the header \"\(name)\" passed to \(source) contains a line break or " +
          "a null character."
      )
    }
    return nil
  }
}
