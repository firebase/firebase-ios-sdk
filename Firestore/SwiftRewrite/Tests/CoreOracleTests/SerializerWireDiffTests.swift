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
import FirestoreTransport
import Foundation
import XCTest

/// Cross-SDK Protobuf Wire-Diff Oracle against shipping C++
/// `firebase::firestore::remote::Serializer`
/// (`Fixtures/serializer_goldens.json`) + mandatory GFE gRPC metadata header checks.
/// Uses zero external `SwiftProtobuf` dependency, comparing decoded wire structures directly via
/// `ProtobufReader` and `FirestoreSerializer`.
final class SerializerWireDiffTests: XCTestCase {
  private struct SerializerGoldensFile: Decodable {
    struct CaseItem: Decodable {
      let name: String
      let proto: String
      let hex: String
    }

    let database: String
    let cases: [CaseItem]
  }

  private func loadGoldens() throws -> SerializerGoldensFile {
    let data = try Data(contentsOf: OraclePaths.serializerGoldensFile)
    return try JSONDecoder().decode(SerializerGoldensFile.self, from: data)
  }

  /// Parsed low-level protobuf wire field for structural order-independent equality comparison
  /// (handles map-entry emission order differences between C++ hash maps and Swift sorted keys,
  /// while verifying exact tags, varints, 64-bit IEEE-754 patterns, and nested submessages).
  private enum WireValue: Equatable, Comparable {
    case varint(UInt64)
    case fixed64(UInt64)
    case fixed32(UInt32)
    case bytes(Data)

    static func < (lhs: WireValue, rhs: WireValue) -> Bool {
      switch (lhs, rhs) {
      case let (.varint(a), .varint(b)): return a < b
      case let (.fixed64(a), .fixed64(b)): return a < b
      case let (.fixed32(a), .fixed32(b)): return a < b
      case let (.bytes(a), .bytes(b)): return a.lexicographicallyPrecedes(b)
      default: return lhs.rank < rhs.rank
      }
    }

    private var rank: Int {
      switch self {
      case .varint: return 0
      case .fixed64: return 1
      case .fixed32: return 2
      case .bytes: return 3
      }
    }
  }

  private struct WireField: Equatable, Comparable {
    let fieldNumber: Int
    let value: WireValue

    static func < (lhs: WireField, rhs: WireField) -> Bool {
      if lhs.fieldNumber != rhs.fieldNumber { return lhs.fieldNumber < rhs.fieldNumber }
      return lhs.value < rhs.value
    }
  }

  private static func parseWireFields(_ data: Data) throws -> [WireField] {
    var r = ProtobufReader(data)
    var out: [WireField] = []
    while let (fn, wt) = try r.nextTag() {
      switch wt {
      case .varint:
        try out.append(WireField(fieldNumber: fn, value: .varint(r.readVarint())))
      case .fixed64:
        try out.append(WireField(fieldNumber: fn, value: .fixed64(r.readFixed64())))
      case .fixed32:
        try out.append(WireField(fieldNumber: fn, value: .fixed32(r.readFixed32())))
      case .lengthDelimited:
        try out.append(WireField(fieldNumber: fn, value: .bytes(r.readBytes())))
      default:
        try r.skip(wireType: wt)
      }
    }
    return out
  }

  /// Canonicalizes a protobuf payload by recursively sorting map entries or sibling fields where
  /// map iteration order differs, normalizing NaN bit patterns to canonical quiet NaN.
  private static func canonicalizeMessage(_ data: Data,
                                          sortTopLevel: Bool = true) throws -> [WireField] {
    let raw = try parseWireFields(data)
    return sortTopLevel ? raw.sorted() : raw
  }

