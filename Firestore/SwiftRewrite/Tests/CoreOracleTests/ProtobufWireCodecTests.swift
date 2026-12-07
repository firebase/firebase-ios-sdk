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

/// Exhaustive end-to-end verification of our zero-dependency `ProtobufWireCodec`:
/// 1. Raw-UTF-8 NFD/NFC sibling map-key preservation across wire encode & decode.
/// 2. Proto3 wire-format edge cases: negative int32/int64 10-byte varints, IEEE 754 specials,
///    zero-default oneof arms, packed + unpacked repeated scalars, unknown field skipping,
/// deterministic encoding.
/// 3. Direct wire-level verification of Commit, BatchGet, WriteRequest/WriteResponse, and
/// RunAggregationQuery
///    payloads without any external `SwiftProtobuf` dependency.
/// 4. Fuzz & adversarial untrusted wire inputs (truncation, varint overflow, invalid wire types,
///    huge lengths, invalid UTF-8, deep nesting > maxDepth = 64).
final class ProtobufWireCodecTests: XCTestCase {
  private let serializer = FirestoreSerializer(
    databaseID: DatabaseID(projectID: "test-project", databaseID: "(default)")
  )

  func testRawUTF8NFDAndNFCSiblingMapKeysSurviveWireRoundTrip() throws {
    let nfd = RawUTF8Key("cafe\u{0301}")
    let nfc = RawUTF8Key("caf\u{00E9}")
    XCTAssertNotEqual(nfd, nfc)
    XCTAssertEqual(nfd.rawValue, nfc.rawValue) // Swift String canonical equivalence

    let nestedMap: FirestoreValue = .map([
      nfd: .string("nested-nfd"),
      nfc: .string("nested-nfc"),
    ])
    let docData = ObjectValue([
      nfd: .string("top-nfd"),
      nfc: .string("top-nfc"),
      RawUTF8Key("nested"): nestedMap,
    ])
    let key = DocumentKey(canonical: "coll/nfd_nfc_wire_test")

    let wireBytes = try serializer.encodeDocumentBytes(key: key, data: docData)

    // Verify both exact UTF-8 byte sequences exist in the serialized protobuf payload.
    XCTAssertNotNil(wireBytes.range(of: Data(nfd.rawValue.utf8)))
    XCTAssertNotNil(wireBytes.range(of: Data(nfc.rawValue.utf8)))

    // Verify our zero-dependency decoder recovers BOTH sibling keys without loss.
    let decoded = try serializer.decodeDocumentBytes(wireBytes)
    XCTAssertEqual(decoded.key, key)
    XCTAssertEqual(decoded.data.fields.count, 3)
    XCTAssertEqual(decoded.data.fields[nfd], .string("top-nfd"))
    XCTAssertEqual(decoded.data.fields[nfc], .string("top-nfc"))
    guard case let .map(decodedNested) = decoded.data.fields[RawUTF8Key("nested")] else {
      return XCTFail("Expected nested map")
    }
    XCTAssertEqual(decodedNested.count, 2)
    XCTAssertEqual(decodedNested[nfd], .string("nested-nfd"))
    XCTAssertEqual(decodedNested[nfc], .string("nested-nfc"))

    // Verify mutation wire round-trip preserves NFD/NFC keys.
    let mut = Mutation.set(key: key, data: docData, precondition: .exists(false), transforms: [])
    let mutWire = try serializer.encodeMutationBytes(mut)
    let decodedMut = try serializer.decodeMutationBytes(mutWire)
    XCTAssertEqual(decodedMut, mut)
  }

