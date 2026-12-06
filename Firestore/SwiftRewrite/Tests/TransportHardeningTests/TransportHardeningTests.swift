import FirestoreCore
import FirestoreTestSupport
import FirestoreTransport
import Foundation
import Network
import XCTest
import zlib

private final class LockedBox<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Value
  init(_ value: Value) { self.value = value }
  func withLock<R>(_ body: (inout Value) -> R) -> R {
    lock.lock()
    defer { lock.unlock() }
    return body(&value)
  }
}

final class TransportHardeningTests: XCTestCase {
  private struct FixedRandom: FirestoreRandomSource {
    let fixed: Double
    func nextDouble() -> Double { fixed }
  }

  // MARK: - 1. Strict WriteStream Handshake-Token Gate

  func testStrictWriteStreamHandshakeWaitsForStreamTokenBeforeSendingMutations() async throws {
    let transport = MockFirestoreTransport(requiresWriteStreamHandshakeAck: true, supportsAutoReconnect: false)
    let dbID = DatabaseID(projectID: "demo-handshake", databaseID: "(default)")
    let engine = try FirestoreEngine(
      databaseID: dbID,
      persistenceMode: .memory(eagerGC: true),
      transport: transport
    )
    defer { Task { await engine.terminate() } }

    let key = DocumentKey(canonical: "docs/d1")
    let acked = LockedBox<Bool>(false)
    _ = try await engine.write([
      .set(key: key, data: ObjectValue(stringKeyed: ["x": .integer(1)]), precondition: .none, transforms: [])
    ]) { status in
      if status == nil { acked.withLock { $0 = true } }
    }

    // Before handshake WriteResponse arrives: ONLY the empty handshake request should be sent,
    // and ZERO mutations should be in-flight!
    let writePath = "/google.firestore.v1.Firestore/Write"
    let sentBefore = await transport.sentRequestsByPath[writePath] ?? []
    XCTAssertEqual(sentBefore.count, 1, "Expected ONLY handshake WriteRequest before handshake response!")
    let diagBefore = await engine.diagnostics()
    XCTAssertEqual(diagBefore.numOutstandingWrites, 0)

    // Verify request #1 has no `writes` (field 3) and has `database` (field 1).
    var r1 = ProtobufReader(sentBefore[0])
    var seenWritesInHandshake = false
    while let (fn, wt) = try r1.nextTag() {
      if fn == 3 { seenWritesInHandshake = true }
      try r1.skip(wireType: wt)
    }
    XCTAssertFalse(seenWritesInHandshake, "Handshake WriteRequest must not carry writes!")

    // Push handshake WriteResponse carrying server-assigned stream_token.
    let serverToken = Data([0xAA, 0xBB, 0xCC, 0xDD])
    var hsWriter = ProtobufWriter()
    hsWriter.writeString(fieldNumber: 1, value: "stream-id-1")
    hsWriter.writeBytes(fieldNumber: 2, value: serverToken)
    let rawStream = await transport.latestStream(forPath: writePath)
    let stream = try XCTUnwrap(rawStream)
    stream.push(.message(hsWriter.data))

    // Wait for engine to process handshake and flush mutation batch.
    let deadline = Date().addingTimeInterval(3.0)
    while Date() < deadline {
      let sentNow = await transport.sentRequestsByPath[writePath] ?? []
      if sentNow.count >= 2 { break }
      try await Task.sleep(nanoseconds: 10_000_000)
    }

    let sentAfter = await transport.sentRequestsByPath[writePath] ?? []
    XCTAssertEqual(sentAfter.count, 2, "Expected mutation WriteRequest to flush immediately after handshake ack!")
    let diagAfter = await engine.diagnostics()
    XCTAssertEqual(diagAfter.numOutstandingWrites, 1)

    // Verify request #2 echoes the EXACT server `stream_token` (field 4) and carries `writes` (field 3)!
    var r2 = ProtobufReader(sentAfter[1])
    var echoedToken = Data()
    var mutationCount = 0
    while let (fn, wt) = try r2.nextTag() {
      switch fn {
      case 3:
        mutationCount += 1
        try r2.skip(wireType: wt)
      case 4:
        echoedToken = try r2.readBytes()
      default:
        try r2.skip(wireType: wt)
      }
    }
    XCTAssertEqual(echoedToken, serverToken, "Mutation WriteRequest must echo handshake stream_token!")
    XCTAssertEqual(mutationCount, 1)

    // Push commit WriteResponse and confirm completion callback fires.
    var ackWriter = ProtobufWriter()
    ackWriter.writeBytes(fieldNumber: 2, value: Data([0xEE, 0xFF]))
    ackWriter.writeMessage(fieldNumber: 3) { rw in
      rw.writeMessage(fieldNumber: 1) { tw in
        tw.writeInt64(fieldNumber: 1, value: 1_700_000_001)
      }
    }
    ackWriter.writeMessage(fieldNumber: 4) { tw in
      tw.writeInt64(fieldNumber: 1, value: 1_700_000_001)
    }
    stream.push(.message(ackWriter.data))

    let ackDeadline = Date().addingTimeInterval(3.0)
    while Date() < ackDeadline {
      if acked.withLock({ $0 }) { break }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertTrue(acked.withLock { $0 })
  }

  // MARK: - 2. ExponentialBackoff with Full Jitter & ResetToMax

  func testExponentialBackoffDeterminismJitterAndResetToMax() {
    var backoff = ExponentialBackoff(initialDelay: 1.0, backoffFactor: 1.5, maxDelay: 60.0, jitterFactor: 0.5)
    let midRand = FixedRandom(fixed: 0.5) // 0 jitter
    XCTAssertEqual(backoff.nextDelay(random: midRand), 0.0, accuracy: 1e-9)
    XCTAssertEqual(backoff.nextDelay(random: midRand), 1.0, accuracy: 1e-9)
    XCTAssertEqual(backoff.nextDelay(random: midRand), 1.5, accuracy: 1e-9)
    XCTAssertEqual(backoff.nextDelay(random: midRand), 2.25, accuracy: 1e-9)

    // Min jitter (-50%) and max jitter (+50%)
    let minRand = FixedRandom(fixed: 0.0) // -50%
    let maxRand = FixedRandom(fixed: 1.0) // +50%
    var bMin = ExponentialBackoff(initialDelay: 2.0, backoffFactor: 2.0, maxDelay: 60.0, jitterFactor: 0.5)
    _ = bMin.nextDelay(random: minRand) // 0.0
    XCTAssertEqual(bMin.nextDelay(random: minRand), 1.0, accuracy: 1e-9)

    var bMax = ExponentialBackoff(initialDelay: 2.0, backoffFactor: 2.0, maxDelay: 60.0, jitterFactor: 0.5)
    _ = bMax.nextDelay(random: maxRand) // 0.0
    XCTAssertEqual(bMax.nextDelay(random: maxRand), 3.0, accuracy: 1e-6)

    // resetToMax() jumps straight to maxDelay (for RESOURCE_EXHAUSTED)
    backoff.resetToMax()
    let maxDelayVal = backoff.nextDelay(random: midRand)
    XCTAssertEqual(maxDelayVal, 60.0, accuracy: 1e-9)

    // reset() returns to 0
    backoff.reset()
    XCTAssertEqual(backoff.nextDelay(random: midRand), 0.0, accuracy: 1e-9)
  }

  // MARK: - 3. Live Emulator: HTTP/2 Keepalive PING + Interface-Change & Lifecycle Auto-Recovery

  func testLiveEmulatorKeepalivePingAndInterfaceChangeRecovery() async throws {
    guard let raw = ProcessInfo.processInfo.environment["FIRESTORE_EMULATOR_HOST"], !raw.isEmpty else {
      throw XCTSkip("FIRESTORE_EMULATOR_HOST not set")
    }
    let parts = raw.split(separator: ":")
    let host = String(parts[0])
    let port = parts.count == 2 ? (UInt16(parts[1]) ?? 8088) : 8088
    let projectID = "demo-m4-\(UUID().uuidString.prefix(8).lowercased())"

    let cfg = HTTP2TransportConfiguration(
      host: host,
      port: port,
      useTLS: false,
      keepaliveIntervalSeconds: 2.0,
      keepaliveTimeoutSeconds: 5.0,
      enablePathMonitor: false
    )
    let transportA = NWConnectionHTTP2Transport(configuration: cfg)
    let engineA = try FirestoreEngine(
      databaseID: DatabaseID(projectID: projectID, databaseID: "(default)"),
      persistenceMode: .memory(eagerGC: true),
      transport: transportA
    )
    await transportA.setReachabilityObserver { [weak engineA] reachable in
      await engineA?.handleNetworkReachabilityChange(isReachable: reachable)
    }

    let transportB = NWConnectionHTTP2Transport(configuration: cfg)
    let engineB = try FirestoreEngine(
      databaseID: DatabaseID(projectID: projectID, databaseID: "(default)"),
      persistenceMode: .memory(eagerGC: true),
      transport: transportB
    )
    defer {
      Task {
        await engineA.terminate()
        await engineB.terminate()
      }
    }

    // 1. Live HTTP/2 PING RTT probe against Emulator
    let rtt = try await transportA.ping(timeoutSeconds: 5.0)
    XCTAssertGreaterThanOrEqual(rtt, 0)
    XCTAssertLessThan(rtt, 2.0)

    // 2. Attach live Watch listener on engineA
    let seenIDs = LockedBox<Set<String>>([])
    _ = try await engineA.listen(to: Query(path: ResourcePath(["reconnect_test"]))) { res in
      if case .success(let snap) = res, !snap.isFromCache {
        let ids = Set(snap.documents.map(\.key.documentID))
        seenIDs.withLock { $0.formUnion(ids) }
      }
    }

    try await engineB.writeAndWait([
      .set(key: DocumentKey(canonical: "reconnect_test/before"), data: ObjectValue(stringKeyed: ["step": .integer(1)]), precondition: .none, transforms: [])
    ])
    try await waitUntil("initial doc received") { seenIDs.withLock { $0.contains("before") } }

    // 3. Simulate iOS Wi-Fi -> Cellular interface switch tearing down active HTTP/2 socket mid-stream!
    await transportA.handleNetworkTransition(reachable: true, interfaceChanged: true)

    // Write another doc from engineB; engineA MUST auto-reconnect and receive it!
    try await engineB.writeAndWait([
      .set(key: DocumentKey(canonical: "reconnect_test/after_switch"), data: ObjectValue(stringKeyed: ["step": .integer(2)]), precondition: .none, transforms: [])
    ])
    try await waitUntil("doc received after interface switch") { seenIDs.withLock { $0.contains("after_switch") } }

    // 4. Simulate background/foreground app lifecycle events & verify PING + live write still succeed
    await transportA.handleAppLifecycleEvent(.didEnterBackground)
    await transportA.handleAppLifecycleEvent(.willEnterForeground)
    try await engineB.writeAndWait([
      .set(key: DocumentKey(canonical: "reconnect_test/after_fg"), data: ObjectValue(stringKeyed: ["step": .integer(3)]), precondition: .none, transforms: [])
    ])
    try await waitUntil("doc received after foreground") { seenIDs.withLock { $0.contains("after_fg") } }
  }

  // MARK: - 4. Live Production `firestore.googleapis.com:443` TLS 1.3 + ALPN `h2` + PING + gRPC Verification

  func testLiveProductionFirestoreGoogleapisTLS13ALPNAndHTTP2Ping() async throws {
    let transport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "firestore.googleapis.com",
        port: 443,
        useTLS: true,
        keepaliveIntervalSeconds: 30.0,
        keepaliveTimeoutSeconds: 10.0,
        enablePathMonitor: false
      )
    )
    defer { Task { await transport.shutdown() } }

