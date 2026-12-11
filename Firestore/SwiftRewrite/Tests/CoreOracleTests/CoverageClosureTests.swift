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

@testable import FirebaseFirestore
@testable import FirestoreCore
import FirestoreTestSupport
import FirestoreTransport
import Foundation
import XCTest

/// Targeted unit tests closing LLVM coverage gaps across core parsers/comparators
/// (`OrderedCode`, `Bundle`, `WorkerQueue`) and public facade/Codable/BSON/settings APIs.
final class CoverageClosureTests: XCTestCase {
  // MARK: - OrderedCode (All 12 FirestoreValue Types + Ascending/Descending Monotonicity)

  func testOrderedCodeMonotonicityAcrossAll12TypesAscendingAndDescending() {
    let db = DatabaseID(projectID: "proj-a", databaseID: "(default)")
    let orderedValues: [FirestoreValue] = [
      .null,
      .boolean(false),
      .boolean(true),
      .double(.nan),
      .double(-.infinity),
      .double(-1e100),
      .double(-10.5),
      .integer(-10),
      .double(-0.0),
      .integer(0),
      .double(0.5),
      .integer(42),
      .double(1e100),
      .double(.infinity),
      .timestamp(Timestamp(seconds: -100, nanoseconds: 0)),
      .timestamp(Timestamp(seconds: 100, nanoseconds: 500)),
      .string(""),
      .string("a\0b"),
      .string("abc"),
      .string("z"),
      .bytes(Data()),
      .bytes(Data([0x00, 0x01, 0xFF])),
      .bytes(Data([0x01, 0x02])),
      .reference(DocumentReferenceValue(databaseID: db, key: DocumentKey(canonical: "c/a"))),
      .reference(DocumentReferenceValue(databaseID: db, key: DocumentKey(canonical: "c/b"))),
      .geoPoint(GeoPoint(latitude: -45.0, longitude: 10.0)),
      .geoPoint(GeoPoint(latitude: 45.0, longitude: -10.0)),
      .array([]),
      .array([.integer(1), .string("x")]),
      .array([.integer(2)]),
      .vector(VectorValue([1.0, 2.0])),
      .vector(VectorValue([1.0, 3.0])),
      .vector(VectorValue([0.0, 0.0, 0.0])),
      .map([:]),
      .map([RawUTF8Key("a"): .integer(1)]),
      .map([RawUTF8Key("a"): .integer(2)]),
    ]

    let ascEncoded = orderedValues.map { IndexByteEncoder.encode($0, descending: false) }
    let descEncoded = orderedValues.map { IndexByteEncoder.encode($0, descending: true) }

    for i in 0 ..< orderedValues.count {
      for j in (i + 1) ..< orderedValues.count {
        if FirestoreValue.compare(orderedValues[i], orderedValues[j]) == .ascending {
          XCTAssertTrue(
            ascEncoded[i].lexicographicallyPrecedes(ascEncoded[j]),
            "Ascending IndexByteEncoder order violated for index \(i) vs \(j)"
          )
          XCTAssertTrue(
            descEncoded[j].lexicographicallyPrecedes(descEncoded[i]),
            "Descending IndexByteEncoder order violated for index \(i) vs \(j)"
          )
        }
      }
    }

    // Verify TargetIndexMatcher matches/rejects OR, arrayContains, in, notIn, notEqual, and
    // multi-inequality targets
    let idx = FieldIndex(
      indexID: 1,
      collectionGroup: "items",
      segments: [
        FieldIndexSegment(fieldPath: FieldPath(["a"]), kind: .ascending),
        FieldIndexSegment(fieldPath: FieldPath(["b"]), kind: .descending),
      ]
    )
    let matchingTarget = Query(
      path: ResourcePath(["items"]),
      filters: [
        .field(FieldPath(["a"]), .equal, .integer(1)),
        .field(FieldPath(["b"]), .greaterThan, .integer(0)),
      ],
      orderBy: [OrderBy(field: FieldPath(["b"]), direction: .descending)]
    ).toTarget()
    XCTAssertTrue(TargetIndexMatcher.matches(target: matchingTarget, index: idx))

    let orTarget = Query(
      path: ResourcePath(["items"]),
      filters: [.or([
        .field(FieldPath(["a"]), .equal, .integer(1)),
        .field(FieldPath(["b"]), .equal, .integer(2)),
      ])]
    ).toTarget()
    XCTAssertFalse(TargetIndexMatcher.matches(target: orTarget, index: idx))

    let inTarget = Query(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["a"]), .in, .array([.integer(1)]))]
    ).toTarget()
    XCTAssertFalse(TargetIndexMatcher.matches(target: inTarget, index: idx))

    let twoIneqTarget = Query(
      path: ResourcePath(["items"]),
      filters: [
        .field(FieldPath(["a"]), .greaterThan, .integer(0)),
        .field(FieldPath(["b"]), .lessThan, .integer(10)),
      ]
    ).toTarget()
    XCTAssertFalse(TargetIndexMatcher.matches(target: twoIneqTarget, index: idx))

    let wrongGroupTarget = Query(path: ResourcePath(["other"])).toTarget()
    XCTAssertFalse(TargetIndexMatcher.matches(target: wrongGroupTarget, index: idx))
  }

  // MARK: - Bundle Parser (All REST Value Types, All Filter Operators, & All Error Paths)

  private static func makeBundleChunk(_ jsonObject: [String: Any]) throws -> Data {
    let payload = try JSONSerialization.data(withJSONObject: jsonObject)
    var out = Data("\(payload.count)".utf8)
    out.append(payload)
    return out
  }

  func testBundleReaderAllRESTTypesFiltersBoundsAndErrorPaths() throws {
    let db = DatabaseID(projectID: "p1", databaseID: "(default)")
    let reader = BundleReader(databaseID: db)
    let docRoot = "projects/p1/databases/(default)/documents"

    // 1. Valid comprehensive bundle with metadata, namedQuery (subcollection + collectionGroup +
    // all filter ops + bounds),
    //    existing document with ALL REST value types, and non-existent documentMetadata (exists:
    //    false).
    var bundle = Data()
    try bundle.append(Self.makeBundleChunk([
      "metadata": [
        "id": "bundle-full-1",
        "createTime": "2025-06-15T12:30:45.123456Z",
        "version": 1,
        "totalDocuments": 2,
        "totalBytes": 100,
      ],
    ]))
    try bundle.append(Self.makeBundleChunk([
      "namedQuery": [
        "name": "complex-query",
        "readTime": "2025-06-15T12:30:45+02:30",
        "bundledQuery": [
          "parent": "\(docRoot)/orgs/acme",
          "limitType": "LAST",
          "structuredQuery": [
            "from": [["collectionId": "tasks", "allDescendants": true]],
            "where": [
              "compositeFilter": [
                "op": "AND",
                "filters": [
                  ["unaryFilter": ["op": "IS_NULL", "field": ["fieldPath": "deletedAt"]]],
                  ["unaryFilter": ["op": "IS_NOT_NULL", "field": ["fieldPath": "title"]]],
                  ["unaryFilter": ["op": "IS_NAN", "field": ["fieldPath": "nanField"]]],
                  ["unaryFilter": ["op": "IS_NOT_NAN", "field": ["fieldPath": "score"]]],
                  [
                    "compositeFilter": [
                      "op": "OR",
                      "filters": [
                        ["fieldFilter": ["field": ["fieldPath": "a"], "op": "LESS_THAN",
                                         "value": ["integerValue": "10"]]],
                        ["fieldFilter": ["field": ["fieldPath": "b"], "op": "LESS_THAN_OR_EQUAL",
                                         "value": ["integerValue": 20]]],
                        ["fieldFilter": ["field": ["fieldPath": "c"], "op": "EQUAL",
                                         "value": ["booleanValue": true]]],
                        ["fieldFilter": ["field": ["fieldPath": "d"], "op": "NOT_EQUAL",
                                         "value": ["nullValue": NSNull()]]],
                        ["fieldFilter": ["field": ["fieldPath": "e"], "op": "GREATER_THAN",
                                         "value": ["doubleValue": "NaN"]]],
                        ["fieldFilter": ["field": ["fieldPath": "f"], "op": "GREATER_THAN_OR_EQUAL",
                                         "value": ["doubleValue": "Infinity"]]],
                        ["fieldFilter": ["field": ["fieldPath": "g"], "op": "ARRAY_CONTAINS",
                                         "value": ["doubleValue": "-Infinity"]]],
                        ["fieldFilter": ["field": ["fieldPath": "h"], "op": "IN",
                                         "value": ["arrayValue": ["values": [["stringValue": "x"]]]]]],
                        ["fieldFilter": ["field": ["fieldPath": "i"], "op": "ARRAY_CONTAINS_ANY",
                                         "value": ["arrayValue": ["values": [["stringValue": "y"]]]]]],
                        ["fieldFilter": ["field": ["fieldPath": "j"], "op": "NOT_IN",
                                         "value": ["arrayValue": ["values": [["stringValue": "z"]]]]]],
                      ],
                    ],
                  ],
                ],
              ],
            ],
            "orderBy": [
              ["field": ["fieldPath": "score"], "direction": "DESCENDING"],
              ["field": ["fieldPath": "__name__"], "direction": "ASCENDING"],
            ],
            "startAt": ["values": [["integerValue": "5"]], "before": true],
            "endAt": ["values": [["integerValue": "100"]], "before": false],
            "limit": 25,
          ],
        ],
      ],
    ]))
    // Single-filter namedQuery (non-AND root where) + no parent suffix
    try bundle.append(Self.makeBundleChunk([
      "namedQuery": [
        "name": "single-filter-query",
        "readTime": "2025-06-15T12:30:45-05:00",
        "bundledQuery": [
          "parent": docRoot,
          "structuredQuery": [
            "from": [["collectionId": "items"]],
            "where": [
              "fieldFilter": ["field": ["fieldPath": "k"], "op": "EQUAL",
                              "value": ["stringValue": "v"]],
            ],
          ],
        ],
      ],
    ]))
    // Document 1: exists = true with all REST value types (including vector map, bytes, ref,
    // geopoint, array, map)
    try bundle.append(Self.makeBundleChunk([
      "documentMetadata": [
        "name": "\(docRoot)/items/d1",
        "readTime": "2025-06-15T12:30:45Z",
        "exists": true,
        "queries": ["single-filter-query"],
      ],
    ]))
    try bundle.append(Self.makeBundleChunk([
      "document": [
        "name": "\(docRoot)/items/d1",
        "updateTime": "2025-06-15T12:30:45.5Z",
        "fields": [
          "bytes": ["bytesValue": Data([1, 2, 3]).base64EncodedString()],
          "ref": ["referenceValue": "\(docRoot)/other/d2"],
          "geo": ["geoPointValue": ["latitude": 37.77, "longitude": -122.41]],
          "arr": ["arrayValue": ["values": [["integerValue": "1"], ["doubleValue": "2.5"]]]],
          "vec": [
            "mapValue": [
              "fields": [
                "__type__": ["stringValue": "__vector__"],
                "value": ["arrayValue": ["values": [["doubleValue": 1.5], ["integerValue": "2"]]]],
              ],
            ],
          ],
          "ts": ["timestampValue": "2025-06-15T12:30:45Z"],
        ],
      ],
    ]))
    // Document 2: exists = false (emits .noDocument)
    try bundle.append(Self.makeBundleChunk([
      "documentMetadata": [
        "name": "\(docRoot)/items/missing1",
        "readTime": "2025-06-15T12:30:45Z",
        "exists": false,
      ],
    ]))

    let parsed = try reader.parse(bundle)
    XCTAssertEqual(parsed.metadata.bundleID, "bundle-full-1")
    XCTAssertEqual(parsed.namedQueries.count, 2)
    let q0 = parsed.namedQueries[0].bundledQuery.toQuery()
    XCTAssertEqual(q0.collectionGroup, "tasks")
    XCTAssertEqual(q0.limitType, .last)
    XCTAssertEqual(q0.limit, 25)
    XCTAssertNotNil(q0.startAt)
    XCTAssertNotNil(q0.endAt)
    XCTAssertEqual(parsed.documents.count, 2)
    XCTAssertEqual(parsed.documents[0].state, .found)
    XCTAssertEqual(parsed.documents[0].data.fields[RawUTF8Key("bytes")], .bytes(Data([1, 2, 3])))
    XCTAssertEqual(
      parsed.documents[0].data.fields[RawUTF8Key("vec")],
      .vector(VectorValue([1.5, 2.0]))
    )
    XCTAssertEqual(parsed.documents[1].state, .noDocument)
    XCTAssertEqual(parsed.documents[1].key, DocumentKey(canonical: "items/missing1"))

    // 2. Malformed bundle error paths
    let badBundles: [Data] = try [
      Data("not-a-length".utf8), // missing/malformed length prefix
      Data("999{}".utf8), // length exceeds remaining bytes
      Data("2[]".utf8), // not a JSON object
      Self.makeBundleChunk(["unknownKey": [:]]), // unknown element key
      Self.makeBundleChunk(["document": ["name": "\(docRoot)/a/b"]]),
      // doc without preceding metadata
      Self.makeBundleChunk(["metadata": ["version": 1]]), // missing metadata.id
      Self.makeBundleChunk(["namedQuery": ["name": "only-name"]]), // missing bundledQuery
      Self.makeBundleChunk(["documentMetadata": ["exists": false]]),
      // missing documentMetadata.name
      Data(), // empty bundle -> missing metadata
    ]
    for bad in badBundles {
      XCTAssertThrowsError(try reader.parse(bad))
    }

    // Mismatched document key vs metadata key
    var mismatch = Data()
    try mismatch
      .append(Self
        .makeBundleChunk(["metadata": ["id": "m1", "createTime": "2025-01-01T00:00:00Z"]]))
    try mismatch
      .append(Self
        .makeBundleChunk(["documentMetadata": ["name": "\(docRoot)/a/1", "exists": true]]))
    try mismatch
      .append(Self.makeBundleChunk(["document": ["name": "\(docRoot)/a/2", "fields": [:]]]))
    XCTAssertThrowsError(try reader.parse(mismatch))

    // Missing document.name after metadata
    var missingDocName = Data()
    try missingDocName
      .append(Self
        .makeBundleChunk(["metadata": ["id": "m2", "createTime": "2025-01-01T00:00:00Z"]]))
    try missingDocName
      .append(Self
        .makeBundleChunk(["documentMetadata": ["name": "\(docRoot)/a/1", "exists": true]]))
    try missingDocName.append(Self.makeBundleChunk(["document": ["fields": [:]]]))
    XCTAssertThrowsError(try reader.parse(missingDocName))

    // Unknown unaryFilter op, unknown fieldFilter op, unsupported filter, bad ref, bad REST value,
    // bad timestamp
    XCTAssertThrowsError(try reader.decodeRESTValue(["referenceValue": "bad/ref"] as NSDictionary))
    XCTAssertThrowsError(try reader.decodeRESTValue(["unsupportedType": 123] as NSDictionary))
    XCTAssertThrowsError(try reader
      .decodeRESTValue(["timestampValue": "not-a-timestamp"] as NSDictionary))
    XCTAssertThrowsError(try reader
      .decodeRESTValue(["timestampValue": "bad-dateT00:00:00Z"] as NSDictionary))

    for badFilter in [
      ["unaryFilter": ["op": "BOGUS", "field": ["fieldPath": "a"]]],
      ["fieldFilter": ["field": ["fieldPath": "a"], "op": "BOGUS", "value": ["integerValue": "1"]]],
      ["bogusFilter": [:]],
    ] as [[String: Any]] {
      var badQ = Data()
      try badQ
        .append(Self
          .makeBundleChunk(["metadata": ["id": "bf", "createTime": "2025-01-01T00:00:00Z"]]))
      try badQ.append(Self.makeBundleChunk([
        "namedQuery": [
          "name": "q",
          "bundledQuery": [
            "parent": docRoot,
            "structuredQuery": ["from": [["collectionId": "c"]], "where": badFilter],
          ],
        ],
      ]))
      XCTAssertThrowsError(try reader.parse(badQ))
    }
  }

  // MARK: - Clock, Random

  func testClockAndRandomHelpers() async throws {
    let clock = SystemFirestoreClock()
    let before = clock.now()
    try await clock.sleep(nanoseconds: 1000)
    XCTAssertGreaterThanOrEqual(clock.now().timeIntervalSince1970, before.timeIntervalSince1970)

    let rng = SystemFirestoreRandomSource()
    let sample = rng.nextDouble()
    XCTAssertGreaterThanOrEqual(sample, 0.0)
    XCTAssertLessThan(sample, 1.0)
  }

  // MARK: - CacheSettings, PersistentCacheIndexManager, SnapshotListenOptions, FirestoreSettings

  func testCacheSettingsIndexManagerListenOptionsAndFirestoreSettings() async throws {
    let pcs1 = PersistentCacheSettings()
    let pcs2 = PersistentCacheSettings(sizeBytes: NSNumber(value: Int64(100 * 1024 * 1024)))
    let pcsCopy = pcs1.copy() as? PersistentCacheSettings
    XCTAssertEqual(pcs1, pcs2)
    XCTAssertEqual(pcs1, pcsCopy)
    XCTAssertEqual(pcs1.hash, pcs2.hash)
    XCTAssertFalse(pcs1.isEqual("not-settings"))

    let eager1 = MemoryEagerGCSetting()
    let eager2 = eager1.copy() as? MemoryEagerGCSetting
    XCTAssertEqual(eager1, eager2)
    XCTAssertEqual(eager1.hash, 1)
    XCTAssertFalse(eager1.isEqual(pcs1))

    let lru1 = MemoryLRUGCSettings()
    let lru2 = MemoryLRUGCSettings(sizeBytes: NSNumber(value: Int64(100 * 1024 * 1024)))
    let lruCopy = lru1.copy() as? MemoryLRUGCSettings
    XCTAssertEqual(lru1, lru2)
    XCTAssertEqual(lru1, lruCopy)
    XCTAssertEqual(lru1.hash, lru2.hash)
    XCTAssertFalse(lru1.isEqual("x"))

    let mem1 = MemoryCacheSettings()
    let mem2 = MemoryCacheSettings(garbageCollectorSettings: MemoryEagerGCSetting())
    let memCopy = mem2.copy() as? MemoryCacheSettings
    XCTAssertEqual(mem2, memCopy)
    XCTAssertEqual(mem2.hash, memCopy?.hash)
    XCTAssertNotEqual(mem1, mem2)
    XCTAssertFalse(mem1.isEqual("x"))

    let opts = SnapshotListenOptions()
      .withIncludeMetadataChanges(true)
      .withSource(.cache)
    let opts2 = SnapshotListenOptions()
      .withIncludeMetadataChanges(true)
      .withSource(.cache)
    XCTAssertEqual(opts, opts2)
    XCTAssertEqual(opts.hash, opts2.hash)
    XCTAssertFalse(opts.isEqual("x"))
    XCTAssertEqual(ListenSource.default.coreSource, .default)
    XCTAssertEqual(ListenSource.cache.coreSource, .cache)

    let settings = FirestoreSettings()
    settings.host = "127.0.0.1:8080"
    let q = DispatchQueue(label: "test.settings.queue")
    settings.dispatchQueue = q
    XCTAssertEqual(settings.host, "127.0.0.1:8080")
    XCTAssertTrue(settings.dispatchQueue === q)
    XCTAssertTrue(settings.isSSLEnabled)
    XCTAssertTrue(settings.usesPersistentCache)
    settings.cacheSettings = mem2
    XCTAssertFalse(settings.usesPersistentCache)
    XCTAssertTrue(settings.usesMemoryEagerGC)
    let copiedSettings = try XCTUnwrap(settings.copy() as? FirestoreSettings)
    XCTAssertEqual(settings, copiedSettings)
    XCTAssertEqual(settings.hash, copiedSettings.hash)
    XCTAssertFalse(settings.isEqual("x"))

    // PersistentCacheIndexManager
    let fs = Firestore(projectID: "cov-settings", settings: settings)
    let idxMgr = PersistentCacheIndexManager(firestore: fs)
    idxMgr.enableIndexAutoCreation()
    idxMgr.disableIndexAutoCreation()
    idxMgr.deleteAllIndexes()
    try await fs.terminate()
  }

  // MARK: - BSONValueTypes (Blob, MinKey, MaxKey, RegexValue, Int32Value, Decimal128Value, BSONObjectId, BSONTimestamp)

  func testBSONValueTypesEqualityHashCopyCompareAndCodable() throws {
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()

    let b1 = Blob(bsonBinary: Data([1, 2]))
    let b2 = Blob(bsonBinary: Data([1, 2]))
    let b3 = Blob(bytes: Data([1, 2, 3]))
    let bSub = Blob(bsonBinary: Data([1, 2]), subtype: 5)
    XCTAssertEqual(b1, b2)
    XCTAssertEqual(b1.hash, b2.hash)
    XCTAssertEqual(bSub.copy() as? Blob, bSub)
    XCTAssertFalse(b1.isEqual("x"))
    XCTAssertEqual(b1.compare(b2), .orderedSame)
    XCTAssertEqual(b1.compare(b3), .orderedAscending)
    XCTAssertEqual(b3.compare(b1), .orderedDescending)
    XCTAssertEqual(b1.compare(bSub), .orderedAscending)
    XCTAssertEqual(bSub.compare(b1), .orderedDescending)
    let decB1 = try decoder.decode(Blob.self, from: encoder.encode(b1))
    let decBSub = try decoder.decode(Blob.self, from: encoder.encode(bSub))
    XCTAssertEqual(decB1, b1)
    XCTAssertEqual(decBSub, bSub)

    struct SentinelBox: Codable {
      var minKey: MinKey
      var maxKey: MaxKey
    }
    let sentinelBytes = try encoder.encode(SentinelBox(
      minKey: MinKey.shared,
      maxKey: MaxKey.shared
    ))
    let decodedSentinels = try decoder.decode(SentinelBox.self, from: sentinelBytes)
    XCTAssertEqual(decodedSentinels.minKey, MinKey.shared)
    XCTAssertEqual(decodedSentinels.minKey.hash, 1)
    XCTAssertEqual(decodedSentinels.maxKey, MaxKey.shared)
    XCTAssertEqual(decodedSentinels.maxKey.hash, 2)

    let rx = RegexValue(pattern: "^abc$", options: "i")
    let decRx = try decoder.decode(RegexValue.self, from: encoder.encode(rx))
    XCTAssertEqual(decRx, rx)
    XCTAssertEqual(decRx.hash, rx.hash)
    XCTAssertFalse(rx.isEqual("x"))

    let i32 = Int32Value(77)
    let decI32 = try decoder.decode(Int32Value.self, from: encoder.encode(i32))
    XCTAssertEqual(decI32, i32)
    XCTAssertEqual(decI32.hash, i32.hash)
    XCTAssertFalse(i32.isEqual("x"))

    let d1 = Decimal128Value("1.50")
    let d2 = Decimal128Value("1.5")
    let dZeroNeg = Decimal128Value("-0.0")
    let dZeroPos = Decimal128Value("0")
    let dNaN1 = Decimal128Value("NaN")
    let dNaN2 = Decimal128Value("NaN")
    let dInvalidNaN = Decimal128Value("-nan")
    let dInf = Decimal128Value("+Infinity")
    let dInfBare = Decimal128Value("Infinity")
    let dNegInf = Decimal128Value("-Infinity")
    let dInvalidInf = Decimal128Value("-inf")
    let dOther = Decimal128Value("not-a-number-xyz")
    XCTAssertEqual(d1, d2)
    XCTAssertEqual(d1.value, "1.50")
    XCTAssertEqual(dZeroNeg, dZeroPos)
    XCTAssertEqual(dZeroNeg.hash, dZeroPos.hash)
    XCTAssertEqual(dNaN1, dNaN2)
    XCTAssertEqual(dNaN1.hash, dNaN2.hash)
    XCTAssertNotEqual(dNaN1, dInvalidNaN)
    XCTAssertEqual(dInf, dInfBare)
    XCTAssertEqual(dInf.hash, dInfBare.hash)
    XCTAssertNotEqual(dInf, dNegInf)
    XCTAssertNotEqual(dNegInf, dInvalidInf)
    XCTAssertNotEqual(dOther, d1)
    XCTAssertEqual(dOther.hash, dOther.value.hashValue)
    XCTAssertFalse(d1.isEqual("x"))
    let decD = try decoder.decode(Decimal128Value.self, from: encoder.encode(d1))
    XCTAssertEqual(decD, d1)

    let oid = BSONObjectId("507f1f77bcf86cd799439011")
    XCTAssertEqual(oid.value, "507f1f77bcf86cd799439011")
    let decOid = try decoder.decode(BSONObjectId.self, from: encoder.encode(oid))
    XCTAssertEqual(decOid, oid)
    XCTAssertEqual(decOid.hash, oid.hash)
    XCTAssertFalse(oid.isEqual("x"))

    let bts = BSONTimestamp(seconds: 100, increment: 2)
    let decBts = try decoder.decode(BSONTimestamp.self, from: encoder.encode(bts))
    XCTAssertEqual(decBts, bts)
    XCTAssertEqual(decBts.hash, bts.hash)
    XCTAssertFalse(bts.isEqual("x"))
  }

  // MARK: - Aggregates, LoadBundleTask/InputStream, and FirestoreFacade+Operations

  func testAggregatesBundleTasksAndFacadeOperationsLifecycle() async throws {
    // AggregateField metadata / equality / hash
    let fCount = AggregateField.count()
    let fSum = AggregateField.sum("price")
    let fAvg = AggregateField.average("price")
    XCTAssertEqual(fCount.displayLabel, "count()")
    XCTAssertEqual(fSum.displayLabel, "sum(price)")
    XCTAssertEqual(fAvg.displayLabel, "avg(price)")
    XCTAssertEqual(fSum.hash, AggregateField.sum("price").hash)
    XCTAssertEqual(fAvg.hash, AggregateField.average("price").hash)
    XCTAssertNotEqual(fCount, fSum)
    XCTAssertFalse(fCount.isEqual("x"))

    // Firestore bundle loading via Data, InputStream, completion callbacks, observers, and named
    // queries
    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("cov-facade-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let settings = FirestoreSettings()
    settings.persistenceDirectoryURL = tmpDir
    settings.dispatchQueue = DispatchQueue(label: "cov.facade.callbacks")
    let fs = Firestore(projectID: "cov-proj", settings: settings)
    fs.useEmulator(withHost: "127.0.0.1", port: 8080)
    Firestore.enableLogging(false)

    // Load valid bundle via Data + completion + observer (including late observer after completion)
    let docRoot = "projects/cov-proj/databases/(default)/documents"
    var bundle = Data()
    try bundle.append(Self.makeBundleChunk([
      "metadata": ["id": "facade-b1", "createTime": "2025-01-01T00:00:00Z", "version": 1,
                   "totalDocuments": 1, "totalBytes": 50],
    ]))
    try bundle.append(Self.makeBundleChunk([
      "namedQuery": [
        "name": "all-books",
        "readTime": "2025-01-01T00:00:00Z",
        "bundledQuery": [
          "parent": docRoot,
          "structuredQuery": ["from": [["collectionId": "books"]]],
        ],
      ],
    ]))
    try bundle.append(Self.makeBundleChunk([
      "documentMetadata": ["name": "\(docRoot)/books/b1", "readTime": "2025-01-01T00:00:00Z",
                           "exists": true],
    ]))
    try bundle.append(Self.makeBundleChunk([
      "document": ["name": "\(docRoot)/books/b1", "updateTime": "2025-01-01T00:00:00Z",
                   "fields": ["title": ["stringValue": "Swift"]]],
    ]))

    let loadExp = expectation(description: "loadBundle Data completion")
    let obsExp = expectation(description: "loadBundle observer")
    let task = fs.loadBundle(bundle) { progress, err in
      XCTAssertNil(err)
      XCTAssertEqual(progress?.state, .success)
      XCTAssertEqual(progress?.documentsLoaded, 1)
      loadExp.fulfill()
    }
    let h1 = task.addObserver { prog in
      if prog.state == .success {
        obsExp.fulfill()
      } else {
        XCTAssertEqual(prog.state, .inProgress)
      }
    }
    let h2 = task.addObserver { _ in }
    task.removeObserverWith(handle: h2)
    XCTAssertNotEqual(h1, h2)
    await fulfillment(of: [loadExp, obsExp], timeout: 5.0)

    // Late observer after completion fires immediately
    let lateExp = expectation(description: "late observer")
    task.addObserver { prog in
      XCTAssertEqual(prog.state, .success)
      lateExp.fulfill()
    }
    await fulfillment(of: [lateExp], timeout: 5.0)
    task.removeAllObservers()

    // Named query found + missing
    let foundQ = await fs.getQuery(named: "all-books")
    XCTAssertNotNil(foundQ)
    let missingQ = await fs.getQuery(named: "does-not-exist")
    XCTAssertNil(missingQ)

    // Load bundle via InputStream + completion (success) and empty Data (error path)
    let streamExp = expectation(description: "loadBundle InputStream")
    _ = fs.loadBundle(InputStream(data: bundle)) { progress, err in
      XCTAssertNil(err)
      XCTAssertEqual(progress?.state, .success)
      streamExp.fulfill()
    }
    await fulfillment(of: [streamExp], timeout: 5.0)

    let errExp = expectation(description: "loadBundle error")
    _ = fs.loadBundle(Data()) { progress, err in
      XCTAssertEqual(progress?.state, .error)
      XCTAssertNotNil(err)
      errExp.fulfill()
    }
    await fulfillment(of: [errExp], timeout: 5.0)

    // Network disable/enable, waitForPendingWrites, snapshotsInSync, clearPersistence while running
    // (error) + after terminate (success)
    let netOff = expectation(description: "disableNetwork")
    fs.disableNetwork { err in XCTAssertNil(err); netOff.fulfill() }
    await fulfillment(of: [netOff], timeout: 5.0)

    let syncReg = fs.addSnapshotsInSyncListener {}
    syncReg.remove()

    let waitExp = expectation(description: "waitForPendingWrites")
    fs.waitForPendingWrites { err in XCTAssertNil(err); waitExp.fulfill() }
    await fulfillment(of: [waitExp], timeout: 5.0)

    let netOn = expectation(description: "enableNetwork")
    fs.enableNetwork { err in XCTAssertNil(err); netOn.fulfill() }
    await fulfillment(of: [netOn], timeout: 5.0)

    let clearFailExp = expectation(description: "clearPersistence while running fails")
    fs.clearPersistence { err in XCTAssertNotNil(err); clearFailExp.fulfill() }
    await fulfillment(of: [clearFailExp], timeout: 5.0)

    let termExp = expectation(description: "terminate")
    fs.terminate { err in XCTAssertNil(err); termExp.fulfill() }
    await fulfillment(of: [termExp], timeout: 5.0)

    let clearOkExp = expectation(description: "clearPersistence after terminate succeeds")
    fs.clearPersistence { err in XCTAssertNil(err); clearOkExp.fulfill() }
    await fulfillment(of: [clearOkExp], timeout: 5.0)
  }

  // MARK: - Firestore.Encoder, Firestore.Decoder & Codable Wrappers

  private struct FullCodableModel: Codable, Equatable {
    var i: Int
    var i8: Int8
    var i16: Int16
    var i32: Int32
    var i64: Int64
    var u: UInt
    var u8: UInt8
    var u16: UInt16
    var u32: UInt32
    var u64: UInt64
    var f: Float
    var d: Double
    var b: Bool
    var s: String
    var data: Data
    var date: Date
    var url: URL
    var nestedArr: [Int]
    var nestedMap: [String: String]
    var optNil: String?
  }

  private struct WrapperModel: Codable {
    @DocumentID var id: String?
    @ServerTimestamp var createdAt: Date?
    @ServerTimestamp var updatedAt: Timestamp?
    @ExplicitNull var nickname: String?
    var label: String
  }

  func testFirestoreEncoderDecoderStrategiesWrappersAndErrorPaths() throws {
    let settings = FirestoreSettings()
    settings.isPersistenceEnabled = false
    let fs = Firestore(projectID: "cov-codable", settings: settings)
    let docRef = fs.collection("codable").document("doc1")

    // 1. All integer/float/date/data/URL/nested container round-trip with snake_case strategy
    let model = FullCodableModel(
      i: -1, i8: -8, i16: -16, i32: -32, i64: -64,
      u: 1, u8: 8, u16: 16, u32: 32, u64: 64,
      f: 1.5, d: 2.25, b: true, s: "hello",
      data: Data([0xAA, 0xBB]),
      date: Date(timeIntervalSince1970: 1_700_000_000),
      url: URL(string: "https://firebase.google.com")!,
      nestedArr: [1, 2, 3],
      nestedMap: ["k": "v"],
      optNil: nil
    )

    let enc = Firestore.Encoder()
    enc.keyEncodingStrategy = .convertToSnakeCase
    enc.dateEncodingStrategy = .secondsSince1970
    enc.dataEncodingStrategy = .base64
    let encodedDict = try enc.encode(model)
    XCTAssertNotNil(encodedDict["nested_arr"])
    XCTAssertNotNil(encodedDict["nested_map"])

    let dec = Firestore.Decoder()
    dec.keyDecodingStrategy = .convertFromSnakeCase
    dec.dateDecodingStrategy = .secondsSince1970
    dec.dataDecodingStrategy = .base64
    let decoded = try dec.decode(FullCodableModel.self, from: encodedDict, in: docRef)
    XCTAssertEqual(decoded, model)

    // 2. Alternate Date & Data & NonConformingFloat & Custom Key strategies
    struct StratBox: Codable, Equatable {
      var when: Date
      var raw: Data
      var special: Double
    }
    let sb = StratBox(
      when: Date(timeIntervalSince1970: 1_700_000_123),
      raw: Data([9, 8]),
      special: .infinity
    )

    for (dateEnc, dateDec) in [
      (
        Firestore.Encoder.DateEncodingStrategy.millisecondsSince1970,
        Firestore.Decoder.DateDecodingStrategy.millisecondsSince1970
      ),
      (.iso8601, .iso8601),
      (.deferredToDate, .deferredToDate),
      (.timestamp, .timestamp),
    ] {
      let e = Firestore.Encoder()
      e.dateEncodingStrategy = dateEnc
      e.dataEncodingStrategy = .deferredToData
      e.nonConformingFloatEncodingStrategy = .convertToString(
        positiveInfinity: "+inf",
        negativeInfinity: "-inf",
        nan: "nan"
      )
      let dict = try e.encode(sb)

      let d = Firestore.Decoder()
      d.dateDecodingStrategy = dateDec
      d.dataDecodingStrategy = .deferredToData
      d.nonConformingFloatDecodingStrategy = .convertFromString(
        positiveInfinity: "+inf",
        negativeInfinity: "-inf",
        nan: "nan"
      )
      let out = try d.decode(StratBox.self, from: dict)
      XCTAssertEqual(out.raw, sb.raw)
      XCTAssertEqual(out.special, .infinity)
      XCTAssertEqual(out.when.timeIntervalSince1970, sb.when.timeIntervalSince1970, accuracy: 1.0)
    }

    // 3. Top-level non-keyed encoding error + default .throw non-conforming float strategy (P0-32)
    XCTAssertThrowsError(try Firestore.Encoder().encode("not-a-map"))
    XCTAssertThrowsError(try Firestore.Encoder().encode(["x": Double.nan, "y": Double.infinity]))

    // 4. Native Firestore types (Timestamp, GeoPoint, VectorValue, DocumentReference) &
    // typeMismatch errors
    struct NativeBox: Codable {
      var ts: FirebaseFirestore.Timestamp
      var gp: FirebaseFirestore.GeoPoint
      var vec: FirebaseFirestore.VectorValue
      var ref: DocumentReference
    }
    let nb = NativeBox(
      ts: FirebaseFirestore.Timestamp(seconds: 123, nanoseconds: 456),
      gp: FirebaseFirestore.GeoPoint(latitude: 10.0, longitude: 20.0),
      vec: FirebaseFirestore.VectorValue([1.0, 2.0]),
      ref: docRef
    )
    let nbDict = try Firestore.Encoder().encode(nb)
    let nbOut = try Firestore.Decoder().decode(NativeBox.self, from: nbDict, in: docRef)
    XCTAssertEqual(nbOut.ts, nb.ts)
    XCTAssertEqual(nbOut.gp, nb.gp)
    XCTAssertEqual(nbOut.vec, nb.vec)
    XCTAssertEqual(nbOut.ref.path, nb.ref.path)

    // Timestamp Codable via standard JSONEncoder/JSONDecoder (non-Firestore path)
    let tsJSON = try JSONEncoder().encode(Timestamp(seconds: 77, nanoseconds: 88))
    let tsFromJSON = try JSONDecoder().decode(Timestamp.self, from: tsJSON)
    XCTAssertEqual(tsFromJSON, Timestamp(seconds: 77, nanoseconds: 88))

    // Type mismatches on decode
    XCTAssertThrowsError(try Firestore.Decoder().decode(
      NativeBox.self,
      from: ["ts": "bad", "gp": "bad", "vec": "bad", "ref": "bad"],
      in: docRef
    ))

    // 5. Property wrappers: @DocumentID, @ServerTimestamp, @ExplicitNull (valid + unsupported
    // outside Firestore)
    let wm = WrapperModel(
      id: "ignored-on-encode",
      createdAt: nil,
      updatedAt: Timestamp(seconds: 5, nanoseconds: 0),
      nickname: nil,
      label: "hi"
    )
    let wmEncoded = try Firestore.Encoder().encode(wm)
    XCTAssertNil(wmEncoded["id"])
    XCTAssertTrue(wmEncoded["nickname"] is NSNull)
    var decodeInput: [String: Any] = [
      "createdAt": Timestamp(seconds: 10, nanoseconds: 0),
      "updatedAt": Timestamp(seconds: 20, nanoseconds: 0),
      "nickname": NSNull(),
      "label": "hi",
    ]
    let wmDecoded = try Firestore.Decoder().decode(WrapperModel.self, from: decodeInput, in: docRef)
    XCTAssertEqual(wmDecoded.id, "doc1")
    XCTAssertEqual(wmDecoded.createdAt, Timestamp(seconds: 10, nanoseconds: 0).dateValue())
    XCTAssertEqual(wmDecoded.updatedAt, Timestamp(seconds: 20, nanoseconds: 0))
    XCTAssertNil(wmDecoded.nickname)

    // @DocumentID without DocumentReference throws decodingIsNotSupported
    XCTAssertThrowsError(try Firestore.Decoder().decode(WrapperModel.self, from: decodeInput))
    // @DocumentID outside Firestore.Encoder/Decoder throws
    XCTAssertThrowsError(try JSONEncoder().encode(DocumentID<String>(wrappedValue: "abc")))
    XCTAssertThrowsError(try JSONDecoder().decode(DocumentID<String>.self, from: Data("{}".utf8)))
    // @ServerTimestamp nil decode
    decodeInput["createdAt"] = NSNull()
    let wmNilTS = try Firestore.Decoder().decode(WrapperModel.self, from: decodeInput, in: docRef)
    XCTAssertNil(wmNilTS.createdAt)
  }

  func testFirestoreEncoderParsedDataFieldValuesCustomStrategiesAndContainers() throws {
    let settings = FirestoreSettings()
    settings.isPersistenceEnabled = false
    let fs = Firestore(projectID: "cov-enc", settings: settings)
    let db = fs.databaseID
    let docRef = fs.collection("enc").document("d1")

    // 1. Custom Encodable exercising encodeNil, nestedUnkeyedContainer, superEncoder,
    // DocumentReference, FieldValue transforms
    struct CustomEncodable: Encodable {
      let ref: DocumentReference
      let includeDelete: Bool

      enum CodingKeys: String, CodingKey {
        case nilField, arrField, superField, refField, incDouble, arrRem, delField, tsField,
             emptyMap
      }

      func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeNil(forKey: .nilField)
        var unkeyed = c.nestedUnkeyedContainer(forKey: .arrField)
        try unkeyed.encode(1)
        try unkeyed.encode("two")
        var sup = c.superEncoder(forKey: .superField).singleValueContainer()
        try sup.encode("super-val")
        try c.encode(ref, forKey: .refField)
        try c.encode(FieldValue.increment(2.5), forKey: .incDouble)
        try c.encode(FieldValue.arrayRemove(["old"]), forKey: .arrRem)
        try c.encode(FirestoreCore.Timestamp(seconds: 10, nanoseconds: 20), forKey: .tsField)
        try c.encode([String: Int](), forKey: .emptyMap)
        if includeDelete {
          try c.encode(FieldValue.delete(), forKey: .delField)
        }
      }
    }

    let enc = Firestore.Encoder()
    let parsed = try enc.encodeToParsedData(
      CustomEncodable(ref: docRef, includeDelete: true),
      databaseID: db,
      allowDelete: true,
      collectMask: true
    )
    XCTAssertEqual(parsed.data.fields[RawUTF8Key("nilField")], .null)
    XCTAssertEqual(
      parsed.data.fields[RawUTF8Key("arrField")],
      .array([.integer(1), .string("two")])
    )
    XCTAssertEqual(parsed.data.fields[RawUTF8Key("superField")], .string("super-val"))
    XCTAssertTrue(parsed.transforms.count >= 2)
    XCTAssertTrue(parsed.fieldMask?.contains(FirestoreCore.FieldPath(["delField"])) == true)

    // FieldValue.delete() rejected when allowDelete == false
    XCTAssertThrowsError(
      try enc.encodeToParsedData(
        CustomEncodable(ref: docRef, includeDelete: true),
        databaseID: db,
        allowDelete: false,
        collectMask: false
      )
    )

    // FieldValue sentinel inside array rejected
    struct BadArrayFieldValue: Encodable {
      func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        var arr = c.nestedUnkeyedContainer(forKey: AnyKey("bad"))
        try arr.encode(FieldValue.serverTimestamp())
      }

      struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
      }
    }
    XCTAssertThrowsError(
      try enc.encodeToParsedData(
        BadArrayFieldValue(),
        databaseID: db,
        allowDelete: true,
        collectMask: false
      )
    )

    // Empty encodable (encodes nothing) throws EncodingError matching shipping FirebaseDataEncoder
    // (P1-56)
    struct EmptyEnc: Encodable {
      func encode(to encoder: any Encoder) throws {}
    }
    XCTAssertThrowsError(
      try enc.encodeToParsedData(EmptyEnc(), databaseID: db, allowDelete: false, collectMask: true)
    )
    XCTAssertThrowsError(try enc.encode(EmptyEnc()))

    // Top-level scalar rejected in encodeToParsedData
    XCTAssertThrowsError(
      try enc.encodeToParsedData("scalar", databaseID: db, allowDelete: false, collectMask: false)
    )

    // UInt / UInt64 overflow (> Int64.max) throws EncodingError
    struct OverflowUInt: Encodable { var v: UInt = .max }
    struct OverflowUInt64: Encodable { var v: UInt64 = .max }
    XCTAssertThrowsError(try enc.encode(OverflowUInt()))
    XCTAssertThrowsError(try enc.encode(OverflowUInt64()))

    // Custom keyEncodingStrategy, formatted & custom dateEncodingStrategy, custom
    // dataEncodingStrategy
    struct CustomKey: CodingKey {
      var stringValue: String
      var intValue: Int? { nil }
      init(stringValue: String) { self.stringValue = stringValue }
      init?(intValue: Int) { nil }
    }
    struct CustomStratModel: Encodable {
      var when: Date
      var payload: Data
    }
    let fmt = DateFormatter()
    fmt.dateFormat = "yyyy-MM-dd"
    fmt.timeZone = TimeZone(secondsFromGMT: 0)
    let fmtEnc = Firestore.Encoder()
    fmtEnc
      .keyEncodingStrategy = .custom { path in
        CustomKey(stringValue: "p_" + (path.last?.stringValue ?? ""))
      }
    fmtEnc.dateEncodingStrategy = .formatted(fmt)
    fmtEnc.dataEncodingStrategy = .custom { data, encoder in
      var s = encoder.singleValueContainer()
      try s.encode(data.count)
    }
    let fmtDict = try fmtEnc.encode(CustomStratModel(
      when: Date(timeIntervalSince1970: 0),
      payload: Data([1, 2, 3])
    ))
    XCTAssertEqual(fmtDict["p_when"] as? String, "1970-01-01")
    XCTAssertEqual(fmtDict["p_payload"] as? Int64, 3)

    let customDateEnc = Firestore.Encoder()
    customDateEnc.dateEncodingStrategy = .custom { date, encoder in
      var s = encoder.singleValueContainer()
      try s.encode(Int(date.timeIntervalSince1970))
    }
    let cdDict = try customDateEnc.encode(CustomStratModel(
      when: Date(timeIntervalSince1970: 1234),
      payload: Data()
    ))
    XCTAssertEqual(cdDict["when"] as? Int64, 1234)
  }
}
