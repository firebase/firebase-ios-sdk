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
@testable import FirestoreTransport
import Foundation
import XCTest

final class PipelineAPISurfaceTests: XCTestCase {
  private func makeFirestore(projectID: String = "test-project",
                             databaseID: String = "(default)",
                             transport: (any FirestoreTransport)? = nil) -> Firestore {
    let settings = FirestoreSettings()
    settings.cacheSettings = MemoryCacheSettings()
    return Firestore(
      projectID: projectID,
      databaseID: databaseID,
      settings: settings,
      transport: transport
    )
  }

  private func buildStages(_ pipeline: Pipeline,
                           db: Firestore) throws -> [PipelineStage] {
    try pipeline.buildStructuredPipeline(databaseID: db.databaseID).stages
  }

  private func assertExecuteThrows(_ pipeline: Pipeline,
                                   options: Pipeline.ExecuteOptions = .init(),
                                   expectedCode: FirestoreErrorCode.Code,
                                   messageContains substring: String,
                                   file: StaticString = #filePath,
                                   line: UInt = #line) async {
    do {
      _ = try await pipeline.execute(options: options)
      XCTFail(
        "Expected execute() to throw \(expectedCode) containing '\(substring)'.",
        file: file,
        line: line
      )
    } catch {
      let nsError = error as NSError
      XCTAssertEqual(
        nsError.domain,
        FirestoreErrorDomain,
        "Unexpected error domain: \(nsError)",
        file: file,
        line: line
      )
      XCTAssertEqual(
        nsError.code,
        expectedCode.rawValue,
        "Unexpected error code (\(nsError.code)) for: \(nsError.localizedDescription)",
        file: file,
        line: line
      )
      XCTAssertTrue(
        nsError.localizedDescription.contains(substring),
        "Expected '\(substring)' in '\(nsError.localizedDescription)'",
        file: file,
        line: line
      )
    }
  }

  // MARK: - Sources, Immutability & Core Stages

  func testPipelineSourcesAndImmutability() throws {
    let db = makeFirestore()
    let collRef = db.collection("books")
    let doc1 = collRef.document("book1")
    let doc2 = db.document("books/book2")

    // collection(path) with forceIndex: nil
    let base = db.pipeline().collection("books")
    let baseStages = try buildStages(base, db: db)
    XCTAssertEqual(
      baseStages,
      [PipelineStage(name: "collection", args: [.referencePath("/books")])]
    )

    // Chaining is immutable
    let limited = base.limit(5)
    let offsetted = base.offset(2)
    XCTAssertEqual(try buildStages(base, db: db).count, 1)
    XCTAssertEqual(
      try buildStages(limited, db: db),
      [
        PipelineStage(name: "collection", args: [.referencePath("/books")]),
        PipelineStage(name: "limit", args: [.value(.integer(5))]),
      ]
    )
    XCTAssertEqual(
      try buildStages(offsetted, db: db),
      [
        PipelineStage(name: "collection", args: [.referencePath("/books")]),
        PipelineStage(name: "offset", args: [.value(.integer(2))]),
      ]
    )

    // collection(CollectionReference) with forceIndex: nil
    XCTAssertEqual(
      try buildStages(db.pipeline().collection(collRef), db: db),
      [PipelineStage(name: "collection", args: [.referencePath("/books")])]
    )

    // collectionGroup with forceIndex: nil (args[0] MUST be empty referencePath)
    XCTAssertEqual(
      try buildStages(db.pipeline().collectionGroup("reviews"), db: db),
      [
        PipelineStage(
          name: "collection_group",
          args: [.referencePath(""), .value(.string("reviews"))]
        ),
      ]
    )

    // database()
    XCTAssertEqual(
      try buildStages(db.pipeline().database(), db: db),
      [PipelineStage(name: "database")]
    )

    // documents([DocumentReference]) & documents([String])
    XCTAssertEqual(
      try buildStages(db.pipeline().documents([doc1, doc2]), db: db),
      [
        PipelineStage(
          name: "documents",
          args: [.referencePath("/books/book1"), .referencePath("/books/book2")]
        ),
      ]
    )
    XCTAssertEqual(
      try buildStages(db.pipeline().documents(["books/book1", "books/book2"]), db: db),
      [
        PipelineStage(
          name: "documents",
          args: [.referencePath("/books/book1"), .referencePath("/books/book2")]
        ),
      ]
    )
  }

  func testTransformationStagesWireEncoding() throws {
    let db = makeFirestore()
    let escapedField = Field(FirebaseFirestore.FieldPath(["nested", "a.b"]))

    let stages = try buildStages(
      db.pipeline()
        .collection("books")
        .addFields([Field("rating").multiply(2).as("doubleRating"), Field("title")])
        .removeFields([escapedField, Field("temp")])
        .removeFields(["oldField"])
        .select([Field("title"), Field("doubleRating")])
        .select(["title", "author"])
        .where(Field("rating").greaterThan(4.0))
        .define([Field("title").as("bookTitle")])
        .distinct(["genre"])
        .distinct([Field("author").toUpper().as("upperAuthor")])
        .sort([Field("rating").descending(), Field("title").ascending()])
        .replace(with: Field("metadata"))
        .replace(with: "details")
        .sample(count: 10)
        .sample(percentage: 0.25)
        .unnest(Field("tags").as("tag"), indexField: "tagIndex")
        .union(with: db.pipeline().collection("magazines")),
      db: db
    )

    XCTAssertEqual(stages.map(\.name), [
      "collection",
      "add_fields",
      "remove_fields",
      "remove_fields",
      "select",
      "select",
      "where",
      "let",
      "distinct",
      "distinct",
      "sort",
      "replace_with",
      "replace_with",
      "sample",
      "sample",
      "unnest",
      "union",
    ])

    // remove_fields preserves escaped path
    XCTAssertEqual(
      stages[2],
      PipelineStage(
        name: "remove_fields",
        args: [.fieldReference("nested.`a.b`"), .fieldReference("temp")]
      )
    )

    // define emits "let"
    XCTAssertEqual(
      stages[7],
      PipelineStage(
        name: "let",
        args: [.mapFromStrings(["bookTitle": .fieldReference("title")])]
      )
    )

    // sort
    XCTAssertEqual(
      stages[10],
      PipelineStage(
        name: "sort",
        args: [
          .mapFromStrings([
            "direction": .value(.string("descending")),
            "expression": .fieldReference("rating"),
          ]),
          .mapFromStrings([
            "direction": .value(.string("ascending")),
            "expression": .fieldReference("title"),
          ]),
        ]
      )
    )

    // replace_with always emits "full_replace"
    XCTAssertEqual(
      stages[11],
      PipelineStage(
        name: "replace_with",
        args: [.fieldReference("metadata"), .value(.string("full_replace"))]
      )
    )
    XCTAssertEqual(
      stages[12],
      PipelineStage(
        name: "replace_with",
        args: [.fieldReference("details"), .value(.string("full_replace"))]
      )
    )

    // sample count vs percentage
    XCTAssertEqual(
      stages[13],
      PipelineStage(name: "sample", args: [.value(.integer(10)), .value(.string("documents"))])
    )
    XCTAssertEqual(
      stages[14],
      PipelineStage(name: "sample", args: [.value(.double(0.25)), .value(.string("percent"))])
    )

    // unnest
    XCTAssertEqual(
      stages[15],
      PipelineStage(
        name: "unnest",
        args: [.fieldReference("tags"), .fieldReference("tag")],
        options: ["index_field": .fieldReference("tagIndex")]
      )
    )

    // union
    XCTAssertEqual(
      stages[16],
      PipelineStage(
        name: "union",
        args: [.pipeline([PipelineStage(name: "collection", args: [.referencePath("/magazines")])])]
      )
    )
  }

