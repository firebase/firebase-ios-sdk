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

@testable import FirebaseFirestore
@testable import FirestoreCore
@testable import FirestoreTransport
import Foundation
import SwiftRewriteExceptionCatcher
import XCTest

// MARK: - Path Resolution

private final class AuditBundleLocatorToken {}

enum AuditPaths {
  /// Absolute URL of `Firestore/SwiftRewrite/`.
  static var swiftRewriteRoot: URL {
    // This file is at
    // `<repo>/Firestore/SwiftRewrite/Tests/UnitTests/Support/TestHelpers.swift`.
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
  }

  /// Absolute URL of `firebase-ios-sdk/`.
  static var firebaseIOSSDKRoot: URL {
    swiftRewriteRoot
      .deletingLastPathComponent()
      .deletingLastPathComponent()
  }

  /// Absolute URL of the `AuditCrashProbe` executable built alongside the test bundle.
  static var crashProbeExecutable: URL {
    let bundleProductsDir = Bundle(for: AuditBundleLocatorToken.self)
      .bundleURL
      .deletingLastPathComponent()
    let candidates = [
      bundleProductsDir.appendingPathComponent("AuditCrashProbe"),
      swiftRewriteRoot.appendingPathComponent(".build/debug/AuditCrashProbe"),
      swiftRewriteRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/AuditCrashProbe"),
      swiftRewriteRoot.appendingPathComponent(".build/x86_64-apple-macosx/debug/AuditCrashProbe"),
    ]
    for url in candidates where FileManager.default.isExecutableFile(atPath: url.path) {
      return url
    }
    return candidates[0]
  }
}

// MARK: - Bounded Timeout Helpers (Prevent Deadlocks/Hangs in Test Runner)

struct AuditTimeoutError: Error, LocalizedError, Sendable {
  let seconds: Double
  let description: String

  var errorDescription: String? {
    let suffix = description.isEmpty ? "" : ": \(description)"
    return "Operation timed out after \(seconds)s\(suffix)"
  }
}

private final class AuditTimeoutState<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<T, any Error>?

  init(_ continuation: CheckedContinuation<T, any Error>) {
    self.continuation = continuation
  }

  func resumeOnce(with result: Result<T, any Error>) {
    let cont: CheckedContinuation<T, any Error>? = lock.withLock {
      let c = continuation
      continuation = nil
      return c
    }
    cont?.resume(with: result)
  }
}

/// Runs `operation` with a hard wall-clock timeout that resumes immediately on expiry even if
/// `operation` is deadlocked inside an uncancellable continuation in unfixed production code.
func withAuditTimeout<T: Sendable>(seconds: Double = 2.0,
                                   description: String = "",
                                   operation: @escaping @Sendable () async throws
                                     -> T) async throws -> T {
  let nanos = UInt64(max(0.05, seconds) * 1_000_000_000)
  return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, any Error>) in
    let state = AuditTimeoutState(cont)
    let timeoutTask = Task {
      do {
        try await Task.sleep(nanoseconds: nanos)
        state.resumeOnce(with: .failure(AuditTimeoutError(
          seconds: seconds,
          description: description
        )))
      } catch {
        // Cancelled because `operation` finished before the deadline.
      }
    }
    let opTask = Task {
      do {
        let value = try await operation()
        timeoutTask.cancel()
        state.resumeOnce(with: .success(value))
      } catch {
        timeoutTask.cancel()
        state.resumeOnce(with: .failure(error))
      }
    }
    Task {
      _ = await timeoutTask.result
      opTask.cancel()
    }
  }
}

// MARK: - Crash-Probe Subprocess Runner

