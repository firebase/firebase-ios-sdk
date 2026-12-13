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
import zlib

/// HTTP/2 frame type constants (RFC 7540 / RFC 9113).
enum H2FrameType: UInt8 {
  case data = 0x0
  case headers = 0x1
  case priority = 0x2
  case rstStream = 0x3
  case settings = 0x4
  case pushPromise = 0x5
  case ping = 0x6
  case goaway = 0x7
  case windowUpdate = 0x8
  case continuation = 0x9
}

enum H2Flag {
  static let ack: UInt8 = 0x1
  static let endStream: UInt8 = 0x1
  static let endHeaders: UInt8 = 0x4
  static let padded: UInt8 = 0x8
  static let priority: UInt8 = 0x20
}

enum HTTP2FrameCodec {
  static let clientPreface = Data("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8)
  static let localMaxFrameSize: Int = 16384

  static func appendSetting(id: UInt16, value: UInt32, into out: inout Data) {
    var beID = id.bigEndian
    var beVal = value.bigEndian
    withUnsafeBytes(of: &beID) { out.append(contentsOf: $0) }
    withUnsafeBytes(of: &beVal) { out.append(contentsOf: $0) }
  }

  static func encodeFrame(type: H2FrameType,
                          flags: UInt8,
                          streamID: UInt32,
                          payload: Data) -> Data {
    var out = Data(capacity: 9 + payload.count)
    let len = payload.count
    out.append(UInt8((len >> 16) & 0xFF))
    out.append(UInt8((len >> 8) & 0xFF))
    out.append(UInt8(len & 0xFF))
    out.append(type.rawValue)
    out.append(flags)
    var sid = (streamID & 0x7FFF_FFFF).bigEndian
    withUnsafeBytes(of: &sid) { out.append(contentsOf: $0) }
    out.append(payload)
    return out
  }

  static func encodeWindowUpdate(streamID: UInt32, increment: Int) -> Data {
    let clamped = min(max(1, increment), 0x7FFF_FFFF)
    var inc = UInt32(clamped).bigEndian
    let data = withUnsafeBytes(of: &inc) { Data($0) }
    return encodeFrame(type: .windowUpdate, flags: 0, streamID: streamID, payload: data)
  }

  static func encodeRstStream(streamID: UInt32, errorCode: UInt32) -> Data {
    var err = errorCode.bigEndian
    let payload = withUnsafeBytes(of: &err) { Data($0) }
    return encodeFrame(type: .rstStream, flags: 0, streamID: streamID, payload: payload)
  }

  static func encodeGoaway(lastStreamID: UInt32,
                           errorCode: UInt32,
                           debugMessage: String = "") -> Data {
    var payload = Data(capacity: 8 + debugMessage.utf8.count)
    var beLast = (lastStreamID & 0x7FFF_FFFF).bigEndian
    var beErr = errorCode.bigEndian
    withUnsafeBytes(of: &beLast) { payload.append(contentsOf: $0) }
    withUnsafeBytes(of: &beErr) { payload.append(contentsOf: $0) }
    payload.append(contentsOf: debugMessage.utf8)
    return encodeFrame(type: .goaway, flags: 0, streamID: 0, payload: payload)
  }

  static func encodeClientPrefaceAndInitialSettings(maxHeaderListBytes: Int) -> Data {
    var initBytes = clientPreface
    var settingsPayload = Data()
    appendSetting(id: 0x2, value: 0, into: &settingsPayload) // ENABLE_PUSH = 0
    appendSetting(id: 0x4, value: 4 * 1024 * 1024, into: &settingsPayload) // INITIAL_WINDOW_SIZE
    appendSetting(id: 0x5, value: UInt32(localMaxFrameSize), into: &settingsPayload)
    appendSetting(
      id: 0x6,
      value: UInt32(clamping: max(0, maxHeaderListBytes)),
      into: &settingsPayload
    )
    initBytes.append(encodeFrame(type: .settings, flags: 0, streamID: 0, payload: settingsPayload))
    initBytes.append(encodeWindowUpdate(streamID: 0, increment: 4 * 1024 * 1024 - 65535))
    return initBytes
  }

  /// Safely converts a duration in seconds into nanoseconds, clamping `.nan`, `.infinity`, and
  /// out-of-range values instead of trapping on `UInt64` conversion.
  static func clampedNanoseconds(fromSeconds seconds: TimeInterval,
                                 minimumSeconds: TimeInterval,
                                 defaultSeconds: TimeInterval,
                                 maximumSeconds: TimeInterval = 86400.0) -> UInt64 {
    guard seconds.isFinite else {
      let fallback = seconds
        .isNaN ? defaultSeconds : (seconds > 0 ? maximumSeconds : minimumSeconds)
      let clamped = max(minimumSeconds, min(fallback, maximumSeconds))
      return UInt64(clamped * 1_000_000_000)
    }
    let clamped = max(minimumSeconds, min(seconds, maximumSeconds))
    return UInt64(clamped * 1_000_000_000)
  }

  // MARK: - RFC 9113 Header, Path & TLS Policy Validation

  /// TLS 1.2 forward-secret AEAD cipher suites permitted by RFC 9113 §9.2.2 and Apple ATS.
  static let allowedTLS12HTTP2CipherSuites: Set<UInt16> = [
    0xC02B, // TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256
    0xC02C, // TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384
    0xC02F, // TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256
    0xC030, // TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384
    0xCCA8, // TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256
    0xCCA9, // TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256
  ]

  private static let forbiddenConnectionHeaders: Set<String> = [
    "connection",
    "keep-alive",
    "proxy-connection",
    "transfer-encoding",
    "upgrade",
  ]

  /// Transport-managed or smuggling-sensitive headers that caller metadata must never inject.
  private static let forbiddenCallerMetadataHeaders: Set<String> = [
    "host",
    "content-length",
    "content-type",
    "te",
    "grpc-encoding",
    "grpc-accept-encoding",
  ]

  static func isForbiddenConnectionHeader(_ lowerName: String) -> Bool {
    forbiddenConnectionHeaders.contains(lowerName)
  }

  static func isForbiddenCallerMetadataHeader(_ lowerName: String) -> Bool {
    forbiddenCallerMetadataHeaders.contains(lowerName)
  }

  /// Validates an outbound gRPC `:path` per RFC 9113 §8.3.1 and gRPC-over-HTTP/2: must start with
  /// `/`, consist exclusively of visible ASCII (`0x21...0x7E`), exclude query/fragment/backslash
  /// delimiters (`?`, `#`, `\`), and contain no `.` or `..` traversal segments.
  static func isValidGRPCPath(_ path: String) -> Bool {
    let utf8 = path.utf8
    guard let first = utf8.first, first == 0x2F else { return false }
    for b in utf8 {
      guard b >= 0x21 && b <= 0x7E else { return false }
      if b == 0x3F || b == 0x23 || b == 0x5C { // '?', '#', '\\'
        return false
      }
    }
    for segment in path.split(separator: "/", omittingEmptySubsequences: false) {
      if segment == "." || segment == ".." {
        return false
      }
    }
    return true
  }

  /// Validates an HTTP/2 regular header field name per RFC 9113 §8.2.1 (non-empty lowercase ASCII
  /// `tchar` without uppercase letters or `:`).
  static func isValidHTTP2FieldName(_ name: String) -> Bool {
    let utf8 = name.utf8
    guard !utf8.isEmpty else { return false }
    for b in utf8 {
      let isLower = (b >= 0x61 && b <= 0x7A)
      let isDigit = (b >= 0x30 && b <= 0x39)
      if isLower || isDigit { continue }
      switch b {
      case 0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2A, 0x2B, 0x2D, 0x2E,
           0x5E, 0x5F, 0x60, 0x7C, 0x7E:
        continue
      default:
        return false
      }
    }
    return true
  }

  /// Validates an HTTP/2 header field value per RFC 9113 §8.2.1 (disallows NUL, CR, LF, and
  /// leading/trailing SP or HTAB; optionally rejects other ASCII control characters for outbound
  /// headers).
  static func isValidHTTP2FieldValue(_ value: String, rejectControlChars: Bool) -> Bool {
    let utf8 = value.utf8
    guard let first = utf8.first, let last = utf8.last else { return true }
    if first == 0x20 || first == 0x09 || last == 0x20 || last == 0x09 {
      return false
    }
    for b in utf8 {
      if b == 0x00 || b == 0x0A || b == 0x0D {
        return false
      }
      if rejectControlChars && ((b < 0x20 && b != 0x09) || b == 0x7F) {
        return false
      }
    }
    return true
  }

  static func isValidGRPCContentType(_ contentType: String?) -> Bool {
    guard let raw = contentType else { return false }
    let lower = GRPCMetadata.Entry.asciiLowercased(raw)
    return lower == "application/grpc"
      || lower.hasPrefix("application/grpc+")
      || lower.hasPrefix("application/grpc;")
  }

  /// Validates an inbound decoded header block per RFC 9113 §8.1, §8.2.1, §8.2.2, and §8.3,
  /// returning the parsed 3-digit `:status` code for initial headers (or `nil` for trailers).
  static func validateInboundHeaders(_ decoded: [(name: String, value: String)],
                                     isInitialHeaders: Bool,
                                     endStream: Bool) throws -> Int? {
    if !isInitialHeaders, !endStream {
      throw TransportError.protocolViolation("Trailing HEADERS frame missing END_STREAM")
    }
    var seenRegularHeader = false
    var statusCode: Int?

    for (name, value) in decoded {
      guard isValidHTTP2FieldValue(value, rejectControlChars: false) else {
        throw TransportError.protocolViolation("Invalid inbound HTTP/2 header value for '\(name)'")
      }
      if name.hasPrefix(":") {
        guard isInitialHeaders, !seenRegularHeader, name == ":status", statusCode == nil else {
          throw TransportError.protocolViolation("Invalid inbound HTTP/2 pseudo-header '\(name)'")
        }
        guard value.utf8.count == 3,
              value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let parsed = Int(value)
        else {
          throw TransportError.protocolViolation("Invalid inbound :status '\(value)'")
        }
        statusCode = parsed
      } else {
        seenRegularHeader = true
        guard isValidHTTP2FieldName(name) else {
          throw TransportError.protocolViolation("Invalid inbound HTTP/2 header name '\(name)'")
        }
        if isForbiddenConnectionHeader(name) || name == "te" {
          throw TransportError.protocolViolation(
            "Forbidden inbound connection-specific header '\(name)'"
          )
        }
      }
    }

    if isInitialHeaders, statusCode == nil {
      throw TransportError.protocolViolation("Missing required :status pseudo-header")
    }
    return statusCode
  }

  // MARK: - gRPC Status Extraction & Compression

  static func extractGRPCStatus(from metadata: GRPCMetadata, httpStatus: Int) -> GRPCStatus {
    if let rawCode = metadata.firstValue(for: "grpc-status") {
      let rawMsg = metadata.firstValue(for: "grpc-message") ?? ""
      let decodedMsg = rawMsg.removingPercentEncoding ?? rawMsg
      if let intCode = Int32(rawCode), let code = GRPCStatusCode(rawValue: intCode) {
        return GRPCStatus(code: code, message: decodedMsg, trailers: metadata)
      }
      return GRPCStatus(code: .unknown, message: decodedMsg, trailers: metadata)
    }
    return GRPCStatus(
      code: grpcCodeFromHTTPStatus(httpStatus),
      message: httpStatus == 200 ? "Missing grpc-status trailer" : "HTTP \(httpStatus)",
      trailers: metadata
    )
  }

  static func grpcCodeFromHTTPStatus(_ status: Int) -> GRPCStatusCode {
    switch status {
    case 200, 400: return .internal
    case 401: return .unauthenticated
    case 403: return .permissionDenied
    case 404: return .unimplemented
    case 429, 502, 503, 504: return .unavailable
    default: return .unknown
    }
  }

  /// Bounds-checked multi-member gzip decompression (`zlib` `16 + MAX_WBITS`) enforcing
  /// `maxOutputBytes` and rejecting trailing non-gzip bytes.
  static func decompressGzip(_ input: Data, maxOutputBytes: Int) throws -> Data {
    guard !input.isEmpty else {
      throw GRPCStatus(code: .internal, message: "Empty gzip-compressed gRPC frame")
    }
    guard maxOutputBytes >= 0 else {
      throw GRPCStatus(
        code: .resourceExhausted,
        message: "Decompressed gRPC message exceeded maxInboundMessageBytes (\(maxOutputBytes))"
      )
    }
    guard input.count <= Int(uInt.max) else {
      throw GRPCStatus(
        code: .resourceExhausted,
        message: "Compressed gRPC frame exceeds zlib limit"
      )
    }

    var stream = z_stream()
    let initRC = inflateInit2_(
      &stream,
      MAX_WBITS + 16,
      ZLIB_VERSION,
      Int32(MemoryLayout<z_stream>.size)
    )
    guard initRC == Z_OK else {
      throw GRPCStatus(code: .internal, message: "Failed to initialize gzip decoder (rc=\(initRC))")
    }
    defer { inflateEnd(&stream) }

    var output = Data()
    var exceededLimit = false
    let chunkSize = 16384
    var chunk = [UInt8](repeating: 0, count: chunkSize)

    let status: Int32 = input.withUnsafeBytes { rawIn in
      guard let inBase = rawIn.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
      // SAFETY: `zlib`'s `inflate` only reads from `next_in`; the pointer stays valid for the
      // synchronous duration of `input.withUnsafeBytes`.
      stream.next_in = UnsafeMutablePointer(mutating: inBase)
      stream.avail_in = uInt(input.count)
      while true {
        let rc: Int32 = chunk.withUnsafeMutableBufferPointer { outBuf in
          stream.next_out = outBuf.baseAddress
          stream.avail_out = uInt(chunkSize)
          return inflate(&stream, Z_NO_FLUSH)
        }
        let produced = chunkSize - Int(stream.avail_out)
        if produced > 0 {
          if produced > maxOutputBytes - output.count {
            exceededLimit = true
            return Z_OK
          }
          output.append(contentsOf: chunk[0 ..< produced])
        }
        if rc == Z_STREAM_END {
          if stream.avail_in == 0 {
            return Z_STREAM_END
          }
          // Multi-member gzip stream (RFC 1952 §2.2): reset inflate state for the next member.
          // Trailing garbage fails in the subsequent `inflate` call with `Z_DATA_ERROR`.
          let resetRC = inflateReset(&stream)
          if resetRC != Z_OK {
            return resetRC
          }
          continue
        }
        if rc != Z_OK { return rc }
        if stream.avail_in == 0 && produced == 0 { return Z_DATA_ERROR }
      }
    }

    if exceededLimit {
      throw GRPCStatus(
        code: .resourceExhausted,
        message: "Decompressed gRPC message exceeded maxInboundMessageBytes (\(maxOutputBytes))"
      )
    }
    guard status == Z_STREAM_END else {
      throw GRPCStatus(
        code: .internal,
        message: "Corrupt gzip-compressed gRPC frame (zlib rc=\(status))"
      )
    }
    return output
  }
}
