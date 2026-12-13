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

#if canImport(CFNetwork)
  import CFNetwork
#endif
import Darwin
@testable import FirebaseFirestore
@testable import FirestoreTransport
import Foundation
import XCTest
import zlib

// MARK: - Self-Contained Wire Helpers for Phase 1 Security Audit Tests

private struct SecRawFrame: Sendable {
  let type: UInt8
  let flags: UInt8
  let streamID: UInt32
  let payload: Data
}

private enum SecH2Wire {
  static let clientPreface = Data("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8)

  static let typeData: UInt8 = 0x0
  static let typeHeaders: UInt8 = 0x1
  static let typePriority: UInt8 = 0x2
  static let typeRstStream: UInt8 = 0x3
  static let typeSettings: UInt8 = 0x4
  static let typePing: UInt8 = 0x6
  static let typeGoaway: UInt8 = 0x7
  static let typeWindowUpdate: UInt8 = 0x8

  static let flagAck: UInt8 = 0x1
  static let flagEndStream: UInt8 = 0x1
  static let flagEndHeaders: UInt8 = 0x4

  static func frame(type: UInt8, flags: UInt8, streamID: UInt32, payload: Data) -> Data {
    var out = Data(capacity: 9 + payload.count)
    let len = payload.count
    out.append(UInt8((len >> 16) & 0xFF))
    out.append(UInt8((len >> 8) & 0xFF))
    out.append(UInt8(len & 0xFF))
    out.append(type)
    out.append(flags)
    var beSID = (streamID & 0x7FFF_FFFF).bigEndian
    withUnsafeBytes(of: &beSID) { out.append(contentsOf: $0) }
    out.append(payload)
    return out
  }

  static func settingsFrame(flags: UInt8 = 0) -> Data {
    frame(type: typeSettings, flags: flags, streamID: 0, payload: Data())
  }

  static func windowUpdateFrame(streamID: UInt32, increment: UInt32) -> Data {
    var beInc = (increment & 0x7FFF_FFFF).bigEndian
    let payload = withUnsafeBytes(of: &beInc) { Data($0) }
    return frame(type: typeWindowUpdate, flags: 0, streamID: streamID, payload: payload)
  }

  static func rstStreamFrame(streamID: UInt32, errorCode: UInt32) -> Data {
    var beErr = errorCode.bigEndian
    let payload = withUnsafeBytes(of: &beErr) { Data($0) }
    return frame(type: typeRstStream, flags: 0, streamID: streamID, payload: payload)
  }

  static func grpcFrame(_ payload: Data, compressed: Bool = false) -> Data {
    var out = Data(capacity: 5 + payload.count)
    out.append(compressed ? 1 : 0)
    var beLen = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &beLen) { out.append(contentsOf: $0) }
    out.append(payload)
    return out
  }

  static func hpackLiteral(_ name: String, _ value: String) -> Data {
    var out = Data([0x00])
    out.append(UInt8(name.utf8.count))
    out.append(contentsOf: name.utf8)
    out.append(UInt8(value.utf8.count))
    out.append(contentsOf: value.utf8)
    return out
  }

  static func initialHeadersFrame(streamID: UInt32,
                                  status: String = "200",
                                  extraHeaders: [(String, String)] = []) -> Data {
    var hdr = Data()
    if status == "200" {
      hdr.append(0x88)
    } else {
      hdr.append(hpackLiteral(":status", status))
    }
    hdr.append(hpackLiteral("content-type", "application/grpc"))
    for (k, v) in extraHeaders {
      hdr.append(hpackLiteral(k, v))
    }
    return frame(type: typeHeaders, flags: flagEndHeaders, streamID: streamID, payload: hdr)
  }

  static func trailersOKFrame(streamID: UInt32) -> Data {
    frame(
      type: typeHeaders,
      flags: flagEndHeaders | flagEndStream,
      streamID: streamID,
      payload: hpackLiteral("grpc-status", "0")
    )
  }

  static func unaryOKFrames(streamID: UInt32, payload: Data = Data("ok".utf8)) -> Data {
    var out = initialHeadersFrame(streamID: streamID)
    out.append(frame(type: typeData, flags: 0, streamID: streamID, payload: grpcFrame(payload)))
    out.append(trailersOKFrame(streamID: streamID))
    return out
  }

  static func decodeUInt32BE(_ data: Data, offset: Int) -> UInt32 {
    let base = data.startIndex + offset
    return (UInt32(data[base]) << 24)
      | (UInt32(data[base + 1]) << 16)
      | (UInt32(data[base + 2]) << 8)
      | UInt32(data[base + 3])
  }

