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

#if os(macOS)
  import CryptoKit
  import FirestoreTransport
  import Foundation
  import XCTest

  /// Hardened HTTP/2, HPACK (RFC 7541), TLS security, and gRPC wire-protocol fault oracle
  /// against the in-repo Go `http2-fault-server` (built on demand into a temporary binary so no
  /// compiled executable is checked into Git).
  final class HTTP2FaultServerTests: XCTestCase {
    private static let buildLock = TestLockBox<URL?>(nil)

    private struct RunningServer {
      let process: Process
      let tempDir: URL
      let certDER: Data
      let altCertDER: Data
      let tlsH2Port: UInt16
      let goawayPort: UInt16
      let tlsH1Port: UInt16
      let tlsExpiredPort: UInt16
      let tlsWrongHostPort: UInt16
      let tlsAIACanaryPort: UInt16
      let tls11Port: UInt16
      let tls12RSANonPFSPort: UInt16
      let tls12CBCPort: UInt16
      let h2cPort: UInt16
      let rawH2Port: UInt16
      let big17MBSHA256: String

      func stop() {
        if process.isRunning {
          let exited = DispatchSemaphore(value: 0)
          process.terminationHandler = { _ in exited.signal() }
          process.terminate()
          if exited.wait(timeout: .now() + 2.0) == .timedOut, process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + 1.0)
          }
        }
        try? FileManager.default.removeItem(at: tempDir)
      }
    }

    private static func resolveGoBinary() -> URL? {
      for candidate in ["/usr/local/go/bin/go", "/opt/homebrew/bin/go", "/usr/bin/go"] {
        if FileManager.default.isExecutableFile(atPath: candidate) {
          return URL(fileURLWithPath: candidate)
        }
      }
      return nil
    }

    private static func ensureFaultServerBinary() throws -> URL {
      try buildLock.withLock { cached in
        if let cached, FileManager.default.isExecutableFile(atPath: cached.path) {
          return cached
        }
        let outputURL = FileManager.default.temporaryDirectory
          .appendingPathComponent(
            "firestore-swift-http2-fault-server-\(ProcessInfo.processInfo.processIdentifier)"
          )
        let sourceFile = OraclePaths.http2FaultServerSourceDir.appendingPathComponent("main.go")
        if FileManager.default.isExecutableFile(atPath: outputURL.path),
           let binDate = (try? FileManager.default
             .attributesOfItem(atPath: outputURL.path)[.modificationDate]) as? Date,
           let srcDate = (try? FileManager.default
             .attributesOfItem(atPath: sourceFile.path)[.modificationDate]) as? Date,
           binDate >= srcDate {
          cached = outputURL
          return outputURL
        }
        guard let goBin = resolveGoBinary() else {
          throw XCTSkip("Go compiler not installed; cannot build http2-fault-server")
        }
        let tempOutputURL = FileManager.default.temporaryDirectory
          .appendingPathComponent("firestore-swift-http2-fault-server-\(UUID().uuidString)")
        let proc = Process()
        proc.executableURL = goBin
        proc.currentDirectoryURL = OraclePaths.http2FaultServerSourceDir
        proc.arguments = ["build", "-o", tempOutputURL.path, "."]
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
          try? FileManager.default.removeItem(at: tempOutputURL)
          let errText = String(
            data: errPipe.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
          ) ?? ""
          throw NSError(
            domain: "HTTP2FaultServerTests",
            code: Int(proc.terminationStatus),
            userInfo: [NSLocalizedDescriptionKey: "Failed to build http2-fault-server: \(errText)"]
          )
        }
        try? FileManager.default.removeItem(at: outputURL)
        try FileManager.default.moveItem(at: tempOutputURL, to: outputURL)
        cached = outputURL
        return outputURL
      }
    }

    private func startFaultServer() throws -> RunningServer {
      let binary = try Self.ensureFaultServerBinary()

      let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("firestore-h2-fault-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

      let certURL = tmpDir.appendingPathComponent("cert.der")
      let portsURL = tmpDir.appendingPathComponent("ports.env")

      let proc = Process()
      proc.executableURL = binary
      proc.arguments = [certURL.path, portsURL.path]
      try proc.run()

      let deadline = Date().addingTimeInterval(5.0)
      while Date() < deadline {
        if let contents = try? String(contentsOf: portsURL, encoding: .utf8),
           contents.contains("BIG17MB_SHA256=") {
          var values: [String: String] = [:]
          for line in contents.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
              values[String(parts[0])] = String(parts[1])
            }
          }
          let certDER = try Data(contentsOf: certURL)
          let altCertHex = try XCTUnwrap(values["ALT_ROOT_DER_HEX"])
          let altCertDER = try Data(DiffOracleCodec.decodeHex(altCertHex))
          return try RunningServer(
            process: proc,
            tempDir: tmpDir,
            certDER: certDER,
            altCertDER: altCertDER,
            tlsH2Port: XCTUnwrap(values["TLS_H2_PORT"].flatMap(UInt16.init)),
            goawayPort: XCTUnwrap(values["GOAWAY_PORT"].flatMap(UInt16.init)),
            tlsH1Port: XCTUnwrap(values["TLS_H1_PORT"].flatMap(UInt16.init)),
            tlsExpiredPort: XCTUnwrap(values["TLS_EXPIRED_PORT"].flatMap(UInt16.init)),
            tlsWrongHostPort: XCTUnwrap(values["TLS_WRONG_HOST_PORT"].flatMap(UInt16.init)),
            tlsAIACanaryPort: XCTUnwrap(values["TLS_AIA_CANARY_PORT"].flatMap(UInt16.init)),
            tls11Port: XCTUnwrap(values["TLS_V11_PORT"].flatMap(UInt16.init)),
            tls12RSANonPFSPort: XCTUnwrap(values["TLS12_RSA_NON_PFS_PORT"].flatMap(UInt16.init)),
            tls12CBCPort: XCTUnwrap(values["TLS12_CBC_PORT"].flatMap(UInt16.init)),
            h2cPort: XCTUnwrap(values["H2C_PORT"].flatMap(UInt16.init)),
            rawH2Port: XCTUnwrap(values["RAW_H2_PORT"].flatMap(UInt16.init)),
            big17MBSHA256: XCTUnwrap(values["BIG17MB_SHA256"])
          )
        }
        Thread.sleep(forTimeInterval: 0.05)
      }
      proc.terminate()
      try? FileManager.default.removeItem(at: tmpDir)
      throw NSError(
        domain: "HTTP2FaultServerTests",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for ports.env"]
      )
    }

    func testFaultServerLaunchesAndCursorGRPCFrameBufferRoundTrips() throws {
      let server = try startFaultServer()
      defer { server.stop() }
      XCTAssertGreaterThan(server.tlsH2Port, 0)
      XCTAssertGreaterThan(server.goawayPort, 0)
      XCTAssertGreaterThan(server.tlsH1Port, 0)
      XCTAssertGreaterThan(server.tlsExpiredPort, 0)
      XCTAssertGreaterThan(server.tlsWrongHostPort, 0)
      XCTAssertGreaterThan(server.tlsAIACanaryPort, 0)
      XCTAssertGreaterThan(server.h2cPort, 0)
      XCTAssertGreaterThan(server.rawH2Port, 0)
      XCTAssertEqual(server.big17MBSHA256.count, 64)

      var frameBuf = GRPCFrameBuffer()
      let payload = Data("hello-firestore".utf8)
      let encoded = try GRPCFraming.encode(payload)
      let padded = Data([0x99, 0x88]) + encoded
      let nonZeroSlice = padded.dropFirst(2)
      frameBuf.append(nonZeroSlice)
      let decoded = try XCTUnwrap(frameBuf.decodeNext(maxMessageBytes: 1024))
      XCTAssertFalse(decoded.compressed)
      XCTAssertEqual(decoded.payload, payload)
      XCTAssertEqual(frameBuf.unreadByteCount, 0)

      var overflowBuf = GRPCFrameBuffer()
      try overflowBuf.append(GRPCFraming.encode(Data(repeating: 0xAA, count: 64)))
      XCTAssertThrowsError(try overflowBuf.decodeNext(maxMessageBytes: 16))
    }

    func testRFC7541HPACKAppendixCAndMalformedVectors() throws {
      struct VectorFile: Decodable {
        struct Step: Decodable {
          let hex: String
          let headers: [[String]]
        }

        struct Seq: Decodable {
          let name: String
          let maxDynamicTableSize: Int
          let steps: [Step]
        }

        struct Malformed: Decodable {
          let name: String
          let hex: String
          let maxDynamicTableSize: Int
          let maxHeaderListBytes: Int
        }

        let sequences: [Seq]
        let malformed: [Malformed]
      }

      let data = try Data(contentsOf: OraclePaths.hpackVectorsFile)
      let vectors = try JSONDecoder().decode(VectorFile.self, from: data)
      XCTAssertEqual(vectors.sequences.count, 4)
      XCTAssertEqual(vectors.malformed.count, 7)

      for seq in vectors.sequences {
        var decoder = HPACKDecoder(maxDynamicTableSize: seq.maxDynamicTableSize)
        for (idx, step) in seq.steps.enumerated() {
          let block = try Data(DiffOracleCodec.decodeHex(step.hex))
          let decoded = try decoder.decodeHeaderBlock(block)
          let expected = step.headers.map { ($0[0], $0[1]) }
          XCTAssertEqual(decoded.count, expected.count, "\(seq.name) step \(idx)")
          for (a, e) in zip(decoded, expected) {
            XCTAssertEqual(a.name, e.0, "\(seq.name) step \(idx)")
            XCTAssertEqual(a.value, e.1, "\(seq.name) step \(idx)")
          }
        }
      }

      for bad in vectors.malformed {
        var decoder = HPACKDecoder(
          maxDynamicTableSize: bad.maxDynamicTableSize,
          maxHeaderListBytes: bad.maxHeaderListBytes
        )
        let block = try Data(DiffOracleCodec.decodeHex(bad.hex))
        XCTAssertThrowsError(
          try decoder.decodeHeaderBlock(block),
          "Malformed HPACK '\(bad.name)' must throw"
        )
      }
    }

    func testNWConnectionHTTP2TransportTrailersUnaryMultiplexingAndHTTPStatusMapping() async throws {
      let server = try startFaultServer()
      defer { server.stop() }

      let transport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: "127.0.0.1",
          port: server.tlsH2Port,
          useTLS: true,
          customRootCADER: server.certDER
        )
      )

      // 1. Trailers-only fast-fail + exact percent-decoded grpc-message
      let s1 = try await transport.openServerStream(
        path: "/trailers-only", request: Data(), metadata: GRPCMetadata()
      )
      var connID1: String?
      var status1: GRPCStatus?
      for await ev in s1.incoming {
        if case let .initialHeaders(h) = ev { connID1 = h.firstValue(for: "x-conn-id") }
        if case let .closed(s) = ev { status1 = s }
      }
      XCTAssertEqual(status1?.code, .unauthenticated)
      XCTAssertEqual(status1?.message, "Unauthenticated fast-fail")
      let c1 = try XCTUnwrap(connID1)

      // 2. Second request must reuse the exact same HTTP/2 TCP connection (x-conn-id == connID1)
      let s2 = try await transport.openServerStream(
        path: "/midstream-error", request: Data(), metadata: GRPCMetadata()
      )
      var connID2: String?
      var msgs2: [Data] = []
      var status2: GRPCStatus?
      for await ev in s2.incoming {
        switch ev {
        case let .initialHeaders(h): connID2 = h.firstValue(for: "x-conn-id")
        case let .message(d): msgs2.append(d)
        case let .closed(s): status2 = s
        }
      }
      XCTAssertEqual(connID2, c1, "Expected HTTP/2 connection reuse across streams")
      XCTAssertEqual(msgs2, [Data("frame-1".utf8), Data("frame-2".utf8)])
      XCTAssertEqual(status2?.code, .unauthenticated)
      XCTAssertEqual(status2?.message, "Token expired mid-stream")

      // 3. unaryCall + outbound GRPCMetadata echo verification
      let reqBody = Data("unary-request-payload".utf8)
      let outMeta = GRPCMetadata([
        ("x-goog-request-params", "project_id=p1&database_id=(default)"),
        ("authorization", "Bearer secret-token"),
        ("x-firebase-appcheck", "appcheck-tok"),
        ("x-custom-bin", Data([0x01, 0x02, 0x03]).base64EncodedString()),
      ])
      let unary = try await transport.unaryCall(
        path: "/unary-echo",
        request: reqBody,
        metadata: outMeta
      )
      XCTAssertEqual(unary.response, reqBody)
      XCTAssertEqual(unary.headers.firstValue(for: "x-conn-id"), c1)
      XCTAssertEqual(
        unary.headers.firstValue(for: "x-echo-x-goog-request-params"),
        "project_id=p1&database_id=(default)"
      )
      XCTAssertEqual(unary.headers.firstValue(for: "x-echo-authorization"), "Bearer secret-token")
      XCTAssertEqual(unary.headers.firstValue(for: "x-echo-x-firebase-appcheck"), "appcheck-tok")

      // 4. Non-200 HTTP status codes (429 & 503) map to gRPC .unavailable
      for path in ["/http-429", "/http-503"] {
        let s = try await transport.openServerStream(
          path: path,
          request: Data(),
          metadata: GRPCMetadata()
        )
        var st: GRPCStatus?
        for await ev in s.incoming {
          if case let .closed(status) = ev { st = status }
        }
        XCTAssertEqual(st?.code, .unavailable, "Expected .unavailable for \(path)")
      }

      await transport.shutdown()
    }

    func testNWConnectionHTTP2TransportBidiLargePayloadsFloodCapAndBurst5000() async throws {
      let server = try startFaultServer()
      defer { server.stop() }

      let transport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: "127.0.0.1",
          port: server.tlsH2Port,
          useTLS: true,
          customRootCADER: server.certDER,
          maxHeaderListBytes: 1024 * 1024
        )
      )

      // 1. Full-duplex bidi echo including a 256 KiB upload
      let bidi = try await transport.openBidiStream(path: "/bidi-echo", metadata: GRPCMetadata())
      let bigUpload = Data((0 ..< (256 * 1024)).map { UInt8(($0 &* 13) & 0xFF) })
      let sent = [Data("req-1".utf8), bigUpload, Data("req-3".utf8)]
      for msg in sent {
        try await bidi.send(msg)
      }
      await bidi.halfClose()
      var echoed: [Data] = []
      var bidiStatus: GRPCStatus?
      for await ev in bidi.incoming {
        if case let .message(m) = ev { echoed.append(m) }
        if case let .closed(s) = ev { bidiStatus = s }
      }
      XCTAssertEqual(echoed, sent)
      XCTAssertEqual(bidiStatus?.code, .ok)

      // 2. Single 960 KiB header (/trailers1mb) AND 16x60 KiB multi-CONTINUATION
      // (/trailers1mb-multi)
      for (path, expectedPre) in [
        ("/trailers1mb", Data("before-1mb-trailer".utf8)),
        ("/trailers1mb-multi", Data("before-1mb-multi-trailer".utf8)),
      ] {
        let s = try await transport.openServerStream(
          path: path,
          request: Data(),
          metadata: GRPCMetadata()
        )
        var msgs: [Data] = []
        var st: GRPCStatus?
        for await ev in s.incoming {
          if case let .message(m) = ev { msgs.append(m) }
          if case let .closed(status) = ev { st = status }
        }
        XCTAssertEqual(msgs, [expectedPre], "Missing pre-trailer frame for \(path)")
        XCTAssertEqual(st?.code, .invalidArgument)
        XCTAssertEqual(st?.message, "Index required")
      }

      // 3. >2 MiB trailer flood must be rejected via maxHeaderListBytes
      let flood = try await transport.openServerStream(
        path: "/trailers-flood-2mb", request: Data(), metadata: GRPCMetadata()
      )
      var floodStatus: GRPCStatus?
      for await ev in flood.incoming {
        if case let .closed(s) = ev { floodStatus = s }
      }
      let unwrappedFlood = try XCTUnwrap(
        floodStatus,
        "Stream closed without emitting .closed error status"
      )
      XCTAssertEqual(
        unwrappedFlood.code,
        .resourceExhausted,
        "Expected >2 MiB header flood to fail with .resourceExhausted, got \(unwrappedFlood)"
      )

      // 4. /burst5000 (5,000 x 1 KiB frames = 5,120,000 bytes)
      let burst = try await transport.openServerStream(
        path: "/burst5000", request: Data(), metadata: GRPCMetadata()
      )
      var burstCount = 0
      var burstBytes = 0
      var burstStatus: GRPCStatus?
      for await ev in burst.incoming {
        if case let .message(m) = ev { burstCount += 1; burstBytes += m.count }
        if case let .closed(s) = ev { burstStatus = s }
      }
      XCTAssertEqual(burstCount, 5000)
      XCTAssertEqual(burstBytes, 5000 * 1024)
      XCTAssertEqual(burstStatus?.code, .ok)

      // 5. /big17mb with exact SHA-256 content verification
      let big = try await transport.openServerStream(
        path: "/big17mb", request: Data(), metadata: GRPCMetadata()
      )
      var bigPayload = Data()
      var bigStatus: GRPCStatus?
      for await ev in big.incoming {
        if case let .message(m) = ev { bigPayload.append(m) }
        if case let .closed(s) = ev { bigStatus = s }
      }
      XCTAssertEqual(bigPayload.count, 17 * 1024 * 1024)
      let actualSHA = SHA256.hash(data: bigPayload).map { String(format: "%02x", $0) }.joined()
      XCTAssertEqual(actualSHA, server.big17MBSHA256)
      XCTAssertEqual(bigStatus?.code, .ok)

      await transport.shutdown()
    }

    func testNWConnectionHTTP2TransportGoawayH2CNegativeTLSAndRawFrameFaults() async throws {
      let server = try startFaultServer()
      defer { server.stop() }

      // 1. GOAWAY drain + reconnect verifying new TCP connection (connID2 != connID1)
      let goawayTransport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: "127.0.0.1", port: server.goawayPort, useTLS: true, customRootCADER: server.certDER
        )
      )
      let g1 = try await goawayTransport.openServerStream(
        path: "/goaway", request: Data(), metadata: GRPCMetadata()
      )
      var g1Conn: String?
      var g1Msgs: [Data] = []
      var g1Status: GRPCStatus?
      for await ev in g1.incoming {
        if case let .initialHeaders(h) = ev { g1Conn = h.firstValue(for: "x-conn-id") }
        if case let .message(m) = ev { g1Msgs.append(m) }
        if case let .closed(s) = ev { g1Status = s }
      }
      XCTAssertEqual(g1Msgs, [Data("before-goaway".utf8), Data("after-goaway-drained".utf8)])
      XCTAssertEqual(g1Status?.code, .ok)

      let g2 = try await goawayTransport.openServerStream(
        path: "/trailers-only", request: Data(), metadata: GRPCMetadata()
      )
      var g2Conn: String?
      var g2Status: GRPCStatus?
      for await ev in g2.incoming {
        if case let .initialHeaders(h) = ev { g2Conn = h.firstValue(for: "x-conn-id") }
        if case let .closed(s) = ev { g2Status = s }
      }
      XCTAssertEqual(g2Status?.code, .unauthenticated)
      XCTAssertNotEqual(
        try XCTUnwrap(g1Conn),
        try XCTUnwrap(g2Conn),
        "GOAWAY reconnect must use a fresh connection"
      )
      await goawayTransport.shutdown()

      // 2. Negative TLS Security Suite
      let negativeConfigs: [(String, HTTP2TransportConfiguration)] = [
        (
          "untrusted_root",
          HTTP2TransportConfiguration(
            host: "127.0.0.1",
            port: server.tlsH2Port,
            useTLS: true,
            customRootCADER: nil
          )
        ),
        (
          "expired_cert",
          HTTP2TransportConfiguration(
            host: "127.0.0.1",
            port: server.tlsExpiredPort,
            useTLS: true,
            customRootCADER: server.certDER
          )
        ),
        (
          "wrong_san",
          HTTP2TransportConfiguration(
            host: "127.0.0.1",
            port: server.tlsWrongHostPort,
            useTLS: true,
            customRootCADER: server.certDER
          )
        ),
        (
          "alpn_http1_downgrade",
          HTTP2TransportConfiguration(
            host: "127.0.0.1",
            port: server.tlsH1Port,
            useTLS: true,
            customRootCADER: server.certDER
          )
        ),
        (
          "aia_canary_untrusted",
          HTTP2TransportConfiguration(
            host: "127.0.0.1",
            port: server.tlsAIACanaryPort,
            useTLS: true,
            customRootCADER: server.certDER
          )
        ),
        (
          "malformed_root_ca_der",
          HTTP2TransportConfiguration(
            host: "127.0.0.1",
            port: server.tlsH2Port,
            useTLS: true,
            customRootCADER: Data([0xDE, 0xAD, 0xBE, 0xEF])
          )
        ),
        (
          "tls_1_1_downgrade",
          HTTP2TransportConfiguration(
            host: "127.0.0.1",
            port: server.tls11Port,
            useTLS: true,
            customRootCADER: server.certDER
          )
        ),
        (
          "tls12_rsa_non_pfs_forbidden_by_rfc9113",
          HTTP2TransportConfiguration(
            host: "127.0.0.1",
            port: server.tls12RSANonPFSPort,
            useTLS: true,
            customRootCADER: server.certDER
          )
        ),
        (
          "tls12_cbc_forbidden_by_rfc9113",
          HTTP2TransportConfiguration(
            host: "127.0.0.1",
            port: server.tls12CBCPort,
            useTLS: true,
            customRootCADER: server.certDER
          )
        ),
      ]
      for (label, cfg) in negativeConfigs {
        let t = NWConnectionHTTP2Transport(configuration: cfg)
        do {
          _ = try await t.unaryCall(
            path: "/trailers-only",
            request: Data(),
            metadata: GRPCMetadata()
          )
          XCTFail("Negative TLS/ALPN case '\(label)' must fail")
        } catch let transportErr as TransportError {
          if label == "alpn_http1_downgrade" {
            switch transportErr {
            case let .alpnNegotiationFailed(negotiated):
              XCTAssertNotEqual(negotiated, "h2", "ALPN downgrade case must not negotiate h2")
            case .tlsFailed:
              break
            default:
              XCTFail(
                "ALPN downgrade case '\(label)' threw unexpected TransportError: \(transportErr)"
              )
            }
          } else {
            guard case .tlsFailed = transportErr else {
              XCTFail(
                "Negative TLS case '\(label)' must throw TransportError.tlsFailed, got \(transportErr)"
              )
              await t.shutdown()
              continue
            }
          }
        } catch {
          XCTFail("Negative TLS/ALPN case '\(label)' threw non-TransportError: \(error)")
        }
        await t.shutdown()
      }

      // Verify AIA network fetch canary received zero hits
      let h2cTransport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: "127.0.0.1",
          port: server.h2cPort,
          useTLS: false
        )
      )
      let aiaCheck = try await h2cTransport.unaryCall(
        path: "/aia-hits",
        request: Data(),
        metadata: GRPCMetadata()
      )
      XCTAssertEqual(
        aiaCheck.headers.firstValue(for: "x-aia-hits"),
        "0",
        "SecTrust attempted an AIA network fetch"
      )
      await h2cTransport.shutdown()

      // 3. Raw HTTP/2 Frame Fault Suite (PING ACK, RST_STREAM, ENHANCE_YOUR_CALM, 256 KiB flow
      // control)
      let rawTransport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: "127.0.0.1",
          port: server.rawH2Port,
          useTLS: false
        )
      )
      let pingResp = try await rawTransport.unaryCall(
        path: "/raw-ping",
        request: Data(),
        metadata: GRPCMetadata()
      )
      XCTAssertEqual(pingResp.headers.firstValue(for: "x-raw-ping-ack"), "1")
      XCTAssertEqual(pingResp.response, Data("pong".utf8))
      XCTAssertEqual(pingResp.trailers.firstValue(for: "grpc-status"), "0")

      do {
        _ = try await rawTransport.unaryCall(
          path: "/raw-rst-stream",
          request: Data(),
          metadata: GRPCMetadata()
        )
        XCTFail("/raw-rst-stream must fail with non-OK status")
      } catch let status as GRPCStatus {
        XCTAssertEqual(
          status.code,
          .internal,
          "/raw-rst-stream (INTERNAL_ERROR) must map to GRPCStatus(.internal), got \(status)"
        )
      } catch {
        XCTFail("/raw-rst-stream must fail with GRPCStatus(.internal), got \(error)")
      }

      do {
        _ = try await rawTransport.unaryCall(
          path: "/raw-enhance-your-calm",
          request: Data(),
          metadata: GRPCMetadata()
        )
        XCTFail("/raw-enhance-your-calm must fail cleanly")
      } catch let status as GRPCStatus {
        XCTAssertEqual(
          status.code,
          .resourceExhausted,
          "/raw-enhance-your-calm must map to GRPCStatus(.resourceExhausted), got \(status)"
        )
        XCTAssertTrue(
          status.message.contains("too_many_pings"),
          "Expected GOAWAY debug data 'too_many_pings' in status message, got '\(status.message)'"
        )
      } catch {
        XCTFail(
          "/raw-enhance-your-calm must fail with GRPCStatus(.resourceExhausted), got \(error)"
        )
      }

      let flowPayload = Data(repeating: 0x42, count: 256 * 1024)
      let flowResp = try await rawTransport.unaryCall(
        path: "/raw-flow-control-256k",
        request: flowPayload,
        metadata: GRPCMetadata()
      )
      XCTAssertEqual(flowResp.response, Data("ok".utf8))
      XCTAssertEqual(flowResp.trailers.firstValue(for: "grpc-status"), "0")
      await rawTransport.shutdown()
    }

    func testFT03CrossAnchorTLSResumptionIsolationAndFT02LiveGzipBombBackpressure() async throws {
      let server = try startFaultServer()
      defer { server.stop() }

      // 1. FT-03: Establish a valid TLS 1.3 connection with `server.certDER`, then dial the exact
      // same host:port using an unrelated `server.altCertDER`. Cached TLS session tickets must
      // never
      // bypass `SecTrust` custom anchor verification.
      let trustedTransport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: "127.0.0.1",
          port: server.tlsH2Port,
          useTLS: true,
          customRootCADER: server.certDER,
          enablePathMonitor: false
        )
      )
      _ = try await trustedTransport.ping(timeoutSeconds: 3.0)
      await trustedTransport.shutdown()

      let mismatchedAnchorTransport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: "127.0.0.1",
          port: server.tlsH2Port,
          useTLS: true,
          customRootCADER: server.altCertDER,
          enablePathMonitor: false
        )
      )
      do {
        _ = try await mismatchedAnchorTransport.ping(timeoutSeconds: 3.0)
        await mismatchedAnchorTransport.shutdown()
        XCTFail("Mismatched customRootCADER must not resume cached TLS session from prior anchor")
      } catch let transportErr as TransportError {
        guard case .tlsFailed = transportErr else {
          await mismatchedAnchorTransport.shutdown()
          XCTFail("Expected .tlsFailed for mismatched customRootCADER, got \(transportErr)")
          return
        }
      }
      await mismatchedAnchorTransport.shutdown()

      // 2. FT-02: Live TLS 1.3 gzip bomb stream with tight 6 MiB inbound buffer budget must pause
      // decompression cleanly under slow consumer reads and still deliver all 20 x 2 MiB messages.
      let gzipTransport = NWConnectionHTTP2Transport(
        configuration: HTTP2TransportConfiguration(
          host: "127.0.0.1",
          port: server.tlsH2Port,
          useTLS: true,
          customRootCADER: server.certDER,
          maxInboundMessageBytes: 4 * 1024 * 1024,
          enablePathMonitor: false,
          maxConnectionInboundBufferBytes: 6 * 1024 * 1024
        )
      )
      let stream = try await gzipTransport.openServerStream(
        path: "/gzip-bomb-stream",
        request: Data(),
        metadata: GRPCMetadata()
      )
      // Pause briefly before draining so the server fills the wire ahead of consumption.
      try await Task.sleep(nanoseconds: 150_000_000)
      var msgCount = 0
      var totalBytes = 0
      var finalStatus: GRPCStatus?
      for await ev in stream.incoming {
        switch ev {
        case .initialHeaders:
          break
        case let .message(data):
          msgCount += 1
          totalBytes += data.count
        case let .closed(status):
          finalStatus = status
        }
      }
      XCTAssertEqual(msgCount, 20)
      XCTAssertEqual(totalBytes, 20 * 2 * 1024 * 1024)
      XCTAssertEqual(finalStatus?.code, .ok)

      // 3. FT-02: Multi-message gzipped unary response must reject cleanly with `.unimplemented`.
      do {
        _ = try await gzipTransport.unaryCall(
          path: "/gzip-unary-multi-bomb",
          request: Data(),
          metadata: GRPCMetadata()
        )
        XCTFail("Expected multi-message gzipped unary RPC to fail with .unimplemented")
      } catch let status as GRPCStatus {
        XCTAssertEqual(status.code, .unimplemented)
      }
      await gzipTransport.shutdown()
    }
  }
#endif
