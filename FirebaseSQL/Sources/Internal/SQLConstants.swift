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

import FirebaseCore
import Foundation

// Avoids exposing internal FirebaseCore APIs to Swift users.
internal import FirebaseCoreExtension

/// The constants of Firebase SQL.
enum SQLConstants {
  /// The service name of the log messages.
  static let logService = "[FirebaseSQL]"

  /// The host of the production service.
  static let productionHost = "firebasedataconnect.googleapis.com"

  /// The default longest time that each attempt of a request can wait for the server: longer than
  /// the 90 seconds after which the server cancels a request, so that the SDK does not report a
  /// request as failed while the server may still run it and commit it. A request can set another
  /// limit with `timeout(_:)`.
  static let attemptTimeout: TimeInterval = 100

  /// How many times a GET or HEAD request is sent again after a transient failure.
  static let maxRetries = 3

  /// The longest wait before a retry, in seconds.
  static let maxRetryDelay: TimeInterval = 30

  /// The value of the `x-goog-api-client` header: the versions of Swift and of the SDK.
  static let apiClientHeaderValue = "gl-swift/\(swiftVersion) fire/\(FirebaseVersion())"

  /// The value of the `x-client-version` header: the platform and the version of the SDK, which
  /// the server uses for Cloud Monitoring.
  static let clientVersionHeaderValue = "ios/\(FirebaseVersion())"

  /// The major and minor version of the Swift compiler that built the SDK.
  private static let swiftVersion: String = {
    #if swift(>=6.4)
      return "6.4"
    #elseif swift(>=6.3)
      return "6.3"
    #else
      return "6.2"
    #endif
  }()

  /// The message of the error for a request of a terminated instance.
  static let terminatedMessage = "The SQL instance has been terminated; call SQL.sql(config:) or " +
    "SQL.sql(app:config:) to get a new instance."
}

/// The log messages of Firebase SQL.
enum SQLLog {
  /// The codes of the messages, in the format `I-SQL` followed by six digits.
  enum MessageCode: Int {
    case appCheckTokenFailed = 1
    case insecureTokenAttachment = 2
    case request = 3
    case response = 4
    case initializeFailed = 5
  }

  static func warning(_ code: MessageCode, _ message: String) {
    log(.warning, code, message)
  }

  /// Logs a message that only an app with the debug logs of Firebase sees, for example with the
  /// `-FIRDebugEnabled` launch argument. The message is built only when those logs are on.
  static func debug(_ code: MessageCode, _ message: @autoclosure () -> String) {
    guard FIRIsLoggableLevelDebug() else { return }
    log(.debug, code, message())
  }

  private static func log(_ level: FirebaseLoggerLevel, _ code: MessageCode, _ message: String) {
    FirebaseLogger.log(
      level: level,
      service: SQLConstants.logService,
      code: String(format: "I-SQL%06d", code.rawValue),
      message: message
    )
  }
}
