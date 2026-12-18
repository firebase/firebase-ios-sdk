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

/// The settings of an ``SQL`` instance: the custom headers that every request of the instance
/// sends.
///
/// ``SQL/initialize(app:config:settings:)`` creates the instance with its settings, which never
/// change after that. ``SQL/sql(app:config:)`` returns the instance with these settings, or
/// creates it with the default settings, `SQLSettings()`, which have no headers.
///
/// ```swift
/// try SQL.initialize(
///   config: ServiceConfig(serviceID: "my-service", location: "us-central1"),
///   settings: SQLSettings(headers: ["X-App-Client": "ios"])
/// )
/// ```
///
/// Settings are equal when their headers are exactly equal: the same names, in the same case,
/// with the same values, whitespace included.
public struct SQLSettings: Hashable, Sendable {
  /// The custom headers that every request of the instance sends, by name.
  ///
  /// A header of a request wins over the header with the same name here, in any case: a header
  /// set with `setHeader(name:value:)`, and the `Accept` header that the SDK computes, for example
  /// for `single()`. `Prefer` is merged instead: its preferences here come after those of the
  /// request, so that the preferences of the request win. Two names here that differ only in case
  /// give one header.
  ///
  /// The headers that the SDK reserves are not allowed, in any case: `Authorization`,
  /// `X-Firebase-Auth-Impersonate`, the tokens (`x-firebase-auth-token` and
  /// `X-Firebase-AppCheck`), the schema (`Accept-Profile` and `Content-Profile`; choose the schema
  /// with ``ServiceConfig/schemaName``), the telemetry headers (`x-goog-api-client`,
  /// `x-client-version`, and `x-firebase-gmpid`), `X-Retry-Count`, the routing headers
  /// (`x-firebase-sqlconnect-affinity` and `x-goog-request-params`), and the heartbeat headers
  /// (`x-firebase-client` and `x-firebase-client-log-type`).
  /// ``SQL/initialize(app:config:settings:)`` throws a ``FirebaseSQLError`` for them, and for a
  /// name or a value that HTTP doesn't allow.
  public let headers: [String: String]

  /// Creates settings.
  ///
  /// - Parameter headers: The custom headers that every request of the instance sends, by name;
  ///   none by default.
  public init(headers: [String: String] = [:]) {
    self.headers = headers
  }
}
