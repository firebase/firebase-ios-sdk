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

/// Tests how the SDK reads the JSON text that an encoder wrote.
final class JSONTextTests: XCTestCase {
  private func data(_ text: String) -> Data {
    Data(text.utf8)
  }

  // MARK: - First byte

  func testTheFirstByteSkipsTheWhitespace() {
    XCTAssertEqual(JSONText.firstByte(of: data(" \n\t{}")), UInt8(ascii: "{"))
    XCTAssertEqual(JSONText.firstByte(of: data("[1]")), UInt8(ascii: "["))
    XCTAssertNil(JSONText.firstByte(of: data(" \r\n")))
    XCTAssertNil(JSONText.firstByte(of: Data()))
  }

  // MARK: - Values

  func testAValueKeepsTheTextOfItsNumbers() {
    let value = JSONText.value(of: data(
      #"{"sum":0.30000000000000004,"big":123456789012345678901234567890,"exp":1e+20,"n":-0.5}"#
    ))

    XCTAssertEqual(value, .object([
      JSONText.Member(name: "sum", value: .number("0.30000000000000004")),
      JSONText.Member(name: "big", value: .number("123456789012345678901234567890")),
      JSONText.Member(name: "exp", value: .number("1e+20")),
      JSONText.Member(name: "n", value: .number("-0.5")),
    ]))
  }

  func testAValueReadsEveryKindOfJSONValue() {
    let value = JSONText.value(of: data(
      #" { "s" : "a \"b\" \\ c\u00e9\n" , "t" : true , "f" : false , "z" : null , "#
        + #""a" : [ 1 , [ ] , { } , "x" ] , "o" : { "k" : [ null ] } } "#
    ))

    XCTAssertEqual(value, .object([
      JSONText.Member(name: "s", value: .string("a \"b\" \\ c\u{e9}\n")),
      JSONText.Member(name: "t", value: .bool(true)),
      JSONText.Member(name: "f", value: .bool(false)),
      JSONText.Member(name: "z", value: .null),
      JSONText.Member(name: "a", value: .array([.number("1"), .array([]), .object([]),
                                                .string("x")])),
      JSONText.Member(name: "o", value: .object([
        JSONText.Member(name: "k", value: .array([.null])),
      ])),
    ]))
    XCTAssertEqual(JSONText.value(of: data("null")), .null)
    XCTAssertEqual(JSONText.value(of: data("\"x\"")), .string("x"))
  }

  func testAValueRejectsTextThatIsNotOneJSONValue() {
    for text in ["", " ", "{", #"{"a":1"#, #"{"a" 1}"#, #"{"a":1,}"#, "[1,]", "[1 2]", "{} {}",
                 "nul", "tru", "1x", #""unterminated"#, #"{"a":}"#, "{1:2}"] {
      XCTAssertNil(JSONText.value(of: data(text)), text)
    }
  }

  // MARK: - Member names

  func testTheMemberNamesOfTheObjectsOfAnArrayAreCollected() {
    let names = JSONText.memberNames(ofObjectsInArray: data(
      #"[{"title":"a","done":false},{"title":"b","priority":2},{}]"#
    ))

    XCTAssertEqual(names, ["title", "done", "priority"])
  }

  func testTheValuesOfTheMembersAreSkippedWithTheirDelimiters() {
    let names = JSONText.memberNames(ofObjectsInArray: data(
      #"[{"a":"},{\"],[:,","b":{"c":[1,{"d":"]"}],"e":"}"},"f":[[],[{}]],"g":-1.5e3,"#
        + #""h":null,"i":true}]"#
    ))

    XCTAssertEqual(names, ["a", "b", "f", "g", "h", "i"])
  }

  func testTheNamesAreUnescaped() {
    let names = JSONText.memberNames(ofObjectsInArray: data(
      #"[{"na\u006de":1,"quo\"te":2,"\/slash":3,"caf\u00e9":4,"😀":5}]"#
    ))

    XCTAssertEqual(names, ["name", "quo\"te", "/slash", "caf\u{e9}", "😀"])
  }

  func testTheMemberNamesOfPrettyPrintedTextAreCollected() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let text = try encoder.encode([["b": 1, "a": 2], ["c": 3]])

    XCTAssertEqual(JSONText.memberNames(ofObjectsInArray: text), ["a", "b", "c"])
  }

  func testAnEmptyArrayHasNoMemberNames() {
    XCTAssertEqual(JSONText.memberNames(ofObjectsInArray: data("[]")), [])
    XCTAssertEqual(JSONText.memberNames(ofObjectsInArray: data(" [ { } , { } ] ")), [])
  }

  func testTheMemberNamesNeedAnArrayOfObjects() {
    for text in [#"{"a":1}"#, "[1]", #"[{"a":1},2]"#, "[[]]", #"["a"]"#, "[null]", "[",
                 #"[{"a":1}"#, #"[{"a":1},]"#, #"[{"a"}]"#, #"[{"a":"x}]"#, "[{}] []", ""] {
      XCTAssertNil(JSONText.memberNames(ofObjectsInArray: data(text)), text)
    }
  }

  // MARK: - Sorted text

  func testTheSortedTextSortsTheMembersAndKeepsTheNumbers() {
    let value = JSONText.value(of: data(
      #"{"min":0.1,"k":"v\/w","a":[0.30000000000000004,{"z":1,"y":2}],"b":null,"c":true}"#
    ))!

    XCTAssertEqual(
      JSONText.sortedText(of: value),
      #"{"a":[0.30000000000000004,{"y":2,"z":1}],"b":null,"c":true,"k":"v/w","min":0.1}"#
    )
  }

  func testTheSortedTextEscapesTheStringsAndKeepsTheLastOfTheSameName() {
    let value = JSONText.Value.object([
      JSONText.Member(name: "x", value: .number("1")),
      JSONText.Member(name: "q\"\\", value: .string("line\nbreak\ttab\u{1}\u{8}\u{c}\r")),
      JSONText.Member(name: "x", value: .number("2")),
    ])

    XCTAssertEqual(JSONText.sortedText(of: value),
                   #"{"q\"\\":"line\nbreak\ttab\u0001\b\f\r","x":2}"#)
  }
}