  func testAggregateAndFindNearestAndRawStageWireEncoding() throws {
    let db = makeFirestore()

    // Ungrouped aggregate ALWAYS emits 2 map arguments ([accumulators, {}])
    let ungrouped = try buildStages(
      db.pipeline().collection("books").aggregate([
        CountAll().as("total"),
        Field("rating").greaterThan(4.0).countIf().as("highCount"),
        Field("author").countDistinct().as("distinctAuthors"),
        Field("rating").count().as("ratingCount"),
        Field("rating").sum().as("ratingSum"),
        Field("rating").average().as("ratingAvg"),
        Field("rating").minimum().as("ratingMin"),
        Field("rating").maximum().as("ratingMax"),
        Field("title").first().as("firstTitle"),
        Field("title").last().as("lastTitle"),
        Field("tags").arrayAgg().as("allTags"),
        Field("tags").arrayAggDistinct().as("uniqueTags"),
      ]),
      db: db
    )
    XCTAssertEqual(ungrouped[1].name, "aggregate")
    XCTAssertEqual(ungrouped[1].args.count, 2)
    XCTAssertEqual(ungrouped[1].args[1], .map([:]))
    if case let .map(accMap) = ungrouped[1].args[0] {
      XCTAssertEqual(accMap[RawUTF8Key("total")], .function(name: "count", args: []))
      XCTAssertEqual(
        accMap[RawUTF8Key("highCount")],
        .function(
          name: "count_if",
          args: [
            .function(
              name: "greater_than",
              args: [.fieldReference("rating"), .value(.double(4.0))]
            ),
          ]
        )
      )
      XCTAssertEqual(
        accMap[RawUTF8Key("distinctAuthors")],
        .function(name: "count_distinct", args: [.fieldReference("author")])
      )
      XCTAssertEqual(
        accMap[RawUTF8Key("ratingCount")],
        .function(name: "count", args: [.fieldReference("rating")])
      )
      XCTAssertEqual(
        accMap[RawUTF8Key("ratingSum")],
        .function(name: "sum", args: [.fieldReference("rating")])
      )
      XCTAssertEqual(
        accMap[RawUTF8Key("ratingAvg")],
        .function(name: "average", args: [.fieldReference("rating")])
      )
      XCTAssertEqual(
        accMap[RawUTF8Key("ratingMin")],
        .function(name: "minimum", args: [.fieldReference("rating")])
      )
      XCTAssertEqual(
        accMap[RawUTF8Key("ratingMax")],
        .function(name: "maximum", args: [.fieldReference("rating")])
      )
      XCTAssertEqual(
        accMap[RawUTF8Key("firstTitle")],
        .function(name: "first", args: [.fieldReference("title")])
      )
      XCTAssertEqual(
        accMap[RawUTF8Key("lastTitle")],
        .function(name: "last", args: [.fieldReference("title")])
      )
      XCTAssertEqual(
        accMap[RawUTF8Key("allTags")],
        .function(name: "array_agg", args: [.fieldReference("tags")])
      )
      XCTAssertEqual(
        accMap[RawUTF8Key("uniqueTags")],
        .function(name: "array_agg_distinct", args: [.fieldReference("tags")])
      )
    } else {
      XCTFail("Expected accumulators map as arg[0]")
    }

    // Grouped aggregate
    let grouped = try buildStages(
      db.pipeline().collection("books").aggregate(
        [Field("rating").average().as("avg")],
        groups: [Field("genre")]
      ),
      db: db
    )
    XCTAssertEqual(
      grouped[1].args[1],
      .mapFromStrings(["genre": .fieldReference("genre")])
    )

    // findNearest with all 3 measures
    for (measure, wireName) in [
      (DistanceMeasure.euclidean, "euclidean"),
      (DistanceMeasure.cosine, "cosine"),
      (DistanceMeasure.dotProduct, "dot_product"),
    ] {
      let fnStages = try buildStages(
        db.pipeline().collection("books").findNearest(
          field: Field("embedding"),
          vectorValue: FirebaseFirestore.VectorValue([1.0, 2.0]),
          distanceMeasure: measure,
          limit: 5,
          distanceField: "dist"
        ),
        db: db
      )
      XCTAssertEqual(
        fnStages[1],
        PipelineStage(
          name: "find_nearest",
          args: [
            .fieldReference("embedding"),
            .value(.vector(FirestoreCore.VectorValue([1.0, 2.0]))),
            .value(.string(wireName)),
          ],
          options: [
            "limit": .value(.integer(5)),
            "distance_field": .fieldReference("dist"),
          ]
        )
      )
    }

    // rawStage with top-level map param, aggregate value, nested map expr, and options
    let rawStages = try buildStages(
      db.pipeline().collection("books").rawStage(
        name: "aggregate",
        params: [
          ["avg": Field("rating").average()],
          [:] as [String: Sendable?],
        ],
        options: ["mode": "strict"]
      ),
      db: db
    )
    XCTAssertEqual(
      rawStages[1],
      PipelineStage(
        name: "aggregate",
        args: [
          .mapFromStrings(["avg": .function(name: "average", args: [.fieldReference("rating")])]),
          .map([:]),
        ],
        options: ["mode": .value(.string("strict"))]
      )
    )
  }

  // MARK: - Window Functions & WindowSpec / WindowBound

  func testWindowFunctionsAndWindowSpecWireEncoding() throws {
    let db = makeFirestore()

    // Global empty window spec
    let globalStages = try buildStages(
      db.pipeline().collection("sales").addWindowFields(
        fields: [CountAll().as("total")]
      ),
      db: db
    )
    XCTAssertEqual(
      globalStages[1],
      PipelineStage(
        name: "add_window_fields",
        args: [
          .map([:]),
          .mapFromStrings(["total": .function(name: "count", args: [])]),
        ]
      )
    )

    // Full partition + multi-sort + documents frame + Rank + accumulator-level over()
    let spec = WindowSpec.partition([Field("product"), Field("region").toUpper()])
      .sort([Field("date").ascending(), Field("salesPrice").descending()])
      .documents(preceding: .unbounded, following: Constant(0))

    let overFrame = WindowSpec.range(preceding: 1.5, following: .current, unit: TimeGranularity.day)
    let mixedFields: [WindowField] = [
      Field("salesPrice").sum().as("runningTotal"),
      Field("salesPrice").average().over(overFrame).as("rollingAvg"),
      Rank().as("salesRank"),
    ]

    let windowStages = try buildStages(
      db.pipeline().collection("sales").addWindowFields(
        window: spec,
        fields: mixedFields,
        options: ["customFlag": true]
      ),
      db: db
    )

    XCTAssertEqual(windowStages[1].name, "add_window_fields")
    XCTAssertEqual(windowStages[1].args.count, 2)
    XCTAssertEqual(windowStages[1].options, ["customFlag": .value(.boolean(true))])

    let expectedWindowMap = PipelineValue.mapFromStrings([
      "partition": .array([
        .fieldReference("product"),
        .function(name: "to_upper", args: [.fieldReference("region")]),
      ]),
      "sort": .array([
        .mapFromStrings([
          "direction": .value(.string("ascending")),
          "expression": .fieldReference("date"),
        ]),
        .mapFromStrings([
          "direction": .value(.string("descending")),
          "expression": .fieldReference("salesPrice"),
        ]),
      ]),
      "documents": .mapFromStrings([
        "preceding": .value(.string("unbounded")),
        "following": .value(.integer(0)),
      ]),
    ])
    XCTAssertEqual(windowStages[1].args[0], expectedWindowMap)

    let expectedOverArg = PipelineValue.function(
      name: "over",
      args: [
        .function(name: "average", args: [.fieldReference("salesPrice")]),
        .mapFromStrings([
          "range": .mapFromStrings([
            "preceding": .value(.double(1.5)),
            "following": .value(.string("current")),
            "unit": .value(.string("day")),
          ]),
        ]),
      ]
    )
    let expectedFieldsMap = PipelineValue.mapFromStrings([
      "runningTotal": .function(name: "sum", args: [.fieldReference("salesPrice")]),
      "rollingAvg": expectedOverArg,
      "salesRank": .function(name: "rank", args: []),
    ])
    XCTAssertEqual(windowStages[1].args[1], expectedFieldsMap)

    // Exercise all WindowBound & WindowSpec factory overloads
    let b1: WindowBound = .unbounded
    let b2: WindowBound = .current
    let b3: WindowBound = 2
    let b4: WindowBound = 0.5
    let b5 = WindowBound(Constant(3))
    let b6 = WindowBound(4)
    let b7 = WindowBound(1.25)
    let b8 = WindowBound(.integer(7))
    XCTAssertEqual(try b1.toPipelineValue(databaseID: db.databaseID), .value(.string("unbounded")))
    XCTAssertEqual(try b2.toPipelineValue(databaseID: db.databaseID), .value(.string("current")))
    XCTAssertEqual(try b3.toPipelineValue(databaseID: db.databaseID), .value(.integer(2)))
    XCTAssertEqual(try b4.toPipelineValue(databaseID: db.databaseID), .value(.double(0.5)))
    XCTAssertEqual(try b5.toPipelineValue(databaseID: db.databaseID), .value(.integer(3)))
    XCTAssertEqual(try b6.toPipelineValue(databaseID: db.databaseID), .value(.integer(4)))
    XCTAssertEqual(try b7.toPipelineValue(databaseID: db.databaseID), .value(.double(1.25)))
    XCTAssertEqual(try b8.toPipelineValue(databaseID: db.databaseID), .value(.integer(7)))

    let specs: [WindowSpec] = [
      WindowSpec.partition(["a"]).sort(Field("b").ascending())
        .documents(preceding: Constant(1), following: Constant(1)),
      WindowSpec.sort(Field("b").ascending())
        .documents(preceding: Constant(1), following: .current),
      WindowSpec.sort([Field("b").ascending()]).documents(preceding: 1, following: Constant(1)),
      WindowSpec.documents(preceding: 1, following: 2),
      WindowSpec.documents(preceding: Constant(1), following: Constant(2)),
      WindowSpec.documents(preceding: Constant(1), following: .current),
      WindowSpec.documents(preceding: .unbounded, following: Constant(2)),
      WindowSpec.range(preceding: 10, following: 20, unit: TimeUnit.hour),
      WindowSpec.range(preceding: Constant(10), following: Constant(20), unit: "day"),
      WindowSpec.range(preceding: Constant(10), following: .current, unit: Constant("hour")),
      WindowSpec.range(preceding: .unbounded, following: Constant(0)),
      WindowSpec().partition(["a"]).range(preceding: Constant(1), following: Constant(2)),
      WindowSpec().range(preceding: Constant(1), following: .current),
      WindowSpec().range(preceding: 1, following: Constant(2)),
    ]
    for candidate in specs {
      _ = try candidate.toPipelineValue(databaseID: db.databaseID)
    }
  }

