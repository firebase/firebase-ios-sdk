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

import Darwin
@testable import FirebaseFirestore
@testable import FirestoreCore
@testable import FirestoreTransport
import Foundation
import Network
import Security
import XCTest
import zlib

// MARK: - Thread-Safe Test Utilities

// SAFETY: All reads and writes to `value` are serialized by `lock` (`NSLock`).
private final class AuditBox<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Value

  init(_ value: Value) {
    self.value = value
  }

  func withLock<R>(_ body: (inout Value) -> R) -> R {
    lock.lock()
    defer { lock.unlock() }
    return body(&value)
  }

  func get() -> Value {
    withLock { $0 }
  }

  func set(_ newValue: Value) {
    withLock { $0 = newValue }
  }
}

private func waitUntilAsync(timeoutSeconds: Double = 1.5,
                            pollMillis: UInt64 = 10,
                            predicate: @Sendable () -> Bool) async -> Bool {
  let deadline = Date().addingTimeInterval(timeoutSeconds)
  while Date() < deadline {
    if predicate() { return true }
    try? await Task.sleep(nanoseconds: pollMillis * 1_000_000)
  }
  return predicate()
}

// MARK: - Wire Framing & Compression Helpers

private struct RawH2Frame: Sendable {
  let type: UInt8
  let flags: UInt8
  let streamID: UInt32
  let payload: Data
}

private enum RawH2Wire {
  static let clientPreface = Data("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8)

  static let typeData: UInt8 = 0x0
  static let typeHeaders: UInt8 = 0x1
  static let typePriority: UInt8 = 0x2
  static let typeRstStream: UInt8 = 0x3
  static let typeSettings: UInt8 = 0x4
  static let typePushPromise: UInt8 = 0x5
  static let typePing: UInt8 = 0x6
  static let typeGoaway: UInt8 = 0x7
  static let typeWindowUpdate: UInt8 = 0x8
  static let typeContinuation: UInt8 = 0x9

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

  static func settingsFrame(_ entries: [(UInt16, UInt32)] = [], flags: UInt8 = 0,
                            streamID: UInt32 = 0) -> Data {
    var payload = Data(capacity: entries.count * 6)
    for (id, value) in entries {
      var beID = id.bigEndian
      var beVal = value.bigEndian
      withUnsafeBytes(of: &beID) { payload.append(contentsOf: $0) }
      withUnsafeBytes(of: &beVal) { payload.append(contentsOf: $0) }
    }
    return frame(type: typeSettings, flags: flags, streamID: streamID, payload: payload)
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

  static func goawayFrame(lastStreamID: UInt32,
                          errorCode: UInt32,
                          debug: String = "",
                          streamID: UInt32 = 0) -> Data {
    var payload = Data(capacity: 8 + debug.utf8.count)
    var beLast = (lastStreamID & 0x7FFF_FFFF).bigEndian
    var beErr = errorCode.bigEndian
    withUnsafeBytes(of: &beLast) { payload.append(contentsOf: $0) }
    withUnsafeBytes(of: &beErr) { payload.append(contentsOf: $0) }
    payload.append(contentsOf: debug.utf8)
    return frame(type: typeGoaway, flags: 0, streamID: streamID, payload: payload)
  }

  static func grpcFrame(_ payload: Data, compressed: Bool = false) -> Data {
    var out = Data(capacity: 5 + payload.count)
    out.append(compressed ? 1 : 0)
    var beLen = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &beLen) { out.append(contentsOf: $0) }
    out.append(payload)
    return out
  }

  static func appendHPACKInt(_ value: Int, prefixBits: Int, firstByteMask: UInt8,
                             into out: inout Data) {
    let maxPrefix = (1 << prefixBits) - 1
    if value < maxPrefix {
      out.append(firstByteMask | UInt8(value))
      return
    }
    out.append(firstByteMask | UInt8(maxPrefix))
    var rem = value - maxPrefix
    while rem >= 128 {
      out.append(UInt8((rem & 0x7F) | 0x80))
      rem >>= 7
    }
    out.append(UInt8(rem))
  }

  static func hpackString(_ bytes: [UInt8]) -> Data {
    var out = Data(capacity: bytes.count + 5)
    appendHPACKInt(bytes.count, prefixBits: 7, firstByteMask: 0x00, into: &out)
    out.append(contentsOf: bytes)
    return out
  }

  /// Encodes a literal header without indexing (`0x00`), preserving exact case and octets.
  static func hpackLiteral(_ name: String, _ value: String) -> Data {
    var out = Data([0x00])
    out.append(hpackString(Array(name.utf8)))
    out.append(hpackString(Array(value.utf8)))
    return out
  }

  /// Encodes a literal header with incremental indexing (`0x40`) using raw value octets.
  static func hpackIncrementalRaw(name: String, rawValue: [UInt8]) -> Data {
    var out = Data([0x40])
    out.append(hpackString(Array(name.utf8)))
    out.append(hpackString(rawValue))
    return out
  }

  static func unaryOKFrames(streamID: UInt32,
                            payload: Data = Data("ok".utf8),
                            extraHeaders: [(String, String)] = []) -> Data {
    var hdr = Data([0x88]) // :status 200
    hdr.append(hpackLiteral("content-type", "application/grpc"))
    for (k, v) in extraHeaders {
      hdr.append(hpackLiteral(k, v))
    }
    var trailers = Data()
    trailers.append(hpackLiteral("grpc-status", "0"))

    var combined = Data()
    combined.append(frame(
      type: typeHeaders,
      flags: flagEndHeaders,
      streamID: streamID,
      payload: hdr
    ))
    combined.append(frame(
      type: typeData,
      flags: 0,
      streamID: streamID,
      payload: grpcFrame(payload)
    ))
    combined.append(frame(
      type: typeHeaders,
      flags: flagEndHeaders | flagEndStream,
      streamID: streamID,
      payload: trailers
    ))
    return combined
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
      throw NSError(
        domain: "RawH2Wire",
        code: Int(initRC),
        userInfo: [NSLocalizedDescriptionKey: "deflateInit2_ failed"]
      )
    }
    defer { deflateEnd(&z) }

    var out = Data()
    var chunk = [UInt8](repeating: 0, count: max(256, input.count + 64))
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
        if stepRC == Z_STREAM_END || stepRC != Z_OK {
          return stepRC
        }
      }
    }
    guard rc == Z_STREAM_END else {
      throw NSError(
        domain: "RawH2Wire",
        code: Int(rc),
        userInfo: [NSLocalizedDescriptionKey: "deflate failed"]
      )
    }
    return out
  }
}

// MARK: - Inline POSIX Raw TCP HTTP/2 Test Server

/// Socket handle passed to `InlineRawH2Server` connection handlers.
/// Only the connection handler's `defer` calls `close()`; `server.stop()` only calls
/// `shutdownSocket()` so file descriptors are never double-closed across threads.
// SAFETY: `fd` and `shutdownFlag` are guarded by `lock` (`NSLock`), and `writeAll` is serialized by `writeLock`.
private final class RawH2Socket: @unchecked Sendable {
  let connIndex: Int
  private let lock = NSLock()
  private let writeLock = NSLock()
  private var fd: Int32
  private var shutdownFlag: Bool = false
  private let isServerStopped: @Sendable () -> Bool

  init(connIndex: Int, fd: Int32, isServerStopped: @escaping @Sendable () -> Bool) {
    self.connIndex = connIndex
    self.fd = fd
    self.isServerStopped = isServerStopped
  }

  private func currentFD() -> Int32 {
    lock.lock()
    defer { lock.unlock() }
    return fd
  }

  private func isShutDown() -> Bool {
    lock.lock()
    let local = shutdownFlag
    lock.unlock()
    return local || isServerStopped()
  }

  func shutdownSocket() {
    lock.lock()
    shutdownFlag = true
    let cur = fd
    lock.unlock()
    if cur >= 0 {
      _ = Darwin.shutdown(cur, SHUT_RDWR)
    }
  }

  func close() {
    lock.lock()
    shutdownFlag = true
    let cur = fd
    fd = -1
    lock.unlock()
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

  func readExact(_ count: Int, timeoutSeconds: Double = 4.0) -> Data? {
    if count == 0 { return Data() }
    var out = Data(count: count)
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    var offset = 0
    while offset < count {
      if isShutDown() || Date() >= deadline { return nil }
      let cur = currentFD()
      guard cur >= 0 else { return nil }
      var pfd = pollfd(fd: cur, events: Int16(POLLIN), revents: 0)
      let pr = Darwin.poll(&pfd, 1, 50)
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

  /// Waits until EOF or peer disconnect on this socket (draining any incoming bytes).
  func waitForEOF(timeoutSeconds: Double = 2.0) -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    var scratch = [UInt8](repeating: 0, count: 1024)
    while Date() < deadline {
      if isShutDown() { return false }
      let cur = currentFD()
      guard cur >= 0 else { return true }
      var pfd = pollfd(fd: cur, events: Int16(POLLIN), revents: 0)
      let pr = Darwin.poll(&pfd, 1, 50)
      if pr == 0 { continue }
      if pr < 0 {
        if errno == EINTR { continue }
        return true
      }
      let n = Darwin.read(cur, &scratch, scratch.count)
      if n == 0 { return true }
      if n < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
        return true
      }
    }
    return false
  }

  func readClientPreface(timeoutSeconds: Double = 3.0) -> Bool {
    guard let data = readExact(24, timeoutSeconds: timeoutSeconds) else { return false }
    return data == RawH2Wire.clientPreface
  }

  func readFrame(timeoutSeconds: Double = 4.0) -> RawH2Frame? {
    guard let hdr = readExact(9, timeoutSeconds: timeoutSeconds) else { return nil }
    let length = (Int(hdr[0]) << 16) | (Int(hdr[1]) << 8) | Int(hdr[2])
    guard length <= 4 * 1024 * 1024 else { return nil }
    let type = hdr[3]
    let flags = hdr[4]
    let sid =
      ((UInt32(hdr[5]) << 24)
          | (UInt32(hdr[6]) << 16)
          | (UInt32(hdr[7]) << 8)
          | UInt32(hdr[8])) & 0x7FFF_FFFF
    guard let payload = readExact(length, timeoutSeconds: timeoutSeconds) else { return nil }
    return RawH2Frame(type: type, flags: flags, streamID: sid, payload: payload)
  }

  @discardableResult
  func sendFrame(type: UInt8, flags: UInt8, streamID: UInt32, payload: Data) -> Bool {
    writeAll(RawH2Wire.frame(type: type, flags: flags, streamID: streamID, payload: payload))
  }

  @discardableResult
  func sendSettings(_ entries: [(UInt16, UInt32)] = []) -> Bool {
    writeAll(RawH2Wire.settingsFrame(entries))
  }

  @discardableResult
  func sendSettingsAck() -> Bool {
    sendFrame(type: RawH2Wire.typeSettings, flags: RawH2Wire.flagAck, streamID: 0, payload: Data())
  }

  @discardableResult
  func sendPingAck(_ payload: Data) -> Bool {
    sendFrame(type: RawH2Wire.typePing, flags: RawH2Wire.flagAck, streamID: 0, payload: payload)
  }

  @discardableResult
  func sendUnaryOK(streamID: UInt32,
                   payload: Data = Data("ok".utf8),
                   extraHeaders: [(String, String)] = []) -> Bool {
    writeAll(RawH2Wire.unaryOKFrames(
      streamID: streamID,
      payload: payload,
      extraHeaders: extraHeaders
    ))
  }
}

/// Lightweight inline POSIX TCP server for deterministic microsecond-fast HTTP/2 wire tests.
// SAFETY: All mutable state (`stopped`, `acceptedCount`, `activeSockets`) is guarded by `lock`.
private final class InlineRawH2Server: @unchecked Sendable {
  let port: UInt16
  let isIPv6: Bool

  private let lock = NSLock()
  private var stopped = false
  private var listenFD: Int32
  private var _acceptedCount = 0
  private var _closedCount = 0
  private var activeSockets: [Int: RawH2Socket] = [:]
  private let acceptQueue = DispatchQueue(label: "audit.raw.h2.accept", qos: .userInitiated)
  private let connQueue = DispatchQueue(
    label: "audit.raw.h2.conn",
    qos: .userInitiated,
    attributes: .concurrent
  )
  private let group = DispatchGroup()

  var acceptedConnectionCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return _acceptedCount
  }

  var activeConnectionCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return activeSockets.count
  }

  var closedConnectionCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return _closedCount
  }

  init(ipv6: Bool = false,
       receiveBufferSize: Int32? = nil,
       handler: @escaping @Sendable (RawH2Socket) -> Void) throws {
    isIPv6 = ipv6
    let family: Int32 = ipv6 ? AF_INET6 : AF_INET
    let fd = Darwin.socket(family, SOCK_STREAM, 0)
    guard fd >= 0 else {
      throw NSError(
        domain: NSPOSIXErrorDomain,
        code: Int(errno),
        userInfo: [NSLocalizedDescriptionKey: "socket() failed"]
      )
    }

    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
    if ipv6 {
      setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size))
    }
    if var rcvBuf = receiveBufferSize {
      setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))
    }

    let boundPort: UInt16
    if ipv6 {
      var addr = sockaddr_in6()
      addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
      addr.sin6_family = sa_family_t(AF_INET6)
      addr.sin6_port = 0
      addr.sin6_addr = in6addr_loopback

      let bindOK = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
          Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
        }
      }
      guard bindOK == 0, Darwin.listen(fd, 64) == 0 else {
        let err = errno
        Darwin.close(fd)
        throw NSError(
          domain: NSPOSIXErrorDomain,
          code: Int(err),
          userInfo: [NSLocalizedDescriptionKey: "IPv6 bind/listen failed"]
        )
      }
      var bound = sockaddr_in6()
      var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
      let nameOK = withUnsafeMutablePointer(to: &bound) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
          Darwin.getsockname(fd, sa, &len)
        }
      }
      guard nameOK == 0 else {
        let err = errno
        Darwin.close(fd)
        throw NSError(
          domain: NSPOSIXErrorDomain,
          code: Int(err),
          userInfo: [NSLocalizedDescriptionKey: "IPv6 getsockname failed"]
        )
      }
      boundPort = UInt16(bigEndian: bound.sin6_port)
    } else {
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
        throw NSError(
          domain: NSPOSIXErrorDomain,
          code: Int(err),
          userInfo: [NSLocalizedDescriptionKey: "IPv4 bind/listen failed"]
        )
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
        throw NSError(
          domain: NSPOSIXErrorDomain,
          code: Int(err),
          userInfo: [NSLocalizedDescriptionKey: "IPv4 getsockname failed"]
        )
      }
      boundPort = UInt16(bigEndian: bound.sin_port)
    }

    listenFD = fd
    port = boundPort

    group.enter()
    acceptQueue.async { [weak self] in
      defer {
        if let self {
          self.lock.lock()
          let lfd = self.listenFD
          self.listenFD = -1
          self.lock.unlock()
          if lfd >= 0 {
            Darwin.close(lfd)
          }
          self.group.leave()
        }
      }
      while let self, !self.isStopped() {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let pr = Darwin.poll(&pfd, 1, 50)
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
        if var rcvBuf = receiveBufferSize {
          setsockopt(clientFD, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))
        }

        let connID: Int
        self.lock.lock()
        self._acceptedCount += 1
        connID = self._acceptedCount
        let sock = RawH2Socket(connIndex: connID, fd: clientFD) { [weak self] in
          self?.isStopped() ?? true
        }
        self.activeSockets[connID] = sock
        self.lock.unlock()

        self.group.enter()
        self.connQueue.async { [weak self] in
          defer {
            sock.close()
            if let self {
              self.lock.lock()
              self.activeSockets.removeValue(forKey: connID)
              self._closedCount += 1
              self.lock.unlock()
              self.group.leave()
            }
          }
          handler(sock)
        }
      }
    }
  }

  private func isStopped() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return stopped
  }

  func stop() {
    lock.lock()
    stopped = true
    let lfd = listenFD
    let socks = Array(activeSockets.values)
    lock.unlock()

    if lfd >= 0 {
      _ = Darwin.shutdown(lfd, SHUT_RDWR)
    }
    for s in socks {
      s.shutdownSocket()
    }
    _ = group.wait(timeout: .now() + 0.5)
  }
}

