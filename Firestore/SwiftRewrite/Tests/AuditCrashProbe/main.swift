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
import FirebaseFirestore
import FirestoreTransport
import Foundation
import zlib
#if DEBUG
  @testable import FirestoreCore
#else
  import FirestoreCore
#endif

/// Isolated subprocess harness for fatal-trap and stack-overflow regression probes.
/// Each subcommand runs a single input that should throw an error or return cleanly;
/// on unfixed code it terminates via SIGTRAP / SIGILL / SIGSEGV without killing the
/// parent `xctest` runner.
@main
struct AuditCrashProbeMain {
  static func main() async {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let probe = args.first else {
      fputs("Usage: AuditCrashProbe <probe-name>\n", stderr)
      exit(2)
    }

    switch probe {
    case "bundle-length-overflow":
      let reader = BundleReader(databaseID: DatabaseID(projectID: "p"))
      let payload = Data("\(Int.max){}".utf8)
      do {
        _ = try reader.parse(payload)
        fputs("Expected BundleError.invalidFormat for Int.max length prefix\n", stderr)
        exit(1)
      } catch {
        exit(0)
      }

    case "bundle-timestamp-year-overflow":
      let reader = BundleReader(databaseID: DatabaseID(projectID: "p"))
      let json =
        "{\"metadata\":{\"id\":\"b\",\"createTime\":\"999999999999999999-01-01T00:00:00Z\",\"version\":1,\"totalDocuments\":0,\"totalBytes\":0}}"
      do {
        _ = try reader.parse(Data("\(json.utf8.count)\(json)".utf8))
        fputs("Expected BundleError.invalidFormat for overflowing RFC3339 year\n", stderr)
        exit(1)
      } catch {
        exit(0)
      }

    case "bundle-timestamp-tz-overflow":
      let reader = BundleReader(databaseID: DatabaseID(projectID: "p"))
      let json =
        "{\"metadata\":{\"id\":\"b\",\"createTime\":\"2024-01-01T00:00:00+999999999999999999:00\",\"version\":1,\"totalDocuments\":0,\"totalBytes\":0}}"
      do {
        _ = try reader.parse(Data("\(json.utf8.count)\(json)".utf8))
        fputs("Expected BundleError.invalidFormat for overflowing RFC3339 timezone\n", stderr)
        exit(1)
      } catch {
        exit(0)
      }

    case "bundle-timestamp-hour-overflow":
      let reader = BundleReader(databaseID: DatabaseID(projectID: "p"))
      let json =
        "{\"metadata\":{\"id\":\"b\",\"createTime\":\"2024-01-01T999999999999999999:00:00Z\",\"version\":1,\"totalDocuments\":0,\"totalBytes\":0}}"
      do {
        _ = try reader.parse(Data("\(json.utf8.count)\(json)".utf8))
        fputs("Expected BundleError.invalidFormat for overflowing RFC3339 hour\n", stderr)
        exit(1)
      } catch {
        exit(0)
      }

    case "blob-slice-compare":
      let raw = Data([0, 1, 2, 3, 4])
      let slice = raw[2 ..< 5]
      let lhs = Blob(bytes: slice)
      let rhs = Blob(bytes: Data([2, 3, 4]))
      let result = lhs.compare(rhs)
      guard result == .orderedSame else {
        fputs(
          "Expected .orderedSame for equal slice and contiguous Blob, got \(result.rawValue)\n",
          stderr
        )
        exit(1)
      }
      exit(0)

    case "query-limit-int32-overflow":
      let serializer = RemoteSerializer(databaseID: DatabaseID(projectID: "p"))
      let query = FirestoreCore.Query(path: ResourcePath(["items"]), limit: Int.max)
      do {
        _ = try serializer.encodeTargetBytes(query: query, targetID: 2)
        fputs("Expected encodeTargetBytes to throw on limit > Int32.max\n", stderr)
        exit(1)
      } catch {
        exit(0)
      }

    case "http2-max-header-list-overflow":
      guard let server = LoopbackAcceptCloseServer(closeAfterMillis: 100) else {
        fputs("Failed to start loopback server\n", stderr)
        exit(3)
      }
      defer { server.stop() }
      let config = HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: server.port,
        useTLS: false,
        maxHeaderListBytes: Int.max,
        keepaliveIntervalSeconds: nil,
        keepaliveTimeoutSeconds: 0.2,
        enablePathMonitor: false
      )
      let transport = NWConnectionHTTP2Transport(configuration: config)
      _ = try? await transport.ping(timeoutSeconds: 0.2)
      await transport.shutdown()
      exit(0)

    case "http2-ping-timeout-overflow":
      guard let server = LoopbackAcceptCloseServer(closeAfterMillis: 150) else {
        fputs("Failed to start loopback server\n", stderr)
        exit(3)
      }
      defer { server.stop() }
      let config = HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: server.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        keepaliveTimeoutSeconds: 0.5,
        enablePathMonitor: false
      )
      let transport = NWConnectionHTTP2Transport(configuration: config)
      _ = try? await transport.ping(timeoutSeconds: .infinity)
      _ = try? await transport.ping(timeoutSeconds: 1e20)
      _ = try? await transport.ping(timeoutSeconds: .nan)
      await transport.shutdown()
      exit(0)

