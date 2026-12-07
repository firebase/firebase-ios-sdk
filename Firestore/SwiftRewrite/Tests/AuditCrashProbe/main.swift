import Darwin
import FirebaseFirestore
import FirestoreTransport
import Foundation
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
      let json = "{\"metadata\":{\"id\":\"b\",\"createTime\":\"999999999999999999-01-01T00:00:00Z\",\"version\":1,\"totalDocuments\":0,\"totalBytes\":0}}"
      do {
        _ = try reader.parse(Data("\(json.utf8.count)\(json)".utf8))
        fputs("Expected BundleError.invalidFormat for overflowing RFC3339 year\n", stderr)
        exit(1)
      } catch {
        exit(0)
      }

    case "bundle-timestamp-tz-overflow":
      let reader = BundleReader(databaseID: DatabaseID(projectID: "p"))
      let json = "{\"metadata\":{\"id\":\"b\",\"createTime\":\"2024-01-01T00:00:00+999999999999999999:00\",\"version\":1,\"totalDocuments\":0,\"totalBytes\":0}}"
      do {
        _ = try reader.parse(Data("\(json.utf8.count)\(json)".utf8))
        fputs("Expected BundleError.invalidFormat for overflowing RFC3339 timezone\n", stderr)
        exit(1)
      } catch {
        exit(0)
      }

    case "bundle-timestamp-hour-overflow":
      let reader = BundleReader(databaseID: DatabaseID(projectID: "p"))
      let json = "{\"metadata\":{\"id\":\"b\",\"createTime\":\"2024-01-01T999999999999999999:00:00Z\",\"version\":1,\"totalDocuments\":0,\"totalBytes\":0}}"
      do {
        _ = try reader.parse(Data("\(json.utf8.count)\(json)".utf8))
        fputs("Expected BundleError.invalidFormat for overflowing RFC3339 hour\n", stderr)
        exit(1)
      } catch {
        exit(0)
      }

    case "blob-slice-compare":
      let raw = Data([0, 1, 2, 3, 4])
      let slice = raw[2..<5]
      let lhs = Blob(bytes: slice)
      let rhs = Blob(bytes: Data([2, 3, 4]))
      let result = lhs.compare(rhs)
      guard result == .orderedSame else {
        fputs("Expected .orderedSame for equal slice and contiguous Blob, got \(result.rawValue)\n", stderr)
        exit(1)
      }
      exit(0)

    case "query-limit-int32-overflow":
      let serializer = FirestoreSerializer(databaseID: DatabaseID(projectID: "p"))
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
        let serializer = FirestoreSerializer(databaseID: DatabaseID(projectID: "p"))
        let localSerializer = LocalSerializer(remoteSerializer: serializer)
        let queue = SQLiteMutationQueue(sqlite: sqlite, uid: "u1", localSerializer: localSerializer)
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
      fputs("sqlite-next-batches-limit-overflow requires DEBUG build\n", stderr)
      exit(2)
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
      fputs("worker-executor-check-isolated requires DEBUG build\n", stderr)
      exit(2)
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

    default:
      fputs("Unknown probe: \(probe)\n", stderr)
      exit(2)
    }
  }

  private nonisolated static func runTransactionObjCExceptionProbe() async {
    let settings = FirestoreSettings()
    settings.cacheSettings = MemoryCacheSettings()
    let db = Firestore(projectID: "probe-project", settings: settings)
    do {
      _ = try await db.runTransaction(withOptions: TransactionOptions(maxAttempts: 1)) { _, _ -> Any? in
        NSException(name: .genericException, reason: "tx boom", userInfo: nil).raise()
        return nil
      }
      fputs("Expected runTransaction to fail when updateBlock raises NSException\n", stderr)
      exit(1)
    } catch {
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
  private var stopped = false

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

    self.listenFD = fd
    self.port = UInt16(bigEndian: boundAddr.sin_port)

    queue.async { [weak self] in
      while let self, !self.stopped {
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
    stopped = true
    Darwin.shutdown(listenFD, SHUT_RDWR)
    Darwin.close(listenFD)
  }
}