func assertCrashProbeExitsCleanly(_ probeName: String,
                                  extraArgs: [String] = [],
                                  extraEnvironment: [String: String] = [:],
                                  timeoutSeconds: Double = 5.0,
                                  file: StaticString = #filePath,
                                  line: UInt = #line) {
  let executable = AuditPaths.crashProbeExecutable
  guard FileManager.default.isExecutableFile(atPath: executable.path) else {
    XCTFail(
      "AuditCrashProbe executable missing at \(executable.path); build tests with `swift build --build-tests`",
      file: file,
      line: line
    )
    return
  }

  let process = Process()
  process.executableURL = executable
  process.arguments = [probeName] + extraArgs
  if !extraEnvironment.isEmpty {
    var env = ProcessInfo.processInfo.environment
    for (key, value) in extraEnvironment {
      env[key] = value
    }
    process.environment = env
  }
  let stdoutPipe = Pipe()
  let stderrPipe = Pipe()
  process.standardOutput = stdoutPipe
  process.standardError = stderrPipe

  let exitSemaphore = DispatchSemaphore(value: 0)
  process.terminationHandler = { _ in
    exitSemaphore.signal()
  }

  do {
    try process.run()
  } catch {
    XCTFail("Failed to launch AuditCrashProbe(\(probeName)): \(error)", file: file, line: line)
    return
  }

  let waitResult = exitSemaphore.wait(timeout: .now() + timeoutSeconds)
  if waitResult == .timedOut {
    process.terminate()
    _ = exitSemaphore.wait(timeout: .now() + 1.0)
    if process.isRunning {
      kill(process.processIdentifier, SIGKILL)
    }
    XCTFail(
      "AuditCrashProbe(\(probeName)) timed out after \(timeoutSeconds)s",
      file: file,
      line: line
    )
    return
  }

  let stdoutText = String(
    data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(),
    encoding: .utf8
  ) ?? ""
  let stderrText = String(
    data: stderrPipe.fileHandleForReading.readDataToEndOfFile(),
    encoding: .utf8
  ) ?? ""

  if process.terminationReason != .exit || process.terminationStatus != 0 {
    let reason = process.terminationReason == .uncaughtSignal
      ? "uncaught signal \(process.terminationStatus)"
      : "exit status \(process.terminationStatus)"
    XCTFail(
      "AuditCrashProbe(\(probeName)) failed (\(reason)). stdout=[\(stdoutText.trimmingCharacters(in: .whitespacesAndNewlines))] stderr=[\(stderrText.trimmingCharacters(in: .whitespacesAndNewlines))]",
      file: file,
      line: line
    )
  }
}

// MARK: - Objective-C Exception Catcher

func catchObjCException(_ block: @escaping () -> Void) -> NSError? {
  var error: NSError?
  let succeededWithoutException = fst_catch_objc_exception(block, &error)
  if !succeededWithoutException {
    return error ?? NSError(domain: "FSTObjCException", code: -1)
  }
  return nil
}

// MARK: - Temporary File Helper

func makeAuditTempSQLiteURL(prefix: String = "audit") -> URL {
  FileManager.default.temporaryDirectory
    .appendingPathComponent("\(prefix)-\(UUID().uuidString).sqlite")
}

// MARK: - Deterministic Manual Clock & RNG

/// Deterministic `FirestoreClock` that records requested sleeps and only wakes them when
/// `advance(byNanoseconds:)` crosses their deadline (or when the sleeping Task is cancelled).
final class AuditManualClock: FirestoreClock, @unchecked Sendable {
  private struct Waiter {
    let id: UInt64
    let deadlineNanos: UInt64
    let continuation: CheckedContinuation<Void, any Error>
  }

  private let lock = NSLock()
  private var currentNanos: UInt64
  private var nextWaiterID: UInt64 = 1
  private var waiters: [Waiter] = []
  private var _recordedSleepsNanos: [UInt64] = []

  init(initialEpochSeconds: TimeInterval = 1_700_000_000) {
    currentNanos = UInt64(initialEpochSeconds * 1_000_000_000)
  }

  func now() -> Date {
    lock.lock()
    let nanos = currentNanos
    lock.unlock()
    return Date(timeIntervalSince1970: Double(nanos) / 1_000_000_000.0)
  }