    case "http2-keepalive-interval-overflow":
      guard let server = LoopbackAcceptCloseServer(closeAfterMillis: 250) else {
        fputs("Failed to start loopback server\n", stderr)
        exit(3)
      }
      defer { server.stop() }
      let config = HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: server.port,
        useTLS: false,
        keepaliveIntervalSeconds: .infinity,
        keepaliveTimeoutSeconds: 0.2,
        enablePathMonitor: false
      )
      let transport = NWConnectionHTTP2Transport(configuration: config)
      _ = try? await transport.ping(timeoutSeconds: 0.2)
      try? await Task.sleep(nanoseconds: 150_000_000)
      await transport.shutdown()
      exit(0)

    case "protobuf-reader-bad-bounds":
      var r1 = ProtobufReader([0x08, 0x01], start: -1, end: 100)
      _ = try? r1.nextTag()
      var r2 = ProtobufReader([0x08, 0x01], start: 10, end: 100)
      _ = try? r2.nextTag()
      var r3 = ProtobufReader([0x08, 0x01], start: 1, end: 0)
      _ = try? r3.nextTag()
      exit(0)

    case "sqlite-next-batches-limit-overflow":
      #if DEBUG
        do {
          let sqlite = try SQLitePersistence(fileURL: nil)
          defer { sqlite.close() }
          let serializer = RemoteSerializer(databaseID: DatabaseID(projectID: "p"))
          let localSerializer = LocalSerializer(remoteSerializer: serializer)
          let queue = SQLiteMutationQueue(
            sqlite: sqlite,
            uid: "u1",
            localSerializer: localSerializer
          )
          let key = DocumentKey(path: ResourcePath(["c", "d1"]))
          _ = try queue.addMutationBatch(
            localWriteTime: FirestoreCore.Timestamp(seconds: 1, nanoseconds: 0),
            baseMutations: [],
            mutations: [.set(key: key, data: ObjectValue([:]), precondition: .none, transforms: [])]
          )
          let batches = try queue.nextMutationBatches(after: -1, limit: Int.max)
          guard batches.count == 1 else {
            fputs("Expected 1 batch, got \(batches.count)\n", stderr)
            exit(1)
          }
          exit(0)
        } catch {
          fputs("Unexpected error: \(error)\n", stderr)
          exit(1)
        }
      #else
        fputs("sqlite-next-batches-limit-overflow skipped in Release build\n", stderr)
        exit(0)
      #endif

    case "worker-executor-check-isolated":
      #if DEBUG
        actor ProbeActor {
          private let executor = FirestoreWorkerExecutor(label: "audit.probe.executor")
          nonisolated var unownedExecutor: UnownedSerialExecutor {
            executor.asUnownedSerialExecutor()
          }

          func verifyIsolation() {
            if #available(macOS 15.0, iOS 18.0, tvOS 18.0, visionOS 2.0, *) {
              executor.checkIsolated()
            }
          }
        }
        let probeActor = ProbeActor()
        await probeActor.verifyIsolation()
        exit(0)
      #else
        fputs("worker-executor-check-isolated skipped in Release build\n", stderr)
        exit(0)
      #endif

    case "standalone-timestamp-overflow":
      let tsInf = Timestamp(date: Date(timeIntervalSince1970: 1e20))
      let tsNaN = Timestamp(date: Date(timeIntervalSince1970: .nan))
      _ = (tsInf, tsNaN)
      exit(0)

    case "run-transaction-objc-exception":
      await runTransactionObjCExceptionProbe()

    case "user-data-cyclic-dict":
      let settings = FirestoreSettings()
      settings.cacheSettings = MemoryCacheSettings()
      let db = Firestore(projectID: "probe-project", settings: settings)
      let dict = NSMutableDictionary()
      dict["self"] = dict
      let swiftDict = dict as! [String: Any]
      do {
        try await db.collection("c").document("d").setData(swiftDict)
        fputs("Expected cyclic dictionary to throw invalidArgument error\n", stderr)
        exit(1)
      } catch {
        exit(0)
      }

    case "decimal-decode-pos-inf":
      runDecimalDecodeInfinityProbe(token: "INF", rawValue: Double.infinity)

    case "decimal-decode-neg-inf":
      runDecimalDecodeInfinityProbe(token: "-INF", rawValue: -Double.infinity)

    case "objc-setdata-nil-mergefields":
      await runObjCSetDataNilMergeFieldsProbe()

    case "encoder-deep-recursion":
      await runEncoderDeepRecursionProbe()

    case "get-query-terminated":
      await runGetQueryTerminatedProbe()

    case "http2-gzip-bomb-rss-cap":
      await runHTTP2GzipBombRSSCapProbe()

    case "http2-control-flood-rss-cap":
      await runHTTP2ControlFloodRSSCapProbe()

    default:
      fputs("Unknown probe: \(probe)\n", stderr)
      exit(2)
    }
  }

  private nonisolated static func runDecimalDecodeInfinityProbe(token: String,
                                                                rawValue: Double) -> Never {
    struct DecimalProbeBox: Decodable {
      let v: Decimal
    }
    let decoder = Firestore.Decoder()
    decoder.nonConformingFloatDecodingStrategy = .convertFromString(
      positiveInfinity: "INF",
      negativeInfinity: "-INF",
      nan: "NaN"
    )
    do {
      let decoded = try decoder.decode(DecimalProbeBox.self, from: ["v": token])
      fputs("Expected DecodingError for Decimal token '\(token)', got \(decoded.v)\n", stderr)
      exit(1)
    } catch is DecodingError {
      // Expected clean DecodingError instead of SIGTRAP.
    } catch {
      fputs("Expected DecodingError for Decimal token '\(token)', got \(error)\n", stderr)
      exit(1)
    }
    do {
      let decoded = try decoder.decode(DecimalProbeBox.self, from: ["v": rawValue])
      fputs("Expected DecodingError for raw Decimal \(rawValue), got \(decoded.v)\n", stderr)
      exit(1)
    } catch is DecodingError {
      exit(0)
    } catch {
      fputs("Expected DecodingError for raw Decimal \(rawValue), got \(error)\n", stderr)
      exit(1)
    }
  }

  private nonisolated static func runObjCSetDataNilMergeFieldsProbe() async -> Never {
    let settings = FirestoreSettings()
    settings.cacheSettings = MemoryCacheSettings()
    let db = Firestore(projectID: "probe-project", settings: settings)
    do {
      try await db.disableNetwork()
    } catch {
      fputs(
        "Failed to disable network in objc-setdata-nil-mergefields probe: \(error)\n",
        stderr
      )
      exit(1)
    }
    let docRef = db.collection("items").document("d1")
    docRef.setData(["existing": "keep"], completion: nil)

    let sel2 = NSSelectorFromString("setData:mergeFields:")
    guard let imp2 = docRef.method(for: sel2) else {
      fputs("DocumentReference missing setData:mergeFields: IMP\n", stderr)
      try? await db.terminate()
      exit(1)
    }
    typealias SetMerge2Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?) -> Void
    let fn2 = unsafeBitCast(imp2, to: SetMerge2Fn.self)
    fn2(docRef, sel2, ["a": 1] as NSDictionary, nil)

    let sel3 = NSSelectorFromString("setData:mergeFields:completion:")
    guard let imp3 = docRef.method(for: sel3) else {
      fputs("DocumentReference missing setData:mergeFields:completion: IMP\n", stderr)
      try? await db.terminate()
      exit(1)
    }
    typealias SetMerge3Fn =
      @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> Void
    let fn3 = unsafeBitCast(imp3, to: SetMerge3Fn.self)
    fn3(docRef, sel3, ["b": 2] as NSDictionary, nil, nil)

    do {
      let snap = try await docRef.getDocument(source: .cache)
      let data = snap.data()
      let existing = data?["existing"] as? String
      let aVal = (data?["a"] as? NSNumber)?.intValue
      let bVal = (data?["b"] as? NSNumber)?.intValue
      try? await db.terminate()
      guard snap.exists, existing == "keep", aVal == 1, bVal == 2 else {
        fputs(
          "Expected nil mergeFields to merge fields matching merge:true; "
            + "got exists=\(snap.exists) data=\(String(describing: data))\n",
          stderr
        )
        exit(1)
      }
      exit(0)
    } catch {
      try? await db.terminate()
      fputs(
        "Unexpected error reading cached document in objc-setdata-nil-mergefields: \(error)\n",
        stderr
      )
      exit(1)
    }
  }

  private nonisolated static func runEncoderDeepRecursionProbe() async -> Never {
    let settings = FirestoreSettings()
    settings.cacheSettings = MemoryCacheSettings()
    let db = Firestore(projectID: "probe-project", settings: settings)
    try? await db.disableNetwork()
    let docRef = db.collection("items").document("deep")

    let chain150 = DeepLinkedNode.makeChain(depth: 150)
    do {
      try docRef.setData(from: chain150)
      DeepLinkedNode.unlink(chain150)
      try? await db.terminate()
      fputs("Expected 150-level nested Encodable to throw EncodingError\n", stderr)
      exit(1)
    } catch is EncodingError {
      DeepLinkedNode.unlink(chain150)
    } catch {
      DeepLinkedNode.unlink(chain150)
      try? await db.terminate()
      fputs("Expected EncodingError for 150-level nested Encodable, got \(error)\n", stderr)
      exit(1)
    }

    let chain5000 = DeepLinkedNode.makeChain(depth: 5000)
    do {
      try docRef.setData(from: chain5000)
      DeepLinkedNode.unlink(chain5000)
      try? await db.terminate()
      fputs("Expected 5000-level nested Encodable to throw EncodingError\n", stderr)
      exit(1)
    } catch is EncodingError {
      DeepLinkedNode.unlink(chain5000)
      try? await db.terminate()
      exit(0)
    } catch {
      DeepLinkedNode.unlink(chain5000)
      try? await db.terminate()
      fputs("Expected EncodingError for 5000-level nested Encodable, got \(error)\n", stderr)
      exit(1)
    }
  }

  private nonisolated static func runGetQueryTerminatedProbe() async -> Never {
    let settings = FirestoreSettings()
    settings.cacheSettings = MemoryCacheSettings()
    let db = Firestore(projectID: "probe-project", settings: settings)
    try? await db.terminate()
    NSSetUncaughtExceptionHandler { exception in
      if exception.name.rawValue == "FIRIllegalStateException" {
        Darwin._exit(0)
      }
      fputs(
        "Unexpected NSException in get-query-terminated: \(exception.name.rawValue)\n",
        stderr
      )
      Darwin._exit(1)
    }
    _ = await db.getQuery(named: "any-query")
    fputs(
      "Expected getQuery(named:) async to raise FIRIllegalStateException when terminated\n",
      stderr
    )
    exit(1)
  }

  private nonisolated static func runTransactionObjCExceptionProbe() async {
    let settings = FirestoreSettings()
    settings.cacheSettings = MemoryCacheSettings()
    let db = Firestore(projectID: "probe-project", settings: settings)
    do {
      _ = try await db
        .runTransaction(withOptions: TransactionOptions(maxAttempts: 1)) { _, _ -> Any? in
          NSException(name: .genericException, reason: "tx boom", userInfo: nil).raise()
          return nil
        }
      fputs("Expected runTransaction to fail when updateBlock raises NSException\n", stderr)
      exit(1)
    } catch {
      exit(0)
    }
  }

  private nonisolated static func currentPhysFootprintBytes() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(
      MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
    )
    let kr = withUnsafeMutablePointer(to: &info) { ptr in
      ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
        task_info(task_self_trap(), task_flavor_t(TASK_VM_INFO), intPtr, &count)
      }
    }
    return kr == KERN_SUCCESS ? info.phys_footprint : 0
  }

  private nonisolated static func probeGzipCompress(_ input: Data) -> Data? {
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
    guard initRC == Z_OK else { return nil }
    defer { deflateEnd(&z) }
    var out = Data()
    var chunk = [UInt8](repeating: 0, count: 65536)
    let rc: Int32 = input.withUnsafeBytes { inRaw in
      guard let inBase = inRaw.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
      z.next_in = UnsafeMutablePointer(mutating: inBase)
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
    return rc == Z_STREAM_END ? out : nil
  }

  private nonisolated static func probeH2Frame(type: UInt8,
                                               flags: UInt8,
                                               streamID: UInt32,
                                               payload: Data) -> Data {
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

  private nonisolated static func probeHPACKLiteral(_ name: String, _ value: String) -> Data {
    var out = Data([0x00])
    out.append(UInt8(name.utf8.count))
    out.append(contentsOf: name.utf8)
    out.append(UInt8(value.utf8.count))
    out.append(contentsOf: value.utf8)
    return out
  }

  /// FT-02 RSS ceiling probe: streams 40 x 4 MiB (160 MiB decompressed) all-zero gzip frames
  /// (~4 KiB compressed each) while the consumer pauses before draining, asserting peak
  /// `phys_footprint` delta stays bounded under 64 MiB.
  private nonisolated static func runHTTP2GzipBombRSSCapProbe() async -> Never {
    guard let compressed4MiB = probeGzipCompress(Data(repeating: 0x00, count: 4 * 1024 * 1024))
    else {
      fputs("Failed to gzip-compress 4 MiB probe payload\n", stderr)
      exit(3)
    }
    var grpcMsg = Data(capacity: 5 + compressed4MiB.count)
    grpcMsg.append(1)
    var beLen = UInt32(compressed4MiB.count).bigEndian
    withUnsafeBytes(of: &beLen) { grpcMsg.append(contentsOf: $0) }
    grpcMsg.append(compressed4MiB)
    let frozenGrpcMsg = grpcMsg

    guard let server = LoopbackRawH2ProbeServer(receiveBufferSize: nil, handler: { fd in
      // Read 24-byte preface + client SETTINGS + WINDOW_UPDATE + HEADERS before responding.
      var preface = [UInt8](repeating: 0, count: 24)
      guard LoopbackRawH2ProbeServer.readExact(fd: fd, into: &preface) else { return }
      let settings = probeH2Frame(type: 0x4, flags: 0, streamID: 0, payload: Data())
      guard LoopbackRawH2ProbeServer.writeAll(fd: fd, data: settings) else { return }

      // Wait for client HEADERS on stream 1.
      while true {
        var hdr = [UInt8](repeating: 0, count: 9)
        guard LoopbackRawH2ProbeServer.readExact(fd: fd, into: &hdr) else { return }
        let len = (Int(hdr[0]) << 16) | (Int(hdr[1]) << 8) | Int(hdr[2])
        let ftype = hdr[3]
        let flags = hdr[4]
        var body = [UInt8](repeating: 0, count: len)
        if len > 0, !LoopbackRawH2ProbeServer.readExact(fd: fd, into: &body) { return }
        if ftype == 0x4, (flags & 0x1) == 0 {
          _ = LoopbackRawH2ProbeServer.writeAll(
            fd: fd,
            data: probeH2Frame(type: 0x4, flags: 0x1, streamID: 0, payload: Data())
          )
        } else if ftype == 0x1 {
          break
        }
      }

      var respHdr = Data([0x88])
      respHdr.append(probeHPACKLiteral("content-type", "application/grpc"))
      respHdr.append(probeHPACKLiteral("grpc-encoding", "gzip"))
      _ = LoopbackRawH2ProbeServer.writeAll(
        fd: fd,
        data: probeH2Frame(type: 0x1, flags: 0x4, streamID: 1, payload: respHdr)
      )
      for _ in 0 ..< 40 {
        let frame = probeH2Frame(type: 0x0, flags: 0, streamID: 1, payload: frozenGrpcMsg)
        if !LoopbackRawH2ProbeServer.writeAll(fd: fd, data: frame) { return }
      }
      let trailers = probeH2Frame(
        type: 0x1,
        flags: 0x5,
        streamID: 1,
        payload: probeHPACKLiteral("grpc-status", "0")
      )
      _ = LoopbackRawH2ProbeServer.writeAll(fd: fd, data: trailers)
      // Keep the socket open and drain client WINDOW_UPDATE / SETTINGS ACKs until the client
      // finishes reading all 40 messages and closes the connection (avoids TCP RST under slower
      // TSan/ASan decompression).
      var drain = [UInt8](repeating: 0, count: 512)
      while true {
        let n = Darwin.read(fd, &drain, drain.count)
        if n > 0 { continue }
        if n < 0, errno == EINTR { continue }
        break
      }
    }) else {
      fputs("Failed to start loopback raw H2 gzip bomb server\n", stderr)
      exit(3)
    }
    defer { server.stop() }

    let baselineFootprint = currentPhysFootprintBytes()
    let transport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: server.port,
        useTLS: false,
        maxInboundMessageBytes: 8 * 1024 * 1024,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false,
        maxConnectionInboundBufferBytes: 12 * 1024 * 1024
      )
    )

    do {
      let stream = try await transport.openServerStream(
        path: "/probe.Gzip/Bomb",
        request: Data(),
        metadata: GRPCMetadata()
      )
      // Pause consumer for 250ms while the server delivers all 40 compressed frames (160 MiB
      // uncompressed if unbounded!).
      try await Task.sleep(nanoseconds: 250_000_000)
      var peakDelta: UInt64 = 0
      let pausedFootprint = currentPhysFootprintBytes()
      if pausedFootprint > baselineFootprint {
        peakDelta = max(peakDelta, pausedFootprint - baselineFootprint)
      }

      var count = 0
      var finalStatus: GRPCStatus?
      for await ev in stream.incoming {
        let nowFootprint = currentPhysFootprintBytes()
        if nowFootprint > baselineFootprint {
          peakDelta = max(peakDelta, nowFootprint - baselineFootprint)
        }
        switch ev {
        case .initialHeaders:
          break
        case let .message(data):
          guard data.count == 4 * 1024 * 1024 else {
            fputs("Unexpected decompressed message size: \(data.count)\n", stderr)
            await transport.shutdown()
            exit(1)
          }
          count += 1
        case let .closed(st):
          finalStatus = st
        }
      }
      await transport.shutdown()

      guard count == 40, finalStatus?.code == .ok else {
        fputs(
          "Expected 40 messages + .ok, got count=\(count) "
            + "status=\(String(describing: finalStatus))\n",
          stderr
        )
        exit(1)
      }
      let maxAllowedDelta: UInt64 = 64 * 1024 * 1024
      if peakDelta > maxAllowedDelta {
        fputs(
          "FT-02 gzip bomb RSS delta exceeded cap: \(peakDelta / (1024 * 1024)) MiB > 64 MiB\n",
          stderr
        )
        exit(1)
      }
      exit(0)
    } catch {
      await transport.shutdown()
      fputs("Unexpected error in http2-gzip-bomb-rss-cap: \(error)\n", stderr)
      exit(1)
    }
  }

  /// FT-01 RSS & latency probe: blasts 5,000 PING + empty SETTINGS frames while stalling server TCP
  /// reads (`SO_RCVBUF = 4096`), asserting clean disconnect within 1.5s and `phys_footprint` delta
  /// under 24 MiB.
  private nonisolated static func runHTTP2ControlFloodRSSCapProbe() async -> Never {
    guard let server = LoopbackRawH2ProbeServer(receiveBufferSize: 4096, handler: { fd in
      var preface = [UInt8](repeating: 0, count: 24)
      guard LoopbackRawH2ProbeServer.readExact(fd: fd, into: &preface) else { return }
      let settings = probeH2Frame(type: 0x4, flags: 0, streamID: 0, payload: Data())
      guard LoopbackRawH2ProbeServer.writeAll(fd: fd, data: settings) else { return }

      // Stop reading from the socket and flood PING + empty SETTINGS frames.
      let pingFrame = probeH2Frame(
        type: 0x6,
        flags: 0,
        streamID: 0,
        payload: Data("FLOOD001".utf8)
      )
      let emptySettings = probeH2Frame(type: 0x4, flags: 0, streamID: 0, payload: Data())
      var batch = Data(capacity: (pingFrame.count + emptySettings.count) * 50)
      for _ in 0 ..< 50 {
        batch.append(pingFrame)
        batch.append(emptySettings)
      }
      for _ in 0 ..< 50 {
        if !LoopbackRawH2ProbeServer.writeAll(fd: fd, data: batch) {
          return
        }
      }
      usleep(1_000_000)
    }) else {
      fputs("Failed to start loopback control flood server\n", stderr)
      exit(3)
    }
    defer { server.stop() }

    let baselineFootprint = currentPhysFootprintBytes()
    let start = Date()
    let transport = NWConnectionHTTP2Transport(
      configuration: HTTP2TransportConfiguration(
        host: "127.0.0.1",
        port: server.port,
        useTLS: false,
        keepaliveIntervalSeconds: nil,
        enablePathMonitor: false
      )
    )
    do {
      _ = try await transport.unaryCall(
        path: "/probe.Control/Flood",
        request: Data(),
        metadata: GRPCMetadata()
      )
      await transport.shutdown()
      fputs("Expected control-frame flood to abort connection\n", stderr)
      exit(1)
    } catch {
      let elapsed = Date().timeIntervalSince(start)
      let afterFootprint = currentPhysFootprintBytes()
      let delta = afterFootprint > baselineFootprint ? (afterFootprint - baselineFootprint) : 0
      await transport.shutdown()
      if elapsed > 2.0 {
        fputs("Control flood teardown took too long: \(elapsed)s\n", stderr)
        exit(1)
      }
      if delta > 24 * 1024 * 1024 {
        fputs(
          "FT-01 control flood RSS delta exceeded 24 MiB: \(delta / (1024 * 1024)) MiB\n",
          stderr
        )
        exit(1)
      }
      exit(0)
    }
  }
}

