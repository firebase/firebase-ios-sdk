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

/**
 * A Timestamp represents a point in time independent of any time zone or calendar, represented as
 * seconds and fractions of seconds at nanosecond resolution in UTC Epoch time. It is encoded using
 * the Proleptic Gregorian Calendar which extends the Gregorian calendar backwards to year one. It
 * is encoded assuming all minutes are 60 seconds long, i.e. leap seconds are "smeared" so that no
 * leap second table is needed for interpretation. Range is from 0001-01-01T00:00:00Z to
 * 9999-12-31T23:59:59.999999999Z. By restricting to that range, we ensure that we can convert to
 * and from RFC 3339 date strings.
 *
 * @see https://github.com/google/protobuf/blob/main/src/google/protobuf/timestamp.proto for the
 * reference timestamp definition.
 */
#if _runtime(_ObjC)
  @objc(FIRTimestamp)
#endif
open class Timestamp: NSObject, NSCopying, @unchecked Sendable {
  private static let nanosPerSecond: Int32 = 1_000_000_000
  /// Midnight at the beginning of 0001-01-01, the earliest supported timestamp.
  private static let minSeconds: Int64 = -62_135_596_800
  /// Midnight at the beginning of 10000-01-01, the first unsupported timestamp.
  private static let maxSecondsExclusive: Int64 = 253_402_300_800

  private let _seconds: Int64
  private let _nanoseconds: Int32

  /**
   * Represents seconds of UTC time since Unix epoch 1970-01-01T00:00:00Z.
   * Must be from 0001-01-01T00:00:00Z to 9999-12-31T23:59:59Z inclusive.
   */
  #if _runtime(_ObjC)
    @objc
  #endif
  open dynamic var seconds: Int64 {
    return _seconds
  }

  /**
   * Non-negative fractions of a second at nanosecond resolution. Negative second values with
   * fractions must still have non-negative nanos values that count forward in time.
   * Must be from 0 to 999,999,999 inclusive.
   */
  #if _runtime(_ObjC)
    @objc
  #endif
  open dynamic var nanoseconds: Int32 {
    return _nanoseconds
  }

  /**
   * Creates a new timestamp.
   *
   * @param seconds the number of seconds since epoch.
   * @param nanoseconds the number of nanoseconds after the seconds.
   */
  #if _runtime(_ObjC)
    @objc(initWithSeconds:nanoseconds:)
  #endif
  public required init(seconds: Int64, nanoseconds: Int32) {
    if nanoseconds < 0 || nanoseconds >= Timestamp.nanosPerSecond {
      raiseCoreException(
        name: "Invalid timestamp",
        reason: "Timestamp nanoseconds out of range: \(nanoseconds)"
      )
    }
    if seconds < Timestamp.minSeconds || seconds >= Timestamp.maxSecondsExclusive {
      raiseCoreException(
        name: "Invalid timestamp",
        reason: "Timestamp seconds out of range: \(seconds)"
      )
    }
    _seconds = seconds
    _nanoseconds = nanoseconds
    super.init()
  }

  /** Creates a new timestamp from the given date. */
  #if _runtime(_ObjC)
    @nonobjc
  #endif
  public convenience init(date: Date) {
    let (seconds, nanoseconds) = Timestamp.components(from: date)
    self.init(seconds: seconds, nanoseconds: nanoseconds)
  }

  /** Creates a new timestamp with the current date / time. */
  override public convenience init() {
    self.init(date: Date())
  }

  #if _runtime(_ObjC)
    /**
     * Creates a new timestamp.
     *
     * @param seconds the number of seconds since epoch.
     * @param nanoseconds the number of nanoseconds after the seconds.
     */
    @available(swift, obsoleted: 1)
    @objc(timestampWithSeconds:nanoseconds:)
    public dynamic class func _timestamp(seconds: Int64, nanoseconds: Int32) -> Self {
      return self.init(seconds: seconds, nanoseconds: nanoseconds)
    }