  var recordedSleepsNanos: [UInt64] {
    lock.lock()
    defer { lock.unlock() }
    return _recordedSleepsNanos
  }

  var pendingSleepCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return waiters.count
  }

  func sleep(nanoseconds: UInt64) async throws {
    try Task.checkCancellation()
    let registered: (id: UInt64, deadline: UInt64)? = lock.withLock {
      _recordedSleepsNanos.append(nanoseconds)
      if nanoseconds == 0 {
        return nil
      }
      let waiterID = nextWaiterID
      nextWaiterID &+= 1
      return (waiterID, currentNanos &+ nanoseconds)
    }
    guard let registered else { return }

    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
        let immediate: Result<Void, any Error>? = lock.withLock {
          if Task.isCancelled {
            return .failure(CancellationError())
          }
          if currentNanos >= registered.deadline {
            return .success(())
          }
          waiters.append(Waiter(
            id: registered.id,
            deadlineNanos: registered.deadline,
            continuation: cont
          ))
          return nil
        }
        if let immediate {
          cont.resume(with: immediate)
        }
      }
    } onCancel: {
      self.cancelWaiter(id: registered.id)
    }
  }

  private func cancelWaiter(id: UInt64) {
    lock.lock()
    guard let idx = waiters.firstIndex(where: { $0.id == id }) else {
      lock.unlock()
      return
    }
    let waiter = waiters.remove(at: idx)
    lock.unlock()
    waiter.continuation.resume(throwing: CancellationError())
  }

  func advance(byNanoseconds delta: UInt64) {
    lock.lock()
    currentNanos &+= delta
    let now = currentNanos
    var ready: [Waiter] = []
    var remaining: [Waiter] = []
    for w in waiters {
      if w.deadlineNanos <= now {
        ready.append(w)
      } else {
        remaining.append(w)
      }
    }
    waiters = remaining
    lock.unlock()
    for w in ready {
      w.continuation.resume()
    }
  }

  func advance(bySeconds seconds: Double) {
    advance(byNanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
  }

  func waitForPendingSleeps(atLeast count: Int, timeoutSeconds: Double = 1.0) async -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
      if pendingSleepCount >= count { return true }
      try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return pendingSleepCount >= count
  }
}

final class AuditFixedRandomSource: FirestoreRandomSource, @unchecked Sendable {
  private let lock = NSLock()
  private var values: [Double]
  private var index: Int = 0

  init(values: [Double] = [0.5]) {
    self.values = values.isEmpty ? [0.5] : values
  }

  func nextDouble() -> Double {
    lock.lock()
    defer { lock.unlock() }
    let value = values[index % values.count]
    index += 1
    return value
  }
}

// MARK: - Controllable Auth / AppCheck Providers

actor AuditAuthTokenProvider: FirestoreCore.AuthTokenProvider {
  typealias Handler = @Sendable (_ forceRefresh: Bool) async throws -> String?

  private var handler: Handler
  private(set) var calls: [Bool] = []
  private(set) var invalidateCount: Int = 0

  init(token: String? = "audit-token") {
    handler = { _ in token }
  }

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  func setHandler(_ handler: @escaping Handler) {
    self.handler = handler
  }

  func token(forceRefresh: Bool) async throws -> String? {
    calls.append(forceRefresh)
    return try await handler(forceRefresh)
  }

  func invalidateToken() async {
    invalidateCount += 1
  }
}

actor AuditAppCheckTokenProvider: FirestoreCore.AppCheckTokenProvider {
  typealias Handler = @Sendable (_ forceRefresh: Bool) async throws -> String?

  private var handler: Handler
  private(set) var calls: [Bool] = []
  private(set) var invalidateCount: Int = 0

  init(token: String? = "audit-app-check") {
    handler = { _ in token }
  }

  init(handler: @escaping Handler) {
    self.handler = handler
  }

  func setHandler(_ handler: @escaping Handler) {
    self.handler = handler
  }

  func token(forceRefresh: Bool) async throws -> String? {
    calls.append(forceRefresh)
    return try await handler(forceRefresh)
  }

  func invalidateToken() async {
    invalidateCount += 1
  }
}