/// Minimal loopback TCP acceptor that accepts connections and closes them after a short delay
/// so `NWConnectionHTTP2Transport` completes TCP handshake and enters HTTP/2 initialization.
private final class LoopbackAcceptCloseServer: @unchecked Sendable {
  let port: UInt16
  private let listenFD: Int32
  private let queue = DispatchQueue(label: "audit.crash.probe.loopback")
  private let lock = NSLock()
  private var stopped = false

  private var isStopped: Bool {
    lock.withLock { stopped }
  }

  init?(closeAfterMillis: Int) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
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
    guard bindOK == 0, Darwin.listen(fd, 8) == 0 else {
      Darwin.close(fd)
      return nil
    }

    var boundAddr = sockaddr_in()
    var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameOK = withUnsafeMutablePointer(to: &boundAddr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.getsockname(fd, sa, &addrLen)
      }
    }
    guard nameOK == 0 else {
      Darwin.close(fd)
      return nil
    }

    listenFD = fd
    port = UInt16(bigEndian: boundAddr.sin_port)

    queue.async { [weak self] in
      while let self, !self.isStopped {
        var clientAddr = sockaddr_in()
        var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
          ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.accept(self.listenFD, sa, &clientLen)
          }
        }
        if clientFD < 0 { break }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(closeAfterMillis)) {
          Darwin.close(clientFD)
        }
      }
    }
  }

  func stop() {
    lock.withLock { stopped = true }
    Darwin.shutdown(listenFD, SHUT_RDWR)
    Darwin.close(listenFD)
  }
}

