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
@testable import FirestoreTransport
import Foundation
import Network
import XCTest

// MARK: - Thread-Safe Test Utilities

// SAFETY: All reads and writes to `value` are serialized by `lock` (`NSLock`).
private final class Pass2Box<Value>: @unchecked Sendable {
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

// SAFETY: All accesses to `object` are serialized by `lock` (`NSLock`).
private final class Pass2WeakBox<Object: AnyObject>: @unchecked Sendable {
  private let lock = NSLock()
  private weak var object: Object?

  init(_ object: Object?) {
    self.object = object
  }

  func get() -> Object? {
    lock.lock()
    defer { lock.unlock() }
    return object
  }
}

private func pass2WaitUntil(timeoutSeconds: Double = 1.5,
                            pollMillis: UInt64 = 10,
                            predicate: @Sendable () -> Bool) async -> Bool {
  let deadline = Date().addingTimeInterval(timeoutSeconds)
  while Date() < deadline {
    if predicate() { return true }
    try? await Task.sleep(nanoseconds: pollMillis * 1_000_000)
  }
  return predicate()
}

private func pass2WaitUntilAsync(timeoutSeconds: Double = 1.5,
                                 pollMillis: UInt64 = 10,
                                 predicate: @Sendable () async -> Bool) async -> Bool {
  let deadline = Date().addingTimeInterval(timeoutSeconds)
  while Date() < deadline {
    if await predicate() { return true }
    try? await Task.sleep(nanoseconds: pollMillis * 1_000_000)
  }
  return await predicate()
}

private func withTransportShutdown<T>(_ transport: NWConnectionHTTP2Transport,
                                      _ body: () async throws -> T) async throws -> T {
  do {
    let result = try await body()
    await transport.shutdown()
    return result
  } catch {
    await transport.shutdown()
    throw error
  }
}

private func withConnectionShutdown<T>(_ connection: HTTP2Connection,
                                       _ body: () async throws -> T) async throws -> T {
  do {
    let result = try await body()
    await connection.shutdown()
    return result
  } catch {
    await connection.shutdown()
    throw error
  }
}

// MARK: - Wire Framing Helpers

private struct Pass2RawH2Frame: Sendable {
  let type: UInt8
  let flags: UInt8
  let streamID: UInt32
  let payload: Data
}

private enum Pass2RawH2Wire {
  static let clientPreface = Data("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8)

  static let typeData: UInt8 = 0x0
  static let typeHeaders: UInt8 = 0x1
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

  static func settingsFrame(_ entries: [(UInt16, UInt32)] = [],
                            flags: UInt8 = 0,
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
                          debug: String = "") -> Data {
    var payload = Data(capacity: 8 + debug.utf8.count)
    var beLast = (lastStreamID & 0x7FFF_FFFF).bigEndian
    var beErr = errorCode.bigEndian
    withUnsafeBytes(of: &beLast) { payload.append(contentsOf: $0) }
    withUnsafeBytes(of: &beErr) { payload.append(contentsOf: $0) }
    payload.append(contentsOf: debug.utf8)
    return frame(type: typeGoaway, flags: 0, streamID: 0, payload: payload)
  }

  static func grpcFrame(_ payload: Data, compressed: Bool = false) -> Data {
    var out = Data(capacity: 5 + payload.count)
    out.append(compressed ? 1 : 0)
    var beLen = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &beLen) { out.append(contentsOf: $0) }
    out.append(payload)
    return out
  }

  static func appendHPACKInt(_ value: Int,
                             prefixBits: Int,
                             firstByteMask: UInt8,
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

  static func hpackLiteral(_ name: String, _ value: String) -> Data {
    var out = Data([0x00])
    out.append(hpackString(Array(name.utf8)))
    out.append(hpackString(Array(value.utf8)))
    return out
  }

  static func initialOKHeadersFrame(streamID: UInt32) -> Data {
    var hdr = Data([0x88]) // :status 200
    hdr.append(hpackLiteral("content-type", "application/grpc"))
    return frame(type: typeHeaders, flags: flagEndHeaders, streamID: streamID, payload: hdr)
  }

  static func unaryOKFrames(streamID: UInt32, payload: Data = Data("ok".utf8)) -> Data {
    var combined = initialOKHeadersFrame(streamID: streamID)
    combined.append(
      frame(type: typeData, flags: 0, streamID: streamID, payload: grpcFrame(payload))
    )
    combined.append(
      frame(
        type: typeHeaders,
        flags: flagEndHeaders | flagEndStream,
        streamID: streamID,
        payload: hpackLiteral("grpc-status", "0")
      )
    )
    return combined
  }

  static func decodeUInt32BE(_ data: Data, offset: Int) -> UInt32 {
    let base = data.startIndex + offset
    return (UInt32(data[base]) << 24)
      | (UInt32(data[base + 1]) << 16)
      | (UInt32(data[base + 2]) << 8)
      | UInt32(data[base + 3])
  }
}

// MARK: - Inline POSIX Raw TCP HTTP/2 Test Server

// SAFETY: `fd` and `shutdownFlag` are guarded by `lock`, and `writeAll` is serialized by
// `writeLock`.
private final class Pass2RawH2Socket: @unchecked Sendable {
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

  func waitForEOF(timeoutSeconds: Double = 2.0) -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    var scratch = [UInt8](repeating: 0, count: 1024)
    while Date() < deadline {
      if isShutDown() { return false }
      let cur = currentFD()
      guard cur >= 0 else { return true }
      var pfd = pollfd(fd: cur, events: Int16(POLLIN), revents: 0)
      let pr = Darwin.poll(&pfd, 1, 25)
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
    return data == Pass2RawH2Wire.clientPreface
  }

  func readFrame(timeoutSeconds: Double = 4.0) -> Pass2RawH2Frame? {
    guard let hdr = readExact(9, timeoutSeconds: timeoutSeconds) else { return nil }
    let length = (Int(hdr[0]) << 16) | (Int(hdr[1]) << 8) | Int(hdr[2])
    guard length <= 4 * 1024 * 1024 else { return nil }
    let type = hdr[3]
    let flags = hdr[4]
    let sid = Pass2RawH2Wire.decodeUInt32BE(hdr, offset: 5) & 0x7FFF_FFFF
    guard let payload = readExact(length, timeoutSeconds: timeoutSeconds) else { return nil }
    return Pass2RawH2Frame(type: type, flags: flags, streamID: sid, payload: payload)
  }

  @discardableResult
  func sendFrame(type: UInt8, flags: UInt8, streamID: UInt32, payload: Data) -> Bool {
    writeAll(Pass2RawH2Wire.frame(type: type, flags: flags, streamID: streamID, payload: payload))
  }

  @discardableResult
  func sendSettings(_ entries: [(UInt16, UInt32)] = []) -> Bool {
    writeAll(Pass2RawH2Wire.settingsFrame(entries))
  }

  @discardableResult
  func sendSettingsAck() -> Bool {
    sendFrame(
      type: Pass2RawH2Wire.typeSettings,
      flags: Pass2RawH2Wire.flagAck,
      streamID: 0,
      payload: Data()
    )
  }

  @discardableResult
  func sendPingAck(_ payload: Data) -> Bool {
    sendFrame(
      type: Pass2RawH2Wire.typePing,
      flags: Pass2RawH2Wire.flagAck,
      streamID: 0,
      payload: payload
    )
  }

  @discardableResult
  func sendUnaryOK(streamID: UInt32, payload: Data = Data("ok".utf8)) -> Bool {
    writeAll(Pass2RawH2Wire.unaryOKFrames(streamID: streamID, payload: payload))
  }
}

// SAFETY: All mutable state (`stopped`, `listenFD`, counts, `activeSockets`) is guarded by `lock`.
private final class Pass2RawH2Server: @unchecked Sendable {
  let port: UInt16

  private let lock = NSLock()
  private var stopped = false
  private var listenFD: Int32
  private var _acceptedCount = 0
  private var activeSockets: [Int: Pass2RawH2Socket] = [:]
  private let acceptQueue = DispatchQueue(label: "pass2.raw.h2.accept", qos: .userInitiated)
  private let connQueue = DispatchQueue(
    label: "pass2.raw.h2.conn",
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

  init(handler: @escaping @Sendable (Pass2RawH2Socket) -> Void) throws {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
      throw NSError(
        domain: NSPOSIXErrorDomain,
        code: Int(errno),
        userInfo: [NSLocalizedDescriptionKey: "socket() failed"]
      )
    }

    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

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
        userInfo: [NSLocalizedDescriptionKey: "getsockname failed"]
      )
    }

    listenFD = fd
    port = UInt16(bigEndian: bound.sin_port)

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

