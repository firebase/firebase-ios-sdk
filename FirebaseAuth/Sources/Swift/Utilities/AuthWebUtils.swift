// Copyright 2023 Google LLC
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

class AuthWebUtils {
  static func randomString(withLength length: Int) -> String {
    guard length > 0 else { return "" }
    let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    var randomString = ""
    randomString.reserveCapacity(length)
    for _ in 0 ..< length {
      randomString.append(alphabet.randomElement()!)
    }
    return randomString
  }

  static func isCallbackSchemeRegistered(forCustomURLScheme scheme: String,
                                         urlTypes: [[String: Any]]) -> Bool {
    let expectedCustomScheme = scheme.lowercased()
    for urlType in urlTypes {
      guard let urlTypeSchemes = urlType["CFBundleURLSchemes"] else {
        continue
      }
      if let schemes = urlTypeSchemes as? [String] {
        for urlTypeScheme in schemes {
          if urlTypeScheme.lowercased() == expectedCustomScheme {
            return true
          }
        }
      }
    }
    return false
  }

  static func isExpectedCallbackURL(_ url: URL?, eventID: String, authType: String,
                                    callbackScheme: String) -> Bool {
    guard let url else {
      return false
    }
    var actualURLComponents = URLComponents(url: url, resolvingAgainstBaseURL: false)
    actualURLComponents?.query = nil
    actualURLComponents?.fragment = nil

    var expectedURLComponents = URLComponents()
    expectedURLComponents.scheme = callbackScheme
    expectedURLComponents.host = "firebaseauth"
    expectedURLComponents.path = "/link"

    guard let actualURL = actualURLComponents?.url,
          let expectedURL = expectedURLComponents.url else {
      return false
    }
    if expectedURL != actualURL {
      return false
    }
    let urlQueryItems = dictionary(withHttpArgumentsString: url.query)
    guard let deeplinkURLString = urlQueryItems["deep_link_id"],
          let deeplinkURL = URL(string: deeplinkURLString) else {
      return false
    }
    let deeplinkQueryItems = dictionary(withHttpArgumentsString: deeplinkURL.query)
    if deeplinkQueryItems["authType"] == authType, deeplinkQueryItems["eventId"] == eventID {
      return true
    }
    return false
  }

  /// Strips url of scheme and path string to extract domain name
  /// - Parameter urlString: URL string for domain
  static func extractDomain(urlString: String) -> String? {
    let trimmedURLString = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    let lowercasedURLString = trimmedURLString.lowercased()
    let urlStringWithScheme = lowercasedURLString.hasPrefix("http://") ||
      lowercasedURLString.hasPrefix("https://") ? trimmedURLString : "https://" + trimmedURLString

    guard let url = URL(string: urlStringWithScheme), let host = url.host else {
      return nil
    }
    return host
  }

  static func fetchAuthDomain(withRequestConfiguration requestConfiguration: AuthRequestConfiguration,
                              backend: AuthBackend)
    async throws -> String {
    if let emulatorHostAndPort = requestConfiguration.emulatorHostAndPort {
      // If we are using the auth emulator, we do not want to call the GetProjectConfig endpoint.
      // The widget is hosted on the emulator host and port, so we can return that directly.
      return emulatorHostAndPort
    }

    let request = GetProjectConfigRequest(requestConfiguration: requestConfiguration)
    let response = try await backend.call(with: request)

    // Look up an authorized domain ends with one of the supportedAuthDomains.
    // The sequence of supportedAuthDomains matters. ("firebaseapp.com", "web.app")
    // The searching ends once the first valid supportedAuthDomain is found.
    var authDomain: String?

    if let customAuthDomain = requestConfiguration.auth?.customAuthDomain {
      if let customDomain = AuthWebUtils.extractDomain(urlString: customAuthDomain) {
        for domain in response.authorizedDomains ?? [] {
          if domain == customDomain {
            return domain
          }
        }
      }
      throw AuthErrorUtils.unauthorizedDomainError(
        message: "Error while validating application identity: The " +
          "configured custom domain is not allowlisted."
      )
    }
    for supportedAuthDomain in Self.supportedAuthDomains {
      for domain in response.authorizedDomains ?? [] {
        if domain.hasSuffix(supportedAuthDomain), domain.count > supportedAuthDomain.count {
          authDomain = domain
          break
        }
      }
      if authDomain != nil {
        break
      }
    }
    guard let authDomain = authDomain, !authDomain.isEmpty else {
      throw AuthErrorUtils.unexpectedErrorResponse(deserializedResponse: response)
    }
    return authDomain
  }