  // MARK: - Expressions, Operators, Vector, Timestamp & BSON Constants

  func testCoreAndBooleanAndMathAndComparisonExpressions() throws {
    let db = makeFirestore()
    let dbID = db.databaseID
    func encode(_ expr: FirebaseFirestore.Expression) throws -> PipelineValue {
      try PipelineHelper.toPipelineValue(expr, databaseID: dbID)
    }

    // Boolean operators & free functions
    let condA = Field("a").equal(1)
    let condB = Field("b").notEqual(2)
    let encodedA = try encode(condA)
    let encodedB = try encode(condB)
    XCTAssertEqual(
      try encode(condA && condB),
      .function(name: "and", args: [encodedA, encodedB])
    )
    XCTAssertEqual(
      try encode(condA || condB),
      .function(name: "or", args: [encodedA, encodedB])
    )
    XCTAssertEqual(
      try encode(condA ^ condB),
      .function(name: "xor", args: [encodedA, encodedB])
    )
    XCTAssertEqual(
      try encode(!condA),
      .function(name: "not", args: [encodedA])
    )
    XCTAssertEqual(
      try encode(nor(condA, condB)),
      .function(name: "nor", args: [encodedA, encodedB])
    )
    XCTAssertEqual(
      try encode(nor([condA, condB])),
      .function(name: "nor", args: [encodedA, encodedB])
    )

    // between macro
    XCTAssertEqual(
      try encode(Field("price").between(10, 20)),
      .function(
        name: "and",
        args: [
          .function(
            name: "greater_than_or_equal",
            args: [.fieldReference("price"), .value(.integer(10))]
          ),
          .function(
            name: "less_than_or_equal",
            args: [.fieldReference("price"), .value(.integer(20))]
          ),
        ]
      )
    )

    // switchOn, ConditionalExpression, CurrentTimestamp, rand(), CurrentDocument, Variable
    XCTAssertEqual(
      try encode(switchOn(condA, Constant("one"), condB, Constant("two"), Constant("other"))),
      .function(
        name: "switch_on",
        args: [
          encodedA,
          .value(.string("one")),
          encodedB,
          .value(.string("two")),
          .value(.string("other")),
        ]
      )
    )
    XCTAssertEqual(
      try encode(ConditionalExpression(condA, then: Constant(1), else: Constant(0))),
      .function(
        name: "conditional",
        args: [encodedA, .value(.integer(1)), .value(.integer(0))]
      )
    )
    XCTAssertEqual(try encode(CurrentTimestamp()), .function(name: "current_timestamp", args: []))
    XCTAssertEqual(try encode(rand()), .function(name: "rand", args: []))
    XCTAssertEqual(try encode(RandomExpression()), .function(name: "rand", args: []))
    XCTAssertEqual(try encode(CurrentDocument()), .function(name: "current_document", args: []))
    XCTAssertEqual(try encode(Variable("v")), .variableReference("v"))

    // asBoolean works on all expression types without trapping
    XCTAssertEqual(try encode(Variable("flag").asBoolean()), .variableReference("flag"))
    XCTAssertEqual(try encode(Constant(true).asBoolean()), .value(.boolean(true)))
    XCTAssertEqual(try encode(Field("active").asBoolean()), .fieldReference("active"))

    // Math operations
    let x = Field("x")
    let y = Field("y")
    let mathChecks: [(FirebaseFirestore.Expression, String)] = [
      (x.abs(), "abs"),
      (x.trunc(), "trunc"),
      (x.truncToPrecision(2), "trunc"),
      (x.truncToPrecision(y), "trunc"),
      (x.ceil(), "ceil"),
      (x.floor(), "floor"),
      (x.ln(), "ln"),
      (x.pow(2), "pow"),
      (x.pow(y), "pow"),
      (x.round(), "round"),
      (x.sqrt(), "sqrt"),
      (x.exp(), "exp"),
      (x.add(1), "add"),
      (x.add(y), "add"),
      (x.subtract(1), "subtract"),
      (x.subtract(y), "subtract"),
      (x.multiply(2), "multiply"),
      (x.multiply(y), "multiply"),
      (x.divide(2), "divide"),
      (x.divide(y), "divide"),
      (x.mod(3), "mod"),
      (x.mod(y), "mod"),
      (x.logicalMaximum([1, 2]), "maximum"),
      (x.logicalMaximum([y]), "maximum"),
      (x.logicalMinimum([1, 2]), "minimum"),
      (x.logicalMinimum([y]), "minimum"),
    ]
    for (expr, expectedName) in mathChecks {
      if case let .function(name, _, _) = try encode(expr) {
        XCTAssertEqual(name, expectedName)
      } else {
        XCTFail("Expected function \(expectedName)")
      }
    }

    // Membership, checks, error/null/absent, document/path, type
    let miscChecks: [(FirebaseFirestore.Expression, String)] = [
      (x.greaterThan(1), "greater_than"),
      (x.greaterThan(y), "greater_than"),
      (x.greaterThanOrEqual(1), "greater_than_or_equal"),
      (x.greaterThanOrEqual(y), "greater_than_or_equal"),
      (x.lessThan(1), "less_than"),
      (x.lessThan(y), "less_than"),
      (x.lessThanOrEqual(1), "less_than_or_equal"),
      (x.lessThanOrEqual(y), "less_than_or_equal"),
      (x.equalAny([1, 2]), "equal_any"),
      (x.equalAny([Constant(1)]), "equal_any"),
      (x.equalAny(y), "equal_any"),
      (x.notEqualAny([1, 2]), "not_equal_any"),
      (x.notEqualAny([Constant(1)]), "not_equal_any"),
      (x.notEqualAny(y), "not_equal_any"),
      (x.exists(), "exists"),
      (x.isError(), "is_error"),
      (x.isAbsent(), "is_absent"),
      (x.documentId(), "document_id"),
      (x.collectionId(), "collection_id"),
      (x.parent(), "parent"),
      (x.ifError(y), "if_error"),
      (x.ifError("fallback"), "if_error"),
      (x.ifAbsent(0), "if_absent"),
      (x.ifNull(0), "if_null"),
      (x.ifNull(y), "if_null"),
      (x.coalesce([y, Constant(0)]), "coalesce"),
      (x.concat(["a", y]), "concat"),
      (x.type(), "type"),
      (x.isType("int64"), "is_type"),
    ]
    for (expr, expectedName) in miscChecks {
      if case let .function(name, _, _) = try encode(expr) {
        XCTAssertEqual(name, expectedName)
      } else {
        XCTFail("Expected function \(expectedName)")
      }
    }
  }