        let connID: Int
        self.lock.lock()
        self._acceptedCount += 1
        connID = self._acceptedCount
        let sock = Pass2RawH2Socket(connIndex: connID, fd: clientFD) { [weak self] in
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

private func pass2MakeClosedLocalPort() throws -> UInt16 {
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

// MARK: - Reflection & Source Inspection Helpers

private func pass2ReflectedActiveConnection(_ transport: NWConnectionHTTP2Transport)
  -> HTTP2Connection? {
  for child in Mirror(reflecting: transport).children {
    if child.label == "activeConnection", let conn = child.value as? HTTP2Connection {
      return conn
    }
  }
  return nil
}

private func pass2ReflectedDrainingConnectionCount(_ transport: NWConnectionHTTP2Transport) -> Int {
  for child in Mirror(reflecting: transport).children {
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

#if canImport(UIKit) && !os(watchOS)
  private func pass2ReflectedLifecycleObserverCount(_ transport: NWConnectionHTTP2Transport)
    -> Int {
    for child in Mirror(reflecting: transport).children {
      guard child.label == "lifecycleObservers" else { continue }
      return Mirror(reflecting: child.value).children.count
    }
    return 0
  }
#endif

private func pass2ReflectedGRPCFrameBufferCapacity(_ buffer: GRPCFrameBuffer) -> Int? {
  for child in Mirror(reflecting: buffer).children {
    if child.label == "storage", let bytes = child.value as? [UInt8] {
      return bytes.capacity
    }
  }
  return nil
}

private func pass2SwiftFiles(under root: URL) -> [URL] {
  let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
  let allURLs = enumerator?.allObjects.compactMap { $0 as? URL } ?? []
  return allURLs
    .filter { $0.pathExtension == "swift" }
    .sorted { $0.path < $1.path }
}

private func pass2MakeConnectedAndDrop(port: UInt16) async throws -> (Pass2WeakBox<
  NWConnectionHTTP2Transport
>, Pass2WeakBox<HTTP2Connection>) {
  let transport = NWConnectionHTTP2Transport(
    configuration: HTTP2TransportConfiguration(
      host: "127.0.0.1",
      port: port,
      useTLS: false,
      keepaliveIntervalSeconds: 30.0,
      enablePathMonitor: false
    )
  )
  _ = try await withAuditTimeout(seconds: 2.0, description: "P2-01 initial ping") {
    try await transport.ping(timeoutSeconds: 2.0)
  }
  let conn = pass2ReflectedActiveConnection(transport)
  return (Pass2WeakBox(transport), Pass2WeakBox(conn))
}

// MARK: - Internal Test Helpers on HTTP2Connection

private extension HTTP2Connection {
  func auditWindowWaiterCount() -> Int {
    windowWaiters.count
  }

  func auditWriteWaiterCount(streamID: UInt32) -> Int {
    streams[streamID]?.writeWaiters.count ?? 0
  }

  func auditStreamSlotWaiterCount() -> Int {
    streamSlotWaiters.count
  }

  func auditSetNextStreamID(_ id: UInt32) {
    nextStreamID = id
  }

  func auditHasBackgroundTasks() -> Bool {
    readLoopTask != nil || keepaliveTask != nil
  }

  func auditHoldActor(started: Pass2Box<Bool>,
                      release: Pass2Box<Bool>,
                      maxSeconds: Double = 2.0) {
    started.set(true)
    let deadline = Date().addingTimeInterval(maxSeconds)
    while !release.get(), Date() < deadline {
      usleep(1000)
    }
  }

  func auditHoldUntilConditionAndShutdown(started: Pass2Box<Bool>,
                                          condition: @Sendable () -> Bool,
                                          settleMillis: UInt32 = 25,
                                          maxSeconds: Double = 2.0) -> Bool {
    started.set(true)
    let deadline = Date().addingTimeInterval(maxSeconds)
    while !condition() && Date() < deadline {
      usleep(1000)
    }
    let matched = condition()
    if matched {
      usleep(settleMillis * 1000)
    }
    shutdown()
    return matched
  }

  func auditFinishStreamAndSnapshotWaiterCount(streamID: UInt32) -> Int {
    finishStream(
      streamID: streamID,
      status: GRPCStatus(code: .ok, message: ""),
      fromRemote: true
    )
    return streamSlotWaiters.count
  }

  func auditFinishStreamAndRunSynchronously(streamID: UInt32,
                                            afterFinish: @Sendable () -> Void) {
    finishStream(
      streamID: streamID,
      status: GRPCStatus(code: .ok, message: ""),
      fromRemote: true
    )
    afterFinish()
  }

  func auditStartAndCancelUnderlyingSocket() async throws {
    let conn = nwConnection
    let q = DispatchQueue(label: "pass2.audit.nw.cancel")
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
      let settled = Pass2Box<Bool>(false)
      conn.stateUpdateHandler = { state in
        switch state {
        case .ready:
          conn.cancel()
        case .cancelled:
          conn.stateUpdateHandler = nil
          let shouldResume = settled.withLock { done -> Bool in
            if done { return false }
            done = true
            return true
          }
          if shouldResume {
            cont.resume()
          }
        case let .failed(err):
          conn.stateUpdateHandler = nil
          let shouldResume = settled.withLock { done -> Bool in
            if done { return false }
            done = true
            return true
          }
          if shouldResume {
            cont.resume(throwing: err)
          }
        case let .waiting(err):
          conn.stateUpdateHandler = nil
          conn.cancel()
          let shouldResume = settled.withLock { done -> Bool in
            if done { return false }
            done = true
            return true
          }
          if shouldResume {
            cont.resume(throwing: err)
          }
        default:
          break
        }
      }
      conn.start(queue: q)
    }
  }
}

// MARK: - Pass 2 Transport Audit Regression Suite

/// Second-pass audit regression suite covering active `FirestoreTransport` findings
/// (`P1-01`..`P1-05`, `P2-01`..`P2-08`, and `P3-01`..`P3-06`).
final class Pass2TransportAuditTests: XCTestCase {
  // MARK: - P1-01 (TR-01): Superseded connect attempt failing newer connectWaiters

  func testP1_01_supersededConnectAttemptDoesNotFailNewerConnectWaiters() async throws {
    // Blackhole TLS server: accepts TCP and holds the socket open without replying to ClientHello
    // so each connect attempt stays suspended in establishNWConnection until cancelled or timeout.
    let server = try Pass2RawH2Server { sock in
      _ = sock.waitForEOF(timeoutSeconds: 6.0)
    }
    defer { server.stop() }

    for round in 0 ..< 6 {
      let baseAccepted = server.acceptedConnectionCount
      let transport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: "127.0.0.1",
          port: server.port,
          useTLS: true,
          keepaliveIntervalSeconds: nil,
          enablePathMonitor: false,
          connectTimeoutSeconds: 3.0
        )
      )

      try await withTransportShutdown(transport) {
        let task1 = Task {
          try await transport.ping(timeoutSeconds: 5.0)
        }
        let firstAccepted = await pass2WaitUntil(timeoutSeconds: 1.5) {
          server.acceptedConnectionCount >= baseAccepted + 1
        }
        XCTAssertTrue(firstAccepted, "Round \(round): conn1 did not reach loopback server")

        // Alternate superseding conn1 via cancelConnectWaiter (even) and cancelInFlightConnect
        // via handleNetworkTransition (odd).
        var recycleTask: Task<Void, Never>?
        if round % 2 == 0 {
          task1.cancel()
        } else {
          recycleTask = Task {
            await transport.handleNetworkTransition(reachable: false, interfaceChanged: false)
          }
        }

        _ = try await withAuditTimeout(seconds: 2.0, description: "P1-01 task1 unwind") {
          _ = await task1.result
        }

        // Immediately start a fresh connect attempt (conn2) while conn1 unwinds through
        // runConnectAttempt's catch block and awaits conn1.shutdown().
        let task2Error = Pass2Box<(any Error)?>(nil)
        let task2 = Task {
          do {
            _ = try await transport.ping(timeoutSeconds: 5.0)
          } catch {
            task2Error.set(error)
          }
        }

        let secondAccepted = await pass2WaitUntil(timeoutSeconds: 1.5) {
          server.acceptedConnectionCount >= baseAccepted + 2
        }
        try await Task.sleep(nanoseconds: 120_000_000)

        let prematureError = task2Error.get()
        task2.cancel()
        _ = await task2.value
        if let recycleTask {
          await recycleTask.value
        }

        XCTAssertTrue(secondAccepted, "Round \(round): conn2 did not reach loopback server")
        XCTAssertNil(
          prematureError,
          "Round \(round): Superseded conn1 catch block aborted conn2's waiter with "
            + "\(String(describing: prematureError))"
        )
      }
    }
  }

  // MARK: - P1-02 (TR-02): sendData & openStream cancellation framing and RST_STREAM

  func testP1_02_sendDataCancellationResetsBidiStreamAndOpenStreamCancellationSendsRstStream()
    async throws {
    // Subcase A: Cancelling a bidi stream send() after partial DATA emission must reset the stream
    // with RST_STREAM(CANCEL) so subsequent sends cannot write a new gRPC prefix mid-message.
    let bidiSockBox = Pass2Box<Pass2RawH2Socket?>(nil)
    let bidiReceivedDataBytes = Pass2Box<Int>(0)
    let bidiRstFrames = Pass2Box<[(sid: UInt32, code: UInt32)]>([])

    let bidiServer = try Pass2RawH2Server { sock in
      bidiSockBox.set(sock)
      guard sock.readClientPreface() else { return }
      sock.sendSettings([(0x4, 1024)])
      while let frame = sock.readFrame() {
        switch frame.type {
        case Pass2RawH2Wire.typeSettings where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case Pass2RawH2Wire.typePing where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case Pass2RawH2Wire.typeData where frame.streamID == 1:
          bidiReceivedDataBytes.withLock { $0 += frame.payload.count }
        case Pass2RawH2Wire.typeRstStream where frame.payload.count == 4:
          let code = Pass2RawH2Wire.decodeUInt32BE(frame.payload, offset: 0)
          bidiRstFrames.withLock { $0.append((frame.streamID, code)) }
        default:
          break
        }
      }
    }
    defer { bidiServer.stop() }

    let bidiTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: bidiServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )

    try await withTransportShutdown(bidiTransport) {
      _ = try await withAuditTimeout(seconds: 2.0, description: "P1-02A initial ping") {
        try await bidiTransport.ping(timeoutSeconds: 1.5)
      }
      let bidi = try await bidiTransport.openBidiStream(
        path: "/test/PartialCancelBidi",
        metadata: GRPCMetadata()
      )

      let sendTask = Task {
        try await bidi.send(Data(repeating: 0xAA, count: 8192))
      }
      let sentPartial = await pass2WaitUntil(timeoutSeconds: 1.5) {
        bidiReceivedDataBytes.get() >= 1024
      }
      XCTAssertTrue(sentPartial, "Client did not emit initial 1024-byte DATA chunk before pausing")
      try await Task.sleep(nanoseconds: 20_000_000)

      sendTask.cancel()
      let sendResult = try await withAuditTimeout(seconds: 2.0, description: "P1-02A cancel send") {
        await sendTask.result
      }
      switch sendResult {
      case .success:
        XCTFail("Cancelled partial send() must throw CancellationError")
      case let .failure(err):
        XCTAssertTrue(err is CancellationError, "Expected CancellationError, got \(err)")
      }

      if let sock = bidiSockBox.get() {
        sock.writeAll(Pass2RawH2Wire.windowUpdateFrame(streamID: 0, increment: 65535))
        sock.writeAll(Pass2RawH2Wire.windowUpdateFrame(streamID: 1, increment: 65535))
      }
      _ = try await withAuditTimeout(seconds: 2.0, description: "P1-02A flush ping") {
        try await bidiTransport.ping(timeoutSeconds: 1.5)
      }

      XCTAssertTrue(
        bidiRstFrames.get().contains(where: { $0.sid == 1 && $0.code == 0x8 }),
        "Cancelling send() after partial DATA must send RST_STREAM(0x8) on stream 1; got "
          + "\(bidiRstFrames.get())"
      )

      var secondSendThrew = false
      do {
        try await withAuditTimeout(seconds: 1.5, description: "P1-02A post-cancel send") {
          try await bidi.send(Data("corrupting-second-frame".utf8))
        }
      } catch {
        secondSendThrew = true
      }
      XCTAssertTrue(
        secondSendThrew,
        "Stream must be closed after partial-write cancellation so subsequent send() cannot "
          + "corrupt gRPC framing"
      )
    }

    // Subcase B: Cancelling openServerStream() while blocked in initial sendData after HEADERS
    // was sent must transmit RST_STREAM(CANCEL) for both 0-byte and partial-DATA stalls.
    for initialWindow: UInt32 in [0, 1024] {
      let sawHeaders = Pass2Box<Bool>(false)
      let receivedBytes = Pass2Box<Int>(0)
      let openRstFrames = Pass2Box<[(sid: UInt32, code: UInt32)]>([])

      let openServer = try Pass2RawH2Server { sock in
        guard sock.readClientPreface() else { return }
        sock.sendSettings([(0x4, initialWindow)])
        while let frame = sock.readFrame() {
          switch frame.type {
          case Pass2RawH2Wire.typeSettings where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
            sock.sendSettingsAck()
          case Pass2RawH2Wire.typePing where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
            sock.sendPingAck(frame.payload)
          case Pass2RawH2Wire.typeHeaders where frame.streamID == 1:
            sawHeaders.set(true)
          case Pass2RawH2Wire.typeData where frame.streamID == 1:
            receivedBytes.withLock { $0 += frame.payload.count }
          case Pass2RawH2Wire.typeRstStream where frame.payload.count == 4:
            let code = Pass2RawH2Wire.decodeUInt32BE(frame.payload, offset: 0)
            openRstFrames.withLock { $0.append((frame.streamID, code)) }
          default:
            break
          }
        }
      }
      defer { openServer.stop() }

      let openTransport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: "127.0.0.1",
          port: openServer.port,
          useTLS: false,
          keepaliveIntervalSeconds: nil,
          enablePathMonitor: false
        )
      )

      try await withTransportShutdown(openTransport) {
        _ = try await withAuditTimeout(seconds: 2.0, description: "P1-02B initial ping") {
          try await openTransport.ping(timeoutSeconds: 1.5)
        }

        let openTask = Task {
          try await openTransport.openServerStream(
            path: "/test/OpenCancelWindow\(initialWindow)",
            request: Data(repeating: 0xBB, count: 4096),
            metadata: GRPCMetadata()
          )
        }

        let reachedStall = await pass2WaitUntil(timeoutSeconds: 1.5) {
          sawHeaders.get() && receivedBytes.get() >= Int(initialWindow)
        }
        XCTAssertTrue(
          reachedStall,
          "openServerStream (window=\(initialWindow)) did not transmit HEADERS before stalling"
        )
        try await Task.sleep(nanoseconds: 20_000_000)

        openTask.cancel()
        _ = try await withAuditTimeout(seconds: 2.0, description: "P1-02B cancel openStream") {
          _ = await openTask.result
        }

        _ = try await withAuditTimeout(seconds: 2.0, description: "P1-02B flush ping") {
          try await openTransport.ping(timeoutSeconds: 1.5)
        }

        XCTAssertTrue(
          openRstFrames.get().contains(where: { $0.sid == 1 && $0.code == 0x8 }),
          "Cancelling openStream (window=\(initialWindow)) after HEADERS must send "
            + "RST_STREAM(0x8); got \(openRstFrames.get())"
        )
      }
    }
  }

