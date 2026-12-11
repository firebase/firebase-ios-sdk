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

import FirestoreCore
import Foundation
import XCTest

final class WaveO3CodecAndFilterTests: XCTestCase {
  private let dbID = DatabaseID(projectID: "wave-o3", databaseID: "(default)")

  private func makeTempDBURL() -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("firestore-o3-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("test.sqlite3")
  }

  func testUnsafeProtobufReaderFuzzDepth64InvalidUTF8AndNFDNFCParity() throws {
    let remote = RemoteSerializer(databaseID: dbID)
    let local = LocalSerializer(remoteSerializer: remote)

    // 1. NFD vs NFC keys and IEEE-754 special doubles round-trip cleanly via UnsafeProtobufReader.
    let nfd = "cafe\u{0301}"
    let nfc = "caf\u{00E9}"
    let key = DocumentKey(canonical: "col/doc1")
    let doc = MutableDocument(
      key: key,
      state: .found,
      version: Timestamp(seconds: 42, nanoseconds: 123),
      readTime: Timestamp(seconds: 42, nanoseconds: 123),
      data: ObjectValue([
        RawUTF8Key(nfd): .double(-0.0),
        RawUTF8Key(nfc): .double(.nan),
        RawUTF8Key("big"): .integer(9_007_199_254_740_993),
        RawUTF8Key("arr"): .array([.null, .boolean(false), .string("hello🌍")]),
        RawUTF8Key("vec"): .vector(VectorValue([1.5, -2.5])),
        RawUTF8Key("geo"): .geoPoint(GeoPoint(latitude: 37.77, longitude: -122.41)),
        RawUTF8Key("bin"): .bytes(Data([0x00, 0xFF, 0x7F])),
      ])
    )
    let encoded = try local.encodeMaybeDocument(doc)
    let decoded = try local.decodeMaybeDocument(
      encoded,
      key: key,
      state: .found,
      readTime: doc.readTime
    )
    XCTAssertEqual(decoded, doc)

    // 2. Legacy MaybeDocument BLOB containing field 1 (`name`) inside embedded Document still
    // decodes.
    var legacyWriter = ProtobufWriter(capacity: 128)
    legacyWriter.writeInt64(fieldNumber: 1, value: 42)
    legacyWriter.writeInt32(fieldNumber: 2, value: 123)
    legacyWriter.writeEnum(fieldNumber: 3, rawValue: 0)
    try legacyWriter.writeMessage(fieldNumber: 4) { dw in
      try remote.writeDocument(key: key, data: doc.data, to: &dw)
    }
    let decodedLegacy = try local.decodeMaybeDocument(
      legacyWriter.data, key: key, state: .found, readTime: doc.readTime
    )
    XCTAssertEqual(decodedLegacy, doc)

    // 3. Invalid UTF-8 sequences (overlong, surrogate, > U+10FFFF, truncated) MUST throw
    // invalidUTF8.
    let badUTF8Samples: [[UInt8]] = [
      [0xC0, 0xAF], // overlong 2-byte
      [0xE0, 0x80, 0xAF], // overlong 3-byte
      [0xED, 0xA0, 0x80], // UTF-16 high surrogate U+D800
      [0xF4, 0x90, 0x80, 0x80], // > U+10FFFF
      [0x80], // stray continuation
      [0xC2], // truncated 2-byte
    ]
    for bad in badUTF8Samples {
      var w = ProtobufWriter()
      w.writeRawBytes(fieldNumber: 1, value: bad, emitDefault: true)
      let bytes = w.bytes
      bytes.withUnsafeBufferPointer { buf in
        var r = UnsafeProtobufReader(buf)
        do {
          _ = try r.nextTag()
          _ = try r.readString()
          XCTFail("Expected invalidUTF8 error for \(bad)")
        } catch let err as ProtobufWireError {
          XCTAssertEqual(err, .invalidUTF8)
        } catch {
          XCTFail("Unexpected error: \(error)")
        }
      }
    }

    // 4. Depth > defaultMaxDepth (128) nested submessages MUST throw recursionLimitExceeded
    // without crashing.
    var nested: [UInt8] = [0x08, 0x01]
    for _ in 0 ..< (UnsafeProtobufReader.defaultMaxDepth + 6) {
      var w = ProtobufWriter()
      w.writeRawBytes(fieldNumber: 1, value: nested, emitDefault: true)
      nested = w.bytes
    }
    nested.withUnsafeBufferPointer { buf in
      var r = UnsafeProtobufReader(buf)
      func descend(_ reader: inout UnsafeProtobufReader) throws {
        while let (fn, wt) = try reader.nextTag() {
          if fn == 1 && wt == .lengthDelimited {
            var sub = try reader.readSubmessage()
            try descend(&sub)
          } else {
            try reader.skip(wireType: wt)
          }
        }
      }
      do {
        try descend(&r)
        XCTFail("Expected recursionLimitExceeded error")
      } catch let err as ProtobufWireError {
        XCTAssertEqual(err, .recursionLimitExceeded)
      } catch {
        XCTFail("Unexpected error: \(error)")
      }
    }

    // 5. Truncated / fuzz payloads must never trap.
    var rng: UInt64 = 0xDEAD_BEEF_CAFE_1234
    for _ in 0 ..< 200 {
      rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      let len = Int(rng % 64)
      var fuzz: [UInt8] = []
      fuzz.reserveCapacity(len)
      for _ in 0 ..< len {
        rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        fuzz.append(UInt8(truncatingIfNeeded: rng >> 32))
      }
      _ = try? local.decodeMaybeDocument(Data(fuzz), key: key, state: .found, readTime: .zero)
    }
  }