  func testProto3WireEdgeCasesVarintsDoublesOneofDefaultsAndUnknownFields() throws {
    let edgeData = ObjectValue([
      RawUTF8Key("b_false"): .boolean(false),
      RawUTF8Key("b_true"): .boolean(true),
      RawUTF8Key("i_zero"): .integer(0),
      RawUTF8Key("i_neg1"): .integer(-1),
      RawUTF8Key("i_min"): .integer(Int64.min),
      RawUTF8Key("i_max"): .integer(Int64.max),
      RawUTF8Key("d_pzero"): .double(0.0),
      RawUTF8Key("d_nzero"): .double(-0.0),
      RawUTF8Key("d_inf"): .double(.infinity),
      RawUTF8Key("d_ninf"): .double(-.infinity),
      RawUTF8Key("d_nan"): .double(.nan),
      RawUTF8Key("s_empty"): .string(""),
      RawUTF8Key("bytes_empty"): .bytes(Data()),
      RawUTF8Key("null_val"): .null,
      RawUTF8Key("empty_arr"): .array([]),
      RawUTF8Key("empty_map"): .map([:]),
      RawUTF8Key("ts_zero"): .timestamp(Timestamp(seconds: 0, nanoseconds: 0)),
      RawUTF8Key("ts_neg"): .timestamp(Timestamp(seconds: -62_135_596_800,
                                                 nanoseconds: 123_456_789)),
      RawUTF8Key("gp_zero"): .geoPoint(GeoPoint(latitude: 0.0, longitude: 0.0)),
    ])
    let key = DocumentKey(canonical: "edge/values")
    let wire1 = try serializer.encodeDocumentBytes(key: key, data: edgeData)
    let wire2 = try serializer.encodeDocumentBytes(key: key, data: edgeData)
    XCTAssertEqual(
      wire1,
      wire2,
      "Deterministic map key ordering must produce byte-identical wire output"
    )

    // Decode back with our codec and verify exact bitwise preservation (including -0.0 and NaN)
    let decoded = try serializer.decodeDocumentBytes(wire1)
    XCTAssertEqual(decoded.data.fields.count, edgeData.fields.count)
    XCTAssertEqual(decoded.data.fields[RawUTF8Key("b_false")], .boolean(false))
    XCTAssertEqual(decoded.data.fields[RawUTF8Key("b_true")], .boolean(true))
    XCTAssertEqual(decoded.data.fields[RawUTF8Key("i_zero")], .integer(0))
    XCTAssertEqual(decoded.data.fields[RawUTF8Key("i_neg1")], .integer(-1))
    XCTAssertEqual(decoded.data.fields[RawUTF8Key("i_min")], .integer(Int64.min))
    XCTAssertEqual(decoded.data.fields[RawUTF8Key("i_max")], .integer(Int64.max))
    XCTAssertEqual(decoded.data.fields[RawUTF8Key("s_empty")], .string(""))
    XCTAssertEqual(decoded.data.fields[RawUTF8Key("bytes_empty")], .bytes(Data()))
    XCTAssertEqual(decoded.data.fields[RawUTF8Key("null_val")], .null)
    XCTAssertEqual(decoded.data.fields[RawUTF8Key("empty_arr")], .array([]))
    XCTAssertEqual(decoded.data.fields[RawUTF8Key("empty_map")], .map([:]))
    XCTAssertEqual(
      decoded.data.fields[RawUTF8Key("ts_zero")],
      .timestamp(Timestamp(seconds: 0, nanoseconds: 0))
    )
    XCTAssertEqual(
      decoded.data.fields[RawUTF8Key("ts_neg")],
      .timestamp(Timestamp(seconds: -62_135_596_800, nanoseconds: 123_456_789))
    )
    XCTAssertEqual(
      decoded.data.fields[RawUTF8Key("gp_zero")],
      .geoPoint(GeoPoint(latitude: 0.0, longitude: 0.0))
    )
    if case let .double(nz) = decoded.data.fields[RawUTF8Key("d_nzero")] {
      XCTAssertEqual(nz.bitPattern, (-0.0 as Double).bitPattern)
    } else {
      XCTFail("Expected -0.0 double")
    }
    if case let .double(nan) = decoded.data.fields[RawUTF8Key("d_nan")] {
      XCTAssertTrue(nan.isNaN)
    } else {
      XCTFail("Expected NaN double")
    }

    // Packed AND unpacked repeated int32 decoding + unknown field skipping across wire types 0, 1,
    // 2, 5
    var w = ProtobufWriter()
    w.writePackedInt32(fieldNumber: 2, values: [1, -2, 300])
    w.writeInt32(fieldNumber: 2, value: 42, emitDefault: true)
    w.writeInt32(fieldNumber: 2, value: -999, emitDefault: true)
    w.writeVarint(UInt64((99 << 3) | 0))
    w.writeVarint(123_456)
    w.writeTag(fieldNumber: 100, wireType: .fixed64)
    w.writeFixed64(0xDEAD_BEEF_CAFE_BABE)
    w.writeString(fieldNumber: 101, value: "unknown-bytes")
    w.writeTag(fieldNumber: 102, wireType: .fixed32)
    w.writeFixed32(0x1234_5678)

    var r = ProtobufReader(w.data)
    var ints: [Int32] = []
    while let (fn, wt) = try r.nextTag() {
      if fn == 2 {
        try r.readRepeatedInt32(wireType: wt, into: &ints)
      } else {
        try r.skip(wireType: wt)
      }
    }
    XCTAssertEqual(ints, [1, -2, 300, 42, -999])
  }