  func testArrayStringMapVectorAndTimestampExpressions() throws {
    let db = makeFirestore()
    let dbID = db.databaseID
    func encode(_ expr: FirebaseFirestore.Expression) throws -> PipelineValue {
      try PipelineHelper.toPipelineValue(expr, databaseID: dbID)
    }

    let arr = Field("arr")
    let str = Field("str")
    let map = Field("map")
    let vec = Field("vec")
    let ts = Field("ts")
    let other = Field("other")

    // Crucial array wire contracts: arrayTransformWithIndex -> 4-arg "array_transform",
    // arrayIndexOf -> "first", arrayLastIndexOf -> "last"
    XCTAssertEqual(
      try encode(
        arr.arrayTransformWithIndex(
          elementAlias: "el",
          indexAlias: "idx",
          transform: Variable("el").add(Variable("idx"))
        )
      ),
      .function(
        name: "array_transform",
        args: [
          .fieldReference("arr"),
          .value(.string("el")),
          .value(.string("idx")),
          .function(name: "add", args: [.variableReference("el"), .variableReference("idx")]),
        ]
      )
    )
    XCTAssertEqual(
      try encode(arr.arrayIndexOf("needle")),
      .function(
        name: "array_index_of",
        args: [.fieldReference("arr"), .value(.string("needle")), .value(.string("first"))]
      )
    )
    XCTAssertEqual(
      try encode(arr.arrayLastIndexOf("needle")),
      .function(
        name: "array_index_of",
        args: [.fieldReference("arr"), .value(.string("needle")), .value(.string("last"))]
      )
    )
    XCTAssertEqual(
      try encode(arr.arrayFilter(alias: "e", filter: Variable("e").greaterThan(0))),
      .function(
        name: "array_filter",
        args: [
          .fieldReference("arr"),
          .value(.string("e")),
          .function(name: "greater_than", args: [.variableReference("e"), .value(.integer(0))]),
        ]
      )
    )

    // Remaining array overloads
    let arrayExprs: [(FirebaseFirestore.Expression, String)] = [
      (arr.arrayReverse(), "array_reverse"),
      (arr.arrayConcat([other]), "array_concat"),
      (arr.arrayConcat([[1, 2]]), "array_concat"),
      (arr.arrayContains(1), "array_contains"),
      (arr.arrayContains(other), "array_contains"),
      (arr.arrayContainsAll([1, 2]), "array_contains_all"),
      (arr.arrayContainsAll([other]), "array_contains_all"),
      (arr.arrayContainsAll(other), "array_contains_all"),
      (arr.arrayContainsAny([1, 2]), "array_contains_any"),
      (arr.arrayContainsAny([other]), "array_contains_any"),
      (arr.arrayContainsAny(other), "array_contains_any"),
      (arr.arrayLength(), "array_length"),
      (arr.arrayTransform(elementAlias: "e", transform: Variable("e")), "array_transform"),
      (arr.arraySlice(offset: 1), "array_slice"),
      (arr.arraySlice(offset: other), "array_slice"),
      (arr.arraySlice(offset: 1, length: 2), "array_slice"),
      (arr.arraySlice(offset: other, length: other), "array_slice"),
      (arr.arraySlice(offset: 1, length: other), "array_slice"),
      (arr.arraySlice(offset: other, length: 2), "array_slice"),
      (arr.arrayFirst(), "array_first"),
      (arr.arrayFirstN(2), "array_first_n"),
      (arr.arrayFirstN(other), "array_first_n"),
      (arr.arrayLast(), "array_last"),
      (arr.arrayLastN(2), "array_last_n"),
      (arr.arrayLastN(other), "array_last_n"),
      (arr.arrayGet(0), "array_get"),
      (arr.arrayGet(other), "array_get"),
      (arr.arrayIndexOf(other), "array_index_of"),
      (arr.arrayLastIndexOf(other), "array_index_of"),
      (arr.arrayIndexOfAll(1), "array_index_of_all"),
      (arr.arrayIndexOfAll(other), "array_index_of_all"),
      (arr.arrayMaximum(), "maximum"),
      (arr.arrayMinimum(), "minimum"),
      (arr.arrayMaximumN(2), "maximum_n"),
      (arr.arrayMaximumN(other), "maximum_n"),
      (arr.arrayMinimumN(2), "minimum_n"),
      (arr.arrayMinimumN(other), "minimum_n"),
    ]
    for (expr, expectedName) in arrayExprs {
      if case let .function(name, _, _) = try encode(expr) {
        XCTAssertEqual(name, expectedName)
      } else {
        XCTFail("Expected array function \(expectedName)")
      }
    }

    // String & byte overloads
    let stringExprs: [(FirebaseFirestore.Expression, String)] = [
      (arr.join(delimiter: ","), "join"),
      (str.split(delimiter: ","), "split"),
      (str.split(delimiter: other), "split"),
      (str.length(), "length"),
      (str.charLength(), "char_length"),
      (str.byteLength(), "byte_length"),
      (str.like("%a%"), "like"),
      (str.like(other), "like"),
      (str.regexContains("a+"), "regex_contains"),
      (str.regexContains(other), "regex_contains"),
      (str.regexFind("a+"), "regex_find"),
      (str.regexFind(other), "regex_find"),
      (str.regexFindAll("a+"), "regex_find_all"),
      (str.regexFindAll(other), "regex_find_all"),
      (str.regexMatch("^a$"), "regex_match"),
      (str.regexMatch(other), "regex_match"),
      (str.stringContains("a"), "string_contains"),
      (str.stringContains(other), "string_contains"),
      (str.startsWith("a"), "starts_with"),
      (str.startsWith(other), "starts_with"),
      (str.endsWith("z"), "ends_with"),
      (str.endsWith(other), "ends_with"),
      (str.toLower(), "to_lower"),
      (str.toUpper(), "to_upper"),
      (str.trim(), "trim"),
      (str.trim(" "), "trim"),
      (str.trim(other), "trim"),
      (str.ltrim(), "ltrim"),
      (str.ltrim(" "), "ltrim"),
      (str.ltrim(other), "ltrim"),
      (str.rtrim(), "rtrim"),
      (str.rtrim(" "), "rtrim"),
      (str.rtrim(other), "rtrim"),
      (str.stringRepeat(3), "string_repeat"),
      (str.stringRepeat(other), "string_repeat"),
      (str.stringReplaceAll("a", with: "b"), "string_replace_all"),
      (str.stringReplaceAll(other, with: other), "string_replace_all"),
      (str.stringReplaceOne("a", with: "b"), "string_replace_one"),
      (str.stringReplaceOne(other, with: other), "string_replace_one"),
      (str.stringIndexOf("a"), "string_index_of"),
      (str.stringIndexOf(other), "string_index_of"),
      (str.stringConcat(["x"]), "string_concat"),
      (str.stringConcat([other]), "string_concat"),
      (str.reverse(), "reverse"),
      (str.stringReverse(), "string_reverse"),
      (str.substring(position: 0), "substring"),
      (str.substring(position: 0, length: 3), "substring"),
      (str.substring(position: other), "substring"),
      (str.substring(position: other, length: other), "substring"),
    ]
    for (expr, expectedName) in stringExprs {
      if case let .function(name, _, _) = try encode(expr) {
        XCTAssertEqual(name, expectedName)
      } else {
        XCTFail("Expected string function \(expectedName)")
      }
    }

    // Map overloads
    let mapExprs: [(FirebaseFirestore.Expression, String)] = [
      (map.getField("k"), "get_field"),
      (map.getField(other), "get_field"),
      (map.mapGet("k"), "map_get"),
      (map.mapRemove("k"), "map_remove"),
      (map.mapRemove(other), "map_remove"),
      (map.mapMerge([["a": 1]]), "map_merge"),
      (map.mapMerge([other]), "map_merge"),
      (map.mapSet("k", 1, "k2", 2), "map_set"),
      (map.mapSet(Constant("k"), Constant(1), Constant("k2"), Constant(2)), "map_set"),
      (map.mapKeys(), "map_keys"),
      (map.mapValues(), "map_values"),
      (map.mapEntries(), "map_entries"),
    ]
    for (expr, expectedName) in mapExprs {
      if case let .function(name, _, _) = try encode(expr) {
        XCTAssertEqual(name, expectedName)
      } else {
        XCTFail("Expected map function \(expectedName)")
      }
    }

    // Vector overloads: [Double] encodes as VectorValue constant (matching Android & JS)
    let rawVec = [1.0, 2.0]
    let vecVal = FirebaseFirestore.VectorValue(rawVec)
    let expectedVec = PipelineValue.value(.vector(FirestoreCore.VectorValue(rawVec)))
    XCTAssertEqual(
      try encode(vec.vectorLength()),
      .function(name: "vector_length", args: [.fieldReference("vec")])
    )
    XCTAssertEqual(
      try encode(vec.cosineDistance(rawVec)),
      .function(name: "cosine_distance", args: [.fieldReference("vec"), expectedVec])
    )
    XCTAssertEqual(
      try encode(vec.cosineDistance(vecVal)),
      .function(name: "cosine_distance", args: [.fieldReference("vec"), expectedVec])
    )
    XCTAssertEqual(
      try encode(vec.cosineDistance(other)),
      .function(name: "cosine_distance", args: [.fieldReference("vec"), .fieldReference("other")])
    )
    XCTAssertEqual(
      try encode(vec.dotProduct(rawVec)),
      .function(name: "dot_product", args: [.fieldReference("vec"), expectedVec])
    )
    XCTAssertEqual(
      try encode(vec.dotProduct(vecVal)),
      .function(name: "dot_product", args: [.fieldReference("vec"), expectedVec])
    )
    XCTAssertEqual(
      try encode(vec.dotProduct(other)),
      .function(name: "dot_product", args: [.fieldReference("vec"), .fieldReference("other")])
    )
    XCTAssertEqual(
      try encode(vec.euclideanDistance(rawVec)),
      .function(name: "euclidean_distance", args: [.fieldReference("vec"), expectedVec])
    )
    XCTAssertEqual(
      try encode(vec.euclideanDistance(vecVal)),
      .function(name: "euclidean_distance", args: [.fieldReference("vec"), expectedVec])
    )
    XCTAssertEqual(
      try encode(vec.euclideanDistance(other)),
      .function(
        name: "euclidean_distance",
        args: [.fieldReference("vec"), .fieldReference("other")]
      )
    )

    // Crucial timestamp wire contracts: timestamp_trunc, arg order for add/subtract/diff/extract
    XCTAssertEqual(
      try encode(ts.timestampTruncate(granularity: .weekMonday)),
      .function(
        name: "timestamp_trunc",
        args: [.fieldReference("ts"), .value(.string("week(monday)"))]
      )
    )
    XCTAssertEqual(
      try encode(ts.timestampTruncate(granularity: .day, timezone: "UTC")),
      .function(
        name: "timestamp_trunc",
        args: [.fieldReference("ts"), .value(.string("day")), .value(.string("UTC"))]
      )
    )
    XCTAssertEqual(
      try encode(ts.timestampAdd(5, .hour)),
      .function(
        name: "timestamp_add",
        args: [.fieldReference("ts"), .value(.string("hour")), .value(.integer(5))]
      )
    )
    XCTAssertEqual(
      try encode(ts.timestampAdd(amount: other, unit: TimeUnit.day)),
      .function(
        name: "timestamp_add",
        args: [.fieldReference("ts"), .value(.string("day")), .fieldReference("other")]
      )
    )
    XCTAssertEqual(
      try encode(ts.timestampSubtract(3, .minute)),
      .function(
        name: "timestamp_subtract",
        args: [.fieldReference("ts"), .value(.string("minute")), .value(.integer(3))]
      )
    )
    XCTAssertEqual(
      try encode(ts.timestampSubtract(amount: other, unit: TimeUnit.second)),
      .function(
        name: "timestamp_subtract",
        args: [.fieldReference("ts"), .value(.string("second")), .fieldReference("other")]
      )
    )
    XCTAssertEqual(
      try encode(ts.timestampDiff(other, .day)),
      .function(
        name: "timestamp_diff",
        args: [.fieldReference("ts"), .fieldReference("other"), .value(.string("day"))]
      )
    )
    XCTAssertEqual(
      try encode(ts.timestampExtract(part: .dayOfWeek, timezone: "America/New_York")),
      .function(
        name: "timestamp_extract",
        args: [
          .fieldReference("ts"),
          .value(.string("dayofweek")),
          .value(.string("America/New_York")),
        ]
      )
    )
    XCTAssertEqual(
      try encode(ts.unixMicrosToTimestamp()),
      .function(name: "unix_micros_to_timestamp", args: [.fieldReference("ts")])
    )
    XCTAssertEqual(
      try encode(ts.timestampToUnixMicros()),
      .function(name: "timestamp_to_unix_micros", args: [.fieldReference("ts")])
    )
    XCTAssertEqual(
      try encode(ts.unixMillisToTimestamp()),
      .function(name: "unix_millis_to_timestamp", args: [.fieldReference("ts")])
    )
    XCTAssertEqual(
      try encode(ts.timestampToUnixMillis()),
      .function(name: "timestamp_to_unix_millis", args: [.fieldReference("ts")])
    )
    XCTAssertEqual(
      try encode(ts.unixSecondsToTimestamp()),
      .function(name: "unix_seconds_to_timestamp", args: [.fieldReference("ts")])
    )
    XCTAssertEqual(
      try encode(ts.timestampToUnixSeconds()),
      .function(name: "timestamp_to_unix_seconds", args: [.fieldReference("ts")])
    )

    // Verify TimeUnit (6), TimeGranularity (19), TimePart (21) raw values
    XCTAssertEqual(
      [
        TimeUnit.microsecond, .millisecond, .second, .minute, .hour, .day,
      ].map(\.rawValue),
      ["microsecond", "millisecond", "second", "minute", "hour", "day"]
    )
    XCTAssertEqual(
      [
        TimeGranularity.microsecond, .millisecond, .second, .minute, .hour, .day, .week,
        .weekMonday, .weekTuesday, .weekWednesday, .weekThursday, .weekFriday, .weekSaturday,
        .weekSunday, .isoweek, .month, .quarter, .year, .isoyear,
      ].map(\.rawValue),
      [
        "microsecond", "millisecond", "second", "minute", "hour", "day", "week",
        "week(monday)", "week(tuesday)", "week(wednesday)", "week(thursday)", "week(friday)",
        "week(saturday)", "week(sunday)", "isoweek", "month", "quarter", "year", "isoyear",
      ]
    )
    XCTAssertEqual(
      [
        TimePart.microsecond, .millisecond, .second, .minute, .hour, .dayOfWeek, .day, .dayOfYear,
        .week, .weekMonday, .weekTuesday, .weekWednesday, .weekThursday, .weekFriday,
        .weekSaturday, .weekSunday, .isoweek, .month, .quarter, .year, .isoyear,
      ].map(\.rawValue),
      [
        "microsecond", "millisecond", "second", "minute", "hour", "dayofweek", "day", "dayofyear",
        "week", "week(monday)", "week(tuesday)", "week(wednesday)", "week(thursday)",
        "week(friday)", "week(saturday)", "week(sunday)", "isoweek", "month", "quarter", "year",
        "isoyear",
      ]
    )
  }