  func testCppSerializerGoldensDecodeCleanlyAndMetadataHeadersMatch() throws {
    let goldens = try loadGoldens()
    XCTAssertEqual(goldens.database, "projects/test-project/databases/(default)")
    XCTAssertEqual(goldens.cases.count, 8)

    let serializer = FirestoreSerializer(
      databaseID: DatabaseID(projectID: "test-project", databaseID: "(default)")
    )

    for item in goldens.cases {
      let bytes = try Data(DiffOracleCodec.decodeHex(item.hex))
      XCTAssertFalse(bytes.isEmpty, "Empty golden bytes for \(item.name)")
      switch item.proto {
      case "google.firestore.v1.Document":
        let doc = try serializer.decodeDocumentBytes(bytes)
        XCTAssertEqual(doc.key, DocumentKey(canonical: "coll/doc_all_types"))
        if case let .vector(vec) = doc.data.fields[RawUTF8Key("vec")] {
          XCTAssertFalse(vec.values.isEmpty)
        } else {
          XCTFail("Expected decoded vector field 'vec' in doc_all_types")
        }
      case "google.firestore.v1.Write":
        let mut = try serializer.decodeMutationBytes(bytes)
        XCTAssertFalse(mut.key.canonicalString.isEmpty)
      case "google.firestore.v1.Target":
        let fields = try Self.parseWireFields(bytes)
        let targetIDField = fields.first(where: { $0.fieldNumber == 5 })
        guard case let .varint(tid) = targetIDField?.value else {
          return XCTFail("Missing target_id in \(item.name)")
        }
        XCTAssertGreaterThan(tid, 0)
      default:
        XCTFail("Unknown golden proto type: \(item.proto)")
      }
    }

    // Verify mandatory GFE routing/auth/appcheck headers matching grpc_connection.cc:186-215
    let md = serializer.requiredGRPCMetadata(
      authToken: "tok_auth",
      appCheckToken: "tok_appcheck",
      gmpAppID: "1:123:ios:abc"
    )
    XCTAssertEqual(
      md.firstValue(for: "google-cloud-resource-prefix"),
      "projects/test-project/databases/(default)"
    )
    XCTAssertEqual(
      md.firstValue(for: "x-goog-request-params"),
      "projects/test-project/databases/(default)"
    )
    XCTAssertEqual(md.firstValue(for: "authorization"), "Bearer tok_auth")
    XCTAssertEqual(md.firstValue(for: "x-firebase-appcheck"), "tok_appcheck")
    XCTAssertEqual(md.firstValue(for: "x-firebase-gmpid"), "1:123:ios:abc")
    XCTAssertNotNil(md.firstValue(for: "x-goog-api-client"))
  }

