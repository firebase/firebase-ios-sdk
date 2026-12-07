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

import FirestoreTransport
import Foundation

/// Byte-level deterministic mock transport used by `JSONSpecOracleTests` and unit tests.
/// Spec tests inject serialized wire messages here so `WatchStream`, `WriteStream`,
/// `FirestoreSerializer`, and `RemoteStore` all execute their real production code paths.
public actor MockFirestoreTransport: FirestoreTransport {
  /// Actor-backed event channel supporting both fire-and-forget `push` and deterministic
  /// `pushAndWaitProcessed` (which resumes only after the consumer loop returns to `next()`,
  /// meaning the consumer's `await handle*Event(ev)` body has completed).
  private actor EventChannel {
    private var queue: [(TransportEvent, CheckedContinuation<Void, Never>?)] = []
    private var nextWaiter: CheckedContinuation<TransportEvent?, Never>?
    private var inFlightDoneWaiters: [CheckedContinuation<Void, Never>] = []
    private var finished = false
    private var closeInFlight = false

    func push(_ event: TransportEvent) {
      guard !finished else { return }
      let isClose: Bool = {
        if case .closed = event { return true }
        return false
      }()
      if let waiter = nextWaiter {
        nextWaiter = nil
        if isClose {
          finished = true
          closeInFlight = true
        }
        waiter.resume(returning: event)
      } else {
        queue.append((event, nil))
        if isClose { finished = true }
      }
    }

    func pushAndWaitProcessed(_ event: TransportEvent) async {
      guard !finished else { return }
      let isClose: Bool = {
        if case .closed = event { return true }
        return false
      }()
      await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        if let waiter = nextWaiter {
          nextWaiter = nil
          inFlightDoneWaiters.append(done)
          if isClose {
            finished = true
            closeInFlight = true
          }
          waiter.resume(returning: event)
        } else {
          queue.append((event, done))
          if isClose { finished = true }
        }
      }
    }

    func next() async -> TransportEvent? {
      // Returning to `next()` proves the consumer's `for await` loop body finished processing
      // the previous event.
      closeInFlight = false
      if !inFlightDoneWaiters.isEmpty {
        let waiters = inFlightDoneWaiters
        inFlightDoneWaiters.removeAll()
        for w in waiters {
          w.resume()
        }
      }

      if !queue.isEmpty {
        let (ev, done) = queue.removeFirst()
        if let done {
          inFlightDoneWaiters.append(done)
        }
        if case .closed = ev {
          closeInFlight = true
        }
        return ev
      }
      if finished {
        return nil
      }
      return await withCheckedContinuation { (cont: CheckedContinuation<TransportEvent?, Never>) in
        if !queue.isEmpty {
          let (ev, done) = queue.removeFirst()
          if let done {
            inFlightDoneWaiters.append(done)
          }
          if case .closed = ev {
            closeInFlight = true
          }
          cont.resume(returning: ev)
        } else if finished {
          cont.resume(returning: nil)
        } else {
          nextWaiter = cont
        }
      }
    }

    func finish(forceResumeInFlight: Bool = false) {
      finished = true
      if let waiter = nextWaiter {
        nextWaiter = nil
        waiter.resume(returning: nil)
      }
      for (_, done) in queue {
        done?.resume()
      }
      queue.removeAll()
      if (!closeInFlight || forceResumeInFlight) && !inFlightDoneWaiters.isEmpty {
        let waiters = inFlightDoneWaiters
        inFlightDoneWaiters.removeAll()
        for w in waiters {
          w.resume()
        }
      }
    }
  }

  public final class MockServerStream: TransportServerStream, Sendable {
    public let incoming: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation

    public init(events: [TransportEvent]) {
      var captured: AsyncStream<TransportEvent>.Continuation!
      incoming = AsyncStream<TransportEvent> { cont in
        captured = cont
      }
      continuation = captured
      for ev in events {
        captured.yield(ev)
      }
      captured.finish()
    }

    public func cancel() async {
      continuation.finish()
    }
  }

  public final class MockBidiStream: TransportBidiStream, Sendable {
    public let path: String
    public let metadata: GRPCMetadata
    public let incoming: AsyncStream<TransportEvent>

    private let channel: EventChannel
    private let onSend: @Sendable (Data) async -> Void
    private let onHalfClose: @Sendable () async -> Void
    private let onCancel: @Sendable () async -> Void

    init(path: String,
         metadata: GRPCMetadata,
         onSend: @escaping @Sendable (Data) async -> Void,
         onHalfClose: @escaping @Sendable () async -> Void,
         onCancel: @escaping @Sendable () async -> Void) {
      self.path = path
      self.metadata = metadata
      self.onSend = onSend
      self.onHalfClose = onHalfClose
      self.onCancel = onCancel
      let ch = EventChannel()
      channel = ch
      incoming = AsyncStream<TransportEvent>(
        unfolding: {
          await ch.next()
        },
        onCancel: {
          Task { await ch.finish(forceResumeInFlight: true) }
        }
      )
    }

    public func send(_ payload: Data) async throws {
      await onSend(payload)
    }

    public func halfClose() async {
      await onHalfClose()
    }

    public func cancel() async {
      await onCancel()
      await channel.finish()
    }

    public func push(_ event: TransportEvent) {
      Task {
        await channel.push(event)
      }
    }

    /// Enqueues `event` and suspends until the consumer finishes handling it and polls for the
    /// next event (or cancels the stream).
    public func pushAndWaitProcessed(_ event: TransportEvent) async {
      await channel.pushAndWaitProcessed(event)
    }
  }

  public nonisolated let requiresWriteStreamHandshakeAck: Bool
  public nonisolated let supportsAutoReconnect: Bool

  public private(set) var openedBidiStreams: [MockBidiStream] = []
  public private(set) var sentRequestsByPath: [String: [Data]] = [:]
  public private(set) var openCountByPath: [String: Int] = [:]

  public typealias UnaryHandler = @Sendable (String, Data, GRPCMetadata) async throws -> (
    response: Data, headers: GRPCMetadata, trailers: GRPCMetadata
  )
  public typealias ServerStreamHandler = @Sendable (String, Data, GRPCMetadata) async throws
    -> [TransportEvent]

  private var unaryHandler: UnaryHandler?
  private var serverStreamHandler: ServerStreamHandler?

  public init(requiresWriteStreamHandshakeAck: Bool = false,
              supportsAutoReconnect: Bool = false,
              unaryHandler: UnaryHandler? = nil,
              serverStreamHandler: ServerStreamHandler? = nil) {
    self.requiresWriteStreamHandshakeAck = requiresWriteStreamHandshakeAck
    self.supportsAutoReconnect = supportsAutoReconnect
    self.unaryHandler = unaryHandler
    self.serverStreamHandler = serverStreamHandler
  }

  public func setUnaryHandler(_ handler: UnaryHandler?) {
    unaryHandler = handler
  }

  public func setServerStreamHandler(_ handler: ServerStreamHandler?) {
    serverStreamHandler = handler
  }

  public func openBidiStream(path: String,
                             metadata: GRPCMetadata) async throws -> any TransportBidiStream {
    openCountByPath[path, default: 0] += 1
    let stream = MockBidiStream(
      path: path,
      metadata: metadata,
      onSend: { [weak self] data in
        await self?.recordSend(path: path, data: data)
      },
      onHalfClose: {},
      onCancel: {}
    )
    openedBidiStreams.append(stream)
    return stream
  }

  public func openServerStream(path: String,
                               request: Data,
                               metadata: GRPCMetadata) async throws -> any TransportServerStream {
    sentRequestsByPath[path, default: []].append(request)
    if let handler = serverStreamHandler {
      let events = try await handler(path, request, metadata)
      return MockServerStream(events: events)
    }
    throw TransportError.unimplemented("MockFirestoreTransport.openServerStream not configured")
  }

  public func unaryCall(path: String,
                        request: Data,
                        metadata: GRPCMetadata) async throws -> (
    response: Data,
    headers: GRPCMetadata,
    trailers: GRPCMetadata
  ) {
    sentRequestsByPath[path, default: []].append(request)
    if let handler = unaryHandler {
      return try await handler(path, request, metadata)
    }
    throw TransportError.unimplemented("MockFirestoreTransport.unaryCall not configured")
  }

  public func shutdown() async {
    for stream in openedBidiStreams {
      await stream.cancel()
    }
    openedBidiStreams.removeAll()
  }

  public func latestStream(forPath path: String) -> MockBidiStream? {
    openedBidiStreams.last(where: { $0.path == path })
  }

  private func recordSend(path: String, data: Data) {
    sentRequestsByPath[path, default: []].append(data)
  }
}