  // MARK: - P1-03 (TR-03): Write-turn FIFO handoff preventing writer barging

  func testP1_03_writeTurnHandoffPreventsHalfCloseAndSendBarging() async throws {
    // Subcase A: A halfClose() arriving immediately as send1 releases the write turn must not
    // barge ahead of an earlier queued send2 and fail it with "Cannot send DATA after halfClose".
    let sockBoxA = Pass2Box<Pass2RawH2Socket?>(nil)
    let stream1DataA = Pass2Box<Data>(Data())
    let stream1EndedA = Pass2Box<Bool>(false)

    let serverA = try Pass2RawH2Server { sock in
      sockBoxA.set(sock)
      guard sock.readClientPreface() else { return }
      sock.sendSettings([(0x4, 1024)])
      while let frame = sock.readFrame() {
        switch frame.type {
        case Pass2RawH2Wire.typeSettings where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case Pass2RawH2Wire.typePing where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case Pass2RawH2Wire.typeData where frame.streamID == 1:
          stream1DataA.withLock { $0.append(frame.payload) }
          if (frame.flags & Pass2RawH2Wire.flagEndStream) != 0 {
            stream1EndedA.set(true)
          }
        default:
          break
        }
      }
    }
    defer { serverA.stop() }

    let connA = try HTTP2Connection(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: serverA.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )

    try await withConnectionShutdown(connA) {
      try await withAuditTimeout(seconds: 2.0, description: "P1-03A connect") {
        try await connA.connect()
        _ = try await connA.sendPing(timeoutSeconds: 1.5)
      }
      let handle = try await connA.openStream(
        path: "/test/BargeHalfClose",
        metadata: GRPCMetadata(),
        initialPayload: nil,
        endStreamAfterInitial: false
      )

      let msg1 = Data(repeating: 0x11, count: 1024) // 1029 framed bytes: 1024 + 5
      let msg2 = Data("queued-before-halfclose".utf8)

      let send1Task = Task(priority: .medium) {
        try await connA.sendMessage(streamID: handle.streamID, payload: msg1, endStream: false)
      }
      let send1Paused = await pass2WaitUntilAsync(timeoutSeconds: 1.5) {
        await connA.auditWindowWaiterCount() == 1
      }
      XCTAssertTrue(send1Paused, "send1 did not pause in waitForSendWindow")

      let send2Task = Task(priority: .medium) {
        try await connA.sendMessage(streamID: handle.streamID, payload: msg2, endStream: false)
      }
      let send2Queued = await pass2WaitUntilAsync(timeoutSeconds: 1.5) {
        await connA.auditWriteWaiterCount(streamID: handle.streamID) == 1
      }
      XCTAssertTrue(send2Queued, "send2 did not queue in writeWaiters")

      let h0Started = Pass2Box<Bool>(false)
      let h0Release = Pass2Box<Bool>(false)
      let h1Started = Pass2Box<Bool>(false)
      let h1Release = Pass2Box<Bool>(false)
      let h2Started = Pass2Box<Bool>(false)
      let h2Release = Pass2Box<Bool>(false)
      defer {
        h0Release.set(true)
        h1Release.set(true)
        h2Release.set(true)
      }

      // Step the actor mailbox so halfClose lands directly behind send1's final rawSend resume and
      // ahead of send2's resumed writeWaiter continuation.
      let hold0 = Task(priority: .medium) {
        await connA.auditHoldActor(started: h0Started, release: h0Release)
      }
      let gotH0 = await pass2WaitUntil(timeoutSeconds: 1.5) { h0Started.get() }
      XCTAssertTrue(gotH0)

      let sockA = try XCTUnwrap(sockBoxA.get())
      sockA.writeAll(Pass2RawH2Wire.windowUpdateFrame(streamID: 1, increment: 65535))
      try await Task.sleep(nanoseconds: 25_000_000)

      let hold1 = Task(priority: .medium) {
        await connA.auditHoldActor(started: h1Started, release: h1Release)
      }
      try await Task.sleep(nanoseconds: 10_000_000)
      h0Release.set(true)
      await hold0.value

      let gotH1 = await pass2WaitUntil(timeoutSeconds: 1.5) { h1Started.get() }
      XCTAssertTrue(gotH1)

      let hold2 = Task(priority: .medium) {
        await connA.auditHoldActor(started: h2Started, release: h2Release)
      }
      try await Task.sleep(nanoseconds: 10_000_000)
      h1Release.set(true)
      await hold1.value

      let gotH2 = await pass2WaitUntil(timeoutSeconds: 1.5) { h2Started.get() }
      XCTAssertTrue(gotH2)

      let gotSend1Bytes = await pass2WaitUntil(timeoutSeconds: 1.5) {
        stream1DataA.get().count >= 1029
      }
      XCTAssertTrue(gotSend1Bytes, "Server did not receive final 5 bytes of send1")
      try await Task.sleep(nanoseconds: 20_000_000)

      let halfCloseTask = Task(priority: .medium) {
        try await connA.halfClose(streamID: handle.streamID)
      }
      try await Task.sleep(nanoseconds: 15_000_000)
      h2Release.set(true)
      await hold2.value

      try await withAuditTimeout(seconds: 2.0, description: "P1-03A send1/send2/halfClose") {
        try await send1Task.value
        try await halfCloseTask.value
      }

      let send2Result = try await withAuditTimeout(seconds: 2.0, description: "P1-03A send2") {
        await send2Task.result
      }
      switch send2Result {
      case .success:
        break
      case let .failure(err):
        XCTFail("halfClose() barged ahead of queued send2 and failed it with: \(err)")
      }

      let sawEnd = await pass2WaitUntil(timeoutSeconds: 1.5) { stream1EndedA.get() }
      XCTAssertTrue(sawEnd, "Server did not observe END_STREAM on stream 1")

      var buf = GRPCFrameBuffer()
      buf.append(stream1DataA.get())
      var decoded: [Data] = []
      while let msg = try buf.decodeNext(maxMessageBytes: 1024 * 1024) {
        decoded.append(msg.payload)
      }
      XCTAssertEqual(
        decoded,
        [msg1, msg2],
        "Server must receive [msg1, msg2] intact before END_STREAM without halfClose barging"
      )
    }

    // Subcase B: A newly arriving send3 must not barge ahead of an earlier queued send2.
    let sockBoxB = Pass2Box<Pass2RawH2Socket?>(nil)
    let stream1DataB = Pass2Box<Data>(Data())
    let stream1EndedB = Pass2Box<Bool>(false)

    let serverB = try Pass2RawH2Server { sock in
      sockBoxB.set(sock)
      guard sock.readClientPreface() else { return }
      sock.sendSettings([(0x4, 1024)])
      while let frame = sock.readFrame() {
        switch frame.type {
        case Pass2RawH2Wire.typeSettings where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case Pass2RawH2Wire.typePing where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case Pass2RawH2Wire.typeData where frame.streamID == 1:
          stream1DataB.withLock { $0.append(frame.payload) }
          if (frame.flags & Pass2RawH2Wire.flagEndStream) != 0 {
            stream1EndedB.set(true)
          }
        default:
          break
        }
      }
    }
    defer { serverB.stop() }

    let connB = try HTTP2Connection(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: serverB.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )

    try await withConnectionShutdown(connB) {
      try await withAuditTimeout(seconds: 2.0, description: "P1-03B connect") {
        try await connB.connect()
        _ = try await connB.sendPing(timeoutSeconds: 1.5)
      }
      let handle = try await connB.openStream(
        path: "/test/BargeSendFIFO",
        metadata: GRPCMetadata(),
        initialPayload: nil,
        endStreamAfterInitial: false
      )

      let msg1 = Data(repeating: 0x31, count: 1024)
      let msg2 = Data("batch-2-earlier".utf8)
      let msg3 = Data("batch-3-later".utf8)

      let send1Task = Task(priority: .medium) {
        try await connB.sendMessage(streamID: handle.streamID, payload: msg1, endStream: false)
      }
      let send1Paused = await pass2WaitUntilAsync(timeoutSeconds: 1.5) {
        await connB.auditWindowWaiterCount() == 1
      }
      XCTAssertTrue(send1Paused)

      let send2Task = Task(priority: .medium) {
        try await connB.sendMessage(streamID: handle.streamID, payload: msg2, endStream: false)
      }
      let send2Queued = await pass2WaitUntilAsync(timeoutSeconds: 1.5) {
        await connB.auditWriteWaiterCount(streamID: handle.streamID) == 1
      }
      XCTAssertTrue(send2Queued)

      let h0Started = Pass2Box<Bool>(false)
      let h0Release = Pass2Box<Bool>(false)
      let h1Started = Pass2Box<Bool>(false)
      let h1Release = Pass2Box<Bool>(false)
      let h2Started = Pass2Box<Bool>(false)
      let h2Release = Pass2Box<Bool>(false)
      defer {
        h0Release.set(true)
        h1Release.set(true)
        h2Release.set(true)
      }

      let hold0 = Task(priority: .medium) {
        await connB.auditHoldActor(started: h0Started, release: h0Release)
      }
      let gotH0B = await pass2WaitUntil(timeoutSeconds: 1.5) { h0Started.get() }
      XCTAssertTrue(gotH0B)

      let sockB = try XCTUnwrap(sockBoxB.get())
      sockB.writeAll(Pass2RawH2Wire.windowUpdateFrame(streamID: 1, increment: 65535))
      try await Task.sleep(nanoseconds: 25_000_000)

      let hold1 = Task(priority: .medium) {
        await connB.auditHoldActor(started: h1Started, release: h1Release)
      }
      try await Task.sleep(nanoseconds: 10_000_000)
      h0Release.set(true)
      await hold0.value
      let gotH1B = await pass2WaitUntil(timeoutSeconds: 1.5) { h1Started.get() }
      XCTAssertTrue(gotH1B)

      let hold2 = Task(priority: .medium) {
        await connB.auditHoldActor(started: h2Started, release: h2Release)
      }
      try await Task.sleep(nanoseconds: 10_000_000)
      h1Release.set(true)
      await hold1.value
      let gotH2B = await pass2WaitUntil(timeoutSeconds: 1.5) { h2Started.get() }
      XCTAssertTrue(gotH2B)

      let gotSend1BytesB = await pass2WaitUntil(timeoutSeconds: 1.5) {
        stream1DataB.get().count >= 1029
      }
      XCTAssertTrue(gotSend1BytesB)
      try await Task.sleep(nanoseconds: 20_000_000)

      let send3Task = Task(priority: .medium) {
        try await connB.sendMessage(streamID: handle.streamID, payload: msg3, endStream: false)
      }
      try await Task.sleep(nanoseconds: 15_000_000)
      h2Release.set(true)
      await hold2.value

      try await withAuditTimeout(seconds: 2.0, description: "P1-03B send1/send2/send3") {
        try await send1Task.value
        try await send2Task.value
        try await send3Task.value
        try await connB.halfClose(streamID: handle.streamID)
      }

      let sawEndB = await pass2WaitUntil(timeoutSeconds: 1.5) { stream1EndedB.get() }
      XCTAssertTrue(sawEndB)
      var buf = GRPCFrameBuffer()
      buf.append(stream1DataB.get())
      var decoded: [Data] = []
      while let msg = try buf.decodeNext(maxMessageBytes: 1024 * 1024) {
        decoded.append(msg.payload)
      }
      XCTAssertEqual(
        decoded,
        [msg1, msg2, msg3],
        "send3 barged ahead of queued send2, violating per-stream FIFO ordering"
      )
    }
  }