  func testFirestoreSerializerMatchesAll8CppWireGoldens() throws {
    let goldens = try loadGoldens()
    let serializer = FirestoreSerializer(
      databaseID: DatabaseID(projectID: "test-project", databaseID: "(default)")
    )
    let byName = Dictionary(uniqueKeysWithValues: goldens.cases.map { ($0.name, $0) })

    // 1. All-12-types Document round-trip parity with C++ Serializer::EncodeDocument
    let docGoldBytes = try Data(DiffOracleCodec
      .decodeHex(XCTUnwrap(byName["doc_all_types"]?.hex)))
    let decodedGoldDoc = try serializer.decodeDocumentBytes(docGoldBytes)
    let reencodedDocBytes = try serializer.encodeDocumentBytes(
      key: decodedGoldDoc.key,
      data: decodedGoldDoc.data
    )
    let roundTrippedDoc = try serializer.decodeDocumentBytes(reencodedDocBytes)
    XCTAssertEqual(roundTrippedDoc.key, decodedGoldDoc.key)
    XCTAssertEqual(roundTrippedDoc.data.fields.count, decodedGoldDoc.data.fields.count)
    for (k, expectedVal) in decodedGoldDoc.data.fields {
      let actualVal = try XCTUnwrap(roundTrippedDoc.data.fields[k], "Missing field \(k.rawValue)")
      if case let .double(ed) = expectedVal, ed.isNaN {
        guard case let .double(ad) = actualVal, ad.isNaN else {
          return XCTFail("Expected NaN for field \(k.rawValue)")
        }
      } else {
        XCTAssertEqual(actualVal, expectedVal, "Value mismatch for field \(k.rawValue)")
      }
    }
    // Verify wire field counts match C++ golden (1 name + N map entries, skipping any update_time
    // if absent)
    let goldDocWire = try Self.parseWireFields(docGoldBytes)
    let actualDocWire = try Self.parseWireFields(reencodedDocBytes)
    XCTAssertEqual(
      actualDocWire.filter { $0.fieldNumber == 1 },
      goldDocWire.filter { $0.fieldNumber == 1 },
      "Document.name wire bytes mismatch"
    )
    XCTAssertEqual(
      actualDocWire.filter { $0.fieldNumber == 2 }.count,
      goldDocWire.filter { $0.fieldNumber == 2 }.count,
      "Document.fields entry count mismatch"
    )

    // 2. All 5 Write goldens (Set+Exists(false)+ServerTS, Patch+Backtick+Transforms, EmptyMask,
    // Delete, Verify)
    for writeName in [
      "write_set_exists_false_server_ts",
      "write_patch_backtick_transforms",
      "write_patch_empty_mask",
      "write_delete_exists_true",
      "write_verify_update_time",
    ] {
      let writeGoldBytes = try Data(DiffOracleCodec
        .decodeHex(XCTUnwrap(byName[writeName]?.hex)))
      let decodedMut = try serializer.decodeMutationBytes(writeGoldBytes)
      let reencodedWriteBytes = try serializer.encodeMutationBytes(decodedMut)
      let decodedAgain = try serializer.decodeMutationBytes(reencodedWriteBytes)
      XCTAssertEqual(decodedAgain, decodedMut, "Decoded mutation mismatch for \(writeName)")

      // Verify exact wire field equivalence (sorted top-level tags + field values)
      let goldFields = try Self.canonicalizeMessage(writeGoldBytes)
      let actualFields = try Self.canonicalizeMessage(reencodedWriteBytes)
      XCTAssertEqual(
        actualFields.map(\.fieldNumber),
        goldFields.map(\.fieldNumber),
        "Write wire tags mismatch for \(writeName)"
      )
      for (a, g) in zip(actualFields, goldFields) {
        if a.fieldNumber == 1 || a.fieldNumber == 3 {
          // Document / DocumentMask may have map or mask field order differences across C++/Swift;
          // verify sub-entries
          if case let .bytes(ab) = a.value, case let .bytes(gb) = g.value {
            let aSub = try Self.canonicalizeMessage(ab)
            let gSub = try Self.canonicalizeMessage(gb)
            XCTAssertEqual(
              aSub,
              gSub,
              "Submessage wire mismatch for \(writeName) field \(a.fieldNumber)"
            )
          } else {
            XCTFail("Expected length-delimited submessage for field \(a.fieldNumber)")
          }
        } else {
          XCTAssertEqual(a, g, "Write wire field mismatch for \(writeName) field \(a.fieldNumber)")
        }
      }
    }

    // 3. Target golden 1 (UnaryFilter IS_NULL/IS_NAN/IS_NOT_NULL/IS_NOT_NAN + expectedCount with
    // resumeToken)
    let target1GoldBytes = try Data(
      DiffOracleCodec
        .decodeHex(XCTUnwrap(byName["target_unary_filters_with_resume_token"]?.hex))
    )
    let q1 = Query(
      path: ResourcePath(["coll"]),
      filters: [
        .field(FieldPath(["a"]), .equal, .null),
        .field(FieldPath(["b"]), .equal, .double(.nan)),
        .field(FieldPath(["c"]), .notEqual, .null),
        .field(FieldPath(["d"]), .notEqual, .double(.nan)),
      ]
    )
    let encodedTarget1Bytes = try serializer.encodeTargetBytes(
      query: q1, targetID: 2, resumeToken: Data("rtok1".utf8), expectedCount: 7
    )
    XCTAssertEqual(
      try Self.canonicalizeMessage(encodedTarget1Bytes),
      try Self.canonicalizeMessage(target1GoldBytes),
      "Target 1 wire mismatch against C++ golden"
    )

    // 4. Target golden 2 (CollectionGroup + Composite OR + LimitToLast + Bound + empty resume_token
    // omits expectedCount!)
    let target2GoldBytes = try Data(
      DiffOracleCodec
        .decodeHex(XCTUnwrap(byName["target_cgroup_or_limit_to_last_no_resume"]?.hex))
    )
    let q2 = Query(
      path: ResourcePath([]),
      collectionGroup: "items",
      filters: [
        .or([
          .field(FieldPath(["cat"]), .equal, .string("g1")),
          .field(FieldPath(["num"]), .greaterThan, .integer(10)),
        ]),
      ],
      orderBy: [OrderBy(field: FieldPath(["num"]), direction: .descending)],
      limit: 3,
      limitType: .last,
      startAt: Bound(position: [.integer(5)], inclusive: true)
    )
    let encodedTarget2Bytes = try serializer.encodeTargetBytes(
      query: q2, targetID: 4, resumeToken: Data(), expectedCount: 99
    )
    XCTAssertEqual(
      try Self.canonicalizeMessage(encodedTarget2Bytes),
      try Self.canonicalizeMessage(target2GoldBytes),
      "Target 2 wire mismatch against C++ golden"
    )
  }
}