// MARK: - Controllable Transport (Hooks for Send Errors, Delays, HalfClose, Cancel, Metadata)

actor AuditControllableTransport: FirestoreTransport {
  final class ControllableBidiStream: TransportBidiStream, @unchecked Sendable {
    let id: Int
    let path: String
    let metadata: GRPCMetadata
    let incoming: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let onSend: @Sendable (Int, String, Data) async throws -> Void
    private let onHalfClose: @Sendable (Int, String) async -> Void
    private let onCancel: @Sendable (Int, String) async -> Void

    init(id: Int,
         path: String,
         metadata: GRPCMetadata,
         onSend: @escaping @Sendable (Int, String, Data) async throws -> Void,
         onHalfClose: @escaping @Sendable (Int, String) async -> Void,
         onCancel: @escaping @Sendable (Int, String) async -> Void) {
      self.id = id
      self.path = path
      self.metadata = metadata
      self.onSend = onSend
      self.onHalfClose = onHalfClose
      self.onCancel = onCancel
      var captured: AsyncStream<TransportEvent>.Continuation!
      incoming = AsyncStream<TransportEvent> { cont in
        captured = cont
      }
      continuation = captured
    }

    func send(_ payload: Data) async throws {
      try await onSend(id, path, payload)
    }

    func halfClose() async {
      await onHalfClose(id, path)
    }

    func cancel() async {
      await onCancel(id, path)
      continuation.finish()
    }

    func push(_ event: TransportEvent) {
      continuation.yield(event)
      if case .closed = event {
        continuation.finish()
      }
    }

    func finishWithoutCloseEvent() {
      continuation.finish()
    }
  }

  final class ControllableServerStream: TransportServerStream, @unchecked Sendable {
    let incoming: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let onCancel: @Sendable () async -> Void

    init(events: [TransportEvent] = [], autoFinish: Bool = true,
         onCancel: @escaping @Sendable () async -> Void = {}) {
      self.onCancel = onCancel
      var captured: AsyncStream<TransportEvent>.Continuation!
      incoming = AsyncStream<TransportEvent> { cont in
        captured = cont
      }
      continuation = captured
      for event in events {
        captured.yield(event)
      }
      if autoFinish {
        captured.finish()
      }
    }

    func push(_ event: TransportEvent) {
      continuation.yield(event)
      if case .closed = event {
        continuation.finish()
      }
    }

    func cancel() async {
      await onCancel()
      continuation.finish()
    }
  }

  nonisolated let requiresWriteStreamHandshakeAck: Bool
  nonisolated let supportsAutoReconnect: Bool

  typealias OpenBidiHook = @Sendable (String, GRPCMetadata) async throws -> Void
  typealias SendHook = @Sendable (Int, String, Data) async throws -> Void
  typealias UnaryHook = @Sendable (String, Data, GRPCMetadata) async throws -> (
    response: Data, headers: GRPCMetadata, trailers: GRPCMetadata
  )
  typealias ServerStreamHook = @Sendable (String, Data, GRPCMetadata) async throws
    -> ControllableServerStream

  private var nextStreamID = 1
  private(set) var openedBidiStreams: [ControllableBidiStream] = []
  private(set) var openMetadataByPath: [String: [GRPCMetadata]] = [:]
  private(set) var sentPayloadsByPath: [String: [Data]] = [:]
  private(set) var halfClosedStreamIDs: [Int] = []
  private(set) var cancelledStreamIDs: [Int] = []
  private(set) var unaryCalls: [(path: String, request: Data, metadata: GRPCMetadata)] = []
  private(set) var serverStreamCalls: [(path: String, request: Data, metadata: GRPCMetadata)] = []
  private(set) var shutdownCount = 0

  private var openBidiHook: OpenBidiHook?
  private var sendHook: SendHook?
  private var unaryHook: UnaryHook?
  private var serverStreamHook: ServerStreamHook?

  init(requiresWriteStreamHandshakeAck: Bool = false,
       supportsAutoReconnect: Bool = false) {
    self.requiresWriteStreamHandshakeAck = requiresWriteStreamHandshakeAck
    self.supportsAutoReconnect = supportsAutoReconnect
  }

  func setOpenBidiHook(_ hook: OpenBidiHook?) { openBidiHook = hook }
  func setSendHook(_ hook: SendHook?) { sendHook = hook }
  func setUnaryHook(_ hook: UnaryHook?) { unaryHook = hook }
  func setServerStreamHook(_ hook: ServerStreamHook?) { serverStreamHook = hook }

  func openBidiStream(path: String,
                      metadata: GRPCMetadata) async throws -> any TransportBidiStream {
    openMetadataByPath[path, default: []].append(metadata)
    if let hook = openBidiHook {
      try await hook(path, metadata)
    }
    let id = nextStreamID
    nextStreamID += 1
    let stream = ControllableBidiStream(
      id: id,
      path: path,
      metadata: metadata,
      onSend: { [weak self] streamID, p, data in
        guard let self else { return }
        try await self.handleSend(streamID: streamID, path: p, data: data)
      },
      onHalfClose: { [weak self] streamID, _ in
        await self?.recordHalfClose(streamID: streamID)
      },
      onCancel: { [weak self] streamID, _ in
        await self?.recordCancel(streamID: streamID)
      }
    )
    openedBidiStreams.append(stream)
    return stream
  }

  func openServerStream(path: String,
                        request: Data,
                        metadata: GRPCMetadata) async throws -> any TransportServerStream {
    serverStreamCalls.append((path, request, metadata))
    if let hook = serverStreamHook {
      return try await hook(path, request, metadata)
    }
    throw TransportError.unimplemented("AuditControllableTransport.openServerStream not configured")
  }

  func unaryCall(path: String,
                 request: Data,
                 metadata: GRPCMetadata) async throws -> (
    response: Data,
    headers: GRPCMetadata,
    trailers: GRPCMetadata
  ) {
    unaryCalls.append((path, request, metadata))
    if let hook = unaryHook {
      return try await hook(path, request, metadata)
    }
    throw TransportError.unimplemented("AuditControllableTransport.unaryCall not configured")
  }

  func shutdown() async {
    shutdownCount += 1
    for s in openedBidiStreams {
      await s.cancel()
    }
  }

  func latestBidiStream(forPath path: String) -> ControllableBidiStream? {
    openedBidiStreams.last(where: { $0.path == path })
  }

  private func handleSend(streamID: Int, path: String, data: Data) async throws {
    sentPayloadsByPath[path, default: []].append(data)
    if let hook = sendHook {
      try await hook(streamID, path, data)
    }
  }

  private func recordHalfClose(streamID: Int) {
    halfClosedStreamIDs.append(streamID)
  }

  private func recordCancel(streamID: Int) {
    cancelledStreamIDs.append(streamID)
  }
}

/// Thread-safe value container shared across unit test suites.
final class TestLockedBox<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: Value

  init(_ initial: Value) {
    storage = initial
  }

  var value: Value {
    lock.lock()
    defer { lock.unlock() }
    return storage
  }

  func get() -> Value {
    value
  }

  func set(_ newValue: Value) {
    lock.lock()
    storage = newValue
    lock.unlock()
  }

  func mutate(_ body: (inout Value) -> Void) {
    lock.lock()
    body(&storage)
    lock.unlock()
  }

  @discardableResult
  func withLock<R>(_ body: (inout Value) -> R) -> R {
    lock.lock()
    defer { lock.unlock() }
    return body(&storage)
  }
}