  // MARK: - P1-04 (TR-04): System proxy resolution (ExceptionsList, HTTPS vs HTTP, auth, SOCKS5)

  // EPHEMERAL: `configureSystemProxyIfNeeded`, `parseProxyEndpoint`, and `matchesProxyException`
  // are currently `private` in `HTTP2Connection.swift` and read global OS proxy settings directly.
  // Replace with behavioral unit tests once Part 2 exposes an `internal` settings-injected proxy
  // resolution seam (e.g. `resolveProxy(forBareHost:port:useTLS:settings:)`).
  func testP1_04_systemProxyResolutionUsesCFNetworkExceptionsCredentialsAndSOCKS5() throws {
    let transportDir = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreTransport")
    let combinedSource = try pass2SwiftFiles(under: transportDir)
      .map { try String(contentsOf: $0, encoding: .utf8) }
      .joined(separator: "\n")

    XCTAssertTrue(
      combinedSource.contains("CFNetworkCopyProxiesForURL"),
      "Proxy resolution must use CFNetworkCopyProxiesForURL to enforce Apple ExceptionsList "
        + "(169.254/16, CIDR, .domain, 192.168.*, host:port) and macOS HTTPS vs HTTP proxy rules"
    )
    XCTAssertTrue(
      combinedSource.contains("applyCredential"),
      "Proxy resolution must apply kCFProxyUsernameKey/kCFProxyPasswordKey via applyCredential"
    )
    XCTAssertTrue(
      combinedSource.contains("socksv5Proxy"),
      "Proxy resolution must map kCFProxyTypeSOCKS to ProxyConfiguration(socksv5Proxy:)"
    )
    XCTAssertTrue(
      combinedSource.contains("inet_pton"),
      "Loopback proxy bypass must canonicalize IPv4/IPv6 loopback literals via inet_pton "
        + "(covering 127.0.0.0/8, ::1, ::ffff:127.0.0.0/104)"
    )
  }

  // MARK: - P1-05 (TR-05): Connection demotion across await isClosed vs shutdown/recycle

  func testP1_05_connectionDemotionAcrossIsClosedDoesNotEscapeShutdownOrRecycle() async throws {
    // Subcase A: Demoting an unusable connection across `await existing.isClosed` must not allow
    // `transport.shutdown()` to skip closing it and leave it alive in `drainingConnections`.
    try await runDemotionRace(mode: .shutdown)

    // Subcase B: Same demotion window racing with `handleNetworkTransition(reachable: false, ...)`
    // (`recycleAllConnections`) must still close the demoted connection.
    try await runDemotionRace(mode: .recycle)
  }

  private enum DemotionRaceMode: Sendable {
    case shutdown
    case recycle
  }

  private func runDemotionRace(mode: DemotionRaceMode) async throws {
    let sockBox = Pass2Box<Pass2RawH2Socket?>(nil)
    let server = try Pass2RawH2Server { sock in
      if sock.connIndex == 1 {
        sockBox.set(sock)
      }
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case Pass2RawH2Wire.typeSettings where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case Pass2RawH2Wire.typePing where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case Pass2RawH2Wire.typeHeaders:
          sock.writeAll(Pass2RawH2Wire.initialOKHeadersFrame(streamID: frame.streamID))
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

    let stream1 = try await withAuditTimeout(seconds: 2.0, description: "P1-05 open stream1") {
      try await transport.openBidiStream(path: "/test/HoldOpen", metadata: GRPCMetadata())
    }
    let conn1 = try XCTUnwrap(pass2ReflectedActiveConnection(transport))

    // Graceful GOAWAY(lastStreamID: 1, NO_ERROR) makes conn1 unusable while keeping stream 1 alive
    // so conn1.isClosed stays false.
    let sock1 = try XCTUnwrap(sockBox.get())
    sock1.writeAll(Pass2RawH2Wire.goawayFrame(lastStreamID: 1, errorCode: 0))
    let conn1Draining = await pass2WaitUntilAsync(timeoutSeconds: 1.5) {
      let usable = await conn1.isUsable
      let closed = await conn1.isClosed
      return !usable && !closed
    }
    XCTAssertTrue(conn1Draining, "conn1 did not enter draining (!isUsable && !isClosed) state")

    let h0Started = Pass2Box<Bool>(false)
    let h0Release = Pass2Box<Bool>(false)
    let h1Started = Pass2Box<Bool>(false)
    let h1Release = Pass2Box<Bool>(false)
    defer {
      h0Release.set(true)
      h1Release.set(true)
    }

    // Hold conn1 so ensureConnection()'s `await existing.isUsable` returns false, clears
    // `activeConnection = nil`, and then suspends at `await existing.isClosed` behind hold1.
    let hold0 = Task(priority: .medium) {
      await conn1.auditHoldActor(started: h0Started, release: h0Release)
    }
    let gotH0 = await pass2WaitUntil(timeoutSeconds: 1.5) { h0Started.get() }
    XCTAssertTrue(gotH0)

    let callerTask = Task(priority: .medium) {
      _ = try? await transport.ping(timeoutSeconds: 2.0)
    }
    try await Task.sleep(nanoseconds: 25_000_000)

    let hold1 = Task(priority: .medium) {
      await conn1.auditHoldActor(started: h1Started, release: h1Release)
    }
    try await Task.sleep(nanoseconds: 10_000_000)
    h0Release.set(true)
    await hold0.value

    let gotH1 = await pass2WaitUntil(timeoutSeconds: 1.5) { h1Started.get() }
    XCTAssertTrue(gotH1)
    try await Task.sleep(nanoseconds: 25_000_000)

    // Run shutdown() or recycleAllConnections() while conn1 is mid-demotion.
    let teardownTask = Task(priority: .medium) {
      switch mode {
      case .shutdown:
        await transport.shutdown()
      case .recycle:
        await transport.handleNetworkTransition(reachable: false, interfaceChanged: false)
      }
    }
    try await Task.sleep(nanoseconds: 60_000_000)
    h1Release.set(true)
    await hold1.value

    try await withAuditTimeout(seconds: 2.0, description: "P1-05 teardown & caller completion") {
      await teardownTask.value
      await callerTask.value
    }

    let conn1Closed = await conn1.isClosed
    let drainingCount = pass2ReflectedDrainingConnectionCount(transport)
    let serverIdle = await pass2WaitUntil(timeoutSeconds: 0.4) {
      server.activeConnectionCount == 0
    }

    // Clean up unconditionally so RED failures do not leak sockets/tasks.
    await stream1.cancel()
    await conn1.shutdown()
    await transport.shutdown()

    let label = (mode == .shutdown) ? "shutdown()" : "recycleAllConnections()"
    XCTAssertTrue(
      conn1Closed,
      "Demoted conn1 escaped \(label) across await existing.isClosed and remained open"
    )
    XCTAssertEqual(
      drainingCount,
      0,
      "Demoted conn1 must not be appended back into drainingConnections after \(label)"
    )
    if mode == .shutdown {
      XCTAssertTrue(
        serverIdle,
        "All TCP sockets must close after shutdown(); remaining active: "
          + "\(server.activeConnectionCount)"
      )
    }
  }

  // MARK: - P2-01 (TR-06): Transport deinit without shutdown() leaks HTTP2Connection

  func testP2_01_deallocatingTransportWithoutShutdownClosesAndReleasesHTTP2Connection()
    async throws {
    let server = try Pass2RawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        if frame.type == Pass2RawH2Wire.typeSettings
          && (frame.flags & Pass2RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == Pass2RawH2Wire.typePing
          && (frame.flags & Pass2RawH2Wire.flagAck) == 0 {
          sock.sendPingAck(frame.payload)
        }
      }
    }
    defer { server.stop() }

    let (weakTransport, weakConn) = try await pass2MakeConnectedAndDrop(port: server.port)

    let released = await pass2WaitUntil(timeoutSeconds: 1.5) {
      weakTransport.get() == nil
        && weakConn.get() == nil
        && server.activeConnectionCount == 0
    }

    XCTAssertNil(weakTransport.get(), "NWConnectionHTTP2Transport should deallocate when dropped")
    XCTAssertNil(
      weakConn.get(),
      "Deallocating NWConnectionHTTP2Transport without shutdown() leaked HTTP2Connection via "
        + "readLoopTask/keepaliveTask"
    )
    XCTAssertTrue(
      released && server.activeConnectionCount == 0,
      "Dropping NWConnectionHTTP2Transport without shutdown() must close its TCP socket; "
        + "active sockets: \(server.activeConnectionCount)"
    )
  }

  // MARK: - P2-02 (TR-07): rawSend write error tears down HTTP2Connection