  func testRPCEncodingsAndDecodingsWireFormatParity() throws {
    let key = DocumentKey(canonical: "rpc/doc1")
    let mut = Mutation.set(
      key: key,
      data: ObjectValue(stringKeyed: ["x": .integer(7)]),
      precondition: .updateTime(SnapshotVersion(seconds: 100, nanoseconds: 500)),
      transforms: [
        FieldTransform(fieldPath: FieldPath(["ts"]), operation: .serverTimestamp),
        FieldTransform(fieldPath: FieldPath(["arr"]), operation: .arrayRemove([.string("old")])),
      ]
    )

    // 1. CommitRequest wire fields (1=database, 2=writes, 3=transaction)
    let commitBytes = try serializer.encodeCommitRequestBytes(
      mutations: [mut],
      transaction: Data([0xAA, 0xBB])
    )
    var cr = ProtobufReader(commitBytes)
    var commitDB = ""
    var commitWrites: [Mutation] = []
    var commitTxn = Data()
    while let (fn, wt) = try cr.nextTag() {
      switch fn {
      case 1: commitDB = try cr.readString()
      case 2:
        var sub = try cr.readSubmessage()
        try commitWrites.append(serializer.readMutation(from: &sub))
      case 3: commitTxn = try cr.readBytes()
      default: try cr.skip(wireType: wt)
      }
    }
    XCTAssertEqual(commitDB, "projects/test-project/databases/(default)")
    XCTAssertEqual(commitWrites, [mut])
    XCTAssertEqual(commitTxn, Data([0xAA, 0xBB]))

    // 2. BatchGetDocumentsRequest wire fields (1=database, 2=documents)
    let bgBytes = serializer.encodeBatchGetDocumentsRequestBytes(keys: [key])
    var bgr = ProtobufReader(bgBytes)
    var bgDB = ""
    var bgDocs: [String] = []
    while let (fn, wt) = try bgr.nextTag() {
      switch fn {
      case 1: bgDB = try bgr.readString()
      case 2: try bgDocs.append(bgr.readString())
      default: try bgr.skip(wireType: wt)
      }
    }
    XCTAssertEqual(bgDB, "projects/test-project/databases/(default)")
    XCTAssertEqual(bgDocs, ["projects/test-project/databases/(default)/documents/rpc/doc1"])

    // 3. BatchGetDocumentsResponse found & missing decode
    var foundW = ProtobufWriter()
    try foundW.writeMessage(fieldNumber: 1) { docW in
      try serializer.writeDocument(
        key: key,
        data: ObjectValue(stringKeyed: ["k": .string("val")]),
        to: &docW
      )
      docW.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(
        Timestamp(seconds: 42, nanoseconds: 9),
        to: &$0
      ) }
    }
    let decodedFound = try serializer.decodeBatchGetDocumentsResponseBytes(foundW.data)
    guard case let .found(fDoc) = decodedFound else { return XCTFail("Expected .found") }
    XCTAssertEqual(fDoc.key, key)
    XCTAssertEqual(fDoc.version, SnapshotVersion(seconds: 42, nanoseconds: 9))
    XCTAssertEqual(fDoc.data.fields[RawUTF8Key("k")], .string("val"))

    var missingW = ProtobufWriter()
    missingW.writeString(
      fieldNumber: 2,
      value: "projects/test-project/databases/(default)/documents/rpc/doc1"
    )
    let decodedMissing = try serializer.decodeBatchGetDocumentsResponseBytes(missingW.data)
    XCTAssertEqual(decodedMissing, .missing(key))

    // 4. WriteRequest wire fields (1=database, 3=writes, 4=stream_token)
    let wrBytes = try serializer.encodeWriteMutationsBytes(
      mutations: [mut],
      streamToken: Data("tok".utf8)
    )
    var wrr = ProtobufReader(wrBytes)
    var wrDB = ""
    var wrWrites: [Mutation] = []
    var wrTok = Data()
    while let (fn, wt) = try wrr.nextTag() {
      switch fn {
      case 1: wrDB = try wrr.readString()
      case 3:
        var sub = try wrr.readSubmessage()
        try wrWrites.append(serializer.readMutation(from: &sub))
      case 4: wrTok = try wrr.readBytes()
      default: try wrr.skip(wireType: wt)
      }
    }
    XCTAssertEqual(wrDB, "projects/test-project/databases/(default)")
    XCTAssertEqual(wrTok, Data("tok".utf8))
    XCTAssertEqual(wrWrites, [mut])