/// Minimal raw TCP loopback server used by `AuditCrashProbe` HTTP/2 RSS ceiling probes.
// SAFETY: `stopped` is synchronized by `lock`; client fds are closed exclusively by their
// worker closures.
private final class LoopbackRawH2ProbeServer: @unchecked Sendable {
  let port: UInt16
  private let listenFD: Int32
  private let queue = DispatchQueue(label: "audit.crash.probe.rawh2")
  private let lock = NSLock()
  private var stopped = false

  private var isStopped: Bool {
    lock.withLock { stopped }
  }

  init?(receiveBufferSize: Int32?, handler: @escaping @Sendable (Int32) -> Void) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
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
    guard bindOK == 0, Darwin.listen(fd, 8) == 0 else {
      Darwin.close(fd)
      return nil
    }

    var boundAddr = sockaddr_in()
    var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameOK = withUnsafeMutablePointer(to: &boundAddr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.getsockname(fd, sa, &addrLen)
      }
    }
    guard nameOK == 0 else {
      Darwin.close(fd)
      return nil
    }

    listenFD = fd
    port = UInt16(bigEndian: boundAddr.sin_port)

    queue.async { [weak self] in
      while let self, !self.isStopped {
        var clientAddr = sockaddr_in()
        var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
          ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.accept(self.listenFD, sa, &clientLen)
          }
        }
        if clientFD < 0 { break }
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
        DispatchQueue.global(qos: .userInitiated).async {
          defer { Darwin.close(clientFD) }
          handler(clientFD)
        }
      }
    }
  }

  func stop() {
    lock.withLock { stopped = true }
    Darwin.shutdown(listenFD, SHUT_RDWR)
    Darwin.close(listenFD)
  }

  static func readExact(fd: Int32, into buffer: inout [UInt8]) -> Bool {
    let totalCount = buffer.count
    var offset = 0
    while offset < totalCount {
      let n = buffer.withUnsafeMutableBytes { raw -> Int in
        guard let base = raw.baseAddress else { return -1 }
        return Darwin.read(fd, base.advanced(by: offset), totalCount - offset)
      }
      if n > 0 {
        offset += n
      } else if n < 0 && errno == EINTR {
        continue
      } else {
        return false
      }
    }
    return true
  }

  static func writeAll(fd: Int32, data: Data) -> Bool {
    guard !data.isEmpty else { return true }
    return data.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return true }
      var offset = 0
      while offset < data.count {
        let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
        if n > 0 {
          offset += n
        } else if n < 0 && errno == EINTR {
          continue
        } else {
          return false
        }
      }
      return true
    }
  }
}

/// Deeply nested `Encodable` linked list constructed and torn down iteratively so
/// `encoder-deep-recursion` tests encoder nesting depth without tripping stack overflow
/// during test setup or deallocation.
private final class DeepLinkedNode: Encodable {
  var value: Int
  var next: DeepLinkedNode?

  init(value: Int, next: DeepLinkedNode? = nil) {
    self.value = value
    self.next = next
  }

  static func makeChain(depth: Int) -> DeepLinkedNode {
    var head = DeepLinkedNode(value: depth)
    if depth > 0 {
      for i in stride(from: depth - 1, through: 0, by: -1) {
        head = DeepLinkedNode(value: i, next: head)
      }
    }
    return head
  }

  static func unlink(_ root: DeepLinkedNode) {
    var current: DeepLinkedNode? = root
    while let node = current {
      current = node.next
      node.next = nil
    }
  }
}