  func testP2_02_rawSendErrorTearsDownHTTP2ConnectionAndClearsIsUsable() async throws {
    let server = try Pass2RawH2Server { sock in
      _ = sock.waitForEOF(timeoutSeconds: 4.0)
    }
    defer { server.stop() }

    let conn = try HTTP2Connection(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: server.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )

    try await withConnectionShutdown(conn) {
      // Start and cancel the underlying NWConnection without starting runReadLoop so only rawSend's
      // own error handler can mark the connection closed and unusable.
      try await withAuditTimeout(seconds: 2.0, description: "P2-02 start+cancel NWConnection") {
        try await conn.auditStartAndCancelUnderlyingSocket()
      }
      let closedBefore = await conn.isClosed
      let usableBefore = await conn.isUsable
      XCTAssertFalse(closedBefore)
      XCTAssertTrue(usableBefore)

      var rawSendThrew = false
      do {
        try await withAuditTimeout(seconds: 2.0, description: "P2-02 rawSend on cancelled socket") {
          try await conn.rawSend(Data("hello".utf8))
        }
      } catch {
        rawSendThrew = true
      }
      XCTAssertTrue(rawSendThrew, "rawSend on a cancelled NWConnection must throw")

      let closedAfter = await conn.isClosed
      let usableAfter = await conn.isUsable
      XCTAssertTrue(
        closedAfter,
        "rawSend failure must tear down HTTP2Connection (isClosed must become true)"
      )
      XCTAssertFalse(
        usableAfter,
        "rawSend failure must clear isUsable so transport stops routing RPCs onto the broken socket"
      )
    }
  }

  // MARK: - P2-03 (TR-08): waitForStreamSlot thundering herd & post-wakeup cancellation

  func testP2_03_waitForStreamSlotAvoidsThunderingHerdAndHonorsCancellationAfterWakeup()
    async throws {
    // Subcase A: Freeing 1 stream slot when 5 waiters are queued must wake only 1 waiter (leaving
    // 4 parked), not pop all 5 waiters in an O(N^2) thundering herd.
    let serverA = try Pass2RawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings([(0x3, 1)])
      while let frame = sock.readFrame() {
        if frame.type == Pass2RawH2Wire.typeSettings
          && (frame.flags & Pass2RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == Pass2RawH2Wire.typePing
          && (frame.flags & Pass2RawH2Wire.flagAck) == 0 {
          sock.sendPingAck(frame.payload)
        }
      }
    }
    defer { serverA.stop() }

    let connA = try HTTP2Connection(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: serverA.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )

    try await withConnectionShutdown(connA) {
      try await withAuditTimeout(seconds: 2.0, description: "P2-03A connect") {
        try await connA.connect()
        _ = try await connA.sendPing(timeoutSeconds: 1.5)
      }
      let s1 = try await connA.openStream(
        path: "/test/Slot1",
        metadata: GRPCMetadata(),
        initialPayload: nil,
        endStreamAfterInitial: false
      )

      var waiters: [Task<HTTP2StreamHandle, any Error>] = []
      for i in 0 ..< 5 {
        waiters.append(
          Task {
            try await connA.openStream(
              path: "/test/Waiter\(i)",
              metadata: GRPCMetadata(),
              initialPayload: nil,
              endStreamAfterInitial: false
            )
          }
        )
      }
      let allQueued = await pass2WaitUntilAsync(timeoutSeconds: 1.5) {
        await connA.auditStreamSlotWaiterCount() == 5
      }
      XCTAssertTrue(allQueued, "Expected 5 waiters parked in streamSlotWaiters")

      let remaining = await connA.auditFinishStreamAndSnapshotWaiterCount(streamID: s1.streamID)
      for w in waiters {
        w.cancel()
      }
      for w in waiters {
        _ = await w.result
      }

      XCTAssertEqual(
        remaining,
        4,
        "Freeing 1 stream slot with 5 queued waiters must wake only 1 waiter (4 remaining), "
          + "got \(remaining) remaining"
      )
    }

    // Subcase B: A waiter cancelled after wakeNextStreamSlotWaiterIfAvailable() popped it (before
    // it re-enters the actor) must throw CancellationError without sending HEADERS and must hand
    // the freed slot to the next queued waiter.
    let observedPaths = Pass2Box<[String]>([])
    let serverB = try Pass2RawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings([(0x3, 1)])
      var decoder = HPACKDecoder()
      while let frame = sock.readFrame() {
        switch frame.type {
        case Pass2RawH2Wire.typeSettings where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case Pass2RawH2Wire.typePing where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case Pass2RawH2Wire.typeHeaders:
          if let decoded = try? decoder.decodeHeaderBlock(frame.payload),
             let path = decoded.first(where: { $0.name == ":path" })?.value {
            observedPaths.withLock { $0.append(path) }
          }
        default:
          break
        }
      }
    }
    defer { serverB.stop() }

    let connB = try HTTP2Connection(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: serverB.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )

