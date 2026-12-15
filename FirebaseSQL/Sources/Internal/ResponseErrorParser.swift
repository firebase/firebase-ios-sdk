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

/// Turns an HTTP error response into a ``FirebaseSQLError``.
enum ResponseErrorParser {
  /// Returns the error of an HTTP error response.
  ///
  /// - A PostgREST error, `{"code", "message", "details", "hint"}`, is in the
  ///   ``FirebaseSQLErrorCategory/postgrest`` category, with its fields.
  /// - An error of the Google API layer in front of PostgREST, which checks the tokens and the
  ///   quotas for example, `{"error": {"code", "message", "status", "details"}}`, is in the
  ///   ``FirebaseSQLErrorCategory/platform`` category, with its `status` as the code.
  /// - A body that is not a JSON object, for example the error page of a proxy, is in the platform
  ///   category too.
  /// - The server strips the body of the response to a HEAD request, but names the PostgREST error
  ///   code in the `Proxy-Status` header.
  ///
  /// When the error has no message, or a blank one, the message is `HTTP <status>`, followed by
  /// `: ` and the body when the body isn't blank, cut to ``maxBodyCharacters`` characters and an
  /// ellipsis when it is longer, as in the other Firebase SQL SDKs. When the error has no details,
  /// or `null` ones, its details are the standard reason phrase of the status, for example
  /// `Not Found`, as in the other Firebase SQL SDKs, or `nil` for a status without one, such as
  /// 520: `URLSession` doesn't give the reason phrase of the response.
  static func error(status: Int, body: Data, proxyStatus: String?) -> FirebaseSQLError {
    let bodyText = String(data: body, encoding: .utf8) ?? ""
    let isBlank = bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let excerpt = bodyText.count <= maxBodyCharacters
      ? bodyText : bodyText.prefix(maxBodyCharacters) + "\u{2026}"
    let fallbackMessage = isBlank ? "HTTP \(status)" : "HTTP \(status): \(excerpt)"
    let fallbackDetails = standardReasonPhrases[status]

    if isBlank, let code = proxyStatus.flatMap(postgrestCode(inProxyStatus:)) {
      return FirebaseSQLError(message: fallbackMessage, category: .postgrest, code: code,
                              status: status, details: fallbackDetails)
    }

    guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
      return FirebaseSQLError(message: fallbackMessage, category: .platform, status: status,
                              details: fallbackDetails)
    }

    if let googleError = json["error"] as? [String: Any] {
      return FirebaseSQLError(
        message: message(of: googleError) ?? fallbackMessage,
        category: .platform,
        code: text(googleError["status"]),
        status: status,
        details: text(googleError["details"]) ?? fallbackDetails
      )
    }

    let isPostgrestError = json["message"] != nil || json["code"] != nil
    return FirebaseSQLError(
      message: message(of: json) ?? fallbackMessage,
      category: isPostgrestError ? .postgrest : .platform,
      code: text(json["code"]),
      status: status,
      details: text(json["details"]) ?? fallbackDetails,
      hint: text(json["hint"])
    )
  }

  /// The most characters of the body that the message of an error without a message quotes, the
  /// same as in the other Firebase SQL SDKs: the error page of a proxy can be long, and the
  /// messages of errors are often logged.
  static let maxBodyCharacters = 1000

  /// The standard reason phrases of the HTTP error statuses, from RFC 9110 and the RFCs that add
  /// statuses, the same as in the other Firebase SQL SDKs. An error without details gets the
  /// phrase of its status as its details.
  static let standardReasonPhrases: [Int: String] = [
    400: "Bad Request",
    401: "Unauthorized",
    402: "Payment Required",
    403: "Forbidden",
    404: "Not Found",
    405: "Method Not Allowed",
    406: "Not Acceptable",
    407: "Proxy Authentication Required",
    408: "Request Timeout",
    409: "Conflict",
    410: "Gone",
    411: "Length Required",
    412: "Precondition Failed",
    413: "Content Too Large",
    414: "URI Too Long",
    415: "Unsupported Media Type",
    416: "Range Not Satisfiable",
    417: "Expectation Failed",
    421: "Misdirected Request",
    422: "Unprocessable Content",
    425: "Too Early",
    426: "Upgrade Required",
    428: "Precondition Required",
    429: "Too Many Requests",
    431: "Request Header Fields Too Large",
    451: "Unavailable For Legal Reasons",
    500: "Internal Server Error",
    501: "Not Implemented",
    502: "Bad Gateway",
    503: "Service Unavailable",
    504: "Gateway Timeout",
    505: "HTTP Version Not Supported",
    511: "Network Authentication Required",
  ]

  /// The error code in a `Proxy-Status: PostgREST; error=<code>` header.
  static func postgrestCode(inProxyStatus header: String) -> String? {
    for member in header.split(separator: ",") {
      let parameters = member.split(separator: ";").map {
        $0.trimmingCharacters(in: .whitespaces)
      }
      guard let name = parameters.first,
            name.caseInsensitiveCompare("PostgREST") == .orderedSame else {
        continue
      }
      for parameter in parameters.dropFirst() {
        let parts = parameter.split(separator: "=", maxSplits: 1)
        if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "error" {
          let code = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
          return code.isEmpty ? nil : code
        }
      }
    }
    return nil
  }

  /// The `message` field of an error body, or `nil` when it is missing or blank. PostgREST sends
  /// an empty message, for example, when a function raises an exception without a message.
  private static func message(of json: [String: Any]) -> String? {
    guard let message = text(json["message"]),
          !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return nil
    }
    return message
  }

  /// The text of a field: a string as it is, any other JSON value as its JSON text, and `nil` for
  /// a missing field or `null`.
  private static func text(_ value: Any?) -> String? {
    guard let value, !(value is NSNull) else { return nil }
    return PostgrestSyntax.jsonText(value)
  }
}