  func testWireFieldPredicateEquivalenceAndOverlayBypassAndParallelBulkDecode() throws {
    let dbURL = makeTempDBURL()
    defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

    let persistence = try SQLitePersistence(fileURL: dbURL)
    defer { persistence.close() }
    let store = LocalStore(
      persistence: persistence,
      initialUser: .unauthenticated,
      databaseID: dbID
    )

    // Seed 220 docs (> 64 threshold so parallel bulk decode executes under TSan!)
    let categories = ["alpha", "beta", "gamma", "delta", "cafe\u{0301}", "caf\u{00E9}"]
    var docs: [MutableDocument] = []
    docs.reserveCapacity(220)
    for i in 0 ..< 220 {
      let key = DocumentKey(path: ResourcePath(["items", String(format: "d%04d", i)]))
      var fields: [RawUTF8Key: FirestoreValue] = [
        RawUTF8Key("cat"): .string(categories[i % categories.count]),
        RawUTF8Key("score"): i % 11 == 0 ? .double(Double(i)) : .integer(Int64(i)),
        RawUTF8Key("tags"): .array([.string("t\(i % 5)"), .integer(Int64(i % 7))]),
        RawUTF8Key("payload"): .string(String(repeating: "x", count: 256)),
      ]
      if i % 13 == 0 {
        fields[RawUTF8Key("nullable")] = .null
      } else if i % 13 == 1 {
        fields[RawUTF8Key("nullable")] = .double(.nan)
      } else {
        fields[RawUTF8Key("nullable")] = .integer(Int64(i))
      }
      docs.append(
        MutableDocument(
          key: key,
          state: .found,
          version: Timestamp(seconds: 100, nanoseconds: 0),
          readTime: Timestamp(seconds: 100, nanoseconds: 0),
          data: ObjectValue(fields)
        )
      )
    }
    _ = try store.applyRemoteDocuments(
      docs,
      snapshotVersion: Timestamp(seconds: 100, nanoseconds: 0)
    )

    // 1. Full parallel bulk decode (220 rows, no filter).
    let allSorted = try store.executeQuery(
      Query(
        path: ResourcePath(["items"]),
        orderBy: [OrderBy(field: FieldPath(["score"]), direction: .ascending)]
      )
    )
    XCTAssertEqual(allSorted.count, 220)
    XCTAssertEqual(allSorted.first?.key, docs.first?.key)
    XCTAssertEqual(allSorted.last?.key, docs.last?.key)

    // 2. Selective queries exercising WireFieldPredicate vs in-memory oracle `Query.matches`.
    let testQueries: [Query] = [
      Query(
        path: ResourcePath(["items"]),
        filters: [.field(FieldPath(["cat"]), .equal, .string("cafe\u{0301}"))]
      ),
      Query(
        path: ResourcePath(["items"]),
        filters: [.field(FieldPath(["cat"]), .equal, .string("caf\u{00E9}"))]
      ),
      Query(
        path: ResourcePath(["items"]),
        filters: [.field(FieldPath(["score"]), .greaterThan, .integer(195))]
      ),
      Query(
        path: ResourcePath(["items"]),
        filters: [.field(FieldPath(["score"]), .lessThanOrEqual, .double(15.0))]
      ),
      Query(
        path: ResourcePath(["items"]),
        filters: [.field(FieldPath(["nullable"]), .notEqual, .integer(5))]
      ),
      Query(
        path: ResourcePath(["items"]),
        filters: [.field(FieldPath(["nullable"]), .notIn, .array([.integer(2), .integer(3)]))]
      ),
      Query(
        path: ResourcePath(["items"]),
        filters: [.field(FieldPath(["tags"]), .arrayContains, .string("t3"))]
      ),
      Query(
        path: ResourcePath(["items"]),
        filters: [
          .field(FieldPath(["cat"]), .in, .array([.string("alpha"), .string("beta")])),
          .field(FieldPath(["score"]), .greaterThanOrEqual, .integer(150)),
        ]
      ),
      Query(
        path: ResourcePath(["items"]),
        filters: [
          .or([
            .field(FieldPath(["cat"]), .equal, .string("alpha")),
            .field(FieldPath(["score"]), .lessThan, .integer(5)),
          ]),
        ]
      ),
    ]

    for query in testQueries {
      let actual = try store.executeQuery(query)
      let expected = docs.filter { query.matches($0) }
        .sorted { query.compare($0, $1) == .ascending }
      XCTAssertEqual(
        actual.map(\.key),
        expected.map(\.key),
        "Mismatch for query \(query.canonicalID)"
      )
    }

    // 3. Overlay bypass: mutate d0000's cat from "alpha" -> "beta" locally; query for "beta" MUST
    // include d0000!
    let k0 = DocumentKey(path: ResourcePath(["items", "d0000"]))
    _ = try store.writeLocally(
      [
        .patch(
          key: k0,
          data: ObjectValue(["cat": .string("beta")]),
          mask: [FieldPath(["cat"])],
          precondition: .none,
          transforms: []
        ),
      ],
      writeTime: Timestamp(seconds: 200, nanoseconds: 0)
    )
    let betaQuery = Query(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["cat"]), .equal, .string("beta"))]
    )
    let betaResults = try store.executeQuery(betaQuery)
    XCTAssertTrue(
      betaResults.contains(where: { $0.key == k0 }),
      "Overlaid document must not be filtered out by WireFieldPredicate"
    )
  }

  func testLZ4BlobCompressionRoundTripFuzzHeadersAndWALBounds() throws {
    let dbURL = makeTempDBURL()
    defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

    let persistence = try SQLitePersistence(fileURL: dbURL)
    defer { persistence.close() }
    XCTAssertEqual(try persistence.querySingleString("PRAGMA wal_autocheckpoint;"), "128")
    XCTAssertEqual(try persistence.querySingleString("PRAGMA journal_size_limit;"), "524288")

    let remote = RemoteSerializer(databaseID: dbID)
    let local = LocalSerializer(remoteSerializer: remote)
    let key = DocumentKey(canonical: "col/bigdoc")

    // 1. Compressible > 256 B doc produces 0x01 LZ4 envelope and round-trips identically.
    let bigText = String(repeating: "firestore-lz4-compressible-payload-", count: 60)
    let compressibleDoc = MutableDocument(
      key: key,
      state: .found,
      version: Timestamp(seconds: 77, nanoseconds: 0),
      readTime: Timestamp(seconds: 77, nanoseconds: 0),
      data: ObjectValue([
        RawUTF8Key("status"): .string("active"),
        RawUTF8Key("body"): .string(bigText),
      ])
    )
    let compressedBlob = try local.encodeMaybeDocument(compressibleDoc)
    XCTAssertEqual(
      compressedBlob.first,
      0x01,
      "Expected 0x01 LZ4 magic prefix for compressible >256B doc"
    )
    XCTAssertLessThan(compressedBlob.count, bigText.utf8.count / 2)
    let decodedCompressed = try local.decodeMaybeDocument(
      compressedBlob, key: key, state: .found, readTime: compressibleDoc.readTime
    )
    XCTAssertEqual(decodedCompressed, compressibleDoc)

    // Verify WireFieldPredicate works directly on 0x01-prefixed LZ4 BLOBs!
    let matchPred = try XCTUnwrap(
      WireFieldPredicate.extract(
        from: Query(
          path: ResourcePath(["col"]),
          filters: [.field(FieldPath(["status"]), .equal, .string("active"))]
        )
      )
    )
    let missPred = try XCTUnwrap(
      WireFieldPredicate.extract(
        from: Query(
          path: ResourcePath(["col"]),
          filters: [.field(FieldPath(["status"]), .equal, .string("archived"))]
        )
      )
    )
    compressedBlob.withUnsafeBytes { raw in
      let buf = raw.bindMemory(to: UInt8.self)
      XCTAssertTrue(matchPred.mightMatch(maybeDocumentBytes: buf, serializer: remote))
      XCTAssertFalse(missPred.mightMatch(maybeDocumentBytes: buf, serializer: remote))
    }

    // 2. High-entropy incompressible > 256 B doc falls back to uncompressed (first byte != 0x01).
    var rng: UInt64 = 0x1234_5678_9ABC_DEF0
    var randomBytes = Data(capacity: 1024)
    for _ in 0 ..< 1024 {
      rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      randomBytes.append(UInt8(truncatingIfNeeded: rng >> 56))
    }
    let incompressibleDoc = MutableDocument(
      key: key,
      state: .found,
      version: Timestamp(seconds: 88, nanoseconds: 0),
      readTime: Timestamp(seconds: 88, nanoseconds: 0),
      data: ObjectValue([RawUTF8Key("bin"): .bytes(randomBytes)])
    )
    let rawBlob = try local.encodeMaybeDocument(incompressibleDoc)
    XCTAssertNotEqual(rawBlob.first, 0x01, "Incompressible payload should remain uncompressed")
    XCTAssertEqual(
      try local.decodeMaybeDocument(
        rawBlob,
        key: key,
        state: .found,
        readTime: incompressibleDoc.readTime
      ),
      incompressibleDoc
    )

    // 3. Malformed / zip-bomb 0x01 headers must throw ProtobufWireError without trapping or OOM.
    let badCompressedSamples: [Data] = [
      Data([0x01]), // truncated header
      Data([0x01, 0x00, 0x00, 0x00, 0x00, 0xFF]), // uncompressed length == 0
      Data([0x01, 0xFF, 0xFF, 0xFF, 0x7F, 0x00]), // > 32 MiB zip-bomb length
      Data([0x01, 0x40, 0x00, 0x00, 0x00, 0xDE, 0xAD, 0xBE]), // truncated/corrupt LZ4 body
    ]
    for bad in badCompressedSamples {
      XCTAssertThrowsError(try local.decodeMaybeDocument(
        bad,
        key: key,
        state: .found,
        readTime: .zero
      ))
    }

    // 4. MutationBatch LZ4 compression round-trip.
    let bigBatch = MutationBatch(
      batchID: 42,
      localWriteTime: Timestamp(seconds: 1000, nanoseconds: 0),
      mutations: [
        .set(
          key: key,
          data: ObjectValue([RawUTF8Key("body"): .string(bigText)]),
          precondition: .none,
          transforms: []
        ),
      ]
    )
    let encodedBatch = try local.encodeMutationBatch(bigBatch)
    XCTAssertEqual(
      encodedBatch.first,
      0x01,
      "Expected 0x01 LZ4 magic prefix for compressible MutationBatch"
    )
    XCTAssertLessThan(encodedBatch.count, bigText.utf8.count / 2)
    XCTAssertEqual(try local.decodeMutationBatch(encodedBatch), bigBatch)
  }

  func testIncrementalWriteOverlaysAvoidHistoricalMutationScanAndCompressDisk() throws {
    let dbURL = makeTempDBURL()
    defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

    let persistence = try SQLitePersistence(fileURL: dbURL)
    defer { persistence.close() }
    let store = LocalStore(
      persistence: persistence,
      initialUser: .unauthenticated,
      databaseID: dbID
    )

    // Seed 50 documents in one offline WriteBatch (size B = 50).
    let seedMutations: [Mutation] = (0 ..< 50).map { i in
      let k = DocumentKey(path: ResourcePath(["orders", String(format: "ord_%03d", i)]))
      return .set(
        key: k,
        data: ObjectValue([
          RawUTF8Key("counter"): .integer(10),
          RawUTF8Key("tags"): .array([.string("seed")]),
          RawUTF8Key("payload"): .string(String(repeating: "order-line-item-text-", count: 30)),
        ]),
        precondition: .none,
        transforms: []
      )
    }
    _ = try store.writeLocally(seedMutations, writeTime: Timestamp(seconds: 100, nanoseconds: 0))

    // Subsequent transform merge write must NOT query `mutations` or `document_mutations`!
    final class TraceBox: @unchecked Sendable {
      let lock = NSLock()
      var statements: [String] = []
      func append(_ s: String) {
        lock.lock()
        statements.append(s)
        lock.unlock()
      }
    }
    let trace = TraceBox()
    persistence.installSQLTrace { trace.append($0) }

    let targetKey = DocumentKey(path: ResourcePath(["orders", "ord_025"]))
    _ = try store.writeLocally(
      [
        .patch(
          key: targetKey,
          data: ObjectValue([RawUTF8Key("status"): .string("merged")]),
          mask: [FieldPath(["status"])],
          precondition: .none,
          transforms: [
            FieldTransform(fieldPath: FieldPath(["counter"]), operation: .increment(.integer(5))),
            FieldTransform(
              fieldPath: FieldPath(["tags"]),
              operation: .arrayUnion([.string("vip")])
            ),
            FieldTransform(fieldPath: FieldPath(["updatedAt"]), operation: .serverTimestamp),
          ]
        ),
      ],
      writeTime: Timestamp(seconds: 200, nanoseconds: 0)
    )
    persistence.installSQLTrace(nil)

    XCTAssertFalse(
      trace.statements
        .contains {
          $0
            .contains("SELECT") &&
            ($0.contains("FROM mutations") || $0.contains("FROM document_mutations"))
        },
      "Incremental local write must not re-read historical mutation batches: \(trace.statements)"
    )

    let fetched = try store.executeQuery(Query(path: ResourcePath(["orders", "ord_025"])))
    XCTAssertEqual(fetched.count, 1)
    let doc = try XCTUnwrap(fetched.first)
    XCTAssertEqual(doc.data.value(for: FieldPath(["counter"])), .integer(15))
    XCTAssertEqual(doc.data.value(for: FieldPath(["status"])), .string("merged"))
    XCTAssertEqual(
      doc.data.value(for: FieldPath(["tags"])),
      .array([.string("seed"), .string("vip")])
    )
    if case let .serverTimestamp(ts, _) = doc.data.value(for: FieldPath(["updatedAt"])) {
      XCTAssertEqual(ts, Timestamp(seconds: 200, nanoseconds: 0))
    } else {
      XCTFail("Expected serverTimestamp sentinel on updatedAt")
    }

    // Pure unconditional `.set` on a brand-new key must not read remote_documents or
    // document_overlays!
    let setTrace = TraceBox()
    persistence.installSQLTrace { setTrace.append($0) }
    let freshKey = DocumentKey(path: ResourcePath(["orders", "ord_fresh"]))
    _ = try store.writeLocally(
      [.set(
        key: freshKey,
        data: ObjectValue([RawUTF8Key("v"): .integer(1)]),
        precondition: .none,
        transforms: []
      )],
      writeTime: Timestamp(seconds: 210, nanoseconds: 0)
    )
    persistence.installSQLTrace(nil)
    XCTAssertFalse(
      setTrace.statements
        .contains {
          $0
            .contains("SELECT") &&
            ($0.contains("FROM remote_documents") || $0.contains("FROM document_overlays"))
        },
      "Unconditional setData must not read remote_documents or document_overlays: \(setTrace.statements)"
    )
  }
}