  static func gzipCompress(_ input: Data) throws -> Data {
    var z = z_stream()
    let initRC = deflateInit2_(
      &z,
      Z_DEFAULT_COMPRESSION,
      Z_DEFLATED,
      MAX_WBITS + 16,
      8,
      Z_DEFAULT_STRATEGY,
      ZLIB_VERSION,
      Int32(MemoryLayout<z_stream>.size)
    )
    guard initRC == Z_OK else {
      throw NSError(domain: "SecH2Wire", code: Int(initRC))
    }
    defer { deflateEnd(&z) }
    var out = Data()
    var chunk = [UInt8](repeating: 0, count: 65536)
    let rc: Int32 = input.withUnsafeBytes { inRaw in
      let inBase = inRaw.bindMemory(to: Bytef.self).baseAddress
      z.next_in = inBase.map { UnsafeMutablePointer(mutating: $0) }
      z.avail_in = uInt(input.count)
      while true {
        let stepRC: Int32 = chunk.withUnsafeMutableBufferPointer { outBuf in
          z.next_out = outBuf.baseAddress
          z.avail_out = uInt(outBuf.count)
          return deflate(&z, Z_FINISH)
        }
        let produced = chunk.count - Int(z.avail_out)
        if produced > 0 {
          out.append(contentsOf: chunk[0 ..< produced])
        }
        if stepRC == Z_STREAM_END || stepRC != Z_OK { return stepRC }
      }
    }
    guard rc == Z_STREAM_END else {
      throw NSError(domain: "SecH2Wire", code: Int(rc))
    }
    return out
  }
}

// SAFETY: `fd` and `shutdownFlag` are guarded by `lock`, and `writeAll` is serialized by
// `writeLock`.
private final class SecRawSocket: @unchecked Sendable {
  private let lock = NSLock()
  private let writeLock = NSLock()
  private var fd: Int32
  private var shutdownFlag = false
  private let isServerStopped: @Sendable () -> Bool

  init(fd: Int32, isServerStopped: @escaping @Sendable () -> Bool) {
    self.fd = fd
    self.isServerStopped = isServerStopped
  }

  private func currentFD() -> Int32 {
    lock.withLock { fd }
  }

  private func isShutDown() -> Bool {
    lock.withLock { shutdownFlag } || isServerStopped()
  }

  func shutdownSocket() {
    let cur: Int32 = lock.withLock {
      shutdownFlag = true
      return fd
    }
    if cur >= 0 {
      _ = Darwin.shutdown(cur, SHUT_RDWR)
    }
  }

  func close() {
    let cur: Int32 = lock.withLock {
      shutdownFlag = true
      let existing = fd
      fd = -1
      return existing
    }
    if cur >= 0 {
      _ = Darwin.shutdown(cur, SHUT_RDWR)
      Darwin.close(cur)
    }
  }

  @discardableResult
  func writeAll(_ data: Data) -> Bool {
    guard !data.isEmpty else { return true }
    writeLock.lock()
    defer { writeLock.unlock() }
    let cur = currentFD()
    guard cur >= 0 else { return false }
    return data.withUnsafeBytes { rawBuf in
      guard let base = rawBuf.baseAddress else { return true }
      var written = 0
      while written < data.count {
        if isShutDown() { return false }
        let n = Darwin.write(cur, base.advanced(by: written), data.count - written)
        if n > 0 {
          written += n
        } else if n < 0 && errno == EINTR {
          continue
        } else {
          return false
        }
      }
      return true
    }
  }

  func readExact(_ count: Int, timeoutSeconds: Double = 3.0) -> Data? {
    if count == 0 { return Data() }
    var out = Data(count: count)
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    var offset = 0
    while offset < count {
      if isShutDown() || Date() >= deadline { return nil }
      let cur = currentFD()
      guard cur >= 0 else { return nil }
      var pfd = pollfd(fd: cur, events: Int16(POLLIN), revents: 0)
      let pr = Darwin.poll(&pfd, 1, 25)
      if pr == 0 { continue }
      if pr < 0 {
        if errno == EINTR { continue }
        return nil
      }
      let n = out.withUnsafeMutableBytes { rawBuf -> Int in
        guard let base = rawBuf.baseAddress else { return -1 }
        return Darwin.read(cur, base.advanced(by: offset), count - offset)
      }
      if n > 0 {
        offset += n
      } else if n == 0 {
        return nil
      } else if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
        continue
      } else {
        return nil
      }
    }
    return out
  }

  func readClientPreface(timeoutSeconds: Double = 3.0) -> Bool {
    guard let data = readExact(24, timeoutSeconds: timeoutSeconds) else { return false }
    return data == SecH2Wire.clientPreface
  }

  func readFrame(timeoutSeconds: Double = 3.0) -> SecRawFrame? {
    guard let hdr = readExact(9, timeoutSeconds: timeoutSeconds) else { return nil }
    let length = (Int(hdr[0]) << 16) | (Int(hdr[1]) << 8) | Int(hdr[2])
    guard length <= 4 * 1024 * 1024 else { return nil }
    let type = hdr[3]
    let flags = hdr[4]
    let sid = SecH2Wire.decodeUInt32BE(hdr, offset: 5) & 0x7FFF_FFFF
    guard let payload = readExact(length, timeoutSeconds: timeoutSeconds) else { return nil }
    return SecRawFrame(type: type, flags: flags, streamID: sid, payload: payload)
  }

  func sendSettings() {
    _ = writeAll(SecH2Wire.settingsFrame())
  }

  func sendSettingsAck() {
    _ = writeAll(SecH2Wire.settingsFrame(flags: SecH2Wire.flagAck))
  }

  func sendPingAck(_ payload: Data) {
    _ = writeAll(
      SecH2Wire.frame(
        type: SecH2Wire.typePing,
        flags: SecH2Wire.flagAck,
        streamID: 0,
        payload: payload
      )
    )
  }
}

