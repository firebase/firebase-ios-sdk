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
  /// The ID of the Firebase SQL service. It must not be empty.
  public let serviceID: String

  /// The region of the service, for example `us-central1`. It must not be empty.
  public let location: String

  /// The PostgreSQL schema of the requests, or `nil` to use the default schema of the service.
  ///
  /// With a schema, every request names it in the `Accept-Profile` header (GET and HEAD) or in the
  /// `Content-Profile` header (POST, PATCH, and DELETE). The service must expose the schema;
  /// otherwise it answers every request with the status `406` and the code `PGRST106`. It must not
  /// be empty.
  ///
  /// `nil` and `"public"` give two different instances, even when they reach the same schema. To
  /// query another schema, get another instance with a config that names it.
  public let schemaName: String?

  /// The host of the service: a host name, or an IP address, with an IPv6 address in brackets, for
  /// example `[::1]`. It must not have a scheme, a port, or a path. It is compared ignoring case:
  /// ``SQL/restURL`` has it in lowercase.
  public let host: String

  /// The port of the service, from 1 to 65535.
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
  ///   - port: The port of the service; 443 by default.
  ///   - isSSLEnabled: Whether the requests use `https`; `true` by default.
  public init(serviceID: String,
              location: String,
              schemaName: String? = nil,
              host: String = "firebasedataconnect.googleapis.com",
              port: Int = 443,
              isSSLEnabled: Bool = true) {
    self.serviceID = serviceID
    self.location = location
    self.schemaName = schemaName
    self.host = host
    self.port = port
    self.isSSLEnabled = isSSLEnabled
  }
}

extension ServiceConfig {
  /// The characters of a host name or an IPv4 address: ASCII letters and digits, `-`, `.`, and `_`,
  /// which local host names can have.
  private static let hostNameCharacters = CharacterSet(
    charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._"
  )

  /// Returns the URL of the service in the project `projectID`, or the reason why the config does
  /// not name a valid service.
  func serviceURL(projectID: String) -> Result<URL, FirebaseSQLError> {
    if serviceID.isEmpty {
      return .failure(.invalidArgument("ServiceConfig.serviceID must not be empty."))
    }
    if location.isEmpty {
      return .failure(.invalidArgument("ServiceConfig.location must not be empty."))
    }
    if let schemaName, schemaName.isEmpty {
      return .failure(.invalidArgument(
        "ServiceConfig.schemaName must not be empty; use nil for the default schema."
      ))
    }
    guard (1 ... 65535).contains(port) else {
      return .failure(.invalidArgument(
        "ServiceConfig.port must be from 1 to 65535, but is \(port)."
      ))
    }
    // Like Firestore, plain HTTP is only for a host other than the production one: the production
    // service doesn't serve it, and it would send the tokens in plain text.
    if !isSSLEnabled, host.lowercased() == SQLConstants.productionHost {
      return .failure(.invalidArgument(
        "ServiceConfig.isSSLEnabled can be false only with a host other than " +
          "\(SQLConstants.productionHost), such as a local server."
      ))
    }
    let hostError = FirebaseSQLError.invalidArgument(
      "ServiceConfig.host must be a host name or an IP address, for example " +
        "\(SQLConstants.productionHost) or 127.0.0.1, without a scheme, a port, or a path, but " +
        "is \"\(host)\"; set the port with ServiceConfig.port, and choose between https " +
        "and http with ServiceConfig.isSSLEnabled."
    )
    // The host is in lowercase, so that hosts that differ only in case give the same URL, and so
    // the same instance. Its characters are checked, and it is parsed from the text of a URL rather
    // than set on `URLComponents`, which percent-encodes characters that a host can't have instead
    // of rejecting them, and raises an exception that Swift can't catch for an invalid IP address
    // in brackets, such as `[::1/x]`.
    let hasValidCharacters: Bool
    if host.hasPrefix("["), host.hasSuffix("]") {
      // An IPv6 address, which `URLComponents` checks.
      hasValidCharacters = host.contains(":")
    } else {
      // The characters are checked before the host is lowercased: some characters that aren't
      // ASCII become ASCII letters in lowercase, such as the Kelvin sign.
      hasValidCharacters = !host.isEmpty
        && host.unicodeScalars.allSatisfy { Self.hostNameCharacters.contains($0) }
    }
    let lowercasedHost = host.lowercased()
    let scheme = isSSLEnabled ? "https" : "http"
    guard hasValidCharacters,
          var components = URLComponents(string: "\(scheme)://\(lowercasedHost)"),
          components.percentEncodedHost == lowercasedHost, components.port == nil,
          components.user == nil, components.password == nil,
          components.percentEncodedPath.isEmpty, components.query == nil,
          components.fragment == nil else {
      return .failure(hostError)
    }
    let isDefaultPort = (isSSLEnabled && port == 443) || (!isSSLEnabled && port == 80)
    components.port = isDefaultPort ? nil : port
    components.percentEncodedPath = "/" + [
      "v1", "projects", projectID, "locations", location, "services", serviceID, "postgrest",
    ].map { segment in
      segment.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(
        CharacterSet(charactersIn: "/")
      )) ?? segment
    }.joined(separator: "/")
    guard let url = components.url else {
      return .failure(hostError)
    }
    return .success(url)
  }
}