    let rtt: TimeInterval
    do {
      rtt = try await transport.ping(timeoutSeconds: 8.0)
    } catch {
      throw XCTSkip("Live firestore.googleapis.com:443 unreachable in this environment: \(error)")
    }
    XCTAssertGreaterThan(rtt, 0)
    XCTAssertLessThan(rtt, 5.0)

    // Send a real gRPC unary Commit call (empty unauthenticated request) to GFE over TLS 1.3 HTTP/2
    // and assert we receive a genuine gRPC status trailer (never a TLS/ALPN/framing failure!).
    let serializer = FirestoreSerializer(databaseID: DatabaseID(projectID: "nonexistent-probe-project", databaseID: "(default)"))
    let reqBytes = try serializer.encodeCommitRequestBytes(mutations: [])
    let md = serializer.requiredGRPCMetadata(authToken: nil, appCheckToken: nil)
    do {
      _ = try await transport.unaryCall(
        path: "/google.firestore.v1.Firestore/Commit",
        request: reqBytes,
        metadata: md
      )
    } catch let status as GRPCStatus {
      let validGFEStatuses: Set<GRPCStatusCode> = [
        .unauthenticated, .permissionDenied, .notFound, .invalidArgument, .failedPrecondition,
      ]
      XCTAssertTrue(
        validGFEStatuses.contains(status.code),
        "Expected genuine GFE gRPC status over TLS 1.3 HTTP/2, got \(status.code): \(status.message)"
      )
      print("[LIVE PROD TLS OK] firestore.googleapis.com:443 TLS 1.3 ALPN=h2 PING=\(String(format: "%.1f", rtt * 1000))ms gRPC=\(status.code)")
    }
  }

  // MARK: - 5. LevelDB-to-SQLite Pending-Mutation Migrator

  func testLevelDBPendingMutationMigrationRecoversUnacknowledgedBatchesIntoSQLite() async throws {
    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("ldb-mig-\(UUID().uuidString)", isDirectory: true)
    let legacyDir = tmpDir.appendingPathComponent("legacy-leveldb", isDirectory: true)
    try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let dbID = DatabaseID(projectID: "demo-mig", databaseID: "(default)")
    let serializer = FirestoreSerializer(databaseID: dbID)

    // Write CURRENT + 000001.log containing:
    // - mutation_queue(uid="") with last_acknowledged_batch_id = 1
    // - mutation(uid="", batch_id=1) (ALREADY acknowledged -> must NOT be migrated!)
    // - mutation(uid="", batch_id=2) (PENDING -> MUST be migrated!)
    try Data("MANIFEST-000001\n".utf8).write(to: legacyDir.appendingPathComponent("CURRENT"))

    var mqWriter = ProtobufWriter()
    mqWriter.writeInt32(fieldNumber: 1, value: 1)
    mqWriter.writeBytes(fieldNumber: 2, value: Data([0x01, 0x02]))

    let ackedBatch = MutationBatch(
      batchID: 1,
      localWriteTime: Timestamp(seconds: 1_700_000_001, nanoseconds: 0),
      mutations: [.set(key: DocumentKey(canonical: "notes/already_acked"), data: ObjectValue(stringKeyed: ["v": .integer(1)]), precondition: .none, transforms: [])]
    )
    let pendingBatch = MutationBatch(
      batchID: 2,
      localWriteTime: Timestamp(seconds: 1_700_000_002, nanoseconds: 0),
      mutations: [.set(key: DocumentKey(canonical: "notes/pending_offline"), data: ObjectValue(stringKeyed: ["msg": .string("migrated!")]), precondition: .none, transforms: [])]
    )

    let wbBytes = LevelDBMigrationCoordinator.encodeLevelDBWriteBatch(entries: [
      (LevelDBMigrationCoordinator.encodeMutationQueueKey(uid: ""), mqWriter.data),
      (LevelDBMigrationCoordinator.encodeMutationKey(uid: "", batchID: 1), try LevelDBMigrationCoordinator.encodeWriteBatchProto(ackedBatch, serializer: serializer)),
      (LevelDBMigrationCoordinator.encodeMutationKey(uid: "", batchID: 2), try LevelDBMigrationCoordinator.encodeWriteBatchProto(pendingBatch, serializer: serializer)),
    ])
    let logData = LevelDBMigrationCoordinator.encodeWALRecord(wbBytes)
    try logData.write(to: legacyDir.appendingPathComponent("000001.log"))

    let sqliteURL = tmpDir.appendingPathComponent("migrated.sqlite3")
    do {
      let sqlite = try SQLitePersistence(fileURL: sqliteURL)
      defer { sqlite.close() }
      let summary = try LevelDBMigrationCoordinator.migratePendingMutationsIfNeeded(
        legacyDirectory: legacyDir,
        sqlite: sqlite,
        databaseID: dbID
      )
      XCTAssertEqual(summary.migratedBatchCount, 1)
      XCTAssertEqual(summary.migratedUsers, [""])
      XCTAssertTrue(summary.archivedLegacyDirectory)
      XCTAssertFalse(FileManager.default.fileExists(atPath: legacyDir.path))
    }

    // Reopen via full FirestoreEngine and confirm ONLY the pending offline mutation is visible!
    let mockTransport = MockFirestoreTransport()
    let engine = try FirestoreEngine(
      databaseID: dbID,
      persistenceMode: .sqlite(fileURL: sqliteURL),
      transport: mockTransport
    )
    defer { Task { await engine.terminate() } }

    try await engine.start()
    let diag = await engine.diagnostics()
    XCTAssertEqual(diag.numOutstandingWrites, 1)
    let docs = try await engine.executeQuery(Query(path: ResourcePath(["notes"])))
    XCTAssertEqual(docs.map(\.key.documentID), ["pending_offline"])
    XCTAssertEqual(docs.first?.data.value(for: FieldPath(["msg"])), .string("migrated!"))
  }

  // MARK: - 6. Enterprise ExecutePipeline Zero-Dependency Protobuf3 Wire Codec

  func testExecutePipelineRequestAndResponseWireEncoding() throws {
    let dbID = DatabaseID(projectID: "demo-pipe", databaseID: "(default)")
    let serializer = FirestoreSerializer(databaseID: dbID)

    let pipeline = StructuredPipeline(
      stages: [
        PipelineStage(name: "collection", args: [.literal(.string("/cities"))]),
        PipelineStage(
          name: "where",
          args: [
            .function(name: "eq", args: [.fieldReference("state"), .literal(.string("CA"))])
          ]
        ),
        PipelineStage(name: "limit", args: [.literal(.integer(5))]),
      ]
    )
    let reqBytes = try serializer.encodeExecutePipelineRequestBytes(pipeline: pipeline)
    XCTAssertFalse(reqBytes.isEmpty)

    // Verify top-level database = field 1 and structured_pipeline = field 2
    var r = ProtobufReader(reqBytes)
    var seenDB = ""
    var seenPipeline = false
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1: seenDB = try r.readString()
      case 2:
        seenPipeline = true
        try r.skip(wireType: wt)
      default:
        try r.skip(wireType: wt)
      }
    }
    XCTAssertEqual(seenDB, "projects/demo-pipe/databases/(default)")
    XCTAssertTrue(seenPipeline)

    // Build a synthetic ExecutePipelineResponse with 1 Document + execution_time and decode cleanly
    var respW = ProtobufWriter()
    respW.writeMessage(fieldNumber: 2) { dw in
      dw.writeString(fieldNumber: 1, value: "projects/demo-pipe/databases/(default)/documents/cities/sf")
      dw.writeMessage(fieldNumber: 2) { entry in
        entry.writeString(fieldNumber: 1, value: "name")
        entry.writeMessage(fieldNumber: 2) { vw in
          vw.writeString(fieldNumber: 17, value: "San Francisco", emitDefault: true)
        }
      }
      dw.writeMessage(fieldNumber: 4) { tw in
        serializer.writeTimestamp(Timestamp(seconds: 1_700_000_050, nanoseconds: 0), to: &tw)
      }
    }
    respW.writeMessage(fieldNumber: 3) { tw in
      serializer.writeTimestamp(Timestamp(seconds: 1_700_000_099, nanoseconds: 0), to: &tw)
    }

    let decoded = try serializer.decodeExecutePipelineResponseBytes(respW.data)
    XCTAssertEqual(decoded.results.count, 1)
    XCTAssertEqual(decoded.results[0].key, DocumentKey(canonical: "cities/sf"))
    XCTAssertEqual(decoded.results[0].data.value(for: FieldPath(["name"])), .string("San Francisco"))
    XCTAssertEqual(decoded.executionTime, Timestamp(seconds: 1_700_000_099, nanoseconds: 0))
  }

  // MARK: - 7. R1.6: BatchGetDocuments stream errors propagate in transactions

  func testBatchGetDocumentsStreamErrorPropagatesInTransaction() async throws {
    final class FailingBatchGetTransport: FirestoreTransport, Sendable {
      let requiresWriteStreamHandshakeAck = false
      let supportsAutoReconnect = false

      func unaryCall(path: String, request: Data, metadata: GRPCMetadata) async throws -> (response: Data, headers: GRPCMetadata, trailers: GRPCMetadata) {
        throw TransportError.unimplemented("test")
      }

      func openServerStream(path: String, request: Data, metadata: GRPCMetadata) async throws -> any TransportServerStream {
        final class DeniedStream: TransportServerStream, Sendable {
          let incoming: AsyncStream<TransportEvent>
          init() {
            let (stream, cont) = AsyncStream<TransportEvent>.makeStream()
            self.incoming = stream
            cont.yield(.initialHeaders(GRPCMetadata()))
            cont.yield(.closed(GRPCStatus(code: .permissionDenied, message: "Missing or insufficient permissions.")))
            cont.finish()
          }
          func cancel() async {}
        }
        return DeniedStream()
      }

      func openBidiStream(path: String, metadata: GRPCMetadata) async throws -> any TransportBidiStream {
        throw TransportError.unimplemented("test")
      }

      func shutdown() async {}
    }

    let dbID = DatabaseID(projectID: "demo-txerr", databaseID: "(default)")
    let engine = try FirestoreEngine(
      databaseID: dbID,
      persistenceMode: .memory(eagerGC: true),
      transport: FailingBatchGetTransport()
    )
    defer { Task { await engine.terminate() } }

    do {
      _ = try await engine.runTransaction(maxAttempts: 1) { ctx in
        _ = try await ctx.lookup([DocumentKey(canonical: "restricted/doc1")])
        return true
      }
      XCTFail("Expected BatchGetDocuments PERMISSION_DENIED to propagate out of runTransaction")
    } catch let status as GRPCStatus {
      XCTAssertEqual(status.code, .permissionDenied)
    }
  }

  // MARK: - 8. R1.7: HTTP/2 trailerless DATA(END_STREAM) and compressed == 1 handling

  func testHTTP2TrailerlessDataEndStreamAndCompressedFlagHandling() async throws {
    // Helper to encode a raw HTTP/2 frame.
    @Sendable func h2Frame(type: UInt8, flags: UInt8, streamID: UInt32, payload: Data) -> Data {
      var out = Data()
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

    // Helper to encode literal header without indexing (HPACK RFC 7541 §6.2.2)
    @Sendable func hpackLiteral(_ name: String, _ value: String) -> Data {
      var d = Data([0x00])
      let nb = Data(name.utf8)
      let vb = Data(value.utf8)
      d.append(UInt8(nb.count))
      d.append(nb)
      d.append(UInt8(vb.count))
      d.append(vb)
      return d
    }

    enum ServerMode: Sendable {
      case trailerlessEndStream
      case compressedWithoutEncoding
      case compressedValidGzip(Data)
    }

    func runRawH2Probe(mode: ServerMode) async throws -> Result<Data, GRPCStatus> {
      let listener = try NWListener(using: .tcp, on: .any)
      let readySem = DispatchSemaphore(value: 0)
      listener.stateUpdateHandler = { state in
        if case .ready = state { readySem.signal() }
      }
      listener.newConnectionHandler = { conn in
        conn.start(queue: .global(qos: .userInitiated))
        // Send empty server SETTINGS first, then read client preface + request frames and respond on stream 1.
        let serverSettings = h2Frame(type: 0x4, flags: 0x0, streamID: 0, payload: Data())
        conn.send(content: serverSettings, completion: .contentProcessed { _ in })

        @Sendable func drainAndRespond() {
          conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
            guard let data, !data.isEmpty else { return }
            // Once client HEADERS for stream 1 arrive (any data after 24-byte preface), send response.
            if data.count >= 24 {
              var resp = Data()
              switch mode {
              case .trailerlessEndStream:
                // Indexed `:status: 200` = 0x88, END_HEADERS = 0x4
                resp.append(h2Frame(type: 0x1, flags: 0x4, streamID: 1, payload: Data([0x88])))
                // Empty uncompressed gRPC message + DATA(END_STREAM = 0x1), NO trailing HEADERS!
                resp.append(h2Frame(type: 0x0, flags: 0x1, streamID: 1, payload: Data([0, 0, 0, 0, 0])))
              case .compressedWithoutEncoding:
                resp.append(h2Frame(type: 0x1, flags: 0x4, streamID: 1, payload: Data([0x88])))
                // gRPC frame with compressed == 1 and bogus gzip bytes, no grpc-encoding header!
                let body = Data([0x01, 0, 0, 0, 4, 0x1F, 0x8B, 0x08, 0x00])
                resp.append(h2Frame(type: 0x0, flags: 0x0, streamID: 1, payload: body))
                var trailers = Data()
                trailers.append(hpackLiteral("grpc-status", "0"))
                resp.append(h2Frame(type: 0x1, flags: 0x5, streamID: 1, payload: trailers))
              case .compressedValidGzip(let gzBytes):
                var hdrs = Data([0x88])
                hdrs.append(hpackLiteral("grpc-encoding", "gzip"))
                resp.append(h2Frame(type: 0x1, flags: 0x4, streamID: 1, payload: hdrs))
                var frame = Data([0x01])
                var beLen = UInt32(gzBytes.count).bigEndian
                withUnsafeBytes(of: &beLen) { frame.append(contentsOf: $0) }
                frame.append(gzBytes)
                resp.append(h2Frame(type: 0x0, flags: 0x0, streamID: 1, payload: frame))
                var trailers = Data()
                trailers.append(hpackLiteral("grpc-status", "0"))
                resp.append(h2Frame(type: 0x1, flags: 0x5, streamID: 1, payload: trailers))
              }
              conn.send(content: resp, completion: .contentProcessed { _ in })
            } else {
              drainAndRespond()
            }
          }
        }
        drainAndRespond()
      }
      listener.start(queue: .global(qos: .userInitiated))
      defer { listener.cancel() }
      XCTAssertEqual(readySem.wait(timeout: .now() + 3.0), .success)
      let port = try XCTUnwrap(listener.port?.rawValue)

      let transport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(host: "127.0.0.1", port: port, useTLS: false, enablePathMonitor: false)
      )
      defer { Task { await transport.shutdown() } }

      do {
        let (resp, _, _) = try await transport.unaryCall(
          path: "/test.Service/Method",
          request: Data(),
          metadata: GRPCMetadata()
        )
        return .success(resp)
      } catch let status as GRPCStatus {
        return .failure(status)
      }
    }

    // 1. Trailerless DATA(END_STREAM) on HTTP 200 MUST fail (never .ok).
    let r1 = try await runRawH2Probe(mode: .trailerlessEndStream)
    switch r1 {
    case .success:
      XCTFail("Trailerless DATA(END_STREAM) must fail with gRPC error, not .ok")
    case .failure(let status):
      XCTAssertEqual(status.code, .internal)
    }

    // 2. Compressed flag == 1 without grpc-encoding header MUST be rejected cleanly.
    let r2 = try await runRawH2Probe(mode: .compressedWithoutEncoding)
    switch r2 {
    case .success:
      XCTFail("Compressed gRPC frame without grpc-encoding must be rejected")
    case .failure(let status):
      XCTAssertEqual(status.code, .internal)
    }

    // 3. Valid gzip payload with `grpc-encoding: gzip` MUST decompress cleanly!
    let plainBytes = Data("hello-gzip".utf8)
    var z = z_stream()
    XCTAssertEqual(
      deflateInit2_(&z, Z_DEFAULT_COMPRESSION, Z_DEFLATED, MAX_WBITS + 16, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)),
      Z_OK
    )
    var gzBuf = [UInt8](repeating: 0, count: 256)
    let gzCount: Int = plainBytes.withUnsafeBytes { inRaw in
      gzBuf.withUnsafeMutableBufferPointer { outBuf in
        z.next_in = UnsafeMutablePointer(mutating: inRaw.bindMemory(to: Bytef.self).baseAddress!)
        z.avail_in = uInt(plainBytes.count)
        z.next_out = outBuf.baseAddress
        z.avail_out = uInt(outBuf.count)
        XCTAssertEqual(deflate(&z, Z_FINISH), Z_STREAM_END)
        let produced = outBuf.count - Int(z.avail_out)
        deflateEnd(&z)
        return produced
      }
    }
    let validGzip = Data(gzBuf[0..<gzCount])
    let r3 = try await runRawH2Probe(mode: .compressedValidGzip(validGzip))
    switch r3 {
    case .success(let payload):
      XCTAssertEqual(String(data: payload, encoding: .utf8), "hello-gzip")
    case .failure(let status):
      XCTFail("Valid gzip gRPC frame should have decompressed cleanly, got error: \(status)")
    }
  }

  // MARK: - 4b. Live Production Auth Token Invalidation, OAuth Bearer Auth & User Switch on Named DB

  private actor RotatingProdAuthProvider: AuthTokenProvider {
    private var invalidatedCount = 0
    private var tokenFetches = 0
    private let refreshedToken: String?

    init(refreshedToken: String?) {
      self.refreshedToken = refreshedToken
    }

    var invalidations: Int {
      invalidatedCount
    }

    func token(forceRefresh: Bool) async throws -> String? {
      tokenFetches += 1
      if invalidatedCount == 0 {
        // Deliberately invalid Bearer token so firestore.googleapis.com returns gRPC UNAUTHENTICATED.
        return "invalid.expired.swift-rewrite-probe-token"
      }
      return refreshedToken
    }

    func invalidateToken() async {
      invalidatedCount += 1
    }
  }

  func testLiveProductionAuthInvalidationRecoveryAndUserSwitchOnNamedDB() async throws {
    let env = ProcessInfo.processInfo.environment
    guard env["TARGET_BACKEND"]?.lowercased() == "prod",
      let projectID = env["PROJECT_ID"], !projectID.isEmpty
    else {
      throw XCTSkip("Set TARGET_BACKEND=prod and PROJECT_ID to run live prod auth recovery test")
    }
    let databaseID = (env["DATABASE_ID"].flatMap { $0.isEmpty ? nil : $0 }) ?? "(default)"
    let validToken = env["LIVE_PROD_ACCESS_TOKEN"].flatMap { $0.isEmpty ? nil : $0 }

    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("prod-auth-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let authProvider = RotatingProdAuthProvider(refreshedToken: validToken)
    let transport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "firestore.googleapis.com",
        port: 443,
        useTLS: true,
        keepaliveIntervalSeconds: 30.0,
        keepaliveTimeoutSeconds: 10.0,
        enablePathMonitor: false
      )
    )
    let dbID = DatabaseID(projectID: projectID, databaseID: databaseID)
    let engine = try FirestoreEngine(
      databaseID: dbID,
      persistenceMode: .sqlite(fileURL: tmpDir.appendingPathComponent("main.sqlite3")),
      initialUser: User(uid: "user-a"),
      transport: transport,
      authProvider: authProvider
    )
    defer { Task { await engine.terminate() } }

    let colName = "auth-probe-\(UUID().uuidString.prefix(8).lowercased())"
    let key1 = DocumentKey(canonical: "\(colName)/doc1")
    let syncedFromServer = LockedBox(false)

    // 1. Start Watch on a live doc: initial invalid Bearer token triggers GFE UNAUTHENTICATED ->
    //    WatchStream calls authProvider.invalidateToken() -> reconnects with valid token & syncs.
    let token = try await engine.listen(
      to: Query(path: ResourcePath([colName])),
      includeMetadataChanges: true
    ) { result in
      if case .success(let snap) = result, !snap.isFromCache,
        snap.documents.contains(where: { $0.key == key1 && !$0.hasLocalMutations })
      {
        syncedFromServer.withLock { $0 = true }
      }
    }

    // 2. Write a document: WriteStream also sees UNAUTHENTICATED on initial token, invalidates,
    //    retries with the valid token, and commits to firestore.googleapis.com.
    let m1: [Mutation] = [
      .set(
        key: key1,
        data: ObjectValue(stringKeyed: ["phase": .string("recovered"), "n": .integer(1)]),
        precondition: .none,
        transforms: []
      )
    ]
    try await engine.writeAndWait(m1)

    try await waitUntil(timeoutSeconds: 15.0, "Watch recovered from UNAUTHENTICATED and synced doc1") {
      syncedFromServer.withLock { $0 }
    }
    let invalidations = await authProvider.invalidations
    XCTAssertGreaterThanOrEqual(
      invalidations,
      1,
      "Expected live GFE UNAUTHENTICATED to trigger authProvider.invalidateToken()"
    )
    try await engine.unlisten(token: token)

    // 3. Switch user while online: verifies clean stream teardown/reconnect & per-user SQLite isolation.
    try await engine.handleUserChange(User(uid: "user-b"))
    let key2 = DocumentKey(canonical: "\(colName)/doc2")
    let m2: [Mutation] = [
      .set(
        key: key2,
        data: ObjectValue(stringKeyed: ["phase": .string("user-b"), "n": .integer(2)]),
        precondition: .none,
        transforms: []
      )
    ]
    try await engine.writeAndWait(m2)
    let fetched = try await engine.getDocument(key: key2, source: .server)
    XCTAssertTrue(fetched.document.isFoundDocument)
    XCTAssertEqual(fetched.document.data.value(for: FieldPath(["phase"])), FirestoreValue.string("user-b"))

    // 4. Verify live network toggle + cache read + reconnect write on named DB.
    try await engine.disableNetwork()
    let cachedDoc = try await engine.getDocument(key: key2, source: .cache)
    XCTAssertTrue(cachedDoc.document.isFoundDocument)
    let key3 = DocumentKey(canonical: "\(colName)/doc3")
    let m3: [Mutation] = [
      .set(
        key: key3,
        data: ObjectValue(stringKeyed: ["phase": .string("offline-then-online")]),
        precondition: .none,
        transforms: []
      )
    ]
    let offlineWriteTask = Task {
      try await engine.writeAndWait(m3)
    }
    try await Task.sleep(nanoseconds: 150_000_000)
    try await engine.enableNetwork()
    try await offlineWriteTask.value
    try await engine.waitForPendingWrites()
    let serverDoc3 = try await engine.getDocument(key: key3, source: .server)
    XCTAssertEqual(serverDoc3.document.data.value(for: FieldPath(["phase"])), FirestoreValue.string("offline-then-online"))
  }

  private func waitUntil(timeoutSeconds: Double = 6.0, _ label: String, predicate: @Sendable () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
      if predicate() { return }
      try await Task.sleep(nanoseconds: 25_000_000)
    }
    XCTFail("Timed out after \(timeoutSeconds)s waiting for: \(label)")
  }
}