// SAFETY: All mutable state (`stopped`, `listenFD`, `activeSockets`) is guarded by `lock`.
private final class SecRawH2Server: @unchecked Sendable {
  let port: UInt16
  private let lock = NSLock()
  private var stopped = false
  private var listenFD: Int32
  private var nextID = 0
  private var activeSockets: [Int: SecRawSocket] = [:]
  private let acceptQueue = DispatchQueue(label: "sec.audit.h2.accept", qos: .userInitiated)
  private let connQueue = DispatchQueue(
    label: "sec.audit.h2.conn",
    qos: .userInitiated,
    attributes: .concurrent
  )
  private let group = DispatchGroup()

  init(receiveBufferSize: Int32? = nil,
       handler: @escaping @Sendable (SecRawSocket) -> Void) throws {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
    if var rcv = receiveBufferSize {
      setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcv, socklen_t(MemoryLayout<Int32>.size))
    }

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let bindOK = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bindOK == 0, Darwin.listen(fd, 64) == 0 else {
      let err = errno
      Darwin.close(fd)
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
    }

    var bound = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameOK = withUnsafeMutablePointer(to: &bound) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.getsockname(fd, sa, &len)
      }
    }
    guard nameOK == 0 else {
      let err = errno
      Darwin.close(fd)
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
    }

    listenFD = fd
    port = UInt16(bigEndian: bound.sin_port)

    group.enter()
    acceptQueue.async { [weak self] in
      defer {
        if let self {
          let lfd: Int32 = self.lock.withLock {
            let cur = self.listenFD
            self.listenFD = -1
            return cur
          }
          if lfd >= 0 { Darwin.close(lfd) }
          self.group.leave()
        }
      }
      while let self, !self.isStopped() {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let pr = Darwin.poll(&pfd, 1, 25)
        if pr == 0 { continue }
        if pr < 0 {
          if errno == EINTR { continue }
          break
        }
        var storage = sockaddr_storage()
        var slen = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let clientFD = withUnsafeMutablePointer(to: &storage) { ptr in
          ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.accept(fd, sa, &slen)
          }
        }
        if clientFD < 0 {
          if errno == EINTR || errno == EAGAIN { continue }
          break
        }
        var noSigPipe: Int32 = 1
        setsockopt(
          clientFD,
          SOL_SOCKET,
          SO_NOSIGPIPE,
          &noSigPipe,
          socklen_t(MemoryLayout<Int32>.size)
        )
        if var rcv = receiveBufferSize {
          setsockopt(
            clientFD,
            SOL_SOCKET,
            SO_RCVBUF,
            &rcv,
            socklen_t(MemoryLayout<Int32>.size)
          )
        }
        let (connID, sock): (Int, SecRawSocket) = self.lock.withLock {
          self.nextID += 1
          let id = self.nextID
          let s = SecRawSocket(fd: clientFD) { [weak self] in
            self?.isStopped() ?? true
          }
          self.activeSockets[id] = s
          return (id, s)
        }
        self.group.enter()
        self.connQueue.async { [weak self] in
          defer {
            sock.close()
            if let self {
              self.lock.withLock { _ = self.activeSockets.removeValue(forKey: connID) }
              self.group.leave()
            }
          }
          handler(sock)
        }
      }
    }
  }

  private func isStopped() -> Bool {
    lock.withLock { stopped }
  }

  func stop() {
    let (lfd, socks): (Int32, [SecRawSocket]) = lock.withLock {
      stopped = true
      return (listenFD, Array(activeSockets.values))
    }
    if lfd >= 0 {
      _ = Darwin.shutdown(lfd, SHUT_RDWR)
    }
    for s in socks {
      s.shutdownSocket()
    }
    _ = group.wait(timeout: .now() + 0.5)
  }
}

private func secReflectedActiveConnection(_ transport: NWConnectionHTTP2Transport)
  -> HTTP2Connection? {
  for child in Mirror(reflecting: transport).children {
    if child.label == "activeConnection", let conn = child.value as? HTTP2Connection {
      return conn
    }
  }
  return nil
}

// MARK: - Phase 1 Security Audit Regression Suite (FT-01 through FT-05)

final class TransportSecurityAuditTests: XCTestCase {
  // MARK: - FT-01: Control-Frame Floods & Empty-Frame Anomaly Budgets

