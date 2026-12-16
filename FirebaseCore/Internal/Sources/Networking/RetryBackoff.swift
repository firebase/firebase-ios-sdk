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

/// Computes how long to wait between the attempts of an operation that keeps failing, within a
/// limit on the operation's total time.
///
/// The first retry waits `initialInterval`, which is a random time from 1 to 2 seconds by
/// default. Each later retry waits twice as long as the one before, up to `maxInterval`. No retry
/// starts later than `maxRetryTime` after the backoff was created, so create the backoff when the
/// operation starts.
public struct RetryBackoff: Sendable {
  /// The time, in seconds, after the backoff was created when the last retry may start.
  public let maxRetryTime: TimeInterval

  /// The longest wait, in seconds, before a retry.
  public let maxInterval: TimeInterval

  /// The wait, in seconds, before the first retry.
  public let initialInterval: TimeInterval

  /// The number of retries that `nextDelay(suggestedDelay:)` has allowed.
  public private(set) var retryCount = 0

  private let uptime: @Sendable () -> TimeInterval
  private let startTime: TimeInterval
  private var lastInterval: TimeInterval = 0

  /// Creates a backoff whose clock starts now.
  ///
  /// - Parameters:
  ///   - maxRetryTime: The time, in seconds, from now when the last retry may start.
  ///   - maxInterval: The longest wait, in seconds, before a retry.
  ///   - initialInterval: The wait, in seconds, before the first retry.
  public init(maxRetryTime: TimeInterval,
              maxInterval: TimeInterval = .infinity,
              initialInterval: TimeInterval = RetryBackoff.randomInitialInterval()) {
    self.init(
      maxRetryTime: maxRetryTime,
      maxInterval: maxInterval,
      initialInterval: initialInterval,
      uptime: { ProcessInfo.processInfo.systemUptime }
    )
  }

  /// Creates a backoff that reads the time from `uptime`. For tests.
  init(maxRetryTime: TimeInterval,
       maxInterval: TimeInterval,
       initialInterval: TimeInterval,
       uptime: @escaping @Sendable () -> TimeInterval) {
    self.maxRetryTime = maxRetryTime
    self.maxInterval = maxInterval
    self.initialInterval = initialInterval
    self.uptime = uptime
    startTime = uptime()
  }

  /// The time, in seconds, since the backoff was created.
  public var elapsedTime: TimeInterval {
    uptime() - startTime
  }

  /// Returns a random time of at least 1 and less than 2 seconds.
  public static func randomInitialInterval() -> TimeInterval {
    1 + Double.random(in: 0 ..< 1)
  }

  /// Returns how long to wait before the next retry, or `nil` if the retry wouldn't start within
  /// `maxRetryTime` of the backoff's creation.
  ///
  /// - Parameter suggestedDelay: A wait that the server asked for, for example in a `Retry-After`
  ///   header. It acts as a floor on the computed wait: if it's longer than the exponential wait,
  ///   it's used directly (without being shortened to `maxInterval`) as long as it fits in
  ///   `maxRetryTime`, and later waits double from it up to `maxInterval`.
  public mutating func nextDelay(suggestedDelay: TimeInterval? = nil) -> TimeInterval? {
    let exponentialDelay = min(max(lastInterval * 2, initialInterval), maxInterval)
    let delay = max(exponentialDelay, suggestedDelay ?? 0)
    guard elapsedTime + delay <= maxRetryTime else {
      return nil
    }
    lastInterval = delay
    retryCount += 1
    return delay
  }

  /// Suspends the calling task for `delay` seconds, or for `maxSleepNanoseconds` if `delay` is
  /// longer than that.
  ///
  /// - Throws: `CancellationError` if the task is cancelled while it waits.
  public static func sleep(for delay: TimeInterval) async throws {
    try await Task.sleep(nanoseconds: nanoseconds(forSeconds: delay))
  }

  /// The longest sleep, about 146 years. On some OS versions, `Task.sleep(nanoseconds:)` returns
  /// right away when the duration doesn't fit in an `Int64`, so sleeps stay well below that.
  static let maxSleepNanoseconds = UInt64(Int64.max / 2)

  /// Converts `seconds` to nanoseconds, limited to `maxSleepNanoseconds`. Negative and NaN values
  /// become 0.
  static func nanoseconds(forSeconds seconds: TimeInterval) -> UInt64 {
    let nanoseconds = (seconds * 1_000_000_000).rounded()
    guard nanoseconds > 0 else {
      return 0
    }
    guard nanoseconds < Double(maxSleepNanoseconds) else {
      return maxSleepNanoseconds
    }
    return UInt64(nanoseconds)
  }

  /// Returns the wait that the `Retry-After` header of `response` asks for, or `nil` if the
  /// response has no such header or its value isn't a non-negative integer number of seconds
  /// (RFC 9110 `delay-seconds`) or an HTTP date.
  ///
  /// - Parameters:
  ///   - response: The response to read.
  ///   - now: The time to measure an HTTP date from.
  public static func retryAfterDelay(of response: HTTPURLResponse,
                                     now: Date = Date()) -> TimeInterval? {
    guard let value = response.value(forHTTPHeaderField: "Retry-After")?
      .trimmingCharacters(in: .whitespaces),
      !value.isEmpty else {
      return nil
    }
    if value.allSatisfy({ $0 >= "0" && $0 <= "9" }),
       let seconds = Int64(value) {
      return TimeInterval(seconds)
    }
    guard let date = httpDateFormatter.date(from: value) else {
      return nil
    }
    return max(date.timeIntervalSince(now), 0)
  }

  /// Parses HTTP dates, such as `Wed, 21 Oct 2015 07:28:00 GMT`. `DateFormatter` is thread-safe,
  /// so one instance serves every call.
  private static let httpDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
    return formatter
  }()
}
