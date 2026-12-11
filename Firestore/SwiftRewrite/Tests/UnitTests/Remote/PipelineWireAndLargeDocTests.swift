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

import struct FirebaseFirestore.FirestoreErrorCode
@testable import FirestoreCore
@testable import FirestoreTransport
import Foundation
import XCTest

// MARK: - Test Support Mocks (Swift 6 Safe)

private final class PipelineLockedBox<Value>: @unchecked Sendable {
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

  func withLock<T>(_ body: (inout Value) -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return body(&storage)
  }
}

private final class PipelineMockServerStream: TransportServerStream, @unchecked Sendable {
  let incoming: AsyncStream<TransportEvent>
  private let continuation: AsyncStream<TransportEvent>.Continuation
  private let onCancel: @Sendable () -> Void

  init(events: [TransportEvent],
       autoFinish: Bool = true,
       onCancel: @escaping @Sendable () -> Void = {}) {
    var captured: AsyncStream<TransportEvent>.Continuation!
    incoming = AsyncStream { cont in
      captured = cont
    }
    continuation = captured
    self.onCancel = onCancel
    for ev in events {
      continuation.yield(ev)
    }
    if autoFinish {
      continuation.finish()
    }
  }

  func cancel() async {
    onCancel()
    continuation.finish()
  }
}

private final class PipelineMockBidiStream: TransportBidiStream, @unchecked Sendable {
  let incoming: AsyncStream<TransportEvent>
  private let continuation: AsyncStream<TransportEvent>.Continuation
  private let onSend: @Sendable (Data, PipelineMockBidiStream) async throws -> Void
  private let onCancel: @Sendable () -> Void

  init(onSend: @escaping @Sendable (Data, PipelineMockBidiStream) async throws -> Void,
       onCancel: @escaping @Sendable () -> Void = {}) {
    var captured: AsyncStream<TransportEvent>.Continuation!
    incoming = AsyncStream { cont in
      captured = cont
    }
    continuation = captured
    self.onSend = onSend
    self.onCancel = onCancel
  }

  func send(_ message: Data) async throws {
    try await onSend(message, self)
  }

  func push(_ event: TransportEvent) {
    continuation.yield(event)
  }

  func halfClose() async {
    continuation.finish()
  }

  func cancel() async {
    onCancel()
    continuation.finish()
  }
}

private actor PipelineMockTransport: FirestoreTransport {
  nonisolated let requiresWriteStreamHandshakeAck = false
  nonisolated let supportsAutoReconnect = false

  struct CallRecord: Sendable {
    let path: String
    let request: Data
    let metadata: GRPCMetadata
  }

  typealias UnaryResponse = (response: Data, headers: GRPCMetadata, trailers: GRPCMetadata)
  typealias UnaryHandler = @Sendable (String, Data, GRPCMetadata) async throws -> UnaryResponse
  typealias ServerStreamHandler =
    @Sendable (String, Data, GRPCMetadata) async throws -> any TransportServerStream
  typealias BidiStreamHandler =
    @Sendable (String, GRPCMetadata) async throws -> any TransportBidiStream

  private(set) var unaryCalls: [CallRecord] = []
  private(set) var serverStreamCalls: [CallRecord] = []
  private var unaryHandler: UnaryHandler?
  private var serverStreamHandler: ServerStreamHandler?
  private var bidiStreamHandler: BidiStreamHandler?

  func setUnaryHandler(_ handler: @escaping UnaryHandler) {
    unaryHandler = handler
  }

  func setServerStreamHandler(_ handler: @escaping ServerStreamHandler) {
    serverStreamHandler = handler
  }

  func setBidiStreamHandler(_ handler: @escaping BidiStreamHandler) {
    bidiStreamHandler = handler
  }

  func unaryCall(path: String,
                 request: Data,
                 metadata: GRPCMetadata) async throws
    -> (response: Data, headers: GRPCMetadata, trailers: GRPCMetadata) {
    unaryCalls.append(CallRecord(path: path, request: request, metadata: metadata))
    guard let handler = unaryHandler else {
      throw TransportError.unimplemented("unused")
    }
    return try await handler(path, request, metadata)
  }

  func openServerStream(path: String,
                        request: Data,
                        metadata: GRPCMetadata) async throws -> any TransportServerStream {
    serverStreamCalls.append(CallRecord(path: path, request: request, metadata: metadata))
    guard let handler = serverStreamHandler else {
      return PipelineMockServerStream(events: [.closed(GRPCStatus(code: .ok))])
    }
    return try await handler(path, request, metadata)
  }

  func openBidiStream(path: String,
                      metadata: GRPCMetadata) async throws -> any TransportBidiStream {
    guard let handler = bidiStreamHandler else {
      throw TransportError.unimplemented("unused")
    }
    return try await handler(path, metadata)
  }

  func shutdown() async {}
}

private actor PipelineMockAuthProvider: AuthTokenProvider {
  private(set) var invalidateCount = 0

  func token(forceRefresh: Bool) async throws -> String? {
    "auth-tok"
  }

  func invalidateToken() async {
    invalidateCount += 1
  }
}

private actor PipelineMockAppCheckProvider: AppCheckTokenProvider {
  private(set) var invalidateCount = 0

  func token(forceRefresh: Bool) async throws -> String? {
    "appcheck-tok"
  }

  func invalidateToken() async {
    invalidateCount += 1
  }
}

// MARK: - Pipeline Wire-Golden, Engine, Converter & Large-Doc Tests

final class PipelineWireAndLargeDocTests: XCTestCase {
  private let dbID = DatabaseID(projectID: "demo-enterprise", databaseID: "(default)")
  private var serializer: RemoteSerializer {
    RemoteSerializer(databaseID: dbID)
  }

  private func makeTempDBURL() -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("firestore-pipeline-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("test.sqlite3")
  }

  // MARK: - 1. ExecutePipelineRequest Wire-Golden Tests