  static func queryItemValue(name: String, from queryList: [URLQueryItem]) -> String? {
    for item in queryList where item.name == name {
      return item.value
    }
    return nil
  }

  static func dictionary(withHttpArgumentsString argString: String?) -> [String: String] {
    guard let argString else {
      return [:]
    }
    var ret = [String: String]()
    let components = argString.components(separatedBy: "&")
    // Use reverse order so that the first occurrence of a key replaces
    // those subsequent.
    for component in components.reversed() {
      if component.isEmpty { continue }
      let pos = component.firstIndex(of: "=")
      var key: String
      var val: String
      if pos == nil {
        key = string(byUnescapingFromURLArgument: component)
        val = ""
      } else {
        let index = component.index(after: pos!)
        key = string(byUnescapingFromURLArgument: String(component[..<pos!]))
        val = string(byUnescapingFromURLArgument: String(component[index...]))
      }
      if key.isEmpty { key = "" }
      if val.isEmpty { val = "" }
      ret[key] = val
    }
    return ret
  }

  static func string(byUnescapingFromURLArgument argument: String) -> String {
    return argument
      .replacingOccurrences(of: "+", with: " ")
      .removingPercentEncoding ?? ""
  }

  private static let uppercaseHexDigits: [Character] = Array("0123456789ABCDEF")

  private static func isASCIIHexDigit(_ byte: UInt8) -> Bool {
    (0x30 ... 0x39).contains(byte) ||
      (0x41 ... 0x46).contains(byte) ||
      (0x61 ... 0x66).contains(byte)
  }

  /// Percent-encodes invalid query characters while preserving valid `%HH` escapes and excluding
  /// any `#fragment` component. Avoids double-encoding existing percent-escapes and prevents
  /// smuggling fragment text into query parameters.
  private static func sanitizeQuery(in urlString: String) -> String {
    let withoutFragment = urlString.prefix { $0 != "#" }
    guard let queryStart = withoutFragment.firstIndex(of: "?") else {
      return String(withoutFragment)
    }
    let prefix = withoutFragment[...queryStart]
    let rawQuery = withoutFragment[withoutFragment.index(after: queryStart)...]

    let bytes = Array(rawQuery.utf8)
    var encodedQuery = ""
    encodedQuery.reserveCapacity(bytes.count)
    var i = 0
    while i < bytes.count {
      let byte = bytes[i]
      if byte == 0x25, // '%'
         i + 2 < bytes.count,
         isASCIIHexDigit(bytes[i + 1]),
         isASCIIHexDigit(bytes[i + 2]) {
        encodedQuery.append("%")
        encodedQuery.append(Character(UnicodeScalar(bytes[i + 1])))
        encodedQuery.append(Character(UnicodeScalar(bytes[i + 2])))
        i += 3
      } else if byte < 0x80, CharacterSet.urlQueryAllowed.contains(UnicodeScalar(byte)) {
        encodedQuery.append(Character(UnicodeScalar(byte)))
        i += 1
      } else {
        encodedQuery.append("%")
        encodedQuery.append(uppercaseHexDigits[Int(byte >> 4)])
        encodedQuery.append(uppercaseHexDigits[Int(byte & 0x0F)])
        i += 1
      }
    }
    return String(prefix) + encodedQuery
  }

  private static func parseURLComponents(from urlString: String) -> URLComponents? {
    if #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) {
      if let components = URLComponents(string: urlString, encodingInvalidCharacters: false) {
        return components
      }
      return URLComponents(string: sanitizeQuery(in: urlString))
    } else {
      if let components = URLComponents(string: urlString) {
        return components
      }
      return URLComponents(string: sanitizeQuery(in: urlString))
    }
  }

  static func parseURL(_ urlString: String) -> [String: String] {
    func queryDict(from string: String) -> [String: String] {
      guard let items = parseURLComponents(from: string)?.queryItems else {
        return [:]
      }
      var result: [String: String] = [:]
      for item in items {
        if !item.name.isEmpty, let value = item.value {
          result[item.name] = value
        }
      }
      return result
    }

    let topLevel = queryDict(from: urlString)
    // Preserve Firebase Dynamic Links and Firebase Hosting link wrappers
    // (`?link=<innerAuthURL>&...`) without flattening arbitrary parameters
    // such as `continueUrl` or `redirect`.
    if topLevel["oobCode"] == nil, topLevel["mode"] == nil,
       let wrappedLink = topLevel["link"] {
      let nested = queryDict(from: wrappedLink)
      if !nested.isEmpty {
        return nested
      }
    }
    return topLevel
  }

  static var supportedAuthDomains: [String] {
    return [".firebaseapp.com", ".web.app"]
  }
}
