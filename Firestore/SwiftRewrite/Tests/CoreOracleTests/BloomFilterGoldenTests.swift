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

final class BloomFilterGoldenTests: XCTestCase {
  private struct BloomFilterProtoJSON: Decodable {
    struct Bits: Decodable {
      let bitmap: String
      let padding: Int32
    }

    let bits: Bits
    let hashCount: Int32
  }

  private struct MembershipResultJSON: Decodable {
    let membershipTestResults: String
  }

  func testAll12BackendBloomFilterGoldenPairs() throws {
    let dir = OraclePaths.bloomGoldensDir
    let files = try FileManager.default.contentsOfDirectory(
      at: dir, includingPropertiesForKeys: nil
    )
    let protoFiles = files
      .filter { $0.lastPathComponent.hasSuffix("_bloom_filter_proto.json") }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }

    XCTAssertEqual(
      protoFiles.count,
      12,
      "Expected 12 Bloom filter proto golden files (24 total files)"
    )

    let prefix = "projects/project-1/databases/database-1/documents/coll/doc"
    let decoder = JSONDecoder()

    for protoURL in protoFiles {
      let resultName = protoURL.lastPathComponent.replacingOccurrences(
        of: "_bloom_filter_proto.json",
        with: "_membership_test_result.json"
      )
      let resultURL = dir.appendingPathComponent(resultName)

      let protoData = try Data(contentsOf: protoURL)
      let resultData = try Data(contentsOf: resultURL)

      let proto = try decoder.decode(BloomFilterProtoJSON.self, from: protoData)
      let expected = try decoder.decode(MembershipResultJSON.self, from: resultData)

      let bitmap = try XCTUnwrap(
        Data(base64Encoded: proto.bits.bitmap),
        "Invalid base64 bitmap in \(protoURL.lastPathComponent)"
      )
      let filter = try BloomFilter(
        bitmap: bitmap,
        padding: proto.bits.padding,
        hashCount: proto.hashCount
      )

      var actual = ""
      actual.reserveCapacity(expected.membershipTestResults.count)
      for i in 0 ..< expected.membershipTestResults.count {
        actual.append(filter.mightContain("\(prefix)\(i)") ? "1" : "0")
      }

      XCTAssertEqual(
        actual,
        expected.membershipTestResults,
        "Bloom filter membership mismatch for \(protoURL.lastPathComponent)"
      )
    }
  }

  func testInvalidBloomFilterParametersAndPaddingEquality() throws {
    XCTAssertThrowsError(try BloomFilter(bitmap: Data([0xFF]), padding: -1, hashCount: 1))
    XCTAssertThrowsError(try BloomFilter(bitmap: Data([0xFF]), padding: 8, hashCount: 1))
    XCTAssertThrowsError(try BloomFilter(bitmap: Data([0xFF]), padding: 0, hashCount: 0))
    XCTAssertThrowsError(try BloomFilter(bitmap: Data([0xFF]), padding: 0, hashCount: -1))
    XCTAssertThrowsError(try BloomFilter(bitmap: Data(), padding: 1, hashCount: 0))

    let empty = try BloomFilter(bitmap: Data(), padding: 0, hashCount: 0)
    XCTAssertFalse(empty.mightContain("projects/p/databases/d/documents/coll/doc0"))

    // Padding-bit equality matching C++ HasSameBits (unused top 3 bits in last byte ignored).
    let bf1 = try BloomFilter(bitmap: Data([0xAA, 0b1110_1010]), padding: 3, hashCount: 4)
    let bf2 = try BloomFilter(bitmap: Data([0xAA, 0b0000_1010]), padding: 3, hashCount: 4)
    XCTAssertEqual(bf1, bf2)
  }
}
