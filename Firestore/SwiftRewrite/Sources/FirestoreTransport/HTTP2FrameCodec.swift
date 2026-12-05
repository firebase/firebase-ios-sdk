// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/grpc_stream.{h,cc} (via gRPC C core HTTP/2 chttp2)
//   Android: firebase-firestore/.../remote/FirestoreChannel.java (via gRPC-Java OkHttp)
//   Web:     packages/firestore/src/platform/browser/webchannel_connection.ts
// Swift divergence: zero-dependency RFC 7540 / RFC 9113 HTTP/2 frame codec, gRPC status mapping,
// and bounds-checked `zlib` gzip decompression powering `HTTP2Connection`.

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

  static func appendSetting(id: UInt16, value: UInt32, into out: inout Data) {
    var beID = id.bigEndian
    var beVal = value.bigEndian
    withUnsafeBytes(of: &beID) { out.append(contentsOf: $0) }
    withUnsafeBytes(of: &beVal) { out.append(contentsOf: $0) }
  }

  static func encodeFrame(type: H2FrameType, flags: UInt8, streamID: UInt32, payload: Data) -> Data {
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
    var inc = UInt32(increment).bigEndian
    let data = withUnsafeBytes(of: &inc) { Data($0) }
    return encodeFrame(type: .windowUpdate, flags: 0, streamID: streamID, payload: data)
  }

  static func encodeRstStream(streamID: UInt32, errorCode: UInt32) -> Data {
    var err = errorCode.bigEndian
    let payload = withUnsafeBytes(of: &err) { Data($0) }
    return encodeFrame(type: .rstStream, flags: 0, streamID: streamID, payload: payload)
  }

  static func encodeClientPrefaceAndInitialSettings(maxHeaderListBytes: Int) -> Data {
    var initBytes = clientPreface
    var settingsPayload = Data()
    appendSetting(id: 0x2, value: 0, into: &settingsPayload)  // ENABLE_PUSH = 0
    appendSetting(id: 0x4, value: 4 * 1024 * 1024, into: &settingsPayload)  // INITIAL_WINDOW_SIZE = 4 MiB
    appendSetting(id: 0x5, value: 16_384, into: &settingsPayload)  // MAX_FRAME_SIZE = 16 KiB
    appendSetting(id: 0x6, value: UInt32(maxHeaderListBytes), into: &settingsPayload)
    initBytes.append(encodeFrame(type: .settings, flags: 0, streamID: 0, payload: settingsPayload))
    initBytes.append(encodeWindowUpdate(streamID: 0, increment: 4 * 1024 * 1024 - 65_535))
    return initBytes
  }

  static func extractGRPCStatus(from metadata: GRPCMetadata, httpStatus: Int) -> GRPCStatus {
    if let rawCode = metadata.firstValue(for: "grpc-status"),
      let intCode = Int32(rawCode),
      let code = GRPCStatusCode(rawValue: intCode)
    {
      let rawMsg = metadata.firstValue(for: "grpc-message") ?? ""
      let decodedMsg = rawMsg.removingPercentEncoding ?? rawMsg
      return GRPCStatus(code: code, message: decodedMsg, trailers: metadata)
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

  /// Bounds-checked gzip decompression (`zlib` `16 + MAX_WBITS`) enforcing `maxOutputBytes`.
  static func decompressGzip(_ input: Data, maxOutputBytes: Int) throws -> Data {
    guard !input.isEmpty else {
      throw GRPCStatus(code: .internal, message: "Empty gzip-compressed gRPC frame")
    }
    var stream = z_stream()
    let initRC = inflateInit2_(&stream, MAX_WBITS + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    guard initRC == Z_OK else {
      throw GRPCStatus(code: .internal, message: "Failed to initialize gzip decoder (rc=\(initRC))")
    }
    defer { inflateEnd(&stream) }

    var output = Data()
    let chunkSize = 16_384
    var chunk = [UInt8](repeating: 0, count: chunkSize)

    let status: Int32 = input.withUnsafeBytes { rawIn in
      guard let inBase = rawIn.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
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
          if output.count + produced > maxOutputBytes {
            return Z_MEM_ERROR
          }
          output.append(contentsOf: chunk[0..<produced])
        }
        if rc == Z_STREAM_END { return Z_STREAM_END }
        if rc != Z_OK { return rc }
        if stream.avail_in == 0 && produced == 0 { return Z_DATA_ERROR }
      }
    }

    if status == Z_MEM_ERROR {
      throw GRPCStatus(
        code: .resourceExhausted,
        message: "Decompressed gRPC message exceeded maxInboundMessageBytes (\(maxOutputBytes))"
      )
    }
    guard status == Z_STREAM_END else {
      throw GRPCStatus(code: .internal, message: "Corrupt gzip-compressed gRPC frame (zlib rc=\(status))")
    }
    return output
  }
}