  func testExecutePipelineRequestCollectionGroupEmitsEmptyReferenceValue0x2A0x00() throws {
    let stage = PipelineStage(
      name: "collection_group",
      args: [.referencePath(""), .value(.string("books"))]
    )
    let pipeline = StructuredPipeline(stages: [stage])
    let reqBytes = try serializer.encodeExecutePipelineRequestBytes(pipeline)

    // Verify top-level database (1) and structured_pipeline (2) -> pipeline (1) -> stage (1)
    var r = ProtobufReader(reqBytes)
    var db = ""
    var stageName = ""
    var rawArgs: [Data] = []
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        db = try r.readString()
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        var sp = try r.readSubmessage()
        while let (sfn, swt) = try sp.nextTag() {
          if sfn == 1 {
            var p = try sp.readSubmessage()
            while let (pfn, pwt) = try p.nextTag() {
              if pfn == 1 {
                var st = try p.readSubmessage()
                while let (stfn, stwt) = try st.nextTag() {
                  switch stfn {
                  case 1: stageName = try st.readString()
                  case 2: try rawArgs.append(st.readBytes())
                  default: try st.skip(wireType: stwt)
                  }
                }
              } else {
                try p.skip(wireType: pwt)
              }
            }
          } else {
            try sp.skip(wireType: swt)
          }
        }
      default:
        try r.skip(wireType: wt)
      }
    }

    XCTAssertEqual(db, "projects/demo-enterprise/databases/(default)")
    XCTAssertEqual(stageName, "collection_group")
    XCTAssertEqual(rawArgs.count, 2)
    // CRITICAL: field 5 (`reference_value`) with empty `""` MUST emit tag 0x2A + len 0x00!
    XCTAssertEqual(rawArgs[0], Data([0x2A, 0x00]))
    // Field 17 (`string_value` = (17 << 3) | 2 = 0x8A 0x01) + len 5 + "books"
    XCTAssertEqual(rawArgs[1], Data([0x8A, 0x01, 0x05] + Array("books".utf8)))
  }

  func testExecutePipelineRequestAtomicOptimisticAndConsistencySelectors() throws {
    let pipeline = StructuredPipeline(
      stages: [PipelineStage(name: "collection", args: [.referencePath("/books")])],
      options: [
        "zeta": .value(.integer(2)),
        "alpha": .value(.string("one")),
      ]
    )

    // 1. Atomic optimistic auto-commit transaction
    let atomicBytes = try serializer.encodeExecutePipelineRequestBytes(
      pipeline,
      options: ExecutePipelineOptions(isAtomic: true)
    )
    // Exact trailing wire suffix for field 6 (`new_transaction.read_write.concurrency_mode = 1`)
    // followed by field 9 (`auto_commit_transaction = true`):
    //   0x32 0x04 (field 6, len 4)
    //     0x1A 0x02 (field 3 ReadWrite, len 2)
    //       0x10 0x01 (field 2 concurrency_mode = OPTIMISTIC(1))
    //   0x48 0x01 (field 9 auto_commit_transaction = true)
    let expectedAtomicSuffix = Data([0x32, 0x04, 0x1A, 0x02, 0x10, 0x01, 0x48, 0x01])
    XCTAssertTrue(
      atomicBytes.suffix(expectedAtomicSuffix.count) == expectedAtomicSuffix,
      "Expected exact OPTIMISTIC new_transaction + auto_commit_transaction wire bytes"
    )

    // Also parse full message and verify StructuredPipeline.options is sorted and has NO "atomic".
    var r = ProtobufReader(atomicBytes)
    var optionKeys: [String] = []
    var sawNewTransaction = false
    var sawAutoCommit = false
    var sawConcurrencyMode: Int32 = 0
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 2:
        var sp = try r.readSubmessage()
        while let (sfn, swt) = try sp.nextTag() {
          if sfn == 2 {
            var entry = try sp.readSubmessage()
            while let (efn, ewt) = try entry.nextTag() {
              if efn == 1 {
                try optionKeys.append(entry.readString())
              } else {
                try entry.skip(wireType: ewt)
              }
            }
          } else {
            try sp.skip(wireType: swt)
          }
        }
      case 6:
        sawNewTransaction = true
        var txOpts = try r.readSubmessage()
        while let (tfn, twt) = try txOpts.nextTag() {
          if tfn == 3 {
            var rw = try txOpts.readSubmessage()
            while let (rfn, rwt) = try rw.nextTag() {
              if rfn == 2 {
                sawConcurrencyMode = try rw.readInt32()
              } else {
                try rw.skip(wireType: rwt)
              }
            }
          } else {
            try txOpts.skip(wireType: twt)
          }
        }
      case 9:
        sawAutoCommit = try r.readBool()
      default:
        try r.skip(wireType: wt)
      }
    }
    XCTAssertEqual(optionKeys, ["alpha", "zeta"])
    XCTAssertFalse(optionKeys.contains("atomic"))
    XCTAssertTrue(sawNewTransaction)
    XCTAssertEqual(sawConcurrencyMode, 1)
    XCTAssertTrue(sawAutoCommit)

    // 2. Explicit transaction handle (field 5)
    let txHandle = Data([0xDE, 0xAD, 0xBE, 0xEF])
    let txBytes = try serializer.encodeExecutePipelineRequestBytes(
      pipeline,
      options: ExecutePipelineOptions(transaction: txHandle)
    )
    let expectedTxSuffix = Data([0x2A, 0x04, 0xDE, 0xAD, 0xBE, 0xEF])
    XCTAssertTrue(txBytes.suffix(expectedTxSuffix.count) == expectedTxSuffix)

    // 3. Explicit read_time (field 7)
    let readTime = Timestamp(seconds: 1_700_000_123, nanoseconds: 456)
    let rtBytes = try serializer.encodeExecutePipelineRequestBytes(
      pipeline,
      options: ExecutePipelineOptions(readTime: readTime)
    )
    var rtr = ProtobufReader(rtBytes)
    var decodedReadTime: Timestamp?
    while let (fn, wt) = try rtr.nextTag() {
      if fn == 7 {
        var sub = try rtr.readSubmessage()
        decodedReadTime = try serializer.readTimestamp(from: &sub)
      } else {
        try rtr.skip(wireType: wt)
      }
    }
    XCTAssertEqual(decodedReadTime, readTime)
  }

  func testPipelineValueAllCasesExactWireEncoding() throws {
    // 1. Empty & non-empty oneof string arms MUST always emit their field tags.
    XCTAssertEqual(try serializer.encodePipelineValueBytes(.referencePath("")), Data([0x2A, 0x00]))
    XCTAssertEqual(
      try serializer.encodePipelineValueBytes(.referencePath("/col/doc")),
      Data([0x2A, 0x08] + Array("/col/doc".utf8))
    )
    XCTAssertEqual(
      try serializer.encodePipelineValueBytes(.fieldReference("")),
      Data([0x9A, 0x01, 0x00])
    )
    XCTAssertEqual(
      try serializer.encodePipelineValueBytes(.fieldReference("a.b")),
      Data([0x9A, 0x01, 0x03] + Array("a.b".utf8))
    )
    XCTAssertEqual(
      try serializer.encodePipelineValueBytes(.variableReference("")),
      Data([0xB2, 0x01, 0x00])
    )
    XCTAssertEqual(
      try serializer.encodePipelineValueBytes(.variableReference("x")),
      Data([0xB2, 0x01, 0x01, UInt8(ascii: "x")])
    )

    // 2. .value with BSON Decimal128 round-trips cleanly through Value decoder
    let decBytes = try serializer.encodePipelineValueBytes(.value(.decimal128("123.45")))
    XCTAssertEqual(try serializer.decodeValueBytes(decBytes), .decimal128("123.45"))

    // 3. .function (field 20) with sorted options
    let fnVal = PipelineValue.function(
      name: "add",
      args: [.fieldReference("price"), .value(.integer(5))],
      options: ["z_opt": .value(.boolean(true)), "a_opt": .variableReference("v")]
    )
    let fnBytes1 = try serializer.encodePipelineValueBytes(fnVal)
    let fnBytes2 = try serializer.encodePipelineValueBytes(fnVal)
    XCTAssertEqual(fnBytes1, fnBytes2)
    var fnReader = ProtobufReader(fnBytes1)
    let fnTag = try fnReader.nextTag()
    XCTAssertEqual(fnTag?.fieldNumber, 20)
    XCTAssertEqual(fnTag?.wireType, .lengthDelimited)
    var fnSub = try fnReader.readSubmessage()
    var fnName = ""
    var fnArgCount = 0
    var fnOptionKeys: [String] = []
    while let (fn, wt) = try fnSub.nextTag() {
      switch fn {
      case 1: fnName = try fnSub.readString()
      case 2:
        fnArgCount += 1
        try fnSub.skip(wireType: wt)
      case 3:
        var entry = try fnSub.readSubmessage()
        while let (efn, ewt) = try entry.nextTag() {
          if efn == 1 { try fnOptionKeys.append(entry.readString()) }
          else { try entry.skip(wireType: ewt) }
        }
      default: try fnSub.skip(wireType: wt)
      }
    }
    XCTAssertEqual(fnName, "add")
    XCTAssertEqual(fnArgCount, 2)
    XCTAssertEqual(fnOptionKeys, ["a_opt", "z_opt"])

    // 4. .pipeline (field 21)
    let subPipeBytes = try serializer.encodePipelineValueBytes(
      .pipeline([PipelineStage(name: "subcollection", args: [.value(.string("reviews"))])])
    )
    var pipeR = ProtobufReader(subPipeBytes)
    let pipeTag = try pipeR.nextTag()
    XCTAssertEqual(pipeTag?.fieldNumber, 21)
    XCTAssertEqual(pipeTag?.wireType, .lengthDelimited)

    // 5. .map (field 6) with nested PipelineValue children & NFD/NFC distinct raw UTF-8 keys
    let nfd = RawUTF8Key("cafe\u{0301}")
    let nfc = RawUTF8Key("caf\u{00E9}")
    let mapBytes = try serializer.encodePipelineValueBytes(
      .map([
        nfd: .fieldReference("f1"),
        nfc: .variableReference("v1"),
      ])
    )
    var mapR = ProtobufReader(mapBytes)
    let mapTag = try mapR.nextTag()
    XCTAssertEqual(mapTag?.fieldNumber, 6)
    var mv = try mapR.readSubmessage()
    var seenKeys: [RawUTF8Key] = []
    var seenValFieldNums: [Int] = []
    while let (mfn, mwt) = try mv.nextTag() {
      if mfn == 1 {
        var entry = try mv.readSubmessage()
        while let (efn, ewt) = try entry.nextTag() {
          switch efn {
          case 1: try seenKeys.append(entry.readRawUTF8Key())
          case 2:
            var vSub = try entry.readSubmessage()
            if let (vfn, _) = try vSub.nextTag() {
              seenValFieldNums.append(vfn)
            }
          default: try entry.skip(wireType: ewt)
          }
        }
      } else {
        try mv.skip(wireType: mwt)
      }
    }
    XCTAssertEqual(seenKeys.count, 2)
    XCTAssertTrue(seenKeys.contains(nfd))
    XCTAssertTrue(seenKeys.contains(nfc))
    XCTAssertEqual(Set(seenValFieldNums), [19, 22])

    // 6. .array (field 9) with nested PipelineValue children
    let arrBytes = try serializer.encodePipelineValueBytes(
      .array([
        .fieldReference("a"),
        .function(name: "count", args: []),
        .mapFromStrings(["k": .variableReference("x")]),
      ])
    )
    var arrR = ProtobufReader(arrBytes)
    let arrTag = try arrR.nextTag()
    XCTAssertEqual(arrTag?.fieldNumber, 9)
    var av = try arrR.readSubmessage()
    var elemTags: [Int] = []
    while let (afn, awt) = try av.nextTag() {
      if afn == 1 {
        var elemSub = try av.readSubmessage()
        if let (efn, _) = try elemSub.nextTag() {
          elemTags.append(efn)
        }
      } else {
        try av.skip(wireType: awt)
      }
    }
    XCTAssertEqual(elemTags, [19, 20, 6])
  }

  // MARK: - 2. ExecutePipelineResponse Multi-Frame Merge, ExplainStats, Aliased Metadata & Empty Stream

  func testExecutePipelineResponseMultiFrameMergeExplainStatsAndAliasedMetadata() async throws {
    let t1 = Timestamp(seconds: 1_700_000_010, nanoseconds: 0)
    let t2 = Timestamp(seconds: 1_700_000_020, nanoseconds: 0)
    let t3 = Timestamp(seconds: 1_700_000_030, nanoseconds: 0)
    let cTime = Timestamp(seconds: 1_700_000_001, nanoseconds: 500)
    let uTime = Timestamp(seconds: 1_700_000_005, nanoseconds: 250)
    let txBytes = Data([0xAA, 0xBB, 0xCC])
    let explainRaw = Data([0x08, 0x2A, 0x12, 0x03, 0x66, 0x6F, 0x6F])

    // Frame 1: transaction + 2 named docs (doc2 has fields literally named __name__,
    // __create_time__, __update_time__) + execution_time t1
    var f1 = ProtobufWriter()
    f1.writeBytes(fieldNumber: 1, value: txBytes)
    try f1.writeMessage(fieldNumber: 2) { doc in
      doc.writeString(
        fieldNumber: 1,
        value: serializer.encodeKey(DocumentKey(canonical: "books/1"))
      )
      try serializer.writeMapFields(
        [RawUTF8Key("title"): .string("Dune")],
        fieldNumber: 2,
        to: &doc
      )
      doc.writeMessage(fieldNumber: 3) { serializer.writeTimestamp(cTime, to: &$0) }
      doc.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(uTime, to: &$0) }
    }
    try f1.writeMessage(fieldNumber: 2) { doc in
      doc.writeString(
        fieldNumber: 1,
        value: serializer.encodeKey(DocumentKey(canonical: "books/2"))
      )
      try serializer.writeMapFields(
        [
          RawUTF8Key("__name__"): .string("aliased-name"),
          RawUTF8Key("__create_time__"): .integer(123),
          RawUTF8Key("__update_time__"): .boolean(true),
        ],
        fieldNumber: 2,
        to: &doc
      )
    }
    f1.writeMessage(fieldNumber: 3) { serializer.writeTimestamp(t1, to: &$0) }

    // Frame 2: 1 nameless aggregate row + explain_stats (field 4) + execution_time t2
    var f2 = ProtobufWriter()
    try f2.writeMessage(fieldNumber: 2) { doc in
      try serializer.writeMapFields([RawUTF8Key("avg"): .double(4.75)], fieldNumber: 2, to: &doc)
    }
    f2.writeMessage(fieldNumber: 3) { serializer.writeTimestamp(t2, to: &$0) }
    f2.writeBytes(fieldNumber: 4, value: explainRaw)

    // Frame 3: 0 results + execution_time t3
    var f3 = ProtobufWriter()
    f3.writeMessage(fieldNumber: 3) { serializer.writeTimestamp(t3, to: &$0) }

    let transport = PipelineMockTransport()
    let frames = [f1.data, f2.data, f3.data]
    await transport.setServerStreamHandler { _, _, _ in
      PipelineMockServerStream(events: [
        .initialHeaders(GRPCMetadata()),
        .message(frames[0]),
        .message(frames[1]),
        .message(frames[2]),
        .closed(GRPCStatus(code: .ok)),
      ])
    }

    let client = try FirestoreClient(
      databaseID: dbID,
      persistenceMode: .memory(eagerGC: false),
      transport: transport
    )
    defer { Task { await client.terminate() } }

    let booksPipeline = StructuredPipeline(
      stages: [PipelineStage(name: "collection", args: [.referencePath("/books")])]
    )
    let merged = try await client.executePipeline(booksPipeline)
    XCTAssertEqual(merged.results.count, 3)
    XCTAssertEqual(merged.executionTime, t3)
    XCTAssertEqual(merged.transaction, txBytes)
    XCTAssertEqual(merged.explainStatsBytes, explainRaw)

    XCTAssertEqual(merged.results[0].key, DocumentKey(canonical: "books/1"))
    XCTAssertEqual(merged.results[0].createTime, cTime)
    XCTAssertEqual(merged.results[0].updateTime, uTime)
    XCTAssertEqual(merged.results[0].data.value(for: FieldPath(["title"])), .string("Dune"))

    XCTAssertEqual(merged.results[1].key, DocumentKey(canonical: "books/2"))
    XCTAssertNil(merged.results[1].createTime)
    XCTAssertNil(merged.results[1].updateTime)
    XCTAssertEqual(
      merged.results[1].data.fields[RawUTF8Key("__name__")],
      .string("aliased-name")
    )
    XCTAssertEqual(
      merged.results[1].data.fields[RawUTF8Key("__create_time__")],
      .integer(123)
    )
    XCTAssertEqual(
      merged.results[1].data.fields[RawUTF8Key("__update_time__")],
      .boolean(true)
    )

    XCTAssertNil(merged.results[2].key)
    XCTAssertNil(merged.results[2].createTime)
    XCTAssertNil(merged.results[2].updateTime)
    XCTAssertEqual(merged.results[2].data.value(for: FieldPath(["avg"])), .double(4.75))

    // Single message with 0 results and valid execution_time succeeds cleanly
    await transport.setServerStreamHandler { _, _, _ in
      PipelineMockServerStream(events: [
        .initialHeaders(GRPCMetadata()),
        .message(frames[2]),
        .closed(GRPCStatus(code: .ok)),
      ])
    }
    let emptyValid = try await client.executePipeline(booksPipeline)
    XCTAssertTrue(emptyValid.results.isEmpty)
    XCTAssertEqual(emptyValid.executionTime, t3)
  }

  func testP3_07_ExecutePipelineEmptyOkStreamThrowsInternalError() async throws {
    let transport = PipelineMockTransport()
    await transport.setServerStreamHandler { _, _, _ in
      PipelineMockServerStream(events: [
        .initialHeaders(GRPCMetadata()),
        .closed(GRPCStatus(code: .ok)),
      ])
    }

    let client = try FirestoreClient(
      databaseID: dbID,
      persistenceMode: .memory(eagerGC: false),
      transport: transport
    )
    defer { Task { await client.terminate() } }

    do {
      let pipeline = StructuredPipeline(
        stages: [PipelineStage(name: "collection", args: [.referencePath("/books")])]
      )
      _ = try await client.executePipeline(pipeline)
      XCTFail("Expected GRPCStatus(.internal) when stream closes .ok with 0 response messages")
    } catch let status as GRPCStatus {
      XCTAssertEqual(status.code, .internal)
      XCTAssertEqual(status.message, "Received empty response for RunPipeline")
    } catch {
      XCTFail("Expected GRPCStatus(.internal), got \(error)")
    }
  }

  func testExecutePipelineRuntimeOfflineTerminatedAuthAndTaskCancellation() async throws {
    // 1. Offline fail-fast with exact shipping message
    do {
      let transport = PipelineMockTransport()
      let client = try FirestoreClient(
        databaseID: dbID,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      defer { Task { await client.terminate() } }

      try await client.disableNetwork()
      do {
        _ = try await client.executePipeline(
          StructuredPipeline(stages: [PipelineStage(name: "database")])
        )
        XCTFail("Expected .unavailable when network is disabled")
      } catch let status as GRPCStatus {
        XCTAssertEqual(status.code, .unavailable)
        XCTAssertEqual(status.message, "Failed to get result from server.")
      }
      let calls = await transport.serverStreamCalls
      XCTAssertTrue(calls.isEmpty)
    }

    // 2. Terminated client fails with .failedPrecondition
    do {
      let transport = PipelineMockTransport()
      let client = try FirestoreClient(
        databaseID: dbID,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      await client.terminate()
      do {
        _ = try await client.executePipeline(
          StructuredPipeline(stages: [PipelineStage(name: "database")])
        )
        XCTFail("Expected .failedPrecondition after terminate()")
      } catch let err as EngineError {
        if case .failedPrecondition = err {
          // Expected
        } else {
          XCTFail("Expected failedPrecondition, got \(err)")
        }
      }
    }

    // 3. UNAUTHENTICATED invalidates Auth and AppCheck tokens
    do {
      let transport = PipelineMockTransport()
      let auth = PipelineMockAuthProvider()
      let appCheck = PipelineMockAppCheckProvider()
      await transport.setServerStreamHandler { _, _, _ in
        PipelineMockServerStream(events: [
          .closed(GRPCStatus(code: .unauthenticated, message: "expired")),
        ])
      }
      let client = try FirestoreClient(
        databaseID: dbID,
        persistenceMode: .memory(eagerGC: false),
        transport: transport,
        authProvider: auth,
        appCheckProvider: appCheck
      )
      defer { Task { await client.terminate() } }

      do {
        _ = try await client.executePipeline(
          StructuredPipeline(stages: [PipelineStage(name: "database")])
        )
        XCTFail("Expected .unauthenticated error")
      } catch let status as GRPCStatus {
        XCTAssertEqual(status.code, .unauthenticated)
      }
      let authInv = await auth.invalidateCount
      let appCheckInv = await appCheck.invalidateCount
      XCTAssertEqual(authInv, 1)
      XCTAssertEqual(appCheckInv, 1)
    }

    // 4. Structured Swift Task cancellation cancels active server stream immediately
    do {
      let transport = PipelineMockTransport()
      let streamOpened = XCTestExpectation(description: "stream opened")
      let streamCancelled = PipelineLockedBox(false)
      await transport.setServerStreamHandler { _, _, _ in
        let stream = PipelineMockServerStream(
          events: [.initialHeaders(GRPCMetadata())],
          autoFinish: false,
          onCancel: {
            streamCancelled.withLock { $0 = true }
          }
        )
        streamOpened.fulfill()
        return stream
      }
      let client = try FirestoreClient(
        databaseID: dbID,
        persistenceMode: .memory(eagerGC: false),
        transport: transport
      )
      defer { Task { await client.terminate() } }

      let task = Task {
        try await client.executePipeline(
          StructuredPipeline(stages: [PipelineStage(name: "database")])
        )
      }
      await fulfillment(of: [streamOpened], timeout: 2.0)
      task.cancel()

      do {
        _ = try await task.value
        XCTFail("Expected CancellationError when Task is cancelled mid-stream")
      } catch is CancellationError {
        // Expected
      }
      XCTAssertTrue(streamCancelled.value, "Active server stream must be cancelled on Task cancel")
    }
  }

  // MARK: - 3. Decimal128 NaN UnaryFilter Wire Tests

  func testP2_10_Decimal128NaNEmitsUnaryFilterIsNaNAndIsNotNaN() throws {
    func extractWhereFilterInfo(for filter: Filter) throws -> (
      filterOneofField: Int,
      unaryOp: Int32?,
      unaryField: String?
    ) {
      let query = Query(path: ResourcePath(["items"]), filters: [filter])
      let targetBytes = try serializer.encodeTargetBytes(query: query, targetID: 1)
      var r = ProtobufReader(targetBytes)
      while let (fn, wt) = try r.nextTag() {
        if fn == 2 { // QueryTarget
          var qt = try r.readSubmessage()
          while let (qfn, qwt) = try qt.nextTag() {
            if qfn == 2 { // StructuredQuery
              var sq = try qt.readSubmessage()
              while let (sfn, swt) = try sq.nextTag() {
                if sfn == 3 { // where Filter
                  var f = try sq.readSubmessage()
                  guard let (ffn, _) = try f.nextTag() else {
                    XCTFail("Empty Filter message")
                    return (0, nil, nil)
                  }
                  if ffn == 3 { // UnaryFilter
                    var uf = try f.readSubmessage()
                    var op: Int32?
                    var fieldPath: String?
                    while let (ufn, uwt) = try uf.nextTag() {
                      switch ufn {
                      case 1: op = try uf.readInt32()
                      case 2:
                        var fr = try uf.readSubmessage()
                        while let (frfn, frwt) = try fr.nextTag() {
                          if frfn == 2 { fieldPath = try fr.readString() }
                          else { try fr.skip(wireType: frwt) }
                        }
                      default: try uf.skip(wireType: uwt)
                      }
                    }
                    return (3, op, fieldPath)
                  }
                  return (ffn, nil, nil)
                } else {
                  try sq.skip(wireType: swt)
                }
              }
            } else {
              try qt.skip(wireType: qwt)
            }
          }
        } else {
          try r.skip(wireType: wt)
        }
      }
      return (0, nil, nil)
    }

    let eqDecNaN = try extractWhereFilterInfo(
      for: .field(FieldPath(["amount"]), .equal, .decimal128("NaN"))
    )
    XCTAssertEqual(eqDecNaN.filterOneofField, 3)
    XCTAssertEqual(eqDecNaN.unaryOp, 2) // IS_NAN
    XCTAssertEqual(eqDecNaN.unaryField, "amount")

    let neqDecNaN = try extractWhereFilterInfo(
      for: .field(FieldPath(["amount"]), .notEqual, .decimal128("NaN"))
    )
    XCTAssertEqual(neqDecNaN.filterOneofField, 3)
    XCTAssertEqual(neqDecNaN.unaryOp, 4) // IS_NOT_NAN
    XCTAssertEqual(neqDecNaN.unaryField, "amount")

    let eqDoubleNaN = try extractWhereFilterInfo(
      for: .field(FieldPath(["amount"]), .equal, .double(.nan))
    )
    XCTAssertEqual(eqDoubleNaN.filterOneofField, 3)
    XCTAssertEqual(eqDoubleNaN.unaryOp, 2)

    // Invalid lowercase "nan" falls back to .normal map -> FieldFilter (field 2), NOT UnaryFilter
    let invalidLowerNaN = try extractWhereFilterInfo(
      for: .field(FieldPath(["amount"]), .equal, .decimal128("nan"))
    )
    XCTAssertEqual(invalidLowerNaN.filterOneofField, 2)

    // Finite Decimal128 -> FieldFilter (field 2)
    let finiteDec = try extractWhereFilterInfo(
      for: .field(FieldPath(["amount"]), .equal, .decimal128("42.5"))
    )
    XCTAssertEqual(finiteDec.filterOneofField, 2)
  }

  // MARK: - 4. QueryToPipelineConverter Tests

  func testQueryToPipelineConverterSourcesFiltersOrderByLimitAndCursors() throws {
    // 1. Source stages: collection, collection_group, document
    let collStages = try QueryToPipelineConverter.convert(Query(path: ResourcePath(["books"])))
    XCTAssertEqual(
      collStages[0],
      PipelineStage(name: "collection", args: [.referencePath("/books")])
    )
    XCTAssertEqual(
      collStages[1],
      PipelineStage(
        name: "sort",
        args: [.mapFromStrings(["direction": .value(.string("ascending")),
                                "expression": .fieldReference("__name__")])]
      )
    )

    let cgStages = try QueryToPipelineConverter.convert(
      Query(path: ResourcePath([]), collectionGroup: "reviews")
    )
    XCTAssertEqual(
      cgStages[0],
      PipelineStage(
        name: "collection_group",
        args: [.referencePath(""), .value(.string("reviews"))]
      )
    )

    let docStages = try QueryToPipelineConverter.convert(
      Query(path: ResourcePath(["books", "b1"]))
    )
    XCTAssertEqual(
      docStages[0],
      PipelineStage(name: "documents", args: [.referencePath("/books/b1")])
    )

    // 2. All 10 FilterOperators + existence guard rules (notEqual / notIn omit exists)
    let opCases: [(FilterOperator, FirestoreValue, String, Bool)] = [
      (.equal, .integer(1), "equal", true),
      (.notEqual, .integer(1), "not_equal", false),
      (.lessThan, .integer(5), "less_than", true),
      (.lessThanOrEqual, .integer(5), "less_than_or_equal", true),
      (.greaterThan, .integer(5), "greater_than", true),
      (.greaterThanOrEqual, .integer(5), "greater_than_or_equal", true),
      (.arrayContains, .string("a"), "array_contains", true),
      (.arrayContainsAny, .array([.string("a")]), "array_contains_any", true),
      (.in, .array([.integer(1)]), "equal_any", true),
      (.notIn, .array([.integer(1)]), "not_equal_any", false),
    ]
    for (op, val, expectedFn, expectsExistsGuard) in opCases {
      let q = Query(path: ResourcePath(["col"]), filters: [.field(FieldPath(["f"]), op, val)])
      let stages = try QueryToPipelineConverter.convert(q)
      let cmp = PipelineValue.function(name: expectedFn, args: [.fieldReference("f"), .value(val)])
      let expectedExpr: PipelineValue = expectsExistsGuard
        ? .function(
          name: "and",
          args: [.function(name: "exists", args: [.fieldReference("f")]), cmp]
        )
        : cmp
      XCTAssertEqual(stages[1], PipelineStage(name: "where", args: [expectedExpr]), "op: \(op)")
    }

    // 3. Composite AND / OR filters
    let compositeQ = Query(
      path: ResourcePath(["col"]),
      filters: [
        .or([
          .field(FieldPath(["a"]), .equal, .integer(1)),
          .and([
            .field(FieldPath(["b"]), .notEqual, .integer(2)),
            .field(FieldPath(["c"]), .greaterThan, .integer(3)),
          ]),
        ]),
      ]
    )
    let compositeStages = try QueryToPipelineConverter.convert(compositeQ)
    let expectedComposite = PipelineValue.function(
      name: "or",
      args: [
        .function(
          name: "and",
          args: [
            .function(name: "exists", args: [.fieldReference("a")]),
            .function(name: "equal", args: [.fieldReference("a"), .value(.integer(1))]),
          ]
        ),
        .function(
          name: "and",
          args: [
            .function(name: "not_equal", args: [.fieldReference("b"), .value(.integer(2))]),
            .function(
              name: "and",
              args: [
                .function(name: "exists", args: [.fieldReference("c")]),
                .function(name: "greater_than", args: [.fieldReference("c"), .value(.integer(3))]),
              ]
            ),
          ]
        ),
      ]
    )
    XCTAssertEqual(compositeStages[1], PipelineStage(name: "where", args: [expectedComposite]))

    // 4. Explicit orderBy existence checks (NEVER deduplicated against notEqual)
    let neqOrderQ = Query(
      path: ResourcePath(["col"]),
      filters: [.field(FieldPath(["x"]), .notEqual, .integer(0))],
      orderBy: [OrderBy(field: FieldPath(["x"]), direction: .ascending)]
    )
    let neqOrderStages = try QueryToPipelineConverter.convert(neqOrderQ)
    XCTAssertEqual(
      neqOrderStages[1],
      PipelineStage(
        name: "where",
        args: [.function(name: "not_equal", args: [.fieldReference("x"), .value(.integer(0))])]
      )
    )
    XCTAssertEqual(
      neqOrderStages[2],
      PipelineStage(name: "where", args: [.function(name: "exists", args: [.fieldReference("x")])])
    )

    // 5. limit(toLast:) without explicit orderBy throws EngineError.invalidArgument
    let badLimitLastQ = Query(path: ResourcePath(["col"]), limit: 3, limitType: .last)
    XCTAssertThrowsError(try QueryToPipelineConverter.convert(badLimitLastQ)) { err in
      guard case .invalidArgument = err as? EngineError else {
        return XCTFail("Expected EngineError.invalidArgument, got \(err)")
      }
    }

    // 6. limit(toLast:) with explicit orderBy reverses sort, limits, then restores sort
    let goodLimitLastQ = Query(
      path: ResourcePath(["col"]),
      orderBy: [OrderBy(field: FieldPath(["score"]), direction: .ascending)],
      limit: 5,
      limitType: .last
    )
    let limitLastStages = try QueryToPipelineConverter.convert(goodLimitLastQ)
    let ascSort = PipelineStage(
      name: "sort",
      args: [
        .mapFromStrings(["direction": .value(.string("ascending")),
                         "expression": .fieldReference("score")]),
        .mapFromStrings(["direction": .value(.string("ascending")),
                         "expression": .fieldReference("__name__")]),
      ]
    )
    let descSort = PipelineStage(
      name: "sort",
      args: [
        .mapFromStrings(["direction": .value(.string("descending")),
                         "expression": .fieldReference("score")]),
        .mapFromStrings(["direction": .value(.string("descending")),
                         "expression": .fieldReference("__name__")]),
      ]
    )
    XCTAssertEqual(limitLastStages[2], descSort)
    XCTAssertEqual(limitLastStages[3], PipelineStage(name: "limit", args: [.value(.integer(5))]))
    XCTAssertEqual(limitLastStages[4], ascSort)

    // 7. 4-way cursor truth table (startAt/startAfter/endAt/endBefore x asc/desc)
    func singleCursorStage(dir: OrderBy.Direction,
                           isEnd: Bool,
                           inclusive: Bool) throws -> PipelineStage {
      let bound = Bound(position: [.integer(10)], inclusive: inclusive)
      let q = Query(
        path: ResourcePath(["col"]),
        orderBy: [OrderBy(field: FieldPath(["v"]), direction: dir)],
        startAt: isEnd ? nil : bound,
        endAt: isEnd ? bound : nil
      )
      let stages = try QueryToPipelineConverter.convert(q)
      // stages: [0]=collection, [1]=where(exists v), [2]=where(cursor), [3]=sort
      return stages[2]
    }

    XCTAssertEqual(
      try singleCursorStage(dir: .ascending, isEnd: false, inclusive: true),
      PipelineStage(
        name: "where",
        args: [
          .function(
            name: "greater_than_or_equal",
            args: [.fieldReference("v"), .value(.integer(10))]
          ),
        ]
      )
    )
    XCTAssertEqual(
      try singleCursorStage(dir: .ascending, isEnd: false, inclusive: false),
      PipelineStage(
        name: "where",
        args: [.function(name: "greater_than", args: [.fieldReference("v"), .value(.integer(10))])]
      )
    )
    XCTAssertEqual(
      try singleCursorStage(dir: .descending, isEnd: false, inclusive: true),
      PipelineStage(
        name: "where",
        args: [
          .function(
            name: "less_than_or_equal",
            args: [.fieldReference("v"), .value(.integer(10))]
          ),
        ]
      )
    )
    XCTAssertEqual(
      try singleCursorStage(dir: .descending, isEnd: false, inclusive: false),
      PipelineStage(
        name: "where",
        args: [.function(name: "less_than", args: [.fieldReference("v"), .value(.integer(10))])]
      )
    )
    XCTAssertEqual(
      try singleCursorStage(dir: .ascending, isEnd: true, inclusive: true),
      PipelineStage(
        name: "where",
        args: [
          .function(
            name: "less_than_or_equal",
            args: [.fieldReference("v"), .value(.integer(10))]
          ),
        ]
      )
    )
    XCTAssertEqual(
      try singleCursorStage(dir: .ascending, isEnd: true, inclusive: false),
      PipelineStage(
        name: "where",
        args: [.function(name: "less_than", args: [.fieldReference("v"), .value(.integer(10))])]
      )
    )
    XCTAssertEqual(
      try singleCursorStage(dir: .descending, isEnd: true, inclusive: true),
      PipelineStage(
        name: "where",
        args: [
          .function(
            name: "greater_than_or_equal",
            args: [.fieldReference("v"), .value(.integer(10))]
          ),
        ]
      )
    )
    XCTAssertEqual(
      try singleCursorStage(dir: .descending, isEnd: true, inclusive: false),
      PipelineStage(
        name: "where",
        args: [.function(name: "greater_than", args: [.fieldReference("v"), .value(.integer(10))])]
      )
    )

    // 8. Multi-component mixed-direction lexicographic cursor (a asc, b desc, __name__ desc)
    let refVal = FirestoreValue.reference(
      DocumentReferenceValue(databaseID: dbID, key: DocumentKey(canonical: "col/d2"))
    )
    let multiCursorQ = Query(
      path: ResourcePath(["col"]),
      orderBy: [
        OrderBy(field: FieldPath(["a"]), direction: .ascending),
        OrderBy(field: FieldPath(["b"]), direction: .descending),
      ],
      startAt: Bound(position: [.integer(2), .integer(10), refVal], inclusive: true)
    )
    let multiCursorStages = try QueryToPipelineConverter.convert(multiCursorQ)
    let expectedMultiCursor = PipelineValue.function(
      name: "or",
      args: [
        .function(name: "greater_than", args: [.fieldReference("a"), .value(.integer(2))]),
        .function(
          name: "and",
          args: [
            .function(name: "equal", args: [.fieldReference("a"), .value(.integer(2))]),
            .function(name: "less_than", args: [.fieldReference("b"), .value(.integer(10))]),
          ]
        ),
        .function(
          name: "and",
          args: [
            .function(name: "equal", args: [.fieldReference("a"), .value(.integer(2))]),
            .function(name: "equal", args: [.fieldReference("b"), .value(.integer(10))]),
            .function(
              name: "less_than_or_equal",
              args: [.fieldReference("__name__"), .value(refVal)]
            ),
          ]
        ),
      ]
    )
    XCTAssertEqual(multiCursorStages[2], PipelineStage(name: "where", args: [expectedMultiCursor]))
  }

  // MARK: - 5. Deep Nesting, __serialized_map__ / __serialized_array__ & Large Docs

  /// Builds a nested `FirestoreValue` map of `depth` nested maps around `.string("leaf")`.
  private func makeNestedMapValue(depth: Int) -> FirestoreValue {
    var current: FirestoreValue = .string("leaf")
    for level in stride(from: depth, through: 1, by: -1) {
      current = .map([RawUTF8Key("k\(level)"): current])
    }
    return current
  }

  /// Encodes a `MapValue` wire payload with `__serialized_map__` chunks every `chunkSize` levels
  /// so no single `ProtobufReader` frame exceeds `defaultMaxDepth = 128`.
  private func encodeChunkedMapValue(depth: Int, chunkSize: Int = 25) -> Data {
    var currentValueBytes: Data = {
      var w = ProtobufWriter()
      w.writeString(fieldNumber: 17, value: "leaf", emitDefault: true)
      return w.data
    }()

    var levelsInCurrentChunk = 0
    for level in stride(from: depth, through: 1, by: -1) {
      // Build MapValue { fields: { "k<level>": currentValueBytes } }
      var mapW = ProtobufWriter()
      mapW.writeMessage(fieldNumber: 1) { entry in
        entry.writeString(fieldNumber: 1, value: "k\(level)")
        entry.writePreencodedMessage(fieldNumber: 2, payload: currentValueBytes)
      }
      let mapBytes = mapW.data
      levelsInCurrentChunk += 1

      if level == 1 {
        return mapBytes
      }

      if levelsInCurrentChunk >= chunkSize {
        // Wrap `mapBytes` in MapValue { "__serialized_map__": bytes(mapBytes) }
        var wrapperMapW = ProtobufWriter()
        wrapperMapW.writeMessage(fieldNumber: 1) { entry in
          entry.writeString(fieldNumber: 1, value: "__serialized_map__")
          entry.writeMessage(fieldNumber: 2) { valW in
            valW.writeBytes(fieldNumber: 18, value: mapBytes, emitDefault: true)
          }
        }
        var wrappedValueW = ProtobufWriter()
        wrappedValueW.writePreencodedMessage(fieldNumber: 6, payload: wrapperMapW.data)
        currentValueBytes = wrappedValueW.data
        levelsInCurrentChunk = 0
      } else {
        var valW = ProtobufWriter()
        valW.writePreencodedMessage(fieldNumber: 6, payload: mapBytes)
        currentValueBytes = valW.data
      }
    }
    return Data()
  }

  func testDeepNestingSerializedMapAndArrayUnpackingAndRejection() throws {
    XCTAssertEqual(ProtobufReader.defaultMaxDepth, 128)
    XCTAssertEqual(UnsafeProtobufReader.defaultMaxDepth, 128)

    // 1. Unchunked depth-30 Document (~95 protobuf frames) decodes under defaultMaxDepth = 128
    let depth30DocData = ObjectValue([RawUTF8Key("root"): makeNestedMapValue(depth: 29)])
    let depth30Bytes = try serializer.encodeDocumentBytes(
      key: DocumentKey(canonical: "deep/d30"),
      data: depth30DocData
    )
    let decoded30 = try serializer.decodeDocumentBytes(depth30Bytes)
    XCTAssertEqual(decoded30.data, depth30DocData)

    // 2. Chunked __serialized_map__ Value at exact logical depth 100 unpacks transparently
    let chunked100MapBytes = encodeChunkedMapValue(depth: 100, chunkSize: 25)
    var val100W = ProtobufWriter()
    val100W.writePreencodedMessage(fieldNumber: 6, payload: chunked100MapBytes)
    let decoded100 = try serializer.decodeValueBytes(val100W.data)
    XCTAssertEqual(decoded100, makeNestedMapValue(depth: 100))

    // 3. Chunked __serialized_map__ Value at logical depth 101 MUST reject cleanly
    let chunked101MapBytes = encodeChunkedMapValue(depth: 101, chunkSize: 25)
    var val101W = ProtobufWriter()
    val101W.writePreencodedMessage(fieldNumber: 6, payload: chunked101MapBytes)
    XCTAssertThrowsError(try serializer.decodeValueBytes(val101W.data)) { err in
      XCTAssertEqual(err as? ProtobufWireError, .recursionLimitExceeded)
    }

    // 4. Document with 99 nested maps inside top-level field (total logical depth 100 including
    // document root) unpacks cleanly in both Document and ExecutePipelineResponse!
    let chunked99MapBytes = encodeChunkedMapValue(depth: 99, chunkSize: 25)
    var doc100W = ProtobufWriter()
    doc100W.writeString(
      fieldNumber: 1,
      value: serializer.encodeKey(DocumentKey(canonical: "deep/d100"))
    )
    doc100W.writeMessage(fieldNumber: 2) { entry in
      entry.writeString(fieldNumber: 1, value: "tree")
      entry.writeMessage(fieldNumber: 2) { vw in
        vw.writePreencodedMessage(fieldNumber: 6, payload: chunked99MapBytes)
      }
    }
    let decodedDoc100 = try serializer.decodeDocumentBytes(doc100W.data)
    XCTAssertEqual(
      decodedDoc100.data,
      ObjectValue([RawUTF8Key("tree"): makeNestedMapValue(depth: 99)])
    )

    // Also verify ExecutePipelineResponse unpacks the exact same deep document
    var pipeRespW = ProtobufWriter()
    pipeRespW.writePreencodedMessage(fieldNumber: 2, payload: doc100W.data)
    let decodedPipe100 = try serializer.decodeExecutePipelineResponseBytes(pipeRespW.data)
    XCTAssertEqual(decodedPipe100.results.count, 1)
    XCTAssertEqual(
      decodedPipe100.results[0].data,
      ObjectValue([RawUTF8Key("tree"): makeNestedMapValue(depth: 99)])
    )

    // Document with 100 nested maps inside top-level field (total logical depth 101) rejects
    var doc101W = ProtobufWriter()
    doc101W.writeString(
      fieldNumber: 1,
      value: serializer.encodeKey(DocumentKey(canonical: "deep/d101"))
    )
    doc101W.writeMessage(fieldNumber: 2) { entry in
      entry.writeString(fieldNumber: 1, value: "tree")
      entry.writeMessage(fieldNumber: 2) { vw in
        vw.writePreencodedMessage(fieldNumber: 6, payload: chunked100MapBytes)
      }
    }
    XCTAssertThrowsError(try serializer.decodeDocumentBytes(doc101W.data)) { err in
      XCTAssertEqual(err as? ProtobufWireError, .recursionLimitExceeded)
    }

    // 5. __serialized_array__ unpacking (nested inside __serialized_map__) and depth-101 rejection
    var arrPayloadW = ProtobufWriter()
    try serializer.writeArrayValue([.integer(1), .string("two"), .boolean(true)], to: &arrPayloadW)
    var serializedArrValW = ProtobufWriter()
    serializedArrValW.writeMessage(fieldNumber: 6) { mw in
      mw.writeMessage(fieldNumber: 1) { entry in
        entry.writeString(fieldNumber: 1, value: "__serialized_array__")
        entry.writeMessage(fieldNumber: 2) { vw in
          vw.writeBytes(fieldNumber: 18, value: arrPayloadW.data, emitDefault: true)
        }
      }
    }
    XCTAssertEqual(
      try serializer.decodeValueBytes(serializedArrValW.data),
      .array([.integer(1), .string("two"), .boolean(true)])
    )

    // Mix __serialized_array__ at depth 100 (99 outer maps + 1 __serialized_array__ -> succeeds)
    // and at depth 101 (100 outer maps + 1 __serialized_array__ -> throws recursionLimitExceeded)
    func wrapValueInChunkedMaps(_ innerValBytes: Data, outerLevels: Int) -> Data {
      var cur = innerValBytes
      var inChunk = 0
      for level in stride(from: outerLevels, through: 1, by: -1) {
        var mapW = ProtobufWriter()
        mapW.writeMessage(fieldNumber: 1) { entry in
          entry.writeString(fieldNumber: 1, value: "m\(level)")
          entry.writePreencodedMessage(fieldNumber: 2, payload: cur)
        }
        inChunk += 1
        if inChunk >= 25 && level > 1 {
          var wrapMapW = ProtobufWriter()
          wrapMapW.writeMessage(fieldNumber: 1) { entry in
            entry.writeString(fieldNumber: 1, value: "__serialized_map__")
            entry.writeMessage(fieldNumber: 2) { vw in
              vw.writeBytes(fieldNumber: 18, value: mapW.data, emitDefault: true)
            }
          }
          var vw = ProtobufWriter()
          vw.writePreencodedMessage(fieldNumber: 6, payload: wrapMapW.data)
          cur = vw.data
          inChunk = 0
        } else {
          var vw = ProtobufWriter()
          vw.writePreencodedMessage(fieldNumber: 6, payload: mapW.data)
          cur = vw.data
        }
      }
      return cur
    }

    let arrayAtDepth100 = wrapValueInChunkedMaps(serializedArrValW.data, outerLevels: 99)
    let decodedArr100 = try serializer.decodeValueBytes(arrayAtDepth100)
    var expectedArr100: FirestoreValue = .array([.integer(1), .string("two"), .boolean(true)])
    for level in stride(from: 99, through: 1, by: -1) {
      expectedArr100 = .map([RawUTF8Key("m\(level)"): expectedArr100])
    }
    XCTAssertEqual(decodedArr100, expectedArr100)

    let arrayAtDepth101 = wrapValueInChunkedMaps(serializedArrValW.data, outerLevels: 100)
    XCTAssertThrowsError(try serializer.decodeValueBytes(arrayAtDepth101)) { err in
      XCTAssertEqual(err as? ProtobufWireError, .recursionLimitExceeded)
    }

    // 6. Malformed __serialized_map__ / __serialized_array__ (non-bytes) throw invalidProto
    let badMapVal = try serializer.encodeValueBytes(
      .map([RawUTF8Key("__serialized_map__"): .string("not-bytes")])
    )
    XCTAssertThrowsError(try serializer.decodeValueBytes(badMapVal)) { err in
      XCTAssertEqual(
        err as? SerializerError,
        .invalidProto("Invalid __serialized_map__ value: expected bytes.")
      )
    }

    let badArrVal = try serializer.encodeValueBytes(
      .map([RawUTF8Key("__serialized_array__"): .integer(99)])
    )
    XCTAssertThrowsError(try serializer.decodeValueBytes(badArrVal)) { err in
      XCTAssertEqual(
        err as? SerializerError,
        .invalidProto("Invalid __serialized_array__ value: expected bytes.")
      )
    }

    // 7. Directly chained same-level __serialized_map__ is NOT re-unwrapped
    var innerChainedMap = ProtobufWriter()
    innerChainedMap.writeMessage(fieldNumber: 1) { entry in
      entry.writeString(fieldNumber: 1, value: "__serialized_map__")
      entry.writeMessage(fieldNumber: 2) { vw in
        vw.writeBytes(fieldNumber: 18, value: Data([0x01, 0x02]), emitDefault: true)
      }
    }
    var outerChainedVal = ProtobufWriter()
    outerChainedVal.writeMessage(fieldNumber: 6) { mw in
      mw.writeMessage(fieldNumber: 1) { entry in
        entry.writeString(fieldNumber: 1, value: "__serialized_map__")
        entry.writeMessage(fieldNumber: 2) { vw in
          vw.writeBytes(fieldNumber: 18, value: innerChainedMap.data, emitDefault: true)
        }
      }
    }
    let decodedChained = try serializer.decodeValueBytes(outerChainedVal.data)
    XCTAssertEqual(
      decodedChained,
      .map([RawUTF8Key("__serialized_map__"): .bytes(Data([0x01, 0x02]))])
    )

    // 8. Local SQLite persistence decoders (`LocalSerializer`, `decodeMutationBytes`,
    // `WireFieldPredicate`) MUST NOT re-unpack literal `__serialized_map__` or
    // `__serialized_array__` maps that were already decoded into memory.
    let rawCorruptBytes = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    let literalSerializedMap: FirestoreValue = .map([
      RawUTF8Key("__serialized_map__"): .bytes(rawCorruptBytes),
    ])
    let literalSerializedArray: FirestoreValue = .map([
      RawUTF8Key("__serialized_array__"): .bytes(rawCorruptBytes),
    ])
    let localSer = LocalSerializer(remoteSerializer: serializer)
    let localDocKey = DocumentKey(canonical: "local_literal/doc1")
    let localDoc = MutableDocument(
      key: localDocKey,
      state: .found,
      version: Timestamp(seconds: 99, nanoseconds: 0),
      readTime: Timestamp(seconds: 99, nanoseconds: 0),
      data: ObjectValue([
        RawUTF8Key("m"): literalSerializedMap,
        RawUTF8Key("a"): literalSerializedArray,
      ])
    )
    let persistedDoc = try localSer.encodeMaybeDocument(localDoc)
    let reloadedDoc = try localSer.decodeMaybeDocument(
      persistedDoc,
      key: localDocKey,
      state: .found,
      readTime: localDoc.readTime
    )
    XCTAssertEqual(reloadedDoc, localDoc)

    // Verify WireFieldPredicate evaluates against literal map without re-unpacking
    let predicate = try XCTUnwrap(
      WireFieldPredicate.extract(
        from: Query(
          path: ResourcePath(["local_literal"]),
          filters: [.field(FieldPath(["m"]), .equal, literalSerializedMap)]
        )
      )
    )
    persistedDoc.withUnsafeBytes { raw in
      let buf = raw.bindMemory(to: UInt8.self)
      XCTAssertTrue(predicate.mightMatch(maybeDocumentBytes: buf, serializer: serializer))
    }

    // Verify LocalSerializer MutationBatch, TargetData, and overlay decodeMutationBytes
    let localMut = Mutation.set(
      key: localDocKey,
      data: localDoc.data,
      precondition: .none,
      transforms: []
    )
    let batch = MutationBatch(
      batchID: 7,
      localWriteTime: Timestamp(seconds: 99, nanoseconds: 0),
      mutations: [localMut]
    )
    XCTAssertEqual(try localSer.decodeMutationBatch(localSer.encodeMutationBatch(batch)), batch)
    XCTAssertEqual(
      try serializer.decodeMutationBytes(serializer.encodeMutationBytes(localMut)),
      localMut
    )
    let targetData = TargetData(
      target: Target(
        path: ResourcePath(["local_literal"]),
        filters: [.field(FieldPath(["m"]), .equal, literalSerializedMap)],
        startAt: Bound(position: [literalSerializedArray], inclusive: true)
      ),
      targetID: 4,
      sequenceNumber: 1
    )
    XCTAssertEqual(
      try localSer.decodeTargetData(localSer.encodeTargetData(targetData)),
      targetData
    )
  }

  func testDepth100And15_9MBLargeDocumentSQLiteRoundTrip() throws {
    // Verify transport 17 MiB / 1 MiB header limits for large documents
    let transportConfig = HTTP2TransportConfiguration(host: "127.0.0.1", port: 8080)
    XCTAssertEqual(HTTP2TransportConfiguration.defaultMaxMessageBytes, 17 * 1024 * 1024)
    XCTAssertEqual(transportConfig.maxInboundMessageBytes, 17 * 1024 * 1024)
    XCTAssertEqual(transportConfig.maxOutboundMessageBytes, 17 * 1024 * 1024)
    XCTAssertEqual(transportConfig.maxHeaderListBytes, 1024 * 1024)

    let dbURL = makeTempDBURL()
    defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

    let persistence = try SQLitePersistence(fileURL: dbURL)
    defer { persistence.close() }
    let store = LocalStore(
      persistence: persistence,
      initialUser: .unauthenticated,
      databaseID: dbID
    )

    // 1. Depth-100 document (doc root + 99 nested maps = 100 logical levels, ~300 protobuf frames)
    // round-trips cleanly through SQLiteRemoteDocumentCache, WireFieldPredicate,
    // SQLiteMutationQueue, and SQLiteDocumentOverlayCache!
    let deepKey = DocumentKey(canonical: "deep_docs/d100")
    let deepData = ObjectValue([
      RawUTF8Key("tag"): .string("deep100"),
      RawUTF8Key("nested"): makeNestedMapValue(depth: 99),
    ])
    let deepDoc = MutableDocument(
      key: deepKey,
      state: .found,
      version: Timestamp(seconds: 500, nanoseconds: 0),
      readTime: Timestamp(seconds: 500, nanoseconds: 0),
      data: deepData
    )
    _ = try store.applyRemoteDocuments(
      [deepDoc],
      snapshotVersion: Timestamp(seconds: 500, nanoseconds: 0)
    )

    let deepQuery = Query(
      path: ResourcePath(["deep_docs"]),
      filters: [.field(FieldPath(["tag"]), .equal, .string("deep100"))]
    )
    let queriedDeep = try store.executeQuery(deepQuery)
    XCTAssertEqual(queriedDeep.count, 1)
    XCTAssertEqual(queriedDeep[0].data, deepData)

    // Also verify local mutation + overlay SQLite round-trip for depth-100 document
    let deepLocalKey = DocumentKey(canonical: "deep_docs/d100_local")
    _ = try store.writeLocally(
      [.set(key: deepLocalKey, data: deepData, precondition: .none, transforms: [])],
      writeTime: Timestamp(seconds: 600, nanoseconds: 0)
    )
    let queriedLocalDeep = try store.executeQuery(
      Query(path: ResourcePath(["deep_docs", "d100_local"]))
    )
    XCTAssertEqual(queriedLocalDeep.count, 1)
    XCTAssertEqual(queriedLocalDeep[0].data, deepData)

    // 2. 15.9 MB document SQLite round-trip (matches LargeDocIntegrationTests payload size)
    let largePayloadSize = Int(15.9 * 1024 * 1024)
    let largeChunk = String(repeating: "a", count: largePayloadSize)
    let largeKey = DocumentKey(canonical: "large_docs/doc_15_9mb")
    let largeData = ObjectValue([
      RawUTF8Key("tag"): .string("large15_9"),
      RawUTF8Key("chunk"): .string(largeChunk),
    ])
    let largeDoc = MutableDocument(
      key: largeKey,
      state: .found,
      version: Timestamp(seconds: 700, nanoseconds: 0),
      readTime: Timestamp(seconds: 700, nanoseconds: 0),
      data: largeData
    )
    _ = try store.applyRemoteDocuments(
      [largeDoc],
      snapshotVersion: Timestamp(seconds: 700, nanoseconds: 0)
    )

    let largeQuery = Query(
      path: ResourcePath(["large_docs"]),
      filters: [.field(FieldPath(["tag"]), .equal, .string("large15_9"))]
    )
    let queriedLarge = try store.executeQuery(largeQuery)
    XCTAssertEqual(queriedLarge.count, 1)
    if case let .string(decodedChunk) = queriedLarge[0].data.value(for: FieldPath(["chunk"])) {
      XCTAssertEqual(decodedChunk.utf8.count, largePayloadSize)
      XCTAssertEqual(decodedChunk, largeChunk)
    } else {
      XCTFail("Expected 15.9 MB string chunk in decoded document")
    }
  }

  // MARK: - 6. 15.9 MB Client E2E (CRUD, Offline Query, Watch, Tx), >16 MB Reject & 1 MB Headers

  private func encodeWriteAckResponse(commitTime: Timestamp,
                                      streamToken: Data = Data([0x01])) -> Data {
    var w = ProtobufWriter()
    w.writeBytes(fieldNumber: 2, value: streamToken)
    w.writeMessage(fieldNumber: 3) { wr in
      wr.writeMessage(fieldNumber: 1) { serializer.writeTimestamp(commitTime, to: &$0) }
    }
    w.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(commitTime, to: &$0) }
    return w.data
  }

  private func encodeListenTargetChange(type: WatchTargetChangeType,
                                        targetIDs: [Int32] = [],
                                        resumeToken: Data = Data(),
                                        readTime: Timestamp? = nil) -> Data {
    var w = ProtobufWriter()
    w.writeMessage(fieldNumber: 2) { tc in
      tc.writeEnum(fieldNumber: 1, rawValue: type.rawValue)
      for tid in targetIDs {
        tc.writeInt32(fieldNumber: 2, value: tid, emitDefault: true)
      }
      if !resumeToken.isEmpty {
        tc.writeBytes(fieldNumber: 4, value: resumeToken)
      }
      if let readTime {
        tc.writeMessage(fieldNumber: 6) { serializer.writeTimestamp(readTime, to: &$0) }
      }
    }
    return w.data
  }

  private func encodeListenDocumentChange(key: DocumentKey,
                                          data: ObjectValue,
                                          updateTime: Timestamp,
                                          targetIDs: [Int32]) throws -> Data {
    var w = ProtobufWriter()
    try w.writeMessage(fieldNumber: 3) { dc in
      try dc.writeMessage(fieldNumber: 1) { docW in
        try serializer.writeDocument(key: key, data: data, to: &docW)
        docW.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(updateTime, to: &$0) }
      }
      for tid in targetIDs {
        dc.writeInt32(fieldNumber: 5, value: tid, emitDefault: true)
      }
    }
    return w.data
  }

  private func appendHPACKLiteralHeader(name: String, value: String, into out: inout Data) {
    func appendInt(_ intVal: Int, prefixBits: Int, firstByteMask: UInt8) {
      let maxPrefix = (1 << prefixBits) - 1
      if intVal < maxPrefix {
        out.append(firstByteMask | UInt8(intVal))
        return
      }
      out.append(firstByteMask | UInt8(maxPrefix))
      var rem = intVal - maxPrefix
      while rem >= 128 {
        out.append(UInt8((rem & 0x7F) | 0x80))
        rem >>= 7
      }
      out.append(UInt8(rem))
    }

    // RFC 7541 §6.2.2: Literal Header Field without Indexing — New Name (`0x00`)
    out.append(0x00)
    let nameBytes = Array(name.utf8)
    appendInt(nameBytes.count, prefixBits: 7, firstByteMask: 0x00)
    out.append(contentsOf: nameBytes)
    let valueBytes = Array(value.utf8)
    appendInt(valueBytes.count, prefixBits: 7, firstByteMask: 0x00)
    out.append(contentsOf: valueBytes)
  }

  func testF3_15_9MBLargeDocumentClientCRUDQueryWatchTransactionAndSQLiteCache() async throws {
    let dbURL = makeTempDBURL()
    defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

    let largeSize = Int(15.9 * 1024 * 1024)
    let largeChunk = String(repeating: "a", count: largeSize)
    let docKey = DocumentKey(canonical: "large_e2e/doc_15_9mb")
    let t1 = Timestamp(seconds: 1_700_000_100, nanoseconds: 0)
    let t2 = Timestamp(seconds: 1_700_000_200, nanoseconds: 0)

    let initialData = ObjectValue([
      RawUTF8Key("tag"): .string("large15_9"),
      RawUTF8Key("rev"): .integer(1),
      RawUTF8Key("chunk"): .string(largeChunk),
    ])
    let diffData = ObjectValue([
      RawUTF8Key("tag"): .string("large15_9"),
      RawUTF8Key("rev"): .integer(2),
      RawUTF8Key("differential_field"): .string("updated"),
      RawUTF8Key("chunk"): .string(largeChunk),
    ])
    let txData = ObjectValue([
      RawUTF8Key("tag"): .string("large15_9"),
      RawUTF8Key("rev"): .integer(3),
      RawUTF8Key("tx_updated"): .boolean(true),
      RawUTF8Key("chunk"): .string(largeChunk),
    ])

    let capturedWriteBytes = PipelineLockedBox<Int>(0)
    let capturedCommitBytes = PipelineLockedBox<Int>(0)
    let watchStreamBox = PipelineLockedBox<PipelineMockBidiStream?>(nil)
    let watchTargetIDBox = PipelineLockedBox<Int32>(0)
    let testSerializer = serializer

    let ackBytes = encodeWriteAckResponse(commitTime: t1)
    let noChangeT1Frame = encodeListenTargetChange(type: .noChange, readTime: t1)
    var preencodedInitialDocW = ProtobufWriter()
    try serializer.writeDocument(key: docKey, data: initialData, to: &preencodedInitialDocW)
    preencodedInitialDocW.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(t1, to: &$0) }
    let preencodedInitialDocBytes = preencodedInitialDocW.data

    let transport = PipelineMockTransport()
    await transport.setBidiStreamHandler { path, _ in
      if path == FirestoreClient.writeRPCPath {
        return PipelineMockBidiStream { payload, stream in
          var r = ProtobufReader(payload)
          var decodedMut: Mutation?
          while let (fn, wt) = try r.nextTag() {
            if fn == 3 {
              var sub = try r.readSubmessage()
              decodedMut = try testSerializer.readMutation(from: &sub)
            } else {
              try r.skip(wireType: wt)
            }
          }
          guard let decodedMut else {
            // Initial Write handshake frame contains only field 1 (`database`); wait for writes.
            return
          }
          capturedWriteBytes.withLock { $0 = payload.count }
          if case let .set(_, data, _, _) = decodedMut,
             case let .string(chunk) = data.value(for: FieldPath(["chunk"])),
             chunk.utf8.count == largeSize {
            stream.push(.message(ackBytes))
          } else {
            stream.push(.closed(GRPCStatus(code: .internal, message: "Bad 15.9 MB write wire")))
          }
        }
      }
      if path == FirestoreClient.listenRPCPath {
        let listenStream = PipelineMockBidiStream { payload, stream in
          var r = ProtobufReader(payload)
          var targetID: Int32?
          while let (fn, wt) = try r.nextTag() {
            if fn == 2 {
              var targetSub = try r.readSubmessage()
              while let (tfn, twt) = try targetSub.nextTag() {
                if tfn == 5 { targetID = try targetSub.readInt32() }
                else { try targetSub.skip(wireType: twt) }
              }
            } else {
              try r.skip(wireType: wt)
            }
          }
          if let tid = targetID {
            watchTargetIDBox.withLock { $0 = tid }
            var addW = ProtobufWriter()
            addW.writeMessage(fieldNumber: 2) { tc in
              tc.writeEnum(fieldNumber: 1, rawValue: WatchTargetChangeType.add.rawValue)
              tc.writeInt32(fieldNumber: 2, value: tid, emitDefault: true)
            }
            var docChangeW = ProtobufWriter()
            docChangeW.writeMessage(fieldNumber: 3) { dc in
              dc.writePreencodedMessage(fieldNumber: 1, payload: preencodedInitialDocBytes)
              dc.writeInt32(fieldNumber: 5, value: tid, emitDefault: true)
            }
            var currentW = ProtobufWriter()
            currentW.writeMessage(fieldNumber: 2) { tc in
              tc.writeEnum(fieldNumber: 1, rawValue: WatchTargetChangeType.current.rawValue)
              tc.writeInt32(fieldNumber: 2, value: tid, emitDefault: true)
              tc.writeBytes(fieldNumber: 4, value: Data([0xAA]))
            }
            stream.push(.message(addW.data))
            stream.push(.message(docChangeW.data))
            stream.push(.message(currentW.data))
            stream.push(.message(noChangeT1Frame))
          }
        }
        watchStreamBox.withLock { $0 = listenStream }
        return listenStream
      }
      throw TransportError.unimplemented(path)
    }

    // BatchGetDocuments handler for 15.9 MB transaction lookup
    var foundRespW = ProtobufWriter()
    try foundRespW.writeMessage(fieldNumber: 1) { docW in
      try serializer.writeDocument(key: docKey, data: diffData, to: &docW)
      docW.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(t2, to: &$0) }
    }
    foundRespW.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(t2, to: &$0) }
    let batchGetBytes = foundRespW.data

    await transport.setServerStreamHandler { path, _, _ in
      XCTAssertEqual(path, FirestoreClient.batchGetRPCPath)
      return PipelineMockServerStream(events: [
        .initialHeaders(GRPCMetadata()),
        .message(batchGetBytes),
        .closed(GRPCStatus(code: .ok)),
      ])
    }

    // Commit handler for 15.9 MB transaction write
    await transport.setUnaryHandler { path, request, _ in
      XCTAssertEqual(path, FirestoreClient.commitRPCPath)
      capturedCommitBytes.withLock { $0 = request.count }
      var r = ProtobufReader(request)
      var decodedMut: Mutation?
      while let (fn, wt) = try r.nextTag() {
        if fn == 2 {
          var sub = try r.readSubmessage()
          decodedMut = try testSerializer.readMutation(from: &sub)
        } else {
          try r.skip(wireType: wt)
        }
      }
      guard case let .set(_, data, _, _) = decodedMut,
            data.value(for: FieldPath(["tx_updated"])) == .boolean(true),
            case let .string(chunk) = data.value(for: FieldPath(["chunk"])),
            chunk.utf8.count == largeSize
      else {
        throw GRPCStatus(code: .internal, message: "Corrupt 15.9 MB transaction commit payload")
      }
      return (Data(), GRPCMetadata(), GRPCMetadata())
    }

    let client = try FirestoreClient(
      databaseID: dbID,
      persistenceMode: .sqlite(fileURL: dbURL),
      transport: transport
    )
    defer { Task { await client.terminate() } }

    // 1. 15.9 MB CRUD Write over WriteStream
    try await client.writeAndWait([
      .set(key: docKey, data: initialData, precondition: .none, transforms: []),
    ])
    XCTAssertGreaterThan(capturedWriteBytes.value, largeSize)
    XCTAssertLessThan(capturedWriteBytes.value, HTTP2TransportConfiguration.defaultMaxMessageBytes)

    // 2. 15.9 MB Watch Stream initialization + differential update
    let initialSnapExp = XCTestExpectation(description: "Initial 15.9 MB watch snapshot")
    let diffSnapExp = XCTestExpectation(description: "Differential 15.9 MB watch snapshot")
    let sawInitial = PipelineLockedBox(false)
    let sawDiff = PipelineLockedBox(false)

    let token = try await client.listen(
      to: Query(path: docKey.path),
      includeMetadataChanges: true
    ) { result in
      guard case let .success(snap) = result,
            !snap.isFromCache,
            let doc = snap.documents.first,
            case let .string(chunk) = doc.data.value(for: FieldPath(["chunk"])),
            chunk.utf8.count == largeSize
      else {
        return
      }
      if doc.data.value(for: FieldPath(["rev"])) == .integer(1) {
        let shouldFulfill = sawInitial.withLock { seen -> Bool in
          if seen { return false }
          seen = true
          return true
        }
        if shouldFulfill { initialSnapExp.fulfill() }
      } else if doc.data.value(for: FieldPath(["rev"])) == .integer(2),
                doc.data.value(for: FieldPath(["differential_field"])) == .string("updated") {
        let shouldFulfill = sawDiff.withLock { seen -> Bool in
          if seen { return false }
          seen = true
          return true
        }
        if shouldFulfill { diffSnapExp.fulfill() }
      }
    }

    await fulfillment(of: [initialSnapExp], timeout: 20.0)
    let activeTargetID = watchTargetIDBox.value
    XCTAssertGreaterThan(activeTargetID, 0)

    let diffWatchFrame = try encodeListenDocumentChange(
      key: docKey,
      data: diffData,
      updateTime: t2,
      targetIDs: [activeTargetID]
    )
    let noChangeT2Frame = encodeListenTargetChange(type: .noChange, readTime: t2)
    watchStreamBox.value?.push(.message(diffWatchFrame))
    watchStreamBox.value?.push(.message(noChangeT2Frame))
    await fulfillment(of: [diffSnapExp], timeout: 20.0)
    try await client.unlisten(token: token)

    // 3. Offline SQLite cache read & local full-scan query
    try await client.disableNetwork()
    let cachedDoc = try await client.getDocument(key: docKey, source: .cache)
    XCTAssertTrue(cachedDoc.isFromCache)
    XCTAssertEqual(
      cachedDoc.document.data.value(for: FieldPath(["differential_field"])),
      .string("updated")
    )
    if case let .string(cachedChunk) = cachedDoc.document.data.value(for: FieldPath(["chunk"])) {
      XCTAssertEqual(cachedChunk.utf8.count, largeSize)
    } else {
      XCTFail("Expected 15.9 MB chunk in cached document")
    }

    let cachedQuerySnap = try await client.getDocuments(
      query: Query(
        path: ResourcePath(["large_e2e"]),
        filters: [.field(FieldPath(["tag"]), .equal, .string("large15_9"))]
      ),
      source: .cache
    )
    XCTAssertTrue(cachedQuerySnap.isFromCache)
    XCTAssertEqual(cachedQuerySnap.documents.count, 1)
    if case let .string(qChunk) = cachedQuerySnap.documents[0].data
      .value(for: FieldPath(["chunk"])) {
      XCTAssertEqual(qChunk.utf8.count, largeSize)
    } else {
      XCTFail("Expected 15.9 MB chunk in offline query result")
    }

    // 4. Re-enable network & run 15.9 MB read-modify-write transaction
    try await client.enableNetwork()
    let txResult: Int = try await client.runTransaction(maxAttempts: 1) { tx in
      let fetched = try await tx.lookup([docKey])
      guard let doc = fetched.first,
            doc.data.value(for: FieldPath(["rev"])) == .integer(2),
            case let .string(txChunk) = doc.data.value(for: FieldPath(["chunk"]))
      else {
        throw EngineError.failedPrecondition("Missing 15.9 MB doc in transaction lookup")
      }
      try await tx.set(docKey, data: txData)
      return txChunk.utf8.count
    }
    XCTAssertEqual(txResult, largeSize)
    XCTAssertGreaterThan(capturedCommitBytes.value, largeSize)
    XCTAssertLessThan(capturedCommitBytes.value, HTTP2TransportConfiguration.defaultMaxMessageBytes)
  }

  func testF3_Oversized16_1MBPayloadRejectionMapsToInvalidArgument() async throws {
    let dbURL = makeTempDBURL()
    defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

    let oversizedBytesCount = (16 * 1024 * 1024) + 102_400
    let oversizedChunk = String(repeating: "a", count: oversizedBytesCount)
    let docKey = DocumentKey(canonical: "large_e2e/doc_16_1mb")
    let oversizedMut = Mutation.set(
      key: docKey,
      data: ObjectValue([RawUTF8Key("chunk"): .string(oversizedChunk)]),
      precondition: .none,
      transforms: []
    )

    // Verify 16.1 MB write encodes below the 17 MiB gRPC message cap so it reaches the backend
    let encodedReq = try serializer.encodeWriteMutationsBytes(
      mutations: [oversizedMut],
      streamToken: Data()
    )
    XCTAssertGreaterThan(encodedReq.count, 16 * 1024 * 1024)
    XCTAssertLessThan(encodedReq.count, HTTP2TransportConfiguration.defaultMaxMessageBytes)

    let ackBytes = encodeWriteAckResponse(commitTime: Timestamp(seconds: 1_700_000_500,
                                                                nanoseconds: 0))
    let transport = PipelineMockTransport()
    await transport.setBidiStreamHandler { path, _ in
      XCTAssertEqual(path, FirestoreClient.writeRPCPath)
      return PipelineMockBidiStream { payload, stream in
        var r = ProtobufReader(payload)
        var hasWrites = false
        while let (fn, wt) = try r.nextTag() {
          if fn == 3 { hasWrites = true }
          try r.skip(wireType: wt)
        }
        guard hasWrites else {
          // Ignore initial Write handshake frame (contains only field 1 `database`).
          return
        }
        if payload.count > 16 * 1024 * 1024 {
          stream.push(.closed(
            GRPCStatus(
              code: .invalidArgument,
              message: "maximum document size of 16 MiB exceeded"
            )
          ))
        } else {
          stream.push(.message(ackBytes))
        }
      }
    }

    let client = try FirestoreClient(
      databaseID: dbID,
      persistenceMode: .sqlite(fileURL: dbURL),
      transport: transport
    )
    defer { Task { await client.terminate() } }

    do {
      try await client.writeAndWait([oversizedMut])
      XCTFail("Expected GRPCStatus(.invalidArgument) for 16.1 MB payload")
    } catch let status as GRPCStatus {
      XCTAssertEqual(status.code, .invalidArgument)
      XCTAssertEqual(Int(status.code.rawValue), FirestoreErrorCode.invalidArgument.rawValue)
    }

    // Verify client write stream recovers cleanly and commits a subsequent valid document
    let smallKey = DocumentKey(canonical: "large_e2e/doc_ok_after_reject")
    try await client.writeAndWait([
      .set(
        key: smallKey,
        data: ObjectValue([RawUTF8Key("ok"): .boolean(true)]),
        precondition: .none,
        transforms: []
      ),
    ])
  }

  func testF3_1MBHTTP2HeaderAndTrailerHandlingAndOverLimitRejection() throws {
    let config = HTTP2TransportConfiguration(host: "firestore.googleapis.com", port: 443)
    let oneMiB = 1024 * 1024
    XCTAssertEqual(HTTP2TransportConfiguration.defaultMaxMessageBytes, 17 * 1024 * 1024)
    XCTAssertEqual(config.maxInboundMessageBytes, 17 * 1024 * 1024)
    XCTAssertEqual(config.maxOutboundMessageBytes, 17 * 1024 * 1024)
    XCTAssertEqual(config.maxHeaderListBytes, oneMiB)

    // Verify HTTP/2 initial SETTINGS advertises SETTINGS_MAX_HEADER_LIST_SIZE (0x0006) = 1 MiB
    let prefaceAndSettings = HTTP2FrameCodec.encodeClientPrefaceAndInitialSettings(
      maxHeaderListBytes: config.maxHeaderListBytes
    )
    let expectedSettingEntry = Data([0x00, 0x06, 0x00, 0x10, 0x00, 0x00])
    XCTAssertNotNil(
      prefaceAndSettings.range(of: expectedSettingEntry),
      "Initial HTTP/2 SETTINGS must advertise SETTINGS_MAX_HEADER_LIST_SIZE = 1 MiB"
    )

    // 1. Realistic ~900 KB gRPC trailer block decodes, validates, and extracts gRPC status cleanly
    var decoder = HPACKDecoder(maxHeaderListBytes: config.maxHeaderListBytes)
    XCTAssertEqual(decoder.maxHeaderListBytes, oneMiB)

    let largeDetails = String(repeating: "A", count: 900 * 1024)
    var trailerBlock = Data(capacity: 900 * 1024 + 256)
    appendHPACKLiteralHeader(name: "grpc-status", value: "9", into: &trailerBlock)
    appendHPACKLiteralHeader(
      name: "grpc-message",
      value: "The query requires an index.",
      into: &trailerBlock
    )
    appendHPACKLiteralHeader(
      name: "grpc-status-details-bin",
      value: largeDetails,
      into: &trailerBlock
    )

    let decodedTrailers = try decoder.decodeHeaderBlock(trailerBlock)
    let statusPseudo = try HTTP2FrameCodec.validateInboundHeaders(
      decodedTrailers,
      isInitialHeaders: false,
      endStream: true
    )
    XCTAssertNil(statusPseudo)
    let grpcStatus = HTTP2FrameCodec.extractGRPCStatus(
      from: GRPCMetadata(decodedTrailers),
      httpStatus: 200
    )
    XCTAssertEqual(grpcStatus.code, .failedPrecondition)
    XCTAssertEqual(grpcStatus.message, "The query requires an index.")
    XCTAssertEqual(
      grpcStatus.trailers.firstValue(for: "grpc-status-details-bin")?.utf8.count,
      900 * 1024
    )

    // 2. Exact 1 MiB RFC 7541 header list boundary succeeds (name + value + 32 == 1_048_576)
    let headerName = "grpc-status-details-bin"
    let exactMaxValueLen = oneMiB - headerName.utf8.count - 32
    var exactLimitBlock = Data(capacity: oneMiB + 32)
    appendHPACKLiteralHeader(
      name: headerName,
      value: String(repeating: "B", count: exactMaxValueLen),
      into: &exactLimitBlock
    )
    let decodedExact = try decoder.decodeHeaderBlock(exactLimitBlock)
    XCTAssertEqual(decodedExact.count, 1)
    XCTAssertEqual(decodedExact[0].value.utf8.count, exactMaxValueLen)

    // 3. Exceeding 1 MiB by 1 octet MUST throw HPACKError.headerListTooLarge(limit: 1_048_576)
    var overLimitBlock = Data(capacity: oneMiB + 64)
    appendHPACKLiteralHeader(
      name: headerName,
      value: String(repeating: "C", count: exactMaxValueLen + 1),
      into: &overLimitBlock
    )
    XCTAssertThrowsError(try decoder.decodeHeaderBlock(overLimitBlock)) { err in
      XCTAssertEqual(err as? HPACKError, .headerListTooLarge(limit: oneMiB))
    }
  }
}
