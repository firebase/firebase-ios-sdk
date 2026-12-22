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

/// Tests the text of the filter values, the quoting of the query string, and the dates.
final class SyntaxTests: XCTestCase {
  /// 2026-10-19T15:30:00Z.
  private static let october19: Date = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar.date(from: DateComponents(year: 2026, month: 10, day: 19, hour: 15,
                                              minute: 30))!
  }()

  // MARK: - Filter values

  func testIntegersAreTheirDecimalDigits() {
    XCTAssertEqual(Int(-42).filterValue, "-42")
    XCTAssertEqual(Int8.min.filterValue, "-128")
    XCTAssertEqual(Int16.max.filterValue, "32767")
    XCTAssertEqual(Int32.min.filterValue, "-2147483648")
    XCTAssertEqual(Int64.max.filterValue, "9223372036854775807")
    XCTAssertEqual(UInt.max.filterValue, "18446744073709551615")
    XCTAssertEqual(UInt8.max.filterValue, "255")
    XCTAssertEqual(UInt16.max.filterValue, "65535")
    XCTAssertEqual(UInt32.max.filterValue, "4294967295")
    XCTAssertEqual(UInt64.max.filterValue, "18446744073709551615")
  }

  func testFloatingPointNumbersAreTheShortestTextThatReadsBack() {
    XCTAssertEqual(9.99.filterValue, "9.99")
    XCTAssertEqual(0.1.filterValue, "0.1")
    XCTAssertEqual(100.0.filterValue, "100.0")
    XCTAssertEqual(1e100.filterValue, "1e+100")
    XCTAssertEqual((-0.0).filterValue, "-0.0")
    XCTAssertEqual(Double.nan.filterValue, "nan")
    XCTAssertEqual(Double.infinity.filterValue, "inf")
    XCTAssertEqual((-Double.infinity).filterValue, "-inf")
    XCTAssertEqual(Float(1.5).filterValue, "1.5")
    XCTAssertEqual(Float(0.1).filterValue, "0.1")
  }

  func testDecimalsUseAPeriod() throws {
    XCTAssertEqual(try XCTUnwrap(Decimal(string: "9.99")).filterValue, "9.99")
    XCTAssertEqual(
      try XCTUnwrap(Decimal(string: "-1234567890.0123456789")).filterValue,
      "-1234567890.0123456789"
    )
    XCTAssertEqual(Decimal(42).filterValue, "42")
  }

  func testOtherValuesAreTheirText() throws {
    let uuid = try XCTUnwrap(UUID(uuidString: "E621E1F8-C36C-495A-93FC-0C247A3E6E5F"))

    XCTAssertEqual(uuid.filterValue, "E621E1F8-C36C-495A-93FC-0C247A3E6E5F")
    XCTAssertEqual(true.filterValue, "true")
    XCTAssertEqual(false.filterValue, "false")
    XCTAssertEqual("a b, (c)".filterValue, "a b, (c)")
    XCTAssertEqual("abc".dropFirst().filterValue, "bc")
    XCTAssertEqual(TodoStatus.archived.filterValue, "archived items")
    XCTAssertEqual(PriorityLevel.high.filterValue, "3")
    XCTAssertEqual(LegacyTag.urgent.filterValue, "urgent")
  }

  func testDatesAreTimestampsInUTCWithMicroseconds() {
    let cases: [(TimeInterval, String)] = [
      (0, "1970-01-01T00:00:00.000000Z"),
      (1_000_000_000.25, "2001-09-09T01:46:40.250000Z"),
      (0.0000004, "1970-01-01T00:00:00.000000Z"),
      (0.0000006, "1970-01-01T00:00:00.000001Z"),
      (0.9999996, "1970-01-01T00:00:01.000000Z"),
      (-0.001, "1969-12-31T23:59:59.999000Z"),
      (-1.5, "1969-12-31T23:59:58.500000Z"),
    ]

    for (interval, text) in cases {
      XCTAssertEqual(Date(timeIntervalSince1970: interval).filterValue, text)
    }
    XCTAssertEqual(Self.october19.filterValue, "2026-10-19T15:30:00.000000Z")
  }

  func testArraysAreArrayLiterals() {
    XCTAssertEqual([1, 2].filterValue, "{1,2}")
    XCTAssertEqual([Int]().filterValue, "{}")
    XCTAssertEqual(["a b", "c"].filterValue, #"{"a b",c}"#)
    XCTAssertEqual([[1, 2], [3]].filterValue, "{{1,2},{3}}")
    XCTAssertEqual(([["a b"], []] as [[String]]).filterValue, #"{{"a b"},{}}"#)
    XCTAssertEqual([true, false].filterValue, "{true,false}")
    XCTAssertEqual([1.5, .nan].filterValue, "{1.5,nan}")
    XCTAssertEqual([Date(timeIntervalSince1970: 0)].filterValue,
                   "{1970-01-01T00:00:00.000000Z}")
    XCTAssertEqual([TodoStatus.active, .archived].filterValue,
                   #"{active,"archived items"}"#)
    XCTAssertEqual([PriorityLevel.low, .high].filterValue, "{1,3}")
  }

  func testArrayLiteralsQuoteTheElementsThatPostgresWouldReadOtherwise() {
    let elements = [
      "", "NULL", "Null", "nullable", "a,b", "{x}", "q\"", "s\\", "tab\tx", "new\nline", "plain",
    ]

    XCTAssertEqual(
      PostgrestSyntax.arrayLiteral(elements),
      "{\"\",\"NULL\",\"Null\",nullable,\"a,b\",\"{x}\",\"q\\\"\",\"s\\\\\",\"tab\tx\"," +
        "\"new\nline\",plain}"
    )
  }

  func testListsQuoteTheValuesThatPostgrestWouldSplitOrTrim() {
    let values: [any FilterValue] = [
      1, "a", "Doe, John", "(x)", "q\"", "s\\", "", " lead", "trail ", "mid dle", "{a}",
    ]

    XCTAssertEqual(
      PostgrestSyntax.list(values),
      #"(1,a,"Doe, John","(x)","q\"","s\\",""," lead","trail ",mid dle,{a})"#
    )
    XCTAssertEqual(PostgrestSyntax.list([]), "()")
  }

  func testDelimitersFollowedByACombiningMarkAreStillQuoted() {
    // U+0301 COMBINING ACUTE ACCENT forms one Character with the delimiter before it, but
    // PostgREST and PostgreSQL read the delimiter byte by byte.
    XCTAssertEqual(PostgrestSyntax.list(["a,\u{301}b"]), "(\"a,\u{301}b\")")
    XCTAssertEqual(PostgrestSyntax.arrayLiteral(["a,\u{301}b"]), "{\"a,\u{301}b\"}")
    XCTAssertEqual(PostgrestSyntax.arrayLiteral(["q\"\u{301}"]), "{\"q\\\"\u{301}\"}")
  }

  // MARK: - Names

  func testFilterKeysQuoteTheNamesOfQueryParameters() {
    XCTAssertEqual(PostgrestSyntax.filterKey("order"), #""order""#)
    XCTAssertEqual(PostgrestSyntax.filterKey("a.limit"), #"a."limit""#)
    XCTAssertEqual(PostgrestSyntax.filterKey("a.b.offset"), #"a.b."offset""#)
    XCTAssertEqual(PostgrestSyntax.filterKey(".or"), #"."or""#)
    XCTAssertEqual(PostgrestSyntax.filterKey("orders"), "orders")
    XCTAssertEqual(PostgrestSyntax.filterKey("my_or"), "my_or")
    XCTAssertEqual(PostgrestSyntax.filterKey("order.id"), "order.id")
    XCTAssertEqual(PostgrestSyntax.filterKey(""), "")
  }

  func testFilterKeysQuoteTheSystemParametersOfGoogleAPIs() {
    for name in [
      "key", "fields", "alt", "callback", "prettyPrint", "quotaUser", "access_token",
      "uploadType", "upload_protocol",
    ] {
      XCTAssertEqual(PostgrestSyntax.filterKey(name), "\"\(name)\"")
    }
    XCTAssertEqual(PostgrestSyntax.filterKey("cities.key"), "cities.key")
    XCTAssertEqual(PostgrestSyntax.filterKey("Key"), "Key")
  }

  func testEmbeddedFilterNamesHaveAPeriodBeforeAnyJSONOperator() {
    XCTAssertTrue(RequestState.isEmbedded("cities.name"))
    XCTAssertTrue(RequestState.isEmbedded("cities.or"))
    XCTAssertTrue(RequestState.isEmbedded(#"cities."limit""#))
    XCTAssertFalse(RequestState.isEmbedded("name"))
    XCTAssertFalse(RequestState.isEmbedded("or"))
    XCTAssertFalse(RequestState.isEmbedded(#""a.b""#))
    XCTAssertFalse(RequestState.isEmbedded("data->>a.b"))
    XCTAssertFalse(RequestState.isEmbedded("data->a->>b.c"))
  }

  func testColumnsQuoteTheNamesThatAreNotPlain() {
    XCTAssertEqual(
      PostgrestSyntax.columns(["id", "first name", "$x", "a\"b", "b\\c", "", "ünï", "_ok9"]),
      #"id,"first name",$x,"a\"b","b\\c","","ünï",_ok9"#
    )
  }

  func testSelectKeepsSpacesAndTabsAndReplacesOtherWhitespaceOutsideQuotes() {
    XCTAssertEqual(PostgrestSyntax.cleanSelect("*"), "*")
    XCTAssertEqual(PostgrestSyntax.cleanSelect("  id ,\ttitle  "), "id ,\ttitle")
    XCTAssertEqual(PostgrestSyntax.cleanSelect("id,\nname"), "id, name")
    XCTAssertEqual(PostgrestSyntax.cleanSelect("id,\r\nname"), "id, name")
    XCTAssertEqual(PostgrestSyntax.cleanSelect("id,\u{00A0}name"), "id, name")
    XCTAssertEqual(PostgrestSyntax.cleanSelect("\"first\nname\",id"), "\"first\nname\",id")
    XCTAssertEqual(PostgrestSyntax.cleanSelect("\"a\\\"b\nc\",\nd"), "\"a\\\"b\nc\", d")
    XCTAssertEqual(PostgrestSyntax.cleanSelect("\n\t "), "")
  }

  // MARK: - JSON

  func testTheArgumentsOfAGetFunctionCallAreTheirText() throws {
    let json = #"{"null": null, "text": "a b", "flag": true, "number": 1.5, "int": 7, "# +
      #""list": [1, "a b", null, true], "nested": [[1], [2, 3]], "# +
      #""object": {"b": 1, "a": "x\/y"}, "objects": [{"a": 1}], "empty": [], "emptyText": ""}"#
    guard case let .object(members) = JSONText.value(of: Data(json.utf8)) else {
      return XCTFail("The arguments are an object")
    }

    func argument(_ name: String) -> String? {
      members.first { $0.name == name }.flatMap { PostgrestSyntax.functionArgument($0.value) }
    }

    XCTAssertNil(argument("null"))
    XCTAssertEqual(argument("text"), "a b")
    XCTAssertEqual(argument("flag"), "true")
    XCTAssertEqual(argument("number"), "1.5")
    XCTAssertEqual(argument("int"), "7")
    XCTAssertEqual(argument("list"), #"{1,"a b",NULL,true}"#)
    XCTAssertEqual(argument("nested"), "{{1},{2,3}}")
    XCTAssertEqual(argument("object"), #"{"a":"x/y","b":1}"#)
    XCTAssertEqual(argument("objects"), #"{"{\"a\":1}"}"#)
    XCTAssertEqual(argument("empty"), "{}")
    XCTAssertEqual(argument("emptyText"), "")
  }

  func testTheArgumentsOfAGetFunctionCallKeepTheDigitsOfTheirNumbers() {
    XCTAssertEqual(PostgrestSyntax.functionArgument(.number("0.30000000000000004")),
                   "0.30000000000000004")
    XCTAssertEqual(PostgrestSyntax.functionArgument(.number("123456789012345678901234567890")),
                   "123456789012345678901234567890")
    XCTAssertEqual(
      PostgrestSyntax.functionArgument(.array([.number("0.1"), .number("1e+20")])),
      "{0.1,1e+20}"
    )
    XCTAssertEqual(
      PostgrestSyntax.functionArgument(.object([JSONText.Member(name: "min",
                                                                value: .number("0.1"))])),
      #"{"min":0.1}"#
    )
  }

  func testJSONTextKeepsStringsAndTellsBooleansFromNumbers() {
    XCTAssertEqual(PostgrestSyntax.jsonText(.string("x")), "x")
    XCTAssertEqual(PostgrestSyntax.jsonText(.bool(true)), "true")
    XCTAssertEqual(PostgrestSyntax.jsonText(.bool(false)), "false")
    XCTAssertEqual(PostgrestSyntax.jsonText(.number("1")), "1")
    XCTAssertEqual(PostgrestSyntax.jsonText(.number("2.5")), "2.5")
    XCTAssertEqual(PostgrestSyntax.jsonText(.null), "null")
    XCTAssertEqual(PostgrestSyntax.jsonText(.object([
      JSONText.Member(name: "b", value: .number("1")),
      JSONText.Member(name: "a", value: .string("x/y")),
    ])), #"{"a":"x/y","b":1}"#)
    XCTAssertEqual(PostgrestSyntax.jsonText(.array([.number("1"), .string("two")])),
                   #"[1,"two"]"#)
  }

  // MARK: - Dates

  func testDatesInTheFormatsOfPostgresAreRead() throws {
    let base = Self.october19.timeIntervalSince1970
    let cases: [(String, TimeInterval)] = [
      ("2026-10-19T15:30:00.123456+00:00", base + 0.123456),
      ("2026-10-19T15:30:00Z", base),
      ("2026-10-19t15:30:00z", base),
      ("2026-10-19 15:30:00", base),
      ("2026-10-19T15:30", base),
      ("2026-10-19T17:30:00+02:00", base),
      ("2026-10-19T10:00:00-05:30", base),
      ("2026-10-19T17:30:00+0200", base),
      ("2026-10-19T17:30:00+02", base),
      ("2026-10-19T15:30:00,5Z", base + 0.5),
      ("  2026-10-19T15:30:00Z  ", base),
      ("2026-10-19", base - 15.5 * 3600),
    ]

    for (text, interval) in cases {
      let date = try XCTUnwrap(SQLDateFormatting.date(from: text), text)
      XCTAssertEqual(date.timeIntervalSince1970, interval, accuracy: 1e-6, text)
    }
  }

  func testTextThatIsNotADateIsNotRead() {
    let texts = [
      "", "2026", "2026-10", "2026-1-19", "26-10-19", "2026-10-19T", "2026-10-19T15",
      "2026-10-19T15:3", "2026-10-19T15:30:0", "2026-10-19T15:30:00.", "2026-10-19T15:30:00+",
      "2026-10-19T15:30:00+1", "2026-10-19T15:30:00+02:3", "2026-10-19T15:30:00 UTC",
      "2026-10-19x", "garbage",
    ]

    for text in texts {
      XCTAssertNil(SQLDateFormatting.date(from: text), text)
    }
  }

  func testTheDefaultCodersWriteAndReadTheDates() throws {
    let event = Event(name: "Launch", startsAt: Date(timeIntervalSince1970: 1_000_000_000.25))

    let data = try SQLJSONCoding.makeEncoder().encode(event)
    let decoded = try SQLJSONCoding.makeDecoder().decode(Event.self, from: data)

    XCTAssertJSONEqual(data, #"{"name": "Launch", "startsAt": "2001-09-09T01:46:40.250000Z"}"#)
    XCTAssertEqual(decoded, event)
  }

  func testTheDefaultCodersWriteAndReadBytesInTheHexFormatOfBytea() throws {
    let file = StoredFile(bytes: Data([0x00, 0x01, 0xAB, 0xFF]))

    let data = try SQLJSONCoding.makeEncoder().encode(file)
    let decoded = try SQLJSONCoding.makeDecoder().decode(StoredFile.self, from: data)
    let empty = try SQLJSONCoding.makeEncoder().encode(StoredFile(bytes: Data()))

    XCTAssertJSONEqual(data, #"{"bytes": "\\x0001abff"}"#)
    XCTAssertEqual(decoded, file)
    XCTAssertJSONEqual(empty, #"{"bytes": "\\x"}"#)
  }

  func testTheDefaultDecoderReadsBytesInUppercaseHexOrInBase64() throws {
    let decoder = SQLJSONCoding.makeDecoder()

    let hex = try decoder.decode(StoredFile.self, from: Data(#"{"bytes": "\\x0A0b"}"#.utf8))
    let base64 = try decoder.decode(StoredFile.self, from: Data(#"{"bytes": "AQID"}"#.utf8))

    XCTAssertEqual(hex.bytes, Data([0x0A, 0x0B]))
    XCTAssertEqual(base64.bytes, Data([1, 2, 3]))
  }

  func testTheDefaultDecoderRejectsBytesInAnotherFormat() {
    for text in [#"\\x0"#, #"\\xzz"#, "not base64!"] {
      let data = Data(#"{"bytes": "\#(text)"}"#.utf8)

      XCTAssertThrowsError(try SQLJSONCoding.makeDecoder().decode(StoredFile.self, from: data),
                           text) { error in
        guard case DecodingError.dataCorrupted = error else {
          return XCTFail("\(error)")
        }
      }
    }
  }

  func testTheDefaultDecoderRejectsADateInAnotherFormat() {
    let data = Data(#"{"name": "Launch", "startsAt": "19/10/2026"}"#.utf8)

    XCTAssertThrowsError(try SQLJSONCoding.makeDecoder().decode(Event.self, from: data)) { error in
      guard case let DecodingError.dataCorrupted(context) = error else {
        return XCTFail("\(error)")
      }
      XCTAssertEqual(
        context.debugDescription,
        "The date \"19/10/2026\" is not in a format of PostgreSQL, such as " +
          "2026-10-19T15:30:00.123456+00:00, 2026-10-19T15:30:00, or 2026-10-19."
      )
    }
  }

  func testDatesWithMicrosecondsAreWrittenAndReadBack() throws {
    for interval in [0, 1.000001, 1_760_887_800.123456, -86400.5, 4_102_444_800.999999] {
      let date = Date(timeIntervalSince1970: interval)

      let text = SQLDateFormatting.string(from: date)
      let parsed = try XCTUnwrap(SQLDateFormatting.date(from: text), text)

      XCTAssertEqual(parsed.timeIntervalSince1970, interval, accuracy: 0.000001, text)
    }
  }

  func testADateThatIsNotFiniteIsNeverWrittenAndDoesNotCrash() {
    XCTAssertEqual(Date(timeIntervalSince1970: .infinity).filterValue, "infinity")
    XCTAssertEqual(Date(timeIntervalSince1970: -.infinity).filterValue, "-infinity")
    XCTAssertEqual(Date(timeIntervalSince1970: .nan).filterValue, "NaN")
    for interval in [Double.nan, .infinity, -.infinity] {
      let date = Date(timeIntervalSince1970: interval)

      XCTAssertThrowsError(try SQLJSONCoding.makeEncoder().encode([date]), "\(interval)") { error in
        guard case EncodingError.invalidValue = error else {
          return XCTFail("\(error)")
        }
      }
    }
    // So far from 1970 that a `Double` no longer holds the microseconds, or overflows counting
    // them.
    for interval in [1e300, -1e300, .greatestFiniteMagnitude, -.greatestFiniteMagnitude] {
      XCTAssertFalse(SQLDateFormatting.string(from: Date(timeIntervalSince1970: interval)).isEmpty)
    }
  }

  // MARK: - Options

  func testTheOptionsSendTheirRawValues() {
    XCTAssertEqual([CountOption.exact, .planned, .estimated].map(\.rawValue),
                   ["exact", "planned", "estimated"])
    XCTAssertEqual([CountOption.exact, .planned, .estimated].map(\.description),
                   ["exact", "planned", "estimated"])
    XCTAssertEqual([ReturningOption.minimal, .representation].map(\.rawValue),
                   ["minimal", "representation"])
    XCTAssertEqual(ReturningOption.minimal.description, "minimal")
    XCTAssertEqual([TextSearchType.plain, .phrase, .websearch].map(\.rawValue),
                   ["plfts", "phfts", "wfts"])
    XCTAssertEqual(TextSearchType.websearch.description, "wfts")
    XCTAssertEqual([ExplainFormat.text, .json].map(\.rawValue), ["text", "json"])
    XCTAssertEqual(ExplainFormat.json.description, "json")
    XCTAssertEqual(Set([CountOption.exact, .exact, .planned]).count, 2)
  }

  func testThePostgrestTypeAliasesMatchTheTypesOfTheSDK() async throws {
    let fixture = SQLFixture(responses: [.json(#"[{"id":1,"title":"a","done":false}]"#)])
    let idValue: any PostgrestFilterValue = 1
    let queryBuilder: PostgrestQueryBuilder = fixture.sql.from("todos")
    let filterBuilder: PostgrestFilterBuilder = queryBuilder
      .select()
      .filter("id", operator: PostgrestOperator.eq, value: idValue)
    let transformBuilder: PostgrestTransformBuilder = filterBuilder.csv()
    let returning: PostgrestReturningOptions = .representation
    let nestedOperator: PostgrestFilterBuilder.Operator = .eq
    let options = FetchOptions(head: false, count: .exact)
    let response: PostgrestResponse<[Todo]> = try await filterBuilder.execute(options: options)

    XCTAssertEqual(returning, ReturningOption.representation)
    XCTAssertEqual(nestedOperator, FilterOperator.eq)
    XCTAssertEqual(options, FetchOptions(count: .exact))
    XCTAssertEqual(response.value, [Todo(id: 1, title: "a", done: false)])
    _ = transformBuilder
  }

  func testTheConstantsOfTheRequests() {
    XCTAssertEqual(SQLConstants.productionHost, "firebasedataconnect.googleapis.com")
    XCTAssertEqual(SQLConstants.maxRetries, 3)
    XCTAssertEqual(SQLConstants.maxRetryDelay, 30)
    XCTAssertEqual(SQLConstants.attemptTimeout, 100)
    XCTAssertEqual(SQLConstants.logService, "[FirebaseSQL]")
    XCTAssertEqual(
      SQLConstants.terminatedMessage,
      "The SQL instance has been terminated; call SQL.sql(config:) or SQL.sql(app:config:) to " +
        "get a new instance."
    )
  }
}
