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
  /// - A PostgREST error, `{"code", "message", "details", "hint"}` with a string `code`, is in the
  ///   ``FirebaseSQLErrorCategory/postgrest`` category, with its fields.
  /// - An error of the Google API layer in front of PostgREST, which checks the tokens and the
  ///   quotas for example, `{"error": {"code", "message", "status", "details"}}`, alone or in an
  ///   array of one element, is in the ``FirebaseSQLErrorCategory/platform`` category, with its
  ///   `status` as the code.
  /// - Any other body is in the platform category too, with its `status` string, when it has one,
  ///   as the code: a body that is not a JSON object, for example the error page of a proxy or an
  ///   empty body, an OAuth-style error, `{"error": "<text>"}`, a body with a string `status`, and
  ///   a body without a string `code`.
  /// - The server strips the body of the response to a HEAD request, but names the PostgREST error
  ///   code in the `Proxy-Status` header.
  ///
  /// So every error has a code: an error whose response gives none gets the code of its HTTP
  /// status, as ``code(forHTTPStatus:)`` maps it, as in the other Firebase SQL SDKs.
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
    let statusCode = code(forHTTPStatus: status)

    if isBlank, let code = proxyStatus.flatMap(postgrestCode(inProxyStatus:)) {
      return FirebaseSQLError(message: fallbackMessage, category: .postgrest, code: code,
                              status: status, details: fallbackDetails)
    }

    // Without `.fragmentsAllowed`, a body that is `null` or a JSON string fails to parse, like
    // text: neither is a JSON object.
    let parsed = try? JSONSerialization.jsonObject(with: body)
    // The Google API layer sometimes sends its error in an array of one element.
    let envelope = (parsed as? [Any]).flatMap { $0.count == 1 ? $0[0] : nil } ?? parsed
    if let googleError = (envelope as? [String: Any])?["error"] as? [String: Any] {
      return FirebaseSQLError(
        message: message(of: googleError) ?? fallbackMessage,
        category: .platform,
        code: statusText(of: googleError) ?? statusCode,
        status: status,
        details: text(googleError["details"]) ?? fallbackDetails
      )
    }

    // A body that is not a JSON object doesn't come from PostgREST, which always answers an error
    // with a JSON object.
    guard let json = parsed as? [String: Any] else {
      return FirebaseSQLError(message: fallbackMessage, category: .platform, code: statusCode,
                              status: status, details: fallbackDetails)
    }

    // A PostgREST error always has a string code. An OAuth error, `{"error": "<text>"}`, and a body
    // with a string status come from another server.
    let postgrestCode = nonBlankString(json["code"])
    let isPostgrestError = postgrestCode != nil && nonBlankString(json["error"]) == nil &&
      !(json["status"] is String)
    return FirebaseSQLError(
      message: message(of: json) ?? fallbackMessage,
      category: isPostgrestError ? .postgrest : .platform,
      code: isPostgrestError ? postgrestCode : statusText(of: json) ?? statusCode,
      status: status,
      details: text(json["details"]) ?? fallbackDetails,
      hint: text(json["hint"])
    )
  }

  /// Returns the code of an error response that gives none, from its HTTP `status`, the same as
  /// in the other Firebase SQL SDKs: `INVALID_ARGUMENT` for 400, `UNAUTHENTICATED` for 401,
  /// `PERMISSION_DENIED` for 403, `NOT_FOUND` for 404, `RESOURCE_EXHAUSTED` for 429, `INTERNAL`
  /// for 500, `UNIMPLEMENTED` for 501, `UNAVAILABLE` for 503, `DEADLINE_EXCEEDED` for 504, and
  /// `OTHER` for the other statuses.
  static func code(forHTTPStatus status: Int) -> String {
    switch status {
    case 400: "INVALID_ARGUMENT"
    case 401: "UNAUTHENTICATED"
    case 403: "PERMISSION_DENIED"
    case 404: "NOT_FOUND"
    case 429: "RESOURCE_EXHAUSTED"
    case 500: "INTERNAL"
    case 501: "UNIMPLEMENTED"
    case 503: "UNAVAILABLE"
    case 504: "DEADLINE_EXCEEDED"
    default: "OTHER"
    }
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
    for member in splitUnquoted(header[...], separator: ",") {
      let parameters = splitUnquoted(member, separator: ";").map {
        $0.trimmingCharacters(in: .whitespaces)
      }
      guard let name = parameters.first,
            name.caseInsensitiveCompare("PostgREST") == .orderedSame else {
        continue
      }
      for parameter in parameters.dropFirst() {
        let parts = parameter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "error" {
          let code = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
          if !code.isEmpty { return code }
        }
      }
    }
    return nil
  }

  /// A quoted Proxy-Status parameter can contain commas, semicolons and escaped quotes.
  private static func splitUnquoted(_ text: Substring, separator: Character) -> [Substring] {
    var quoted = false
    var escaped = false
    return text.split(omittingEmptySubsequences: false) { character in
      if escaped {
        escaped = false
      } else if quoted, character == "\\" {
        escaped = true
      } else if character == "\"" {
        quoted.toggle()
      }
      return !quoted && character == separator
    }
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
    if let string = value as? String {
      return string
    }
    if let number = value as? NSNumber {
      if CFGetTypeID(number) == CFBooleanGetTypeID() {
        return number.boolValue ? "true" : "false"
      }
      return number.stringValue
    }
    let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes,
                                                     .fragmentsAllowed]
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: options),
          let text = String(data: data, encoding: .utf8) else {
      return "\(value)"
    }
    return text
  }

  /// The `status` of an error body, such as `PERMISSION_DENIED`, without the whitespace around it,
  /// or `nil` when it is not a string, or is blank.
  private static func statusText(of json: [String: Any]) -> String? {
    nonBlankString(json["status"])?.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// `value` when it is a string that isn't blank, or `nil`. A number is not a string:
  /// `JSONSerialization` gives an `NSNumber`, which doesn't cast to `String`.
  private static func nonBlankString(_ value: Any?) -> String? {
    guard let string = value as? String,
          !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return nil
    }
    return string
  }
}