  func testFT01_pingAndSettingsAndEmptyFrameFloodsAbortWithEnhanceYourCalm() async throws {
    let cases: [(name: String, makeBurst: @Sendable (UInt32) -> Data)] = [
      (
        "PING_flood_CVE_2019_9512",
        { _ in
          var out = Data()
          let ping = SecH2Wire.frame(
            type: SecH2Wire.typePing,
            flags: 0,
            streamID: 0,
            payload: Data("PINGFLOD".utf8)
          )
          for _ in 0 ..< 150 {
            out.append(ping)
          }
          return out
        }
      ),
      (
        "SETTINGS_flood_CVE_2019_9515",
        { _ in
          var out = Data()
          let emptySettings = SecH2Wire.settingsFrame()
          for _ in 0 ..< 80 {
            out.append(emptySettings)
          }
          return out
        }
      ),
      (
        "empty_DATA_flood_CVE_2019_9518",
        { sid in
          var out = SecH2Wire.initialHeadersFrame(streamID: sid)
          let emptyData = SecH2Wire.frame(
            type: SecH2Wire.typeData,
            flags: 0,
            streamID: sid,
            payload: Data()
          )
          for _ in 0 ..< 150 {
            out.append(emptyData)
          }
          return out
        }
      ),
      (
        "unknown_extension_frame_flood",
        { _ in
          var out = Data()
          let unknown = SecH2Wire.frame(type: 0xFF, flags: 0, streamID: 0, payload: Data())
          for _ in 0 ..< 150 {
            out.append(unknown)
          }
          return out
        }
      ),
    ]

    for testCase in cases {
      let goawayCodes = TestLockedBox<[UInt32]>([])
      let server = try SecRawH2Server(receiveBufferSize: 4096) { sock in
        guard sock.readClientPreface() else { return }
        sock.sendSettings()
        while let frame = sock.readFrame() {
          switch frame.type {
          case SecH2Wire.typeSettings where (frame.flags & SecH2Wire.flagAck) == 0:
            sock.sendSettingsAck()
          case SecH2Wire.typeHeaders:
            _ = sock.writeAll(testCase.makeBurst(frame.streamID))
          case SecH2Wire.typeGoaway where frame.payload.count >= 8:
            let err = SecH2Wire.decodeUInt32BE(frame.payload, offset: 4)
            goawayCodes.withLock { $0.append(err) }
            return
          default:
            break
          }
        }
      }
      defer { server.stop() }

      let transport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: "127.0.0.1",
          port: server.port,
          useTLS: false,
          keepaliveIntervalSeconds: nil,
          enablePathMonitor: false
        )
      )
      defer { Task { await transport.shutdown() } }