  func testAllConstantAndBsonTypesEncodeCleanly() throws {
    let db = makeFirestore()
    let dbID = db.databaseID
    let docRef = db.document("books/book1")
    let rawData = Data([0x01, 0x02, 0x03])

    // All 10 public Constant initializers + .nil
    let constants: [Constant] = [
      .nil,
      Constant(42),
      Constant(3.14),
      Constant("hello"),
      Constant(true),
      Constant(rawData),
      Constant(FirebaseFirestore.GeoPoint(latitude: 1.5, longitude: 2.5)),
      Constant(FirebaseFirestore.Timestamp(seconds: 100, nanoseconds: 0)),
      Constant(Date(timeIntervalSince1970: 100)),
      Constant(docRef),
      Constant(FirebaseFirestore.VectorValue([1.0, 2.0])),
    ]
    for c in constants {
      _ = try PipelineHelper.toPipelineValue(c, databaseID: dbID)
    }

    // All 9 BSON extended types via PipelineHelper.sendableToExpr
    let bsonValues: [Sendable] = [
      MinKey.shared,
      MaxKey.shared,
      Int32Value(7),
      Decimal128Value("123.45"),
      BSONObjectId("507f1f77bcf86cd799439011"),
      BSONTimestamp(seconds: 10, increment: 2),
      RegexValue(pattern: "^abc$", options: "i"),
      Blob(bytes: rawData),
      Blob(bsonBinary: rawData, subtype: 5),
      FirebaseFirestore.VectorValue([3.0, 4.0]),
    ]
    let encoded = try bsonValues.map {
      try PipelineHelper.toPipelineValue(PipelineHelper.sendableToExpr($0), databaseID: dbID)
    }
    XCTAssertEqual(encoded[0], .value(.minKey()))
    XCTAssertEqual(encoded[1], .value(.maxKey()))
    XCTAssertEqual(encoded[2], .value(.int32(7)))
    XCTAssertEqual(encoded[3], .value(.decimal128("123.45")))
    XCTAssertEqual(encoded[4], .value(.bsonObjectId("507f1f77bcf86cd799439011")))
    XCTAssertEqual(encoded[5], .value(.bsonTimestamp(seconds: 10, increment: 2)))
    XCTAssertEqual(encoded[6], .value(.regex(pattern: "^abc$", options: "i")))
    XCTAssertEqual(encoded[7], .value(.bytes(rawData)))
    XCTAssertEqual(encoded[8], .value(.bsonBinary(subtype: 5, payload: rawData)))
    XCTAssertEqual(encoded[9], .value(.vector(FirestoreCore.VectorValue([3.0, 4.0]))))
  }

