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
@testable import FirebaseFirestore
@testable import FirestoreCore
import Foundation
import XCTest

final class EnterpriseAdversarialProbeTests: XCTestCase {
  private let dbID = DatabaseID(projectID: "probe-proj", databaseID: "(default)")
  private var serializer: RemoteSerializer {
    RemoteSerializer(databaseID: dbID)
  }

  private func makeTempDBURL() -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("firestore-probe-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("probe.sqlite3")
  }

  private static func lexCompare(_ lhs: Data, _ rhs: Data) -> FirestoreCompare.Result {
    let count = min(lhs.count, rhs.count)
    for i in 0 ..< count {
      let a = lhs[lhs.startIndex + i]
      let b = rhs[rhs.startIndex + i]
      if a != b { return a < b ? .ascending : .descending }
    }
    if lhs.count != rhs.count {
      return lhs.count < rhs.count ? .ascending : .descending
    }
    return .same
  }

  // MARK: - Probe Group A: Bit-Exact Shipping C++ Quadruple Differential Oracle

  private typealias ExpectedQuad = (
    neg: Bool,
    exp: UInt32,
    hi: UInt64,
    lo: UInt64,
    doubleBits: UInt64
  )

  func testQuadrupleMatchesShippingCppOracleBitForBitOn111ExtremeCases() {
    let vectors: [(String, ExpectedQuad?)] = [
      (
        "9.999999999999999999999999999999999e6144",
        (false, 0x8000_4FBC, 0x300B_A122_908E_B844, 0x902F_F53A_96BC_5C2D, 0x7FF0_0000_0000_0000)
      ),
      (
        "-9.999999999999999999999999999999999e6144",
        (true, 0x8000_4FBC, 0x300B_A122_908E_B844, 0x902F_F53A_96BC_5C2D, 0xFFF0_0000_0000_0000)
      ),
      (
        "9.999999999999999999999999999999998e6144",
        (false, 0x8000_4FBC, 0x300B_A122_908E_B844, 0x902F_F53A_96BB_BE4F, 0x7FF0_0000_0000_0000)
      ),
      (
        "1e-6176",
        (false, 0x7FFF_AFDA, 0xB52E_43D0_1DDC_A719, 0x53F1_F2B4_4497_F795, 0x0000_0000_0000_0000)
      ),
      (
        "-1e-6176",
        (true, 0x7FFF_AFDA, 0xB52E_43D0_1DDC_A719, 0x53F1_F2B4_4497_F795, 0x8000_0000_0000_0000)
      ),
      (
        "1e-6177",
        (false, 0x7FFF_AFD7, 0x5DBE_9CA6_7E4A_1F47, 0x765B_2890_36DF_F944, 0x0000_0000_0000_0000)
      ),
      (
        "-1e-6177",
        (true, 0x7FFF_AFD7, 0x5DBE_9CA6_7E4A_1F47, 0x765B_2890_36DF_F944, 0x8000_0000_0000_0000)
      ),
      (
        "0.001e-6173",
        (false, 0x7FFF_AFDA, 0xB52E_43D0_1DDC_A719, 0x53F1_F2B4_4497_F795, 0x0000_0000_0000_0000)
      ),
      (
        "9.999999999999999999999999999999999e-6143",
        (false, 0x7FFF_B04B, 0xA4FD_5E6C_6D1F_75D7, 0xF15D_EED4_39CF_2000, 0x0000_0000_0000_0000)
      ),
      (
        "1e-6143",
        (false, 0x7FFF_B048, 0x50CA_B1F0_574C_5E46, 0x5AB1_8BDC_FB0C_C879, 0x0000_0000_0000_0000)
      ),
      (
        "1e6145",
        (false, 0x8000_4FBC, 0x300B_A122_908E_B844, 0x902F_F53A_96BC_FA0C, 0x7FF0_0000_0000_0000)
      ),
      (
        "-1e6145",
        (true, 0x8000_4FBC, 0x300B_A122_908E_B844, 0x902F_F53A_96BC_FA0C, 0xFFF0_0000_0000_0000)
      ),
      (
        "1e+6144",
        (false, 0x8000_4FB8, 0xE679_01D0_E74A_C06D, 0xB37F_EEC4_2461_9013, 0x7FF0_0000_0000_0000)
      ),
      (
        "1E+6144",
        (false, 0x8000_4FB8, 0xE679_01D0_E74A_C06D, 0xB37F_EEC4_2461_9013, 0x7FF0_0000_0000_0000)
      ),
      (
        "1E-6176",
        (false, 0x7FFF_AFDA, 0xB52E_43D0_1DDC_A719, 0x53F1_F2B4_4497_F795, 0x0000_0000_0000_0000)
      ),
      (
        "1e646456993",
        (false, 0xFFFF_FFFE, 0x22A4_88F7_3AF9_B534, 0x769A_7EC2_21AE_F55C, 0x7FF0_0000_0000_0000)
      ),
      (
        "9.999999999999999999999999999999999e646456993",
        (false, 0xFFFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x7FF0_0000_0000_0000)
      ),
      (
        "1e646456994",
        (false, 0xFFFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x7FF0_0000_0000_0000)
      ),
      (
        "1e-646457032",
        (false, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000)
      ),
      (
        "1e-646457033",
        (false, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000)
      ),
      (
        "1e999999999",
        (false, 0xFFFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x7FF0_0000_0000_0000)
      ),
      (
        "-1e999999999",
        (true, 0xFFFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0xFFF0_0000_0000_0000)
      ),
      (
        "1e-999999999",
        (false, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000)
      ),
      (
        "-1e-999999999",
        (true, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x8000_0000_0000_0000)
      ),
      (
        "0e999999999",
        (false, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000)
      ),
      (
        "-0e999999999",
        (true, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x8000_0000_0000_0000)
      ),
      (
        "0.00000000000000000000000000000000000000000000000000e-6176",
        (false, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000)
      ),
      (
        "-0.00000000000000000000000000000000000000000000000000e-6176",
        (true, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x8000_0000_0000_0000)
      ),
      (
        String(repeating: "0", count: 200) + "1e0",
        (false, 0x7FFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x3FF0_0000_0000_0000)
      ),
      (
        "-" + String(repeating: "0", count: 200) + "1e0",
        (true, 0x7FFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0xBFF0_0000_0000_0000)
      ),
      (
        "0." + String(repeating: "0", count: 200) + "1",
        (false, 0x7FFF_FD63, 0x3987_4DDD_8C62_34C7, 0x97C6_606C_E80A_7762, 0x1633_9874_DDD8_C623)
      ),
      (
        "1." + String(repeating: "0", count: 200),
        (false, 0x7FFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x3FF0_0000_0000_0000)
      ),
      (
        "1." + String(repeating: "0", count: 58) + "5",
        (false, 0x7FFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x3FF0_0000_0000_0000)
      ),
      (
        "1." + String(repeating: "0", count: 58) + "4",
        (false, 0x7FFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x3FF0_0000_0000_0000)
      ),
      (
        "9." + String(repeating: "9", count: 58) + "5",
        (false, 0x8000_0002, 0x4000_0000_0000_0000, 0x0000_0000_0000_0000, 0x4024_0000_0000_0000)
      ),
      (
        "9." + String(repeating: "9", count: 58) + "4",
        (false, 0x8000_0002, 0x4000_0000_0000_0000, 0x0000_0000_0000_0000, 0x4024_0000_0000_0000)
      ),
      (
        "9223372036854775807",
        (false, 0x8000_003D, 0xFFFF_FFFF_FFFF_FFFC, 0x0000_0000_0000_0000, 0x43DF_FFFF_FFFF_FFFF)
      ),
      (
        "9223372036854775806.9999999999999999",
        (false, 0x8000_003D, 0xFFFF_FFFF_FFFF_FFFB, 0xFFFF_FFFF_FFFF_E32D, 0x43DF_FFFF_FFFF_FFFF)
      ),
      (
        "9223372036854775807.0000000000000001",
        (false, 0x8000_003D, 0xFFFF_FFFF_FFFF_FFFC, 0x0000_0000_0000_1CD3, 0x43DF_FFFF_FFFF_FFFF)
      ),
      (
        "9223372036854775808",
        (false, 0x8000_003E, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x43E0_0000_0000_0000)
      ),
      (
        "-9223372036854775808",
        (true, 0x8000_003E, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0xC3E0_0000_0000_0000)
      ),
      (
        "-9223372036854775807.9999999999999999",
        (true, 0x8000_003D, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_E32D, 0xC3DF_FFFF_FFFF_FFFF)
      ),
      (
        "-9223372036854775808.0000000000000001",
        (true, 0x8000_003E, 0x0000_0000_0000_0000, 0x0000_0000_0000_0E69, 0xC3E0_0000_0000_0000)
      ),
      (
        "9007199254740992",
        (false, 0x8000_0034, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x4340_0000_0000_0000)
      ),
      (
        "9007199254740993",
        (false, 0x8000_0034, 0x0000_0000_0000_0800, 0x0000_0000_0000_0000, 0x4340_0000_0000_0000)
      ),
      (
        "9007199254740993.1",
        (false, 0x8000_0034, 0x0000_0000_0000_08CC, 0xCCCC_CCCC_CCCC_CCCD, 0x4340_0000_0000_0000)
      ),
      (
        "2147483647",
        (false, 0x8000_001D, 0xFFFF_FFFC_0000_0000, 0x0000_0000_0000_0000, 0x41DF_FFFF_FFC0_0000)
      ),
      (
        "-2147483648",
        (true, 0x8000_001E, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0xC1E0_0000_0000_0000)
      ),
      (
        "1.1",
        (false, 0x7FFF_FFFF, 0x1999_9999_9999_9999, 0x9999_9999_9999_999A, 0x3FF1_9999_9999_9999)
      ),
      (
        "-1.1",
        (true, 0x7FFF_FFFF, 0x1999_9999_9999_9999, 0x9999_9999_9999_999A, 0xBFF1_9999_9999_9999)
      ),
      (
        "0.1",
        (false, 0x7FFF_FFFB, 0x9999_9999_9999_9999, 0x9999_9999_9999_999A, 0x3FB9_9999_9999_9999)
      ),
      (
        "0.2",
        (false, 0x7FFF_FFFC, 0x9999_9999_9999_9999, 0x9999_9999_9999_999A, 0x3FC9_9999_9999_9999)
      ),
      (
        "0.3",
        (false, 0x7FFF_FFFD, 0x3333_3333_3333_3333, 0x3333_3333_3333_3333, 0x3FD3_3333_3333_3333)
      ),
      (
        "0.5",
        (false, 0x7FFF_FFFE, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x3FE0_0000_0000_0000)
      ),
      (
        "1.0",
        (false, 0x7FFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x3FF0_0000_0000_0000)
      ),
      (
        "1.00",
        (false, 0x7FFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x3FF0_0000_0000_0000)
      ),
      (
        "1e0",
        (false, 0x7FFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x3FF0_0000_0000_0000)
      ),
      (
        "0.1e1",
        (false, 0x7FFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x3FF0_0000_0000_0000)
      ),
      (
        "10e-1",
        (false, 0x7FFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x3FF0_0000_0000_0000)
      ),
      (
        "0",
        (false, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000)
      ),
      (
        "-0",
        (true, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x8000_0000_0000_0000)
      ),
      (
        "+0",
        (false, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000)
      ),
      (
        "-0.0",
        (true, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x8000_0000_0000_0000)
      ),
      (
        "+0.0",
        (false, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000)
      ),
      (
        "0e-6176",
        (false, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000)
      ),
      (
        "0e6144",
        (false, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000)
      ),
      (
        "NaN",
        (false, 0xFFFF_FFFF, 0x8000_0000_0000_0000, 0x0000_0000_0000_0000, 0x7FF8_0000_0000_0000)
      ),
      (
        "Infinity",
        (false, 0xFFFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x7FF0_0000_0000_0000)
      ),
      (
        "+Infinity",
        (false, 0xFFFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x7FF0_0000_0000_0000)
      ),
      (
        "-Infinity",
        (true, 0xFFFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0xFFF0_0000_0000_0000)
      ),
      (
        "1.",
        (false, 0x7FFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x3FF0_0000_0000_0000)
      ),
      (
        ".1",
        (false, 0x7FFF_FFFB, 0x9999_9999_9999_9999, 0x9999_9999_9999_999A, 0x3FB9_9999_9999_9999)
      ),
      (
        "0.",
        (false, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000)
      ),
      (
        ".0",
        (false, 0x0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000)
      ),
      (
        "+1.",
        (false, 0x7FFF_FFFF, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000, 0x3FF0_0000_0000_0000)
      ),
      (
        "-.1",
        (true, 0x7FFF_FFFB, 0x9999_9999_9999_9999, 0x9999_9999_9999_999A, 0xBFB9_9999_9999_9999)
      ),
      ("", nil),
      (".", nil),
      ("+.", nil),
      ("-.", nil),
      ("1e", nil),
      ("1e+", nil),
      ("1e-", nil),
      ("1E", nil),
      ("1E+", nil),
      ("1E-", nil),
      ("1e99999999999999999999", nil),
      ("1e0000000000", nil),
      ("1e0000000001", nil),
      ("sNaN", nil),
      ("qNaN", nil),
      ("nan", nil),
      ("-NaN", nil),
      ("+NaN", nil),
      ("-nan", nil),
      ("Inf", nil),
      ("+Inf", nil),
      ("-Inf", nil),
      ("inf", nil),
      ("infinity", nil),
      (" 1", nil),
      ("1 ", nil),
      ("1_000", nil),
      ("0x10", nil),
      ("1.2.3", nil),
      ("+", nil),
      ("-", nil),
      ("1e1.5", nil),
      ("1e 2", nil),
      ("1\t", nil),
      ("\n1", nil),
      ("\u{0661}", nil),
    ]

    for (input, expected) in vectors {
      let actual = Quadruple.parse(input)
      guard let exp = expected else {
        XCTAssertNil(actual, "Expected nil for '\(input)', got \(String(describing: actual))")
        continue
      }
      guard let q = actual else {
        XCTFail("Expected non-nil Quadruple for '\(input)'")
        continue
      }
      XCTAssertEqual(q.negative, exp.neg, "negative mismatch for '\(input)'")
      XCTAssertEqual(q.exponent, exp.exp, "exponent mismatch for '\(input)'")
      XCTAssertEqual(q.mantissaHi, exp.hi, "mantissaHi mismatch for '\(input)'")
      XCTAssertEqual(q.mantissaLo, exp.lo, "mantissaLo mismatch for '\(input)'")
      if q.isNaN {
        XCTAssertTrue(q.doubleValue.isNaN, "doubleValue should be NaN for '\(input)'")
      } else {
        XCTAssertEqual(
          q.doubleValue.bitPattern,
          exp.doubleBits,
          "doubleValue bits mismatch for '\(input)'"
        )
      }
    }
  }

