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

import FirebaseSQL
import Foundation
import XCTest

/// The calls of the PostgreSQL functions `hello_world()` and `echo_text(input_text)` of the live
/// service.
final class FunctionTests: LiveServiceTestCase {
  /// A function is called with POST without and with arguments, and with GET.
  func testRPCCallsReturnTheResultOfTheFunction() async throws {
    let hello = try await sql.rpc("hello_world").executeOrFail(as: String.self)
    XCTAssertEqual(hello.value, "Hello from Cloud SQL!")

    let echo = try await sql.rpc("echo_text", params: ["input_text": "RPC works"])
      .executeOrFail(as: String.self)
    XCTAssertEqual(echo.value, "RPC works")

    // A GET call sends the argument in the query string.
    let echoGet = try await sql.rpc("echo_text",
                                    params: ["input_text": "Tom & Jerry + 50%, (a)"],
                                    get: true)
      .executeOrFail(as: String.self)
    XCTAssertEqual(echoGet.value, "Tom & Jerry + 50%, (a)")
  }

  /// The arguments of a function are encoded from an `Encodable` value, for POST and GET.
  func testRPCTakesTheArgumentsAsAnEncodableValue() async throws {
    let post = try await sql.rpc("echo_text", params: EchoArgs(inputText: "Typed arguments"))
      .executeOrFail(as: String.self)
    let get = try await sql.rpc("echo_text", params: EchoArgs(inputText: "Typed GET & more"),
                                get: true)
      .executeOrFail(as: String.self)

    XCTAssertEqual(post.value, "Typed arguments")
    XCTAssertEqual(get.value, "Typed GET & more")
  }

  /// An array argument of a GET call is sent as a PostgreSQL array literal (`{a,b}`), which is
  /// the text that PostgreSQL reads for an array parameter. `echo_text` returns the text that it
  /// received.
  func testRPCGetSendsAnArrayArgumentAsAnArrayLiteral() async throws {
    let result = try await sql.rpc("echo_text", params: ["input_text": ["a", "b"]], get: true)
      .executeOrFail(as: String.self)

    XCTAssertEqual(result.value, "{a,b}")
  }

  /// A HEAD call with a count returns the count when an argument is an array or an object, which
  /// is sent as JSON text. PostgREST reads the arguments of a HEAD call from the query string, as
  /// for GET, and returns the count in the `Content-Range` header.
  func testRPCHeadWithArrayOrObjectArgumentReturnsTheCount() async throws {
    let arguments: [(String, any Encodable)] = [("array", ["a", "b"]), ("object", ["k": 1])]

    for (label, argument) in arguments {
      let result = try await sql.rpc("echo_text", params: ["input_text": argument], head: true,
                                     count: .exact)
        .executeOrFail()

      XCTAssertEqual(result.count, 1, label)
    }
  }
}