  // MARK: - Subqueries, DML & Query-to-Pipeline

  func testSubqueriesAndDmlAndLiteralsWireEncoding() throws {
    let db = makeFirestore()

    // Subcollection subquery -> array / scalar expressions
    let sub = Subcollection("reviews")
      .where(Field("bookId").equal(Variable("bid")))
      .select([Field("reviewer")])
    let outer = db.pipeline()
      .collection("books")
      .define([Field("id").as("bid")])
      .addFields([
        sub.toArrayExpression().as("reviewers"),
        sub.toScalarExpression().as("topReviewer"),
      ])
    let outerStages = try buildStages(outer, db: db)
    XCTAssertEqual(outerStages.map(\.name), ["collection", "let", "add_fields"])
    if case let .map(fields) = outerStages[2].args[0],
       case let .function(arrName, arrArgs, _) = fields[RawUTF8Key("reviewers")],
       case let .pipeline(subStages) = arrArgs.first {
      XCTAssertEqual(arrName, "array")
      XCTAssertEqual(
        subStages.first,
        PipelineStage(name: "subcollection", args: [.value(.string("reviews"))])
      )
    } else {
      XCTFail("Expected array(pipeline([subcollection...]))")
    }

    // DML stages: delete, update (variadic & array), insert (all option combinations), upsert
    let dmlStages = try buildStages(
      db.pipeline()
        .literals(
          ["id": "doc1", "computed": Constant(2).add(3)],
          ["id": "doc2", "computed": 10]
        )
        .update(Constant(true).as("active"), Field("computed").add(1).as("computed"))
        .update([Constant("v2").as("ver")])
        .insert(collectionPath: "archive", documentIdExpression: Field("id"))
        .insert()
        .upsert(Constant("u").as("tag"))
        .upsert([Constant("u2").as("tag2")])
        .upsert(
          collectionPath: "backup",
          documentIdExpression: Field("id"),
          additionalFields: [Constant(1).as("v")]
        )
        .delete(),
      db: db
    )
    XCTAssertEqual(dmlStages.map(\.name), [
      "literals", "update", "update", "insert", "insert", "upsert", "upsert", "upsert", "delete",
    ])
    XCTAssertEqual(dmlStages[0].args.count, 2)
    XCTAssertEqual(
      dmlStages[3],
      PipelineStage(
        name: "insert",
        args: [],
        options: [
          "collection": .referencePath("/archive"),
          "document_id": .fieldReference("id"),
        ]
      )
    )
    XCTAssertEqual(dmlStages[4], PipelineStage(name: "insert", args: [], options: [:]))
    XCTAssertEqual(
      dmlStages[7],
      PipelineStage(
        name: "upsert",
        args: [.mapFromStrings(["v": .value(.integer(1))])],
        options: [
          "collection": .referencePath("/backup"),
          "document_id": .fieldReference("id"),
        ]
      )
    )
    XCTAssertEqual(dmlStages[8], PipelineStage(name: "delete"))

    // Query-to-Pipeline
    let query = db.collection("books")
      .whereField("rating", isGreaterThan: 4.0)
      .order(by: "rating", descending: true)
      .limit(to: 3)
    let converted = try buildStages(db.pipeline().create(from: query), db: db)
    XCTAssertEqual(
      converted.first,
      PipelineStage(name: "collection", args: [.referencePath("/books")])
    )
    XCTAssertTrue(converted.contains { $0.name == "where" })
    XCTAssertTrue(converted.contains { $0.name == "sort" })
    XCTAssertEqual(converted.last, PipelineStage(name: "limit", args: [.value(.integer(3))]))
  }

  // MARK: - PipelineResult Escaped Field Paths, NSNull & AnyHashable Compatibility

