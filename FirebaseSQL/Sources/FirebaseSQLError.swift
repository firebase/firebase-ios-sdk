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

/// An error that Firebase SQL throws: an error response of PostgREST or of the Firebase SQL
/// service, or an error that the SDK finds itself.
///
/// The fields match the PostgREST error object, so code that reads `code`, `message`, `details`,
/// and `hint` works with the codes of PostgREST (`PGRST116`) and the SQLSTATEs of PostgreSQL
/// (`23505`). ``category`` tells where the error comes from.
///
/// For an error that the SDK finds itself, ``code`` is one of the constants of ``Code``, such as
/// ``Code/invalidArgument``.
///
/// Firebase SQL throws other errors as they are: a `URLError` when no response arrives, the error
/// of Firebase Authentication when the token of the signed-in user can't be retrieved or
/// refreshed, a `DecodingError` or an `EncodingError` from `JSONDecoder` or `JSONEncoder`, and a
/// `CancellationError` when the task is cancelled.
///
/// ```swift
/// do {
///   let todos: [Todo] = try await sql.from("todos").select().execute().value
/// } catch let error as FirebaseSQLError where error.code == "42501" {
///   // The database doesn't allow the signed-in user to read the table.
/// } catch let error as FirebaseSQLError where error.code == FirebaseSQLError.Code.invalidArgument
/// {
///   // The SDK rejected an argument before sending the request.
/// } catch let error as URLError {
///   // No response.
/// }
/// ```
public struct FirebaseSQLError: Error, Sendable, Hashable {
  /// A human-readable description of the error.
  public let message: String

  /// Where the error comes from: PostgREST, the Firebase SQL service, or the SDK.
  public let category: FirebaseSQLErrorCategory

  /// The code of the error: a PostgREST code (`PGRST116`), a PostgreSQL SQLSTATE (`23505`), a
  /// status of the Firebase SQL service (`PERMISSION_DENIED`), or, for the
  /// ``FirebaseSQLErrorCategory/client`` category, one of the constants of ``Code``, such as
  /// `INVALID_ARGUMENT` or `RESERVED_HEADER`. An HTTP error response that gives no code, for
  /// example the error page of a
  /// proxy, gets the code of its HTTP status, as in the other Firebase SQL SDKs: `INVALID_ARGUMENT`
  /// for 400, `UNAUTHENTICATED` for 401, `PERMISSION_DENIED` for 403, `NOT_FOUND` for 404,
  /// `RESOURCE_EXHAUSTED` for 429, `INTERNAL` for 500, `UNIMPLEMENTED` for 501, `UNAVAILABLE` for
  /// 503, `DEADLINE_EXCEEDED` for 504, and `OTHER` for the other statuses.
  public let code: String?

  /// The HTTP status of the response, or `nil` for an error that the SDK found before it sent the
  /// request.
  public let status: Int?

  /// The details that the server sent, for example `The result contains 0 rows`, or `nil`. An
  /// error response without details gets the standard reason phrase of its HTTP status, for
  /// example `Not Found`, or `nil` for a status without one.
  public let details: String?

  /// A hint from the server about how to fix the error, or `nil`.
  public let hint: String?

  /// Creates an error, for example to stand in for the error of a request in a test.
  ///
  /// ```swift
  /// let duplicate = FirebaseSQLError(
  ///   message: "duplicate key value violates unique constraint \"todos_pkey\"",
  ///   category: .postgrest,
  ///   code: "23505",
  ///   status: 409
  /// )
  /// ```
  ///
  /// - Parameters:
  ///   - message: A human-readable description of the error.
  ///   - category: Where the error comes from.
  ///   - code: The code of the error, or `nil`.
  ///   - status: The HTTP status of the response, or `nil`.
  ///   - details: The details of the error, or `nil`.
  ///   - hint: A hint about how to fix the error, or `nil`.
  public init(message: String,
              category: FirebaseSQLErrorCategory,
              code: String? = nil,
              status: Int? = nil,
              details: String? = nil,
              hint: String? = nil) {
    self.message = message
    self.category = category
    self.code = code
    self.status = status
    self.details = details
    self.hint = hint
  }
}

extension FirebaseSQLError {
  /// The codes of the errors that the SDK reports itself, in the
  /// ``FirebaseSQLErrorCategory/client`` category, which are the same in every Firebase SQL SDK.
  ///
  /// The other categories carry the codes of the server, which Firebase SQL passes on as they are.
  /// Later versions can add codes.
  public enum Code {
    /// An argument that Firebase SQL rejects, for example an empty table name, `limit(-1)`, or a
    /// modifier that the request can't use, such as `maxAffected(_:)` on a `select()`.
    public static let invalidArgument = "INVALID_ARGUMENT"

    /// A custom header that Firebase SQL reserves for itself.
    public static let reservedHeader = "RESERVED_HEADER"

    /// A call of ``SQL/initialize(app:config:settings:)`` with other settings than those of the
    /// instance that already exists.
    public static let alreadyInitialized = "ALREADY_INITIALIZED"

    /// A request of a terminated ``SQL`` instance.
    public static let terminated = "TERMINATED"
  }

  /// Returns an error that the SDK found itself, in the ``FirebaseSQLErrorCategory/client``
  /// category.
  static func client(_ code: String, _ message: String, status: Int? = nil) -> FirebaseSQLError {
    FirebaseSQLError(message: message, category: .client, code: code, status: status)
  }

  /// Returns an `INVALID_ARGUMENT` client error.
  static func invalidArgument(_ message: String) -> FirebaseSQLError {
    client(Code.invalidArgument, message)
  }
}

extension FirebaseSQLError: LocalizedError {
  public var errorDescription: String? {
    message
  }
}

extension FirebaseSQLError: CustomStringConvertible {
  public var description: String {
    var fields = ["category: \(category)"]
    if let code { fields.append("code: \(code)") }
    if let status { fields.append("status: \(status)") }
    if let details { fields.append("details: \(details)") }
    if let hint { fields.append("hint: \(hint)") }
    return "FirebaseSQLError(\(fields.joined(separator: ", "))): \(message)"
  }
}

/// Where a ``FirebaseSQLError`` comes from.
///
/// Later versions can add categories, so a `switch` over a category needs a `default` case.
public struct FirebaseSQLErrorCategory: Sendable, Hashable, CustomStringConvertible {
  /// PostgREST or PostgreSQL rejected the request. ``FirebaseSQLError/code`` is a PostgREST code,
  /// such as `PGRST116`, or a SQLSTATE, such as `23505`.
  public static let postgrest = FirebaseSQLErrorCategory(rawValue: "sql-postgrest")

  /// The Firebase SQL service rejected the request, for example because of a token, App Check, or a
  /// quota, or an HTTP error response didn't come from PostgREST, for example the error page of a
  /// proxy. ``FirebaseSQLError/code`` is the status of the service, such as `PERMISSION_DENIED`,
  /// or the code of the HTTP status when the response gives none, such as `UNAVAILABLE` for 503.
  public static let platform = FirebaseSQLErrorCategory(rawValue: "sql-platform")

  /// The SDK found the error itself. ``FirebaseSQLError/code`` is one of the codes in
  /// ``FirebaseSQLError/Code``.
  public static let client = FirebaseSQLErrorCategory(rawValue: "sql-client")

  /// The category as text, for example `sql-postgrest`, which is the same in every Firebase SQL
  /// SDK.
  public let rawValue: String

  private init(rawValue: String) {
    self.rawValue = rawValue
  }

  public var description: String {
    rawValue
  }
}
