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

final class BSONQuadrupleAndIndexTests: XCTestCase {
  // MARK: - Helpers

  private static func exactlyRepresentableIntegers() -> [Int64] {
    var base: [Int64] = [0, 255, 12345, 1_000_000_007, 0x7FFF_FFFF, 1 << 53]
    for shift in 0 ..< 53 {
      let p = Int64(1) << shift
      base.append(p)
      base.append(p | 1)
      base.append(p - 1)
    }
    var result: [Int64] = []
    result.reserveCapacity(base.count * 2)
    for v in base {
      result.append(v)
      result.append(-v)
    }
    return result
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

  // MARK: - Quadruple Exact 128-Bit Mantissa / 32-Bit Exponent Tests

  func testQuadrupleInt64MatchesDoubleAndRoundTrips() {
    for v in Self.exactlyRepresentableIntegers() {
      let qInt = Quadruple(int64: v)
      let qDbl = Quadruple(double: Double(v))
      XCTAssertEqual(qInt.rawCompare(qDbl), 0, "Quadruple(int64: \(v)) != Quadruple(double:)")
      XCTAssertEqual(qInt.doubleValue, Double(v), "doubleValue mismatch for \(v)")
    }
  }

  func testQuadrupleInt64AndInt32ExtremesAndOrdering() {
    let max64 = Int64.max
    let min64 = Int64.min
    // Conversion to double truncates mantissa towards zero.
    XCTAssertEqual(Quadruple(int64: min64).doubleValue, Darwin.scalbn(-1.0, 63))
    XCTAssertEqual(
      Quadruple(int64: max64).doubleValue,
      Darwin.scalbn(1.0, 63) - Darwin.scalbn(1.0, 63 - 53)
    )
    XCTAssertEqual(
      Quadruple(int64: min64 + 1).doubleValue,
      -(Darwin.scalbn(1.0, 63) - Darwin.scalbn(1.0, 63 - 53))
    )
    XCTAssertEqual(
      Quadruple.compare(Quadruple(int64: max64 - 1), Quadruple(int64: max64)),
      .ascending
    )
    XCTAssertEqual(
      Quadruple.compare(Quadruple(int64: min64 + 1), Quadruple(int64: min64)),
      .descending
    )

    let ordered: [Int64] = [
      Int64.min, -(Int64(1) << 62) - 1, -(Int64(1) << 62), Int64(Int32.min),
      -3, -2, -1, 0, 1, 2, 3, Int64(Int32.max),
      Int64(1) << 62, (Int64(1) << 62) + 1, Int64.max,
    ]
    for i in 0 ..< ordered.count - 1 {
      XCTAssertEqual(
        Quadruple.compare(Quadruple(int64: ordered[i]), Quadruple(int64: ordered[i + 1])),
        .ascending,
        "\(ordered[i]) should sort before \(ordered[i + 1])"
      )
    }

    for i32 in [Int32.min, -1, 0, 1, Int32.max] {
      XCTAssertEqual(Quadruple(int32: i32), Quadruple(int64: Int64(i32)))
      XCTAssertEqual(Quadruple(int32: i32).doubleValue, Double(i32))
    }
  }

  func testQuadrupleParsedIntegersAndDecimalsMatchExactValues() throws {
    for v in Self.exactlyRepresentableIntegers() {
      let parsed = try XCTUnwrap(Quadruple.parse(String(v)), "Failed to parse \(v)")
      XCTAssertEqual(Quadruple.compare(parsed, Quadruple(int64: v)), .same, "value: \(v)")
    }
    let parsedMax = try XCTUnwrap(Quadruple.parse(String(Int64.max)))
    XCTAssertEqual(Quadruple.compare(parsedMax, Quadruple(int64: Int64.max)), .same)
    let parsedMin = try XCTUnwrap(Quadruple.parse(String(Int64.min)))
    XCTAssertEqual(Quadruple.compare(parsedMin, Quadruple(int64: Int64.min)), .same)

    for s in ["0.5", "1.25", "123.456", "-98765.4321", "1e-10", "6.02214076e23", ".5", "5."] {
      let parsed = try XCTUnwrap(Quadruple.parse(s), "Failed to parse \(s)")
      let expected = try XCTUnwrap(Double(s))
      XCTAssertEqual(
        parsed.doubleValue,
        expected,
        accuracy: abs(expected) * Double.ulpOfOne,
        "doubleValue mismatch for \(s)"
      )
    }

    // Subnormal and extreme Double conversions round-trip cleanly.
    for d in [
      -Double.greatestFiniteMagnitude,
      -Double.leastNormalMagnitude,
      -Double.leastNonzeroMagnitude,
      -0.0,
      0.0,
      Double.leastNonzeroMagnitude,
      Double.leastNormalMagnitude,
      Double.greatestFiniteMagnitude,
    ] {
      XCTAssertEqual(Quadruple(double: d).doubleValue, d)
    }
  }

  func testQuadrupleFullDecimal128ExponentRangeAnd128BitPrecision() throws {
    // IEEE 754 binary128 maxes out at ~1.1897e4932; Quadruple's 32-bit exponent must preserve
    // exact ordering across the entire Decimal128 range 1e-6176..1e+6144 without
    // overflow/underflow.
    let orderedStrings = [
      "NaN",
      "-Infinity",
      "-1e6144",
      "-1e5000",
      "-1e4933",
      "-1e-4933",
      "-1e-5000",
      "-1e-6176",
      "0",
      "1e-6176",
      "1e-5000",
      "1e-4933",
      "1.000000000000000000000000000000001",
      "1.000000000000000000000000000000002",
      "1e4933",
      "1e5000",
      "1e6144",
      "Infinity",
    ]
    let parsed = try orderedStrings.map { try XCTUnwrap(Quadruple.parse($0), "Failed: \($0)") }

    // Verify extreme Decimal128 magnitudes are finite and non-zero.
    XCTAssertFalse(try XCTUnwrap(Quadruple.parse("1e6144")).isInfinite)
    XCTAssertFalse(try XCTUnwrap(Quadruple.parse("-1e6144")).isInfinite)
    XCTAssertFalse(try XCTUnwrap(Quadruple.parse("1e-6176")).isZero)
    XCTAssertFalse(try XCTUnwrap(Quadruple.parse("-1e-6176")).isZero)

    for i in 0 ..< parsed.count {
      XCTAssertEqual(Quadruple.compare(parsed[i], parsed[i]), .same)
      for j in (i + 1) ..< parsed.count {
        XCTAssertEqual(
          Quadruple.compare(parsed[i], parsed[j]),
          .ascending,
          "\(orderedStrings[i]) must be < \(orderedStrings[j])"
        )
        XCTAssertEqual(
          Quadruple.compare(parsed[j], parsed[i]),
          .descending,
          "\(orderedStrings[j]) must be > \(orderedStrings[i])"
        )
      }
    }

    // Binary64 1.1 is 1.1000000000000000888... which is strictly greater than exact decimal 1.1.
    let dec1_1 = try XCTUnwrap(Quadruple.parse("1.1"))
    let dbl1_1 = Quadruple(double: 1.1)
    XCTAssertEqual(Quadruple.compare(dec1_1, dbl1_1), .ascending)
    XCTAssertEqual(
      try Quadruple.compare(XCTUnwrap(Quadruple.parse("1.0")), Quadruple(double: 1.0)),
      .same
    )

    // Raw compare orders -0 < +0 and NaN > +Inf, while Firestore compare orders -0 == +0 and NaN <
    // -Inf.
    let negZero = try XCTUnwrap(Quadruple.parse("-0"))
    let posZero = try XCTUnwrap(Quadruple.parse("0"))
    XCTAssertEqual(negZero.rawCompare(posZero), -1)
    XCTAssertEqual(Quadruple.compare(negZero, posZero), .same)
    XCTAssertEqual(negZero, posZero)
    XCTAssertEqual(negZero.hashValue, posZero.hashValue)
    XCTAssertGreaterThan(Quadruple.nan.rawCompare(Quadruple(double: .infinity)), 0)
    XCTAssertEqual(Quadruple.compare(.nan, Quadruple(double: -.infinity)), .ascending)
  }

  func testQuadrupleStrictParserRejectsNonCanonicalInputs() {
    let invalid = [
      "", " ", " 1.23", "1.23 ", "1 23", "1 23.45",
      "inf", "-inf", "+inf", "INF", "infinity",
      "nan", "-nan", "+nan", "-NaN", "+NaN", "qNaN", "sNaN",
      "abc", "1.23abc", ".", "+", "-", ".e1", "1e", "1e+", "1e-",
      "1e1234567890", // 10 exponent digits exceeds 9-digit cap
      "1.2.3",
    ]
    for s in invalid {
      XCTAssertNil(Quadruple.parse(s), "Quadruple.parse must reject '\(s)'")
    }

    let validSpecials = [
      "NaN",
      "Infinity",
      "+Infinity",
      "-Infinity",
      "0",
      "-0",
      "+0",
      "0e500",
      "1e+3",
    ]
    for s in validSpecials {
      XCTAssertNotNil(Quadruple.parse(s), "Quadruple.parse must accept '\(s)'")
    }
  }

  // MARK: - Strict Weak Ordering & 18-Rank TypeOrder

  func testStrictWeakOrderingAcrossNumbersAndMalformedDecimal128Maps() {
    let universe: [FirestoreValue] = [
      .double(.nan),
      .decimal128("NaN"),
      .double(-.infinity),
      .decimal128("-Infinity"),
      .decimal128("-1e6144"),
      .integer(Int64.min),
      .int32(Int32.min),
      .double(-1.1),
      .decimal128("-1.1"),
      .decimal128("-0"),
      .double(-0.0),
      .integer(0),
      .int32(0),
      .double(0.0),
      .decimal128("0.0"),
      .decimal128("1e-6176"),
      .int32(1),
      .integer(1),
      .double(1.0),
      .decimal128("1"),
      .decimal128("1.1"),
      .double(1.1),
      .integer(Int64.max - 1),
      .integer(Int64.max),
      .decimal128("9223372036854775807"),
      .decimal128("1e6144"),
      .double(.infinity),
      .decimal128("Infinity"),
      // Malformed __decimal128__ maps must classify as normal maps (rank 15), preserving
      // transitivity and antisymmetry against every numeric and map value.
      .decimal128(""),
      .decimal128("abc"),
      .decimal128("inf"),
      .decimal128("-nan"),
      .decimal128(" 1.23 "),
      .decimal128("1e1234567890"),
      .mapFromStrings(["a": .integer(1)]),
    ]

    for malformed in ["", "abc", "inf", "-nan", " 1.23 ", "1e1234567890"] {
      let v = FirestoreValue.decimal128(malformed)
      XCTAssertEqual(v.mapType, .normal, "Malformed '\(malformed)' must be .normal map")
      XCTAssertEqual(v.typeOrderRank, .map)
      XCTAssertFalse(v.isNumericValue)
      XCTAssertFalse(v.isNaNValue)
    }

    // Irreflexivity and antisymmetry across all pairs.
    for i in 0 ..< universe.count {
      XCTAssertEqual(FirestoreValue.compare(universe[i], universe[i]), .same)
      for j in 0 ..< universe.count {
        let ab = FirestoreValue.compare(universe[i], universe[j])
        let ba = FirestoreValue.compare(universe[j], universe[i])
        switch ab {
        case .ascending: XCTAssertEqual(ba, .descending)
        case .same: XCTAssertEqual(ba, .same)
        case .descending: XCTAssertEqual(ba, .ascending)
        }
      }
    }

    // Full O(n^3) transitivity of `<` and `==`.
    for i in 0 ..< universe.count {
      for j in 0 ..< universe.count {
        let ij = FirestoreValue.compare(universe[i], universe[j])
        for k in 0 ..< universe.count {
          let jk = FirestoreValue.compare(universe[j], universe[k])
          let ik = FirestoreValue.compare(universe[i], universe[k])
          if ij == .ascending && (jk == .ascending || jk == .same) {
            XCTAssertEqual(ik, .ascending, "Transitivity failed for (\(i), \(j), \(k))")
          }
          if ij == .same && jk == .ascending {
            XCTAssertEqual(ik, .ascending, "Transitivity failed for (\(i), \(j), \(k))")
          }
          if ij == .same && jk == .same {
            XCTAssertEqual(ik, .same, "Equivalence transitivity failed for (\(i), \(j), \(k))")
          }
        }
      }
    }
  }

  func testAll18TypeOrderRanksStrictlyMonotonic() {
    let db = DatabaseID(projectID: "p", databaseID: "(default)")
    let rankedValues: [(FirestoreValue.TypeOrder, FirestoreValue)] = [
      (.null, .null),
      (.minKey, .minKey()),
      (.boolean, .boolean(false)),
      (.boolean, .boolean(true)),
      (.number, .double(.nan)),
      (.number, .decimal128("-Infinity")),
      (.number, .int32(-10)),
      (.number, .integer(0)),
      (.number, .decimal128("1.1")),
      (.number, .double(1.1)),
      (.number, .decimal128("Infinity")),
      (.timestamp, .timestamp(Timestamp(seconds: 1, nanoseconds: 0))),
      (.bsonTimestamp, .bsonTimestamp(seconds: 1, increment: 1)),
      (.bsonTimestamp, .bsonTimestamp(seconds: 1, increment: 2)),
      (.bsonTimestamp, .bsonTimestamp(seconds: 2, increment: 0)),
      (
        .serverTimestamp,
        .serverTimestamp(localWriteTime: Timestamp(seconds: 1, nanoseconds: 0), previousValue: nil)
      ),
      (.string, .string("a")),
      (.blob, .bytes(Data([0xFF]))),
      (.blob, .bsonBinary(subtype: 1, payload: Data([0x01, 0x02]))),
      (.blob, .bsonBinary(subtype: 1, payload: Data([0x01, 0x03]))),
      (.blob, .bsonBinary(subtype: 128, payload: Data())),
      (
        .reference,
        .reference(DocumentReferenceValue(
          databaseID: db,
          key: DocumentKey(path: ResourcePath(["c", "d"]))
        ))
      ),
      (.bsonObjectId, .bsonObjectId("507f191e810c19729de860ea")),
      (.bsonObjectId, .bsonObjectId("507f191e810c19729de860eb")),
      (.geoPoint, .geoPoint(GeoPoint(latitude: 0, longitude: 0))),
      (.regex, .regex(pattern: "^a", options: "i")),
      (.regex, .regex(pattern: "^a", options: "m")),
      (.regex, .regex(pattern: "^b", options: "i")),
      (.array, .array([.integer(1)])),
      (.vector, .vector(VectorValue([1.0]))),
      (.map, .mapFromStrings(["a": .integer(1)])),
      (.maxKey, .maxKey()),
      (.internalMax, .internalMax),
    ]

    // Verify all 18 raw rank integers 0...17 are represented.
    let distinctRanks = Set(rankedValues.map { $0.0.rawValue })
    XCTAssertEqual(distinctRanks, Set(0 ... 17))

    for (expectedRank, val) in rankedValues {
      XCTAssertEqual(val.typeOrderRank, expectedRank)
      XCTAssertEqual(val.typeOrder, expectedRank.rawValue)
    }

    for i in 0 ..< rankedValues.count {
      for j in (i + 1) ..< rankedValues.count {
        XCTAssertEqual(
          FirestoreValue.compare(rankedValues[i].1, rankedValues[j].1),
          .ascending,
          "Expected \(rankedValues[i].1) < \(rankedValues[j].1)"
        )
      }
    }

    // Type-strict equality distinguishes all 4 numeric representations and signed zero doubles.
    XCTAssertNotEqual(FirestoreValue.int32(1), .integer(1))
    XCTAssertNotEqual(FirestoreValue.integer(1), .double(1.0))
    XCTAssertNotEqual(FirestoreValue.double(1.0), .decimal128("1"))
    XCTAssertNotEqual(FirestoreValue.int32(1), .decimal128("1"))
    XCTAssertNotEqual(FirestoreValue.double(-0.0), .double(0.0))
    XCTAssertEqual(FirestoreValue.double(.nan), .double(.nan))
    XCTAssertEqual(FirestoreValue.decimal128("1.0"), .decimal128("1.00"))
    XCTAssertEqual(FirestoreValue.decimal128("-0"), .decimal128("0"))
    XCTAssertEqual(FirestoreValue.decimal128("NaN"), .decimal128("NaN"))
    XCTAssertEqual(FirestoreValue.compare(.int32(1), .integer(1)), .same)
    XCTAssertEqual(FirestoreValue.compare(.int32(1), .double(1.0)), .same)
    XCTAssertEqual(FirestoreValue.compare(.int32(1), .decimal128("1.0")), .same)
  }

  // MARK: - ObjectValue Atomic Leaf Immutability

  func testObjectValueTreatsAllSpecialBSONMapsAsAtomicLeaves() {
    let specialFields: [String: FirestoreValue] = [
      "min": .minKey(),
      "max": .maxKey(),
      "i32": .int32(42),
      "dec": .decimal128("12.34"),
      "oid": .bsonObjectId("507f191e810c19729de860ea"),
      "ts": .bsonTimestamp(seconds: 100, increment: 2),
      "rx": .regex(pattern: "^foo", options: "i"),
      "bin": .bsonBinary(subtype: 5, payload: Data([1, 2, 3])),
    ]
    var obj = ObjectValue(stringKeyed: specialFields)

    // 1. fieldMask() must emit only the top-level leaf paths and never recurse into reserved keys.
    let expectedMask = Set(specialFields.keys.map { FirestoreCore.FieldPath([$0]) })
    XCTAssertEqual(obj.fieldMask(), expectedMask)

    // 2. value(for:) must NOT traverse inside any special BSON map.
    XCTAssertNil(obj.value(for: FieldPath(["min", "__min__"])))
    XCTAssertNil(obj.value(for: FieldPath(["max", "__max__"])))
    XCTAssertNil(obj.value(for: FieldPath(["i32", "__int__"])))
    XCTAssertNil(obj.value(for: FieldPath(["dec", "__decimal128__"])))
    XCTAssertNil(obj.value(for: FieldPath(["oid", "__oid__"])))
    XCTAssertNil(obj.value(for: FieldPath(["ts", "__request_timestamp__"])))
    XCTAssertNil(obj.value(for: FieldPath(["ts", "__request_timestamp__", "seconds"])))
    XCTAssertNil(obj.value(for: FieldPath(["rx", "__regex__"])))
    XCTAssertNil(obj.value(for: FieldPath(["rx", "__regex__", "pattern"])))
    XCTAssertNil(obj.value(for: FieldPath(["bin", "__binary__"])))

    // 3. delete(at:) on a sub-path inside a special BSON map must be a no-op.
    let snapshotBeforeDelete = obj
    obj.delete(at: FieldPath(["rx", "__regex__"]))
    obj.delete(at: FieldPath(["ts", "__request_timestamp__", "seconds"]))
    obj.delete(at: FieldPath(["dec", "__decimal128__"]))
    XCTAssertEqual(obj, snapshotBeforeDelete)

    // 4. set(_:at:) on a nested sub-path inside a special BSON map replaces the whole leaf cleanly.
    obj.set(.string("new"), at: FieldPath(["rx", "nested"]))
    XCTAssertEqual(
      obj.value(for: FieldPath(["rx"])),
      .mapFromStrings(["nested": .string("new")])
    )
  }

  // MARK: - Target Bounds & Canonical Description

  func testTargetBoundsAndCanonicalDescriptionNormalization() {
    // IndexBoundValue ordering consistency across user MinKey/MaxKey and internal sentinels.
    XCTAssertEqual(IndexBoundValue.compare(.internalMin, .value(.null)), .ascending)
    XCTAssertEqual(IndexBoundValue.compare(.value(.null), .minKey), .ascending)
    XCTAssertEqual(IndexBoundValue.compare(.minKey, .value(.minKey())), .same)
    XCTAssertEqual(IndexBoundValue.compare(.value(.minKey()), .value(.boolean(false))), .ascending)
    XCTAssertEqual(IndexBoundValue.compare(.value(.map([:])), .maxKey), .ascending)
    XCTAssertEqual(IndexBoundValue.compare(.maxKey, .value(.maxKey())), .same)
    XCTAssertEqual(IndexBoundValue.compare(.value(.maxKey()), .internalMax), .ascending)
    XCTAssertEqual(IndexBoundValue.compare(.maxKey, .internalMax), .ascending)

    // Every user value must lie within [typeLowerBound(v), typeUpperBound(v)).
    let db = DatabaseID(projectID: "p", databaseID: "(default)")
    let samples: [FirestoreValue] = [
      .null, .minKey(), .boolean(true), .int32(5), .integer(5), .double(5.0),
      .decimal128("5.0"), .timestamp(Timestamp(seconds: 10, nanoseconds: 0)),
      .bsonTimestamp(seconds: 10, increment: 1),
      .serverTimestamp(localWriteTime: Timestamp(seconds: 10, nanoseconds: 0), previousValue: nil),
      .string("hi"), .bytes(Data([1])), .bsonBinary(subtype: 5, payload: Data([1])),
      .reference(DocumentReferenceValue(
        databaseID: db,
        key: DocumentKey(path: ResourcePath(["a", "b"]))
      )),
      .bsonObjectId("507f191e810c19729de860ea"),
      .geoPoint(GeoPoint(latitude: 1, longitude: 2)),
      .regex(pattern: "a", options: "i"),
      .array([.integer(1)]),
      .vector(VectorValue([1.0])),
      .mapFromStrings(["k": .integer(1)]),
      .maxKey(),
    ]
    for v in samples {
      let lo = IndexBoundValue.typeLowerBound(for: v)
      let hi = IndexBoundValue.typeUpperBound(for: v)
      let cmpLo = IndexBoundValue.compare(lo, .value(v))
      XCTAssertTrue(cmpLo == .ascending || cmpLo == .same, "Lower bound > value for \(v)")
      XCTAssertEqual(
        IndexBoundValue.compare(.value(v), hi),
        .ascending,
        "Upper bound <= value for \(v)"
      )
    }

    // `!=` and `not-in` upper bounds must be `.internalMax` (rank 17) so MaxKey docs are included.
    let idx = FieldIndex(
      indexID: 1,
      collectionGroup: "items",
      segments: [FieldIndexSegment(fieldPath: FieldPath(["k"]), kind: .ascending)]
    )
    let neqTarget = Target(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["k"]), .notEqual, .integer(1))]
    )
    XCTAssertEqual(neqTarget.lowerBound(for: idx), IndexBound(values: [.minKey], inclusive: true))
    XCTAssertEqual(
      neqTarget.upperBound(for: idx),
      IndexBound(values: [.internalMax], inclusive: true)
    )

    // Numerically equal Decimal128 values must produce identical Target canonicalID & hash.
    let t1 = Target(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["v"]), .equal, .decimal128("1.2e3"))]
    )
    let t2 = Target(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["v"]), .equal, .decimal128("1200"))]
    )
    let t3 = Target(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["v"]), .equal, .decimal128("12e2"))]
    )
    XCTAssertEqual(t1, t2)
    XCTAssertEqual(t1, t3)
    XCTAssertEqual(t1.canonicalID, t2.canonicalID)
    XCTAssertEqual(t1.canonicalID, t3.canonicalID)
    XCTAssertEqual(t1.hashValue, t2.hashValue)
    XCTAssertEqual(t1.hashValue, t3.hashValue)

    let tzNeg = Target(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["v"]), .equal, .decimal128("-0.0"))]
    )
    let tzPos = Target(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["v"]), .equal, .decimal128("0"))]
    )
    XCTAssertEqual(tzNeg, tzPos)
    XCTAssertEqual(tzNeg.canonicalID, tzPos.canonicalID)
    XCTAssertEqual(tzNeg.hashValue, tzPos.hashValue)
  }

  // MARK: - FirestoreIndexValueWriter (All 9 BSON Types, Lossy Double Decimal128)

  func testIndexValueWriterEncodesAll18RanksMonotonicallyAndMatchesExpectedBytes() {
    let db = DatabaseID(projectID: "p", databaseID: "(default)")
    let orderedValues: [FirestoreValue] = [
      .null,
      .minKey(),
      .boolean(false),
      .boolean(true),
      .double(.nan),
      .decimal128("-Infinity"),
      .int32(Int32.min),
      .integer(-10),
      .decimal128("-1.5"),
      .integer(0),
      .decimal128("1.5"),
      .int32(42),
      .double(100.5),
      .decimal128("Infinity"),
      .timestamp(Timestamp(seconds: 100, nanoseconds: 0)),
      .bsonTimestamp(seconds: 1, increment: 1),
      .bsonTimestamp(seconds: 1, increment: 2),
      .bsonTimestamp(seconds: 2, increment: 0),
      .serverTimestamp(localWriteTime: Timestamp(seconds: 100, nanoseconds: 0), previousValue: nil),
      .string("abc"),
      .bytes(Data([0xFF])),
      .bsonBinary(subtype: 1, payload: Data([0x01, 0x02])),
      .bsonBinary(subtype: 1, payload: Data([0x01, 0x03])),
      .bsonBinary(subtype: 128, payload: Data()),
      .reference(DocumentReferenceValue(
        databaseID: db,
        key: DocumentKey(path: ResourcePath(["c", "d"]))
      )),
      .bsonObjectId("507f191e810c19729de860ea"),
      .bsonObjectId("507f191e810c19729de860eb"),
      .geoPoint(GeoPoint(latitude: 0, longitude: 0)),
      .regex(pattern: "^a", options: "i"),
      .regex(pattern: "^a", options: "m"),
      .regex(pattern: "^b", options: "i"),
      .array([.integer(1)]),
      .vector(VectorValue([1.0])),
      .mapFromStrings(["a": .integer(1)]),
      .maxKey(),
      .internalMax,
    ]

    let ascBytes = orderedValues.map { IndexByteEncoder.encode($0, descending: false) }
    let descBytes = orderedValues.map { IndexByteEncoder.encode($0, descending: true) }

    for i in 0 ..< orderedValues.count - 1 {
      XCTAssertEqual(
        Self.lexCompare(ascBytes[i], ascBytes[i + 1]),
        .ascending,
        "Ascending index bytes out of order between \(orderedValues[i]) and \(orderedValues[i + 1])"
      )
      XCTAssertEqual(
        Self.lexCompare(descBytes[i], descBytes[i + 1]),
        .descending,
        "Descending index bytes out of order between \(orderedValues[i]) and \(orderedValues[i + 1])"
      )
    }

    // Int32, Int64, Double, and Decimal128 for equal representable values produce identical keys.
    XCTAssertEqual(
      IndexByteEncoder.encode(.int32(42), descending: false),
      IndexByteEncoder.encode(.integer(42), descending: false)
    )
    XCTAssertEqual(
      IndexByteEncoder.encode(.int32(42), descending: false),
      IndexByteEncoder.encode(.double(42.0), descending: false)
    )
    XCTAssertEqual(
      IndexByteEncoder.encode(.int32(42), descending: false),
      IndexByteEncoder.encode(.decimal128("42"), descending: false)
    )
    XCTAssertEqual(
      IndexByteEncoder.encode(.decimal128("NaN"), descending: false),
      IndexByteEncoder.encode(.double(.nan), descending: false)
    )
    XCTAssertEqual(
      IndexByteEncoder.encode(.decimal128("-0"), descending: false),
      IndexByteEncoder.encode(.decimal128("0"), descending: false)
    )

    // Decimal128 overflow saturation matches C++ index_value_writer_test.cc; subnormal
    // underflows map to `Double(0.0)` while preserving strict ordering around zero.
    XCTAssertEqual(
      IndexByteEncoder.encode(.decimal128("1e1000"), descending: false),
      IndexByteEncoder.encode(.decimal128("Infinity"), descending: false)
    )
    XCTAssertEqual(
      IndexByteEncoder.encode(.decimal128("-1e1000"), descending: false),
      IndexByteEncoder.encode(.decimal128("-Infinity"), descending: false)
    )
    XCTAssertEqual(
      IndexByteEncoder.encode(.decimal128("1e-1000"), descending: false),
      IndexByteEncoder.encode(.decimal128("1e-6176"), descending: false)
    )
    XCTAssertEqual(
      Self.lexCompare(
        IndexByteEncoder.encode(.decimal128("-1e-1000"), descending: false),
        IndexByteEncoder.encode(.double(0.0), descending: false)
      ),
      .ascending
    )
    XCTAssertEqual(
      Self.lexCompare(
        IndexByteEncoder.encode(.double(0.0), descending: false),
        IndexByteEncoder.encode(.decimal128("1e-1000"), descending: false)
      ),
      .ascending
    )
    XCTAssertEqual(
      Self.lexCompare(
        IndexByteEncoder.encode(.decimal128("1e-1000"), descending: false),
        IndexByteEncoder.encode(.double(.leastNonzeroMagnitude), descending: false)
      ),
      .ascending
    )

    // Cross-type Int64 / Double / Decimal128 boundary identity and strict monotonicity in both
    // ASC and DESC directions.
    let equalBoundaryPairs: [(FirestoreValue, FirestoreValue)] = [
      (.integer(Int64.max), .decimal128("9223372036854775807")),
      (.integer(Int64.min), .decimal128("-9223372036854775808")),
      (.integer(Int64.min), .double(-9_223_372_036_854_775_808.0)),
      (.integer(Int64.min + 1), .decimal128("-9223372036854775807")),
      (.integer(9_007_199_254_740_993), .decimal128("9007199254740993")),
      (.double(9_223_372_036_854_775_808.0), .decimal128("9223372036854775808")),
      (.double(-1.5), .decimal128("-1.5")),
    ]
    for (lhs, rhs) in equalBoundaryPairs {
      XCTAssertEqual(
        IndexByteEncoder.encode(lhs, descending: false),
        IndexByteEncoder.encode(rhs, descending: false),
        "Equal values \(lhs) and \(rhs) must encode identically (ASC)"
      )
      XCTAssertEqual(
        IndexByteEncoder.encode(lhs, descending: true),
        IndexByteEncoder.encode(rhs, descending: true),
        "Equal values \(lhs) and \(rhs) must encode identically (DESC)"
      )
    }

    let strictlyOrderedBoundaries: [FirestoreValue] = [
      .decimal128("-9223372036854775808.5"),
      .integer(Int64.min),
      .decimal128("-9223372036854775807.5"),
      .integer(Int64.min + 1),
      .decimal128("-18014398509481985.5"),
      .integer(-18_014_398_509_481_985),
      .double(0.3),
      .decimal128("0.3"),
      .decimal128("1.1"),
      .double(1.1),
      .integer(18_014_398_509_481_985),
      .decimal128("18014398509481985.5"),
      .integer(18_014_398_509_481_986),
      .integer(Int64.max),
      .decimal128("9223372036854775807.5"),
      .double(9_223_372_036_854_775_808.0),
    ]
    for i in 0 ..< (strictlyOrderedBoundaries.count - 1) {
      let lhs = strictlyOrderedBoundaries[i]
      let rhs = strictlyOrderedBoundaries[i + 1]
      XCTAssertEqual(
        Self.lexCompare(
          IndexByteEncoder.encode(lhs, descending: false),
          IndexByteEncoder.encode(rhs, descending: false)
        ),
        .ascending,
        "ASC index order violated between \(lhs) and \(rhs)"
      )
      XCTAssertEqual(
        Self.lexCompare(
          IndexByteEncoder.encode(lhs, descending: true),
          IndexByteEncoder.encode(rhs, descending: true)
        ),
        .descending,
        "DESC index order violated between \(lhs) and \(rhs)"
      )
    }

    // Exact byte checks for BSONObjectId (no truncation marker), BSONTimestamp, Regex, MinKey,
    // MaxKey.
    do {
      let actual = IndexByteEncoder.encode(
        .bsonObjectId("507f191e810c19729de860ea"),
        descending: false
      )
      let expected = IndexByteEncoder()
      let enc = expected.forDirection(descending: false)
      enc.writeLong(FirestoreIndexValueWriter.indexTypeBsonObjectID)
      enc.writeBytes(Data("507f191e810c19729de860ea".utf8))
      enc.writeInfinity()
      XCTAssertEqual(actual, expected.encodedData())
    }
    do {
      let actual = IndexByteEncoder.encode(
        .bsonTimestamp(seconds: 123, increment: 456),
        descending: false
      )
      let expected = IndexByteEncoder()
      let enc = expected.forDirection(descending: false)
      enc.writeLong(FirestoreIndexValueWriter.indexTypeBsonTimestamp)
      enc.writeLong((Int64(123) << 32) | Int64(456))
      enc.writeInfinity()
      XCTAssertEqual(actual, expected.encodedData())
    }
    do {
      let actual = IndexByteEncoder.encode(.regex(pattern: "^foo", options: "i"), descending: false)
      let expected = IndexByteEncoder()
      let enc = expected.forDirection(descending: false)
      enc.writeLong(FirestoreIndexValueWriter.indexTypeRegex)
      enc.writeString("^foo")
      enc.writeString("i")
      enc.writeLong(FirestoreIndexValueWriter.notTruncated)
      enc.writeInfinity()
      XCTAssertEqual(actual, expected.encodedData())
    }
    do {
      let actual = IndexByteEncoder.encode(.minKey(), descending: false)
      let bound = IndexByteEncoder()
      FirestoreIndexValueWriter.writeIndexBoundValue(
        .minKey,
        encoder: bound.forDirection(descending: false)
      )
      XCTAssertEqual(actual, bound.encodedData())
    }
    do {
      let actual = IndexByteEncoder.encode(.maxKey(), descending: false)
      let bound = IndexByteEncoder()
      FirestoreIndexValueWriter.writeIndexBoundValue(
        .maxKey,
        encoder: bound.forDirection(descending: false)
      )
      XCTAssertEqual(actual, bound.encodedData())
    }
  }

  // MARK: - Numeric Transforms & LocalStore.computeBaseMutations

  func testBSONNumericTransformsAndBaseMutationPreservation() throws {
    let field = FirestoreCore.FieldPath(["v"])
    let wt = Timestamp(seconds: 100, nanoseconds: 0)

    // Increment combinations
    XCTAssertEqual(
      FieldTransform(fieldPath: field, operation: .increment(.int32(5)))
        .applyToLocalView(previousValue: .int32(10), localWriteTime: wt),
      .int32(15)
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: field, operation: .increment(.int32(1)))
        .applyToLocalView(previousValue: .int32(Int32.max), localWriteTime: wt),
      .int32(Int32.max)
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: field, operation: .increment(.int32(-1)))
        .applyToLocalView(previousValue: .int32(Int32.min), localWriteTime: wt),
      .int32(Int32.min)
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: field, operation: .increment(.integer(5)))
        .applyToLocalView(previousValue: .int32(10), localWriteTime: wt),
      .integer(15)
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: field, operation: .increment(.double(2.5)))
        .applyToLocalView(previousValue: .int32(10), localWriteTime: wt),
      .double(12.5)
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: field, operation: .increment(.integer(1)))
        .applyToLocalView(previousValue: .decimal128("15"), localWriteTime: wt),
      .decimal128("16")
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: field, operation: .increment(.double(2.5)))
        .applyToLocalView(previousValue: .decimal128("20.5"), localWriteTime: wt),
      .decimal128("23")
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: field, operation: .increment(.integer(5)))
        .applyToLocalView(previousValue: .string("not-a-number"), localWriteTime: wt),
      .integer(5)
    )
    // Non-numeric base coerces to Int64(0), matching C++
    // NumericIncrementTransform::ComputeBaseValue.
    XCTAssertEqual(
      FieldTransform(fieldPath: field, operation: .increment(.int32(5)))
        .applyToLocalView(previousValue: .string("not-a-number"), localWriteTime: wt),
      .integer(5)
    )

    // Minimum / maximum winner type preservation & NaN propagation
    XCTAssertEqual(
      FieldTransform(fieldPath: field, operation: .minimum(.integer(15)))
        .applyToLocalView(previousValue: .int32(10), localWriteTime: wt),
      .int32(10)
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: field, operation: .minimum(.integer(5)))
        .applyToLocalView(previousValue: .int32(10), localWriteTime: wt),
      .integer(5)
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: field, operation: .minimum(.double(1.1)))
        .applyToLocalView(previousValue: .decimal128("1.1"), localWriteTime: wt),
      .decimal128("1.1"),
      "Exact 128-bit comparison: Decimal128(1.1) < Double(1.1)"
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: field, operation: .maximum(.double(1.1)))
        .applyToLocalView(previousValue: .decimal128("1.1"), localWriteTime: wt),
      .double(1.1)
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: field, operation: .minimum(.double(.nan)))
        .applyToLocalView(previousValue: .int32(5), localWriteTime: wt),
      .double(.nan)
    )
    XCTAssertEqual(
      FieldTransform(fieldPath: field, operation: .maximum(.integer(5)))
        .applyToLocalView(previousValue: .decimal128("NaN"), localWriteTime: wt),
      .decimal128("NaN")
    )

    // LocalStore.computeBaseMutations must preserve Int32Value base values (not reset to Int64(0)).
    let localStore = LocalStore(memoryEagerGC: true, initialUser: .unauthenticated)
    let key = DocumentKey(path: ResourcePath(["nums", "d1"]))

    // Seed remote document with an Int32Value(10) and Decimal128("15") field.
    let remoteDoc = MutableDocument(
      key: key,
      state: .found,
      version: Timestamp(seconds: 1, nanoseconds: 0),
      readTime: Timestamp(seconds: 1, nanoseconds: 0),
      data: ObjectValue(stringKeyed: ["i32": .int32(10), "d128": .decimal128("15")])
    )
    _ = try localStore.applyRemoteEvent(RemoteEvent(
      snapshotVersion: Timestamp(seconds: 1, nanoseconds: 0),
      targetChanges: [:],
      targetMismatches: [],
      targetMismatchPurposes: [:],
      documentUpdates: [key: remoteDoc],
      resolvedLimboDocuments: []
    ))

    // Apply local increment mutations and verify baseMutations preserve Int32Value and Decimal128.
    let incPatch = Mutation.patch(
      key: key,
      data: ObjectValue(),
      mask: [],
      precondition: .exists(true),
      transforms: [
        FieldTransform(fieldPath: FieldPath(["i32"]), operation: .increment(.int32(5))),
        FieldTransform(fieldPath: FieldPath(["d128"]), operation: .increment(.integer(1))),
      ]
    )
    let writeResult = try localStore.writeLocallyReturningChanges([incPatch], writeTime: wt)
    let batch = try XCTUnwrap(localStore.lookupMutationBatch(writeResult.batchID))
    XCTAssertEqual(batch.baseMutations.count, 1)
    if case let .patch(_, baseData, _, _, _) = batch.baseMutations[0] {
      XCTAssertEqual(baseData.value(for: FieldPath(["i32"])), .int32(10))
      XCTAssertEqual(baseData.value(for: FieldPath(["d128"])), .decimal128("15"))
    } else {
      XCTFail("Expected base patch mutation")
    }
    let updatedDoc = try XCTUnwrap(writeResult.updatedDocs[key])
    XCTAssertEqual(updatedDoc.data.value(for: FieldPath(["i32"])), .int32(15))
    XCTAssertEqual(updatedDoc.data.value(for: FieldPath(["d128"])), .decimal128("16"))
  }

  // MARK: - SQLite Persistence & Composite Index Querying with BSON Values

  func testSQLiteIndexManagerSupportsBSONQueriesAndUnsatisfiableDecimal128NaN() throws {
    let db = DatabaseID(projectID: "proj", databaseID: "(default)")
    let sqlite = try SQLitePersistence(fileURL: nil)
    defer { sqlite.close() }

    let indexManager = SQLiteIndexManager(
      sqlite: sqlite,
      localSerializer: LocalSerializer(remoteSerializer: RemoteSerializer(databaseID: db))
    )
    try indexManager.addFieldIndex(FieldIndex(
      indexID: -1,
      collectionGroup: "items",
      segments: [FieldIndexSegment(fieldPath: FieldPath(["k"]), kind: .ascending)]
    ))

    let docs: [MutableDocument] = [
      MutableDocument(
        key: DocumentKey(path: ResourcePath(["items", "null"])),
        state: .found,
        version: Timestamp(seconds: 1, nanoseconds: 0),
        data: ObjectValue(stringKeyed: ["k": .null])
      ),
      MutableDocument(
        key: DocumentKey(path: ResourcePath(["items", "min"])),
        state: .found,
        version: Timestamp(seconds: 1, nanoseconds: 0),
        data: ObjectValue(stringKeyed: ["k": .minKey()])
      ),
      MutableDocument(
        key: DocumentKey(path: ResourcePath(["items", "nan"])),
        state: .found,
        version: Timestamp(seconds: 1, nanoseconds: 0),
        data: ObjectValue(stringKeyed: ["k": .decimal128("NaN")])
      ),
      MutableDocument(
        key: DocumentKey(path: ResourcePath(["items", "i32"])),
        state: .found,
        version: Timestamp(seconds: 1, nanoseconds: 0),
        data: ObjectValue(stringKeyed: ["k": .int32(5)])
      ),
      MutableDocument(
        key: DocumentKey(path: ResourcePath(["items", "max"])),
        state: .found,
        version: Timestamp(seconds: 1, nanoseconds: 0),
        data: ObjectValue(stringKeyed: ["k": .maxKey()])
      ),
    ]
    try indexManager.updateIndexEntries(for: docs)

    // `k != 5` must skip `null` and include `min`, `nan`, and `max`!
    let neqTarget = Target(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["k"]), .notEqual, .int32(5))],
      orderBy: [OrderBy(field: FieldPath(["k"]), direction: .ascending)]
    )
    let neqKeys = try XCTUnwrap(indexManager.documentsMatchingIndex(for: neqTarget))
    XCTAssertEqual(neqKeys.map(\.path.lastSegment), ["min", "nan", "max"])

    // Canonical NaN range semantics matching Filter.swift & C++ leveldb_index_manager_test.cc:
    // `k < NaN` is unsatisfiable, `k <= NaN` matches NaN, `k > NaN` matches non-NaN numbers,
    // and `k >= NaN` matches all numbers including NaN.
    let nanLtTarget = Target(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["k"]), .lessThan, .decimal128("NaN"))],
      orderBy: [OrderBy(field: FieldPath(["k"]), direction: .ascending)]
    )
    let nanLtKeys = try XCTUnwrap(indexManager.documentsMatchingIndex(for: nanLtTarget))
    XCTAssertEqual(nanLtKeys.map(\.path.lastSegment), [])

    let nanLteTarget = Target(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["k"]), .lessThanOrEqual, .decimal128("NaN"))],
      orderBy: [OrderBy(field: FieldPath(["k"]), direction: .ascending)]
    )
    let nanLteKeys = try XCTUnwrap(indexManager.documentsMatchingIndex(for: nanLteTarget))
    XCTAssertEqual(nanLteKeys.map(\.path.lastSegment), ["nan"])

    let nanGtTarget = Target(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["k"]), .greaterThan, .decimal128("NaN"))],
      orderBy: [OrderBy(field: FieldPath(["k"]), direction: .ascending)]
    )
    let nanGtKeys = try XCTUnwrap(indexManager.documentsMatchingIndex(for: nanGtTarget))
    XCTAssertEqual(nanGtKeys.map(\.path.lastSegment), ["i32"])

    let nanGteTarget = Target(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["k"]), .greaterThanOrEqual, .decimal128("NaN"))],
      orderBy: [OrderBy(field: FieldPath(["k"]), direction: .ascending)]
    )
    let nanGteKeys = try XCTUnwrap(indexManager.documentsMatchingIndex(for: nanGteTarget))
    XCTAssertEqual(nanGteKeys.map(\.path.lastSegment), ["nan", "i32"])
  }

  // MARK: - UserDataReader & UserDataWriter Round-Trips

  func testUserDataReaderAndWriterRoundTripAllNineBSONTypes() throws {
    let dbID = DatabaseID(projectID: "proj", databaseID: "(default)")
    let input: [String: Any] = [
      "min": MinKey(),
      "max": MaxKey(),
      "i32": Int32Value(-123),
      "dec": Decimal128Value("1.23e-4"),
      "oid": BSONObjectId("507f191e810c19729de860ea"),
      "ts": BSONTimestamp(seconds: 10, increment: 20),
      "rx": RegexValue(pattern: "^abc", options: "im"),
      "blob0": Blob(bytes: Data([1, 2, 3])),
      "blob128": Blob(bsonBinary: Data([4, 5, 6]), subtype: 128),
      "badDec": Decimal128Value("not-a-decimal"),
    ]
    let parsed = try UserDataConverter.parseSetData(input, databaseID: dbID)

    XCTAssertEqual(parsed.data.value(for: FieldPath(["min"])), .minKey())
    XCTAssertEqual(parsed.data.value(for: FieldPath(["max"])), .maxKey())
    XCTAssertEqual(parsed.data.value(for: FieldPath(["i32"])), .int32(-123))
    XCTAssertEqual(parsed.data.value(for: FieldPath(["dec"])), .decimal128("1.23e-4"))
    XCTAssertEqual(
      parsed.data.value(for: FieldPath(["oid"])),
      .bsonObjectId("507f191e810c19729de860ea")
    )
    XCTAssertEqual(
      parsed.data.value(for: FieldPath(["ts"])),
      .bsonTimestamp(seconds: 10, increment: 20)
    )
    XCTAssertEqual(
      parsed.data.value(for: FieldPath(["rx"])),
      .regex(pattern: "^abc", options: "im")
    )
    XCTAssertEqual(parsed.data.value(for: FieldPath(["blob0"])), .bytes(Data([1, 2, 3])))
    XCTAssertEqual(
      parsed.data.value(for: FieldPath(["blob128"])),
      .bsonBinary(subtype: 128, payload: Data([4, 5, 6]))
    )
    // Invalid Decimal128 preserves raw wire map so server rejects it, while mapType stays .normal.
    XCTAssertEqual(parsed.data.value(for: FieldPath(["badDec"]))?.mapType, .normal)

    let written = try XCTUnwrap(
      UserDataConverter.toSwiftValue(.map(parsed.data.fields), firestore: nil) as? [String: Any]
    )
    XCTAssertEqual(written["min"] as? MinKey, MinKey.shared)
    XCTAssertEqual(written["max"] as? MaxKey, MaxKey.shared)
    XCTAssertEqual(written["i32"] as? Int32Value, Int32Value(-123))
    XCTAssertEqual(written["dec"] as? Decimal128Value, Decimal128Value("1.23e-4"))
    XCTAssertEqual(written["oid"] as? BSONObjectId, BSONObjectId("507f191e810c19729de860ea"))
    XCTAssertEqual(written["ts"] as? BSONTimestamp, BSONTimestamp(seconds: 10, increment: 20))
    XCTAssertEqual(written["rx"] as? RegexValue, RegexValue(pattern: "^abc", options: "im"))
    // Standard bytes (subtype 0) decode to Foundation Data; non-zero BSON binary decodes to Blob.
    XCTAssertEqual(written["blob0"] as? Data, Data([1, 2, 3]))
    XCTAssertEqual(written["blob128"] as? Blob, Blob(bsonBinary: Data([4, 5, 6]), subtype: 128))
    // Invalid __decimal128__ stays a plain map on local read.
    XCTAssertEqual(
      (written["badDec"] as? [String: Any])?["__decimal128__"] as? String,
      "not-a-decimal"
    )
  }
}