  func testExactCrossTypeNumericBoundaryComparisons() {
    // Int64.max boundaries
    XCTAssertEqual(
      FirestoreValue.compare(.integer(Int64.max), .decimal128("9223372036854775807")),
      .same
    )
    XCTAssertEqual(
      FirestoreValue.compare(
        .decimal128("9223372036854775806.9999999999999999"),
        .integer(Int64.max)
      ),
      .ascending
    )
    XCTAssertEqual(
      FirestoreValue.compare(
        .integer(Int64.max),
        .decimal128("9223372036854775807.0000000000000001")
      ),
      .ascending
    )
    XCTAssertEqual(
      FirestoreValue.compare(.integer(Int64.max), .double(9_223_372_036_854_775_808.0)),
      .ascending
    )
    XCTAssertEqual(
      FirestoreValue.compare(
        .decimal128("9223372036854775807"),
        .double(9_223_372_036_854_775_808.0)
      ),
      .ascending
    )
    XCTAssertEqual(
      FirestoreValue.compare(
        .decimal128("9223372036854775808"),
        .double(9_223_372_036_854_775_808.0)
      ),
      .same
    )

    // Int64.min boundaries
    XCTAssertEqual(
      FirestoreValue.compare(.integer(Int64.min), .decimal128("-9223372036854775808")),
      .same
    )
    XCTAssertEqual(
      FirestoreValue.compare(
        .decimal128("-9223372036854775808.0000000000000001"),
        .integer(Int64.min)
      ),
      .ascending
    )
    XCTAssertEqual(
      FirestoreValue.compare(
        .integer(Int64.min),
        .decimal128("-9223372036854775807.9999999999999999")
      ),
      .ascending
    )

    // Int32 boundaries
    XCTAssertEqual(FirestoreValue.compare(.int32(Int32.min), .decimal128("-2147483648")), .same)
    XCTAssertEqual(FirestoreValue.compare(.int32(Int32.max), .decimal128("2147483647")), .same)
    XCTAssertEqual(FirestoreValue.compare(.int32(Int32.max), .integer(Int64(Int32.max))), .same)
    XCTAssertEqual(FirestoreValue.compare(.int32(Int32.min), .double(-2_147_483_648.0)), .same)

    // Decimal vs IEEE 754 binary64 exactness
    XCTAssertEqual(FirestoreValue.compare(.decimal128("1.1"), .double(1.1)), .ascending)
    XCTAssertEqual(FirestoreValue.compare(.decimal128("-1.1"), .double(-1.1)), .descending)
    XCTAssertEqual(FirestoreValue.compare(.decimal128("0.1"), .double(0.1)), .ascending)
    XCTAssertEqual(FirestoreValue.compare(.decimal128("0.3"), .double(0.3)), .descending)
  }

  // MARK: - Probe Group B: Decimal128Value Equality/Hash & Target Canonicalization Invariants

  func testDecimal128EqualityHashAndTargetCanonicalIDInvariants() {
    let equivalenceClasses: [[String]] = [
      [
        "1",
        "1.0",
        "1.00",
        "1e0",
        "0.1e1",
        "10e-1",
        "+1",
        "1.",
        String(repeating: "0", count: 50) + "1.00",
      ],
      [
        "0", "-0", "+0", "0.0", "-0.0", "+0.0", "0e-6176", "0e6144", "-0e-6176",
        "0.00000000000000000000000000000000000000000000000000e-6176", "0.", ".0",
      ],
      ["1e-6176", "0.001e-6173", "100e-6178", "+1e-6176"],
      ["Infinity", "+Infinity"],
      ["-Infinity"],
      ["NaN"],
    ]

    for cls in equivalenceClasses {
      let objs = cls.map { Decimal128Value($0) }
      let targets = cls.map {
        Target(
          path: ResourcePath(["col"]),
          filters: [.field(FieldPath(["v"]), .equal, .decimal128($0))]
        )
      }
      for i in 0 ..< objs.count {
        for j in 0 ..< objs.count {
          XCTAssertEqual(objs[i], objs[j], "\(cls[i]) must equal \(cls[j])")
          XCTAssertEqual(objs[i].hash, objs[j].hash, "Hash mismatch for \(cls[i]) vs \(cls[j])")
          XCTAssertEqual(targets[i], targets[j], "Target != for \(cls[i]) vs \(cls[j])")
          XCTAssertEqual(targets[i].canonicalID, targets[j].canonicalID)
          XCTAssertEqual(targets[i].hashValue, targets[j].hashValue)
        }
      }
    }

    // Distinct equivalence classes must never compare equal
    for i in 0 ..< equivalenceClasses.count {
      for j in (i + 1) ..< equivalenceClasses.count {
        XCTAssertNotEqual(
          Decimal128Value(equivalenceClasses[i][0]),
          Decimal128Value(equivalenceClasses[j][0])
        )
      }
    }

    // Malformed strings: reflexive, distinct from valid and from each other
    let bad = ["", "abc", "nan", "-NaN", "Inf", " 1 "]
    for i in 0 ..< bad.count {
      let a = Decimal128Value(bad[i])
      let aCopy = Decimal128Value(bad[i])
      XCTAssertEqual(a, aCopy)
      XCTAssertEqual(a.hash, aCopy.hash)
      XCTAssertNotEqual(a, Decimal128Value("NaN"))
      XCTAssertNotEqual(a, Decimal128Value("0"))
      for j in (i + 1) ..< bad.count {
        XCTAssertNotEqual(a, Decimal128Value(bad[j]))
      }
    }
  }

  // MARK: - Probe Group C: Malformed BSON Maps Classification vs Shipping C++ value_util.cc