  func testPipelineResultEscapedFieldPathAndDataBridging() throws {
    let db = makeFirestore()
    let key = DocumentKey(path: ResourcePath(["books", "book1"]))
    let createTS = FirestoreCore.Timestamp(seconds: 1_700_000_000, nanoseconds: 0)
    let updateTS = FirestoreCore.Timestamp(seconds: 1_700_000_100, nanoseconds: 0)

    let obj = ObjectValue([
      RawUTF8Key("title"): .string("Dune"),
      RawUTF8Key("nullField"): .null,
      RawUTF8Key("scores"): .array([.integer(1), .integer(2), .integer(3)]),
      RawUTF8Key("nestedField"): .map([
        RawUTF8Key("level.1"): .map([
          RawUTF8Key("level.2"): .boolean(true),
        ]),
      ]),
      RawUTF8Key("bsonInt"): .int32(99),
      RawUTF8Key("bsonDec"): .decimal128("12.34"),
      RawUTF8Key("bsonMin"): .minKey(),
    ])
    let coreResult = PipelineDocumentResult(
      key: key,
      data: obj,
      createTime: createTS,
      updateTime: updateTS
    )
    let result = FirebaseFirestore.PipelineResult(coreResult: coreResult, firestore: db)

    XCTAssertEqual(result.id, "book1")
    XCTAssertEqual(result.ref?.path, "books/book1")
    XCTAssertEqual(result.createTime?.seconds, 1_700_000_000)
    XCTAssertEqual(result.updateTime?.seconds, 1_700_000_100)

    // NSNull -> nil in get() and key-preserved nil in data
    XCTAssertNil(result.get("nullField"))
    XCTAssertTrue(result.data.keys.contains("nullField"))
    XCTAssertNil(result.data["nullField"] ?? nil)

    // Field with backtick-escaped dotted segments resolves accurately
    let escapedPath = FirebaseFirestore.FieldPath(["nestedField", "level.1", "level.2"])
    let escapedField = Field(escapedPath)
    XCTAssertEqual(escapedField.fieldName, "nestedField.`level.1`.`level.2`")
    XCTAssertEqual(result.get(escapedPath) as? Bool, true)
    XCTAssertEqual(result.get(escapedField) as? Bool, true)
    XCTAssertEqual(result.get("title") as? String, "Dune")
    XCTAssertEqual(result.get("scores") as? [Int], [1, 2, 3])
    XCTAssertEqual(result.get("bsonInt") as? Int32Value, Int32Value(99))
    XCTAssertEqual(result.get("bsonDec") as? Decimal128Value, Decimal128Value("12.34"))
    XCTAssertEqual(result.get("bsonMin") as? MinKey, MinKey.shared)

    // Nameless aggregate result row with nil metadata and AnyHashable cast compatibility
    let aggCore = PipelineDocumentResult(
      key: nil,
      data: ObjectValue([
        RawUTF8Key("foo"): .integer(1),
        RawUTF8Key("bar"): .array([.integer(0), .integer(2), .integer(4)]),
        RawUTF8Key("empty"): .null,
      ]),
      createTime: nil,
      updateTime: nil
    )
    let aggResult = FirebaseFirestore.PipelineResult(coreResult: aggCore, firestore: db)
    XCTAssertNil(aggResult.id)
    XCTAssertNil(aggResult.ref)
    XCTAssertNil(aggResult.createTime)
    XCTAssertNil(aggResult.updateTime)
    let hashableDict = aggResult.data as? [String: AnyHashable?]
    XCTAssertNotNil(hashableDict)
    XCTAssertEqual(hashableDict?["foo"], AnyHashable(1))
    XCTAssertEqual(hashableDict?["bar"], AnyHashable([0, 2, 4]))
    XCTAssertTrue(hashableDict?.keys.contains("empty") == true)
    XCTAssertNil(hashableDict?["empty"] ?? nil)

    // Verify PipelineTests & TestHelper cast patterns on empty/nested arrays & maps.
    let richCore = PipelineDocumentResult(
      key: nil,
      data: ObjectValue([
        RawUTF8Key("empty_keys"): .array([]),
        RawUTF8Key("empty_values"): .array([]),
        RawUTF8Key("nested_values"): .array([
          .map([RawUTF8Key("ok"): .boolean(true)]),
        ]),
        RawUTF8Key("entries"): .array([
          .map([RawUTF8Key("k"): .string("foo"), RawUTF8Key("v"): .integer(1)]),
        ]),
        RawUTF8Key("awards"): .map([
          RawUTF8Key("hugo"): .boolean(true),
          RawUTF8Key("others"): .map([
            RawUTF8Key("year"): .integer(1980),
          ]),
        ]),
      ]),
      createTime: nil,
      updateTime: nil
    )
    let richResult = FirebaseFirestore.PipelineResult(coreResult: richCore, firestore: db)
    XCTAssertEqual(richResult.data["empty_keys"] as? [String], [])
    XCTAssertEqual(richResult.data["empty_values"] as? [Int], [])
    XCTAssertEqual(richResult.data["nested_values"] as? [[String: Bool]], [["ok": true]])
    let entries = richResult.data["entries"] as? [[String: Any]]
    XCTAssertEqual(entries?.count, 1)
    XCTAssertEqual(entries?[0]["k"] as? String, "foo")
    XCTAssertEqual(entries?[0]["v"] as? Int, 1)
    let awards = richResult.data["awards"] as? [String: Sendable?]
    XCTAssertEqual(awards?["hugo"] as? Bool, true)
    let others = awards?["others"] as? [String: Sendable?]
    XCTAssertEqual(others?["year"] as? Int, 1980)
  }

  // MARK: - Deferred Validation & Recursive Subquery Error Propagation

  func testDeferredValidationAndRecursiveSubqueryErrorPropagation() async {
    let db = makeFirestore()

    // 1. Isolated Subcollection direct execute()
    await assertExecuteThrows(
      Subcollection("reviews"),
      expectedCode: .invalidArgument,
      messageContains: "This pipeline was created without a database (e.g., as a subcollection pipeline) and cannot be executed directly. It can only be used as part of another pipeline."
    )

    // 2. Empty literals([])
    await assertExecuteThrows(
      db.pipeline().literals([]),
      expectedCode: .invalidArgument,
      messageContains: "The 'literals' stage requires at least one document."
    )

    // 3. FieldValue sentinel inside literals
    await assertExecuteThrows(
      db.pipeline().literals([["a": ["b": FieldValue.serverTimestamp()]]]),
      expectedCode: .invalidArgument,
      messageContains: "Function literals() called with invalid data. FieldValue.serverTimestamp() can only be used with update() and set() (found in field a.b)"
    )
    await assertExecuteThrows(
      db.pipeline().literals([["arr": [FieldValue.increment(Int64(1))]]]),
      expectedCode: .invalidArgument,
      messageContains: "Function literals() called with invalid data. FieldValue.increment() can only be used with update() and set() (found in field arr)"
    )

    // 4. Duplicate aliases in selectables (select, addFields, define, distinct, aggregate groups,
    // update, upsert)
    await assertExecuteThrows(
      db.pipeline().collection("c").select([Field("a").as("dup"), Field("b").as("dup")]),
      expectedCode: .invalidArgument,
      messageContains: "Duplicate alias 'dup' found in selectables."
    )
    await assertExecuteThrows(
      db.pipeline().collection("c").addFields([Constant(1).as("x"), Constant(2).as("x")]),
      expectedCode: .invalidArgument,
      messageContains: "Duplicate alias 'x' found in selectables."
    )
    await assertExecuteThrows(
      db.pipeline().collection("c").define([Field("a").as("v"), Field("b").as("v")]),
      expectedCode: .invalidArgument,
      messageContains: "Duplicate alias 'v' found in selectables."
    )
    await assertExecuteThrows(
      db.pipeline().collection("c").distinct([Field("a").as("g"), Field("b").as("g")]),
      expectedCode: .invalidArgument,
      messageContains: "Duplicate alias 'g' found in selectables."
    )
    await assertExecuteThrows(
      db.pipeline().collection("c").aggregate(
        [CountAll().as("cnt")],
        groups: [Field("a").as("bax"), Field("b").as("bax")]
      ),
      expectedCode: .invalidArgument,
      messageContains: "Duplicate alias 'bax' found in selectables."
    )
    await assertExecuteThrows(
      db.pipeline().collection("c").update(Constant(1).as("u"), Constant(2).as("u")),
      expectedCode: .invalidArgument,
      messageContains: "Duplicate alias 'u' found in selectables."
    )
    await assertExecuteThrows(
      db.pipeline().collection("c").upsert(Constant(1).as("u"), Constant(2).as("u")),
      expectedCode: .invalidArgument,
      messageContains: "Duplicate alias 'u' found in selectables."
    )

    // 5. Duplicate aliases in fields (aggregate accumulators & addWindowFields)
    await assertExecuteThrows(
      db.pipeline().collection("c").aggregate([CountAll().as("cnt"), Field("a").count().as("cnt")]),
      expectedCode: .invalidArgument,
      messageContains: "Duplicate alias 'cnt' found in fields."
    )
    await assertExecuteThrows(
      db.pipeline().collection("c").addWindowFields(
        window: .partition(["p"]),
        fields: [Field("a").sum().as("w"), Rank().as("w")]
      ),
      expectedCode: .invalidArgument,
      messageContains: "Duplicate alias 'w' found in fields."
    )

    // 6. Empty collectionPath in insert / upsert
    await assertExecuteThrows(
      db.pipeline().collection("c").insert(collectionPath: ""),
      expectedCode: .invalidArgument,
      messageContains: "collectionPath must not be empty."
    )
    await assertExecuteThrows(
      db.pipeline().collection("c").upsert(collectionPath: ""),
      expectedCode: .invalidArgument,
      messageContains: "collectionPath must not be empty."
    )

    // 7. Deeply nested 3-level subquery error propagation
    let level3 = db.pipeline().collection("c")
      .select([Field("foo").as("deep_dup"), Field("bar").as("deep_dup")])
    let level2 = db.pipeline().collection("c")
      .addFields([level3.toScalarExpression().as("nested_bad")])
    let level1 = db.pipeline().collection("c")
      .addFields([level2.toArrayExpression().as("sub_data")])
    await assertExecuteThrows(
      level1,
      expectedCode: .invalidArgument,
      messageContains: "Duplicate alias 'deep_dup' found in selectables."
    )

    // 8. Query-to-Pipeline limit(toLast:) without orderBy
    await assertExecuteThrows(
      db.pipeline().create(from: db.collection("c").limit(toLast: 2)),
      expectedCode: .invalidArgument,
      messageContains: "limit(toLast:) queries require specifying at least one OrderBy() clause."
    )

    // 9. Cross-database CollectionReference / DocumentReference / Query throw synchronously
    let otherDB = makeFirestore(projectID: "other-project")
    let collExc = catchObjCException {
      _ = db.pipeline().collection(otherDB.collection("books"))
    }
    XCTAssertEqual(collExc?.domain, "FIRInvalidArgumentException")
    XCTAssertTrue(
      (collExc?.userInfo["ExceptionReason"] as? String)?
        .contains("Invalid CollectionReference") == true
    )

    let collForceIdxExc = catchObjCException {
      _ = db.pipeline().collection(otherDB.collection("books"), forceIndex: "idx")
    }
    XCTAssertEqual(collForceIdxExc?.domain, "FIRInvalidArgumentException")
    XCTAssertTrue(
      (collForceIdxExc?.userInfo["ExceptionReason"] as? String)?
        .contains("Invalid CollectionReference") == true
    )

    let docExc = catchObjCException {
      _ = db.pipeline().documents([otherDB.document("books/doc1")])
    }
    XCTAssertEqual(docExc?.domain, "FIRInvalidArgumentException")
    XCTAssertTrue(
      (docExc?.userInfo["ExceptionReason"] as? String)?
        .contains("Invalid DocumentReference") == true
    )

    let queryExc = catchObjCException {
      _ = db.pipeline().create(from: otherDB.collection("books"))
    }
    XCTAssertEqual(queryExc?.domain, "FIRInvalidArgumentException")
    XCTAssertTrue(
      (queryExc?.userInfo["ExceptionReason"] as? String)?
        .contains("Invalid Query") == true
    )
  }