    /** Creates a new timestamp from the given date. */
    @available(swift, obsoleted: 1)
    @objc(timestampWithDate:)
    public dynamic class func _timestamp(date: Date) -> Self {
      let (seconds, nanoseconds) = Timestamp.components(from: date)
      return self.init(seconds: seconds, nanoseconds: nanoseconds)
    }

    /** Creates a new timestamp with the current date / time. */
    @available(swift, obsoleted: 1)
    @objc(timestamp)
    public dynamic class func _timestamp() -> Self {
      let (seconds, nanoseconds) = Timestamp.components(from: Date())
      return self.init(seconds: seconds, nanoseconds: nanoseconds)
    }
  #endif

  /** Returns a new `Date` corresponding to this timestamp. This may lose precision. */
  #if _runtime(_ObjC)
    @objc
  #endif
  @discardableResult
  open dynamic func dateValue() -> Date {
    let interval = TimeInterval(seconds) + TimeInterval(nanoseconds) / 1e9
    return Date(timeIntervalSince1970: interval)
  }

  /**
   * Returns the result of comparing the receiver with another timestamp.
   * @param other the other timestamp to compare.
   * @return `orderedAscending` if `other` is chronologically following self,
   *     `orderedDescending` if `other` is chronologically preceding self,
   *     `orderedSame` otherwise.
   */
  #if _runtime(_ObjC)
    @objc(compare:)
  #endif
  @discardableResult
  open dynamic func compare(_ other: Timestamp) -> ComparisonResult {
    if seconds < other.seconds {
      return .orderedAscending
    } else if seconds > other.seconds {
      return .orderedDescending
    }

    if nanoseconds < other.nanoseconds {
      return .orderedAscending
    } else if nanoseconds > other.nanoseconds {
      return .orderedDescending
    }
    return .orderedSame
  }

  // MARK: - NSObject & NSCopying

  override open dynamic func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? Timestamp else {
      return false
    }
    if self === other {
      return true
    }
    return compare(other) == .orderedSame
  }

  override open dynamic var hash: Int {
    let combined = (seconds >> 32) ^ seconds ^ Int64(nanoseconds)
    return Int(truncatingIfNeeded: combined)
  }

  override open dynamic var description: String {
    return "<FIRTimestamp: seconds=\(seconds) nanoseconds=\(nanoseconds)>"
  }

  /** Implements NSCopying without actually copying because timestamps are immutable. */
  #if _runtime(_ObjC)
    @objc(copyWithZone:)
  #endif
  open dynamic func copy(with zone: NSZone? = nil) -> Any {
    return self
  }

  // MARK: - Internal

  /// Converts this timestamp to an ISO 8601 string in UTC, useful for rendering in JSON.
  #if _runtime(_ObjC)
    @objc(ISO8601String)
  #endif
  private func _iso8601String() -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
    formatter.timeZone = TimeZone(identifier: "UTC")
    let secondsDate = Date(timeIntervalSince1970: TimeInterval(seconds))
    let secondsString = formatter.string(from: secondsDate)
    if secondsString.count != 19 {
      raiseCoreException(
        name: "Invalid ISO string",
        reason: "Invalid ISO string: \(secondsString)"
      )
    }

    let rawNanos = String(nanoseconds)
    let nanosString = rawNanos.count < 9
      ? String(repeating: "0", count: 9 - rawNanos.count) + rawNanos
      : rawNanos
    return "\(secondsString).\(nanosString)Z"
  }

  // MARK: - Private

  private static func components(from date: Date) -> (seconds: Int64, nanoseconds: Int32) {
    var (secondsDouble, fraction) = modf(date.timeIntervalSince1970)
    // GCP Timestamps always have non-negative nanos.
    if fraction < 0 {
      fraction += 1.0
      secondsDouble -= 1.0
    }
    if !secondsDouble.isFinite || secondsDouble < Double(Int64.min) ||
      secondsDouble >= Double(Int64.max) {
      raiseCoreException(
        name: "Invalid timestamp",
        reason: "Timestamp seconds out of range: \(secondsDouble)"
      )
    }
    let seconds = Int64(secondsDouble)
    let nanos = Int32(fraction * Double(nanosPerSecond))
    return (seconds, nanos)
  }
}
