// Copyright 2024 Google LLC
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

/// Represents a signed, fixed-length span of time represented
/// as a count of seconds and fractions of seconds at nanosecond
/// resolution.
///
/// This represents a
/// [`google.protobuf.duration`](https://protobuf.dev/reference/protobuf/google.protobuf/#duration).
struct ProtoDuration: Sendable, Equatable, Hashable {
  /// Maximum positive `seconds` value permitted by `google.protobuf.Duration`.
  static let maxSeconds: Int64 = 315_576_000_000

  /// Signed seconds of the span of time.
  ///
  /// Must be from -315,576,000,000 to +315,576,000,000 inclusive.
  ///
  /// Note: these bounds are computed from:
  /// 60 sec/min * 60 min/hr * 24 hr/day * 365.25 days/year * 10000 years
  let seconds: Int64

  /// Signed fractions of a second at nanosecond resolution of the span of time.
  ///
  /// Durations less than one second are represented with a 0
  /// `seconds` field and a positive or negative `nanos` field.
  ///
  /// For durations of one second or more, a non-zero value for the `nanos` field must be
  /// of the same sign as the `seconds` field. Must be from -999,999,999
  /// to +999,999,999 inclusive.
  let nanos: Int32

  /// Returns a `TimeInterval` representation of the `ProtoDuration`.
  var timeInterval: TimeInterval {
    return TimeInterval(seconds) + TimeInterval(nanos) / 1_000_000_000
  }

  /// Formats a non-negative `TimeInterval` as a `google.protobuf.Duration` JSON string
  /// (`"<seconds>.<9-digit nanos>s"`), returning `nil` if the value is non-finite, negative, or
  /// exceeds ``maxSeconds`` after nanosecond rounding.
  static func encodedString(from timeInterval: TimeInterval) -> String? {
    guard timeInterval.isFinite, timeInterval >= 0 else {
      return nil
    }
    let wholeSeconds = timeInterval.rounded(.towardZero)
    guard wholeSeconds <= Double(maxSeconds) else {
      return nil
    }
    var seconds = Int64(wholeSeconds)
    var nanos = Int32(((timeInterval - wholeSeconds) * 1_000_000_000).rounded())
    if nanos >= 1_000_000_000 {
      seconds += 1
      nanos -= 1_000_000_000
    }
    guard seconds <= maxSeconds else {
      return nil
    }
    let nanosString = String(nanos)
    let paddedNanos = String(repeating: "0", count: max(0, 9 - nanosString.count)) + nanosString
    return "\(seconds).\(paddedNanos)s"
  }
}

// MARK: - Codable Conformance

extension ProtoDuration: Decodable {
  init(from decoder: any Decoder) throws {
    var text = try decoder.singleValueContainer().decode(String.self)
    if text.last != "s" {
      AILog.warning(
        code: .decodedMissingProtoDurationSuffix,
        "Missing 's' at end of proto duration: \(text)."
      )
    } else {
      text.removeLast()
    }

    let seconds: String
    let nanoseconds: String

    let maybeSplit = text.split(separator: ".")
    if maybeSplit.count > 2 {
      AILog.warning(
        code: .decodedInvalidProtoDurationString,
        "Too many decimal places in proto duration (expected only 1): \(maybeSplit)."
      )
      throw DecodingError.dataCorrupted(.init(
        codingPath: [],
        debugDescription: "Invalid proto duration string: \(text)"
      ))
    }

    if maybeSplit.count == 2 {
      seconds = String(maybeSplit[0])
      nanoseconds = String(maybeSplit[1])
    } else {
      seconds = text
      nanoseconds = "0"
    }

    guard let secs = Int64(seconds) else {
      AILog.warning(
        code: .decodedInvalidProtoDurationSeconds,
        "Failed to parse the seconds to an Int64: \(seconds)."
      )

      throw DecodingError.dataCorrupted(.init(
        codingPath: [],
        debugDescription: "Invalid proto duration seconds: \(text)"
      ))
    }

    // Only allow ASCII digits (0-9) so that values such as "1.5e10s", which `Double(_:)` would
    // otherwise accept, cannot overflow `Int32` below. `isASCII` also rejects non-ASCII numerics
    // (e.g., Arabic-Indic digits or vulgar fractions) and digits followed by combining marks.
    guard nanoseconds.allSatisfy({ $0.isASCII && $0.isNumber }),
          let fractionalSeconds = Double("0.\(nanoseconds)") else {
      AILog.warning(
        code: .decodedInvalidProtoDurationNanoseconds,
        "Failed to parse the nanoseconds to a Double: \(nanoseconds)."
      )

      throw DecodingError.dataCorrupted(.init(
        codingPath: [],
        debugDescription: "Invalid proto duration nanoseconds: \(text)"
      ))
    }

    self.seconds = secs
    nanos = Int32(fractionalSeconds * 1_000_000_000)
  }
}