  func testMalformedBSONMapClassificationAndObjectValueLeafInvariants() {
    // 1. Maps that MUST fall back to .normal (matching C++ DetectMapType)
    let mustBeNormal: [(String, FirestoreValue)] = [
      ("empty_binary", .map([RawUTF8Key("__binary__"): .bytes(Data())])),
      ("zero_subtype_binary", .map([RawUTF8Key("__binary__"): .bytes(Data([0x00, 0x01]))])),
      ("only_zero_subtype_binary", .map([RawUTF8Key("__binary__"): .bytes(Data([0x00]))])),
      ("string_binary", .map([RawUTF8Key("__binary__"): .string("abc")])),
      ("string_int", .map([RawUTF8Key("__int__"): .string("not_int")])),
      ("double_int", .map([RawUTF8Key("__int__"): .double(1.0)])),
      (
        "regex_missing_options",
        .map([RawUTF8Key("__regex__"): .map([RawUTF8Key("pattern"): .string("a")])])
      ),
      (
        "regex_extra_inner_key",
        .map([
          RawUTF8Key("__regex__"): .map([
            RawUTF8Key("pattern"): .string("a"),
            RawUTF8Key("options"): .string("i"),
            RawUTF8Key("extra"): .string("x"),
          ]),
        ])
      ),
      (
        "ts_missing_increment",
        .map([RawUTF8Key("__request_timestamp__"): .map([RawUTF8Key("seconds"): .integer(1)])])
      ),
      (
        "ts_extra_inner_key",
        .map([
          RawUTF8Key("__request_timestamp__"): .map([
            RawUTF8Key("seconds"): .integer(1),
            RawUTF8Key("increment"): .integer(2),
            RawUTF8Key("extra"): .integer(3),
          ]),
        ])
      ),
      (
        "min_extra_key",
        .map([RawUTF8Key("__min__"): .null, RawUTF8Key("extra"): .integer(1)])
      ),
      (
        "max_extra_key",
        .map([RawUTF8Key("__max__"): .null, RawUTF8Key("extra"): .integer(1)])
      ),
      ("min_non_null", .map([RawUTF8Key("__min__"): .integer(1)])),
      ("max_non_null", .map([RawUTF8Key("__max__"): .boolean(true)])),
      ("oid_non_string", .map([RawUTF8Key("__oid__"): .integer(123)])),
      ("decimal_non_string", .map([RawUTF8Key("__decimal128__"): .integer(123)])),
      ("decimal_invalid_string", .map([RawUTF8Key("__decimal128__"): .string("not_a_number")])),
      (
        "decimal_extra_key",
        .map([RawUTF8Key("__decimal128__"): .string("1.0"), RawUTF8Key("extra"): .integer(1)])
      ),
    ]

    for (label, val) in mustBeNormal {
      XCTAssertEqual(val.mapType, .normal, "\(label) must classify as .normal")
      XCTAssertEqual(val.typeOrderRank, .map, "\(label) must have typeOrder .map")
      let obj = ObjectValue([RawUTF8Key("f"): val])
      // Normal maps allow fieldMask recursion into inner keys.
      XCTAssertFalse(
        obj.fieldMask().contains(FieldPath(["f"])),
        "\(label) normal non-empty map must recurse in fieldMask"
      )
    }

    // 2. Maps that C++ value_util.cc classifies as BSON even with out-of-range integer payloads:
    let outOfRangeInt32 = FirestoreValue.map([
      RawUTF8Key("__int__"): .integer(Int64(Int32.max) + 1),
    ])
    XCTAssertEqual(outOfRangeInt32.mapType, .int32)
    XCTAssertEqual(outOfRangeInt32.typeOrderRank, .number)
    // Verify comparison uses raw int64 (matching C++ CompareNumbers): 2^31 > Int32.max
    XCTAssertEqual(
      FirestoreValue.compare(outOfRangeInt32, .int32(Int32.max)),
      .descending
    )
    XCTAssertEqual(
      FirestoreValue.compare(outOfRangeInt32, .integer(Int64(Int32.max) + 1)),
      .same
    )

    let negSecondsTs = FirestoreValue.map([
      RawUTF8Key("__request_timestamp__"): .map([
        RawUTF8Key("seconds"): .integer(-1),
        RawUTF8Key("increment"): .integer(0),
      ]),
    ])
    let overUInt32SecondsTs = FirestoreValue.map([
      RawUTF8Key("__request_timestamp__"): .map([
        RawUTF8Key("seconds"): .integer(Int64(UInt32.max) + 1),
        RawUTF8Key("increment"): .integer(0),
      ]),
    ])
    XCTAssertEqual(negSecondsTs.mapType, .bsonTimestamp)
    XCTAssertEqual(overUInt32SecondsTs.mapType, .bsonTimestamp)
    XCTAssertEqual(
      FirestoreValue.compare(negSecondsTs, .bsonTimestamp(seconds: 0, increment: 0)),
      .ascending
    )
    XCTAssertEqual(
      FirestoreValue.compare(
        overUInt32SecondsTs,
        .bsonTimestamp(seconds: UInt32.max, increment: 0)
      ),
      .descending
    )
  }

  // MARK: - Probe Group D: Local SQLite Composite Index Soundness & Monotonicity (CRITICAL!)

  func testSQLiteCompositeIndexMatchesFullScanForDecimal128AndInt64Boundaries() throws {
    let dbURL = makeTempDBURL()
    defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

    let persistence = try SQLitePersistence(fileURL: dbURL)
    defer { persistence.close() }
    let indexedStore = LocalStore(
      persistence: persistence,
      initialUser: .unauthenticated,
      databaseID: dbID
    )
    let fullScanStore = LocalStore(
      memoryEagerGC: true,
      initialUser: .unauthenticated
    )

    let docs: [MutableDocument] = [
      ("d_int64_max", .integer(Int64.max)),
      ("d_dec_int64_max", .decimal128("9223372036854775807")),
      ("d_int64_min_p1", .integer(Int64.min + 1)),
      ("d_dec_int64_min_p1", .decimal128("-9223372036854775807")),
      ("d_int64_2p53_p1", .integer(9_007_199_254_740_993)),
      ("d_dec_2p53_p1", .decimal128("9007199254740993")),
      ("d_int64_2p54_p1", .integer(18_014_398_509_481_985)),
      ("d_dec_2p54_p1_5", .decimal128("18014398509481985.5")),
      ("d_dbl_2p63", .double(9_223_372_036_854_775_808.0)),
      ("d_dec_huge", .decimal128("1e6144")),
      ("d_dec_neg_huge", .decimal128("-1e6144")),
      ("d_minkey", .minKey()),
      ("d_maxkey", .maxKey()),
      ("d_null", .null),
    ].map { id, val in
      MutableDocument(
        key: DocumentKey(canonical: "nums/\(id)"),
        state: .found,
        version: Timestamp(seconds: 10, nanoseconds: 0),
        readTime: Timestamp(seconds: 10, nanoseconds: 0),
        data: ObjectValue(stringKeyed: ["v": val])
      )
    }

    let snapVer = Timestamp(seconds: 10, nanoseconds: 0)
    _ = try fullScanStore.applyRemoteDocuments(docs, snapshotVersion: snapVer)
    _ = try indexedStore.applyRemoteDocuments(docs, snapshotVersion: snapVer)

    // Configure composite indexes on (v ASC) and (v DESC) and backfill them
    try indexedStore.configureCompositeIndexes([
      FieldIndex(
        indexID: 1,
        collectionGroup: "nums",
        segments: [FieldIndexSegment(fieldPath: FirestoreCore.FieldPath(["v"]), kind: .ascending)]
      ),
      FieldIndex(
        indexID: 2,
        collectionGroup: "nums",
        segments: [FieldIndexSegment(fieldPath: FirestoreCore.FieldPath(["v"]), kind: .descending)]
      ),
    ])
    _ = try indexedStore.backfillIndexes()

    let queries: [(String, FirestoreCore.Query)] = [
      (
        "eq_dec_int64_max",
        Query(
          path: ResourcePath(["nums"]),
          filters: [.field(FieldPath(["v"]), .equal, .decimal128("9223372036854775807"))]
        )
      ),
      (
        "eq_int64_max",
        Query(
          path: ResourcePath(["nums"]),
          filters: [.field(FieldPath(["v"]), .equal, .integer(Int64.max))]
        )
      ),
      (
        "eq_dec_2p53_p1",
        Query(
          path: ResourcePath(["nums"]),
          filters: [.field(FieldPath(["v"]), .equal, .decimal128("9007199254740993"))]
        )
      ),
      (
        "eq_int64_2p53_p1",
        Query(
          path: ResourcePath(["nums"]),
          filters: [.field(FieldPath(["v"]), .equal, .integer(9_007_199_254_740_993))]
        )
      ),
      (
        "gte_dec_int64_max",
        Query(
          path: ResourcePath(["nums"]),
          filters: [.field(
            FieldPath(["v"]),
            .greaterThanOrEqual,
            .decimal128("9223372036854775807")
          )]
        )
      ),
      (
        "lte_dec_2p53_p1",
        Query(
          path: ResourcePath(["nums"]),
          filters: [.field(FieldPath(["v"]), .lessThanOrEqual, .decimal128("9007199254740993"))]
        )
      ),
      (
        "eq_dec_int64_min_p1",
        Query(
          path: ResourcePath(["nums"]),
          filters: [.field(
            FirestoreCore.FieldPath(["v"]),
            .equal,
            .decimal128("-9223372036854775807")
          )]
        )
      ),
      (
        "eq_int64_min_p1",
        Query(
          path: ResourcePath(["nums"]),
          filters: [.field(FirestoreCore.FieldPath(["v"]), .equal, .integer(Int64.min + 1))]
        )
      ),
      (
        "gt_int64_2p54_p1_includes_dec_2p54_p1_5",
        Query(
          path: ResourcePath(["nums"]),
          filters: [.field(
            FirestoreCore.FieldPath(["v"]),
            .greaterThan,
            .integer(18_014_398_509_481_985)
          )]
        )
      ),
      (
        "desc_gte_dec_int64_max",
        Query(
          path: ResourcePath(["nums"]),
          filters: [.field(
            FirestoreCore.FieldPath(["v"]),
            .greaterThanOrEqual,
            .decimal128("9223372036854775807")
          )],
          orderBy: [OrderBy(field: FirestoreCore.FieldPath(["v"]), direction: .descending)]
        )
      ),
      (
        "neq_zero_includes_minkey_and_maxkey_excludes_null",
        Query(
          path: ResourcePath(["nums"]),
          filters: [.field(FirestoreCore.FieldPath(["v"]), .notEqual, .integer(0))]
        )
      ),
    ]

    for (name, query) in queries {
      let expected = try fullScanStore.executeQuery(query).map { $0.key.canonicalString }
      let actual = try indexedStore.executeQuery(query).map { $0.key.canonicalString }
      XCTAssertEqual(
        actual,
        expected,
        "SQLite composite index result diverged from full scan for query '\(name)'"
      )
    }
  }

  // MARK: - Probe Group E: Numeric Transforms Edge Cases

