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
import XCTest

@testable import FirebaseSQL

/// Tests `ServiceConfig`: its defaults, the URL of its service, and its validation.
final class ServiceConfigTests: XCTestCase {
  private static let productionURL = "https://firebasedataconnect.googleapis.com/v1/projects/p/" +
    "locations/l/services/s/postgrest"

  func testTheDefaultConfigNamesTheProductionService() throws {
    let config = ServiceConfig(serviceID: "s", location: "l")

    XCTAssertEqual(config.serviceID, "s")
    XCTAssertEqual(config.location, "l")
    XCTAssertNil(config.schemaName)
    XCTAssertEqual(config.host, "firebasedataconnect.googleapis.com")
    XCTAssertEqual(config.port, 443)
    XCTAssertTrue(config.isSSLEnabled)
    XCTAssertEqual(try config.serviceURL(projectID: "p").get().absoluteString, Self.productionURL)
  }

  func testTheHostThePortAndSslGiveTheURL() throws {
    let path = "/v1/projects/p/locations/l/services/s/postgrest"
    let cases: [(ServiceConfig, String)] = [
      (ServiceConfig(serviceID: "s", location: "l", host: "127.0.0.1", port: 9399,
                     isSSLEnabled: false), "http://127.0.0.1:9399" + path),
      (ServiceConfig(serviceID: "s", location: "l", host: "localhost", port: 80,
                     isSSLEnabled: false), "http://localhost" + path),
      (ServiceConfig(serviceID: "s", location: "l", host: "localhost", port: 443,
                     isSSLEnabled: false), "http://localhost:443" + path),
      (ServiceConfig(serviceID: "s", location: "l", host: "example.com", port: 80),
       "https://example.com:80" + path),
      (ServiceConfig(serviceID: "s", location: "l", host: "[::1]", port: 9399,
                     isSSLEnabled: false), "http://[::1]:9399" + path),
      (ServiceConfig(serviceID: "s", location: "l", host: "10.0.2.2", port: 65535,
                     isSSLEnabled: false), "http://10.0.2.2:65535" + path),
      (ServiceConfig(serviceID: "s", location: "l", host: "LocalHost", port: 9399,
                     isSSLEnabled: false), "http://localhost:9399" + path),
      (ServiceConfig(serviceID: "s", location: "l", host: "[::A]", port: 9399,
                     isSSLEnabled: false), "http://[::a]:9399" + path),
    ]

    for (config, url) in cases {
      XCTAssertEqual(try config.serviceURL(projectID: "p").get().absoluteString, url)
    }
  }

  func testTheIDsAreEncodedAsPathSegments() throws {
    let config = ServiceConfig(serviceID: "my service", location: "us/central")

    let url = try config.serviceURL(projectID: "p q").get()

    XCTAssertEqual(
      url.absoluteString,
      "https://firebasedataconnect.googleapis.com/v1/projects/p%20q/locations/us%2Fcentral/" +
        "services/my%20service/postgrest"
    )
  }

  func testWhitespaceInTheIDsIsKept() throws {
    let config = ServiceConfig(serviceID: " s ", location: "l")

    let url = try config.serviceURL(projectID: "p").get()

    XCTAssertTrue(url.absoluteString.hasSuffix("/services/%20s%20/postgrest"), url.absoluteString)
  }