  // MARK: - Deferred Stubs: Clean Construction, Zero Wire Emission, Unimplemented at Execute

  func testR2StubsConstructCleanlyEmitZeroWireAndThrowUnimplemented() async {
    let db = makeFirestore()
    let collRef = db.collection("restaurants")
    let location = FirebaseFirestore.GeoPoint(latitude: 39.7, longitude: -105.0)

    // Every stubbed pipeline constructs cleanly without trapping and fails with .unimplemented
    let stubPipelines: [(String, Pipeline)] = [
      (
        "search(query: Expression)",
        db.pipeline().collection("restaurants").search(
          query: DocumentMatches("waffles"),
          languageCode: "en",
          retrievalDepth: 100,
          sort: [Score().descending()],
          offset: 0,
          limit: 10,
          addFields: [Score().as("searchScore")]
        )
      ),
      (
        "search(query: String)",
        db.pipeline().collection("restaurants").search(query: "breakfast -diner")
      ),
      (
        "DocumentMatches in where",
        db.pipeline().collection("restaurants").where(DocumentMatches("waffles"))
      ),
      (
        "Score in select",
        db.pipeline().collection("restaurants").select([Score().as("s")])
      ),
      (
        "Field.geoDistance in where",
        db.pipeline().collection("restaurants")
          .where(Field("location").geoDistance(location).lessThan(1000))
      ),
      (
        "ErrorExpression in addFields",
        db.pipeline().collection("restaurants").addFields([ErrorExpression("boom").as("err")])
      ),
      (
        "ErrorExpression nested in subquery",
        db.pipeline().collection("restaurants").addFields([
          Subcollection("reviews")
            .select([ErrorExpression("nested").as("e")])
            .toArrayExpression()
            .as("sub"),
        ])
      ),
      (
        "collection(path, forceIndex:)",
        db.pipeline().collection("restaurants", forceIndex: "primary")
      ),
      (
        "collection(collRef, forceIndex:)",
        db.pipeline().collection(collRef, forceIndex: "primary")
      ),
      (
        "collectionGroup(id, forceIndex:)",
        db.pipeline().collectionGroup("restaurants", forceIndex: "primary")
      ),
    ]

    for (label, pipeline) in stubPipelines {
      XCTAssertThrowsError(
        try pipeline.buildStructuredPipeline(databaseID: db.databaseID),
        "\(label) must never produce wire stages"
      ) { err in
        let nsErr = err as NSError
        XCTAssertEqual(nsErr.code, FirestoreErrorCode.unimplemented.rawValue, label)
      }
      await assertExecuteThrows(
        pipeline,
        expectedCode: .unimplemented,
        messageContains: "TODO:"
      )
    }

    // Verify normal collection/collectionGroup with forceIndex == nil work normally with no options
    let normalCollStages = try! buildStages(
      db.pipeline().collection("restaurants", forceIndex: nil),
      db: db
    )
    XCTAssertEqual(normalCollStages, [
      PipelineStage(name: "collection", args: [.referencePath("/restaurants")], options: [:]),
    ])
    let normalGroupStages = try! buildStages(
      db.pipeline().collectionGroup("restaurants", forceIndex: nil),
      db: db
    )
    XCTAssertEqual(normalGroupStages, [
      PipelineStage(
        name: "collection_group",
        args: [.referencePath(""), .value(.string("restaurants"))],
        options: [:]
      ),
    ])
  }

  // MARK: - End-to-End Mock Transport Execution

  func testExecutePipelineEndToEndOverMockTransport() async throws {
    let transport = MockFirestoreTransport()
    let db = makeFirestore(transport: transport)
    let serializer = RemoteSerializer(databaseID: db.databaseID)

    // Craft a realistic ExecutePipelineResponse frame containing 1 document and execution_time
    var docWriter = ProtobufWriter()
    docWriter.writeString(
      fieldNumber: 1,
      value: "projects/test-project/databases/(default)/documents/books/book1"
    )
    docWriter.writeMessage(fieldNumber: 2) { entry in
      entry.writeString(fieldNumber: 1, value: "title")
      entry.writeMessage(fieldNumber: 2) { val in
        val.writeString(fieldNumber: 17, value: "Dune")
      }
    }
    docWriter.writeMessage(fieldNumber: 3) { ts in
      ts.writeInt64(fieldNumber: 1, value: 1_700_000_010)
    }
    docWriter.writeMessage(fieldNumber: 4) { ts in
      ts.writeInt64(fieldNumber: 1, value: 1_700_000_020)
    }

    var respWriter = ProtobufWriter()
    respWriter.writeBytes(fieldNumber: 2, value: docWriter.data)
    respWriter.writeMessage(fieldNumber: 3) { ts in
      ts.writeInt64(fieldNumber: 1, value: 1_700_000_050)
    }
    let responseFrame = respWriter.data

    let capturedRequest = RequestCaptureBox()
    await transport.setServerStreamHandler { path, requestBytes, _ in
      capturedRequest.record(path: path, bytes: requestBytes)
      return [
        .initialHeaders(GRPCMetadata()),
        .message(responseFrame),
        .closed(GRPCStatus(code: .ok)),
      ]
    }

    let snapshot = try await db.pipeline()
      .collection("books")
      .where(Field("title").equal("Dune"))
      .execute(options: .init(isAtomic: true))

    XCTAssertEqual(capturedRequest.path, Datastore.executePipelineRPCPath)
    let expectedReqBytes = try serializer.encodeExecutePipelineRequestBytes(
      StructuredPipeline(stages: [
        PipelineStage(name: "collection", args: [.referencePath("/books")]),
        PipelineStage(
          name: "where",
          args: [
            .function(
              name: "equal",
              args: [.fieldReference("title"), .value(.string("Dune"))]
            ),
          ]
        ),
      ]),
      options: ExecutePipelineOptions(isAtomic: true)
    )
    XCTAssertEqual(capturedRequest.bytes, expectedReqBytes)

    XCTAssertEqual(snapshot.executionTime.seconds, 1_700_000_050)
    XCTAssertEqual(snapshot.results.count, 1)
    XCTAssertEqual(snapshot.results[0].id, "book1")
    XCTAssertEqual(snapshot.results[0].ref?.path, "books/book1")
    XCTAssertEqual(snapshot.results[0].get("title") as? String, "Dune")
    XCTAssertEqual(snapshot.results[0].createTime?.seconds, 1_700_000_010)
    XCTAssertEqual(snapshot.results[0].updateTime?.seconds, 1_700_000_020)

    try await db.terminate()
  }
}

private final class RequestCaptureBox: @unchecked Sendable {
  private let lock = NSLock()
  private var _path: String?
  private var _bytes: Data?

  var path: String? {
    lock.lock()
    defer { lock.unlock() }
    return _path
  }

  var bytes: Data? {
    lock.lock()
    defer { lock.unlock() }
    return _bytes
  }

  func record(path: String, bytes: Data) {
    lock.lock()
    _path = path
    _bytes = bytes
    lock.unlock()
  }
}