  func testNumericTransformSaturationCrossTypeAndNaNPreservation() {
    let fp = FirestoreCore.FieldPath(["v"])
    let wt = Timestamp(seconds: 1, nanoseconds: 0)

    // Int32 saturation
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .increment(.int32(Int32.max)))
        .applyToLocalView(previousValue: .int32(Int32.max), localWriteTime: wt),
      .int32(Int32.max)
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .increment(.int32(Int32.min)))
        .applyToLocalView(previousValue: .int32(Int32.min), localWriteTime: wt),
      .int32(Int32.min)
    )
    // Int64 saturation
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .increment(.integer(1)))
        .applyToLocalView(previousValue: .integer(Int64.max), localWriteTime: wt),
      .integer(Int64.max)
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .increment(.integer(-1)))
        .applyToLocalView(previousValue: .integer(Int64.min), localWriteTime: wt),
      .integer(Int64.min)
    )
    // Int32 + Int64 promotes to Int64 (no 32-bit overflow!)
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .increment(.integer(1)))
        .applyToLocalView(previousValue: .int32(Int32.max), localWriteTime: wt),
      .integer(Int64(Int32.max) + 1)
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .increment(.integer(-1)))
        .applyToLocalView(previousValue: .int32(Int32.min), localWriteTime: wt),
      .integer(Int64(Int32.min) - 1)
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .increment(.int32(1)))
        .applyToLocalView(previousValue: .integer(Int64.max), localWriteTime: wt),
      .integer(Int64.max)
    )
    // Int32 + Double
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .increment(.int32(10)))
        .applyToLocalView(previousValue: .double(2.5), localWriteTime: wt),
      .double(12.5)
    )
    // Decimal128 NaN & Inf arithmetic
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .increment(.integer(1)))
        .applyToLocalView(previousValue: .decimal128("NaN"), localWriteTime: wt),
      .decimal128("NaN")
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .increment(.decimal128("-Infinity")))
        .applyToLocalView(previousValue: .decimal128("Infinity"), localWriteTime: wt),
      .decimal128("NaN")
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .increment(.integer(1)))
        .applyToLocalView(previousValue: .decimal128("1e6144"), localWriteTime: wt),
      .decimal128("Infinity")
    )

    // minimum / maximum NaN type preservation (Double.nan vs Decimal128("NaN"))
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .minimum(.decimal128("NaN")))
        .applyToLocalView(previousValue: .double(.nan), localWriteTime: wt),
      .double(.nan)
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .minimum(.double(.nan)))
        .applyToLocalView(previousValue: .decimal128("NaN"), localWriteTime: wt),
      .decimal128("NaN")
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .maximum(.decimal128("NaN")))
        .applyToLocalView(previousValue: .double(.nan), localWriteTime: wt),
      .double(.nan)
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .maximum(.double(.nan)))
        .applyToLocalView(previousValue: .decimal128("NaN"), localWriteTime: wt),
      .decimal128("NaN")
    )

    // minimum / maximum exact 128-bit precision around Int64.max
    XCTAssertEqual(
      FieldTransform(
        fieldPath: fp,
        operation: .minimum(.decimal128("9223372036854775806.9999999999999999"))
      )
      .applyToLocalView(previousValue: .integer(Int64.max), localWriteTime: wt),
      .decimal128("9223372036854775806.9999999999999999")
    )
    XCTAssertEqual(
      FieldTransform(
        fieldPath: fp,
        operation: .maximum(.decimal128("9223372036854775807.0000000000000001"))
      )
      .applyToLocalView(previousValue: .integer(Int64.max), localWriteTime: wt),
      .decimal128("9223372036854775807.0000000000000001")
    )
    // Equal values of different numeric types MUST preserve previous type
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .minimum(.decimal128("5.0")))
        .applyToLocalView(previousValue: .int32(5), localWriteTime: wt),
      .int32(5)
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: fp, operation: .maximum(.int32(5)))
        .applyToLocalView(previousValue: .decimal128("5.0"), localWriteTime: wt),
      .decimal128("5.0")
    )
  }

  // MARK: - Probe Group F: Adversarial Deep Nesting & Serialized Containers

  private func makeAlternatingSerializedValue(depth: Int)
    -> (wire: Data, expected: FirestoreValue) {
    // Leaf scalar at bottom
    var wire: Data = {
      var w = ProtobufWriter()
      w.writeString(fieldNumber: 17, value: "deep-leaf", emitDefault: true)
      return w.data
    }()
    var expected: FirestoreValue = .string("deep-leaf")

    for level in stride(from: depth, through: 1, by: -1) {
      if level % 2 == 0 {
        // Wrap in __serialized_array__ containing single element `wire`
        var arrPayload = ProtobufWriter()
        arrPayload.writePreencodedMessage(fieldNumber: 1, payload: wire)
        var wrapperMap = ProtobufWriter()
        wrapperMap.writeMessage(fieldNumber: 1) { entry in
          entry.writeString(fieldNumber: 1, value: "__serialized_array__")
          entry.writeMessage(fieldNumber: 2) { vw in
            vw.writeBytes(fieldNumber: 18, value: arrPayload.data, emitDefault: true)
          }
        }
        var valW = ProtobufWriter()
        valW.writePreencodedMessage(fieldNumber: 6, payload: wrapperMap.data)
        wire = valW.data
        expected = .array([expected])
      } else {
        // Wrap in __serialized_map__ containing { "k<level>": wire }
        var mapPayload = ProtobufWriter()
        mapPayload.writeMessage(fieldNumber: 1) { entry in
          entry.writeString(fieldNumber: 1, value: "k\(level)")
          entry.writePreencodedMessage(fieldNumber: 2, payload: wire)
        }
        var wrapperMap = ProtobufWriter()
        wrapperMap.writeMessage(fieldNumber: 1) { entry in
          entry.writeString(fieldNumber: 1, value: "__serialized_map__")
          entry.writeMessage(fieldNumber: 2) { vw in
            vw.writeBytes(fieldNumber: 18, value: mapPayload.data, emitDefault: true)
          }
        }
        var valW = ProtobufWriter()
        valW.writePreencodedMessage(fieldNumber: 6, payload: wrapperMap.data)
        wire = valW.data
        expected = .map([RawUTF8Key("k\(level)"): expected])
      }
    }
    return (wire, expected)
  }

  func testAdversarialSerializedContainersDepthBombsAndCorruption() throws {
    // 1. Alternating __serialized_map__ / __serialized_array__ at logical depth 100 succeeds
    let alt100 = makeAlternatingSerializedValue(depth: 100)
    XCTAssertEqual(try serializer.decodeValueBytes(alt100.wire), alt100.expected)

    // 2. Alternating __serialized_map__ / __serialized_array__ at logical depth 101 throws cleanly
    let alt101 = makeAlternatingSerializedValue(depth: 101)
    XCTAssertThrowsError(try serializer.decodeValueBytes(alt101.wire)) { err in
      XCTAssertEqual(err as? ProtobufWireError, .recursionLimitExceeded)
    }

    // 3. Nested wrapper bomb: 200 levels of same-level __serialized_map__ inside __serialized_map__
    var bombPayload = Data([0xAA, 0xBB])
    for _ in 0 ..< 200 {
      var mw = ProtobufWriter()
      mw.writeMessage(fieldNumber: 1) { entry in
        entry.writeString(fieldNumber: 1, value: "__serialized_map__")
        entry.writeMessage(fieldNumber: 2) { vw in
          vw.writeBytes(fieldNumber: 18, value: bombPayload, emitDefault: true)
        }
      }
      bombPayload = mw.data
    }
    var bombVal = ProtobufWriter()
    bombVal.writePreencodedMessage(fieldNumber: 6, payload: bombPayload)
    // Must terminate immediately without infinite recursion (only unwraps 1 layer!)
    let decodedBomb = try serializer.decodeValueBytes(bombVal.data)
    if case let .map(fields) = decodedBomb {
      XCTAssertEqual(fields.count, 1)
      XCTAssertNotNil(fields[RawUTF8Key("__serialized_map__")])
    } else {
      XCTFail("Expected non-recursing map from same-level wrapper bomb, got \(decodedBomb)")
    }

    // 4. Empty __serialized_map__ and __serialized_array__ bytes decode cleanly
    let emptySerMap = try serializer.encodeValueBytes(
      .map([RawUTF8Key("__serialized_map__"): .bytes(Data())])
    )
    XCTAssertEqual(try serializer.decodeValueBytes(emptySerMap), .map([:]))

    let emptySerArr = try serializer.encodeValueBytes(
      .map([RawUTF8Key("__serialized_array__"): .bytes(Data())])
    )
    XCTAssertEqual(try serializer.decodeValueBytes(emptySerArr), .array([]))

    // 5. Two-key maps containing __serialized_map__ / __serialized_array__ + extra key MUST NOT
    // unpack
    let twoKeyMap = FirestoreValue.map([
      RawUTF8Key("__serialized_map__"): .bytes(Data([0xFF, 0xFF])),
      RawUTF8Key("extra"): .integer(1),
    ])
    XCTAssertEqual(
      try serializer.decodeValueBytes(serializer.encodeValueBytes(twoKeyMap)),
      twoKeyMap
    )
    let twoKeyArr = FirestoreValue.map([
      RawUTF8Key("__serialized_array__"): .bytes(Data([0xFF, 0xFF])),
      RawUTF8Key("extra"): .integer(1),
    ])
    XCTAssertEqual(
      try serializer.decodeValueBytes(serializer.encodeValueBytes(twoKeyArr)),
      twoKeyArr
    )

    // 6. Corrupted/truncated bytes inside __serialized_map__ and __serialized_array__ throw cleanly
    let corruptPayloads: [Data] = [
      Data([0x0A, 0xFF]), // truncated length
      Data([0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01]), // 11-byte varint
      Data([0x0E]), // wire type 6 (invalid)
      Data([0x0A, 0x02, 0x0A, 0x00]), // MapEntry with missing field 2 (value)
    ]
    for bad in corruptPayloads {
      let badMap = try serializer
        .encodeValueBytes(.map([RawUTF8Key("__serialized_map__"): .bytes(bad)]))
      XCTAssertThrowsError(try serializer.decodeValueBytes(badMap))
    }
    for bad in [Data([0x0A, 0xFF]), Data([0x0E]), Data([0x0A, 0x00])] {
      // 0x0A 0x00 = ArrayValue element Value with empty oneof -> invalidProto
      let badArr = try serializer
        .encodeValueBytes(.map([RawUTF8Key("__serialized_array__"): .bytes(bad)]))
      XCTAssertThrowsError(try serializer.decodeValueBytes(badArr))
    }

    // 7. Depth-100 document preserves deepest leaf through DocumentSnapshot.data() and
    // PipelineResult.data
    let alt99 = makeAlternatingSerializedValue(depth: 99)
    var docW = ProtobufWriter()
    docW.writeString(fieldNumber: 1, value: serializer.encodeKey(DocumentKey(canonical: "c/d100")))
    docW.writeMessage(fieldNumber: 2) { entry in
      entry.writeString(fieldNumber: 1, value: "tree")
      entry.writePreencodedMessage(fieldNumber: 2, payload: alt99.wire)
    }
    let decodedDoc = try serializer.decodeDocumentBytes(docW.data)
    let swiftVal = UserDataConverter.toSwiftValue(
      decodedDoc.data.fields[RawUTF8Key("tree")]!,
      firestore: nil
    )
    var cur: Any = swiftVal
    for level in 1 ... 99 {
      if level % 2 == 0 {
        let arr = try XCTUnwrap(cur as? [Any], "Expected array at level \(level)")
        cur = arr[0]
      } else {
        let dict = try XCTUnwrap(cur as? [String: Any], "Expected dict at level \(level)")
        cur = try XCTUnwrap(dict["k\(level)"], "Missing key k\(level)")
      }
    }
    XCTAssertEqual(cur as? String, "deep-leaf", "Depth-100 leaf must NOT be truncated to NSNull!")

    // 8. Outbound encode of depth-100 document succeeds without stack overflow
    let outboundBytes = try serializer.encodeDocumentBytes(
      key: decodedDoc.key,
      data: decodedDoc.data
    )
    XCTAssertGreaterThan(outboundBytes.count, 500)
  }

  // MARK: - Probe Group G: PipelineValue & Stage Wire-Golden Verification Against .proto

  func testComplexNestedPipelineStagesRawProtobufWireGolden() throws {
    // 1. aggregate with empty groups -> args[1] MUST be empty MapValue (0x32 0x00)
    let aggStage = PipelineStage(
      name: "aggregate",
      args: [
        .mapFromStrings(["cnt": .function(name: "count", args: [])]),
        .map([:]),
      ]
    )
    // 2. add_window_fields with WindowSpec + over()
    let winSpec = PipelineValue.mapFromStrings([
      "partition": .array([.fieldReference("dept")]),
      "sort": .array([
        .mapFromStrings([
          "direction": .value(.string("ascending")),
          "expression": .fieldReference("ts"),
        ]),
      ]),
      "range": .mapFromStrings([
        "preceding": .value(.integer(7)),
        "following": .value(.string("current")),
        "unit": .value(.string("day")),
      ]),
    ])
    let windowStage = PipelineStage(
      name: "add_window_fields",
      args: [
        winSpec,
        .mapFromStrings([
          "r": .function(name: "rank", args: []),
          "running_sum": .function(
            name: "over",
            args: [
              .function(name: "sum", args: [.fieldReference("amount")]),
              winSpec,
            ]
          ),
        ]),
      ]
    )
    // 3. find_nearest with limit + distance_field options
    let vecStage = PipelineStage(
      name: "find_nearest",
      args: [
        .fieldReference("embedding"),
        .value(.vector(VectorValue([0.1, 0.2, 0.3]))),
        .value(.string("cosine")),
      ],
      options: [
        "distance_field": .fieldReference("dist"),
        "limit": .value(.integer(5)),
      ]
    )
    // 4. Deeply nested Pipeline inside Value.pipeline_value (field 21) — 3 levels deep
    let innerPipe3 = PipelineValue.pipeline([
      PipelineStage(name: "subcollection", args: [.value(.string("comments"))]),
    ])
    let innerPipe2 = PipelineValue.pipeline([
      PipelineStage(name: "subcollection", args: [.value(.string("posts"))]),
      PipelineStage(
        name: "add_fields",
        args: [.mapFromStrings(["comments": .function(name: "array", args: [innerPipe3])])]
      ),
    ])
    let addNestedStage = PipelineStage(
      name: "add_fields",
      args: [.mapFromStrings(["posts": .function(name: "scalar", args: [innerPipe2])])]
    )
    // 5. insert + upsert DML stages with OPTIMISTIC + auto_commit_transaction
    let insertStage = PipelineStage(
      name: "insert",
      args: [],
      options: [
        "collection": .referencePath("/archive"),
        "document_id": .fieldReference("doc_id"),
      ]
    )
    let upsertStage = PipelineStage(
      name: "upsert",
      args: [.mapFromStrings(["updated": .value(.boolean(true))])],
      options: [
        "collection": .referencePath("/archive"),
      ]
    )

    let pipeline = StructuredPipeline(
      stages: [
        PipelineStage(
          name: "collection_group",
          args: [.referencePath(""), .value(.string("users"))]
        ),
        addNestedStage,
        windowStage,
        vecStage,
        aggStage,
        insertStage,
        upsertStage,
      ]
    )
    let reqBytes = try serializer.encodeExecutePipelineRequestBytes(
      pipeline,
      options: ExecutePipelineOptions(isAtomic: true)
    )

    // Parse raw protobuf tags and validate every field number and wire type against .proto
    var r = ProtobufReader(reqBytes)
    var seenStageNames: [String] = []
    var sawAggEmptyGroupsBytes: Data?
    var sawPipeValueTag21Depth = 0
    var sawNewTxOptimistic = false
    var sawAutoCommit = false

    func countNestedPipelineTag21(_ rawValueBytes: Data) throws -> Int {
      var vr = ProtobufReader(rawValueBytes)
      var maxDepth = 0
      while let (fn, wt) = try vr.nextTag() {
        switch fn {
        case 6: // map_value
          var mv = try vr.readSubmessage()
          while let (mfn, mwt) = try mv.nextTag() {
            if mfn == 1 {
              var entry = try mv.readSubmessage()
              while let (efn, ewt) = try entry.nextTag() {
                if efn == 2 {
                  maxDepth = try max(maxDepth, countNestedPipelineTag21(entry.readBytes()))
                } else {
                  try entry.skip(wireType: ewt)
                }
              }
            } else {
              try mv.skip(wireType: mwt)
            }
          }
        case 20: // function_value
          var fv = try vr.readSubmessage()
          while let (ffn, fwt) = try fv.nextTag() {
            if ffn == 2 {
              maxDepth = try max(maxDepth, countNestedPipelineTag21(fv.readBytes()))
            } else {
              try fv.skip(wireType: fwt)
            }
          }
        case 21: // pipeline_value!
          var pv = try vr.readSubmessage()
          var childMax = 0
          while let (pfn, pwt) = try pv.nextTag() {
            if pfn == 1 {
              var st = try pv.readSubmessage()
              while let (sfn, swt) = try st.nextTag() {
                if sfn == 2 {
                  childMax = try max(childMax, countNestedPipelineTag21(st.readBytes()))
                } else {
                  try st.skip(wireType: swt)
                }
              }
            } else {
              try pv.skip(wireType: pwt)
            }
          }
          maxDepth = max(maxDepth, 1 + childMax)
        default:
          try vr.skip(wireType: wt)
        }
      }
      return maxDepth
    }

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        XCTAssertEqual(wt, .lengthDelimited)
        XCTAssertEqual(try r.readString(), "projects/probe-proj/databases/(default)")
      case 2:
        XCTAssertEqual(wt, .lengthDelimited)
        var sp = try r.readSubmessage()
        while let (sfn, swt) = try sp.nextTag() {
          if sfn == 1 {
            var p = try sp.readSubmessage()
            while let (pfn, pwt) = try p.nextTag() {
              XCTAssertEqual(pfn, 1)
              XCTAssertEqual(pwt, .lengthDelimited)
              var st = try p.readSubmessage()
              var sName = ""
              var sArgs: [Data] = []
              var sOpts: [String: Data] = [:]
              while let (stfn, stwt) = try st.nextTag() {
                switch stfn {
                case 1: sName = try st.readString()
                case 2: try sArgs.append(st.readBytes())
                case 3:
                  var entry = try st.readSubmessage()
                  var k = ""
                  var v = Data()
                  while let (efn, ewt) = try entry.nextTag() {
                    if efn == 1 { k = try entry.readString() }
                    else if efn == 2 { v = try entry.readBytes() }
                    else { try entry.skip(wireType: ewt) }
                  }
                  sOpts[k] = v
                default: try st.skip(wireType: stwt)
                }
              }
              seenStageNames.append(sName)
              if sName == "collection_group" {
                XCTAssertEqual(sArgs.count, 2)
                XCTAssertEqual(sArgs[0], Data([0x2A, 0x00])) // field 5 empty reference_value
              }
              if sName == "aggregate" {
                XCTAssertEqual(sArgs.count, 2)
                sawAggEmptyGroupsBytes = sArgs[1]
              }
              if sName == "add_fields" {
                sawPipeValueTag21Depth = try countNestedPipelineTag21(sArgs[0])
              }
              if sName == "find_nearest" {
                XCTAssertEqual(sArgs.count, 3)
                // distance_field option must encode field_reference_value (tag 19 -> 0x9A 0x01)
                XCTAssertEqual(
                  sOpts["distance_field"],
                  Data([0x9A, 0x01, 0x04] + Array("dist".utf8))
                )
                // limit option must encode integer_value (tag 2 -> 0x10 0x05)
                XCTAssertEqual(sOpts["limit"], Data([0x10, 0x05]))
              }
              if sName == "insert" {
                XCTAssertTrue(sArgs.isEmpty)
                XCTAssertEqual(
                  sOpts["collection"],
                  Data([0x2A, 0x08] + Array("/archive".utf8))
                )
                XCTAssertEqual(
                  sOpts["document_id"],
                  Data([0x9A, 0x01, 0x06] + Array("doc_id".utf8))
                )
              }
            }
          } else {
            try sp.skip(wireType: swt)
          }
        }
      case 6:
        XCTAssertEqual(wt, .lengthDelimited)
        let rawTxOpts = try r.readBytes()
        XCTAssertEqual(rawTxOpts, Data([0x1A, 0x02, 0x10, 0x01]))
        sawNewTxOptimistic = true
      case 9:
        XCTAssertEqual(wt, .varint)
        sawAutoCommit = try r.readBool()
      default:
        XCTFail("Unexpected top-level field \(fn)")
      }
    }

    XCTAssertEqual(
      seenStageNames,
      [
        "collection_group",
        "add_fields",
        "add_window_fields",
        "find_nearest",
        "aggregate",
        "insert",
        "upsert",
      ]
    )
    // Empty MapValue inside Value is tag 6 (0x32) + len 0 (0x00)
    XCTAssertEqual(sawAggEmptyGroupsBytes, Data([0x32, 0x00]))
    // Two nested pipeline_value (tag 21) layers inside add_fields (innerPipe2 -> innerPipe3)
    XCTAssertEqual(sawPipeValueTag21Depth, 2)
    XCTAssertTrue(sawNewTxOptimistic)
    XCTAssertTrue(sawAutoCommit)
  }

  // MARK: - Probe Group H: QueryToPipelineConverter Edge Cases

  func testQueryToPipelineConverterMixedCursorsNotInOrAndLimitToLast() throws {
    // 1. Multi-field mixed ASC/DESC cursors: orderBy("a", asc), orderBy("b", desc)
    //    with startAt, startAfter, endAt, endBefore
    func cursorStage(isEnd: Bool, inclusive: Bool) throws -> PipelineValue {
      let b = Bound(position: [.integer(1), .integer(20)], inclusive: inclusive)
      let q = Query(
        path: ResourcePath(["col"]),
        orderBy: [
          OrderBy(field: FieldPath(["a"]), direction: .ascending),
          OrderBy(field: FieldPath(["b"]), direction: .descending),
        ],
        startAt: isEnd ? nil : b,
        endAt: isEnd ? b : nil
      )
      let stages = try QueryToPipelineConverter.convert(q, databaseID: dbID)
      // stages: [0]=collection, [1]=where(and(exists a, exists b)), [2]=where(cursor), [3]=sort
      return stages[2].args[0]
    }

    // startAt([1, 20]): a > 1 OR (a == 1 AND b <= 20)
    XCTAssertEqual(
      try cursorStage(isEnd: false, inclusive: true),
      .function(
        name: "or",
        args: [
          .function(name: "greater_than", args: [.fieldReference("a"), .value(.integer(1))]),
          .function(
            name: "and",
            args: [
              .function(name: "equal", args: [.fieldReference("a"), .value(.integer(1))]),
              .function(
                name: "less_than_or_equal",
                args: [.fieldReference("b"), .value(.integer(20))]
              ),
            ]
          ),
        ]
      )
    )
    // startAfter([1, 20]): a > 1 OR (a == 1 AND b < 20)
    XCTAssertEqual(
      try cursorStage(isEnd: false, inclusive: false),
      .function(
        name: "or",
        args: [
          .function(name: "greater_than", args: [.fieldReference("a"), .value(.integer(1))]),
          .function(
            name: "and",
            args: [
              .function(name: "equal", args: [.fieldReference("a"), .value(.integer(1))]),
              .function(name: "less_than", args: [.fieldReference("b"), .value(.integer(20))]),
            ]
          ),
        ]
      )
    )
    // endAt([1, 20]): a < 1 OR (a == 1 AND b >= 20)
    XCTAssertEqual(
      try cursorStage(isEnd: true, inclusive: true),
      .function(
        name: "or",
        args: [
          .function(name: "less_than", args: [.fieldReference("a"), .value(.integer(1))]),
          .function(
            name: "and",
            args: [
              .function(name: "equal", args: [.fieldReference("a"), .value(.integer(1))]),
              .function(
                name: "greater_than_or_equal",
                args: [.fieldReference("b"), .value(.integer(20))]
              ),
            ]
          ),
        ]
      )
    )
    // endBefore([1, 20]): a < 1 OR (a == 1 AND b > 20)
    XCTAssertEqual(
      try cursorStage(isEnd: true, inclusive: false),
      .function(
        name: "or",
        args: [
          .function(name: "less_than", args: [.fieldReference("a"), .value(.integer(1))]),
          .function(
            name: "and",
            args: [
              .function(name: "equal", args: [.fieldReference("a"), .value(.integer(1))]),
              .function(name: "greater_than", args: [.fieldReference("b"), .value(.integer(20))]),
            ]
          ),
        ]
      )
    )

    // 2. notIn + orderBy on SAME field: notIn omits exists, orderBy emits exists(x)!
    let notInOrderQ = Query(
      path: ResourcePath(["col"]),
      filters: [.field(FieldPath(["x"]), .notIn, .array([.integer(1), .integer(2)]))],
      orderBy: [OrderBy(field: FieldPath(["x"]), direction: .descending)]
    )
    let notInOrderStages = try QueryToPipelineConverter.convert(notInOrderQ, databaseID: dbID)
    XCTAssertEqual(
      notInOrderStages[1],
      PipelineStage(
        name: "where",
        args: [
          .function(
            name: "not_equal_any",
            args: [.fieldReference("x"), .value(.array([.integer(1), .integer(2)]))]
          ),
        ]
      )
    )
    XCTAssertEqual(
      notInOrderStages[2],
      PipelineStage(name: "where", args: [.function(name: "exists", args: [.fieldReference("x")])])
    )

    // 3. OR composite filter with `in` and `arrayContainsAny`
    let orInArrQ = Query(
      path: ResourcePath(["col"]),
      filters: [
        .or([
          .field(FieldPath(["k"]), .in, .array([.string("a"), .string("b")])),
          .field(FieldPath(["tags"]), .arrayContainsAny, .array([.string("x")])),
        ]),
      ]
    )
    let orInArrStages = try QueryToPipelineConverter.convert(orInArrQ, databaseID: dbID)
    XCTAssertEqual(
      orInArrStages[1],
      PipelineStage(
        name: "where",
        args: [
          .function(
            name: "or",
            args: [
              .function(
                name: "and",
                args: [
                  .function(name: "exists", args: [.fieldReference("k")]),
                  .function(
                    name: "equal_any",
                    args: [.fieldReference("k"), .value(.array([.string("a"), .string("b")]))]
                  ),
                ]
              ),
              .function(
                name: "and",
                args: [
                  .function(name: "exists", args: [.fieldReference("tags")]),
                  .function(
                    name: "array_contains_any",
                    args: [.fieldReference("tags"), .value(.array([.string("x")]))]
                  ),
                ]
              ),
            ]
          ),
        ]
      )
    )

    // 4. limit(toLast:) with BOTH startAt + endAt and mixed ASC/DESC orderBy
    let limitLastBoundsQ = Query(
      path: ResourcePath(["col"]),
      orderBy: [
        OrderBy(field: FieldPath(["a"]), direction: .ascending),
        OrderBy(field: FieldPath(["b"]), direction: .descending),
      ],
      limit: 3,
      limitType: .last,
      startAt: Bound(position: [.integer(1), .integer(50)], inclusive: true),
      endAt: Bound(position: [.integer(5), .integer(10)], inclusive: false)
    )
    let llStages = try QueryToPipelineConverter.convert(limitLastBoundsQ, databaseID: dbID)
    XCTAssertEqual(
      llStages.map(\.name),
      ["collection", "where", "where", "where", "sort", "limit", "sort"]
    )
    // First sort must reverse (a desc, b asc, __name__ asc); second restores (a asc, b desc,
    // __name__ desc)
    XCTAssertEqual(
      llStages[4].args,
      [
        .mapFromStrings([
          "direction": .value(.string("descending")),
          "expression": .fieldReference("a"),
        ]),
        .mapFromStrings([
          "direction": .value(.string("ascending")),
          "expression": .fieldReference("b"),
        ]),
        .mapFromStrings([
          "direction": .value(.string("ascending")),
          "expression": .fieldReference("__name__"),
        ]),
      ]
    )
    XCTAssertEqual(llStages[5], PipelineStage(name: "limit", args: [.value(.integer(3))]))
    XCTAssertEqual(
      llStages[6].args,
      [
        .mapFromStrings([
          "direction": .value(.string("ascending")),
          "expression": .fieldReference("a"),
        ]),
        .mapFromStrings([
          "direction": .value(.string("descending")),
          "expression": .fieldReference("b"),
        ]),
        .mapFromStrings([
          "direction": .value(.string("descending")),
          "expression": .fieldReference("__name__"),
        ]),
      ]
    )

    // 5. limit(toLast:) with inequality filter but NO explicit orderBy MUST still throw
    // invalidArgument
    let badLimitLastWithFilter = Query(
      path: ResourcePath(["col"]),
      filters: [.field(FirestoreCore.FieldPath(["a"]), .greaterThan, .integer(0))],
      limit: 2,
      limitType: .last
    )
    XCTAssertThrowsError(try QueryToPipelineConverter.convert(
      badLimitLastWithFilter,
      databaseID: dbID
    ))
  }

  // MARK: - Probe Group I: Quadruple(int64:) and Quadruple(double:) C++ Differential Oracle

  func testQuadrupleInt64AndDoubleConstructorsMatchCppOracleBitForBit() {
    // Golden vectors dumped directly from origin/main C++ util::Quadruple(int64_t).
    let int64Vectors: [(Int64, Bool, UInt32, UInt64, UInt64)] = [
      (0, false, 0, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000),
      (1, false, 2_147_483_647, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000),
      (-1, true, 2_147_483_647, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000),
      (2, false, 2_147_483_648, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000),
      (-2, true, 2_147_483_648, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000),
      (3, false, 2_147_483_648, 0x8000_0000_0000_0000, 0x0000_0000_0000_0000),
      (-3, true, 2_147_483_648, 0x8000_0000_0000_0000, 0x0000_0000_0000_0000),
      (42, false, 2_147_483_652, 0x5000_0000_0000_0000, 0x0000_0000_0000_0000),
      (-42, true, 2_147_483_652, 0x5000_0000_0000_0000, 0x0000_0000_0000_0000),
      (Int64(Int32.max), false, 2_147_483_677, 0xFFFF_FFFC_0000_0000, 0x0000_0000_0000_0000),
      (Int64(Int32.min), true, 2_147_483_678, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000),
      (9_007_199_254_740_992, false, 2_147_483_700, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000),
      (9_007_199_254_740_993, false, 2_147_483_700, 0x0000_0000_0000_0800, 0x0000_0000_0000_0000),
      (-9_007_199_254_740_992, true, 2_147_483_700, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000),
      (-9_007_199_254_740_993, true, 2_147_483_700, 0x0000_0000_0000_0800, 0x0000_0000_0000_0000),
      (Int64.max - 1, false, 2_147_483_709, 0xFFFF_FFFF_FFFF_FFF8, 0x0000_0000_0000_0000),
      (Int64.max, false, 2_147_483_709, 0xFFFF_FFFF_FFFF_FFFC, 0x0000_0000_0000_0000),
      (Int64.min + 1, true, 2_147_483_709, 0xFFFF_FFFF_FFFF_FFFC, 0x0000_0000_0000_0000),
      (Int64.min, true, 2_147_483_710, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000),
    ]
    for (x, neg, exp, hi, lo) in int64Vectors {
      let q = Quadruple(int64: x)
      XCTAssertEqual(q.negative, neg, "int64(\(x)) negative")
      XCTAssertEqual(q.exponent, exp, "int64(\(x)) exponent")
      XCTAssertEqual(q.mantissaHi, hi, "int64(\(x)) mantissaHi")
      XCTAssertEqual(q.mantissaLo, lo, "int64(\(x)) mantissaLo")
    }

    // Golden vectors dumped directly from origin/main C++ util::Quadruple(double).
    let doubleVectors: [(UInt64, Bool, UInt32, UInt64, UInt64, UInt64)] = [
      (
        0x0000_0000_0000_0000,
        false,
        0,
        0x0000_0000_0000_0000,
        0x0000_0000_0000_0000,
        0x0000_0000_0000_0000
      ),
      (
        0x8000_0000_0000_0000,
        true,
        0,
        0x0000_0000_0000_0000,
        0x0000_0000_0000_0000,
        0x8000_0000_0000_0000
      ),
      (
        0x0000_0000_0000_0001,
        false,
        2_147_482_573,
        0x0000_0000_0000_0000,
        0x0000_0000_0000_0000,
        0x0000_0000_0000_0001
      ),
      (
        0x8000_0000_0000_0001,
        true,
        2_147_482_573,
        0x0000_0000_0000_0000,
        0x0000_0000_0000_0000,
        0x8000_0000_0000_0001
      ),
      (
        0x000F_FFFF_FFFF_FFFF,
        false,
        2_147_482_624,
        0xFFFF_FFFF_FFFF_E000,
        0x0000_0000_0000_0000,
        0x000F_FFFF_FFFF_FFFF
      ),
      (
        0x0010_0000_0000_0000,
        false,
        2_147_482_625,
        0x0000_0000_0000_0000,
        0x0000_0000_0000_0000,
        0x0010_0000_0000_0000
      ),
      (
        0x3FF0_0000_0000_0000,
        false,
        2_147_483_647,
        0x0000_0000_0000_0000,
        0x0000_0000_0000_0000,
        0x3FF0_0000_0000_0000
      ),
      (
        0xBFF0_0000_0000_0000,
        true,
        2_147_483_647,
        0x0000_0000_0000_0000,
        0x0000_0000_0000_0000,
        0xBFF0_0000_0000_0000
      ),
      (
        0x3FF1_9999_9999_999A,
        false,
        2_147_483_647,
        0x1999_9999_9999_A000,
        0x0000_0000_0000_0000,
        0x3FF1_9999_9999_999A
      ),
      (
        0x4340_0000_0000_0000,
        false,
        2_147_483_700,
        0x0000_0000_0000_0000,
        0x0000_0000_0000_0000,
        0x4340_0000_0000_0000
      ),
      (
        0x43E0_0000_0000_0000,
        false,
        2_147_483_710,
        0x0000_0000_0000_0000,
        0x0000_0000_0000_0000,
        0x43E0_0000_0000_0000
      ),
      (
        0xC3E0_0000_0000_0000,
        true,
        2_147_483_710,
        0x0000_0000_0000_0000,
        0x0000_0000_0000_0000,
        0xC3E0_0000_0000_0000
      ),
      (
        0x7FEF_FFFF_FFFF_FFFF,
        false,
        2_147_484_670,
        0xFFFF_FFFF_FFFF_F000,
        0x0000_0000_0000_0000,
        0x7FEF_FFFF_FFFF_FFFF
      ),
      (
        0xFFEF_FFFF_FFFF_FFFF,
        true,
        2_147_484_670,
        0xFFFF_FFFF_FFFF_F000,
        0x0000_0000_0000_0000,
        0xFFEF_FFFF_FFFF_FFFF
      ),
      (
        0x7FF0_0000_0000_0000,
        false,
        4_294_967_295,
        0x0000_0000_0000_0000,
        0x0000_0000_0000_0000,
        0x7FF0_0000_0000_0000
      ),
      (
        0xFFF0_0000_0000_0000,
        true,
        4_294_967_295,
        0x0000_0000_0000_0000,
        0x0000_0000_0000_0000,
        0xFFF0_0000_0000_0000
      ),
      (
        0x7FF8_0000_0000_0000,
        false,
        4_294_967_295,
        0x8000_0000_0000_0000,
        0x0000_0000_0000_0000,
        0x7FF8_0000_0000_0000
      ),
      (
        0xFFF8_0000_0000_0000,
        false,
        4_294_967_295,
        0x8000_0000_0000_0000,
        0x0000_0000_0000_0000,
        0x7FF8_0000_0000_0000
      ),
      (
        0x7FF8_0000_0000_0001,
        false,
        4_294_967_295,
        0x8000_0000_0000_0000,
        0x0000_0000_0000_0000,
        0x7FF8_0000_0000_0000
      ),
    ]
    for (bits, neg, exp, hi, lo, rtBits) in doubleVectors {
      let d = Double(bitPattern: bits)
      let q = Quadruple(double: d)
      XCTAssertEqual(q.negative, neg, "double(0x\(String(bits, radix: 16))) negative")
      XCTAssertEqual(q.exponent, exp, "double(0x\(String(bits, radix: 16))) exponent")
      XCTAssertEqual(q.mantissaHi, hi, "double(0x\(String(bits, radix: 16))) mantissaHi")
      XCTAssertEqual(q.mantissaLo, lo, "double(0x\(String(bits, radix: 16))) mantissaLo")
      if q.isNaN {
        XCTAssertTrue(q.doubleValue.isNaN)
      } else {
        XCTAssertEqual(
          q.doubleValue.bitPattern,
          rtBits,
          "doubleValue round-trip for 0x\(String(bits, radix: 16))"
        )
      }
    }
  }

  // MARK: - Probe Group J: Chained __serialized_map__ -> LocalSerializer SQLite Persistence Round-Trip

  func testChainedSerializedMapLocalSerializerSQLiteRoundTripProbe() throws {
    // If RemoteSerializer decodes an outer `__serialized_map__` whose inner MapValue is ITSELF
    // a single-key `{"__serialized_map__": bytes(arbitrary)}`, RemoteSerializer returns the raw map
    // `{"__serialized_map__": .bytes(arbitrary)}` (since `allowSerializedWrapper` is `false`).
    // Now persist that exact decoded document into LocalSerializer and read it back!
    let innerCorruptPayload = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    var innerMapW = ProtobufWriter()
    innerMapW.writeMessage(fieldNumber: 1) { entry in
      entry.writeString(fieldNumber: 1, value: "__serialized_map__")
      entry.writeMessage(fieldNumber: 2) { vw in
        vw.writeBytes(fieldNumber: 18, value: innerCorruptPayload, emitDefault: true)
      }
    }
    var outerDocW = ProtobufWriter()
    outerDocW.writeString(
      fieldNumber: 1,
      value: serializer.encodeKey(DocumentKey(canonical: "c/bomb"))
    )
    outerDocW.writeMessage(fieldNumber: 2) { entry in
      entry.writeString(fieldNumber: 1, value: "payload")
      entry.writeMessage(fieldNumber: 2) { vw in
        vw.writeMessage(fieldNumber: 6) { mw in
          mw.writeMessage(fieldNumber: 1) { smEntry in
            smEntry.writeString(fieldNumber: 1, value: "__serialized_map__")
            smEntry.writeMessage(fieldNumber: 2) { svw in
              svw.writeBytes(fieldNumber: 18, value: innerMapW.data, emitDefault: true)
            }
          }
        }
      }
    }

    let decodedFromWire = try serializer.decodeDocumentBytes(outerDocW.data)
    XCTAssertEqual(
      decodedFromWire.data.value(for: FirestoreCore.FieldPath(["payload"])),
      .map([RawUTF8Key("__serialized_map__"): .bytes(innerCorruptPayload)])
    )

    // Persist the decoded document into LocalSerializer (same path SQLitePersistence uses) and read
    // it back!
    let localSer = LocalSerializer(remoteSerializer: serializer)
    let persistedBlob = try localSer.encodeMaybeDocument(decodedFromWire)
    let reloaded = try localSer.decodeMaybeDocument(
      persistedBlob,
      key: decodedFromWire.key,
      state: .found,
      readTime: decodedFromWire.readTime
    )
    XCTAssertEqual(
      reloaded.data,
      decodedFromWire.data,
      "LocalSerializer round-trip must preserve already-decoded documents without re-interpreting __serialized_map__!"
    )
  }

  // MARK: - Probe Group K: Depth-100 End-to-End Across Watch, BatchGet, Pipeline, WriteResponse, SQLite & Public APIs

  func testDepth100EndToEndAcrossAllResponseCodecsSQLiteAndPublicAPIs() throws {
    // Build a 100-logical-depth alternating map/array Document (doc root = 1, 99 nested containers)
    // chunked every 25 levels with __serialized_map__ / __serialized_array__.
    let deepDocBytes = buildChunkedDocumentBytes(
      key: DocumentKey(canonical: "deep/d100"),
      nestedContainerLevels: 99,
      chunkStride: 25,
      leafValue: .string("depth100-ok")
    )

    // 1. Direct decodeDocumentBytes
    let decoded = try serializer.decodeDocumentBytes(deepDocBytes)

    // 2. ListenResponse (WatchChange.documentChange)
    var listenW = ProtobufWriter()
    listenW.writeMessage(fieldNumber: 3) { dc in // document_change
      dc.writePreencodedMessage(fieldNumber: 1, payload: deepDocBytes)
      dc.writeInt32(fieldNumber: 5, value: 1)
    }
    let watchChange = try serializer.decodeListenResponseBytes(listenW.data)
    if case let .documentChange(updatedTargets: _, removedTargets: _, key: _,
                                document: watchDoc) = watchChange {
      XCTAssertEqual(watchDoc?.data, decoded.data)
    } else {
      XCTFail("Expected documentChange from ListenResponse")
    }

    // 3. BatchGetDocumentsResponse
    var batchW = ProtobufWriter()
    batchW.writePreencodedMessage(fieldNumber: 1, payload: deepDocBytes)
    batchW.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(
      Timestamp(seconds: 7, nanoseconds: 0),
      to: &$0
    ) }
    let batchRes = try serializer.decodeBatchGetDocumentsResponseBytes(batchW.data)
    if case let .found(batchDoc) = batchRes {
      XCTAssertEqual(batchDoc.data, decoded.data)
    } else {
      XCTFail("Expected found doc from BatchGetDocumentsResponse")
    }

    // 4. ExecutePipelineResponse
    var pipeRespW = ProtobufWriter()
    pipeRespW.writePreencodedMessage(fieldNumber: 2, payload: deepDocBytes)
    pipeRespW.writeMessage(fieldNumber: 3) { serializer.writeTimestamp(
      Timestamp(seconds: 8, nanoseconds: 0),
      to: &$0
    ) }
    let pipeRes = try serializer.decodeExecutePipelineResponseBytes(pipeRespW.data)
    XCTAssertEqual(pipeRes.results.count, 1)
    XCTAssertEqual(pipeRes.results[0].data, decoded.data)

    // 5. WriteResponse transform_results carrying depth-100 chunked Value (100 nested containers)
    let deepValBytes = buildChunkedValueBytes(
      containerLevels: 100,
      chunkStride: 25,
      leafValue: .integer(777)
    )
    var writeRespW = ProtobufWriter()
    writeRespW.writeMessage(fieldNumber: 3) { wr in
      wr.writeMessage(fieldNumber: 1) { serializer.writeTimestamp(
        Timestamp(seconds: 9, nanoseconds: 0),
        to: &$0
      ) }
      wr.writePreencodedMessage(fieldNumber: 2, payload: deepValBytes)
    }
    let writeResp = try serializer.decodeWriteResponseBytes(writeRespW.data)
    XCTAssertEqual(writeResp.writeResults.count, 1)
    XCTAssertNotNil(writeResp.writeResults[0].transformResults.first ?? nil)

    // 6. Outbound RemoteSerializer.encodeDocumentBytes at depth 100 must NOT stack overflow
    let outboundBytes = try serializer.encodeDocumentBytes(key: decoded.key, data: decoded.data)
    XCTAssertGreaterThan(outboundBytes.count, 500)

    // 7. SQLitePersistence round-trip via LocalStore + WireFieldPredicate
    let dbURL = makeTempDBURL()
    defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }
    let persistence = try SQLitePersistence(fileURL: dbURL)
    defer { persistence.close() }
    let store = LocalStore(
      persistence: persistence,
      initialUser: .unauthenticated,
      databaseID: dbID
    )
    _ = try store.applyRemoteDocuments(
      [decoded],
      snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
    )
    let loaded = try store.executeQuery(Query(path: ResourcePath(["deep"])))
    XCTAssertEqual(loaded.count, 1)
    XCTAssertEqual(loaded[0].data, decoded.data)

    // 8. Public DocumentSnapshot.data() and PipelineResult.data MUST preserve the depth-100 leaf
    // (NOT NSNull!)
    let fsSettings = FirestoreSettings()
    fsSettings.cacheSettings = MemoryCacheSettings()
    let fs = Firestore(projectID: "probe-proj", settings: fsSettings)
    let snap = DocumentSnapshot(
      firestore: fs,
      key: decoded.key,
      document: decoded,
      metadata: SnapshotMetadata(hasPendingWrites: false, isFromCache: false)
    )
    let snapData = try XCTUnwrap(snap.data())
    XCTAssertEqual(walkAlternatingDepthLeaf(snapData, levels: 99) as? String, "depth100-ok")

    let pResult = FirebaseFirestore.PipelineResult(coreResult: pipeRes.results[0], firestore: fs)
    XCTAssertEqual(
      walkAlternatingDepthLeaf(pResult.data as [String: Any], levels: 99) as? String,
      "depth100-ok"
    )

    // 9. Public UserDataConverter.parseSetData: depth 100 passes, depth 101 throws invalidArgument
    var dict99: [String: Any] = ["leaf": "ok"]
    for _ in 0 ..< 99 {
      dict99 = ["k": dict99]
    }
    XCTAssertNoThrow(try UserDataConverter.parseSetData(dict99, databaseID: dbID))
    let dict100: [String: Any] = ["k": dict99]
    XCTAssertThrowsError(try UserDataConverter.parseSetData(dict100, databaseID: dbID))
  }

  private func buildChunkedDocumentBytes(key: DocumentKey,
                                         nestedContainerLevels: Int,
                                         chunkStride: Int,
                                         leafValue: FirestoreValue) -> Data {
    var docW = ProtobufWriter()
    docW.writeString(fieldNumber: 1, value: serializer.encodeKey(key))
    docW.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(
      Timestamp(seconds: 5, nanoseconds: 0),
      to: &$0
    ) }
    docW.writeMessage(fieldNumber: 2) { entry in
      entry.writeString(fieldNumber: 1, value: "root")
      entry.writePreencodedMessage(
        fieldNumber: 2,
        payload: buildChunkedValueBytes(
          containerLevels: nestedContainerLevels,
          chunkStride: chunkStride,
          leafValue: leafValue
        )
      )
    }
    return docW.data
  }

  private func buildChunkedValueBytes(containerLevels: Int,
                                      chunkStride: Int,
                                      leafValue: FirestoreValue) -> Data {
    var inner = (try? serializer.encodeValueBytes(leafValue)) ?? Data()
    for level in stride(from: containerLevels, through: 1, by: -1) {
      let isArray = (level % 2 == 0)
      let shouldChunk = (level % chunkStride == 0)
      if isArray {
        var arrW = ProtobufWriter()
        arrW.writePreencodedMessage(fieldNumber: 1, payload: inner)
        if shouldChunk {
          var valW = ProtobufWriter()
          valW.writeMessage(fieldNumber: 6) { mw in
            mw.writeMessage(fieldNumber: 1) { entry in
              entry.writeString(fieldNumber: 1, value: "__serialized_array__")
              entry.writeMessage(fieldNumber: 2) { vw in
                vw.writeBytes(fieldNumber: 18, value: arrW.data, emitDefault: true)
              }
            }
          }
          inner = valW.data
        } else {
          var valW = ProtobufWriter()
          valW.writePreencodedMessage(fieldNumber: 9, payload: arrW.data)
          inner = valW.data
        }
      } else {
        var mapW = ProtobufWriter()
        mapW.writeMessage(fieldNumber: 1) { entry in
          entry.writeString(fieldNumber: 1, value: "n")
          entry.writePreencodedMessage(fieldNumber: 2, payload: inner)
        }
        if shouldChunk {
          var valW = ProtobufWriter()
          valW.writeMessage(fieldNumber: 6) { mw in
            mw.writeMessage(fieldNumber: 1) { entry in
              entry.writeString(fieldNumber: 1, value: "__serialized_map__")
              entry.writeMessage(fieldNumber: 2) { vw in
                vw.writeBytes(fieldNumber: 18, value: mapW.data, emitDefault: true)
              }
            }
          }
          inner = valW.data
        } else {
          var valW = ProtobufWriter()
          valW.writePreencodedMessage(fieldNumber: 6, payload: mapW.data)
          inner = valW.data
        }
      }
    }
    return inner
  }

  private func walkAlternatingDepthLeaf(_ rootDict: [String: Any], levels: Int) -> Any? {
    var cur: Any? = rootDict["root"]
    for level in 1 ... levels {
      if level % 2 == 0 {
        cur = (cur as? [Any])?.first
      } else {
        cur = (cur as? [String: Any])?["n"]
      }
    }
    return cur
  }

  // MARK: - Probe Group L: FirestoreEncoder & FirestoreDecoder All BSON Types Round-Trip

  private struct AllBSONModel: Codable, Equatable {
    let minKey: MinKey
    let maxKey: MaxKey
    let i32Min: Int32Value
    let i32Max: Int32Value
    let decNaN: Decimal128Value
    let decNegZero: Decimal128Value
    let decSubnormal: Decimal128Value
    let decMax: Decimal128Value
    let oid: BSONObjectId
    let btsMax: BSONTimestamp
    let regex: RegexValue
    let blobSub0: Blob
    let blobSub4: Blob
    let vec: FirebaseFirestore.VectorValue
  }

  func testFirestoreEncoderDecoderAllBSONTypesRoundTrip() throws {
    let model = AllBSONModel(
      minKey: MinKey(),
      maxKey: MaxKey(),
      i32Min: Int32Value(Int32.min),
      i32Max: Int32Value(Int32.max),
      decNaN: Decimal128Value("NaN"),
      decNegZero: Decimal128Value("-0"),
      decSubnormal: Decimal128Value("1e-6176"),
      decMax: Decimal128Value("9.999999999999999999999999999999999e6144"),
      oid: BSONObjectId("507f1f77bcf86cd799439011"),
      btsMax: BSONTimestamp(seconds: UInt32.max, increment: UInt32.max),
      regex: RegexValue(pattern: "^foo.*bar$", options: "ims"),
      blobSub0: Blob(bytes: Data([0x01, 0x02, 0x03])),
      blobSub4: Blob(bsonBinary: Data([0xDE, 0xAD, 0xBE, 0xEF]), subtype: 4),
      vec: FirebaseFirestore.VectorValue([1.5, -2.25, 0.0])
    )
    let encoded = try Firestore.Encoder().encode(model)
    let parsed = try UserDataConverter.parseSetData(encoded, databaseID: dbID)
    // Verify wire bytes round-trip through RemoteSerializer
    let wireBytes = try serializer.encodeDocumentBytes(
      key: DocumentKey(canonical: "bson/doc1"),
      data: parsed.data
    )
    let wireDecoded = try serializer.decodeDocumentBytes(wireBytes)
    let fsSettings = FirestoreSettings()
    fsSettings.cacheSettings = MemoryCacheSettings()
    let fs = Firestore(projectID: "probe-proj", settings: fsSettings)
    let snap = DocumentSnapshot(
      firestore: fs,
      key: wireDecoded.key,
      document: wireDecoded,
      metadata: SnapshotMetadata(hasPendingWrites: false, isFromCache: false)
    )
    let decodedModel = try snap.data(as: AllBSONModel.self)
    XCTAssertEqual(decodedModel, model)
    XCTAssertEqual(decodedModel.blobSub0.subtype, 0)
    XCTAssertEqual(decodedModel.blobSub4.subtype, 4)
    XCTAssertEqual(decodedModel.btsMax.seconds, UInt32.max)
    XCTAssertEqual(decodedModel.btsMax.increment, UInt32.max)

    // Verify plain Data decodes into Blob(subtype: 0)
    struct PlainBlobBox: Codable { let b: Blob }
    let fromRawData = try Firestore.Decoder().decode(
      PlainBlobBox.self,
      from: ["b": Data([0xAA, 0xBB])]
    )
    XCTAssertEqual(fromRawData.b.subtype, 0)
    XCTAssertEqual(fromRawData.b.bytes, Data([0xAA, 0xBB]))
  }

  // MARK: - Probe Group M: Public Pipeline API -> Core Stages -> Raw Protobuf Wire Golden

  func testPublicPipelineAPIStagesRawProtobufWireGolden() throws {
    let fsSettings = FirestoreSettings()
    fsSettings.cacheSettings = MemoryCacheSettings()
    let fs = Firestore(projectID: "probe-proj", settings: fsSettings)

    // 1. collectionGroup + aggregate(empty groups) + addWindowFields + findNearest + subquery
    let subPipeline = fs.pipeline()
      .collection("reviews")
      .where(Field("bookId").equal(Variable("outerId")))
      .select([Field("stars")])

    let fullPipeline = fs.pipeline()
      .collectionGroup("books")
      .define([Field("id").as("outerId")])
      .addFields([subPipeline.toArrayExpression().as("reviews")])
      .findNearest(
        field: Field("embedding"),
        vectorValue: FirebaseFirestore.VectorValue([0.5, 0.5]),
        distanceMeasure: .cosine,
        limit: 5,
        distanceField: "dist"
      )
      .addWindowFields(
        window: WindowSpec()
          .partition(["genre"])
          .sort(Field("ts").ascending())
          .range(preceding: 7, following: .current, unit: TimeUnit.day),
        fields: [
          Rank().as("r"),
          Field("price").sum().as("rollingSum"),
        ]
      )
      .aggregate([Field("price").average().as("avgPrice")])

    let sp = try fullPipeline.buildStructuredPipeline(databaseID: dbID)
    XCTAssertEqual(
      sp.stages.map(\.name),
      ["collection_group", "let", "add_fields", "find_nearest", "add_window_fields", "aggregate"]
    )
    // Verify aggregate emits 2 args with empty groups map (args[1] == .map([:]))
    XCTAssertEqual(sp.stages[5].args.count, 2)
    XCTAssertEqual(sp.stages[5].args[1], PipelineValue.map([:]))
    // Verify collection_group emits args[0] == .referencePath("") (wire tag 5)
    XCTAssertEqual(sp.stages[0].args, [.referencePath(""), .value(.string("books"))])

    // Encode raw ExecutePipelineRequest with isAtomic: true for DML upsert
    let dmlPipeline = fs.pipeline()
      .literals(["k": "v"])
      .upsert(collectionPath: "out", documentIdExpression: Constant("doc1"))
    let dmlSP = try dmlPipeline.buildStructuredPipeline(databaseID: dbID)
    let dmlBytes = try serializer.encodeExecutePipelineRequestBytes(
      dmlSP,
      options: ExecutePipelineOptions(isAtomic: true)
    )
    // Walk raw protobuf wire tags to verify field 6 (new_transaction -> read_write(3) ->
    // OPTIMISTIC(1)) + field 9 (auto_commit_transaction=true)
    var reader = ProtobufReader(dmlBytes)
    var sawNewTxOptimistic = false
    var sawAutoCommit = false
    while let (fn, wt) = try reader.nextTag() {
      switch fn {
      case 6:
        XCTAssertEqual(wt, .lengthDelimited)
        var txOpts = try reader.readSubmessage()
        while let (tfn, twt) = try txOpts.nextTag() {
          if tfn == 3 {
            XCTAssertEqual(twt, .lengthDelimited)
            var rw = try txOpts.readSubmessage()
            while let (rfn, rwt) = try rw.nextTag() {
              if rfn == 2 {
                XCTAssertEqual(rwt, .varint)
                sawNewTxOptimistic = try (rw.readInt32() == 1)
              } else {
                try rw.skip(wireType: rwt, fieldNumber: rfn)
              }
            }
          } else {
            try txOpts.skip(wireType: twt, fieldNumber: tfn)
          }
        }
      case 9:
        XCTAssertEqual(wt, .varint)
        sawAutoCommit = try reader.readBool()
      default:
        try reader.skip(wireType: wt, fieldNumber: fn)
      }
    }
    XCTAssertTrue(
      sawNewTxOptimistic,
      "isAtomic:true must encode TransactionOptions.read_write.concurrency_mode=OPTIMISTIC(1)"
    )
    XCTAssertTrue(
      sawAutoCommit,
      "isAtomic:true must encode ExecutePipelineRequest.auto_commit_transaction=true (field 9)"
    )
  }
}
