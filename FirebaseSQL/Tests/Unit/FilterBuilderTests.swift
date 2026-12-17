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

import Foundation
import XCTest

@testable import FirebaseSQL

final class FilterBuilderTests: XCTestCase {
  /// Sends a read of `todos` with the filters that `addFilters` adds, and returns the decoded
  /// filters of its query string.
  private func sentFilters(_ addFilters: (FilterBuilder) -> FilterBuilder,
                           file: StaticString = #filePath,
                           line: UInt = #line) async throws -> [String] {
    let fixture = SQLFixture()
    let request = try await fixture.send(addFilters(fixture.sql.from("todos").select()),
                                         file: file, line: line)
    return request.filters
  }

  // MARK: - Comparison filters

  func testComparisonFiltersSendTheOperatorAndTheValue() async throws {
    let sent = try await sentFilters {
      $0.eq("a", value: 1).neq("b", value: "x").gt("c", value: 1.5).gte("d", value: 10)
        .lt("e", value: "2026-01-01").lte("f", value: true)
    }

    XCTAssertEqual(sent, [
      "a=eq.1", "b=neq.x", "c=gt.1.5", "d=gte.10", "e=lt.2026-01-01", "f=lte.true",
    ])
  }

  func testStringValuesAreSentWithoutQuotesAndPercentEncoded() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").select().eq("title", value: "a,b (c) \"d\" &x=y+z/%")
    )

    XCTAssertEqual(request.filters, ["title=eq.a,b (c) \"d\" &x=y+z/%"])
    XCTAssertEqual(
      request.relativeURL,
      "/todos?select=%2A&title=eq.a%2Cb%20%28c%29%20%22d%22%20%26x%3Dy%2Bz%2F%25"
    )
  }

  func testValuesOfEveryTypeAreSentAsTheirText() async throws {
    let uuid = try XCTUnwrap(UUID(uuidString: "E621E1F8-C36C-495A-93FC-0C247A3E6E5F"))
    let decimal = try XCTUnwrap(Decimal(string: "12.345"))

    let sent = try await sentFilters {
      $0.eq("a", value: Int64.max).eq("b", value: UInt8(7)).eq("c", value: 9.99)
        .eq("d", value: Float(1.5)).eq("e", value: decimal).eq("f", value: uuid)
        .eq("g", value: Date(timeIntervalSince1970: 1_000_000_000.25)).eq("h", value: false)
        .eq("i", value: "x y"[...]).eq("j", value: TodoStatus.archived)
        .eq("k", value: PriorityLevel.high).eq("l", value: LegacyTag.urgent)
    }

    XCTAssertEqual(sent, [
      "a=eq.9223372036854775807", "b=eq.7", "c=eq.9.99", "d=eq.1.5", "e=eq.12.345",
      "f=eq.E621E1F8-C36C-495A-93FC-0C247A3E6E5F", "g=eq.2001-09-09T01:46:40.250000Z",
      "h=eq.false", "i=eq.x y", "j=eq.archived items", "k=eq.3", "l=eq.urgent",
    ])
  }

  func testIsSendsNullTrueOrFalse() async throws {
    let sent = try await sentFilters {
      $0.is("a", value: nil).is("b", value: true).is("c", value: false)
    }

    XCTAssertEqual(sent, ["a=is.null", "b=is.true", "c=is.false"])
  }

  func testIsDistinctSendsTheIsdistinctOperator() async throws {
    let sent = try await sentFilters {
      $0.isDistinct("a", value: 1).isDistinct("b", value: TodoStatus.active)
    }

    XCTAssertEqual(sent, ["a=isdistinct.1", "b=isdistinct.active"])
  }

  // MARK: - in

  func testInAndNotInSendAList() async throws {
    let sent = try await sentFilters {
      $0.in("id", values: [1, 2, 3]).notIn("status", values: ["open", TodoStatus.active])
    }

    XCTAssertEqual(sent, ["id=in.(1,2,3)", "status=not.in.(open,active)"])
  }

  func testInListsQuoteTheValuesThatPostgrestWouldSplitOrTrim() async throws {
    let sent = try await sentFilters {
      $0.in("name", values: [
        "Doe, John", "a(b)", "say \"hi\"", "back\\slash", " lead", "trail ", "", "plain",
      ])
    }

    XCTAssertEqual(
      sent,
      [#"name=in.("Doe, John","a(b)","say \"hi\"","back\\slash"," lead","trail ","",plain)"#]
    )
  }

  func testInWithOnlyAnEmptyStringComparesWithEq() async throws {
    let sent = try await sentFilters {
      $0.in("name", values: [""]).notIn("name", values: [""])
    }

    XCTAssertEqual(sent, ["name=eq.", "name=not.eq."])
  }

  func testInWithAnEmptyListSendsAnEmptyList() async throws {
    let sent = try await sentFilters {
      $0.in("id", values: []).notIn("id", values: [])
    }

    XCTAssertEqual(sent, ["id=in.()", "id=not.in.()"])
  }

  // MARK: - Pattern filters

  func testPatternFiltersSendThePatternAsItIs() async throws {
    let sent = try await sentFilters {
      $0.like("title", pattern: "%milk*").ilike("title", pattern: "*MILK_%")
        .match("title", pattern: "^B.*k$").imatch("title", pattern: "^b")
    }

    XCTAssertEqual(sent, [
      "title=like.%milk*", "title=ilike.*MILK_%", "title=match.^B.*k$", "title=imatch.^b",
    ])
  }

  func testQuantifiedPatternFiltersSendAnArrayLiteral() async throws {
    let sent = try await sentFilters {
      $0.likeAllOf("t", patterns: ["a*", "b c"]).likeAnyOf("t", patterns: ["%x"])
        .iLikeAllOf("t", patterns: ["{y}"]).iLikeAnyOf("t", patterns: [])
    }

    XCTAssertEqual(sent, [
      #"t=like(all).{a*,"b c"}"#, "t=like(any).{%x}", #"t=ilike(all).{"{y}"}"#,
      "t=ilike(any).{}",
    ])
  }

  func testMatchSendsAnEqFilterForEachColumnInTheOrderOfTheNames() async throws {
    let sent = try await sentFilters {
      $0.match(["priority": 2, "done": false, "title": "a b"])
    }
    let none = try await sentFilters { $0.match([:]) }

    XCTAssertEqual(sent, ["done=eq.false", "priority=eq.2", "title=eq.a b"])
    XCTAssertEqual(none, [])
  }

  // MARK: - Array and range filters

  func testArrayFiltersSendAnArrayLiteral() async throws {
    let sent = try await sentFilters {
      $0.contains("tags", value: ["a", "b c"]).containedBy("ids", value: [1, 2])
        .overlaps("tags", value: ["x"])
    }

    XCTAssertEqual(sent, [#"tags=cs.{a,"b c"}"#, "ids=cd.{1,2}", "tags=ov.{x}"])
  }

  func testArrayFiltersSendTextAsItIs() async throws {
    let sent = try await sentFilters {
      $0.contains("period", value: "[1,5)").containedBy("data", value: #"{"tags":["a"]}"#)
    }

    XCTAssertEqual(sent, ["period=cs.[1,5)", #"data=cd.{"tags":["a"]}"#])
  }

  func testArrayLiteralsQuoteTheElementsThatPostgresWouldSplit() async throws {
    let sent = try await sentFilters {
      $0.contains("t", value: [
        "a,b", "{x}", "q\"", "s\\", "NULL", "null", "", "two words", "plain",
      ])
    }

    XCTAssertEqual(sent, [#"t=cs.{"a,b","{x}","q\"","s\\","NULL","null","","two words",plain}"#])
  }

  func testArrayLiteralsSendNestedArraysAsNestedLiterals() async throws {
    let sent = try await sentFilters {
      $0.contains("m", value: [[1, 2], [3]])
        .contains("o", value: [["a b"], []] as [[String]])
    }

    XCTAssertEqual(sent, ["m=cs.{{1,2},{3}}", #"o=cs.{{"a b"},{}}"#])
  }

  func testRangeFiltersSendTheRangeAsItIs() async throws {
    let sent = try await sentFilters {
      $0.rangeLt("r", range: "[1,5)").rangeGt("r", range: "[1,5)")
        .rangeGte("r", range: "(1,5]").rangeLte("r", range: "[1,5]")
        .rangeAdjacent("r", range: "[5,9)")
    }

    XCTAssertEqual(sent, ["r=sl.[1,5)", "r=sr.[1,5)", "r=nxl.(1,5]", "r=nxr.[1,5]", "r=adj.[5,9)"])
  }

  // MARK: - Full-text search

  func testTextSearchMapsTheTypeToAnOperator() async throws {
    let sent = try await sentFilters {
      $0.textSearch("body", query: "swift & ios")
        .textSearch("body", query: "swift", config: "english")
        .textSearch("body", query: "a b", type: .plain)
        .textSearch("body", query: "a b", config: "simple", type: .phrase)
        .textSearch("body", query: "\"a b\" -c", type: .websearch)
        .textSearch("body", query: "x | y")
        .textSearch("body", query: "z", config: "english_2")
    }

    XCTAssertEqual(sent, [
      "body=fts.swift & ios", "body=fts(english).swift", "body=plfts.a b",
      "body=phfts(simple).a b", "body=wfts.\"a b\" -c", "body=fts.x | y",
      "body=fts(english_2).z",
    ])
  }

  func testTextSearchRejectsConfigurationsThatAreNotNames() async throws {
    let fixture = SQLFixture()

    for config in ["", "two words", "1st", "eng-lish", "ünicode", "a;b"] {
      let error = await fixture.rejection(
        fixture.sql.from("docs").select().textSearch("body", query: "x", config: config)
      )

      XCTAssertEqual(
        error?.message,
        "The text search configuration must be a name made of letters, digits, and " +
          "underscores, for example \"english\", but is \"\(config)\"."
      )
    }
  }

  // MARK: - Logical and generic filters

  func testOrAndAndWrapTheFiltersInParentheses() async throws {
    let sent = try await sentFilters {
      $0.or("priority.gte.3,done.is.false").and("a.eq.1,or(b.eq.2,c.eq.3)")
    }

    XCTAssertEqual(sent, ["or=(priority.gte.3,done.is.false)", "and=(a.eq.1,or(b.eq.2,c.eq.3))"])
  }

  func testOrAndAndOnAReferencedTableFilterTheEmbeddedRows() async throws {
    let sent = try await sentFilters {
      $0.or("name.eq.Paris,name.eq.Rome", referencedTable: "cities")
        .and("population.gt.1", referencedTable: "cities")
    }

    XCTAssertEqual(sent, ["cities.or=(name.eq.Paris,name.eq.Rome)", "cities.and=(population.gt.1)"])
  }

  func testNotNegatesAFilter() async throws {
    let sent = try await sentFilters {
      $0.not("title", operator: .like, value: "*test*")
        .not("id", operator: .in, value: [1, 2])
        .not("tags", operator: .cs, value: ["a b"])
        .not("deleted_at", operator: .is, value: "null")
        .not("name", operator: .in, value: ["a,b"])
    }

    XCTAssertEqual(sent, [
      "title=not.like.*test*", "id=not.in.(1,2)", #"tags=not.cs.{"a b"}"#,
      "deleted_at=not.is.null", #"name=not.in.("a,b")"#,
    ])
  }

  func testFilterSendsEveryOperator() async throws {
    let operators: [FilterOperator] = [
      .eq, .neq, .gt, .gte, .lt, .lte, .like, .ilike, .match, .imatch, .is, .isdistinct, .in,
      .cs, .cd, .sl, .sr, .nxr, .nxl, .adj, .ov, .fts, .plfts, .phfts, .wfts,
    ]
    let names = [
      "eq", "neq", "gt", "gte", "lt", "lte", "like", "ilike", "match", "imatch", "is",
      "isdistinct", "in", "cs", "cd", "sl", "sr", "nxr", "nxl", "adj", "ov", "fts", "plfts",
      "phfts", "wfts",
    ]

    let sent = try await sentFilters { builder in
      operators.reduce(builder) { $0.filter("c", operator: $1, value: "v") }
    }

    XCTAssertEqual(operators.map(\.rawValue), names)
    XCTAssertEqual(operators.map(\.description), names)
    XCTAssertEqual(sent, names.map { "c=\($0).v" })
  }

  func testFilterWithTheInOperatorSendsAnArrayAsAList() async throws {
    let sent = try await sentFilters {
      $0.filter("id", operator: .in, value: [1, 2])
        .filter("name", operator: .in, value: ["a,b", "c"])
        .filter("tags", operator: .cs, value: ["a", "b"])
        .filter("tags", operator: .ov, value: [Int]())
    }

    XCTAssertEqual(sent, ["id=in.(1,2)", #"name=in.("a,b",c)"#, "tags=cs.{a,b}", "tags=ov.{}"])
  }

  func testFilterAndNotWithTheInOperatorFollowTheRulesOfInAndNotIn() async throws {
    let sent = try await sentFilters {
      $0.filter("name", operator: .in, value: [""])
        .not("name", operator: .in, value: [""])
        .filter("id", operator: .in, value: [Int]())
        .not("id", operator: .in, value: [Int]())
    }

    XCTAssertEqual(sent, ["name=eq.", "name=not.eq.", "id=in.()", "id=not.in.()"])
  }

  func testFilterWithAnOperatorAsTextSendsItAsItIs() async throws {
    let sent = try await sentFilters {
      $0.filter("price", operator: "gt(any)", value: "{10,20}")
        .filter("x", operator: "not.eq", value: "a b")
    }

    XCTAssertEqual(sent, ["price=gt(any).{10,20}", "x=not.eq.a b"])
  }

  // MARK: - Column names

  func testColumnsNamedLikeASystemParameterOfGoogleAPIsAreQuoted() async throws {
    let sent = try await sentFilters {
      $0.eq("key", value: 1).eq("fields", value: 2).eq("quotaUser", value: 3)
        .eq("cities.key", value: 4).eq("keys", value: 5)
    }

    XCTAssertEqual(sent, [
      #""key"=eq.1"#, #""fields"=eq.2"#, #""quotaUser"=eq.3"#, "cities.key=eq.4", "keys=eq.5",
    ])
  }

  func testColumnsNamedLikeAQueryParameterAreQuoted() async throws {
    let sent = try await sentFilters {
      $0.eq("order", value: 1).eq("limit", value: 2).eq("offset", value: 3)
        .eq("select", value: 4).eq("columns", value: 5).eq("on_conflict", value: 6)
        .eq("and", value: 7).eq("or", value: 8).eq("cities.limit", value: 9)
        .eq("orders", value: 10).eq("my_or", value: 11).eq("a.b.order", value: 12)
    }

    XCTAssertEqual(sent, [
      #""order"=eq.1"#, #""limit"=eq.2"#, #""offset"=eq.3"#, #""select"=eq.4"#,
      #""columns"=eq.5"#, #""on_conflict"=eq.6"#, #""and"=eq.7"#, #""or"=eq.8"#,
      #"cities."limit"=eq.9"#, "orders=eq.10", "my_or=eq.11", #"a.b."order"=eq.12"#,
    ])
  }

  func testEveryFilterOnAColumnIsSent() async throws {
    let sent = try await sentFilters {
      $0.gte("priority", value: 1).lte("priority", value: 5).neq("priority", value: 3)
    }

    XCTAssertEqual(sent, ["priority=gte.1", "priority=lte.5", "priority=neq.3"])
  }

  func testEmbeddedResourceColumnsUseDotNotation() async throws {
    let sent = try await sentFilters {
      $0.eq("cities.name", value: "Paris").gt("cities.countries.population", value: 1)
    }

    XCTAssertEqual(sent, ["cities.name=eq.Paris", "cities.countries.population=gt.1"])
  }

  func testQueryParametersThatStartWithADollarAreRejected() async throws {
    let fixture = SQLFixture()

    let error = await fixture.rejection(fixture.sql.from("todos").select().eq("$id", value: 1))
    await fixture.rejection(fixture.sql.from("todos").delete().or("a.eq.1", referencedTable: "$x"))
    await fixture.rejection(fixture.sql.from("todos").select().order("id", referencedTable: "$t"))
    await fixture.rejection(fixture.sql.from("todos").select().limit(1, referencedTable: "$t"))
    let accepted = try await fixture.send(fixture.sql.from("todos").select().eq("a$b", value: 1))

    XCTAssertEqual(
      error?.message,
      "The query parameter \"$id\" starts with \"$\", which the server ignores, so the request " +
        "would run without it."
    )
    XCTAssertEqual(accepted.filters, ["a$b=eq.1"])
  }

  func testFiltersComeBeforeTheModifiersInTheQuery() async throws {
    let fixture = SQLFixture()

    let request = try await fixture.send(
      fixture.sql.from("todos").select("id").order("id").limit(1).eq("done", value: false)
    )

    XCTAssertEqual(request.query, ["select=id", "done=eq.false", "limit=1", "order=id.asc"])
  }
}