    // 5. WriteResponse decode
    var respW = ProtobufWriter()
    respW.writeString(fieldNumber: 1, value: "sid-1")
    respW.writeBytes(fieldNumber: 2, value: Data([1, 2, 3]))
    try respW.writeMessage(fieldNumber: 3) { resW in
      resW.writeMessage(fieldNumber: 1) { serializer.writeTimestamp(
        Timestamp(seconds: 1000, nanoseconds: 22),
        to: &$0
      ) }
      try resW.writeMessage(fieldNumber: 2) { try serializer.writeValue(.integer(55), to: &$0) }
    }
    respW.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(
      Timestamp(seconds: 999, nanoseconds: 11),
      to: &$0
    ) }
    let decResp = try serializer.decodeWriteResponseBytes(respW.data)
    XCTAssertEqual(decResp.streamID, "sid-1")
    XCTAssertEqual(decResp.streamToken, Data([1, 2, 3]))
    XCTAssertEqual(decResp.commitTime, SnapshotVersion(seconds: 999, nanoseconds: 11))
    XCTAssertEqual(decResp.writeResults.count, 1)
    XCTAssertEqual(decResp.writeResults[0].version, SnapshotVersion(seconds: 1000, nanoseconds: 22))
    XCTAssertEqual(decResp.writeResults[0].transformResults, [.integer(55)])

    // 6. RunAggregationQueryRequest wire fields (1=parent, 2=structured_aggregation_query)
    let aggQuery = Query(
      path: ResourcePath(["orders"]),
      filters: [.field(FieldPath(["status"]), .equal, .string("paid"))]
    )
    let aggBytes = try serializer.encodeRunAggregationQueryRequestBytes(
      query: aggQuery,
      aggregates: [
        .count(alias: "cnt", upTo: 1000),
        .sum(field: FieldPath(["amount"]), alias: "total"),
        .average(field: FieldPath(["amount"]), alias: "avg_amt"),
      ]
    )
    var ar = ProtobufReader(aggBytes)
    var parent = ""
    var aliases: [String] = []
    var countUpTo: Int64?
    var sumField: String?
    var avgField: String?
    while let (fn, wt) = try ar.nextTag() {
      switch fn {
      case 1: parent = try ar.readString()
      case 2:
        var saq = try ar.readSubmessage()
        while let (sfn, swt) = try saq.nextTag() {
          if sfn == 3 {
            var agg = try saq.readSubmessage()
            while let (afn, awt) = try agg.nextTag() {
              switch afn {
              case 1: // count
                var cw = try agg.readSubmessage()
                while let (cfn, cwt) = try cw.nextTag() {
                  if cfn == 1 {
                    var i64 = try cw.readSubmessage()
                    while let (ifn, iwt) = try i64.nextTag() {
                      if ifn == 1 { countUpTo = try i64.readInt64() }
                      else { try i64.skip(wireType: iwt) }
                    }
                  } else {
                    try cw.skip(wireType: cwt)
                  }
                }
              case 2: // sum
                var sw = try agg.readSubmessage()
                while let (s2fn, s2wt) = try sw.nextTag() {
                  if s2fn == 1 {
                    var fr = try sw.readSubmessage()
                    while let (ffn, fwt) = try fr.nextTag() {
                      if ffn == 2 { sumField = try fr.readString() }
                      else { try fr.skip(wireType: fwt) }
                    }
                  } else {
                    try sw.skip(wireType: s2wt)
                  }
                }
              case 3: // avg
                var aw = try agg.readSubmessage()
                while let (a2fn, a2wt) = try aw.nextTag() {
                  if a2fn == 1 {
                    var fr = try aw.readSubmessage()
                    while let (ffn, fwt) = try fr.nextTag() {
                      if ffn == 2 { avgField = try fr.readString() }
                      else { try fr.skip(wireType: fwt) }
                    }
                  } else {
                    try aw.skip(wireType: a2wt)
                  }
                }
              case 7:
                try aliases.append(agg.readString())
              default:
                try agg.skip(wireType: awt)
              }
            }
          } else {
            try saq.skip(wireType: swt)
          }
        }
      default:
        try ar.skip(wireType: wt)
      }
    }
    XCTAssertEqual(parent, "projects/test-project/databases/(default)/documents")
    XCTAssertEqual(aliases, ["cnt", "total", "avg_amt"])
    XCTAssertEqual(countUpTo, 1000)
    XCTAssertEqual(sumField, "amount")
    XCTAssertEqual(avgField, "amount")

    // 7. RunAggregationQueryResponse decode
    var aggRespW = ProtobufWriter()
    try aggRespW.writeMessage(fieldNumber: 1) { resW in
      for (k, v) in [
        ("cnt", FirestoreValue.integer(42)),
        ("total", .integer(980)),
        ("avg_amt", .double(23.33)),
      ] {
        try resW.writeMessage(fieldNumber: 2) { entry in
          entry.writeString(fieldNumber: 1, value: k)
          try entry.writeMessage(fieldNumber: 2) { try serializer.writeValue(v, to: &$0) }
        }
      }
    }
    let decodedAgg = try serializer.decodeRunAggregationQueryResponseBytes(aggRespW.data)
    XCTAssertEqual(decodedAgg["cnt"], .integer(42))
    XCTAssertEqual(decodedAgg["total"], .integer(980))
    XCTAssertEqual(decodedAgg["avg_amt"], .double(23.33))
  }

  func testAdversarialMalformedAndDeeplyNestedInputsNeverTrap() {
    let malformedVectors: [Data] = [
      Data([0x00]), // field number 0 (invalid tag)
      Data([0x06]), // wire type 6 (invalid)
      Data([0x07]), // wire type 7 (invalid)
      Data([0x04]), // stray endGroup
      Data([0x08, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01]),
      // >10-byte varint
      Data([0x08, 0xFF]), // truncated varint
      Data([0x0A, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F]), // length exceeding buffer
      Data([0x0A, 0x02, 0xFF, 0xFE]), // invalid UTF-8 string
      Data([0x19, 0x01, 0x02]), // truncated fixed64
      Data([0x1D, 0x01]), // truncated fixed32
    ]
    for bad in malformedVectors {
      XCTAssertThrowsError(try serializer.decodeDocumentBytes(bad))
      XCTAssertThrowsError(try serializer.decodeMutationBytes(bad))
      XCTAssertThrowsError(try serializer.decodeValueBytes(bad))
    }

    // Deeply nested recursive MapValue exceeding maxDepth = 64 -> must throw
    // recursionLimitExceeded.
    var nested = Data()
    for _ in 0 ..< 80 {
      var w = ProtobufWriter()
      w.writePreencodedMessage(fieldNumber: 6, payload: nested)
      var entry = ProtobufWriter()
      entry.writeString(fieldNumber: 1, value: "k")
      entry.writePreencodedMessage(fieldNumber: 2, payload: w.data)
      var mv = ProtobufWriter()
      mv.writePreencodedMessage(fieldNumber: 1, payload: entry.data)
      nested = mv.data
    }
    var outer = ProtobufWriter()
    outer.writePreencodedMessage(fieldNumber: 6, payload: nested)
    XCTAssertThrowsError(try serializer.decodeValueBytes(outer.data)) { err in
      XCTAssertEqual(err as? ProtobufWireError, .recursionLimitExceeded)
    }

    // Deterministic pseudo-random fuzzing (500 arbitrary payloads): must never crash/trap
    var rngState: UInt64 = 0x9E37_79B9_7F4A_7C15
    func nextByte() -> UInt8 {
      rngState ^= rngState << 13
      rngState ^= rngState >> 7
      rngState ^= rngState << 17
      return UInt8(truncatingIfNeeded: rngState)
    }
    for _ in 0 ..< 500 {
      let len = Int(nextByte() % 48)
      var bytes = [UInt8]()
      bytes.reserveCapacity(len)
      for _ in 0 ..< len {
        bytes.append(nextByte())
      }
      let d = Data(bytes)
      _ = try? serializer.decodeDocumentBytes(d)
      _ = try? serializer.decodeMutationBytes(d)
      _ = try? serializer.decodeValueBytes(d)
      _ = try? serializer.decodeWriteResponseBytes(d)
      _ = try? serializer.decodeBatchGetDocumentsResponseBytes(d)
    }
  }
}
