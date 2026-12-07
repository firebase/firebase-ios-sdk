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

// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/grpc_tls_credentials_provider_apple.mm,
//            Firestore/core/src/remote/grpc_tls_target_host.cc
//   Android: firebase-firestore/.../remote/GrpcCallProvider.java
//   Web:     packages/firestore/src/platform/browser/webchannel_connection.ts
// Swift divergence: Darwin `inet_pton`/`inet_ntop` host validation, IPv4-mapped IPv6 TLS rewrite
// for `SecPolicyCreateSSL`, and `CFNetworkCopyProxiesForURL`-backed proxy resolution.

#if canImport(CFNetwork)
  import CFNetwork
#endif
import Darwin
import Foundation

extension HTTP2Connection {
  enum ResolvedProxyKind: Sendable, Equatable {
    case httpConnect
    case socks5
  }

  struct ResolvedProxy: Sendable, Equatable {
    let kind: ResolvedProxyKind
    let host: String
    let port: UInt16
    let username: String?
    let password: String?
  }

  /// Validates `bareHost` for TLS certificate hostname verification and rewrites IPv4-mapped IPv6
  /// literals (such as `::ffff:127.0.0.1`) to all-hex form (`::ffff:7f00:1`) so Apple's
  /// `SecPolicyCreateSSL` matches certificate IP SANs (mirroring C++ `ExtractTlsHostName`).
  static func tlsHostName(for bareHost: String) throws -> String {
    let bare = normalizedBareHost(bareHost)
    guard !bare.isEmpty else {
      throw TransportError.protocolViolation("Empty TLS target host name")
    }
    guard !bare.utf8.contains(0) else {
      throw TransportError.protocolViolation("TLS target host name contains a NUL byte")
    }
    guard !bare.contains("%") else {
      throw TransportError.protocolViolation(
        "TLS target host name must not contain an IPv6 zone ID"
      )
    }
    guard bare.utf8.allSatisfy({ $0 < 0x80 }) else {
      throw TransportError.protocolViolation("TLS target host name must be ASCII")
    }

    var addr6 = in6_addr()
    if inet_pton(AF_INET6, bare, &addr6) == 1 {
      var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
      guard inet_ntop(AF_INET6, &addr6, &buf, socklen_t(buf.count)) != nil else {
        throw TransportError.protocolViolation("Invalid IPv6 address in TLS target host name")
      }
      let len = buf.firstIndex(of: 0) ?? buf.count
      let canonical = String(decoding: buf[..<len].map { UInt8(bitPattern: $0) }, as: UTF8.self)
      if canonical.contains("."), let lastColon = canonical.lastIndex(of: ":") {
        let bytes = addr6.__u6_addr.__u6_addr8
        let hi = (UInt16(bytes.12) << 8) | UInt16(bytes.13)
        let lo = (UInt16(bytes.14) << 8) | UInt16(bytes.15)
        let prefix = canonical[...lastColon]
        return "\(prefix)\(String(hi, radix: 16)):\(String(lo, radix: 16))"
      }
      return canonical
    }
    guard !bare.contains(":") else {
      throw TransportError.protocolViolation("Invalid IPv6 TLS target host name '\(bare)'")
    }

    var addr4 = in_addr()
    if inet_pton(AF_INET, bare, &addr4) == 1 {
      var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      if inet_ntop(AF_INET, &addr4, &buf, socklen_t(buf.count)) != nil {
        let len = buf.firstIndex(of: 0) ?? buf.count
        let canonical = String(decoding: buf[..<len].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if canonical == bare {
          return bare
        }
      }
      throw TransportError.protocolViolation(
        "TLS target host name '\(bare)' is not a canonical dotted-quad IPv4 address"
      )
    }
    if bare.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2E }) {
      throw TransportError.protocolViolation(
        "TLS target host name '\(bare)' is not a canonical dotted-quad IPv4 address"
      )
    }
    return bare
  }

  /// Returns whether `rawHost` refers to a loopback address (`localhost`, `127.0.0.0/8`, `::1`, or
  /// IPv4-mapped IPv6 `::ffff:127.0.0.0/104`).
  static func isLoopbackHost(_ rawHost: String) -> Bool {
    let bare = normalizedBareHost(rawHost).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !bare.isEmpty, !bare.utf8.contains(0) else { return false }

    let lower = bare.lowercased()
    let withoutTrailingDot = lower.hasSuffix(".") ? String(lower.dropLast()) : lower
    if withoutTrailingDot == "localhost" {
      return true
    }

    var addr4 = in_addr()
    if inet_pton(AF_INET, bare, &addr4) == 1 {
      return (UInt32(bigEndian: addr4.s_addr) >> 24) == 127
    }

    var addr6 = in6_addr()
    if inet_pton(AF_INET6, bare, &addr6) == 1 {
      let b = addr6.__u6_addr.__u6_addr8
      let firstTenZero = b.0 == 0 && b.1 == 0 && b.2 == 0 && b.3 == 0 && b.4 == 0
        && b.5 == 0 && b.6 == 0 && b.7 == 0 && b.8 == 0 && b.9 == 0
      guard firstTenZero else { return false }
      let isIPv6Loopback = b.10 == 0 && b.11 == 0 && b.12 == 0 && b.13 == 0
        && b.14 == 0 && b.15 == 1
      let isIPv4MappedLoopback = b.10 == 0xFF && b.11 == 0xFF && b.12 == 127
      return isIPv6Loopback || isIPv4MappedLoopback
    }

    return false
  }

  #if canImport(CFNetwork)
    /// Resolves the first applicable system proxy entry for `(bareHost, port, useTLS)` using
    /// `CFNetworkCopyProxiesForURL`, honoring loopback/`*.local` exclusions, `ExceptionsList`,
    /// `ExcludeSimpleHostnames`, and platform HTTP/HTTPS/SOCKS rules.
    static func resolveProxy(bareHost: String,
                             port: UInt16,
                             useTLS: Bool,
                             settings: [String: Any]) -> ResolvedProxy? {
      let bare = normalizedBareHost(bareHost).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !bare.isEmpty, !bare.utf8.contains(0) else { return nil }

      let lower = bare.lowercased()
      let withoutTrailingDot = lower.hasSuffix(".") ? String(lower.dropLast()) : lower
      if isLoopbackHost(bare) || withoutTrailingDot.hasSuffix(".local") {
        return nil
      }

      let scheme = useTLS ? "https" : "http"
      let urlHost = bare.contains(":") ? "[\(bare)]" : bare
      guard let targetURL = URL(string: "\(scheme)://\(urlHost):\(port)") else { return nil }

      let proxies = CFNetworkCopyProxiesForURL(
        targetURL as CFURL,
        settings as CFDictionary
      ).takeRetainedValue() as? [[String: Any]] ?? []

      let typeKey = kCFProxyTypeKey as String
      let hostKey = kCFProxyHostNameKey as String
      let portKey = kCFProxyPortNumberKey as String
      let userKey = kCFProxyUsernameKey as String
      let passKey = kCFProxyPasswordKey as String
      let typeNone = kCFProxyTypeNone as String
      let typeHTTP = kCFProxyTypeHTTP as String
      let typeHTTPS = kCFProxyTypeHTTPS as String
      let typeSOCKS = kCFProxyTypeSOCKS as String

      for entry in proxies {
        guard let proxyType = entry[typeKey] as? String else { continue }
        if proxyType == typeNone {
          return nil
        }
        let kind: ResolvedProxyKind
        if proxyType == typeHTTPS || proxyType == typeHTTP {
          kind = .httpConnect
        } else if proxyType == typeSOCKS {
          kind = .socks5
        } else {
          continue
        }
        guard let rawProxyHost = entry[hostKey] as? String else { continue }
        let proxyHost = normalizedBareHost(
          rawProxyHost.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard !proxyHost.isEmpty,
              !proxyHost.utf8.contains(0),
              let portNum = (entry[portKey] as? NSNumber)?.intValue,
              portNum > 0, portNum <= Int(UInt16.max)
        else {
          continue
        }
        let username = entry[userKey] as? String
        let password = entry[passKey] as? String
        return ResolvedProxy(
          kind: kind,
          host: proxyHost,
          port: UInt16(portNum),
          username: username,
          password: password
        )
      }
      return nil
    }
  #endif
}
