import FirestoreTransport
import Foundation

/// Byte-level deterministic mock transport used by `JSONSpecOracleTests`.
/// Spec tests inject serialized wire messages here so `WatchStream`, `WriteStream`,
/// `FirestoreSerializer`, and `RemoteStore` all execute their real production code paths.
public actor MockFirestoreTransport: FirestoreTransport {
  public final class MockBidiStream: TransportBidiStream, Sendable {
    public let path: String
    public let metadata: GRPCMetadata
    public let incoming: AsyncStream<TransportEvent>

    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let onSend: @Sendable (Data) async -> Void
    private let onHalfClose: @Sendable () async -> Void
    private let onCancel: @Sendable () async -> Void

    init(
      path: String,
      metadata: GRPCMetadata,
      onSend: @escaping @Sendable (Data) async -> Void,
      onHalfClose: @escaping @Sendable () async -> Void,
      onCancel: @escaping @Sendable () async -> Void
    ) {
      self.path = path
      self.metadata = metadata
      self.onSend = onSend
      self.onHalfClose = onHalfClose
      self.onCancel = onCancel
      var captured: AsyncStream<TransportEvent>.Continuation!
      self.incoming = AsyncStream<TransportEvent> { cont in
        captured = cont
      }
      self.continuation = captured
    }

    public func send(_ payload: Data) async throws {
      await onSend(payload)
    }

    public func halfClose() async {
      await onHalfClose()
    }

    public func cancel() async {
      await onCancel()
      continuation.finish()
    }

    public func push(_ event: TransportEvent) {
      continuation.yield(event)
      if case .closed = event {
        continuation.finish()
      }
    }
  }

  public nonisolated let requiresWriteStreamHandshakeAck: Bool
  public nonisolated let supportsAutoReconnect: Bool

  public private(set) var openedBidiStreams: [MockBidiStream] = []
  public private(set) var sentRequestsByPath: [String: [Data]] = [:]
  public private(set) var openCountByPath: [String: Int] = [:]

  public init(
    requiresWriteStreamHandshakeAck: Bool = false,
    supportsAutoReconnect: Bool = false
  ) {
    self.requiresWriteStreamHandshakeAck = requiresWriteStreamHandshakeAck
    self.supportsAutoReconnect = supportsAutoReconnect
  }

  public func openBidiStream(
    path: String,
    metadata: GRPCMetadata
  ) async throws -> any TransportBidiStream {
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

  public func openServerStream(
    path: String,
    request: Data,
    metadata: GRPCMetadata
  ) async throws -> any TransportServerStream {
    throw TransportError.unimplemented("MockFirestoreTransport.openServerStream not configured")
  }

  public func unaryCall(
    path: String,
    request: Data,
    metadata: GRPCMetadata
  ) async throws -> (response: Data, headers: GRPCMetadata, trailers: GRPCMetadata) {
    sentRequestsByPath[path, default: []].append(request)
    throw TransportError.unimplemented("MockFirestoreTransport.unaryCall not configured")
  }

  public func shutdown() async {
    for stream in openedBidiStreams {
      stream.push(.closed(GRPCStatus(code: .cancelled, message: "Transport shut down")))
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
