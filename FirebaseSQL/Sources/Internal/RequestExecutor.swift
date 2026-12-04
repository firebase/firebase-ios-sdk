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

/// The response of a request, after the SDK checked it.
struct ExecutedResponse: Sendable {
  /// The body: the rows, the reduced row of `maybeSingle()`, or the text of `csv()`, for example.
  let data: Data
  /// The HTTP status, or 200 for the `maybeSingle()` of a write that found no row.
  let status: Int
  /// The total number of rows, from the `Content-Range` header.
  let count: Int?
  /// The HTTP response.
  let response: HTTPURLResponse
}

/// Sends the requests of one ``SQL`` instance.
///
/// Every request gets the headers that the SDK owns: the headers of the instance, which
/// ``SQL/setHeaders(_:)`` sets, the `Content-Type` of a write, the header of the schema, the
/// tokens, and the telemetry headers. A header of the request wins over a header of the instance,
/// except `Prefer`, whose preferences are merged, the request's first.
///
/// - The Firebase Authentication token of the signed-in user is sent in the `x-firebase-auth-token`
///   header. Without a signed-in user, the request is sent without a token, and the server decides
///   what a signed-out user can do.
/// - The Firebase App Check token is sent in the `X-Firebase-AppCheck` header: the placeholder
///   token when App Check fails, so that the server decides whether App Check is enforced.
/// - The tokens are never sent over plain HTTP to a host other than a loopback host: such a
///   request fails instead, like the callable functions of Cloud Functions for Firebase.
/// - When the server answers `401` because it rejects a token, the tokens are refreshed and the
///   request is sent once more, even a write: the server rejects a token before it runs the
/// request.
/// - A GET or HEAD request is sent again, up to 3 times, as supabase-swift does: after a transient
///   network error, a timeout included, or a `503` or `520` response. It waits about 1, 2, and 4
///   seconds, as the other Firebase SQL SDKs do, or for the `Retry-After` of the response, up to 30
///   seconds, and sends the number of the retry in `X-Retry-Count`.
/// - ``terminate()`` cancels the requests in flight.
final class RequestExecutor: Sendable {
  /// Returns the wait before the retry that follows the attempt number `attempt`, from 0, given
  /// the `Retry-After` header of its response, or `nil`.
  typealias RetryDelay = @Sendable (_ attempt: Int, _ retryAfter: String?) -> TimeInterval

  /// The URL of the service, which the path of each request follows.
  let serviceURL: URL

  private let schemaName: String?
  private let appID: String?
  private let tokenProvider: TokenProvider
  private let transport: any HTTPTransport
  private let instanceHeaders: @Sendable () -> HTTPHeaders
  private let retryDelay: RetryDelay
  /// Whether the tokens can be sent to the service: over HTTPS, or to a loopback host.
  private let canSendTokens: Bool
  private let state = UnfairLock(State())

  private struct State {
    var isTerminated = false
    var nextTaskID = 0
    var tasks: [Int: Task<RawResponse, any Error>] = [:]
  }

  /// The response of one attempt.
  struct RawResponse: Sendable {
    let data: Data
    let response: HTTPURLResponse

    var status: Int {
      response.statusCode
    }
  }

  /// A request that is ready to be sent, without the tokens and the telemetry headers.
  struct PreparedRequest: Sendable {
    let urlRequest: URLRequest
    let method: RequestState.Method
    let retryEnabled: Bool

    var isRetryable: Bool {
      retryEnabled && (method == .get || method == .head)
    }
  }

  /// - Parameters:
  ///   - serviceURL: The URL of the service.
  ///   - schemaName: The schema of the requests, sent in `Accept-Profile` or `Content-Profile`, or
  ///     `nil` to send no header, so that the server uses the default schema of the service.
  ///   - appID: The Firebase app ID, sent in `x-firebase-gmpid`.
  ///   - tokenProvider: Gets the tokens of the requests.
  ///   - transport: Sends the requests.
  ///   - instanceHeaders: Returns the headers of the instance, when a request is prepared.
  ///   - retryDelay: Returns the wait before each retry.
  init(serviceURL: URL,
       schemaName: String?,
       appID: String?,
       tokenProvider: TokenProvider,
       transport: any HTTPTransport,
       instanceHeaders: @escaping @Sendable () -> HTTPHeaders,
       retryDelay: @escaping RetryDelay = RequestExecutor.defaultRetryDelay) {
    self.serviceURL = serviceURL
    self.schemaName = schemaName
    self.appID = appID
    self.tokenProvider = tokenProvider
    self.transport = transport
    self.instanceHeaders = instanceHeaders
    self.retryDelay = retryDelay
    canSendTokens = serviceURL.scheme?.lowercased() == "https"
      || Self.loopbackHosts.contains(serviceURL.host?.lowercased() ?? "")
  }