      do {
        _ = try await withAuditTimeout(seconds: 2.0, description: "FT-01 \(testCase.name)") {
          try await transport.unaryCall(
            path: "/test.Security/Flood",
            request: Data(),
            metadata: GRPCMetadata()
          )
        }
        XCTFail("FT-01 case \(testCase.name) must abort connection rather than succeed")
      } catch is AuditTimeoutError {
        XCTFail("FT-01 case \(testCase.name) timed out instead of aborting flood")
      } catch {
        // Expected teardown.
      }
      let codes = goawayCodes.get()
      if !codes.isEmpty {
        XCTAssertTrue(
          codes.contains(0xB),
          "FT-01 \(testCase.name) should emit GOAWAY(ENHANCE_YOUR_CALM=0xB), got \(codes)"
        )
      }
    }
  }

  func testFT01_closedStreamWindowUpdateZeroDoesNotEmitRstStreamFlood() async throws {
    let rstStreams = TestLockedBox<[UInt32]>([])
    let goawayCodes = TestLockedBox<[UInt32]>([])

    let server = try SecRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case SecH2Wire.typeSettings where (frame.flags & SecH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case SecH2Wire.typePing where (frame.flags & SecH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case SecH2Wire.typeHeaders where frame.streamID == 1:
          _ = sock.writeAll(SecH2Wire.unaryOKFrames(streamID: 1))
          // Immediately flood WINDOW_UPDATE(sid=1, inc=0) on closed stream 1.
          for _ in 0 ..< 20 {
            _ = sock.writeAll(SecH2Wire.windowUpdateFrame(streamID: 1, increment: 0))
          }
        case SecH2Wire.typeRstStream:
          rstStreams.withLock { $0.append(frame.streamID) }
        case SecH2Wire.typeGoaway where frame.payload.count >= 8:
          let err = SecH2Wire.decodeUInt32BE(frame.payload, offset: 4)
          goawayCodes.withLock { $0.append(err) }
        default:
          break
        }
      }
    }
    defer { server.stop() }

    let transport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: server.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await transport.shutdown() } }

    _ = try await withAuditTimeout(seconds: 2.0, description: "FT-01 initial unary") {
      try await transport.unaryCall(
        path: "/test.Security/ClosedWU0",
        request: Data(),
        metadata: GRPCMetadata()
      )
    }
    // Give the read loop a moment to process the closed-stream WINDOW_UPDATE(0) frames.
    try await Task.sleep(nanoseconds: 150_000_000)

    XCTAssertFalse(
      rstStreams.get().contains(1),
      "Closed-stream WINDOW_UPDATE(0) must never trigger RST_STREAM flood (CVE-2019-9514)"
    )
    if let conn = secReflectedActiveConnection(transport) {
      let closed = await conn.isClosed
      XCTAssertTrue(closed, "Connection must close on closed-stream WINDOW_UPDATE(0)")
    }
  }

  // MARK: - FT-02: Gzip Amplification Backpressure, Unary Pre-Decompress Cap & Receive Window

  func testFT02_gzip1000xAmplificationPausesDecodeUnderBackpressureAndResumesCleanly()
    async throws {
    let payload1MiB = Data(repeating: 0x00, count: 1024 * 1024)
    let gz1MiB = try SecH2Wire.gzipCompress(payload1MiB)
    let framedMsg = SecH2Wire.grpcFrame(gz1MiB, compressed: true)
    let messageCount = 8

    let server = try SecRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case SecH2Wire.typeSettings where (frame.flags & SecH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case SecH2Wire.typeHeaders where frame.streamID == 1:
          _ = sock.writeAll(
            SecH2Wire.initialHeadersFrame(
              streamID: 1,
              extraHeaders: [("grpc-encoding", "gzip")]
            )
          )
          for _ in 0 ..< messageCount {
            _ = sock.writeAll(
              SecH2Wire.frame(
                type: SecH2Wire.typeData,
                flags: 0,
                streamID: 1,
                payload: framedMsg
              )
            )
          }
          _ = sock.writeAll(SecH2Wire.trailersOKFrame(streamID: 1))
        default:
          break
        }
      }
    }
    defer { server.stop() }

    let transport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: server.port,
        useTLS: false,
        maxInboundMessageBytes: 1024 * 1024,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false,
        maxConnectionInboundBufferBytes: 2 * 1024 * 1024
      )
    )
    defer { Task { await transport.shutdown() } }

    let stream = try await transport.openServerStream(
      path: "/test.Security/GzipBackpressure",
      request: Data(),
      metadata: GRPCMetadata()
    )

    // Let all 8 compressed frames + trailers arrive before consuming anything.
    try await Task.sleep(nanoseconds: 150_000_000)

    if let conn = secReflectedActiveConnection(transport) {
      let unconsumed = await conn.unconsumedDeliveredBytes
      XCTAssertLessThanOrEqual(
        unconsumed,
        3 * 1024 * 1024,
        "FT-02 backpressure must pause gzip decompression instead of buffering all 8 MiB "
          + "(buffered \(unconsumed) bytes)"
      )
    }

    var received = 0
    var finalStatus: GRPCStatus?
    for await ev in stream.incoming {
      switch ev {
      case .initialHeaders:
        break
      case let .message(data):
        XCTAssertEqual(data.count, 1024 * 1024)
        received += 1
      case let .closed(status):
        finalStatus = status
      }
    }
    XCTAssertEqual(received, messageCount)
    XCTAssertEqual(finalStatus?.code, .ok)
  }

  func testFT02_unaryMultiMessageRejectedBeforeDecompressingSecondGzipFrame() async throws {
    let gzFirst = try SecH2Wire.gzipCompress(Data("first-valid-message".utf8))
    // Second frame has compressed=1 with intentionally corrupt gzip bytes: if `HTTP2Connection`
    // tried to decompress message #2 before enforcing unary cardinality, it would fail with
    // `.internal` ("Corrupt gzip-compressed gRPC frame") instead of `.unimplemented`.
    let corruptSecond = Data([0xDE, 0xAD, 0xBE, 0xEF])

    let server = try SecRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case SecH2Wire.typeSettings where (frame.flags & SecH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case SecH2Wire.typeHeaders where frame.streamID == 1:
          var out = SecH2Wire.initialHeadersFrame(
            streamID: 1,
            extraHeaders: [("grpc-encoding", "gzip")]
          )
          out.append(
            SecH2Wire.frame(
              type: SecH2Wire.typeData,
              flags: 0,
              streamID: 1,
              payload: SecH2Wire.grpcFrame(gzFirst, compressed: true)
            )
          )
          out.append(
            SecH2Wire.frame(
              type: SecH2Wire.typeData,
              flags: 0,
              streamID: 1,
              payload: SecH2Wire.grpcFrame(corruptSecond, compressed: true)
            )
          )
          out.append(SecH2Wire.trailersOKFrame(streamID: 1))
          _ = sock.writeAll(out)
        default:
          break
        }
      }
    }
    defer { server.stop() }

    let transport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: server.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await transport.shutdown() } }

    do {
      _ = try await transport.unaryCall(
        path: "/test.Security/UnaryCap",
        request: Data(),
        metadata: GRPCMetadata()
      )
      XCTFail("Expected multi-message unary response to fail")
    } catch let status as GRPCStatus {
      XCTAssertEqual(
        status.code,
        .unimplemented,
        "Second message on unary stream must fail with .unimplemented BEFORE gzip decompression; "
          + "got \(status)"
      )
    }
  }

  func testFT02_peerExceedingReceiveWindowTriggersFlowControlError() async throws {
    let goawayCodes = TestLockedBox<[UInt32]>([])
    let server = try SecRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case SecH2Wire.typeSettings where (frame.flags & SecH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case SecH2Wire.typeHeaders where frame.streamID == 1:
          // Send initial headers + >4.5 MiB DATA immediately without respecting receive window
          // (client buffer cap is set to 1 MiB so client withholds WINDOW_UPDATE once paused).
          _ = sock.writeAll(SecH2Wire.initialHeadersFrame(streamID: 1))
          let chunk = Data(repeating: 0x41, count: 16384)
          // First 1 MiB message triggers backpressure pause; subsequent 4.2 MiB ignores window.
          let firstMsg = SecH2Wire.grpcFrame(Data(repeating: 0x42, count: 1024 * 1024))
          var offset = 0
          while offset < firstMsg.count {
            let end = min(offset + 16384, firstMsg.count)
            _ = sock.writeAll(
              SecH2Wire.frame(
                type: SecH2Wire.typeData,
                flags: 0,
                streamID: 1,
                payload: Data(firstMsg[offset ..< end])
              )
            )
            offset = end
          }
          // Now blast 4.5 MiB past the 4 MiB receive window without waiting for WINDOW_UPDATE.
          for _ in 0 ..< 290 {
            if !sock.writeAll(
              SecH2Wire.frame(type: SecH2Wire.typeData, flags: 0, streamID: 1, payload: chunk)
            ) {
              break
            }
          }
        case SecH2Wire.typeGoaway where frame.payload.count >= 8:
          let err = SecH2Wire.decodeUInt32BE(frame.payload, offset: 4)
          goawayCodes.withLock { $0.append(err) }
          return
        default:
          break
        }
      }
    }
    defer { server.stop() }

    let transport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: server.port,
        useTLS: false,
        maxInboundMessageBytes: 1024 * 1024,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false,
        maxConnectionInboundBufferBytes: 1024 * 1024
      )
    )
    defer { Task { await transport.shutdown() } }

    let stream = try await transport.openServerStream(
      path: "/test.Security/FlowControlViolation",
      request: Data(),
      metadata: GRPCMetadata()
    )
    // Pause consumer so backpressure withholds WINDOW_UPDATE while peer exceeds 4 MiB window.
    try await Task.sleep(nanoseconds: 250_000_000)

    var finalStatus: GRPCStatus?
    for await ev in stream.incoming {
      if case let .closed(status) = ev { finalStatus = status }
    }
    XCTAssertNotEqual(finalStatus?.code, .ok)
    let codes = goawayCodes.get()
    if !codes.isEmpty {
      XCTAssertTrue(
        codes.contains(0x3),
        "Peer exceeding receive window must trigger GOAWAY(FLOW_CONTROL_ERROR=0x3), got \(codes)"
      )
    }
  }

  // MARK: - FT-04: RFC 9113 §5.1 STREAM_CLOSED & Non-200 Body Cap

  func testFT04_closedStreamDataAndHeadersAfterRemoteEndStreamTriggerStreamClosed() async throws {
    let cases: [(name: String, lateFrame: Data)] = [
      (
        "DATA_after_remote_END_STREAM",
        SecH2Wire.frame(
          type: SecH2Wire.typeData,
          flags: 0,
          streamID: 1,
          payload: Data(repeating: 0xAA, count: 16384)
        )
      ),
      (
        "HEADERS_after_remote_END_STREAM",
        SecH2Wire.frame(
          type: SecH2Wire.typeHeaders,
          flags: SecH2Wire.flagEndHeaders,
          streamID: 1,
          payload: Data([0x88])
        )
      ),
    ]

    for testCase in cases {
      let goawayCodes = TestLockedBox<[UInt32]>([])
      let windowUpdatesOnZero = TestLockedBox<Int>(0)

      let server = try SecRawH2Server { sock in
        guard sock.readClientPreface() else { return }
        sock.sendSettings()
        while let frame = sock.readFrame() {
          switch frame.type {
          case SecH2Wire.typeSettings where (frame.flags & SecH2Wire.flagAck) == 0:
            sock.sendSettingsAck()
          case SecH2Wire.typeWindowUpdate where frame.streamID == 0:
            windowUpdatesOnZero.withLock { $0 += 1 }
          case SecH2Wire.typeHeaders where frame.streamID == 1:
            _ = sock.writeAll(SecH2Wire.unaryOKFrames(streamID: 1))
            // Send 3x 16 KiB = 48 KiB (> 32 KiB threshold) on closed stream 1: must tear down
            // with STREAM_CLOSED and NOT emit a connection WINDOW_UPDATE.
            for _ in 0 ..< 3 {
              _ = sock.writeAll(testCase.lateFrame)
            }
          case SecH2Wire.typeGoaway where frame.payload.count >= 8:
            let err = SecH2Wire.decodeUInt32BE(frame.payload, offset: 4)
            goawayCodes.withLock { $0.append(err) }
            return
          default:
            break
          }
        }
      }
      defer { server.stop() }

      let transport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: "127.0.0.1",
          port: server.port,
          useTLS: false,
          keepaliveIntervalSeconds: nil,
          enablePathMonitor: false
        )
      )
      defer { Task { await transport.shutdown() } }

      _ = try await transport.unaryCall(
        path: "/test.Security/StreamClosed",
        request: Data(),
        metadata: GRPCMetadata()
      )
      try await Task.sleep(nanoseconds: 150_000_000)

      if let conn = secReflectedActiveConnection(transport) {
        let closed = await conn.isClosed
        XCTAssertTrue(closed, "FT-04 \(testCase.name) must close connection with STREAM_CLOSED")
      }
      let codes = goawayCodes.get()
      if !codes.isEmpty {
        XCTAssertTrue(
          codes.contains(0x5),
          "FT-04 \(testCase.name) must emit GOAWAY(STREAM_CLOSED=0x5), got \(codes)"
        )
      }
      // Only the initial preface WINDOW_UPDATE(0) is allowed; closed-stream DATA must not add any.
      XCTAssertLessThanOrEqual(
        windowUpdatesOnZero.get(),
        1,
        "FT-04 \(testCase.name) must not replenish connection WINDOW_UPDATE for closed stream"
      )
    }
  }

  func testFT04_non200HttpErrorBodyIsCappedAndReset() async throws {
    let rstReceived = TestLockedBox<Bool>(false)
    let server = try SecRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case SecH2Wire.typeSettings where (frame.flags & SecH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case SecH2Wire.typeHeaders where frame.streamID == 1:
          _ = sock.writeAll(SecH2Wire.initialHeadersFrame(streamID: 1, status: "503"))
          // Send 128 KiB of HTTP 503 HTML body WITHOUT END_STREAM (> 64 KiB cap).
          let bodyChunk = Data(repeating: 0x45, count: 16384)
          for _ in 0 ..< 8 {
            _ = sock.writeAll(
              SecH2Wire.frame(type: SecH2Wire.typeData, flags: 0, streamID: 1, payload: bodyChunk)
            )
          }
        case SecH2Wire.typeRstStream where frame.streamID == 1:
          rstReceived.set(true)
          return
        default:
          break
        }
      }
    }
    defer { server.stop() }

    let transport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: server.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await transport.shutdown() } }

    let stream = try await transport.openServerStream(
      path: "/test.Security/Non200Cap",
      request: Data(),
      metadata: GRPCMetadata()
    )
    var finalStatus: GRPCStatus?
    for await ev in stream.incoming {
      if case let .closed(status) = ev { finalStatus = status }
    }
    XCTAssertEqual(finalStatus?.code, .unavailable)
    try await Task.sleep(nanoseconds: 100_000_000)
    XCTAssertTrue(rstReceived.get(), "Oversized non-200 HTTP body must trigger RST_STREAM")
  }

  // MARK: - FT-05: Outbound Header Blocklist, `:path`, `ValidatedEndpoint` & `parseHostAndPort`

  func testFT05_outboundMetadataRejectsTransportManagedHeadersAndMalformedPaths() async throws {
    let observedHeaders = TestLockedBox<Int>(0)
    let server = try SecRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case SecH2Wire.typeSettings where (frame.flags & SecH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case SecH2Wire.typePing where (frame.flags & SecH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case SecH2Wire.typeHeaders:
          observedHeaders.withLock { $0 += 1 }
          _ = sock.writeAll(SecH2Wire.unaryOKFrames(streamID: frame.streamID))
        default:
          break
        }
      }
    }
    defer { server.stop() }

    let transport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: server.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await transport.shutdown() } }
    _ = try await transport.ping(timeoutSeconds: 1.5)

    let forbiddenHeaders: [(String, String)] = [
      ("host", "internal.corp"),
      ("content-length", "0"),
      ("content-type", "text/plain"),
      ("te", "trailers"),
      ("grpc-encoding", "gzip"),
      ("grpc-accept-encoding", "identity"),
    ]
    for (name, value) in forbiddenHeaders {
      do {
        _ = try await transport.openBidiStream(
          path: "/google.firestore.v1.Firestore/Listen",
          metadata: GRPCMetadata([(name, value)])
        )
        XCTFail("Caller metadata '\(name): \(value)' must be rejected before transmission")
      } catch let err as TransportError {
        guard case .protocolViolation = err else {
          XCTFail("Expected protocolViolation for '\(name)', got \(err)")
          continue
        }
      }
    }

    let badPaths = [
      "",
      "no-leading-slash",
      "/service/Method?query=1",
      "/service/Method#fragment",
      "/service/../admin/Method",
      "/service/./Method",
      "/service\\Method",
      "/service/na\u{00EF}ve",
      "/service/has space",
    ]
    for badPath in badPaths {
      do {
        _ = try await transport.openBidiStream(path: badPath, metadata: GRPCMetadata())
        XCTFail("Malformed gRPC :path '\(badPath)' must be rejected")
      } catch let err as TransportError {
        guard case .protocolViolation = err else {
          XCTFail("Expected protocolViolation for path '\(badPath)', got \(err)")
          continue
        }
      }
    }

    _ = try await transport.ping(timeoutSeconds: 1.0)
    XCTAssertEqual(
      observedHeaders.get(),
      0,
      "Rejected outbound headers/paths must never transmit any HEADERS frame on the wire"
    )
  }

  func testFT05_validatedEndpointProxySafetyAndParseHostAndPortFailClosed() throws {
    let invalidHosts = [
      "",
      "[]",
      "[::1",
      "::1]",
      "[127.0.0.1]",
      "0x7f000001",
      "0x7f.0.0.1",
      "0177.0.0.1",
      "127.1",
      "2130706433",
      "127.0.0.01",
      "evil@127.0.0.1",
      "firestore.googleapis.com/path",
      "firestore.googleapis.com?q=1",
      "firestore.googleapis.com#frag",
      "firestore.googleapis.com\r\nX: 1",
      "firestore.googleapis.com ",
      "firestore.googleapis.com:443",
      "fe80::1%en0",
      "bad_underscore.example.com",
      "-leading-dash.example.com",
      "trailing-dash-.example.com",
      "a..b.example.com",
    ]
    for host in invalidHosts {
      for useTLS in [false, true] {
        XCTAssertThrowsError(
          try ValidatedEndpoint.parse(rawHost: host, port: 443, useTLS: useTLS),
          "ValidatedEndpoint must reject '\(host)' (useTLS=\(useTLS))"
        )
        XCTAssertThrowsError(
          try HTTP2Connection(
            configuration: HTTP2TransportConfiguration(
              host: host,
              port: 443,
              useTLS: useTLS,
              keepaliveIntervalSeconds: nil,
              enablePathMonitor: false
            )
          ),
          "HTTP2Connection.init must reject '\(host)' (useTLS=\(useTLS))"
        )
      }
    }

    // Positive controls: canonical IPv4, IPv6, IPv4-mapped IPv6 TLS rewrite, *.localhost loopback.
    let v4Mapped = try ValidatedEndpoint.parse(
      rawHost: "[::ffff:127.0.0.1]",
      port: 443,
      useTLS: true
    )
    XCTAssertEqual(v4Mapped.tlsHostName, "::ffff:7f00:1")
    XCTAssertTrue(v4Mapped.isLoopback)

    XCTAssertTrue(HTTP2Connection.isLoopbackHost("localhost"))
    XCTAssertTrue(HTTP2Connection.isLoopbackHost("sub.localhost"))
    XCTAssertTrue(HTTP2Connection.isLoopbackHost("sub.localhost."))
    XCTAssertTrue(HTTP2Connection.isLoopbackHost("127.0.0.1"))
    XCTAssertTrue(HTTP2Connection.isLoopbackHost("::1"))
    XCTAssertFalse(HTTP2Connection.isLoopbackHost("0x7f000001"))
    XCTAssertFalse(HTTP2Connection.isLoopbackHost("evil@localhost"))
    XCTAssertFalse(HTTP2Connection.isLoopbackHost("firestore.googleapis.com"))

    #if canImport(CFNetwork)
      let proxySettings: [String: Any] = [
        kCFNetworkProxiesHTTPEnable as String: 1,
        kCFNetworkProxiesHTTPProxy as String: "proxy.example.com",
        kCFNetworkProxiesHTTPPort as String: 8080,
        kCFNetworkProxiesHTTPSEnable as String: 1,
        kCFNetworkProxiesHTTPSProxy as String: "proxy.example.com",
        kCFNetworkProxiesHTTPSPort as String: 8443,
      ]
      XCTAssertNil(
        HTTP2Connection.resolveProxy(
          bareHost: "sub.localhost",
          port: 8080,
          useTLS: false,
          settings: proxySettings
        ),
        "*.localhost must bypass system proxy"
      )
      XCTAssertNil(
        HTTP2Connection.resolveProxy(
          bareHost: "evil@proxy-bypass.example",
          port: 443,
          useTLS: true,
          settings: proxySettings
        ),
        "Malformed userinfo host must never reach CFNetworkCopyProxiesForURL"
      )
    #endif

    // Facade parseHostAndPort fail-closed behavior on malformed ports and bracket suffixes.
    XCTAssertEqual(Firestore.parseHostAndPort("[::1]:99999", defaultPort: 443).1, 0)
    XCTAssertEqual(Firestore.parseHostAndPort("[::1]:0", defaultPort: 443).1, 0)
    XCTAssertEqual(Firestore.parseHostAndPort("[::1]evil", defaultPort: 443).1, 0)
    XCTAssertEqual(Firestore.parseHostAndPort("[::1", defaultPort: 443).1, 0)
    XCTAssertEqual(Firestore.parseHostAndPort("example.com:99999", defaultPort: 443).1, 0)
    XCTAssertEqual(Firestore.parseHostAndPort("example.com:0", defaultPort: 443).1, 0)
    XCTAssertEqual(Firestore.parseHostAndPort("example.com:abc", defaultPort: 443).1, 0)
    XCTAssertEqual(
      Firestore.parseHostAndPort("firestore.googleapis.com:443", defaultPort: 8080).1,
      443
    )
  }

  // MARK: - Layer 3: Isolated Subprocess RSS Ceiling Probes (AuditCrashProbe)

  func testFT01AndFT02_auditCrashProbeResourceCeilingSubprocesses() {
    // Under AddressSanitizer, cap the malloc quarantine so recently-freed 4 MiB decompressed
    // buffers do not inflate `phys_footprint` beyond the 64 MiB live RSS cap while still running
    // full ASan bounds and use-after-free checks.
    let existingASan = ProcessInfo.processInfo.environment["ASAN_OPTIONS"] ?? ""
    let asanOptions = existingASan.isEmpty
      ? "quarantine_size_mb=8"
      : "\(existingASan):quarantine_size_mb=8"
    assertCrashProbeExitsCleanly(
      "http2-gzip-bomb-rss-cap",
      extraEnvironment: ["ASAN_OPTIONS": asanOptions],
      timeoutSeconds: 20.0
    )
    assertCrashProbeExitsCleanly(
      "http2-control-flood-rss-cap",
      extraEnvironment: ["ASAN_OPTIONS": asanOptions],
      timeoutSeconds: 20.0
    )
  }
}