    try await withConnectionShutdown(connB) {
      try await withAuditTimeout(seconds: 2.0, description: "P2-03B connect") {
        try await connB.connect()
        _ = try await connB.sendPing(timeoutSeconds: 1.5)
      }
      let s1 = try await connB.openStream(
        path: "/test/Slot1B",
        metadata: GRPCMetadata(),
        initialPayload: nil,
        endStreamAfterInitial: false
      )

      let waiter1 = Task(priority: .medium) {
        try await connB.openStream(
          path: "/test/CancelledAfterWakeup",
          metadata: GRPCMetadata(),
          initialPayload: nil,
          endStreamAfterInitial: false
        )
      }
      let waiter1Queued = await pass2WaitUntilAsync(timeoutSeconds: 1.5) {
        await connB.auditStreamSlotWaiterCount() == 1
      }
      XCTAssertTrue(waiter1Queued)

      let waiter2 = Task(priority: .medium) {
        try await connB.openStream(
          path: "/test/HealthySecondWaiter",
          metadata: GRPCMetadata(),
          initialPayload: nil,
          endStreamAfterInitial: false
        )
      }
      let waiter2Queued = await pass2WaitUntilAsync(timeoutSeconds: 1.5) {
        await connB.auditStreamSlotWaiterCount() == 2
      }
      XCTAssertTrue(waiter2Queued)

      // Finish stream 1 (waking waiter1) and cancel waiter1 synchronously before waiter1 re-enters
      // waitForStreamSlot().
      await connB.auditFinishStreamAndRunSynchronously(streamID: s1.streamID) {
        waiter1.cancel()
      }

      let waiter1Result = try await withAuditTimeout(
        seconds: 2.0,
        description: "P2-03B waiter1 cancelled after wakeup"
      ) {
        await waiter1.result
      }
      switch waiter1Result {
      case let .success(leakedHandle):
        await leakedHandle.cancel()
        waiter2.cancel()
        _ = await waiter2.result
        XCTFail(
          "waitForStreamSlot() ignored cancellation after wakeup and opened stream "
            + "\(leakedHandle.streamID)"
        )
      case let .failure(err):
        XCTAssertTrue(err is CancellationError, "Expected CancellationError, got \(err)")
        let h2 = try await withAuditTimeout(
          seconds: 2.0,
          description: "P2-03B waiter2 receives slot after waiter1 cancellation"
        ) {
          try await waiter2.value
        }
        _ = try await connB.sendPing(timeoutSeconds: 1.5)
        await h2.cancel()
      }

      let paths = observedPaths.get()
      XCTAssertFalse(
        paths.contains("/test/CancelledAfterWakeup"),
        "Cancelled stream slot waiter must never transmit HEADERS; observed paths: \(paths)"
      )
      XCTAssertTrue(
        paths.contains("/test/HealthySecondWaiter"),
        "Next queued waiter must inherit the freed stream slot after cancelled waiter unwinds"
      )
    }
  }

  // MARK: - P2-04 (TR-09): Exhausted stream IDs auto-shutdown after last stream completes

  func testP2_04_streamIDsExhaustedConnectionAutoShutsDownWhenLastStreamCompletes() async throws {
    // Path A: Remote stream completion (`finishStream`) on stream 0x7FFF_FFFF triggers shutdown.
    let serverA = try Pass2RawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case Pass2RawH2Wire.typeSettings where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case Pass2RawH2Wire.typePing where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case Pass2RawH2Wire.typeHeaders:
          sock.sendUnaryOK(streamID: frame.streamID)
        default:
          break
        }
      }
    }
    defer { serverA.stop() }

    let connA = try HTTP2Connection(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: serverA.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )

    try await withConnectionShutdown(connA) {
      try await withAuditTimeout(seconds: 2.0, description: "P2-04A connect") {
        try await connA.connect()
        _ = try await connA.sendPing(timeoutSeconds: 1.5)
      }
      await connA.auditSetNextStreamID(0x7FFF_FFFF)

      let handle = try await connA.openStream(
        path: "/test/FinalStreamFinish",
        metadata: GRPCMetadata(),
        initialPayload: Data("hi".utf8),
        endStreamAfterInitial: true
      )
      XCTAssertEqual(handle.streamID, 0x7FFF_FFFF)
      let exhausted = await connA.streamIDsExhausted
      XCTAssertTrue(exhausted)

      try await withAuditTimeout(seconds: 2.0, description: "P2-04A drain final stream") {
        for await ev in handle.incoming {
          if case .closed = ev { break }
        }
      }

      let closed = await pass2WaitUntilAsync(timeoutSeconds: 0.5) {
        await connA.isClosed
      }
      let socketClosed = await pass2WaitUntil(timeoutSeconds: 0.5) {
        serverA.activeConnectionCount == 0
      }
      XCTAssertTrue(
        closed,
        "Exhausted HTTP2Connection must auto-shutdown in finishStream when last stream completes"
      )
      XCTAssertTrue(socketClosed, "TCP socket must close after exhausted connection finishes")
    }

    // Path B: Local stream cancellation (`cancelStream`) on stream 0x7FFF_FFFF triggers shutdown.
    let serverB = try Pass2RawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        if frame.type == Pass2RawH2Wire.typeSettings
          && (frame.flags & Pass2RawH2Wire.flagAck) == 0 {
          sock.sendSettingsAck()
        } else if frame.type == Pass2RawH2Wire.typePing
          && (frame.flags & Pass2RawH2Wire.flagAck) == 0 {
          sock.sendPingAck(frame.payload)
        }
      }
    }
    defer { serverB.stop() }

    let connB = try HTTP2Connection(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: serverB.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )

    try await withConnectionShutdown(connB) {
      try await withAuditTimeout(seconds: 2.0, description: "P2-04B connect") {
        try await connB.connect()
        _ = try await connB.sendPing(timeoutSeconds: 1.5)
      }
      await connB.auditSetNextStreamID(0x7FFF_FFFF)

      let handle = try await connB.openStream(
        path: "/test/FinalStreamCancel",
        metadata: GRPCMetadata(),
        initialPayload: nil,
        endStreamAfterInitial: false
      )
      XCTAssertEqual(handle.streamID, 0x7FFF_FFFF)

      await handle.cancel()

      let closed = await pass2WaitUntilAsync(timeoutSeconds: 0.5) {
        await connB.isClosed
      }
      let socketClosed = await pass2WaitUntil(timeoutSeconds: 0.5) {
        serverB.activeConnectionCount == 0
      }
      XCTAssertTrue(
        closed,
        "Exhausted HTTP2Connection must auto-shutdown in cancelStream when last stream cancels"
      )
      XCTAssertTrue(socketClosed, "TCP socket must close after exhausted connection cancels")
    }
  }

  // MARK: - P2-05 (TR-10): RFC 9113 idle-stream frames & server-initiated even HEADERS

  func testP2_05_idleStreamFramesAndServerInitiatedHeadersRejectedWithGoawayProtocolError()
    async throws {
    let cases: [(name: String, frame: Data, forbidRstStreamID: UInt32?)] = [
      (
        "idle RST_STREAM on stream 9",
        Pass2RawH2Wire.rstStreamFrame(streamID: 9, errorCode: 0x8),
        nil
      ),
      (
        "idle DATA on stream 9",
        Pass2RawH2Wire.frame(
          type: Pass2RawH2Wire.typeData,
          flags: 0,
          streamID: 9,
          payload: Data("idle-data".utf8)
        ),
        nil
      ),
      (
        "idle WINDOW_UPDATE(0) on stream 9",
        Pass2RawH2Wire.windowUpdateFrame(streamID: 9, increment: 0),
        9
      ),
      (
        "idle WINDOW_UPDATE(100) on stream 9",
        Pass2RawH2Wire.windowUpdateFrame(streamID: 9, increment: 100),
        nil
      ),
      (
        "server-initiated even HEADERS on stream 2",
        Pass2RawH2Wire.frame(
          type: Pass2RawH2Wire.typeHeaders,
          flags: Pass2RawH2Wire.flagEndHeaders,
          streamID: 2,
          payload: Data([0x88])
        ),
        nil
      ),
    ]

    for testCase in cases {
      let injectedFrame = testCase.frame
      let goawayErrors = Pass2Box<[UInt32]>([])
      let rstFrames = Pass2Box<[(sid: UInt32, code: UInt32)]>([])

      let server = try Pass2RawH2Server { sock in
        guard sock.readClientPreface() else { return }
        sock.sendSettings()
        while let frame = sock.readFrame() {
          switch frame.type {
          case Pass2RawH2Wire.typeSettings where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
            sock.sendSettingsAck()
          case Pass2RawH2Wire.typePing where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
            sock.sendPingAck(frame.payload)
          case Pass2RawH2Wire.typeHeaders where frame.streamID == 1:
            // Inject the illegal idle-stream frame immediately ahead of unaryOK so an unfixed
            // client that ignores it succeeds while a fixed client tears down with PROTOCOL_ERROR.
            sock.writeAll(injectedFrame)
            sock.sendUnaryOK(streamID: 1)
          case Pass2RawH2Wire.typeGoaway where frame.payload.count >= 8:
            let errCode = Pass2RawH2Wire.decodeUInt32BE(frame.payload, offset: 4)
            goawayErrors.withLock { $0.append(errCode) }
          case Pass2RawH2Wire.typeRstStream where frame.payload.count == 4:
            let errCode = Pass2RawH2Wire.decodeUInt32BE(frame.payload, offset: 0)
            rstFrames.withLock { $0.append((frame.streamID, errCode)) }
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

      try await withTransportShutdown(transport) {
        _ = try await withAuditTimeout(seconds: 2.0, description: "P2-05 initial ping") {
          try await transport.ping(timeoutSeconds: 1.5)
        }

        do {
          _ = try await withAuditTimeout(seconds: 2.0, description: "P2-05 \(testCase.name)") {
            try await transport.unaryCall(
              path: "/test/IdleStreamGuard",
              request: Data(),
              metadata: GRPCMetadata()
            )
          }
          XCTFail(
            "Case '\(testCase.name)' must tear down the connection with PROTOCOL_ERROR instead of "
              + "ignoring the idle-stream frame and completing unaryCall (rst=\(rstFrames.get()))"
          )
        } catch is AuditTimeoutError {
          XCTFail("Case '\(testCase.name)' timed out instead of rejecting idle-stream frame")
        } catch {
          // Expected connection teardown on PROTOCOL_ERROR.
        }

        // Wait briefly for server read loop to observe any best-effort GOAWAY or illegal
        // RST_STREAM.
        _ = await pass2WaitUntil(timeoutSeconds: 0.25) {
          server.activeConnectionCount == 0
        }
        let observedGoaways = goawayErrors.get()
        if !observedGoaways.isEmpty {
          XCTAssertTrue(
            observedGoaways.contains(0x1),
            "Case '\(testCase.name)' emitted GOAWAY without PROTOCOL_ERROR(0x1): \(observedGoaways)"
          )
        }
        if let forbiddenSID = testCase.forbidRstStreamID {
          XCTAssertFalse(
            rstFrames.get().contains(where: { $0.sid == forbiddenSID }),
            "Case '\(testCase.name)' must NOT send illegal RST_STREAM on idle stream "
              + "\(forbiddenSID) (RFC 9113 §6.4)"
          )
        }
      }
    }

    // Positive control: frames on an already-closed odd stream (< nextStreamID) must be ignored
    // without tearing down the connection.
    let closedStreamServer = try Pass2RawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case Pass2RawH2Wire.typeSettings where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case Pass2RawH2Wire.typePing where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case Pass2RawH2Wire.typeHeaders where frame.streamID == 1:
          sock.sendUnaryOK(streamID: 1)
          // Send late RST_STREAM and DATA for previously-opened closed odd stream 1.
          sock.writeAll(Pass2RawH2Wire.rstStreamFrame(streamID: 1, errorCode: 0x0))
          sock.writeAll(
            Pass2RawH2Wire.frame(
              type: Pass2RawH2Wire.typeData,
              flags: 0,
              streamID: 1,
              payload: Data("late".utf8)
            )
          )
        default:
          break
        }
      }
    }
    defer { closedStreamServer.stop() }

    let closedStreamTransport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: closedStreamServer.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )

    try await withTransportShutdown(closedStreamTransport) {
      _ = try await withAuditTimeout(seconds: 2.0, description: "P2-05 control unary") {
        try await closedStreamTransport.unaryCall(
          path: "/test/ClosedStreamControl",
          request: Data(),
          metadata: GRPCMetadata()
        )
      }
      _ = try await withAuditTimeout(seconds: 2.0, description: "P2-05 control post-late PING") {
        try await closedStreamTransport.ping(timeoutSeconds: 1.5)
      }
    }
  }

  // MARK: - P2-06 (TR-11): HTTP2Connection.init host/port validation & ::ffff: IPv6 TLS parity

  func testP2_06_http2ConnectionInitRejectsInvalidPortEmptyHostNULAndZoneID() throws {
    let invalidConfigs: [(label: String, host: String, port: UInt16, useTLS: Bool)] = [
      ("port 0 (h2c)", "127.0.0.1", 0, false),
      ("port 0 (TLS)", "firestore.googleapis.com", 0, true),
      ("empty host (h2c)", "", 8080, false),
      ("empty host (TLS)", "", 443, true),
      ("empty brackets (h2c)", "[]", 8080, false),
      ("empty brackets (TLS)", "[]", 443, true),
      ("embedded NUL (TLS)", "firestore\0.googleapis.com", 443, true),
      ("IPv6 zone ID (TLS)", "fe80::1%en0", 443, true),
      ("bracketed IPv6 zone ID (TLS)", "[fe80::1%en0]", 443, true),
    ]

    for item in invalidConfigs {
      let cfg = HTTP2TransportConfiguration(
        host: item.host,
        port: item.port,
        useTLS: item.useTLS,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
      XCTAssertThrowsError(
        try HTTP2Connection(configuration: cfg),
        "HTTP2Connection.init must reject \(item.label)"
      )
    }

    // Valid endpoints must continue to initialize cleanly.
    XCTAssertNoThrow(
      try HTTP2Connection(
        configuration: HTTP2TransportConfiguration(
          host: "127.0.0.1",
          port: 8080,
          useTLS: false,
          keepaliveIntervalSeconds: nil,
          enablePathMonitor: false
        )
      )
    )
    XCTAssertNoThrow(
      try HTTP2Connection(
        configuration: HTTP2TransportConfiguration(
          host: "[::1]",
          port: 8080,
          useTLS: false,
          keepaliveIntervalSeconds: nil,
          enablePathMonitor: false
        )
      )
    )
  }

  // EPHEMERAL: `makeTLSOptions` is `private` and no internal `tlsHostName(for:)` helper exists yet.
  // Replace with direct unit tests (`"::ffff:127.0.0.1" -> "::ffff:7f00:1"`) once Part 2 exposes
  // `internal static func tlsHostName(for bareHost: String) throws -> String`.
  func testP2_06_ipv4MappedIPv6TLSRewriteForSecPolicyCreateSSL() throws {
    let transportDir = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreTransport")
    let combinedSource = try pass2SwiftFiles(under: transportDir)
      .map { try String(contentsOf: $0, encoding: .utf8) }
      .joined(separator: "\n")
    let http2ConnURL = transportDir.appendingPathComponent("HTTP2Connection.swift")
    let connSource = try String(contentsOf: http2ConnURL, encoding: .utf8)

    XCTAssertTrue(
      combinedSource.contains("AF_INET6") && combinedSource.contains("inet_pton"),
      "HTTP2Connection must rewrite IPv4-mapped IPv6 literals (e.g. ::ffff:127.0.0.1 -> "
        + "::ffff:7f00:1) via AF_INET6 inet_pton before SecPolicyCreateSSL, matching shipping C++ "
        + "grpc_tls_credentials_provider_apple.mm:64-88"
    )
    XCTAssertFalse(
      connSource.contains("SecPolicyCreateSSL(true, bareHost as CFString)"),
      "SecPolicyCreateSSL must receive a validated/rewritten TLS host name rather than raw bareHost"
    )
  }

  // MARK: - P2-07 (TR-12): ConnectivityMonitor duplicate offline transitions

  func testP2_07_connectivityMonitorSuppressesDuplicateOfflineTransitionsOnInterfaceChanges()
    async throws {
    let delivered = Pass2Box<[NetworkTransition]>([])
    let monitor = ConnectivityMonitor(label: "pass2.p2_07.connectivity")

    await monitor.startForTesting { transition in
      delivered.withLock { $0.append(transition) }
    }

    // Baseline online Wi-Fi (no transition emitted).
    await monitor.yieldSnapshotForTesting(.init(isSatisfied: true, interfaceRawSet: [1]))
    // Lose connectivity while Wi-Fi interface flag is still transiently present.
    await monitor.yieldSnapshotForTesting(.init(isSatisfied: false, interfaceRawSet: [1]))
    // Still unsatisfied while interface flags change ({wifi} -> {} -> {cellular}).
    await monitor.yieldSnapshotForTesting(.init(isSatisfied: false, interfaceRawSet: []))
    await monitor.yieldSnapshotForTesting(.init(isSatisfied: false, interfaceRawSet: [2]))
    // Recover connectivity on cellular.
    await monitor.yieldSnapshotForTesting(.init(isSatisfied: true, interfaceRawSet: [2]))

    let sawRecovery = await pass2WaitUntil(timeoutSeconds: 2.0) {
      delivered.get().contains(NetworkTransition(isReachable: true, interfaceChanged: false))
    }
    await monitor.stop()

    XCTAssertTrue(sawRecovery, "ConnectivityMonitor did not deliver final recovery transition")
    XCTAssertEqual(
      delivered.get(),
      [
        NetworkTransition(isReachable: false, interfaceChanged: false),
        NetworkTransition(isReachable: true, interfaceChanged: false),
      ],
      "Interface flag changes while path remains unsatisfied must not emit duplicate offline "
        + "transitions"
    )
  }

  // MARK: - P2-08 (TR-13): Receive backpressure vs documented DECISIONS.md trade-off

  // EPHEMERAL: P2-08 (TR-13) allows resolving either by implementing consumer-driven HTTP/2 stream
  // WINDOW_UPDATE backpressure or by explicitly documenting the unbounded AsyncStream trade-off in
  // DECISIONS.md.
  func testP2_08_receiveBackpressureEnforcedOrDocumentedInDecisions() async throws {
    let decisionsURL = AuditPaths.swiftRewriteRoot.appendingPathComponent("DECISIONS.md")
    let decisionsText = (try? String(contentsOf: decisionsURL, encoding: .utf8)) ?? ""
    let lowerDecisions = decisionsText.lowercased()
    let documentedInDecisions = lowerDecisions.contains("backpressure")
      && (lowerDecisions.contains("window_update") || lowerDecisions.contains("asyncstream"))
    if documentedInDecisions {
      return
    }

    // Not documented as an intentional trade-off in DECISIONS.md: verify consumer-driven stream
    // receive backpressure (no eager stream-level WINDOW_UPDATE while consumer is not reading).
    let stream1WindowUpdates = Pass2Box<Int>(0)
    let server = try Pass2RawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case Pass2RawH2Wire.typeSettings where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case Pass2RawH2Wire.typePing where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case Pass2RawH2Wire.typeHeaders where frame.streamID == 1:
          sock.writeAll(Pass2RawH2Wire.initialOKHeadersFrame(streamID: 1))
          let msg = Pass2RawH2Wire.grpcFrame(Data(repeating: 0x55, count: 16000))
          for _ in 0 ..< 8 {
            sock.sendFrame(
              type: Pass2RawH2Wire.typeData,
              flags: 0,
              streamID: 1,
              payload: msg
            )
          }
        case Pass2RawH2Wire.typeWindowUpdate where frame.streamID == 1:
          stream1WindowUpdates.withLock { $0 += 1 }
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

    try await withTransportShutdown(transport) {
      let bidi = try await withAuditTimeout(seconds: 2.0, description: "P2-08 open bidi") {
        try await transport.openBidiStream(path: "/test/Backpressure", metadata: GRPCMetadata())
      }
      // Intentionally do NOT iterate `bidi.incoming`; flush with PING after 128 KiB arrives.
      try await Task.sleep(nanoseconds: 100_000_000)
      _ = try await withAuditTimeout(seconds: 2.0, description: "P2-08 flush ping") {
        try await transport.ping(timeoutSeconds: 1.5)
      }
      await bidi.cancel()

      XCTAssertEqual(
        stream1WindowUpdates.get(),
        0,
        "HTTP2Connection eagerly sent \(stream1WindowUpdates.get()) stream WINDOW_UPDATE frames "
          + "while consumer read 0 messages (and DECISIONS.md does not document this trade-off)"
      )
    }
  }

  // MARK: - P3-01 (TR-15): Non-TLS connect errors with useTLS == true

  func testP3_01_nonTLSConnectErrorsWithUseTLSTrueMapToConnectionClosedNotTLSFailed()
    async throws {
    // Subcase A: ECONNREFUSED with useTLS == true must map to .connectionClosed, not .tlsFailed.
    let closedPort = try pass2MakeClosedLocalPort()
    let refusedConn = try HTTP2Connection(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: closedPort,
        useTLS: true,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false,
        connectTimeoutSeconds: 2.0
      )
    )

    try await withConnectionShutdown(refusedConn) {
      do {
        try await withAuditTimeout(seconds: 2.0, description: "P3-01A ECONNREFUSED with useTLS") {
          try await refusedConn.connect()
        }
        XCTFail("Connecting to a closed local port must throw")
      } catch let err as TransportError {
        if case .connectionClosed = err {
          // Expected mapping for POSIX ECONNREFUSED.
        } else {
          XCTFail(
            "ECONNREFUSED with useTLS: true must map to TransportError.connectionClosed, got \(err)"
          )
        }
      } catch {
        XCTFail("Expected TransportError.connectionClosed, got \(error)")
      }
    }

    // Subcase B: A genuine TLS handshake protocol error with useTLS == true must still map to
    // TransportError.tlsFailed.
    let nonTLSServer = try Pass2RawH2Server { sock in
      guard sock.readExact(1, timeoutSeconds: 2.0) != nil else { return }
      sock.writeAll(Data("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n".utf8))
      _ = sock.waitForEOF(timeoutSeconds: 2.0)
    }
    defer { nonTLSServer.stop() }

    let badTLSConn = try HTTP2Connection(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: nonTLSServer.port,
        useTLS: true,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false,
        connectTimeoutSeconds: 2.0
      )
    )

    try await withConnectionShutdown(badTLSConn) {
      do {
        try await withAuditTimeout(seconds: 2.0, description: "P3-01B real TLS error") {
          try await badTLSConn.connect()
        }
        XCTFail("Connecting TLS to a plaintext HTTP/1.1 peer must throw")
      } catch let err as TransportError {
        guard case .tlsFailed = err else {
          XCTFail("Genuine TLS handshake error must still map to .tlsFailed, got \(err)")
          return
        }
      } catch {
        XCTFail("Expected TransportError.tlsFailed, got \(error)")
      }
    }
  }

  // MARK: - P3-02 (TR-16): connect() re-checks !isClosed after await rawSend(initBytes)

  func testP3_02_connectRechecksIsClosedAfterRawSendInitBytes() async throws {
    let sawPreface = Pass2Box<Bool>(false)
    let server = try Pass2RawH2Server { sock in
      if sock.readClientPreface(timeoutSeconds: 3.0) {
        sawPreface.set(true)
      }
      sock.sendSettings()
      _ = sock.waitForEOF(timeoutSeconds: 3.0)
    }
    defer { server.stop() }

    let conn = try HTTP2Connection(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: server.port,
        useTLS: false,
        keepaliveIntervalSeconds: 30.0,
        enablePathMonitor: false
      )
    )

    try await withConnectionShutdown(conn) {
      let h0Started = Pass2Box<Bool>(false)
      let h0Release = Pass2Box<Bool>(false)
      let h1Started = Pass2Box<Bool>(false)
      let h1Release = Pass2Box<Bool>(false)
      let h2Started = Pass2Box<Bool>(false)
      let h2Release = Pass2Box<Bool>(false)
      let h3Started = Pass2Box<Bool>(false)
      defer {
        h0Release.set(true)
        h1Release.set(true)
        h2Release.set(true)
      }

      // Single-step conn.connect() past establishNWConnection() and into rawSend(initBytes), then
      // run shutdown() synchronously after initBytes succeeds on NWConnection but before connect()
      // resumes from rawSend(initBytes).
      let hold0 = Task(priority: .medium) {
        await conn.auditHoldActor(started: h0Started, release: h0Release)
      }
      let gotH0 = await pass2WaitUntil(timeoutSeconds: 1.5) { h0Started.get() }
      XCTAssertTrue(gotH0)

      let connectTask = Task(priority: .medium) {
        try await conn.connect()
      }
      try await Task.sleep(nanoseconds: 10_000_000)

      let hold1 = Task(priority: .medium) {
        await conn.auditHoldActor(started: h1Started, release: h1Release)
      }
      try await Task.sleep(nanoseconds: 10_000_000)
      h0Release.set(true)
      await hold0.value
      let gotH1 = await pass2WaitUntil(timeoutSeconds: 1.5) { h1Started.get() }
      XCTAssertTrue(gotH1)

      // Wait for NWConnection to finish TCP handshake and enqueue completeConnect() ahead of hold2.
      let accepted = await pass2WaitUntil(timeoutSeconds: 1.5) {
        server.acceptedConnectionCount >= 1
      }
      XCTAssertTrue(accepted)
      try await Task.sleep(nanoseconds: 25_000_000)

      let hold2 = Task(priority: .medium) {
        await conn.auditHoldActor(started: h2Started, release: h2Release)
      }
      try await Task.sleep(nanoseconds: 10_000_000)
      h1Release.set(true)
      await hold1.value
      let gotH2 = await pass2WaitUntil(timeoutSeconds: 1.5) { h2Started.get() }
      XCTAssertTrue(gotH2)

      // Queue hold3 behind connect()'s post-establishNWConnection turn so hold3 runs while
      // connect() is suspended inside rawSend(initBytes).
      let hold3 = Task(priority: .medium) {
        await conn.auditHoldUntilConditionAndShutdown(
          started: h3Started,
          condition: { sawPreface.get() },
          settleMillis: 25,
          maxSeconds: 2.0
        )
      }
      try await Task.sleep(nanoseconds: 10_000_000)
      h2Release.set(true)
      await hold2.value

      let prefaceSentBeforeShutdown = try await withAuditTimeout(
        seconds: 2.5,
        description: "P3-02 hold3 wait for preface and shutdown"
      ) {
        await hold3.value
      }
      XCTAssertTrue(
        prefaceSentBeforeShutdown,
        "Expected client preface to arrive at server before hold3 invoked shutdown()"
      )

      let connectResult = try await withAuditTimeout(
        seconds: 2.0,
        description: "P3-02 connect() completion"
      ) {
        await connectTask.result
      }
      switch connectResult {
      case .success:
        XCTFail(
          "HTTP2Connection.connect() returned normally on an already-closed connection after "
            + "await rawSend(initBytes)"
        )
      case let .failure(err):
        if case TransportError.connectionClosed = err {
          // Expected error.
        } else {
          XCTFail("Expected TransportError.connectionClosed, got \(err)")
        }
      }

      let hasBackgroundTasks = await conn.auditHasBackgroundTasks()
      XCTAssertFalse(
        hasBackgroundTasks,
        "connect() must not spawn readLoopTask or keepaliveTask when closed during rawSend"
      )
    }
  }

  // MARK: - P3-03 (TR-17): GOAWAY(0xC INADEQUATE_SECURITY) maps to .permissionDenied

  func testP3_03_goawayInadequateSecurityMapsToPermissionDenied() async throws {
    let server = try Pass2RawH2Server { sock in
      guard sock.readClientPreface() else { return }
      sock.sendSettings()
      while let frame = sock.readFrame() {
        switch frame.type {
        case Pass2RawH2Wire.typeSettings where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendSettingsAck()
        case Pass2RawH2Wire.typePing where (frame.flags & Pass2RawH2Wire.flagAck) == 0:
          sock.sendPingAck(frame.payload)
        case Pass2RawH2Wire.typeHeaders where frame.streamID == 1:
          sock.writeAll(
            Pass2RawH2Wire.goawayFrame(
              lastStreamID: 0,
              errorCode: 0xC,
              debug: "inadequate_security"
            )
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

    try await withTransportShutdown(transport) {
      let bidi = try await withAuditTimeout(seconds: 2.0, description: "P3-03 open bidi") {
        try await transport.openBidiStream(path: "/test/GoawaySec", metadata: GRPCMetadata())
      }
      let closedStatus = try await withAuditTimeout(
        seconds: 2.0,
        description: "P3-03 wait for GOAWAY(0xC) close"
      ) {
        var finalStatus: GRPCStatus?
        for await ev in bidi.incoming {
          if case let .closed(st) = ev {
            finalStatus = st
          }
        }
        return finalStatus
      }

      XCTAssertEqual(
        closedStatus?.code,
        .permissionDenied,
        "GOAWAY(0xC INADEQUATE_SECURITY) must map to .permissionDenied, got "
          + "\(String(describing: closedStatus))"
      )
    }
  }

  // MARK: - P3-04 (TR-18): Foreground reachability when offline & UIKit enablePathMonitor gating

  func testP3_04_willEnterForegroundDoesNotNotifyReachableWhenOfflineAndUIKitGating()
    async throws {
    // Subcase A (behavioral): `.willEnterForeground` with no active connection must NOT notify
    // `reachabilityObserver(true)` when last-known connectivity is offline.
    let observed = Pass2Box<[Bool]>([])
    let transport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: 8080,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )

    try await withTransportShutdown(transport) {
      await transport.setReachabilityObserver { reachable in
        observed.withLock { $0.append(reachable) }
      }

      await transport.handleNetworkTransition(reachable: false, interfaceChanged: false)
      XCTAssertEqual(observed.get(), [false])

      await transport.handleAppLifecycleEvent(.willEnterForeground)
      XCTAssertEqual(
        observed.get(),
        [false],
        "willEnterForeground must not invoke reachabilityObserver(true) while device is offline"
      )

      // Once connectivity recovers, foregrounding with no active connection may notify reachable.
      await transport.handleNetworkTransition(reachable: true, interfaceChanged: false)
      await transport.handleAppLifecycleEvent(.willEnterForeground)
      XCTAssertEqual(
        observed.get(),
        [false, true, true],
        "willEnterForeground should notify reachabilityObserver(true) when network is reachable"
      )

      // Subcase B: UIKit lifecycle observer registration must gate on `enablePathMonitor` just
      // like AppKit.
      #if canImport(UIKit) && !os(watchOS)
        XCTAssertEqual(
          pass2ReflectedLifecycleObserverCount(transport),
          0,
          "UIKit lifecycle observers must not register when enablePathMonitor is false"
        )
      #endif
    }

    #if !(canImport(UIKit) && !os(watchOS))
      // EPHEMERAL: The `#if canImport(UIKit) && !os(watchOS)` branch in
      // `installLifecycleObserversIfNeeded()` is not compiled on macOS test hosts; inspect the
      // source block directly to enforce parity with AppKit's `enablePathMonitor` guard.
      let transportURL = AuditPaths.swiftRewriteRoot
        .appendingPathComponent("Sources/FirestoreTransport/NWConnectionHTTP2Transport.swift")
      let source = try String(contentsOf: transportURL, encoding: .utf8)
      let fnRange = try XCTUnwrap(
        source.range(of: "func installLifecycleObserversIfNeeded()")
      )
      let afterFn = source[fnRange.lowerBound...]
      let appKitRange = try XCTUnwrap(afterFn.range(of: "#elseif canImport(AppKit)"))
      let uikitBlock = String(afterFn[..<appKitRange.lowerBound])
      XCTAssertTrue(
        uikitBlock.contains("configuration.enablePathMonitor"),
        "UIKit branch of installLifecycleObserversIfNeeded() must gate on "
          + "configuration.enablePathMonitor consistently with AppKit"
      )
    #endif
  }

  // MARK: - P3-05 (TR-19): Window update clamp, GRPCFrameBuffer shrink, header slice & dead field

  func testP3_05_transportHygieneWindowUpdateClampingFrameBufferShrinkHeaderSliceAndDeadField()
    throws {
    // Subcase A (behavioral): encodeWindowUpdate must clamp to 1...0x7FFF_FFFF so 0x8000_0000 and
    // non-positive values never produce a 0-increment WINDOW_UPDATE frame.
    let edgeCases: [(increment: Int, expected: UInt32)] = [
      (0x8000_0000, 0x7FFF_FFFF),
      (Int.max, 0x7FFF_FFFF),
      (0, 1),
      (-42, 1),
      (32768, 32768),
    ]
    for item in edgeCases {
      let frame = HTTP2FrameCodec.encodeWindowUpdate(streamID: 0, increment: item.increment)
      XCTAssertEqual(frame.count, 13)
      let rawVal = Pass2RawH2Wire.decodeUInt32BE(frame, offset: 9)
      XCTAssertEqual(
        rawVal & 0x8000_0000,
        0,
        "WINDOW_UPDATE reserved bit 31 must be 0 for increment=\(item.increment)"
      )
      XCTAssertGreaterThan(
        rawVal & 0x7FFF_FFFF,
        0,
        "WINDOW_UPDATE increment must never encode 0 (RFC 9113 §6.9) for input \(item.increment)"
      )
      XCTAssertEqual(
        rawVal,
        item.expected,
        "encodeWindowUpdate(increment: \(item.increment)) produced \(rawVal), expected "
          + "\(item.expected)"
      )
    }

    // Subcase B (behavioral): GRPCFrameBuffer must shrink an oversized backing array when
    // compacting after a large message even if pipelined trailing bytes keep readOffset < count.
    var buffer = GRPCFrameBuffer()
    let bigPayload = Data(repeating: 0xAB, count: 2 * 1024 * 1024)
    let bigFrame = try GRPCFraming.encode(bigPayload)
    let smallPayload = Data("hello-next".utf8) // 10 bytes
    let smallFrame = try GRPCFraming.encode(smallPayload) // 15 bytes

    buffer.append(bigFrame)
    buffer.append(Data(smallFrame.prefix(10))) // 10 pipelined unread bytes (< full frame)

    let capBefore = try XCTUnwrap(pass2ReflectedGRPCFrameBufferCapacity(buffer))
    XCTAssertGreaterThanOrEqual(capBefore, 2 * 1024 * 1024)

    let decodedBig = try buffer.decodeNext(maxMessageBytes: 4 * 1024 * 1024)
    XCTAssertEqual(decodedBig?.payload.count, bigPayload.count)
    XCTAssertEqual(buffer.unreadByteCount, 10)

    let capAfter = try XCTUnwrap(pass2ReflectedGRPCFrameBufferCapacity(buffer))
    XCTAssertLessThanOrEqual(
      capAfter,
      256 * 1024,
      "GRPCFrameBuffer retained \(capAfter) bytes of capacity after draining a 2 MiB message "
        + "with only 10 pipelined unread bytes remaining"
    )

    buffer.append(Data(smallFrame.dropFirst(10)))
    let decodedSmall = try buffer.decodeNext(maxMessageBytes: 4 * 1024 * 1024)
    XCTAssertEqual(decodedSmall?.payload, smallPayload)

    // Subcase C:
    // EPHEMERAL: `sendHeaderBlock` is `private` and currently only receives zero-based `Data` from
    // `HPACKEncoder.encode`. Inspect its body to ensure slicing is relative to `block.startIndex`.
    let streamsURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreTransport/HTTP2Connection+Streams.swift")
    let streamsSrc = try String(contentsOf: streamsURL, encoding: .utf8)
    let headerFnRange = try XCTUnwrap(streamsSrc.range(of: "func sendHeaderBlock("))
    let afterHeaderFn = streamsSrc[headerFnRange.lowerBound...]
    let sendDataRange = try XCTUnwrap(afterHeaderFn.range(of: "func sendData("))
    let sendHeaderBlockBody = String(afterHeaderFn[..<sendDataRange.lowerBound])
    XCTAssertTrue(
      sendHeaderBlockBody.contains("block.startIndex"),
      "sendHeaderBlock must slice `block` relative to `block.startIndex`/`block.endIndex`"
    )

    // Subcase D:
    // EPHEMERAL: Dead field removal (`PendingHeaderBlock.exceededCap`) cannot be tested
    // behaviorally because the field was unreachable.
    let connURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreTransport/HTTP2Connection.swift")
    let frameHandlingURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreTransport/HTTP2Connection+FrameHandling.swift")
    let connSrc = try String(contentsOf: connURL, encoding: .utf8)
    let frameHandlingSrc = try String(contentsOf: frameHandlingURL, encoding: .utf8)
    XCTAssertFalse(
      connSrc.contains("exceededCap") || frameHandlingSrc.contains("exceededCap"),
      "Dead `PendingHeaderBlock.exceededCap` field and branch must be removed"
    )
  }

  // MARK: - P3-06 (TR-20): DocC coverage on all public declarations in FirestoreTransport

  func testP3_06_firestoreTransportPublicDeclarationsHaveDocC() throws {
    let transportRoot = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreTransport")
    let declPattern = #"^\s*(?:(?:@[\w]+(?:\([^\)]*\))?\s+)*)(?:public|open)\s+"#
      + #"(?:(?:final|static|class|override|mutating|nonmutating|nonisolated|convenience|"#
      + #"required|indirect|weak|unowned)\s+)*"#
      + #"(class|struct|enum|protocol|actor|typealias|init|func|var|let|subscript)\b(.*)$"#
    let declRegex = try NSRegularExpression(pattern: declPattern)

    var totalDecls = 0
    var undocumented: [String] = []

    for fileURL in pass2SwiftFiles(under: transportRoot) {
      let content = try String(contentsOf: fileURL, encoding: .utf8)
      let lines = content.components(separatedBy: .newlines)
      for (idx, line) in lines.enumerated() {
        let nsRange = NSRange(line.startIndex ..< line.endIndex, in: line)
        guard declRegex.firstMatch(in: line, range: nsRange) != nil else { continue }
        totalDecls += 1

        var hasDoc = false
        var k = idx - 1
        while k >= 0 {
          let prev = lines[k].trimmingCharacters(in: .whitespaces)
          if prev.hasPrefix("///") || prev.hasPrefix("/**") || prev.hasSuffix("*/") {
            hasDoc = true
            break
          }
          if prev.isEmpty {
            break
          }
          if prev.hasPrefix("@") || prev.hasPrefix("// SAFETY:") {
            k -= 1
            continue
          }
          break
        }
        if !hasDoc {
          let trimmed = line.trimmingCharacters(in: .whitespaces)
          undocumented.append("\(fileURL.lastPathComponent):\(idx + 1): \(trimmed)")
        }
      }
    }

    XCTAssertGreaterThan(
      totalDecls,
      0,
      "Expected public declarations in Sources/FirestoreTransport"
    )
    XCTAssertTrue(
      undocumented.isEmpty,
      "All public declarations in Sources/FirestoreTransport must have DocC comments "
        + "(\(undocumented.count)/\(totalDecls) missing):\n\(undocumented.joined(separator: "\n"))"
    )
  }
}
