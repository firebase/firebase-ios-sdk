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
private import Network

/// The Firebase SQL service of an ``SQL`` instance, the schema of its requests, and how the
/// instance reaches the service.
///
/// With the project ID of the app, the config gives the ``SQL/restURL`` and the ``SQL/schemaName``
/// of the instance, which identify it: ``SQL/sql(app:config:)`` returns the same instance for
/// configs that give the same URL and schema. The headers that every request sends are not part of
/// the config: they are in the ``SQLSettings`` that ``SQL/initialize(app:config:settings:)``
/// creates the instance with.
///
/// Only ``serviceID`` and ``location`` are required. With the defaults, the requests go to
/// `https://firebasedataconnect.googleapis.com/v1/` followed by
/// `projects/<projectID>/locations/<location>/services/<serviceID>/postgrest/`, and then by the
/// name of a table, or by `rpc/` and the name of a function. The project ID comes
/// from the `FirebaseOptions` of the `FirebaseApp` of the instance, which come from the
/// `GoogleService-Info.plist` file of the app.
///
/// ```swift
/// let sql = SQL.sql(config: ServiceConfig(serviceID: "my-service", location: "us-central1"))
/// ```
public struct ServiceConfig: Sendable, Hashable {
  /// The ID of the Firebase SQL service. It must not be blank, `.` or `..`.
  public let serviceID: String

  /// The region of the service, for example `us-central1`. It must not be blank, `.` or `..`.
  public let location: String

  /// The PostgreSQL schema of the requests, or `nil` to use the default schema of the service.
  ///
  /// With a schema, every request names it in the `Accept-Profile` header (GET and HEAD) or in the
  /// `Content-Profile` header (POST, PATCH, and DELETE). The service must expose the schema;
  /// otherwise it answers every request with the status `406` and the code `PGRST106`. It must not
  /// be empty or contain a line break or a null character.
  ///
  /// `nil` and `"public"` give two different instances, even when they reach the same schema. To
  /// query another schema, get another instance with a config that names it.
  public let schemaName: String?

  /// The host of the service: a host name, or an IP address, with an IPv6 address in brackets, for
  /// example `[::1]`. It must not have a scheme, a port, or a path. ``SQL/restURL`` preserves the
  /// case of the host. Hosts that differ only in case give different ``SQL`` instances.
  public let host: String

  /// The port of the service, from 1 to 65535. Defaults to 443 for HTTPS and 80 for HTTP.
  public let port: Int

  /// Whether the requests use `https` (`true`) or `http` (`false`).
  ///
  /// Turn SSL off only for a local server: with `http`, the SDK refuses to send the Firebase
  /// Authentication and Firebase App Check tokens to a host other than `localhost`, `127.0.0.1`, or
  /// `[::1]`, and `execute()` throws instead. `false` is rejected with the production host. The app
  /// must also allow the connection with an App Transport Security exception, for example
  /// `NSAllowsLocalNetworking`.
  public let isSSLEnabled: Bool

  /// Creates a config.
  ///
  /// - Parameters:
  ///   - serviceID: The ID of the Firebase SQL service.
  ///   - location: The region of the service, for example `us-central1`.
  ///   - schemaName: The PostgreSQL schema of the requests, or `nil`, the default, to use the
  ///     default schema of the service.
  ///   - host: The host of the service; `firebasedataconnect.googleapis.com` by default.
  ///   - port: The port of the service, or `nil` to use 443 for HTTPS or 80 for HTTP.
  ///   - isSSLEnabled: Whether the requests use `https`; `true` by default.
  public init(serviceID: String,
              location: String,
              schemaName: String? = nil,
              host: String = "firebasedataconnect.googleapis.com",
              port: Int? = nil,
              isSSLEnabled: Bool = true) {
    self.serviceID = serviceID
    self.location = location
    self.schemaName = schemaName
    self.host = host
    self.port = port ?? Self.defaultPort(isSSLEnabled: isSSLEnabled)
    self.isSSLEnabled = isSSLEnabled
  }
}

extension ServiceConfig {
  private static func defaultPort(isSSLEnabled: Bool) -> Int {
    isSSLEnabled ? 443 : 80
  }

  /// The characters of a host name or an IPv4 address: ASCII letters and digits, `-`, `.`, and `_`,
  /// which local host names can have.
  private static let hostNameCharacters = CharacterSet(
    charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._"
  )

  /// Returns the URL of the service in the project `projectID`.
  ///
  /// - Throws: A client error with code `INVALID_ARGUMENT` if the config or project ID is invalid.
  func serviceURL(projectID: String) throws(FirebaseSQLError) -> URL {
    for (name, value) in [("projectID", projectID), ("ServiceConfig.serviceID", serviceID),
                          ("ServiceConfig.location", location)] {
      if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        throw .invalidArgument("\(name) must not be blank.")
      }
      // URL normalization can remove a dot segment or the segment before it.
      if value == "." || value == ".." {
        throw .invalidArgument("\(name) must not be '.' or '..'.")
      }
    }
    if let schemaName {
      if schemaName.isEmpty {
        throw .invalidArgument(
          "ServiceConfig.schemaName must not be empty; use nil for the default schema."
        )
      }
      if !HTTPHeaders.isValidValue(schemaName) {
        throw .invalidArgument(
          "ServiceConfig.schemaName must not contain a line break or a null character."
        )
      }
    }
    guard (1 ... 65535).contains(port) else {
      throw .invalidArgument("ServiceConfig.port must be from 1 to 65535, but is \(port).")
    }
    // DNS names are case-insensitive even though the instance cache preserves host spelling.
    if !isSSLEnabled, host.caseInsensitiveCompare(SQLConstants.productionHost) == .orderedSame {
      throw .invalidArgument(
        "ServiceConfig.isSSLEnabled can be false only with a host other than " +
          "\(SQLConstants.productionHost), such as a local server."
      )
    }
    let hostError = FirebaseSQLError.invalidArgument(
      "ServiceConfig.host must be a host name or an IP address, for example " +
        "\(SQLConstants.productionHost) or 127.0.0.1, without a scheme, a port, or a path, but " +
        "is \"\(host)\"; set the port with ServiceConfig.port, and choose between https " +
        "and http with ServiceConfig.isSSLEnabled."
    )
    // Parse the URL instead of assigning its host: URLComponents can escape invalid characters
    // or raise an exception that Swift can't catch for a malformed bracketed address.
    let hasValidCharacters: Bool
    if host.hasPrefix("["), host.hasSuffix("]") {
      // URLComponents accepts bracketed text that isn't an IPv6 address.
      hasValidCharacters = IPv6Address(String(host.dropFirst().dropLast())) != nil
    } else {
      hasValidCharacters = !host.isEmpty
        && host.unicodeScalars.allSatisfy { Self.hostNameCharacters.contains($0) }
    }
    let scheme = isSSLEnabled ? "https" : "http"
    guard hasValidCharacters,
          var components = URLComponents(string: "\(scheme)://\(host)"),
          components.percentEncodedHost == host, components.port == nil,
          components.user == nil, components.password == nil,
          components.percentEncodedPath.isEmpty, components.query == nil,
          components.fragment == nil else {
      throw hostError
    }
    components.port = port == Self.defaultPort(isSSLEnabled: isSSLEnabled) ? nil : port
    components.percentEncodedPath = "/" + [
      "v1", "projects", projectID, "locations", location, "services", serviceID, "postgrest",
    ].map { segment in
      segment.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(
        CharacterSet(charactersIn: "/")
      )) ?? segment
    }.joined(separator: "/")
    guard let url = components.url else {
      throw hostError
    }
    return url
  }
}