private func makeClosedLocalPort() throws -> UInt16 {
  let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
  guard fd >= 0 else {
    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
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
  guard bindOK == 0 else {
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
  Darwin.close(fd)
  guard nameOK == 0 else {
    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
  }
  return UInt16(bigEndian: bound.sin_port)
}

/// Reflects stored collection counts for draining connections without depending on private symbols.
private func reflectedDrainingConnectionCount(_ transport: NWConnectionHTTP2Transport) -> Int {
  let mirror = Mirror(reflecting: transport)
  for child in mirror.children {
    guard let label = child.label, label.lowercased().contains("draining") else { continue }
    let subMirror = Mirror(reflecting: child.value)
    if subMirror.displayStyle == .collection
      || subMirror.displayStyle == .set
      || subMirror.displayStyle == .dictionary {
      return subMirror.children.count
    }
  }
  return 0
}

/// Reflects whether `NWConnectionHTTP2Transport` has initialized a `ConnectivityMonitor`.
private func reflectedHasConnectivityMonitor(_ transport: NWConnectionHTTP2Transport) -> Bool {
  let mirror = Mirror(reflecting: transport)
  for child in mirror.children {
    if child.label == "connectivityMonitor" || child.value is ConnectivityMonitor {
      let subMirror = Mirror(reflecting: child.value)
      if subMirror.displayStyle == .optional {
        return !subMirror.children.isEmpty
      }
      return true
    }
  }
  return false
}

// MARK: - Transport Audit Regression Suite

/// Permanent audit regression suite covering `FirestoreTransport` findings (`P0-01` through
/// `P3-10`).
/// Every test asserts the expected fixed behavior so it fails red on unmodified HEAD `f0d36b867`
/// and passes green once the corresponding remediation lands.
final class TransportAuditTests: XCTestCase {
  // MARK: - P0-01: ensureConnection() single-flight coalescing & shutdown() race

  func testP0_01_concurrentEnsureConnectionCoalescesSingleTCPConnection() async throws {
    let server = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case RawH2Wire.typeSettings where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case RawH2Wire.typePing where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case RawH2Wire.typeHeaders:
          sock.sendUnaryOK(streamID: frame.streamID)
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

    let streamCount = 10
    try await withAuditTimeout(seconds: 3.0, description: "P0-01 concurrent openBidiStream storm") {
      try await withThrowingTaskGroup(of: Void.self) { group in
        for i in 0 ..< streamCount {
          group.addTask {
            let stream = try await transport.openBidiStream(
              path: "/test.Service/Stream\(i)",
              metadata: GRPCMetadata()
            )
            for await ev in stream.incoming {
              if case .closed = ev { break }
            }
          }
        }
        try await group.waitForAll()
      }
    }

    XCTAssertEqual(
      server.acceptedConnectionCount,
      1,
      "Concurrent ensureConnection() calls must coalesce onto a single TCP connection rather than orphaning sockets"
    )

    await transport.shutdown()
    let allClosed = await waitUntilAsync(timeoutSeconds: 1.5) {
      server.activeConnectionCount == 0
    }
    XCTAssertTrue(
      allClosed,
      "shutdown() must close every opened TCP connection; remaining active sockets: \(server.activeConnectionCount)"
    )
  }

  func testP0_01_shutdownRejectsNewConnectionsAndClosesInFlightConnect() async throws {
    let server = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case RawH2Wire.typeSettings where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case RawH2Wire.typePing where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case RawH2Wire.typeHeaders:
          sock.sendUnaryOK(streamID: frame.streamID)
        default:
          break
        }
      }
    }
    defer { server.stop() }

    // 1. Calling ensureConnection() after shutdown() must fail immediately without dialing.
    let shutTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: server.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    await shutTransport.shutdown()

    do {
      _ = try await withAuditTimeout(seconds: 2.0, description: "P0-01 ping after shutdown") {
        try await shutTransport.ping(timeoutSeconds: 1.0)
      }
      XCTFail("ping() after shutdown() must throw TransportError.connectionClosed")
    } catch let err as TransportError {
      guard case .connectionClosed = err else {
        XCTFail("Expected TransportError.connectionClosed after shutdown(), got \(err)")
        return
      }
    } catch {
      XCTFail("Expected TransportError.connectionClosed after shutdown(), got \(error)")
    }
    XCTAssertEqual(server.acceptedConnectionCount, 0, "Transport must not dial after shutdown()")

    // 2. Racing shutdown() concurrently with in-flight connect() must not leave any live socket
    // behind.
    for _ in 0 ..< 5 {
      let racingTransport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: "127.0.0.1",
          port: server.port,
          useTLS: false,
          keepaliveIntervalSeconds: nil,
          enablePathMonitor: false
        )
      )
      try await withAuditTimeout(
        seconds: 2.0,
        description: "P0-01 concurrent connect and shutdown race"
      ) {
        async let openResult: Void = {
          _ = try? await racingTransport.openBidiStream(
            path: "/test/Race",
            metadata: GRPCMetadata()
          )
        }()
        async let shutdownResult: Void = {
          await racingTransport.shutdown()
        }()
        _ = await (openResult, shutdownResult)
      }
      let zeroActive = await waitUntilAsync(timeoutSeconds: 1.0) {
        server.activeConnectionCount == 0
      }
      XCTAssertTrue(
        zeroActive,
        "shutdown() racing with connect() must not leave a zombie activeConnection open"
      )
    }
  }

  // MARK: - P0-02: Outbound HEADERS+CONTINUATION contiguity & per-stream DATA/halfClose serialization

  func testP0_02_oversizedOutboundHeadersDoNotInterleaveBetweenHeadersAndContinuation() async throws {
    let violations = AuditBox<[String]>([])
    let observedContinuations = AuditBox<Int>(0)
    let completedHeaderBlocks = AuditBox<Int>(0)

    let server = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings([(0x5, 16384)])
      var openHeaderStream: UInt32?

      while let frame = sock.readFrame() {
        if let expectedSID = openHeaderStream {
          if frame.type != RawH2Wire.typeContinuation || frame.streamID != expectedSID {
            violations.withLock {
              $0.append(
                "Interleaved frame type=\(frame.type) stream=\(frame.streamID) while header block open for stream \(expectedSID)"
              )
            }
          }
        }

        switch frame.type {
        case RawH2Wire.typeSettings where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case RawH2Wire.typePing where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case RawH2Wire.typeHeaders:
          if (frame.flags & RawH2Wire.flagEndHeaders) == 0 {
            openHeaderStream = frame.streamID
            // Send a PING while the client is mid-header-block to exercise actor reentrancy.
            sock.sendFrame(
              type: RawH2Wire.typePing,
              flags: 0,
              streamID: 0,
              payload: Data("PINGTEST".utf8)
            )
          } else {
            completedHeaderBlocks.withLock { $0 += 1 }
            sock.sendUnaryOK(streamID: frame.streamID)
          }
        case RawH2Wire.typeContinuation:
          observedContinuations.withLock { $0 += 1 }
          if (frame.flags & RawH2Wire.flagEndHeaders) != 0 {
            openHeaderStream = nil
            completedHeaderBlocks.withLock { $0 += 1 }
            sock.sendUnaryOK(streamID: frame.streamID)
          }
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

    // Establish one warm connection first so all concurrent streams share the same HTTP2Connection.
    _ = try await withAuditTimeout(seconds: 2.0, description: "P0-02 warm ping") {
      try await transport.ping(timeoutSeconds: 1.5)
    }

    // Build ~64 KiB of valid lowercase ASCII metadata so each stream requires HEADERS + 3
    // CONTINUATIONs.
    var mutableLargeMetadata = GRPCMetadata()
    let bigVal = String(repeating: "a", count: 8192)
    for i in 0 ..< 8 {
      mutableLargeMetadata.append(name: "x-pad-\(i)", value: bigVal)
    }
    let largeMetadata = mutableLargeMetadata

    try await withAuditTimeout(
      seconds: 3.0,
      description: "P0-02 concurrent oversized HEADERS+CONTINUATION"
    ) {
      try await withThrowingTaskGroup(of: Void.self) { group in
        for i in 0 ..< 6 {
          let md = largeMetadata
          group.addTask {
            let stream = try await transport.openBidiStream(
              path: "/test.Service/BigHdr\(i)",
              metadata: md
            )
            for await ev in stream.incoming {
              if case .closed = ev { break }
            }
          }
        }
        try await group.waitForAll()
      }
    }

    XCTAssertGreaterThan(
      observedContinuations.get(),
      0,
      "Expected oversized headers to emit CONTINUATION frames"
    )
    XCTAssertEqual(
      violations.get(),
      [],
      "Outbound HEADERS+CONTINUATION sequence must be contiguous on the wire per RFC 9113 §6.2/§6.10"
    )
  }

  func testP0_02_concurrentSendAndHalfCloseSerializePerStreamFraming() async throws {
    // Subcase A: Concurrent 40 KiB send() calls on one stream must not interleave gRPC payload
    // chunks.
    let stream1Data = AuditBox<Data>(Data())
    let stream1Ended = AuditBox<Bool>(false)
    let dataAfterEndStream = AuditBox<Int>(0)
    let endStreamFrameCount = AuditBox<Int>(0)

    let server = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings([(0x4, 16384), (0x5, 16384)])
      var sawEndStreamForSID: Set<UInt32> = []

      while let frame = sock.readFrame() {
        switch frame.type {
        case RawH2Wire.typeSettings where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case RawH2Wire.typePing where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case RawH2Wire.typeHeaders:
          if (frame.flags & RawH2Wire.flagEndStream) != 0 {
            sawEndStreamForSID.insert(frame.streamID)
          }
        case RawH2Wire.typeData:
          if sawEndStreamForSID.contains(frame.streamID) {
            dataAfterEndStream.withLock { $0 += 1 }
          }
          if frame.streamID == 1 {
            stream1Data.withLock { $0.append(frame.payload) }
          }
          if !frame.payload.isEmpty {
            // Drip flow-control updates slowly so concurrent sends suspend on windowWaiters.
            Thread.sleep(forTimeInterval: 0.005)
            let inc = UInt32(frame.payload.count)
            sock.writeAll(RawH2Wire.windowUpdateFrame(streamID: 0, increment: inc))
            sock.writeAll(RawH2Wire.windowUpdateFrame(streamID: frame.streamID, increment: inc))
          }
          if (frame.flags & RawH2Wire.flagEndStream) != 0 {
            sawEndStreamForSID.insert(frame.streamID)
            if frame.streamID == 3 {
              endStreamFrameCount.withLock { $0 += 1 }
            }
            if frame.streamID == 1 {
              stream1Ended.set(true)
              sock.sendUnaryOK(streamID: 1)
            }
          }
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

    let bidi1 = try await withAuditTimeout(seconds: 2.0, description: "P0-02 open bidi stream 1") {
      try await transport.openBidiStream(path: "/test.Service/Bidi", metadata: GRPCMetadata())
    }
    let msgA = Data(repeating: 0x41, count: 40 * 1024)
    let msgB = Data(repeating: 0x42, count: 40 * 1024)

    try await withAuditTimeout(seconds: 3.0, description: "P0-02 concurrent sends on stream 1") {
      async let sendA: Void = bidi1.send(msgA)
      async let sendB: Void = bidi1.send(msgB)
      _ = try await (sendA, sendB)
      await bidi1.halfClose()
    }

    let gotEnd1 = await waitUntilAsync(timeoutSeconds: 2.0) { stream1Ended.get() }
    XCTAssertTrue(gotEnd1, "Server must observe END_STREAM on stream 1")

    var decoderBuf = GRPCFrameBuffer()
    decoderBuf.append(stream1Data.get())
    var decodedMessages: [Data] = []
    do {
      while let msg = try decoderBuf.decodeNext(maxMessageBytes: 1024 * 1024) {
        decodedMessages.append(msg.payload)
      }
    } catch {
      XCTFail("Concurrent sends on stream 1 interleaved bytes and corrupted gRPC framing: \(error)")
    }
    XCTAssertEqual(decodedMessages.count, 2, "Expected 2 intact gRPC messages on stream 1")
    XCTAssertEqual(
      Set(decodedMessages),
      Set([msgA, msgB]),
      "Decoded messages must remain intact without chunk interleaving"
    )

    // Subcase B: Concurrent send() + halfClose() and post-halfClose() send() must not emit DATA
    // after END_STREAM.
    let bidi2 = try await withAuditTimeout(seconds: 2.0, description: "P0-02 open bidi stream 3") {
      try await transport.openBidiStream(
        path: "/test.Service/BidiHalfClose",
        metadata: GRPCMetadata()
      )
    }
    let msgC = Data(repeating: 0x43, count: 40 * 1024)
    try await withAuditTimeout(seconds: 3.0, description: "P0-02 concurrent send and halfClose") {
      async let sendTask: Void = {
        try? await bidi2.send(msgC)
      }()
      async let halfCloseTask: Void = {
        try? await Task.sleep(nanoseconds: 5_000_000)
        await bidi2.halfClose()
        await bidi2.halfClose()
      }()
      _ = await (sendTask, halfCloseTask)
    }

    var postHalfCloseThrew = false
    do {
      try await bidi2.send(Data("illegal-after-half-close".utf8))
    } catch {
      postHalfCloseThrew = true
    }
    XCTAssertTrue(
      postHalfCloseThrew,
      "send() after halfClose() must throw rather than emitting DATA after END_STREAM"
    )

    // Flush with a PING so any illegal wire frames have arrived at the server before asserting.
    _ = try? await transport.ping(timeoutSeconds: 1.0)
    XCTAssertEqual(
      dataAfterEndStream.get(),
      0,
      "No DATA frame may be transmitted after END_STREAM on a half-closed stream"
    )
    XCTAssertLessThanOrEqual(
      endStreamFrameCount.get(),
      1,
      "Repeated halfClose() calls must emit END_STREAM at most once"
    )
  }

  // MARK: - P0-03: windowWaiters wakeup & GRPCStatus preservation on early close / cancel

  func testP0_03_stalledUploadWakesOnEarlyServerRejectionAndPreservesGRPCStatus() async throws {
    let server = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      // Advertise default 65,535 window and intentionally never send WINDOW_UPDATE.
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case RawH2Wire.typeSettings where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case RawH2Wire.typePing where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case RawH2Wire.typeHeaders:
          if frame.streamID == 1 {
            // Immediately reject stream 1 with PERMISSION_DENIED trailers-only while client stalls
            // on >64 KiB upload.
            var hdr = Data([0x88])
            hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
            hdr.append(RawH2Wire.hpackLiteral("grpc-status", "7"))
            hdr.append(RawH2Wire.hpackLiteral("grpc-message", "Denied%20early"))
            sock.sendFrame(
              type: RawH2Wire.typeHeaders,
              flags: RawH2Wire.flagEndHeaders | RawH2Wire.flagEndStream,
              streamID: 1,
              payload: hdr
            )
          }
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

    // Part A: unaryCall uploading 128 KiB (>64 KiB initial window) must wake and return
    // PERMISSION_DENIED.
    let bigRequest = Data(repeating: 0xAA, count: 128 * 1024)
    do {
      _ = try await withAuditTimeout(
        seconds: 2.0,
        description: "P0-03 stalled >64 KiB unary upload must wake on early server rejection"
      ) {
        try await transport.unaryCall(
          path: "/google.firestore.v1.Firestore/Commit",
          request: bigRequest,
          metadata: GRPCMetadata()
        )
      }
      XCTFail("Expected early PERMISSION_DENIED rejection to fail unaryCall")
    } catch let status as GRPCStatus {
      XCTAssertEqual(
        status.code,
        .permissionDenied,
        "Authoritative early GRPCStatus must be preserved"
      )
      XCTAssertEqual(status.message, "Denied early")
    } catch {
      XCTFail("Expected GRPCStatus(.permissionDenied), got \(error)")
    }

    // Part B: local cancel() while bidi.send(>64 KiB) is parked in windowWaiters must wake send()
    // cleanly.
    let bidi = try await withAuditTimeout(seconds: 2.0, description: "P0-03 open bidi stream") {
      try await transport.openBidiStream(
        path: "/test.Service/StalledSend",
        metadata: GRPCMetadata()
      )
    }
    let sendTask = Task {
      try await bidi.send(Data(repeating: 0xBB, count: 128 * 1024))
    }
    try await Task.sleep(nanoseconds: 100_000_000)
    await bidi.cancel()

    let wokeWithError = try await withAuditTimeout(
      seconds: 2.0,
      description: "P0-03 cancel() must wake send() parked in windowWaiters"
    ) {
      do {
        try await sendTask.value
        return false
      } catch {
        return true
      }
    }
    XCTAssertTrue(wokeWithError, "Stalled send() must fail promptly once stream is cancelled")
  }

  // MARK: - P0-04: Inbound MAX_FRAME_SIZE, server preface, pendingHeaders interleaving & CONTINUATION flood

  func testP0_04_rejectsOversizedInboundFrameExceedingMaxFrameSize() async throws {
    let server = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case RawH2Wire.typeSettings where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case RawH2Wire.typeHeaders:
          var hdr = Data([0x88])
          hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: RawH2Wire.flagEndHeaders,
            streamID: frame.streamID,
            payload: hdr
          )
          // 16,385 bytes exceeds the client's advertised SETTINGS_MAX_FRAME_SIZE (16,384).
          let oversizedGRPC = RawH2Wire.grpcFrame(Data(repeating: 0x5A, count: 16380))
          sock.sendFrame(
            type: RawH2Wire.typeData,
            flags: 0,
            streamID: frame.streamID,
            payload: oversizedGRPC
          )
          let trailers = RawH2Wire.hpackLiteral("grpc-status", "0")
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: RawH2Wire.flagEndHeaders | RawH2Wire.flagEndStream,
            streamID: frame.streamID,
            payload: trailers
          )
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
      _ = try await withAuditTimeout(seconds: 2.0, description: "P0-04 oversized inbound frame") {
        try await transport.unaryCall(
          path: "/test/Oversized",
          request: Data(),
          metadata: GRPCMetadata()
        )
      }
      XCTFail("Client must reject inbound frames exceeding advertised MAX_FRAME_SIZE (16,384)")
    } catch is AuditTimeoutError {
      XCTFail("Client timed out instead of rejecting oversized inbound frame")
    } catch {
      // Expected FRAME_SIZE_ERROR connection teardown.
    }
  }

  func testP0_04_rejectsNonSettingsServerPrefaceAndHTTP1Peer() async throws {
    // Subcase 1: HTTP/1.1 peer sending plain HTTP response without closing socket must fail
    // promptly.
    let h1Server = try InlineRawH2Server { sock in
      _ = sock.writeAll(Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8))
      _ = sock.waitForEOF(timeoutSeconds: 3.0)
    }
    defer { h1Server.stop() }

    let h1Transport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: h1Server.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await h1Transport.shutdown() } }

    do {
      _ = try await withAuditTimeout(
        seconds: 2.0,
        description: "P0-04 HTTP/1.1 peer must fail promptly"
      ) {
        try await h1Transport.unaryCall(path: "/test/H1", request: Data(), metadata: GRPCMetadata())
      }
      XCTFail("Plain HTTP/1.1 server response must be rejected as missing HTTP/2 server preface")
    } catch let timeout as AuditTimeoutError {
      XCTFail("Client hung on HTTP/1.1 response instead of rejecting invalid preface: \(timeout)")
    } catch {
      // Expected protocol failure.
    }

    // Subcase 2: Valid 8-byte PING frame sent BEFORE initial server SETTINGS must be rejected (RFC
    // 9113 §3.4).
    let pingFirstServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendFrame(
        type: RawH2Wire.typePing,
        flags: 0,
        streamID: 0,
        payload: Data("PREFERR1".utf8)
      )
      sock.sendSettings()
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == RawH2Wire.typeHeaders {
          sock.sendUnaryOK(streamID: frame.streamID)
          return
        }
      }
    }
    defer { pingFirstServer.stop() }

    let pingFirstTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: pingFirstServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await pingFirstTransport.shutdown() } }

    do {
      _ = try await withAuditTimeout(seconds: 2.0, description: "P0-04 non-SETTINGS first frame") {
        try await pingFirstTransport.unaryCall(
          path: "/test/PingFirst",
          request: Data(),
          metadata: GRPCMetadata()
        )
      }
      XCTFail(
        "Server sending PING before initial SETTINGS frame must be rejected per RFC 9113 §3.4"
      )
    } catch is AuditTimeoutError {
      XCTFail("Client timed out instead of rejecting non-SETTINGS first frame")
    } catch {
      // Expected protocol violation.
    }
  }

  func testP0_04_rejectsInterleavedFrameDuringPendingHeaders() async throws {
    let cases: [(name: String, interleavedFrame: Data)] = [
      (
        "PING_between_HEADERS_and_CONTINUATION",
        RawH2Wire.frame(
          type: RawH2Wire.typePing,
          flags: 0,
          streamID: 0,
          payload: Data("INTRLEAV".utf8)
        )
      ),
      (
        "unknown_extension_frame_between_HEADERS_and_CONTINUATION",
        RawH2Wire.frame(type: 0xFF, flags: 0, streamID: 0, payload: Data([1, 2, 3, 4]))
      ),
    ]

    for (name, badFrame) in cases {
      let server = try InlineRawH2Server { sock in
        guard sock.readClientPreface() else { return }
        sock.sendSettings()
        while let frame = sock.readFrame() {
          if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
            sock.sendSettingsAck()
          } else if frame.type == RawH2Wire.typeHeaders {
            // Send HEADERS without END_HEADERS, interleave illegal frame, then finish CONTINUATION
            // + DATA + trailers.
            sock.sendFrame(
              type: RawH2Wire.typeHeaders,
              flags: 0,
              streamID: frame.streamID,
              payload: Data([0x88])
            )
            sock.writeAll(badFrame)
            let contPayload = RawH2Wire.hpackLiteral("content-type", "application/grpc")
            sock.sendFrame(
              type: RawH2Wire.typeContinuation,
              flags: RawH2Wire.flagEndHeaders,
              streamID: frame.streamID,
              payload: contPayload
            )
            sock.sendFrame(
              type: RawH2Wire.typeData,
              flags: 0,
              streamID: frame.streamID,
              payload: RawH2Wire.grpcFrame(Data("ok".utf8))
            )
            sock.sendFrame(
              type: RawH2Wire.typeHeaders,
              flags: RawH2Wire.flagEndHeaders | RawH2Wire.flagEndStream,
              streamID: frame.streamID,
              payload: RawH2Wire.hpackLiteral("grpc-status", "0")
            )
            return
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
        _ = try await withAuditTimeout(seconds: 2.0, description: "P0-04 \(name)") {
          try await transport.unaryCall(
            path: "/test/\(name)",
            request: Data(),
            metadata: GRPCMetadata()
          )
        }
        XCTFail(
          "Case '\(name)' must fail connection instead of accepting interleaved frame during pendingHeaders"
        )
      } catch is AuditTimeoutError {
        XCTFail("Case '\(name)' timed out instead of rejecting interleaved frame")
      } catch {
        // Expected protocol violation.
      }
    }
  }

  func testP0_04_enforcesContinuationFloodCapWithoutWaitingForEndHeaders() async throws {
    // Subcase 1: CVE-2024-27304 zero-byte CONTINUATION flood without END_HEADERS.
    let zeroFloodServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == RawH2Wire.typeHeaders {
          var flood = RawH2Wire.frame(
            type: RawH2Wire.typeHeaders,
            flags: 0,
            streamID: frame.streamID,
            payload: Data([0x88])
          )
          for _ in 0 ..< 200 {
            flood.append(RawH2Wire.frame(
              type: RawH2Wire.typeContinuation,
              flags: 0,
              streamID: frame.streamID,
              payload: Data()
            ))
          }
          sock.writeAll(flood)
          _ = sock.waitForEOF(timeoutSeconds: 3.0)
          return
        }
      }
    }
    defer { zeroFloodServer.stop() }

    let zeroFloodTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: zeroFloodServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await zeroFloodTransport.shutdown() } }

    do {
      _ = try await withAuditTimeout(
        seconds: 2.0,
        description: "P0-04 200-frame zero-byte CONTINUATION flood must abort without END_HEADERS"
      ) {
        try await zeroFloodTransport.unaryCall(
          path: "/test/Flood",
          request: Data(),
          metadata: GRPCMetadata()
        )
      }
      XCTFail("200-frame zero-byte CONTINUATION flood must fail immediately")
    } catch let timeout as AuditTimeoutError {
      XCTFail("Client hung waiting for END_HEADERS during CONTINUATION flood: \(timeout)")
    } catch {
      // Expected immediate flood abort.
    }

    // Subcase 2: Header payload exceeding maxHeaderListBytes + 131_072 without END_HEADERS must
    // abort immediately.
    let byteFloodServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == RawH2Wire.typeHeaders {
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: 0,
            streamID: frame.streamID,
            payload: Data([0x88])
          )
          let chunk = Data(repeating: 0x41, count: 16384)
          for _ in 0 ..< 16 {
            if !sock.sendFrame(
              type: RawH2Wire.typeContinuation,
              flags: 0,
              streamID: frame.streamID,
              payload: chunk
            ) {
              return
            }
          }
          _ = sock.waitForEOF(timeoutSeconds: 3.0)
          return
        }
      }
    }
    defer { byteFloodServer.stop() }

    let byteFloodTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: byteFloodServer.port,
        useTLS: false,
        maxHeaderListBytes: 4096,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await byteFloodTransport.shutdown() } }

    do {
      _ = try await withAuditTimeout(
        seconds: 2.0,
        description: "P0-04 exceededCap CONTINUATION must abort without waiting for END_HEADERS"
      ) {
        try await byteFloodTransport.unaryCall(
          path: "/test/ByteFlood",
          request: Data(),
          metadata: GRPCMetadata()
        )
      }
      XCTFail("Oversized CONTINUATION block without END_HEADERS must abort immediately")
    } catch let timeout as AuditTimeoutError {
      XCTFail(
        "Client hung waiting for END_HEADERS after exceeding maxHeaderListBytes cap: \(timeout)"
      )
    } catch {
      // Expected immediate abort.
    }
  }

  // MARK: - P1-01: ConnectivityMonitor FIFO delivery, stop suppression & deinit cleanup

  func testP1_01_connectivityMonitorFIFOOrderingAndDeinitHygiene() async throws {
    let delivered = AuditBox<[NetworkTransition]>([])
    let (firstStartedStream, firstStartedCont) = AsyncStream<Void>.makeStream()
    let (allowFirstStream, allowFirstCont) = AsyncStream<Void>.makeStream()

    let monitor = ConnectivityMonitor(label: "audit.p1_01.connectivity")
    await monitor.startForTesting { transition in
      let isFirst = delivered.withLock { list in
        list.isEmpty
      }
      if isFirst {
        firstStartedCont.yield(())
        firstStartedCont.finish()
        for await _ in allowFirstStream {
          break
        }
      }
      delivered.withLock { $0.append(transition) }
    }

    // Seed baseline Wi-Fi snapshot (no transition emitted), then enqueue three distinct transitions
    // while the first callback is stalled to verify strict FIFO delivery rather than unordered
    // Tasks.
    await monitor.yieldSnapshotForTesting(.init(isSatisfied: true, interfaceRawSet: [1]))
    await monitor.yieldSnapshotForTesting(.init(isSatisfied: false, interfaceRawSet: []))
    try await withAuditTimeout(
      seconds: 2.0,
      description: "P1-01 first transition entered callback"
    ) {
      for await _ in firstStartedStream {
        break
      }
    }
    await monitor.yieldSnapshotForTesting(.init(isSatisfied: true, interfaceRawSet: [2]))
    await monitor.yieldSnapshotForTesting(.init(isSatisfied: true, interfaceRawSet: [1]))

    // Give any buggy unordered Task a chance to overtake the stalled first transition.
    try await Task.sleep(nanoseconds: 50_000_000)
    XCTAssertEqual(
      delivered.get(),
      [],
      "Subsequent reachability transitions must wait behind an in-flight callback (strict FIFO)"
    )

    allowFirstCont.yield(())
    allowFirstCont.finish()
    let deadline = Date().addingTimeInterval(2.0)
    while delivered.get().count < 3 && Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(
      delivered.get(),
      [
        NetworkTransition(isReachable: false, interfaceChanged: false),
        NetworkTransition(isReachable: true, interfaceChanged: false),
        NetworkTransition(isReachable: true, interfaceChanged: true),
      ],
      "ConnectivityMonitor must deliver transitions in exact FIFO order with accurate interfaceChanged flags"
    )

    // Verify stop() suppresses subsequent synthetic snapshots.
    await monitor.stop()
    await monitor.yieldSnapshotForTesting(.init(isSatisfied: false, interfaceRawSet: []))
    try await Task.sleep(nanoseconds: 50_000_000)
    XCTAssertEqual(
      delivered.get().count,
      3,
      "stop() must suppress all subsequent transition callbacks"
    )

    // Verify dropping a running ConnectivityMonitor without calling stop() does not leak via a
    // retain cycle in consumerTask (weak reference must deallocate cleanly via deinit).
    weak var weakMonitor: ConnectivityMonitor?
    do {
      let ephemeralMonitor = ConnectivityMonitor(label: "audit.p1_01.deinit")
      weakMonitor = ephemeralMonitor
      await ephemeralMonitor.startForTesting { _ in }
      await ephemeralMonitor.yieldSnapshotForTesting(.init(isSatisfied: true, interfaceRawSet: [1]))
    }
    let deinitDeadline = Date().addingTimeInterval(2.0)
    while weakMonitor != nil && Date() < deinitDeadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertNil(
      weakMonitor,
      "ConnectivityMonitor must deallocate cleanly via deinit without leaking its consumer task"
    )
  }

  // MARK: - P1-02: Single-stream gRPC framing error isolation & RST_STREAM on local gzip failure

  func testP1_02_singleStreamGRPCFramingErrorIsolatesMultiplexedStreamsAndSendsRstStream() async throws {
    // Subcase 1 & 2: messageTooLarge and invalid compression flag on stream 1 must not kill stream
    // 3.
    let faultCases: [(label: String, badData: Data, expectedCode: GRPCStatusCode)] = [
      (
        "messageTooLarge",
        RawH2Wire.grpcFrame(Data(repeating: 0x41, count: 4096)),
        .resourceExhausted
      ),
      (
        "invalidCompressionFlag",
        Data([0x02, 0x00, 0x00, 0x00, 0x04, 0x01, 0x02, 0x03, 0x04]),
        .internal
      ),
    ]

    for (label, badData, expectedCode) in faultCases {
      let rstFrames = AuditBox<[(sid: UInt32, code: UInt32)]>([])
      let server = try InlineRawH2Server { sock in
        guard sock.readClientPreface() else { return }
        sock.sendSettings()
        var openStreams: [UInt32] = []

        while let frame = sock.readFrame() {
          switch frame.type {
          case RawH2Wire.typeSettings where (frame.flags & RawH2Wire.flagAck) == 0:
            sock.sendSettingsAck()
          case RawH2Wire.typePing where (frame.flags & RawH2Wire.flagAck) == 0:
            sock.sendPingAck(frame.payload)
          case RawH2Wire.typeRstStream where frame.payload.count == 4:
            let errCode =
              (UInt32(frame.payload[0]) << 24)
                | (UInt32(frame.payload[1]) << 16)
                | (UInt32(frame.payload[2]) << 8)
                | UInt32(frame.payload[3])
            rstFrames.withLock { $0.append((frame.streamID, errCode)) }
          case RawH2Wire.typeHeaders:
            openStreams.append(frame.streamID)
            var hdr = Data([0x88])
            hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
            sock.sendFrame(
              type: RawH2Wire.typeHeaders,
              flags: RawH2Wire.flagEndHeaders,
              streamID: frame.streamID,
              payload: hdr
            )
            if openStreams.count == 2 {
              let sid1 = openStreams[0]
              let sid2 = openStreams[1]
              // Inject framing error on sid1 without END_STREAM.
              sock.sendFrame(type: RawH2Wire.typeData, flags: 0, streamID: sid1, payload: badData)
              Thread.sleep(forTimeInterval: 0.06)
              // Complete healthy multiplexed stream sid2 with a valid message and OK status.
              sock.sendFrame(
                type: RawH2Wire.typeData,
                flags: 0,
                streamID: sid2,
                payload: RawH2Wire.grpcFrame(Data("stream2-alive".utf8))
              )
              sock.sendFrame(
                type: RawH2Wire.typeHeaders,
                flags: RawH2Wire.flagEndHeaders | RawH2Wire.flagEndStream,
                streamID: sid2,
                payload: RawH2Wire.hpackLiteral("grpc-status", "0")
              )
            }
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
          maxInboundMessageBytes: 1024,
          keepaliveIntervalSeconds: nil,
          enablePathMonitor: false
        )
      )
      defer { Task { await transport.shutdown() } }

      _ = try await transport.ping(timeoutSeconds: 1.5)
      let s1 = try await transport.openBidiStream(
        path: "/test/\(label)-1",
        metadata: GRPCMetadata()
      )
      let s2 = try await transport.openBidiStream(
        path: "/test/\(label)-2",
        metadata: GRPCMetadata()
      )

      let (status1, msg2, status2) = try await withAuditTimeout(
        seconds: 2.5,
        description: "P1-02 \(label)"
      ) {
        async let r1: GRPCStatus? = {
          var st: GRPCStatus?
          for await ev in s1.incoming {
            if case let .closed(s) = ev { st = s }
          }
          return st
        }()
        async let r2: (Data?, GRPCStatus?) = {
          var msg: Data?
          var st: GRPCStatus?
          for await ev in s2.incoming {
            if case let .message(d) = ev { msg = d }
            if case let .closed(s) = ev { st = s }
          }
          return (msg, st)
        }()
        let (st1, res2) = await (r1, r2)
        return (st1, res2.0, res2.1)
      }

      XCTAssertEqual(
        status1?.code,
        expectedCode,
        "Stream 1 (\(label)) must fail with \(expectedCode), got \(String(describing: status1))"
      )
      XCTAssertEqual(
        msg2,
        Data("stream2-alive".utf8),
        "Unrelated multiplexed stream 3 must still receive its message on \(label)"
      )
      XCTAssertEqual(
        status2?.code,
        .ok,
        "Unrelated multiplexed stream 3 must not be torn down by stream 1's \(label)"
      )

      let sawRst = await waitUntilAsync(timeoutSeconds: 1.0) {
        rstFrames.get().contains(where: { $0.sid == 1 && $0.code == 0x8 })
      }
      XCTAssertTrue(
        sawRst,
        "Local decode failure (\(label)) without END_STREAM must send RST_STREAM(CANCEL) for stream 1"
      )
    }

    // Subcase 3: Local gzip decompression failure without END_STREAM must send RST_STREAM(CANCEL)
    // on the wire.
    let gzipRstFrames = AuditBox<[(sid: UInt32, code: UInt32)]>([])
    let gzipServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case RawH2Wire.typeSettings where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case RawH2Wire.typeRstStream where frame.payload.count == 4:
          let errCode =
            (UInt32(frame.payload[0]) << 24)
              | (UInt32(frame.payload[1]) << 16)
              | (UInt32(frame.payload[2]) << 8)
              | UInt32(frame.payload[3])
          gzipRstFrames.withLock { $0.append((frame.streamID, errCode)) }
        case RawH2Wire.typeHeaders:
          var hdr = Data([0x88])
          hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
          hdr.append(RawH2Wire.hpackLiteral("grpc-encoding", "gzip"))
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: RawH2Wire.flagEndHeaders,
            streamID: frame.streamID,
            payload: hdr
          )
          // Corrupt gzip bytes without END_STREAM.
          let badGzip = RawH2Wire.grpcFrame(Data([0x1F, 0x8B, 0xFF, 0xFF]), compressed: true)
          sock.sendFrame(
            type: RawH2Wire.typeData,
            flags: 0,
            streamID: frame.streamID,
            payload: badGzip
          )
        default:
          break
        }
      }
    }
    defer { gzipServer.stop() }

    let gzipTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: gzipServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await gzipTransport.shutdown() } }

    let gzStream = try await gzipTransport.openServerStream(
      path: "/test/BadGzip",
      request: Data(),
      metadata: GRPCMetadata()
    )
    let gzStatus = try await withAuditTimeout(
      seconds: 2.0,
      description: "P1-02 corrupt gzip stream status"
    ) {
      var st: GRPCStatus?
      for await ev in gzStream.incoming {
        if case let .closed(s) = ev { st = s }
      }
      return st
    }
    XCTAssertEqual(gzStatus?.code, .internal)

    let sawGzipRst = await waitUntilAsync(timeoutSeconds: 1.0) {
      gzipRstFrames.get().contains(where: { $0.sid == 1 && $0.code == 0x8 })
    }
    XCTAssertTrue(
      sawGzipRst,
      "Local gzip decompression failure without END_STREAM must transmit RST_STREAM(CANCEL) on the wire"
    )
  }

  // MARK: - P1-03: Truncated inbound gRPC message with END_STREAM + grpc-status: 0

  func testP1_03_truncatedGRPCMessageOnEndStreamYieldsInternalError() async throws {
    let cases: [(name: String, truncatedBytes: Data)] = [
      ("partial_body_3_of_10", Data([0x00, 0x00, 0x00, 0x00, 0x0A, 0x41, 0x42, 0x43])),
      ("partial_5byte_header", Data([0x00, 0x00, 0x00])),
    ]

    for (name, truncatedBytes) in cases {
      let server = try InlineRawH2Server { sock in
        guard sock.readClientPreface() else { return }
        sock.sendSettings()
        while let frame = sock.readFrame() {
          if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
            sock.sendSettingsAck()
          } else if frame.type == RawH2Wire.typeHeaders {
            var hdr = Data([0x88])
            hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
            sock.sendFrame(
              type: RawH2Wire.typeHeaders,
              flags: RawH2Wire.flagEndHeaders,
              streamID: frame.streamID,
              payload: hdr
            )
            sock.sendFrame(
              type: RawH2Wire.typeData,
              flags: 0,
              streamID: frame.streamID,
              payload: truncatedBytes
            )
            sock.sendFrame(
              type: RawH2Wire.typeHeaders,
              flags: RawH2Wire.flagEndHeaders | RawH2Wire.flagEndStream,
              streamID: frame.streamID,
              payload: RawH2Wire.hpackLiteral("grpc-status", "0")
            )
            return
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
        path: "/test/\(name)",
        request: Data(),
        metadata: GRPCMetadata()
      )
      let finalStatus = try await withAuditTimeout(seconds: 2.0, description: "P1-03 \(name)") {
        var st: GRPCStatus?
        for await ev in stream.incoming {
          if case let .closed(s) = ev { st = s }
        }
        return st
      }
      XCTAssertEqual(
        finalStatus?.code,
        .internal,
        "Truncated gRPC payload (\(name)) followed by END_STREAM + grpc-status: 0 must yield .internal, got \(String(describing: finalStatus))"
      )
    }
  }

  // MARK: - P1-04: SETTINGS & WINDOW_UPDATE RFC 9113 bounds

  func testP1_04_rejectsInvalidSettingsAndWindowUpdateBounds() async throws {
    let invalidFrames: [(name: String, makeBadFrame: @Sendable (UInt32) -> Data)] = [
      (
        "SETTINGS_MAX_FRAME_SIZE_above_24bit_max",
        { _ in RawH2Wire.settingsFrame([(0x5, 0x0200_0000)]) }
      ),
      (
        "SETTINGS_MAX_FRAME_SIZE_below_16384",
        { _ in RawH2Wire.settingsFrame([(0x5, 8192)]) }
      ),
      (
        "SETTINGS_on_nonzero_stream",
        { sid in RawH2Wire.settingsFrame([(0x5, 16384)], flags: 0, streamID: sid) }
      ),
      (
        "SETTINGS_payload_not_multiple_of_6",
        { _ in RawH2Wire.frame(
          type: RawH2Wire.typeSettings,
          flags: 0,
          streamID: 0,
          payload: Data([0, 1, 2, 3, 4])
        ) }
      ),
      (
        "SETTINGS_ACK_with_nonempty_payload",
        { _ in RawH2Wire.settingsFrame([(0x5, 16384)], flags: RawH2Wire.flagAck, streamID: 0) }
      ),
      (
        "SETTINGS_ENABLE_PUSH_equal_2",
        { _ in RawH2Wire.settingsFrame([(0x2, 2)]) }
      ),
      (
        "SETTINGS_INITIAL_WINDOW_SIZE_overflow",
        { _ in RawH2Wire.settingsFrame([(0x4, 0x8000_0000)]) }
      ),
      (
        "WINDOW_UPDATE_conn_zero_increment",
        { _ in RawH2Wire.windowUpdateFrame(streamID: 0, increment: 0) }
      ),
      (
        "WINDOW_UPDATE_stream_zero_increment",
        { sid in RawH2Wire.windowUpdateFrame(streamID: sid, increment: 0) }
      ),
      (
        "WINDOW_UPDATE_bad_payload_length",
        { _ in RawH2Wire.frame(
          type: RawH2Wire.typeWindowUpdate,
          flags: 0,
          streamID: 0,
          payload: Data([0, 1])
        ) }
      ),
      (
        "WINDOW_UPDATE_conn_overflow_2_31",
        { _ in RawH2Wire.windowUpdateFrame(streamID: 0, increment: 0x7FFF_FFFF) }
      ),
      (
        "WINDOW_UPDATE_stream_overflow_2_31",
        { sid in RawH2Wire.windowUpdateFrame(streamID: sid, increment: 0x7FFF_FFFF) }
      ),
    ]

    for (name, makeBadFrame) in invalidFrames {
      let server = try InlineRawH2Server { sock in
        guard sock.readClientPreface() else { return }
        // Send a valid server preface first so this test isolates SETTINGS / WINDOW_UPDATE
        // validation.
        sock.sendSettings()
        while let frame = sock.readFrame() {
          if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
            sock.sendSettingsAck()
          } else if frame.type == RawH2Wire.typeHeaders {
            sock.writeAll(makeBadFrame(frame.streamID))
            sock.sendUnaryOK(streamID: frame.streamID)
            return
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
        _ = try await withAuditTimeout(seconds: 2.0, description: "P1-04 \(name)") {
          try await transport.unaryCall(
            path: "/test/\(name)",
            request: Data(),
            metadata: GRPCMetadata()
          )
        }
        XCTFail(
          "RFC 9113 violation '\(name)' must fail the stream/connection rather than succeeding with .ok"
        )
      } catch is AuditTimeoutError {
        XCTFail("RFC 9113 violation '\(name)' timed out instead of failing cleanly")
      } catch {
        // Expected protocol/flow-control rejection.
      }
    }
  }

  // MARK: - P1-05: IPv6 literal connection, :authority formatting & Firestore host parsing

  func testP1_05_ipv6LiteralConnectionAuthorityAndFacadeHostParsing() async throws {
    let observedAuthorities = AuditBox<[String]>([])
    let server: InlineRawH2Server
    do {
      server = try InlineRawH2Server(ipv6: true) { sock in
        guard sock.readClientPreface() else { return }
        sock.sendSettings()
        var decoder = HPACKDecoder()
        while let frame = sock.readFrame() {
          if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
            sock.sendSettingsAck()
          } else if frame.type == RawH2Wire.typeHeaders {
            if let decoded = try? decoder.decodeHeaderBlock(frame.payload),
               let auth = decoded.first(where: { $0.name == ":authority" })?.value {
              observedAuthorities.withLock { $0.append(auth) }
            }
            sock.sendUnaryOK(streamID: frame.streamID)
            return
          }
        }
      }
    } catch {
      throw XCTSkip("IPv6 loopback [::1] unavailable in this environment: \(error)")
    }
    defer { server.stop() }

    let expectedAuthority = "[::1]:\(server.port)"

    for hostInput in ["::1", "[::1]"] {
      observedAuthorities.set([])
      let transport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: hostInput,
          port: server.port,
          useTLS: false,
          keepaliveIntervalSeconds: nil,
          enablePathMonitor: false
        )
      )
      defer { Task { await transport.shutdown() } }

      let resp = try await withAuditTimeout(
        seconds: 2.0,
        description: "P1-05 IPv6 host '\(hostInput)'"
      ) {
        try await transport.unaryCall(path: "/test/IPv6", request: Data(), metadata: GRPCMetadata())
      }
      XCTAssertEqual(resp.response, Data("ok".utf8))
      XCTAssertEqual(
        observedAuthorities.get(),
        [expectedAuthority],
        "IPv6 host '\(hostInput)' must emit RFC 3986 bracketed :authority '\(expectedAuthority)'"
      )
    }

    // Facade host/port parsing and useEmulator IPv6 formatting.
    let parsedBracketed = Firestore.parseHostAndPort("[::1]:8080", defaultPort: 443)
    XCTAssertEqual(
      parsedBracketed.0,
      "::1",
      "parseHostAndPort('[::1]:8080') must strip brackets for NWEndpoint.Host"
    )
    XCTAssertEqual(parsedBracketed.1, 8080)

    let parsedBracketedNoPort = Firestore.parseHostAndPort("[::1]", defaultPort: 443)
    XCTAssertEqual(parsedBracketedNoPort.0, "::1")
    XCTAssertEqual(parsedBracketedNoPort.1, 443)

    let parsedBare = Firestore.parseHostAndPort("::1", defaultPort: 443)
    XCTAssertEqual(
      parsedBare.0,
      "::1",
      "parseHostAndPort('::1') must not split bare IPv6 into (':', 1)"
    )
    XCTAssertEqual(parsedBare.1, 443)

    let settings = FirestoreSettings()
    settings.cacheSettings = MemoryCacheSettings()
    let db = Firestore(projectID: "audit-ipv6", settings: settings)
    db.useEmulator(withHost: "::1", port: 8080)
    XCTAssertEqual(
      db.settings.host,
      "[::1]:8080",
      "useEmulator with bare IPv6 host must bracket the IPv6 literal"
    )
    let parsedEmulator = Firestore.parseHostAndPort(db.settings.host, defaultPort: 8080)
    XCTAssertEqual(parsedEmulator.0, "::1")
    XCTAssertEqual(parsedEmulator.1, 8080)
  }

  // MARK: - P1-06: Outbound/inbound HTTP/2 header validation, 100 Continue & HPACK raw-octet sizing

  func testP1_06_outboundHeaderValidationRejectsCRLFNullAndInjectedPseudoHeaders() async throws {
    let receivedHeadersFrames = AuditBox<Int>(0)
    let server = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == RawH2Wire.typePing && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendPingAck(frame.payload)
        } else if frame.type == RawH2Wire.typeHeaders {
          receivedHeadersFrames.withLock { $0 += 1 }
          sock.sendUnaryOK(streamID: frame.streamID)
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

    let badHeaders: [(label: String, name: String, value: String)] = [
      ("CRLF_injection", "x-evil", "ok\r\nInjected: 1"),
      ("LF_injection", "x-evil", "ok\nline2"),
      ("NUL_injection", "x-evil", "ok\0null"),
      ("injected_pseudo_path", ":path", "/smuggled"),
      ("injected_pseudo_authority", ":authority", "evil.example.com"),
    ]

    for (label, name, value) in badHeaders {
      let before = receivedHeadersFrames.get()
      do {
        _ = try await withAuditTimeout(seconds: 2.0, description: "P1-06 outbound \(label)") {
          try await transport.openBidiStream(
            path: "/test/HeaderCheck",
            metadata: GRPCMetadata([(name, value)])
          )
        }
        XCTFail("Outbound metadata with \(label) must be rejected before transmission")
      } catch is AuditTimeoutError {
        XCTFail("Outbound metadata validation (\(label)) timed out")
      } catch {
        // Expected validation error.
      }
      _ = try? await transport.ping(timeoutSeconds: 1.0)
      XCTAssertEqual(
        receivedHeadersFrames.get(),
        before,
        "Rejected outbound header (\(label)) must never be transmitted on the wire"
      )
    }
  }

  func testP1_06_inboundHeaderValidationAndInterim100Continue() async throws {
    // Subcases 1-4: Invalid inbound headers must be rejected.
    let badInboundCases: [(name: String, respond: @Sendable (RawH2Socket, UInt32) -> Void)] = [
      (
        "uppercase_header_name",
        { sock, sid in
          sock.sendUnaryOK(streamID: sid, extraHeaders: [("X-Upper-Invalid", "1")])
        }
      ),
      (
        "connection_specific_header",
        { sock, sid in
          sock.sendUnaryOK(streamID: sid, extraHeaders: [("connection", "keep-alive")])
        }
      ),
      (
        "missing_status_pseudo_header",
        { sock, sid in
          let hdr = RawH2Wire.hpackLiteral("content-type", "application/grpc")
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: RawH2Wire.flagEndHeaders,
            streamID: sid,
            payload: hdr
          )
          sock.sendFrame(
            type: RawH2Wire.typeData,
            flags: 0,
            streamID: sid,
            payload: RawH2Wire.grpcFrame(Data("ok".utf8))
          )
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: RawH2Wire.flagEndHeaders | RawH2Wire.flagEndStream,
            streamID: sid,
            payload: RawH2Wire.hpackLiteral("grpc-status", "0")
          )
        }
      ),
      (
        "trailers_without_END_STREAM",
        { sock, sid in
          var hdr = Data([0x88])
          hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: RawH2Wire.flagEndHeaders,
            streamID: sid,
            payload: hdr
          )
          sock.sendFrame(
            type: RawH2Wire.typeData,
            flags: 0,
            streamID: sid,
            payload: RawH2Wire.grpcFrame(Data("ok".utf8))
          )
          // Trailing HEADERS missing END_STREAM (RFC 9113 §8.1 requires END_STREAM on trailers).
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: RawH2Wire.flagEndHeaders,
            streamID: sid,
            payload: RawH2Wire.hpackLiteral("grpc-status", "0")
          )
          _ = sock.waitForEOF(timeoutSeconds: 2.0)
        }
      ),
    ]

    for (name, respond) in badInboundCases {
      let server = try InlineRawH2Server { sock in
        guard sock.readClientPreface() else { return }
        sock.sendSettings()
        while let frame = sock.readFrame() {
          if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
            sock.sendSettingsAck()
          } else if frame.type == RawH2Wire.typeHeaders {
            respond(sock, frame.streamID)
            return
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
        _ = try await withAuditTimeout(seconds: 2.0, description: "P1-06 inbound \(name)") {
          try await transport.unaryCall(
            path: "/test/\(name)",
            request: Data(),
            metadata: GRPCMetadata()
          )
        }
        XCTFail("Invalid inbound header block (\(name)) must fail rather than succeeding with .ok")
      } catch is AuditTimeoutError {
        XCTFail("Invalid inbound header block (\(name)) timed out instead of rejecting")
      } catch {
        // Expected rejection.
      }
    }

    // Subcase 5: Interim 100 Continue followed by 200 OK headers must succeed cleanly.
    let interimServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == RawH2Wire.typeHeaders {
          let h100 = RawH2Wire.hpackLiteral(":status", "100")
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: RawH2Wire.flagEndHeaders,
            streamID: frame.streamID,
            payload: h100
          )
          sock.sendUnaryOK(streamID: frame.streamID, payload: Data("after-100".utf8))
          _ = sock.waitForEOF(timeoutSeconds: 2.0)
          return
        }
      }
    }
    defer { interimServer.stop() }

    let interimTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: interimServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )

    let resp = try await withAuditTimeout(seconds: 2.0, description: "P1-06 interim 100 Continue") {
      try await interimTransport.unaryCall(
        path: "/test/Interim100",
        request: Data(),
        metadata: GRPCMetadata()
      )
    }
    XCTAssertEqual(resp.response, Data("after-100".utf8))
    await interimTransport.shutdown()
  }

  func testP1_06_hpackDynamicTableCountsRawOctetsNotReplacementUTF8() throws {
    // Entry 1: "a" (1) + "12345" (5) + 32 = 38 octets.
    // Entry 2: "b" (1) + 8 non-UTF-8 octets (0xFF/0xFE) + 32 = 41 raw octets (RFC 7541 §4.1).
    // Combined raw size is 79 <= 80, so Entry 1 must stay in the dynamic table at index 63.
    // Counting Swift UTF-8 U+FFFD replacements expands Entry 2 to 1 + 24 + 32 = 57 (total 95 > 80)
    // and wrongly evicts Entry 1.
    var decoder = HPACKDecoder(maxDynamicTableSize: 80)
    var block = Data()
    block.append(RawH2Wire.hpackIncrementalRaw(name: "a", rawValue: Array("12345".utf8)))
    block.append(RawH2Wire.hpackIncrementalRaw(
      name: "b",
      rawValue: [0xFF, 0xFE, 0xFF, 0xFE, 0xFF, 0xFE, 0xFF, 0xFE]
    ))
    block.append(0x80 | 63) // Indexed reference to Entry 1 at dynamic index 63.

    let decoded = try decoder.decodeHeaderBlock(block)
    XCTAssertEqual(decoded.count, 3)
    XCTAssertEqual(decoded[2].name, "a")
    XCTAssertEqual(decoded[2].value, "12345")
  }

  // MARK: - P1-07: AsyncStream.onTermination RST_STREAM & Task cancellation across waits

  func testP1_07_droppingIncomingStreamSendsRstStreamCancel() async throws {
    let rstFrames = AuditBox<[(sid: UInt32, code: UInt32)]>([])
    let server = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case RawH2Wire.typeSettings where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case RawH2Wire.typeRstStream where frame.payload.count == 4:
          let errCode =
            (UInt32(frame.payload[0]) << 24)
              | (UInt32(frame.payload[1]) << 16)
              | (UInt32(frame.payload[2]) << 8)
              | UInt32(frame.payload[3])
          rstFrames.withLock { $0.append((frame.streamID, errCode)) }
        case RawH2Wire.typeHeaders:
          var hdr = Data([0x88])
          hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: RawH2Wire.flagEndHeaders,
            streamID: frame.streamID,
            payload: hdr
          )
          sock.sendFrame(
            type: RawH2Wire.typeData,
            flags: 0,
            streamID: frame.streamID,
            payload: RawH2Wire.grpcFrame(Data("first-msg".utf8))
          )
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

    // Break out of iterating `incoming` and drop the stream reference without calling cancel().
    let gotMsg: Bool = try await {
      let stream = try await transport.openServerStream(
        path: "/test/DropEarly",
        request: Data(),
        metadata: GRPCMetadata()
      )
      for await ev in stream.incoming {
        if case let .message(d) = ev {
          XCTAssertEqual(d, Data("first-msg".utf8))
          return true
        }
      }
      return false
    }()
    XCTAssertTrue(gotMsg)

    let sentRst = await waitUntilAsync(timeoutSeconds: 1.5) {
      rstFrames.get().contains(where: { $0.sid == 1 && $0.code == 0x8 })
    }
    XCTAssertTrue(
      sentRst,
      "Terminating consumption of stream.incoming must trigger AsyncStream.onTermination and send RST_STREAM(CANCEL)"
    )
  }

  func testP1_07_taskCancellationUnblocksConnectSendPingUnaryCallAndWindowWaiters() async throws {
    // 1. Cancelling a Task blocked in connect() (unresponsive TLS peer).
    let blackholeTLSServer = try InlineRawH2Server { sock in
      _ = sock.waitForEOF(timeoutSeconds: 4.0)
    }
    defer { blackholeTLSServer.stop() }

    let connectTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: blackholeTLSServer.port,
        useTLS: true,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await connectTransport.shutdown() } }

    let connectTask = Task {
      try await connectTransport.ping(timeoutSeconds: 30.0)
    }
    try await Task.sleep(nanoseconds: 80_000_000)
    connectTask.cancel()
    _ = try await withAuditTimeout(
      seconds: 1.0,
      description: "P1-07 Task cancellation during connect()"
    ) {
      _ = await connectTask.result
    }

    // 2. Cancelling a Task blocked in sendPing() (server ignores PING).
    let silentPingServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        }
      }
    }
    defer { silentPingServer.stop() }

    let pingTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: silentPingServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await pingTransport.shutdown() } }

    let pingTask = Task {
      try await pingTransport.ping(timeoutSeconds: 30.0)
    }
    try await Task.sleep(nanoseconds: 80_000_000)
    pingTask.cancel()
    _ = try await withAuditTimeout(
      seconds: 1.0,
      description: "P1-07 Task cancellation during sendPing()"
    ) {
      _ = await pingTask.result
    }

    // 3. Cancelling a Task blocked in unaryCall() must throw cancellation and transmit
    // RST_STREAM(CANCEL).
    let unaryRstFrames = AuditBox<[(sid: UInt32, code: UInt32)]>([])
    let unarySawHeaders = AuditBox<Bool>(false)
    let holdUnaryServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case RawH2Wire.typeSettings where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case RawH2Wire.typeHeaders:
          unarySawHeaders.set(true)
        case RawH2Wire.typeRstStream where frame.payload.count == 4:
          let errCode =
            (UInt32(frame.payload[0]) << 24)
              | (UInt32(frame.payload[1]) << 16)
              | (UInt32(frame.payload[2]) << 8)
              | UInt32(frame.payload[3])
          unaryRstFrames.withLock { $0.append((frame.streamID, errCode)) }
        default:
          break
        }
      }
    }
    defer { holdUnaryServer.stop() }

    let unaryTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: holdUnaryServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await unaryTransport.shutdown() } }

    let unaryTask = Task {
      try await unaryTransport.unaryCall(
        path: "/test/HoldUnary",
        request: Data(),
        metadata: GRPCMetadata()
      )
    }
    let headersArrived = await waitUntilAsync(timeoutSeconds: 1.5) { unarySawHeaders.get() }
    XCTAssertTrue(headersArrived)
    unaryTask.cancel()

    let unaryCancelledCleanly = try await withAuditTimeout(
      seconds: 1.0,
      description: "P1-07 Task cancellation during unaryCall()"
    ) {
      do {
        _ = try await unaryTask.value
        return false
      } catch is CancellationError {
        return true
      } catch let st as GRPCStatus {
        return st.code == .cancelled
      } catch {
        return false
      }
    }
    XCTAssertTrue(
      unaryCancelledCleanly,
      "Cancelling unaryCall() must throw CancellationError or GRPCStatus(.cancelled), not GRPCStatus(.unavailable)"
    )
    let sentUnaryRst = await waitUntilAsync(timeoutSeconds: 1.0) {
      unaryRstFrames.get().contains(where: { $0.sid == 1 && $0.code == 0x8 })
    }
    XCTAssertTrue(sentUnaryRst, "Cancelling unaryCall() must send RST_STREAM(CANCEL) to the peer")

    // 4. Cancelling a Task blocked in windowWaiters must unwind promptly.
    let zeroWinServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        }
      }
    }
    defer { zeroWinServer.stop() }

    let winTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: zeroWinServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await winTransport.shutdown() } }

    let bidi = try await winTransport.openBidiStream(
      path: "/test/WinCancel",
      metadata: GRPCMetadata()
    )
    let sendTask = Task {
      try await bidi.send(Data(repeating: 0xCC, count: 128 * 1024))
    }
    try await Task.sleep(nanoseconds: 100_000_000)
    sendTask.cancel()
    _ = try await withAuditTimeout(
      seconds: 1.0,
      description: "P1-07 Task cancellation during windowWaiters"
    ) {
      _ = await sendTask.result
    }
  }

  // MARK: - P1-08: Integer-conversion trap probes & fail-closed SecTrust OSStatus checks

  func testP1_08_crashProbesForIntegerConversionTrapsAndSecTrustFailClosed() throws {
    assertCrashProbeExitsCleanly("http2-max-header-list-overflow")
    assertCrashProbeExitsCleanly("http2-ping-timeout-overflow")
    assertCrashProbeExitsCleanly("http2-keepalive-interval-overflow")

    // Verify malformed customRootCADER cannot produce a SecCertificate anchor.
    XCTAssertNil(SecCertificateCreateWithData(nil, Data([0xDE, 0xAD, 0xBE, 0xEF]) as CFData))

    // Permanent lightweight guard: Security.framework C functions have no runtime OSStatus
    // fault-injection hook, so verify FirestoreTransport checks OSStatus return values instead of
    // discarding them.
    let transportDir = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreTransport")
    let enumerator = FileManager.default.enumerator(
      at: transportDir,
      includingPropertiesForKeys: nil,
      options: [.skipsHiddenFiles]
    )
    var trimmedLines: [String] = []
    while let fileURL = enumerator?.nextObject() as? URL {
      guard fileURL.pathExtension == "swift" else { continue }
      let source = try String(contentsOf: fileURL, encoding: .utf8)
      trimmedLines.append(
        contentsOf: source.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
      )
    }

    for api in [
      "SecTrustSetPolicies(",
      "SecTrustSetAnchorCertificates(",
      "SecTrustSetAnchorCertificatesOnly(",
    ] {
      let hasUncheckedCall = trimmedLines.contains { $0.hasPrefix(api) }
      XCTAssertFalse(
        hasUncheckedCall,
        "makeTLSOptions must check the OSStatus returned by \(api)...) and fail closed on error"
      )
    }
  }

  // MARK: - P1-09: drainingConnections pruning & cancelStream shutdown on GOAWAY

  func testP1_09_drainingConnectionsPrunedAndCancelStreamShutsDownGoawayConnection() async throws {
    // Subcase 1: cancelStream on the last active stream of a GOAWAY-draining connection must shut
    // it down.
    let sawGoawaySent = AuditBox<Bool>(false)
    let holdServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == RawH2Wire.typeHeaders {
          var hdr = Data([0x88])
          hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: RawH2Wire.flagEndHeaders,
            streamID: frame.streamID,
            payload: hdr
          )
          sock.writeAll(RawH2Wire.goawayFrame(lastStreamID: frame.streamID, errorCode: 0))
          sawGoawaySent.set(true)
        }
      }
    }
    defer { holdServer.stop() }

    let holdTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: holdServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await holdTransport.shutdown() } }

    let drainingStream = try await holdTransport.openBidiStream(
      path: "/test/GoawayCancel",
      metadata: GRPCMetadata()
    )
    let goawaySent = await waitUntilAsync(timeoutSeconds: 1.5) { sawGoawaySent.get() }
    XCTAssertTrue(goawaySent)
    try await Task.sleep(nanoseconds: 50_000_000)

    await drainingStream.cancel()
    let socketClosedAfterCancel = await waitUntilAsync(timeoutSeconds: 1.5) {
      holdServer.activeConnectionCount == 0
    }
    XCTAssertTrue(
      socketClosedAfterCancel,
      "Cancelling the last stream on a GOAWAY-draining connection must call shutdown() and close the TCP socket immediately"
    )

    // Subcase 2: Repeated GOAWAY rotations must prune closed connections from drainingConnections.
    let rotatingServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == RawH2Wire.typeHeaders {
          sock.writeAll(RawH2Wire.goawayFrame(lastStreamID: frame.streamID, errorCode: 0))
          sock.sendUnaryOK(streamID: frame.streamID)
          return
        }
      }
    }
    defer { rotatingServer.stop() }

    let rotatingTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: rotatingServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await rotatingTransport.shutdown() } }

    for i in 0 ..< 6 {
      let resp = try await withAuditTimeout(
        seconds: 2.0,
        description: "P1-09 GOAWAY rotation \(i)"
      ) {
        try await rotatingTransport.unaryCall(
          path: "/test/Rotate\(i)",
          request: Data(),
          metadata: GRPCMetadata()
        )
      }
      XCTAssertEqual(resp.response, Data("ok".utf8))
    }

    let pruned = await waitUntilAsync(timeoutSeconds: 1.0) {
      reflectedDrainingConnectionCount(rotatingTransport) == 0
    }
    XCTAssertTrue(
      pruned,
      "Closed connections must be pruned from drainingConnections across GOAWAY rotations; retained count: \(reflectedDrainingConnectionCount(rotatingTransport))"
    )
  }

  // MARK: - P1-10: Full-duplex inbound read progress under outbound TCP send backpressure

  func testP1_10_inboundFramesDeliverUnderOutboundSendBackpressure() async throws {
    let sawStreamHeaders = AuditBox<Bool>(false)
    let triggerServerResponse = AuditBox<Bool>(false)

    // Use a small SO_RCVBUF and stop calling read() after receiving stream 1 HEADERS so the
    // client's outbound TCP send buffer saturates while the server sends PING + DATA + trailers.
    let server = try InlineRawH2Server(receiveBufferSize: 4096) { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings([(0x4, 8 * 1024 * 1024), (0x5, 16384)])
      sock.writeAll(RawH2Wire.windowUpdateFrame(streamID: 0, increment: 8 * 1024 * 1024))

      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == RawH2Wire.typeHeaders {
          sawStreamHeaders.set(true)
          break
        }
      }

      // Stop reading from the socket so client uploads fill the TCP send buffer.
      let deadline = Date().addingTimeInterval(2.0)
      while !triggerServerResponse.get() && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.01)
      }

      // Send initial headers, several server PINGs (which require PING ACK replies), a message, and
      // trailers.
      var out = Data()
      var hdr = Data([0x88])
      hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
      out.append(RawH2Wire.frame(
        type: RawH2Wire.typeHeaders,
        flags: RawH2Wire.flagEndHeaders,
        streamID: 1,
        payload: hdr
      ))
      for i in 0 ..< 4 {
        out.append(RawH2Wire.frame(
          type: RawH2Wire.typePing,
          flags: 0,
          streamID: 0,
          payload: Data("BKPR000\(i)".utf8)
        ))
      }
      out.append(
        RawH2Wire.frame(
          type: RawH2Wire.typeData,
          flags: 0,
          streamID: 1,
          payload: RawH2Wire.grpcFrame(Data("received-under-backpressure".utf8))
        )
      )
      out.append(
        RawH2Wire.frame(
          type: RawH2Wire.typeHeaders,
          flags: RawH2Wire.flagEndHeaders | RawH2Wire.flagEndStream,
          streamID: 1,
          payload: RawH2Wire.hpackLiteral("grpc-status", "0")
        )
      )
      _ = sock.writeAll(out)
      Thread.sleep(forTimeInterval: 2.5)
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

    let bidi = try await transport.openBidiStream(
      path: "/test/Backpressure",
      metadata: GRPCMetadata()
    )
    let headersArrived = await waitUntilAsync(timeoutSeconds: 1.5) { sawStreamHeaders.get() }
    XCTAssertTrue(headersArrived)

    let chunk64K = Data(repeating: 0x55, count: 64 * 1024)
    let uploadTask = Task {
      for _ in 0 ..< 64 {
        if Task.isCancelled { break }
        do {
          try await bidi.send(chunk64K)
        } catch {
          break
        }
      }
    }
    defer {
      uploadTask.cancel()
      Task { await transport.shutdown() }
    }

    // Give the background uploader time to saturate the loopback TCP send buffer.
    try await Task.sleep(nanoseconds: 250_000_000)
    triggerServerResponse.set(true)

    let (receivedMsg, finalStatus) = try await withAuditTimeout(
      seconds: 2.0,
      description: "P1-10 runReadLoop must not deadlock awaiting rawSend(PING ACK) under send backpressure"
    ) {
      var msg: Data?
      var status: GRPCStatus?
      for await ev in bidi.incoming {
        if case let .message(d) = ev { msg = d }
        if case let .closed(s) = ev { status = s }
      }
      return (msg, status)
    }

    XCTAssertEqual(receivedMsg, Data("received-under-backpressure".utf8))
    XCTAssertEqual(finalStatus?.code, .ok)
  }

  // MARK: - P2-01: willEnterForeground reentrancy & GOAWAY stream-open TOCTOU

  func testP2_01_willEnterForegroundPingTimeoutDoesNotKillReplacementConnection() async throws {
    let sendGoawayOnConn1 = AuditBox<Bool>(false)
    let conn2StreamOpened = AuditBox<Bool>(false)

    let server = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      var pingCount = 0
      var conn2Buf = GRPCFrameBuffer()

      while let frame = sock.readFrame(timeoutSeconds: 3.0) {
        switch frame.type {
        case RawH2Wire.typeSettings where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case RawH2Wire.typePing where (frame.flags & RawH2Wire.flagAck) == 0:
          pingCount += 1
          if sock.connIndex == 1 {
            if pingCount == 1 {
              // Answer initial warm-up ping, then ignore the foreground probe PING so it times out.
              sock.sendPingAck(frame.payload)
            } else {
              // Once foreground probe PING arrives, wait until test requests GOAWAY on conn1.
              let deadline = Date().addingTimeInterval(1.0)
              while !sendGoawayOnConn1.get() && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
              }
              // Use lastStreamID = 1 so conn1's active hold stream (stream 1) remains alive
              // and conn1 stays draining until the foreground probe PING times out.
              sock.writeAll(RawH2Wire.goawayFrame(lastStreamID: 1, errorCode: 0))
            }
          } else {
            sock.sendPingAck(frame.payload)
          }
        case RawH2Wire.typeHeaders:
          if sock.connIndex == 1 {
            // Keep stream 1 open on conn1 so conn1 stays alive (draining) when GOAWAY arrives.
            var hdr = Data([0x88])
            hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
            sock.sendFrame(
              type: RawH2Wire.typeHeaders,
              flags: RawH2Wire.flagEndHeaders,
              streamID: frame.streamID,
              payload: hdr
            )
          } else if sock.connIndex >= 2 {
            conn2StreamOpened.set(true)
            var hdr = Data([0x88])
            hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
            sock.sendFrame(
              type: RawH2Wire.typeHeaders,
              flags: RawH2Wire.flagEndHeaders,
              streamID: frame.streamID,
              payload: hdr
            )
          }
        case RawH2Wire.typeData:
          if sock.connIndex >= 2 {
            conn2Buf.append(frame.payload)
            if let decoded = try? conn2Buf.decodeNext(maxMessageBytes: 1024 * 1024) {
              sock.sendFrame(
                type: RawH2Wire.typeData,
                flags: 0,
                streamID: frame.streamID,
                payload: RawH2Wire.grpcFrame(decoded.payload)
              )
              sock.sendFrame(
                type: RawH2Wire.typeHeaders,
                flags: RawH2Wire.flagEndHeaders | RawH2Wire.flagEndStream,
                streamID: frame.streamID,
                payload: RawH2Wire.hpackLiteral("grpc-status", "0")
              )
              return
            }
          }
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
        keepaliveTimeoutSeconds: 0.35,
        enablePathMonitor: false
      )
    )
    defer { Task { await transport.shutdown() } }

    // 1. Warm up connection #1 and keep 1 active stream on it so GOAWAY puts conn1 into draining
    //    state instead of immediately aborting the in-flight foreground probe PING.
    do {
      _ = try await transport.ping(timeoutSeconds: 1.5)
    } catch {
      XCTFail("Step 1 warm-up ping failed unexpectedly: \(error)")
      return
    }
    let conn1HoldStream = try await transport.openBidiStream(
      path: "/test/HoldConn1",
      metadata: GRPCMetadata()
    )
    try await Task.sleep(nanoseconds: 30_000_000)

    // 2. Start willEnterForeground probe against connection #1 (which will time out after 0.35s).
    let fgTask = Task {
      await transport.handleAppLifecycleEvent(.willEnterForeground)
    }
    try await Task.sleep(nanoseconds: 50_000_000)

    // 3. Retire connection #1 with GOAWAY and open a healthy stream on replacement connection #2
    //    while connection #1's foreground probe PING is still pending.
    sendGoawayOnConn1.set(true)
    try await Task.sleep(nanoseconds: 80_000_000)
    let healthyStream = try await transport.openBidiStream(
      path: "/test/HealthyConn2",
      metadata: GRPCMetadata()
    )
    let openedOn2 = await waitUntilAsync(timeoutSeconds: 1.0) { conn2StreamOpened.get() }
    XCTAssertTrue(openedOn2, "Expected replacement stream to open on connection #2")

    // 4. Wait for the stale connection #1 foreground PING timeout to complete.
    await fgTask.value
    await conn1HoldStream.cancel()

    // 5. Healthy stream on connection #2 must remain alive and echo cleanly.
    do {
      let (echoed, status) = try await withAuditTimeout(
        seconds: 2.0,
        description: "P2-01 replacement connection must survive stale foreground PING failure"
      ) {
        try await healthyStream.send(Data("still-healthy".utf8))
        await healthyStream.halfClose()
        var msg: Data?
        var st: GRPCStatus?
        for await ev in healthyStream.incoming {
          if case let .message(d) = ev { msg = d }
          if case let .closed(s) = ev { st = s }
        }
        return (msg, st)
      }
      XCTAssertEqual(echoed, Data("still-healthy".utf8))
      XCTAssertEqual(
        status?.code,
        .ok,
        "Stale willEnterForeground timeout on conn1 must not tear down healthy conn2"
      )
    } catch {
      XCTFail("Stale willEnterForeground timeout on conn1 killed healthy conn2 stream: \(error)")
    }
  }

  func testP2_01_goawayDuringStreamOpenDoesNotFailWithSpuriousTransportError() async throws {
    // Server sends GOAWAY(NO_ERROR, lastStreamID=1) immediately upon accepting stream 1 on every
    // connection, exercising the TOCTOU window between ensureConnection() and conn.openStream().
    let server = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == RawH2Wire.typePing && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendPingAck(frame.payload)
        } else if frame.type == RawH2Wire.typeHeaders {
          if frame.streamID == 1 {
            sock.writeAll(RawH2Wire.goawayFrame(lastStreamID: 1, errorCode: 0))
            sock.sendUnaryOK(streamID: 1)
          } else {
            // Stream > lastStreamID rejected by GOAWAY.
            sock.writeAll(RawH2Wire.rstStreamFrame(streamID: frame.streamID, errorCode: 0x7))
          }
          return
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

    let spuriousTransportErrors = AuditBox<[String]>([])
    try await withAuditTimeout(seconds: 4.0, description: "P2-01 GOAWAY stream-open TOCTOU burst") {
      try await withThrowingTaskGroup(of: Void.self) { group in
        for i in 0 ..< 24 {
          group.addTask {
            do {
              _ = try await transport.unaryCall(
                path: "/test/GoawayTOCTOU\(i)",
                request: Data(),
                metadata: GRPCMetadata()
              )
            } catch let err as TransportError {
              if case let .connectionClosed(msg) = err,
                 msg.contains("draining") || msg.contains("closed") {
                spuriousTransportErrors.withLock { $0.append("\(err)") }
              }
            } catch {
              // GRPCStatus(.unavailable) from already-sent stream > lastStreamID is normal under
              // GOAWAY.
            }
          }
        }
        try await group.waitForAll()
      }
    }
    XCTAssertEqual(
      spuriousTransportErrors.get(),
      [],
      "Pre-send GOAWAY between ensureConnection() and openStream() must retry on a fresh connection rather than throwing TransportError.connectionClosed"
    )
  }

  // MARK: - P2-02: Per-frame RFC 9113 validation, RST_STREAM(0xc) & no wasted WINDOW_UPDATE

  func testP2_02_perFrameRFC9113ValidationAndRstInadequateSecurityAndNoWastedWindowUpdate() async throws {
    // 1. Protocol violations on PING, RST_STREAM, GOAWAY, PUSH_PROMISE, DATA(0), HEADERS(0) must be
    // rejected.
    let invalidFrames: [(name: String, frame: @Sendable (UInt32) -> Data)] = [
      (
        "PING_nonzero_stream",
        { sid in RawH2Wire.frame(
          type: RawH2Wire.typePing,
          flags: 0,
          streamID: sid,
          payload: Data("12345678".utf8)
        ) }
      ),
      (
        "PING_bad_length_4",
        { _ in RawH2Wire.frame(
          type: RawH2Wire.typePing,
          flags: 0,
          streamID: 0,
          payload: Data("1234".utf8)
        ) }
      ),
      (
        "RST_STREAM_stream_0",
        { _ in RawH2Wire.rstStreamFrame(streamID: 0, errorCode: 0x8) }
      ),
      (
        "RST_STREAM_bad_length_2",
        { sid in RawH2Wire.frame(
          type: RawH2Wire.typeRstStream,
          flags: 0,
          streamID: sid,
          payload: Data([0x00, 0x08])
        ) }
      ),
      (
        "GOAWAY_nonzero_stream",
        { sid in RawH2Wire.goawayFrame(lastStreamID: sid, errorCode: 0, streamID: sid) }
      ),
      (
        "GOAWAY_short_payload_4",
        { _ in RawH2Wire.frame(
          type: RawH2Wire.typeGoaway,
          flags: 0,
          streamID: 0,
          payload: Data([0, 0, 0, 1])
        ) }
      ),
      (
        "PUSH_PROMISE_when_enable_push_0",
        { sid in
          let pp = Data([0, 0, 0, 2, 0x82])
          return RawH2Wire.frame(
            type: RawH2Wire.typePushPromise,
            flags: RawH2Wire.flagEndHeaders,
            streamID: sid,
            payload: pp
          )
        }
      ),
      (
        "DATA_stream_0",
        { _ in RawH2Wire.frame(
          type: RawH2Wire.typeData,
          flags: 0,
          streamID: 0,
          payload: Data("x".utf8)
        ) }
      ),
      (
        "HEADERS_stream_0",
        { _ in RawH2Wire.frame(
          type: RawH2Wire.typeHeaders,
          flags: RawH2Wire.flagEndHeaders,
          streamID: 0,
          payload: Data([0x88])
        ) }
      ),
    ]

    for (name, makeFrame) in invalidFrames {
      let server = try InlineRawH2Server { sock in
        guard sock.readClientPreface() else { return }
        sock.sendSettings()
        while let frame = sock.readFrame() {
          if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
            sock.sendSettingsAck()
          } else if frame.type == RawH2Wire.typeHeaders {
            sock.writeAll(makeFrame(frame.streamID))
            sock.sendUnaryOK(streamID: frame.streamID)
            return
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
        _ = try await withAuditTimeout(seconds: 2.0, description: "P2-02 \(name)") {
          try await transport.unaryCall(
            path: "/test/\(name)",
            request: Data(),
            metadata: GRPCMetadata()
          )
        }
        XCTFail("Invalid frame '\(name)' must fail connection rather than succeeding with .ok")
      } catch is AuditTimeoutError {
        XCTFail("Invalid frame '\(name)' timed out instead of failing cleanly")
      } catch {
        // Expected protocol error.
      }
    }

    // 2. RST_STREAM(0xc INADEQUATE_SECURITY) must map to GRPCStatus(.permissionDenied).
    let rstServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == RawH2Wire.typeHeaders {
          var hdr = Data([0x88])
          hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: RawH2Wire.flagEndHeaders,
            streamID: frame.streamID,
            payload: hdr
          )
          sock.writeAll(RawH2Wire.rstStreamFrame(streamID: frame.streamID, errorCode: 0xC))
          return
        }
      }
    }
    defer { rstServer.stop() }

    let rstTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: rstServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await rstTransport.shutdown() } }

    do {
      _ = try await withAuditTimeout(seconds: 2.0, description: "P2-02 RST_STREAM 0xc") {
        try await rstTransport.unaryCall(
          path: "/test/InadequateSec",
          request: Data(),
          metadata: GRPCMetadata()
        )
      }
      XCTFail("RST_STREAM(INADEQUATE_SECURITY) must throw GRPCStatus(.permissionDenied)")
    } catch let st as GRPCStatus {
      XCTAssertEqual(
        st.code,
        .permissionDenied,
        "HTTP/2 INADEQUATE_SECURITY (0xc) must map to .permissionDenied per gRPC-over-HTTP/2 spec, got \(st.code)"
      )
    }

    // 3. DATA(END_STREAM) crossing 32 KiB threshold must NOT emit a stream-level WINDOW_UPDATE.
    let windowUpdateStreams = AuditBox<[UInt32]>([])
    let winServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case RawH2Wire.typeSettings where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case RawH2Wire.typePing where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case RawH2Wire.typeWindowUpdate:
          windowUpdateStreams.withLock { $0.append(frame.streamID) }
        case RawH2Wire.typeHeaders:
          var hdr = Data([0x88])
          hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: RawH2Wire.flagEndHeaders,
            streamID: frame.streamID,
            payload: hdr
          )
          // Total 34,000 bytes crosses 32,768 threshold on the final DATA(END_STREAM) frame.
          let payload = RawH2Wire.grpcFrame(Data(repeating: 0x33, count: 33995))
          sock.sendFrame(
            type: RawH2Wire.typeData,
            flags: 0,
            streamID: frame.streamID,
            payload: Data(payload[0 ..< 16000])
          )
          sock.sendFrame(
            type: RawH2Wire.typeData,
            flags: 0,
            streamID: frame.streamID,
            payload: Data(payload[16000 ..< 32000])
          )
          sock.sendFrame(
            type: RawH2Wire.typeData,
            flags: RawH2Wire.flagEndStream,
            streamID: frame.streamID,
            payload: Data(payload[32000 ..< 34000])
          )
        default:
          break
        }
      }
    }
    defer { winServer.stop() }

    let winTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: winServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await winTransport.shutdown() } }

    let winStream = try await winTransport.openServerStream(
      path: "/test/DataEndStreamWin",
      request: Data(),
      metadata: GRPCMetadata()
    )
    for await ev in winStream.incoming {
      if case .closed = ev { break }
    }
    // Round-trip a PING so all prior client frames have been observed by the server.
    _ = try await winTransport.ping(timeoutSeconds: 1.5)

    let updates = windowUpdateStreams.get()
    XCTAssertTrue(
      updates.contains(0),
      "Connection-level WINDOW_UPDATE must still be sent after 34 KiB DATA"
    )
    XCTAssertFalse(
      updates.contains(1),
      "DATA(END_STREAM) must not send a wasted stream-level WINDOW_UPDATE for stream 1"
    )
  }

  // MARK: - P2-03: Keepalive loop remaining-interval timing

  func testP2_03_keepaliveLoopSleepsRemainingIntervalNotFullExtraInterval() async throws {
    let lastActivitySentAt = AuditBox<Date?>(nil)
    let keepalivePingReceivedAt = AuditBox<Date?>(nil)

    let server = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      var sentActivityFrame = false

      while let frame = sock.readFrame(timeoutSeconds: 3.0) {
        switch frame.type {
        case RawH2Wire.typeSettings where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case RawH2Wire.typeHeaders:
          var hdr = Data([0x88])
          hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: RawH2Wire.flagEndHeaders,
            streamID: frame.streamID,
            payload: hdr
          )
          // After 150ms, send one inbound frame so the 0.50s keepalive loop wakes at 0.50s with
          // 0.35s elapsed.
          // A fixed loop sleeps only the remaining ~0.15s (PING arrives at ~0.50s after the
          // activity frame).
          // The unfixed loop sleeps another full 0.50s (PING delayed to ~0.85s after the activity
          // frame).
          Thread.sleep(forTimeInterval: 0.15)
          sock.sendFrame(
            type: RawH2Wire.typeData,
            flags: 0,
            streamID: frame.streamID,
            payload: RawH2Wire.grpcFrame(Data("activity".utf8))
          )
          lastActivitySentAt.set(Date())
          sentActivityFrame = true
        case RawH2Wire.typePing where (frame.flags & RawH2Wire.flagAck) == 0:
          if sentActivityFrame && keepalivePingReceivedAt.get() == nil {
            keepalivePingReceivedAt.set(Date())
          }
          sock.sendPingAck(frame.payload)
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
        keepaliveIntervalSeconds: 0.50,
        keepaliveTimeoutSeconds: 1.0,
        enablePathMonitor: false
      )
    )
    defer { Task { await transport.shutdown() } }

    let activeStream = try await transport.openBidiStream(
      path: "/test/KeepaliveTiming",
      metadata: GRPCMetadata()
    )
    defer { Task { await activeStream.cancel() } }

    let gotPing = await waitUntilAsync(timeoutSeconds: 2.0) {
      keepalivePingReceivedAt.get() != nil
    }
    XCTAssertTrue(gotPing, "Expected keepalive PING probe to fire while stream is active")

    let t0 = try XCTUnwrap(lastActivitySentAt.get())
    let t1 = try XCTUnwrap(keepalivePingReceivedAt.get())
    let elapsedAfterActivity = t1.timeIntervalSince(t0)
    XCTAssertLessThan(
      elapsedAfterActivity,
      0.68,
      "Keepalive PING should fire ~0.50s after last inbound frame (remaining delta), not after a full extra interval (got \(String(format: "%.3f", elapsedAfterActivity))s)"
    )
  }

  // MARK: - P2-04: Multi-member gzip decompression & outbound grpc-accept-encoding

  func testP2_04_decompressGzipMultiMemberAndTrailingGarbageAndAcceptEncodingHeader() async throws {
    // 1. Multi-member concatenated gzip stream (RFC 1952 §2.2) must return all members
    // concatenated.
    let gz1 = try RawH2Wire.gzipCompress(Data("member-one-".utf8))
    let gz2 = try RawH2Wire.gzipCompress(Data("member-two".utf8))
    let combined = try HTTP2FrameCodec.decompressGzip(gz1 + gz2, maxOutputBytes: 4096)
    XCTAssertEqual(
      combined,
      Data("member-one-member-two".utf8),
      "decompressGzip must inflate all concatenated gzip members rather than truncating after member 1"
    )

    // 2. Trailing corrupt garbage after a valid gzip member must be rejected.
    XCTAssertThrowsError(
      try HTTP2FrameCodec.decompressGzip(
        gz1 + Data([0xDE, 0xAD, 0xBE, 0xEF]),
        maxOutputBytes: 4096
      ),
      "decompressGzip must reject trailing garbage after a valid gzip member"
    )

    // 3. Outbound HEADERS must advertise grpc-accept-encoding containing gzip.
    let observedHeaders = AuditBox<[(String, String)]>([])
    let server = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      var decoder = HPACKDecoder()
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == RawH2Wire.typeHeaders {
          if let decoded = try? decoder.decodeHeaderBlock(frame.payload) {
            observedHeaders.set(decoded)
          }
          sock.sendUnaryOK(streamID: frame.streamID)
          return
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
      path: "/test/AcceptEncoding",
      request: Data(),
      metadata: GRPCMetadata()
    )
    let acceptEnc = observedHeaders.get().first(where: { $0.0 == "grpc-accept-encoding" })?.1
    XCTAssertTrue(
      acceptEnc?.contains("gzip") == true,
      "Outbound HEADERS must advertise 'grpc-accept-encoding: gzip', got \(String(describing: acceptEnc))"
    )
  }

  // MARK: - P2-05: Default inbound/outbound message size caps

  func testP2_05_defaultInboundAndOutboundMessageSizeCaps() async throws {
    let defaultCfg = HTTP2TransportConfiguration(host: "127.0.0.1", port: 8080)
    XCTAssertLessThanOrEqual(
      defaultCfg.maxInboundMessageBytes,
      17 * 1024 * 1024,
      "Default maxInboundMessageBytes (\(defaultCfg.maxInboundMessageBytes)) exceeds shipping C++ 17 MiB cap"
    )

    // Outbound >17 MiB message must be rejected locally with TransportError.messageTooLarge.
    let server = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings([(0x4, 32 * 1024 * 1024), (0x5, 16384)])
      sock.writeAll(RawH2Wire.windowUpdateFrame(streamID: 0, increment: 32 * 1024 * 1024))
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == RawH2Wire.typeData && (frame.flags & RawH2Wire.flagEndStream) != 0 {
          sock.sendUnaryOK(streamID: frame.streamID)
          return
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

    let bidi = try await transport.openBidiStream(
      path: "/test/BigOutbound",
      metadata: GRPCMetadata()
    )
    let payload18MiB = Data(count: 18 * 1024 * 1024)
    do {
      try await withAuditTimeout(seconds: 2.0, description: "P2-05 outbound 18 MiB message cap") {
        try await bidi.send(payload18MiB)
      }
      XCTFail("Outbound 18 MiB message must be rejected with TransportError.messageTooLarge")
    } catch let err as TransportError {
      guard case .messageTooLarge = err else {
        XCTFail("Expected TransportError.messageTooLarge for 18 MiB outbound payload, got \(err)")
        return
      }
    } catch {
      XCTFail("Expected TransportError.messageTooLarge for 18 MiB outbound payload, got \(error)")
    }
  }

  // MARK: - P2-06: SETTINGS_HEADER_TABLE_SIZE, maxConcurrentStreams, openStream leak & error codes

  func testP2_06_settingsHeaderTableSizeMaxConcurrentStreamsOpenStreamLeakAndErrorClassification() async throws {
    // 1. Peer lowering SETTINGS_HEADER_TABLE_SIZE (0x1) to 0 must trigger 0x20 HPACK table size
    // update.
    let firstHeaderPayloadByte = AuditBox<UInt8?>(nil)
    let tableShrinkServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings([(0x1, 0)])
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == RawH2Wire.typePing && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendPingAck(frame.payload)
        } else if frame.type == RawH2Wire.typeHeaders {
          firstHeaderPayloadByte.set(frame.payload.first)
          sock.sendUnaryOK(streamID: frame.streamID)
          return
        }
      }
    }
    defer { tableShrinkServer.stop() }

    let shrinkTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: tableShrinkServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await shrinkTransport.shutdown() } }

    // Round-trip a PING first so the client has processed SETTINGS(HEADER_TABLE_SIZE = 0).
    _ = try await shrinkTransport.ping(timeoutSeconds: 1.5)
    _ = try await shrinkTransport.unaryCall(
      path: "/test/TableShrink",
      request: Data(),
      metadata: GRPCMetadata()
    )
    let firstByte = try XCTUnwrap(firstHeaderPayloadByte.get())
    XCTAssertEqual(
      firstByte & 0xE0,
      0x20,
      "After peer lowers SETTINGS_HEADER_TABLE_SIZE to 0, next HPACK block must begin with dynamic table size update (0x20), got 0x\(String(firstByte, radix: 16))"
    )

    // 2. Peer SETTINGS_MAX_CONCURRENT_STREAMS (0x3) = 2 must be respected per connection.
    let maxConcurrentPerConn = AuditBox<Int>(0)
    let maxStreamsServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings([(0x3, 2)])
      let openOnThisConn = AuditBox<Set<UInt32>>([])
      while let frame = sock.readFrame() {
        switch frame.type {
        case RawH2Wire.typeSettings where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case RawH2Wire.typePing where (frame.flags & RawH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case RawH2Wire.typeHeaders:
          let cur = openOnThisConn.withLock { set -> Int in
            set.insert(frame.streamID)
            return set.count
          }
          maxConcurrentPerConn.withLock { $0 = max($0, cur) }
          var hdr = Data([0x88])
          hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: RawH2Wire.flagEndHeaders,
            streamID: frame.streamID,
            payload: hdr
          )
          // Close the first stream from the server side after 120ms so a gating client frees a slot
          // cleanly.
          if sock.connIndex == 1 && frame.streamID == 1 {
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(120)) {
              openOnThisConn.withLock { _ = $0.remove(1) }
              sock.sendFrame(
                type: RawH2Wire.typeHeaders,
                flags: RawH2Wire.flagEndHeaders | RawH2Wire.flagEndStream,
                streamID: 1,
                payload: RawH2Wire.hpackLiteral("grpc-status", "0")
              )
            }
          }
        case RawH2Wire.typeRstStream:
          openOnThisConn.withLock { _ = $0.remove(frame.streamID) }
        default:
          break
        }
      }
    }
    defer { maxStreamsServer.stop() }

    let maxStreamsTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: maxStreamsServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await maxStreamsTransport.shutdown() } }

    _ = try await maxStreamsTransport.ping(timeoutSeconds: 1.5)
    let ms1 = try await maxStreamsTransport.openBidiStream(
      path: "/test/MS1",
      metadata: GRPCMetadata()
    )
    let ms2 = try await maxStreamsTransport.openBidiStream(
      path: "/test/MS2",
      metadata: GRPCMetadata()
    )
    let ms3 = try await withAuditTimeout(seconds: 2.0, description: "P2-06 third stream open") {
      try await maxStreamsTransport.openBidiStream(path: "/test/MS3", metadata: GRPCMetadata())
    }
    await ms1.cancel()
    await ms2.cancel()
    await ms3.cancel()
    XCTAssertLessThanOrEqual(
      maxConcurrentPerConn.get(),
      2,
      "Client must respect peer SETTINGS_MAX_CONCURRENT_STREAMS=2 (observed \(maxConcurrentPerConn.get()) concurrent streams on one connection)"
    )

    // 3. openStream() must remove streams[sid] if rawSend throws before the stream returns.
    let leakConn = try HTTP2Connection(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: maxStreamsServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await leakConn.shutdown() } }
    try await withAuditTimeout(seconds: 2.0, description: "P2-06 connect leakConn") {
      try await leakConn.connect()
    }
    await leakConn.auditCancelUnderlyingNWConnection()
    try await Task.sleep(nanoseconds: 50_000_000)
    do {
      _ = try await withAuditTimeout(
        seconds: 2.0,
        description: "P2-06 openStream on cancelled NWConnection"
      ) {
        try await leakConn.openStream(
          path: "/test/SendFailureCleanup",
          metadata: GRPCMetadata(),
          initialPayload: Data("hello".utf8),
          endStreamAfterInitial: true
        )
      }
      XCTFail("openStream() on a cancelled NWConnection must throw")
    } catch {
      // Expected send error.
    }
    let leakedCount = await leakConn.activeStreamCount
    XCTAssertEqual(
      leakedCount,
      0,
      "openStream() must remove streams[sid] when send throws before returning the handle"
    )

    // 4. Non-TLS connect() failure (ECONNREFUSED) must not be misclassified as
    // TransportError.tlsFailed.
    let closedPort = try makeClosedLocalPort()
    let refusedTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: closedPort,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await refusedTransport.shutdown() } }

    do {
      _ = try await withAuditTimeout(seconds: 2.0, description: "P2-06 non-TLS connect refused") {
        try await refusedTransport.ping(timeoutSeconds: 1.5)
      }
      XCTFail("Connecting to a closed port must throw")
    } catch let err as TransportError {
      if case .tlsFailed = err {
        XCTFail(
          "Non-TLS (useTLS: false) connection error must not be classified as TransportError.tlsFailed: \(err)"
        )
      }
    } catch {
      // Non-tlsFailed error is acceptable.
    }

    // 5. Collateral healthy stream terminated by another stream's HPACK failure must receive
    // .unavailable, not .cancelled.
    let collateralServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      var seen: [UInt32] = []
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == RawH2Wire.typePing && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendPingAck(frame.payload)
        } else if frame.type == RawH2Wire.typeHeaders {
          seen.append(frame.streamID)
          if seen.count == 1 {
            var hdr = Data([0x88])
            hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
            sock.sendFrame(
              type: RawH2Wire.typeHeaders,
              flags: RawH2Wire.flagEndHeaders,
              streamID: frame.streamID,
              payload: hdr
            )
          } else if seen.count == 2 {
            // Send invalid HPACK index overflow on stream 3 to trigger HPACKError connection
            // teardown.
            sock.sendFrame(
              type: RawH2Wire.typeHeaders,
              flags: RawH2Wire.flagEndHeaders,
              streamID: frame.streamID,
              payload: Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
            )
            return
          }
        }
      }
    }
    defer { collateralServer.stop() }

    let collateralTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: collateralServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await collateralTransport.shutdown() } }

    _ = try await collateralTransport.ping(timeoutSeconds: 1.5)
    let healthyS1 = try await collateralTransport.openBidiStream(
      path: "/test/HealthyS1",
      metadata: GRPCMetadata()
    )
    _ = try await collateralTransport.openBidiStream(
      path: "/test/CorruptHPACKS2",
      metadata: GRPCMetadata()
    )

    let collateralStatus = try await withAuditTimeout(
      seconds: 2.0,
      description: "P2-06 collateral stream close"
    ) {
      var st: GRPCStatus?
      for await ev in healthyS1.incoming {
        if case let .closed(s) = ev { st = s }
      }
      return st
    }
    XCTAssertEqual(
      collateralStatus?.code,
      .unavailable,
      "Healthy collateral stream closed due to peer HPACK error must receive .unavailable rather than .cancelled, got \(String(describing: collateralStatus))"
    )
  }

  // MARK: - P2-07: Unknown grpc-status, content-type check, unary cardinality & lazy path monitor

  func testP2_07_unknownGRPCStatusBadContentTypeUnaryCardinalityAndLazyPathMonitor() async throws {
    // 1. Unrecognized grpc-status integer must map to .unknown while preserving grpc-message.
    let unknownIntMeta = GRPCMetadata([
      ("grpc-status", "99"),
      ("grpc-message", "Custom%20server%20error"),
    ])
    let st99 = HTTP2FrameCodec.extractGRPCStatus(from: unknownIntMeta, httpStatus: 200)
    XCTAssertEqual(
      st99.code,
      .unknown,
      "Unrecognized grpc-status '99' must map to .unknown, got \(st99.code)"
    )
    XCTAssertEqual(
      st99.message,
      "Custom server error",
      "grpc-message must be preserved for unrecognized grpc-status"
    )

    let unknownStrMeta = GRPCMetadata([
      ("grpc-status", "not-a-number"),
      ("grpc-message", "Bad%20status"),
    ])
    let stStr = HTTP2FrameCodec.extractGRPCStatus(from: unknownStrMeta, httpStatus: 200)
    XCTAssertEqual(
      stStr.code,
      .unknown,
      "Non-integer grpc-status must map to .unknown, got \(stStr.code)"
    )
    XCTAssertEqual(stStr.message, "Bad status")

    // 2. Non-application/grpc content-type (e.g. captive portal text/html) on HTTP 200 must be
    // rejected.
    let htmlServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == RawH2Wire.typeHeaders {
          var hdr = Data([0x88])
          hdr.append(RawH2Wire.hpackLiteral("content-type", "text/html"))
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: RawH2Wire.flagEndHeaders,
            streamID: frame.streamID,
            payload: hdr
          )
          sock.sendFrame(
            type: RawH2Wire.typeData,
            flags: 0,
            streamID: frame.streamID,
            payload: RawH2Wire.grpcFrame(Data("<html>portal</html>".utf8))
          )
          sock.sendFrame(
            type: RawH2Wire.typeHeaders,
            flags: RawH2Wire.flagEndHeaders | RawH2Wire.flagEndStream,
            streamID: frame.streamID,
            payload: RawH2Wire.hpackLiteral("grpc-status", "0")
          )
          return
        }
      }
    }
    defer { htmlServer.stop() }

    let htmlTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: htmlServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    defer { Task { await htmlTransport.shutdown() } }

    do {
      _ = try await withAuditTimeout(seconds: 2.0, description: "P2-07 bad content-type") {
        try await htmlTransport.unaryCall(
          path: "/test/HTML",
          request: Data(),
          metadata: GRPCMetadata()
        )
      }
      XCTFail("HTTP 200 response with content-type: text/html must be rejected")
    } catch is AuditTimeoutError {
      XCTFail("Bad content-type test timed out")
    } catch {
      // Expected non-OK rejection.
    }

    // 3. unaryCall with 0 messages or 2 messages + grpc-status: 0 must fail with .unimplemented or
    // .internal.
    let cardinalityCases: [(label: String, messageCount: Int)] = [
      ("zero_messages", 0),
      ("two_messages", 2),
    ]
    for (label, msgCount) in cardinalityCases {
      let cardServer = try InlineRawH2Server { sock in
        guard sock.readClientPreface() else { return }
        sock.sendSettings()
        while let frame = sock.readFrame() {
          if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
            sock.sendSettingsAck()
          } else if frame.type == RawH2Wire.typeHeaders {
            if msgCount == 0 {
              var hdr = Data([0x88])
              hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
              hdr.append(RawH2Wire.hpackLiteral("grpc-status", "0"))
              sock.sendFrame(
                type: RawH2Wire.typeHeaders,
                flags: RawH2Wire.flagEndHeaders | RawH2Wire.flagEndStream,
                streamID: frame.streamID,
                payload: hdr
              )
            } else {
              var hdr = Data([0x88])
              hdr.append(RawH2Wire.hpackLiteral("content-type", "application/grpc"))
              sock.sendFrame(
                type: RawH2Wire.typeHeaders,
                flags: RawH2Wire.flagEndHeaders,
                streamID: frame.streamID,
                payload: hdr
              )
              for m in 0 ..< msgCount {
                sock.sendFrame(
                  type: RawH2Wire.typeData,
                  flags: 0,
                  streamID: frame.streamID,
                  payload: RawH2Wire.grpcFrame(Data("msg-\(m)".utf8))
                )
              }
              sock.sendFrame(
                type: RawH2Wire.typeHeaders,
                flags: RawH2Wire.flagEndHeaders | RawH2Wire.flagEndStream,
                streamID: frame.streamID,
                payload: RawH2Wire.hpackLiteral("grpc-status", "0")
              )
            }
            return
          }
        }
      }
      defer { cardServer.stop() }

      let cardTransport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: "127.0.0.1",
          port: cardServer.port,
          useTLS: false,
          keepaliveIntervalSeconds: nil,
          enablePathMonitor: false
        )
      )
      defer { Task { await cardTransport.shutdown() } }

      do {
        _ = try await withAuditTimeout(seconds: 2.0, description: "P2-07 unary \(label)") {
          try await cardTransport.unaryCall(
            path: "/test/\(label)",
            request: Data(),
            metadata: GRPCMetadata()
          )
        }
        XCTFail("unaryCall receiving \(label) with grpc-status: 0 must fail")
      } catch let st as GRPCStatus {
        XCTAssertTrue(
          st.code == .unimplemented || st.code == .internal,
          "unaryCall with \(label) must fail with .unimplemented or .internal, got \(st.code)"
        )
      }
    }

    // 4. enablePathMonitor: true must lazily start ConnectivityMonitor on ensureConnection()
    // without setReachabilityObserver.
    let monitorServer = try InlineRawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        if frame.type == RawH2Wire.typeSettings && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == RawH2Wire.typePing && (frame.flags & RawH2Wire.flagAck) == 0 {
          sock.sendPingAck(frame.payload)
        }
      }
    }
    defer { monitorServer.stop() }

    let monitorTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: monitorServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: true
      )
    )
    defer { Task { await monitorTransport.shutdown() } }

    _ = try await monitorTransport.ping(timeoutSeconds: 1.5)
    XCTAssertTrue(
      reflectedHasConnectivityMonitor(monitorTransport),
      "enablePathMonitor: true must start ConnectivityMonitor lazily inside ensureConnection() even without setReachabilityObserver()"
    )
  }

  // MARK: - P3-10: encodeWindowUpdate MSB masking & distinct HPACK dynamic table update error

  func testP3_10_encodeWindowUpdateMasksReservedBitAndDistinctDynamicTableSizeUpdateError() {
    // 1. encodeWindowUpdate must mask reserved bit 31 (& 0x7FFF_FFFF) per RFC 9113 §6.9.
    let frame = HTTP2FrameCodec.encodeWindowUpdate(streamID: 1, increment: 0x8000_0001)
    XCTAssertEqual(frame.count, 13)
    XCTAssertEqual(
      frame[9] & 0x80,
      0,
      "WINDOW_UPDATE reserved bit 31 must be cleared; got payload MSB 0x\(String(frame[9], radix: 16))"
    )

    // 2. Dynamic table size update after a header field must throw a distinct HPACKError case,
    //    not dynamicTableSizeExceedsMax(requested: -1, max: ...).
    var decoder = HPACKDecoder(maxDynamicTableSize: 4096)
    do {
      _ = try decoder.decodeHeaderBlock(Data([0x88, 0x20]))
      XCTFail("Dynamic table size update appearing after a header field must throw HPACKError")
    } catch let err as HPACKError {
      if case let .dynamicTableSizeExceedsMax(requested, _) = err, requested == -1 {
        XCTFail(
          "Dynamic table size update after a header field must use a distinct HPACKError case rather than dynamicTableSizeExceedsMax(requested: -1)"
        )
      }
    } catch {
      XCTFail("Expected HPACKError, got \(error)")
    }
  }
}

private extension HTTP2Connection {
  func auditCancelUnderlyingNWConnection() {
    nwConnection.cancel()
  }
}