  var isTerminated: Bool {
    state.withLock { $0.isTerminated }
  }

  /// Sends the request that `requestState` describes, and checks its response.
  ///
  /// - Throws: The rejected argument of the request; a ``FirebaseSQLError`` for an error response;
  ///   a `URLError` when no response arrives; the error of Firebase Authentication when the token
  ///   of the signed-in user can't be retrieved; a `TERMINATED` client error when
  ///   the instance is terminated; or a `CancellationError`.
  func execute(_ requestState: RequestState) async throws -> ExecutedResponse {
    if isTerminated {
      throw Self.terminatedError
    }
    if let error = requestState.invalidArgument {
      throw error
    }
    try requestState.validate()
    let request = try prepare(requestState)
    let response = try await run(request)
    return try finish(response, of: requestState)
  }

  /// Cancels the requests in flight, and returns when they have ended. A request that starts later
  /// throws a `TERMINATED` client error.
  func terminate() async {
    let tasks = state.withLock { state in
      state.isTerminated = true
      return Array(state.tasks.values)
    }
    for task in tasks {
      task.cancel()
    }
    for task in tasks {
      _ = await task.result
    }
  }

  // MARK: - Preparing a request

  /// The characters that are sent as they are in a path segment or a query parameter: the
  /// unreserved characters of RFC 3986. Every other character is percent-encoded, so that a `+`, a
  /// `&`, or a `/` in a value reaches PostgREST as it is.
  private static let unreservedCharacters = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
  )

  func prepare(_ requestState: RequestState) throws -> PreparedRequest {
    var headers = requestState.requestHeaders()
    for header in instanceHeaders() {
      if let requestValue = headers[header.name] {
        if HTTPHeaders.isPrefer(header.name) {
          // PostgREST uses the first value of each preference, so the request's preferences win.
          headers[header.name] = "\(requestValue),\(header.value)"
        }
      } else {
        headers[header.name] = header.value
      }
    }
    let isWrite = !requestState.isRead
    if isWrite, headers["Content-Type"] == nil {
      headers["Content-Type"] = "application/json"
    }
    if let schemaName {
      // PostgREST reads the schema of a write from Content-Profile, and of a read from
      // Accept-Profile.
      headers[isWrite ? "Content-Profile" : "Accept-Profile"] = schemaName
    }

    let requestURL = try url(of: requestState)
    let timeout = requestState.timeout ?? SQLConstants.attemptTimeout
    var urlRequest = URLRequest(url: requestURL, cachePolicy: .reloadIgnoringLocalCacheData,
                                timeoutInterval: timeout)
    urlRequest.httpMethod = requestState.method.rawValue
    if isWrite {
      urlRequest.httpBody = requestState.body
    }
    for header in headers {
      urlRequest.setValue(header.value, forHTTPHeaderField: header.name)
    }
    return PreparedRequest(urlRequest: urlRequest, method: requestState.method,
                           retryEnabled: requestState.retryEnabled)
  }

  private func url(of requestState: RequestState) throws -> URL {
    var text = serviceURL.absoluteString
    for segment in requestState.pathSegments {
      text += "/" + Self.percentEncoded(segment)
    }
    let parameters = try requestState.queryParameters()
    if !parameters.isEmpty {
      text += "?" + parameters.map {
        Self.percentEncoded($0.name) + "=" + Self.percentEncoded($0.value)
      }.joined(separator: "&")
    }
    guard let url = URL(string: text) else {
      throw FirebaseSQLError.invalidArgument("The request URL \"\(text)\" is not valid.")
    }
    return url
  }

  private static func percentEncoded(_ text: String) -> String {
    text.addingPercentEncoding(withAllowedCharacters: unreservedCharacters) ?? text
  }

  // MARK: - Sending a request

  /// Sends `request` in a task that ``terminate()`` can cancel.
  private func run(_ request: PreparedRequest) async throws -> RawResponse {
    let task = Task { try await self.sendWithRetries(request) }
    let taskID = state.withLock { state -> Int? in
      guard !state.isTerminated else { return nil }
      let taskID = state.nextTaskID
      state.nextTaskID += 1
      state.tasks[taskID] = task
      return taskID
    }
    guard let taskID else {
      task.cancel()
      throw Self.terminatedError
    }
    defer {
      state.withLock { _ = $0.tasks.removeValue(forKey: taskID) }
    }
    do {
      return try await withTaskCancellationHandler {
        try await task.value
      } onCancel: {
        task.cancel()
      }
    } catch {
      // A request that `terminate()` stopped, rather than the caller, reports the termination.
      if isTerminated, !Task.isCancelled {
        throw Self.terminatedError
      }
      // A request that the caller cancelled reports the cancellation, rather than the
      // `URLError.cancelled` of the transport.
      if Task.isCancelled {
        throw CancellationError()
      }
      throw error
    }
  }

  /// Sends `request`, and sends it again after a transient failure.
  private func sendWithRetries(_ request: PreparedRequest) async throws -> RawResponse {
    var attempt = 0
    while true {
      let canRetry = request.isRetryable && attempt < SQLConstants.maxRetries
      var retryAfter: String?
      do {
        let response = try await sendRefreshingTokens(request, attempt: attempt)
        guard canRetry, Self.retryableStatuses.contains(response.status) else {
          return response
        }
        retryAfter = response.response.value(forHTTPHeaderField: "Retry-After")
      } catch let error as URLError where canRetry && Self.isTransient(error) {
        // Sent again below.
      }
      let delay = retryDelay(attempt, retryAfter)
      try await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
      attempt += 1
    }
  }

  /// Sends `request`, and sends it once more with refreshed tokens when the server rejects a token
  /// that it carried.
  private func sendRefreshingTokens(_ request: PreparedRequest,
                                    attempt: Int) async throws -> RawResponse {
    let (response, tokens) = try await send(request, attempt: attempt)
    guard response.status == 401, tokens.auth != nil || tokens.appCheck != nil else {
      return response
    }
    // PostgREST answers 401 for a database error, for example `42501` for a request without a
    // signed-in user that the database doesn't allow, which new tokens can't change. Its own errors
    // about the token, `PGRST301` and `PGRST303`, are about the Firebase Authentication token: the
    // service checks the App Check token before.
    let error = ResponseErrorParser.error(
      status: response.status,
      body: response.data,
      proxyStatus: response.response.value(forHTTPHeaderField: "Proxy-Status")
    )
    let isPostgrestError = error.category == .postgrest
    if isPostgrestError, !Self.postgrestTokenErrors.contains(error.code ?? "") {
      return response
    }
    await tokenProvider.refresh(rejected: tokens, includingAppCheck: !isPostgrestError)
    return try await send(request, attempt: attempt).response
  }

  /// Sends `request` once with the tokens and the telemetry headers, and returns the response
  /// together with the tokens that it carried.
  private func send(_ request: PreparedRequest,
                    attempt: Int) async throws -> (response: RawResponse,
                                                   tokens: TokenProvider.Tokens) {
    try Task.checkCancellation()
    let tokens = try await tokenProvider.tokens()
    // The tokens can take a while, during which the caller or terminate() can cancel the request.
    try Task.checkCancellation()
    if tokens.auth != nil || tokens.appCheck != nil, !canSendTokens {
      let message = "Firebase SQL refuses to send the Firebase Authentication and App Check " +
        "tokens over plain HTTP to \(serviceURL.host ?? "the service"), which is not a " +
        "loopback host. Use HTTPS (isSSLEnabled: true), or a loopback host such as localhost."
      SQLLog.warning(.insecureTokenAttachment, message)
      throw FirebaseSQLError.invalidArgument(message)
    }
    var urlRequest = request.urlRequest
    if let token = tokens.auth {
      urlRequest.setValue(token, forHTTPHeaderField: "x-firebase-auth-token")
    }
    if let token = tokens.appCheck {
      urlRequest.setValue(token, forHTTPHeaderField: "X-Firebase-AppCheck")
    }
    urlRequest.setValue(SQLConstants.apiClientHeaderValue, forHTTPHeaderField: "x-goog-api-client")
    urlRequest.setValue(SQLConstants.clientVersionHeaderValue,
                        forHTTPHeaderField: "x-client-version")
    if let appID, !appID.isEmpty {
      urlRequest.setValue(appID, forHTTPHeaderField: "x-firebase-gmpid")
    }
    if attempt > 0 {
      urlRequest.setValue(String(attempt), forHTTPHeaderField: "X-Retry-Count")
    }
    let description = "\(request.method.rawValue) \(Self.redactedURL(urlRequest.url))"
    SQLLog.debug(.request, "Sending \(description)" + (attempt > 0 ? " (retry \(attempt))" : ""))
    let (data, response) = try await transport.send(urlRequest)
    SQLLog.debug(.response, "Received \(response.statusCode) for \(description)")
    return (RawResponse(data: data, response: response), tokens)
  }

  // MARK: - Checking the response

  private func finish(_ response: RawResponse,
                      of requestState: RequestState) throws -> ExecutedResponse {
    let isMaybeSingle = requestState.responseFormat == .maybeSingle && !requestState.isExplain
    guard (200 ..< 300).contains(response.status) else {
      let error = ResponseErrorParser.error(
        status: response.status,
        body: response.data,
        proxyStatus: response.response.value(forHTTPHeaderField: "Proxy-Status")
      )
      // A write or a POST function call with maybeSingle() asks PostgREST for one object, so a
      // request without rows gets the error PGRST116, which means no row here.
      if isMaybeSingle, error.code == Self.notSingularCode, Self.reportsNoRows(error.details) {
        return ExecutedResponse(data: Data("null".utf8), status: 200, count: nil,
                                response: response.response)
      }
      throw error
    }

    // With explain(), the response contains the plan instead of the rows, and PostgREST omits the
    // Preference-Applied header.
    if requestState.txRollback, !requestState.isExplain {
      let preferenceApplied = response.response.value(forHTTPHeaderField: "Preference-Applied")
      let isApplied = preferenceApplied?.split(separator: ",").contains {
        $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("tx=rollback") ==
          .orderedSame
      } ?? false
      if !isApplied {
        throw FirebaseSQLError.client(
          FirebaseSQLError.Code.dryRunNotApplied,
          "The server did not apply Prefer: tx=rollback, so the changes were committed. To " +
            "allow it, set pgrst.db_tx_end to 'commit-allow-override' in " +
            "postgrest.pre_config() of the database.",
          status: response.status
        )
      }
    }

    var data = response.data
    // A read with maybeSingle() asks for a JSON array, which is reduced to at most one row here
    // by slicing the raw UTF-8 JSON bytes so numbers (such as Decimal and Int64) keep their exact
    // representation.
    if isMaybeSingle, requestState.isRead,
       let reduced = Self.reduceMaybeSingleArray(response.data) {
      switch reduced {
      case .empty:
        data = Data("null".utf8)
      case let .single(element):
        data = element
      case let .multiple(count):
        throw FirebaseSQLError(
          message: "Cannot coerce the result to a single JSON object",
          category: .postgrest,
          code: Self.notSingularCode,
          status: 406,
          details: "The result contains \(count) rows"
        )
      }
    }
    return ExecutedResponse(data: data, status: response.status,
                            count: Self.count(of: response.response), response: response.response)
  }

  private enum MaybeSingleArrayReduction {
    case empty
    case single(Data)
    case multiple(Int)
  }

  /// Extracts the elements of a top-level UTF-8 JSON array without re-encoding numbers, or returns
  /// `nil` if `data` is not a valid top-level JSON array.
  private static func reduceMaybeSingleArray(_ data: Data) -> MaybeSingleArrayReduction? {
    let bytes = [UInt8](data)
    var index = skipJSONWhitespace(bytes, from: 0)
    guard index < bytes.count, bytes[index] == UInt8(ascii: "[") else { return nil }
    index = skipJSONWhitespace(bytes, from: index + 1)
    if index < bytes.count, bytes[index] == UInt8(ascii: "]") {
      return skipJSONWhitespace(bytes, from: index + 1) == bytes.count ? .empty : nil
    }

    var rowCount = 0
    var firstElement: Range<Int>?
    while index < bytes.count {
      let elementStart = index
      guard let elementEnd = skipJSONValue(bytes, from: elementStart) else { return nil }
      if rowCount == 0 {
        firstElement = elementStart ..< elementEnd
      }
      rowCount += 1
      index = skipJSONWhitespace(bytes, from: elementEnd)
      guard index < bytes.count else { return nil }
      if bytes[index] == UInt8(ascii: ",") {
        index = skipJSONWhitespace(bytes, from: index + 1)
        if index >= bytes.count || bytes[index] == UInt8(ascii: "]") { return nil }
      } else if bytes[index] == UInt8(ascii: "]") {
        guard skipJSONWhitespace(bytes, from: index + 1) == bytes.count else { return nil }
        if rowCount == 1, let firstElement {
          return .single(Data(bytes[firstElement]))
        }
        return .multiple(rowCount)
      } else {
        return nil
      }
    }
    return nil
  }

  private static func skipJSONWhitespace(_ bytes: [UInt8], from start: Int) -> Int {
    var i = start
    while i < bytes.count {
      switch bytes[i] {
      case 0x20, 0x09, 0x0A, 0x0D: i += 1
      default: return i
      }
    }
    return i
  }

  private static func skipJSONValue(_ bytes: [UInt8], from start: Int) -> Int? {
    guard start < bytes.count else { return nil }
    switch bytes[start] {
    case UInt8(ascii: "\""):
      return skipJSONString(bytes, from: start)
    case UInt8(ascii: "{"), UInt8(ascii: "["):
      var stack: [UInt8] =
        [bytes[start] == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]")]
      var i = start + 1
      while i < bytes.count, let expectedClose = stack.last {
        let b = bytes[i]
        if b == UInt8(ascii: "\"") {
          guard let next = skipJSONString(bytes, from: i) else { return nil }
          i = next
        } else if b == UInt8(ascii: "{") {
          stack.append(UInt8(ascii: "}"))
          i += 1
        } else if b == UInt8(ascii: "[") {
          stack.append(UInt8(ascii: "]"))
          i += 1
        } else if b == expectedClose {
          stack.removeLast()
          i += 1
          if stack.isEmpty { return i }
        } else if b == UInt8(ascii: "}") || b == UInt8(ascii: "]") {
          return nil
        } else {
          i += 1
        }
      }
      return nil
    default:
      var i = start
      while i < bytes.count {
        switch bytes[i] {
        case 0x20, 0x09, 0x0A, 0x0D, UInt8(ascii: ","), UInt8(ascii: "]"), UInt8(ascii: "}"),
             UInt8(ascii: "\""), UInt8(ascii: "{"), UInt8(ascii: "["):
          return i > start ? i : nil
        default:
          i += 1
        }
      }
      return i > start ? i : nil
    }
  }

  private static func skipJSONString(_ bytes: [UInt8], from start: Int) -> Int? {
    var i = start + 1
    while i < bytes.count {
      let b = bytes[i]
      if b == UInt8(ascii: "\\") {
        i += 2
      } else if b == UInt8(ascii: "\"") {
        return i + 1
      } else {
        i += 1
      }
    }
    return nil
  }

  /// Formats `url` without query parameter values so filter arguments are not written to debug
  /// logs.
  private static func redactedURL(_ url: URL?) -> String {
    guard let url else { return "" }
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return url.path
    }
    let items = components.queryItems ?? []
    components.percentEncodedQuery = nil
    let base = components.string ?? url.path
    guard !items.isEmpty else { return base }
    let redactedQuery = items.map { "\(percentEncoded($0.name))=<redacted>" }.joined(separator: "&")
    return "\(base)?\(redactedQuery)"
  }

  /// The total number of rows in a `Content-Range` header such as `0-19/250`, or `nil` when the
  /// header is missing, or ends with `*` because the server didn't count the rows.
  private static func count(of response: HTTPURLResponse) -> Int? {
    guard let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
          let total = contentRange.split(separator: "/").last else {
      return nil
    }
    return Int(total.trimmingCharacters(in: .whitespaces))
  }

  /// Whether the details of a `PGRST116` error report no row, like "The result contains 0 rows",
  /// and not 10 rows.
  private static func reportsNoRows(_ details: String?) -> Bool {
    guard let details else { return false }
    var searchRange = details.startIndex ..< details.endIndex
    while let range = details.range(of: "0 rows", range: searchRange) {
      if range.lowerBound == details.startIndex
        || !details[details.index(before: range.lowerBound)].isNumber {
        return true
      }
      searchRange = range.upperBound ..< details.endIndex
    }
    return false
  }

  // MARK: - Constants

  private static let terminatedError = FirebaseSQLError.client(
    FirebaseSQLError.Code.terminated, SQLConstants.terminatedMessage
  )

  private static let notSingularCode = "PGRST116"

  /// The loopback hosts, to which the tokens can be sent over plain HTTP, for a local server. `URL`
  /// returns an IPv6 host with or without the brackets, depending on the platform version.
  private static let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]"]

  /// The errors of PostgREST about the token, which a refreshed token can fix: `PGRST301` for a
  /// token that can't be decoded, and `PGRST303` for a token whose claims are not valid, for
  /// example an expired one.
  private static let postgrestTokenErrors: Set<String> = ["PGRST301", "PGRST303"]

  /// The statuses after which a read is sent again, the same as supabase-swift's: 503, which
  /// PostgREST answers while it loads its schema cache or can't reach the database, and 520, the
  /// status of Cloudflare for an unknown error of the server behind it.
  private static let retryableStatuses: Set<Int> = [503, 520]

  /// The network errors after which a read is sent again, the same as supabase-swift's, a timeout
  /// included. Other errors, such as a URL that isn't valid or a certificate that isn't trusted,
  /// would happen again.
  private static let transientErrors: Set<URLError.Code> = [
    .backgroundSessionInUseByAnotherProcess, .backgroundSessionWasDisconnected,
    .badServerResponse, .callIsActive, .cannotConnectToHost, .cannotFindHost,
    .cannotLoadFromNetwork, .dataNotAllowed, .dnsLookupFailed,
    .downloadDecodingFailedMidStream, .downloadDecodingFailedToComplete,
    .internationalRoamingOff, .networkConnectionLost, .notConnectedToInternet,
    .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
    .timedOut,
  ]

  private static func isTransient(_ error: URLError) -> Bool {
    transientErrors.contains(error.code)
  }

  /// Returns the wait before the retry that follows the attempt number `attempt`, from 0: the
  /// `Retry-After` of the response when it can be read, up to 30 seconds, as supabase-swift waits;
  /// or else `2^attempt` seconds (1, 2, 4), as the other Firebase SQL SDKs wait, up to 25% more or
  /// less at random, so that the clients that failed at the same time don't all come back at once,
  /// and at most 30 seconds.
  @Sendable static func defaultRetryDelay(attempt: Int, retryAfter: String?) -> TimeInterval {
    if let retryAfter, let delay = retryAfterDelay(retryAfter, now: Date()) {
      return min(delay, SQLConstants.maxRetryDelay)
    }
    let backoff = min(pow(2, Double(min(attempt, 5))), SQLConstants.maxRetryDelay)
    return min(backoff * Double.random(in: 0.75 ... 1.25), SQLConstants.maxRetryDelay)
  }

  /// Returns the wait that the value of a `Retry-After` header asks for, in seconds: a number of
  /// seconds that isn't negative, or an HTTP date after `now`. Returns `nil` for any other value,
  /// such as a date that has passed.
  static func retryAfterDelay(_ value: String, now: Date) -> TimeInterval? {
    let value = value.trimmingCharacters(in: .whitespaces)
    if let seconds = Int(value) {
      return seconds >= 0 ? TimeInterval(seconds) : nil
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    guard let date = formatter.date(from: value), date > now else {
      return nil
    }
    return date.timeIntervalSince(now)
  }
}
