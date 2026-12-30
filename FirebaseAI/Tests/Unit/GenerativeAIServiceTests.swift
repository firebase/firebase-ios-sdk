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

import FirebaseAppCheckInterop
import FirebaseAuthInterop
import FirebaseCore
import XCTest

@testable import FirebaseAILogic

#if !os(watchOS)
  @available(macOS 12.0, *)
  final class GenerativeAIServiceTests: XCTestCase {
    let testModelName = "test-model"
    let testModelResourceName =
      "projects/test-project-id/locations/test-location/publishers/google/models/test-model"
    let apiConfig = FirebaseAI.defaultAgentPlatformAPIConfig

    var urlSession: URLSession!
    var model: GenerativeModel!

    override func setUp() async throws {
      let configuration = URLSessionConfiguration.default
      configuration.protocolClasses = [MockURLProtocol.self]
      urlSession = try XCTUnwrap(URLSession(configuration: configuration))
      model = GenerativeModel(
        modelName: testModelName,
        modelResourceName: testModelResourceName,
        firebaseInfo: GenerativeModelTestUtil.testFirebaseInfo(),
        apiConfig: apiConfig,
        tools: nil,
        requestOptions: RequestOptions(),
        urlSession: urlSession
      )
    }

    override func tearDown() {
      AILog.logInterceptor = nil
      AILog.additionalLoggingOverride = nil
      MockURLProtocol.requestHandler = nil
      MockURLProtocol.errorToThrowMidStream = nil
      MockURLProtocol.stopLoadingExpectation = nil
      MockURLProtocol.neverFinishes = false
    }

    func testGenerateContent_failure_unrecognizedErrorPayload() async throws {
      let expectedStatusCode = 500
      let responseBody = "Internal Server Error"

      // We need to construct the handler to return specific data
      let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      addTeardownBlock {
        try? FileManager.default.removeItem(at: tempURL)
      }

      MockURLProtocol.requestHandler = { request in
        let response = HTTPURLResponse(
          url: request.url!,
          statusCode: expectedStatusCode,
          httpVersion: nil,
          headerFields: nil
        )!

        try responseBody.write(to: tempURL, atomically: true, encoding: .utf8)
        let stream = URL(fileURLWithPath: tempURL.path).lines
        return (response, stream)
      }

      do {
        _ = try await model.generateContent("test")
        XCTFail("An error should have been thrown, but no error was thrown.")
      } catch let GenerateContentError
        .internalError(underlying: unrecognizedError as UnrecognizedRPCError) {
        // MockURLProtocol appends a newline to the response.
        XCTAssertEqual(unrecognizedError.responseBody, responseBody + "\n")
      } catch {
        XCTFail("Caught unexpected error: \(error)")
      }
    }

    func testGenerateContentStream_failure_midStreamError_throwsError() async throws {
      let expectedStatusCode = 200
      let validJSON = "{\"candidates\": [{\"content\": {\"parts\": [{\"text\": \"Hello\"}]}}]}"
      let responseBody = String(repeating: "data: \(validJSON)\n\n", count: 100)

      let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      addTeardownBlock {
        try? FileManager.default.removeItem(at: tempURL)
      }

      MockURLProtocol.requestHandler = { request in
        let response = HTTPURLResponse(
          url: request.url!,
          statusCode: expectedStatusCode,
          httpVersion: nil,
          headerFields: nil
        )!

        try responseBody.write(to: tempURL, atomically: true, encoding: .utf8)
        let stream = URL(fileURLWithPath: tempURL.path).lines
        return (response, stream)
      }

      // Simulate a network drop mid-stream
      MockURLProtocol.errorToThrowMidStream = URLError(.networkConnectionLost)

      let localModel = model!

      let throwsExpectation =
        XCTestExpectation(description: "Stream should throw URLError(.networkConnectionLost)")

      Task {
        do {
          let stream = try localModel.generateContentStream("test")
          for try await _ in stream {
            // Read lines
          }
          XCTFail(
            "Stream should not finish successfully; it should throw a mid-stream network error."
          )
          throwsExpectation.fulfill()
        } catch let GenerateContentError.internalError(underlying: urlError as URLError)
          where urlError.code == .networkConnectionLost {
          // This is the expected behavior.
          throwsExpectation.fulfill()
        } catch {
          XCTFail("Stream threw unexpected error: \(error)")
          throwsExpectation.fulfill()
        }
      }

      await fulfillment(of: [throwsExpectation], timeout: 4.0)
    }

    func testGenerateContentStream_failure_midStreamError_badResponse_throwsError() async throws {
      let expectedStatusCode = 400
      let validJSON = "{\"candidates\": [{\"content\": {\"parts\": [{\"text\": \"Hello\"}]}}]}"
      let responseBody = String(repeating: "data: \(validJSON)\n\n", count: 100)

      let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      addTeardownBlock {
        try? FileManager.default.removeItem(at: tempURL)
      }

      MockURLProtocol.requestHandler = { request in
        let response = HTTPURLResponse(
          url: request.url!,
          statusCode: expectedStatusCode,
          httpVersion: nil,
          headerFields: nil
        )!

        try responseBody.write(to: tempURL, atomically: true, encoding: .utf8)
        let stream = URL(fileURLWithPath: tempURL.path).lines
        return (response, stream)
      }

      // Simulate a network drop mid-stream while reading the error payload
      MockURLProtocol.errorToThrowMidStream = URLError(.networkConnectionLost)

      let localModel = model!

      let throwsExpectation =
        XCTestExpectation(description: "Stream should throw URLError(.networkConnectionLost)")

      Task {
        do {
          let stream = try localModel.generateContentStream("test")
          for try await _ in stream {
            // Read lines
          }
          XCTFail(
            "Stream should not finish successfully; it should throw a mid-stream network error."
          )
          throwsExpectation.fulfill()
        } catch let GenerateContentError.internalError(underlying: urlError as URLError)
          where urlError.code == .networkConnectionLost {
          // This is the expected behavior.
          throwsExpectation.fulfill()
        } catch {
          XCTFail("Stream threw unexpected error: \(error)")
          throwsExpectation.fulfill()
        }
      }

      await fulfillment(of: [throwsExpectation], timeout: 4.0)
    }

    func testGenerateContentStream_cancellation_resourceLeak() async throws {
      let expectedStatusCode = 200

      // We don't use responseBody here because we want to manually yield lines slowly
      // to test that the mock continues sending them even after the stream is cancelled.
      // But MockURLProtocol currently doesn't support manual line yielding.
      // Let's rely on the fact that if it's NOT cancelled, the Task continues doing work.
      // We can use a large payload and assert that MockURLProtocol finishes its sleep.

      let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      addTeardownBlock {
        try? FileManager.default.removeItem(at: tempURL)
      }

      MockURLProtocol.requestHandler = { request in
        let response = HTTPURLResponse(
          url: request.url!,
          statusCode: expectedStatusCode,
          httpVersion: nil,
          headerFields: nil
        )!

        let validJSON = "{\"candidates\": [{\"content\": {\"parts\": [{\"text\": \"Hello\"}]}}]}"
        let responseBody = String(repeating: "data: \(validJSON)\n\n", count: 100)
        try responseBody.write(to: tempURL, atomically: true, encoding: .utf8)
        let stream = URL(fileURLWithPath: tempURL.path).lines
        return (response, stream)
      }

      // Prevent the mock server from finishing naturally so it keeps the connection open.
      MockURLProtocol.neverFinishes = true

      let stopLoadingExpectation =
        XCTestExpectation(description: "stopLoading should be called when task is cancelled")
      MockURLProtocol.stopLoadingExpectation = stopLoadingExpectation

      let localModel = model!

      do {
        let stream = try localModel.generateContentStream("test")
        var iterator = stream.makeAsyncIterator()
        // Read just one item, then stop (which drops the iterator and cancels the stream)
        _ = try await iterator.next()
      } catch {
        XCTFail("Unexpected error: \(error)")
      }

      // Dropping the iterator cancels the stream. This cancellation should propagate
      // down to the underlying URLSession task, instantly calling stopLoading().

      await fulfillment(of: [stopLoadingExpectation], timeout: 2.0)
    }

    func testGenerateContent_non200Error_payloadGatedOnAdditionalLogging() async throws {
      let secretPayload = "secret-error-payload"
      let capture = LogCapture()
      AILog.logInterceptor = { level, code, message in
        capture.record(level: level, code: code, message: message)
      }

      try configureMockResponse(statusCode: 500, body: secretPayload)
      AILog.additionalLoggingOverride = false
      await XCTAssertThrowsError {
        _ = try await model.generateContent("test")
      }
      let logsWhenDisabled = capture.snapshot()
      XCTAssertTrue(logsWhenDisabled.contains {
        $0.level == .error && $0.code == .loadRequestResponseError
      })
      XCTAssertFalse(logsWhenDisabled.contains { $0.code == .loadRequestResponseErrorPayload })
      XCTAssertFalse(logsWhenDisabled.contains { $0.message.contains(secretPayload) })

      capture.clear()
      try configureMockResponse(statusCode: 500, body: secretPayload)
      AILog.additionalLoggingOverride = true
      await XCTAssertThrowsError {
        _ = try await model.generateContent("test")
      }
      let logsWhenEnabled = capture.snapshot()
      XCTAssertTrue(logsWhenEnabled.contains {
        $0.level == .debug && $0.code == .loadRequestResponseErrorPayload &&
          $0.message.contains(secretPayload)
      })
    }

    func testGenerateContent_invalidJSON_payloadGatedOnAdditionalLogging() async throws {
      let secretBody = "{\"unexpected\": \"secret-model-output\"}"
      let capture = LogCapture()
      AILog.logInterceptor = { level, code, message in
        capture.record(level: level, code: code, message: message)
      }

      try configureMockResponse(statusCode: 200, body: secretBody)
      AILog.additionalLoggingOverride = false
      await XCTAssertThrowsError {
        _ = try await model.generateContent("test")
      }
      let logsWhenDisabled = capture.snapshot()
      XCTAssertTrue(logsWhenDisabled.contains {
        $0.level == .error && $0.code == .loadRequestParseResponseFailedJSONError &&
          $0.message.contains(AILog.enableArgumentKey)
      })
      XCTAssertFalse(logsWhenDisabled.contains { $0.code == .loadRequestParseResponseFailedJSON })
      XCTAssertFalse(logsWhenDisabled.contains { $0.message.contains("secret-model-output") })

      capture.clear()
      try configureMockResponse(statusCode: 200, body: secretBody)
      AILog.additionalLoggingOverride = true
      await XCTAssertThrowsError {
        _ = try await model.generateContent("test")
      }
      let logsWhenEnabled = capture.snapshot()
      XCTAssertTrue(logsWhenEnabled.contains {
        $0.level == .debug && $0.code == .loadRequestParseResponseFailedJSON &&
          $0.message.contains("secret-model-output")
      })
    }

    func testGenerateContentStream_payloadGatedOnAdditionalLogging() async throws {
      let streamSecret = "secret-stream-text"
      let validJSON =
        "{\"candidates\": [{\"content\": {\"parts\": [{\"text\": \"\(streamSecret)\"}]}}]}"
      let sseBody = "data: \(validJSON)\n\n"
      let capture = LogCapture()
      AILog.logInterceptor = { level, code, message in
        capture.record(level: level, code: code, message: message)
      }

      try configureMockResponse(statusCode: 200, body: sseBody)
      AILog.additionalLoggingOverride = false
      let streamWhenDisabled = try model.generateContentStream("test")
      for try await _ in streamWhenDisabled {}
      let streamLogsDisabled = capture.snapshot()
      XCTAssertFalse(streamLogsDisabled.contains { $0.code == .loadRequestStreamResponseLine })
      XCTAssertFalse(streamLogsDisabled.contains { $0.message.contains(streamSecret) })

      capture.clear()
      try configureMockResponse(statusCode: 200, body: sseBody)
      AILog.additionalLoggingOverride = true
      let streamWhenEnabled = try model.generateContentStream("test")
      for try await _ in streamWhenEnabled {}
      let streamLogsEnabled = capture.snapshot()
      XCTAssertTrue(streamLogsEnabled.contains {
        $0.level == .debug && $0.code == .loadRequestStreamResponseLine &&
          $0.message.contains(streamSecret)
      })

      let errorSecret = "secret-stream-error"
      capture.clear()
      try configureMockResponse(statusCode: 500, body: errorSecret)
      AILog.additionalLoggingOverride = false
      await XCTAssertThrowsError {
        let stream = try model.generateContentStream("test")
        for try await _ in stream {}
      }
      let errorLogsDisabled = capture.snapshot()
      XCTAssertTrue(errorLogsDisabled.contains {
        $0.level == .error && $0.code == .loadRequestStreamResponseError
      })
      XCTAssertFalse(errorLogsDisabled.contains {
        $0.code == .loadRequestStreamResponseErrorPayload
      })
      XCTAssertFalse(errorLogsDisabled.contains { $0.message.contains(errorSecret) })

      capture.clear()
      try configureMockResponse(statusCode: 500, body: errorSecret)
      AILog.additionalLoggingOverride = true
      await XCTAssertThrowsError {
        let stream = try model.generateContentStream("test")
        for try await _ in stream {}
      }
      let errorLogsEnabled = capture.snapshot()
      XCTAssertTrue(errorLogsEnabled.contains {
        $0.level == .debug && $0.code == .loadRequestStreamResponseErrorPayload &&
          $0.message.contains(errorSecret)
      })
    }

    func testGenerateContentStream_emptyCandidates_responseGatedOnAdditionalLogging() async throws {
      let secretModelVersion = "secret-model-version"
      let emptyCandidatesJSON =
        "{\"candidates\": [{\"content\": {}}], \"modelVersion\": \"\(secretModelVersion)\"}"
      let sseBody = "data: \(emptyCandidatesJSON)\n\n"
      let capture = LogCapture()
      AILog.logInterceptor = { level, code, message in
        capture.record(level: level, code: code, message: message)
      }

      try configureMockResponse(statusCode: 200, body: sseBody)
      AILog.additionalLoggingOverride = false
      await XCTAssertThrowsError {
        let stream = try model.generateContentStream("test")
        for try await _ in stream {}
      }
      let logsWhenDisabled = capture.snapshot()
      XCTAssertFalse(logsWhenDisabled.contains {
        $0.code == .generateContentResponseEmptyCandidates
      })
      XCTAssertFalse(logsWhenDisabled.contains { $0.message.contains(secretModelVersion) })

      capture.clear()
      try configureMockResponse(statusCode: 200, body: sseBody)
      AILog.additionalLoggingOverride = true
      await XCTAssertThrowsError {
        let stream = try model.generateContentStream("test")
        for try await _ in stream {}
      }
      let logsWhenEnabled = capture.snapshot()
      XCTAssertTrue(logsWhenEnabled.contains {
        $0.level == .debug && $0.code == .generateContentResponseEmptyCandidates &&
          $0.message.contains(secretModelVersion)
      })
    }

    // MARK: - Helpers

    private func configureMockResponse(statusCode: Int, body: String) throws {
      let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      addTeardownBlock {
        try? FileManager.default.removeItem(at: tempURL)
      }
      try body.write(to: tempURL, atomically: true, encoding: .utf8)
      MockURLProtocol.requestHandler = { request in
        let response = HTTPURLResponse(
          url: request.url!,
          statusCode: statusCode,
          httpVersion: nil,
          headerFields: nil
        )!
        let stream = URL(fileURLWithPath: tempURL.path).lines
        return (response, stream)
      }
    }

    private struct LogEntry {
      let level: FirebaseLoggerLevel
      let code: AILog.MessageCode
      let message: String
    }

    private final class LogCapture: @unchecked Sendable {
      private let lock = NSLock()
      private var entries: [LogEntry] = []

      func record(level: FirebaseLoggerLevel, code: AILog.MessageCode, message: String) {
        lock.lock()
        defer { lock.unlock() }
        entries.append(LogEntry(level: level, code: code, message: message))
      }

      func snapshot() -> [LogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
      }

      func clear() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
      }
    }
  }
#endif // !os(watchOS)