  func testInvalidConfigsAreRejected() {
    let cases: [(ServiceConfig, String)] = [
      (ServiceConfig(serviceID: "", location: "l"),
       "ServiceConfig.serviceID must not be empty."),
      (ServiceConfig(serviceID: "s", location: ""),
       "ServiceConfig.location must not be empty."),
      (ServiceConfig(serviceID: "s", location: "l", schemaName: ""),
       "ServiceConfig.schemaName must not be empty; use nil for the default schema."),
      (ServiceConfig(serviceID: "s", location: "l", port: 0),
       "ServiceConfig.port must be from 1 to 65535, but is 0."),
      (ServiceConfig(serviceID: "s", location: "l", port: 65536),
       "ServiceConfig.port must be from 1 to 65535, but is 65536."),
      (ServiceConfig(serviceID: "s", location: "l", port: -1),
       "ServiceConfig.port must be from 1 to 65535, but is -1."),
      (ServiceConfig(serviceID: "s", location: "l", isSSLEnabled: false),
       "ServiceConfig.isSSLEnabled can be false only with a host other than " +
         "firebasedataconnect.googleapis.com, such as a local server."),
      (ServiceConfig(serviceID: "s", location: "l",
                     host: "FirebaseDataConnect.googleapis.com", isSSLEnabled: false),
       "ServiceConfig.isSSLEnabled can be false only with a host other than " +
         "firebasedataconnect.googleapis.com, such as a local server."),
    ]

    for (config, message) in cases {
      guard case let .failure(error) = config.serviceURL(projectID: "p") else {
        XCTFail("\(config) was accepted")
        continue
      }
      XCTAssertEqual(error, FirebaseSQLError(message: message, category: .client,
                                             code: FirebaseSQLError.Code.invalidArgument))
    }
  }

  func testTheHostMustBeAHostNameOrAnIPAddress() {
    let hosts = [
      "", "https://example.com", "example.com:443", "example.com/path", "two words",
      "example.com?x", "example.com#x", "user@example.com", "[::1", "exa\nmple.com",
      // Brackets that don't hold an IPv6 address. Foundation raised an exception that Swift can't
      // catch for some of them, such as `[::1/foo]` and `[%ZZ]`.
      "[::1/foo]", "[%ZZ]", "[]", "[v1.x]", "[::1]:80", "[::1]x", "a]b",
      // Characters that a host name can't have, which `URLComponents` percent-encoded, and a
      // Kelvin sign, which is `k` in lowercase.
      "%41", "a%2Fb", "exa\\mple.com", "b\u{FC}cher.example", "\u{212A}.example",
    ]

    for host in hosts {
      let config = ServiceConfig(serviceID: "s", location: "l", host: host)
      guard case let .failure(error) = config.serviceURL(projectID: "p") else {
        XCTFail("The host \"\(host)\" was accepted")
        continue
      }
      XCTAssertEqual(error.code, FirebaseSQLError.Code.invalidArgument)
      XCTAssertTrue(
        error.message.hasPrefix("ServiceConfig.host must be a host name or an IP address"),
        error.message
      )
      XCTAssertTrue(error.message.contains("but is \"\(host)\""), error.message)
    }
  }

  func testConfigsWithEqualPropertiesAreEqual() {
    let config = ServiceConfig(serviceID: "s", location: "l", schemaName: "api",
                               host: "localhost", port: 9399, isSSLEnabled: false)
    let equal = ServiceConfig(serviceID: "s", location: "l", schemaName: "api",
                              host: "localhost", port: 9399, isSSLEnabled: false)
    let different = [
      ServiceConfig(serviceID: "t", location: "l", schemaName: "api", host: "localhost",
                    port: 9399, isSSLEnabled: false),
      ServiceConfig(serviceID: "s", location: "m", schemaName: "api", host: "localhost",
                    port: 9399, isSSLEnabled: false),
      ServiceConfig(serviceID: "s", location: "l", schemaName: nil, host: "localhost",
                    port: 9399, isSSLEnabled: false),
      ServiceConfig(serviceID: "s", location: "l", schemaName: "api", host: "127.0.0.1",
                    port: 9399, isSSLEnabled: false),
      ServiceConfig(serviceID: "s", location: "l", schemaName: "api", host: "localhost",
                    port: 9400, isSSLEnabled: false),
      ServiceConfig(serviceID: "s", location: "l", schemaName: "api", host: "localhost",
                    port: 9399, isSSLEnabled: true),
    ]

    XCTAssertEqual(config, equal)
    XCTAssertEqual(config.hashValue, equal.hashValue)
    for other in different {
      XCTAssertNotEqual(config, other)
    }
    XCTAssertEqual(Set([config, equal] + different).count, 1 + different.count)
  }
}
