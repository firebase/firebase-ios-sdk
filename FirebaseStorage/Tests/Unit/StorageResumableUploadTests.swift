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

import FirebaseCoreInternal
@testable import FirebaseStorage
import Foundation
import XCTest

/// Tests the resumable upload protocol that `StorageResumableUpload` speaks, mostly through
/// `StorageUploadTask`. `StorageWireCompatibilityTests` pins the requests themselves.
class StorageResumableUploadTests: StorageTestHelpers {
  /// The server's chunk granularity, 256 KiB.
  private let granularity: Int64 = 262_144

  private let metadataJSON = Data(#"{"bucket":"bucket","name":"object"}"#.utf8)

  // MARK: - Chunk layout

  func testChunksRoundUpToTheGranularityAndTakeSmallRemainders() {
    let upload = makeUpload(length: 2 * granularity + 1000, chunkSize: 1)
    assertLayout(of: upload, at: 0, granularity: granularity,
                 equals: (0, granularity, "upload"))
    // Fewer than 2,500 bytes would remain after a full chunk, so the chunk takes them.
    assertLayout(of: upload, at: granularity, granularity: granularity,
                 equals: (granularity, granularity + 1000, "upload, finalize"))
  }

  func testChunksRoundDownToAMultipleOfTheGranularity() {
    let upload = makeUpload(length: 10 * granularity, chunkSize: 2 * granularity + 5)
    assertLayout(of: upload, at: 0, granularity: granularity,
                 equals: (0, 2 * granularity, "upload"))
  }

  func testOffsetsRoundDownToAMultipleOfTheGranularity() {
    let upload = makeUpload(length: 10 * granularity, chunkSize: 2 * granularity)
    assertLayout(of: upload, at: granularity + 5, granularity: granularity,
                 equals: (granularity, 2 * granularity, "upload"))
  }

  func testTheLastChunkTakesRemaindersOfFewerThan2500Bytes() {
    assertLayout(of: makeUpload(length: 10000, chunkSize: 7600), at: 0, granularity: 0,
                 equals: (0, 10000, "upload, finalize"))
    assertLayout(of: makeUpload(length: 10000, chunkSize: 7400), at: 0, granularity: 0,
                 equals: (0, 7400, "upload"))
  }

  func testUploadsWithNoBytesLeftSendAnEmptyFinalizeChunk() {
    assertLayout(of: makeUpload(length: 10), at: 10, granularity: 0, equals: (10, 0, "finalize"))
    assertLayout(of: makeUpload(length: 0), at: 0, granularity: granularity,
                 equals: (0, 0, "finalize"))
  }

  func testChunksInMemoryAreLimitedInSize() {
    let maxSize = StorageResumableUpload.maxChunkBufferSize
    assertLayout(of: makeUpload(length: 3 * maxSize), at: 0, granularity: granularity,
                 equals: (0, maxSize, "upload"))
  }

  func testWholeFilesAreSentInOneChunk() {
    let maxSize = StorageResumableUpload.maxChunkBufferSize
    let upload = makeUpload(source: .file(URL(fileURLWithPath: "/upload")), length: 3 * maxSize)
    assertLayout(of: upload, at: 0, granularity: granularity,
                 equals: (0, 3 * maxSize, "upload, finalize"))
    // The rest of a file whose start the server received is read into memory in chunks.
    assertLayout(of: upload, at: granularity, granularity: granularity,
                 equals: (granularity, maxSize, "upload"))
  }

  func testWholeFileLayoutFallsBackToBufferLimitWhenGranularitySplitsIt() {
    let maxSize = StorageResumableUpload.maxChunkBufferSize
    // `chunkSize >= length`, but rounding `chunkSize` down to `granularity` leaves more than
    // `minimumFinalChunkRemainder` bytes, so the chunk isn't the whole file and must be capped.
    let length = 2 * maxSize + 10000
    let upload = makeUpload(source: .file(URL(fileURLWithPath: "/upload")), length: length,
                            chunkSize: length)
    assertLayout(of: upload, at: 0, granularity: granularity, equals: (0, maxSize, "upload"))
  }

  func testChunkSizesBelowOneByteStillMakeProgress() {
    assertLayout(of: makeUpload(length: 10000, chunkSize: 0), at: 0, granularity: 0,
                 equals: (0, 1, "upload"))
    assertLayout(of: makeUpload(length: 10000, chunkSize: 0), at: 0, granularity: granularity,
                 equals: (0, 10000, "upload, finalize"))
  }

  // MARK: - Uploads

  func testFileUploadsSendChunksReadFromTheFile() async throws {
    let content = Data((0 ..< (2 * granularity + 1000)).map { UInt8($0 % 251) })
    let fileURL = try temporaryFileURL()
    try content.write(to: fileURL)
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "upload":
        let offset = Int(request.value(forHTTPHeaderField: "X-Goog-Upload-Offset") ?? "") ?? 0
        return try self.activeReply(to: request,
                                    receivedBytes: offset + (request.httpBody?.count ?? 0))
      default:
        return try self.finalReply(to: request)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let storage = self.storage()
    storage.uploadChunkSizeBytes = 1

    let metadata = try await storage.reference(withPath: "object").putFileAsync(from: fileURL)

    XCTAssertEqual(metadata.name, "object")
    let chunks = Array(transport.requests.dropFirst())
    XCTAssertEqual(chunks.map { Self.command(of: $0) }, ["upload", "upload, finalize"])
    XCTAssertEqual(chunks.map(\.httpBody),
                   [content.prefix(Int(granularity)), content.dropFirst(Int(granularity))])
    for chunk in chunks {
      // File uploads send the file's length with every chunk.
      XCTAssertEqual(chunk.value(forHTTPHeaderField: "X-Goog-Upload-Content-Length"),
                     "\(content.count)")
    }
  }

  func testBackgroundFileUploadWritesAndDeletesTemporaryChunkFiles() async throws {
    let content = Data((0 ..< (2 * granularity + 1000)).map { UInt8($0 % 251) })
    let fileURL = try temporaryFileURL()
    try content.write(to: fileURL)
    let tempDir = try temporaryDirectory()
    let transport = UploadRecordingTransport { request, _ in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "upload":
        let offset = Int(request.value(forHTTPHeaderField: "X-Goog-Upload-Offset") ?? "") ?? 0
        let length = Int(request.value(forHTTPHeaderField: "Content-Length") ?? "") ?? 0
        return try self.activeReply(to: request, receivedBytes: offset + length)
      default:
        return try self.finalReply(to: request)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let upload = makeUpload(source: .file(fileURL), length: Int64(content.count), chunkSize: 1,
                            usesBackgroundSession: true, temporaryDirectory: tempDir)

    let data = try await upload.run(resuming: nil, didOpenSession: { _ in }, progress: { _ in })

    XCTAssertEqual(data, metadataJSON)
    let uploads = transport.uploads
    XCTAssertEqual(uploads.count, 2)
    XCTAssertEqual(uploads.map { Self.command(of: $0.request) }, ["upload", "upload, finalize"])
    XCTAssertEqual(uploads.map(\.bytes),
                   [content.prefix(Int(granularity)), content.dropFirst(Int(granularity))])
    for record in uploads {
      XCTAssertTrue(record.policy.usesBackgroundSession)
      let uploadedFile = try XCTUnwrap(record.fileURL)
      XCTAssertNotEqual(uploadedFile.standardizedFileURL, fileURL.standardizedFileURL)
      XCTAssertEqual(uploadedFile.deletingLastPathComponent().standardizedFileURL,
                     tempDir.standardizedFileURL)
    }
    let remainingFiles = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
    XCTAssertEqual(remainingFiles, [])
  }

  func testBackgroundFileUploadFallsBackToMemoryWhenTemporaryFileWriteFails() async throws {
    let content = Data((0 ..< (2 * granularity + 1000)).map { UInt8($0 % 251) })
    let fileURL = try temporaryFileURL()
    try content.write(to: fileURL)
    let missingDir = try temporaryDirectory().appendingPathComponent("does-not-exist")
    let transport = UploadRecordingTransport { request, _ in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "upload":
        let offset = Int(request.value(forHTTPHeaderField: "X-Goog-Upload-Offset") ?? "") ?? 0
        let length = Int(request.value(forHTTPHeaderField: "Content-Length") ?? "") ?? 0
        return try self.activeReply(to: request, receivedBytes: offset + length)
      default:
        return try self.finalReply(to: request)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let upload = makeUpload(source: .file(fileURL), length: Int64(content.count), chunkSize: 1,
                            usesBackgroundSession: true, temporaryDirectory: missingDir)

    let data = try await upload.run(resuming: nil, didOpenSession: { _ in }, progress: { _ in })

    XCTAssertEqual(data, metadataJSON)
    let uploads = transport.uploads
    XCTAssertEqual(uploads.count, 2)
    XCTAssertEqual(uploads.map(\.bytes),
                   [content.prefix(Int(granularity)), content.dropFirst(Int(granularity))])
    XCTAssertEqual(uploads.map(\.fileURL), [nil, nil])
  }

  func testZeroByteDataAndFileUploadsSucceedEndToEnd() async throws {
    let emptyFile = try temporaryFileURL()
    try Data().write(to: emptyFile)
    let transport = StorageTestTransport { request in
      Self.command(of: request) == "start"
        ? try self.sessionReply(to: request)
        : try self.finalReply(to: request)
    }
    await StorageHTTPService.shared.updateTestTransport(transport)

    let dataMetadata = try await storage().reference(withPath: "object").putDataAsync(Data())
    let fileMetadata = try await storage().reference(withPath: "object").putFileAsync(
      from: emptyFile
    )

    XCTAssertEqual(dataMetadata.name, "object")
    XCTAssertEqual(fileMetadata.name, "object")
    XCTAssertEqual(transport.requests.map { Self.command(of: $0) },
                   ["start", "finalize", "start", "finalize"])
    XCTAssertEqual(transport.requests[0].value(forHTTPHeaderField: "X-Goog-Upload-Content-Length"),
                   "0")
    XCTAssertEqual(transport.requests[1].value(forHTTPHeaderField: "Content-Length"), "0")
    XCTAssertNil(transport.requests[1].value(forHTTPHeaderField: "X-Goog-Upload-Content-Length"))
    XCTAssertEqual(transport.requests[2].value(forHTTPHeaderField: "X-Goog-Upload-Content-Length"),
                   "0")
    XCTAssertEqual(transport.requests[3].value(forHTTPHeaderField: "Content-Length"), "0")
    XCTAssertEqual(transport.requests[3].value(forHTTPHeaderField: "X-Goog-Upload-Content-Length"),
                   "0")
  }

  func testEmptyFinalizeAndZeroByteFileUploadsCreateNoTemporaryFiles() async throws {
    let tempDir = try temporaryDirectory()
    let emptyFile = try temporaryFileURL()
    try Data().write(to: emptyFile)
    let fullFile = try temporaryFileURL()
    let fullContent = Data("already received".utf8)
    try fullContent.write(to: fullFile)
    let transport = UploadRecordingTransport { request, _ in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "query":
        return try self.activeReply(to: request, receivedBytes: fullContent.count)
      default:
        return try self.finalReply(to: request)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)

    let emptyUpload = makeUpload(source: .file(emptyFile), length: 0, usesBackgroundSession: true,
                                 temporaryDirectory: tempDir)
    _ = try await emptyUpload.run(resuming: nil, didOpenSession: { _ in }, progress: { _ in })

    let resumedSession = try StorageResumableUpload.Session(
      url: XCTUnwrap(URL(string: Self.uploadSessionURL)),
      granularity: granularity
    )
    let finalizeUpload = makeUpload(source: .file(fullFile), length: Int64(fullContent.count),
                                    usesBackgroundSession: true, temporaryDirectory: tempDir)
    _ = try await finalizeUpload.run(resuming: resumedSession, didOpenSession: { _ in },
                                     progress: { _ in })

    let uploads = transport.uploads
    XCTAssertEqual(uploads.count, 2)
    XCTAssertEqual(uploads.map { Self.command(of: $0.request) }, ["finalize", "finalize"])
    XCTAssertEqual(uploads.map(\.fileURL), [nil, nil])
    XCTAssertEqual(uploads.map(\.bytes), [Data(), Data()])
    XCTAssertEqual(uploads[0].request.value(forHTTPHeaderField: "X-Goog-Upload-Content-Length"),
                   "0")
    XCTAssertEqual(uploads[1].request.value(forHTTPHeaderField: "X-Goog-Upload-Content-Length"),
                   "\(fullContent.count)")
    XCTAssertEqual(uploads[1].request.value(forHTTPHeaderField: "X-Goog-Upload-Offset"),
                   "\(fullContent.count)")
    let remainingFiles = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
    XCTAssertEqual(remainingFiles, [])
  }

  func testFinalProgressReachesTotalWhenQueryReturnsFinal() async throws {
    await StorageHTTPService.shared.updateInitialRetryIntervalForTesting(0.001)
    let content = Data("Hello, finalized!".utf8)
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "query":
        return try self.finalReply(to: request)
      default:
        return try self.reply(to: request, statusCode: 503)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let progress = UnfairLock<[(completed: Int64, total: Int64)]>([])

    _ = try await storage().reference(withPath: "object").putDataAsync(content) { snapshot in
      if let snapshot {
        progress.withLock { $0.append((snapshot.completedUnitCount, snapshot.totalUnitCount)) }
      }
    }

    let metadataLength = try Int64(XCTUnwrap(transport.requests.first?.httpBody).count)
    let expectedTotal = metadataLength + Int64(content.count)
    let reported = progress.value()
    XCTAssertEqual(reported.last?.completed, expectedTotal)
    XCTAssertEqual(reported.last?.total, expectedTotal)
  }

  func testFinalProgressReachesTotalWhenChunkFinishesWithoutByteCallbacks() async throws {
    let content = Data("Hello, background!".utf8)
    let transport = UploadRecordingTransport(reportsUploadProgress: false) { request, _ in
      Self.command(of: request) == "start"
        ? try self.sessionReply(to: request)
        : try self.finalReply(to: request)
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let upload = makeUpload(source: .data(content), length: Int64(content.count))
    let reported = UnfairLock<[HTTPTransferProgress]>([])

    _ = try await upload.run(resuming: nil, didOpenSession: { _ in }) { progress in
      reported.withLock { $0.append(progress) }
    }

    XCTAssertEqual(reported.value().last?.completedBytes, Int64(content.count))
    XCTAssertEqual(reported.value().last?.expectedBytes, Int64(content.count))
  }

  func testMultiChunkUploadDoesNotDuplicateFinalProgressCallback() async throws {
    let content = Data(count: Int(4 * granularity))
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "upload":
        let offset = Int(request.value(forHTTPHeaderField: "X-Goog-Upload-Offset") ?? "") ?? 0
        return try self.activeReply(to: request,
                                    receivedBytes: offset + (request.httpBody?.count ?? 0))
      default:
        return try self.finalReply(to: request)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let storage = self.storage()
    storage.uploadChunkSizeBytes = 1
    let progressCount = UnfairLock(0)

    _ = try await storage.reference(withPath: "object").putDataAsync(content) { snapshot in
      if snapshot != nil {
        progressCount.withLock { $0 += 1 }
      }
    }

    // 1 after start + 4 chunks + 1 final snapshot in `fetchDidSucceed`.
    XCTAssertEqual(progressCount.value(), 6)
  }

  func testCancellationRightAfterStartStopsBeforeMakingFirstChunk() async throws {
    let missingFile = try temporaryDirectory().appendingPathComponent("never-read.bin")
    let taskStored = Gate()
    let transport = UploadRecordingTransport { request, _ in
      XCTAssertEqual(Self.command(of: request), "start")
      await taskStored.wait()
      return try self.sessionReply(to: request)
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let upload = makeUpload(source: .file(missingFile), length: 1024, chunkSize: 512)
    let taskHolder = UnfairLock<Task<Data, Error>?>(nil)

    let task = Task {
      try await upload.run(
        resuming: nil,
        didOpenSession: { _ in
          taskHolder.value()?.cancel()
        },
        progress: { _ in }
      )
    }
    taskHolder.withLock { $0 = task }
    taskStored.open()

    do {
      _ = try await task.value
      XCTFail("Expected CancellationError")
    } catch is CancellationError {
      // Expected.
    }
    XCTAssertEqual(transport.uploads.count, 0)
  }

  func testProgressIncludesTheMetadataThatTheStartRequestSends() async throws {
    let content = Data("Hello, progress!".utf8)
    let transport = StorageTestTransport { request in
      Self.command(of: request) == "start"
        ? try self.sessionReply(to: request)
        : try self.finalReply(to: request)
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let progress = UnfairLock<[(completed: Int64, total: Int64)]>([])

    _ = try await storage().reference(withPath: "object").putDataAsync(content) { snapshot in
      if let snapshot {
        progress.withLock { $0.append((snapshot.completedUnitCount, snapshot.totalUnitCount)) }
      }
    }

    let metadataLength = try Int64(XCTUnwrap(transport.requests.first?.httpBody).count)
    let reported = progress.value()
    let expectedTotal = metadataLength + Int64(content.count)
    XCTAssertEqual(reported.first?.completed, metadataLength)
    XCTAssertEqual(reported.last?.completed, expectedTotal)
    XCTAssertEqual(Set(reported.map(\.total)), [expectedTotal])
  }

  // MARK: - Pause, resume, and cancel

  func testResumeContinuesTheUploadSession() async throws {
    let chunkStarted = expectation(description: "chunkStarted")
    let uploadCount = UnfairLock(0)
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "query":
        return try self.activeReply(to: request, receivedBytes: 0)
      default:
        if uploadCount.withLock({ count -> Int in
          count += 1
          return count
        }) == 1 {
          chunkStarted.fulfill()
          // Hold the chunk until the pause stops it.
          try await RetryBackoff.sleep(for: .infinity)
        }
        return try self.finalReply(to: request)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let completed = expectation(description: "completed")

    let task = storage().reference(withPath: "object").putData(Data("Hi".utf8)) { metadata, error in
      XCTAssertNil(error)
      XCTAssertEqual(metadata?.name, "object")
      completed.fulfill()
    }
    await fulfillment(of: [chunkStarted], timeout: 10)
    task.pause()
    task.resume()
    await fulfillment(of: [completed], timeout: 10)

    // The resumed upload asks how much of the session's bytes the server has, instead of
    // opening another session.
    XCTAssertEqual(transport.requests.map { Self.command(of: $0) },
                   ["start", "upload, finalize", "query", "upload, finalize"])
    let query = transport.requests[2]
    XCTAssertEqual(query.httpMethod, "PUT")
    XCTAssertEqual(query.url?.absoluteString, Self.uploadSessionURL)
    assertSessionRequestHeaders(of: query)
  }

  func testCancelClosesTheUploadSession() async throws {
    let chunkStarted = expectation(description: "chunkStarted")
    let cancelSent = expectation(description: "cancelSent")
    let transport = holdingTransport(chunkStarted: chunkStarted, cancelSent: cancelSent)
    await StorageHTTPService.shared.updateTestTransport(transport)
    let completed = expectation(description: "completed")

    let task = storage().reference(withPath: "object").putData(Data("Hi".utf8)) { _, error in
      XCTAssertEqual((error as NSError?)?.code, StorageErrorCode.cancelled.rawValue)
      completed.fulfill()
    }
    await fulfillment(of: [chunkStarted], timeout: 10)
    task.cancel()
    await fulfillment(of: [completed, cancelSent], timeout: 10)

    let cancel = try XCTUnwrap(transport.requests.last)
    XCTAssertEqual(Self.command(of: cancel), "cancel")
    XCTAssertEqual(cancel.httpMethod, "PUT")
    XCTAssertEqual(cancel.url?.absoluteString, Self.uploadSessionURL)
    assertSessionRequestHeaders(of: cancel)
  }

  func testReleasingAPausedTaskClosesTheUploadSession() async throws {
    let chunkStarted = expectation(description: "chunkStarted")
    let cancelSent = expectation(description: "cancelSent")
    let transport = holdingTransport(chunkStarted: chunkStarted, cancelSent: cancelSent)
    await StorageHTTPService.shared.updateTestTransport(transport)

    do {
      let task = storage().reference(withPath: "object").putData(Data("Hi".utf8))
      await fulfillment(of: [chunkStarted], timeout: 10)
      task.pause()
    }

    await fulfillment(of: [cancelSent], timeout: 10)
  }

  func testPauseWaitsForTransferToStopBeforeFiringPause() async throws {
    let chunkStarted = Gate()
    let releaseChunk = Gate()
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "cancel":
        return try self.reply(to: request, statusCode: 200)
      default:
        chunkStarted.open()
        await releaseChunk.wait()
        throw CancellationError()
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let paused = expectation(description: "paused")
    let pausedTooSoon = UnfairLock(false)
    let task = storage().reference(withPath: "object").putData(Data("Hi".utf8))
    task.observe(.pause) { _ in
      if !releaseChunk.isOpen {
        pausedTooSoon.withLock { $0 = true }
      }
      paused.fulfill()
    }
    await chunkStarted.wait()

    task.pause()
    XCTAssertTrue(task.hasTransferForTesting)
    XCTAssertFalse(pausedTooSoon.value())
    releaseChunk.open()
    await fulfillment(of: [paused], timeout: 10)
    XCTAssertFalse(pausedTooSoon.value())
    XCTAssertFalse(task.hasTransferForTesting)
  }

  func testFailureWhilePausingCompletesThePauseAndKeepsSession() async throws {
    let chunkStarted = Gate()
    let uploadCount = UnfairLock(0)
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "query":
        return try self.activeReply(to: request, receivedBytes: 0)
      default:
        let count = uploadCount.withLock { count -> Int in
          count += 1
          return count
        }
        if count == 1 {
          chunkStarted.open()
          try? await RetryBackoff.sleep(for: .infinity)
          throw URLError(.badURL)
        }
        return try self.finalReply(to: request)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let paused = expectation(description: "paused")
    let succeeded = expectation(description: "succeeded")
    let task = storage().reference(withPath: "object").putData(Data("Hi".utf8))
    task.observe(.pause) { _ in paused.fulfill() }
    task.observe(.failure) { snapshot in
      XCTFail("Unexpected failure while pausing: \(String(describing: snapshot.error))")
    }
    task.observe(.success) { _ in succeeded.fulfill() }
    await chunkStarted.wait()

    task.pause()
    await fulfillment(of: [paused], timeout: 10)
    XCTAssertFalse(task.hasTransferForTesting)

    task.resume()
    await fulfillment(of: [succeeded], timeout: 10)
    XCTAssertEqual(transport.requests.map { Self.command(of: $0) },
                   ["start", "upload, finalize", "query", "upload, finalize"])
  }

  func testFinalChunkRacingWithPauseCompletesWithoutFiringPause() async throws {
    let chunkStarted = Gate()
    let releaseFinal = Gate()
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      default:
        chunkStarted.open()
        // Ignore cancellation so the final chunk response wins the race against pause().
        await releaseFinal.wait()
        return try self.finalReply(to: request)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let succeeded = expectation(description: "succeeded")
    let task = storage().reference(withPath: "object").putData(Data("Hi".utf8))
    task.observe(.pause) { _ in
      XCTFail("A task that finished before pausing must not fire .pause")
    }
    task.observe(.success) { _ in succeeded.fulfill() }
    await chunkStarted.wait()

    task.pause()
    releaseFinal.open()
    await fulfillment(of: [succeeded], timeout: 10)
    XCTAssertFalse(task.hasTransferForTesting)
  }

  func testStaleSuccessWhilePausingCompletesThePause() async throws {
    let firstStarted = Gate()
    let releaseFirst = Gate()
    let setupEntered = Gate()
    let releaseSetup = Gate()
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "cancel":
        return try self.reply(to: request, statusCode: 200)
      default:
        firstStarted.open()
        // Ignore cancellation so transfer 1 returns success after being superseded.
        await releaseFirst.wait()
        return try self.finalReply(to: request)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    addTeardownBlock {
      await StorageHTTPService.shared.updateSetupWaiterForTesting(nil)
    }
    let paused = expectation(description: "paused")
    let task = storage().reference(withPath: "object").putData(Data("Hi".utf8)) { _, _ in
      XCTFail("Stale transfer must not complete a paused task")
    }
    task.observe(.pause) { _ in paused.fulfill() }
    await firstStarted.wait()

    // Hold generation 2's setup so a second pause() still waits on transfer 1.
    await StorageHTTPService.shared.updateSetupWaiterForTesting {
      setupEntered.open()
      await releaseSetup.wait()
    }
    task.pause()
    task.resume()
    await setupEntered.wait()
    task.pause()
    releaseSetup.open()
    releaseFirst.open()
    await fulfillment(of: [paused], timeout: 10)
    XCTAssertFalse(task.hasTransferForTesting)
  }

  func testResumingUploadWhoseFileChangedSizeFailsCleanly() async throws {
    let fileURL = try temporaryFileURL()
    try Data("original file content".utf8).write(to: fileURL)
    let chunkStarted = expectation(description: "chunkStarted")
    let cancelSent = expectation(description: "cancelSent")
    let transport = holdingTransport(chunkStarted: chunkStarted, cancelSent: cancelSent)
    await StorageHTTPService.shared.updateTestTransport(transport)
    let paused = expectation(description: "paused")
    let failed = expectation(description: "failed")
    let capturedError = UnfairLock<NSError?>(nil)

    let task = storage().reference(withPath: "object").putFile(from: fileURL) { _, error in
      capturedError.withLock { $0 = error as NSError? }
      failed.fulfill()
    }
    task.observe(.pause) { _ in paused.fulfill() }
    await fulfillment(of: [chunkStarted], timeout: 10)

    task.pause()
    await fulfillment(of: [paused], timeout: 10)
    try Data("short".utf8).write(to: fileURL)
    task.resume()
    await fulfillment(of: [failed, cancelSent], timeout: 10)

    let error = try XCTUnwrap(capturedError.value())
    XCTAssertEqual(error.domain, StorageErrorDomain)
    XCTAssertEqual(error.code, StorageErrorCode.unknown.rawValue)
    let underlying = try XCTUnwrap(error.userInfo[NSUnderlyingErrorKey] as? NSError)
    XCTAssertEqual(underlying.domain, NSCocoaErrorDomain)
    XCTAssertEqual(underlying.code, CocoaError.fileReadCorruptFile.rawValue)
    XCTAssertEqual(error.localizedDescription, underlying.localizedDescription)
    XCTAssertEqual(transport.requests.map { Self.command(of: $0) },
                   ["start", "upload, finalize", "cancel"])
  }

  func testResumingUploadWhoseFileWasDeletedFailsCleanly() async throws {
    let fileURL = try temporaryFileURL()
    try Data("original file content".utf8).write(to: fileURL)
    let chunkStarted = expectation(description: "chunkStarted")
    let cancelSent = expectation(description: "cancelSent")
    let transport = holdingTransport(chunkStarted: chunkStarted, cancelSent: cancelSent)
    await StorageHTTPService.shared.updateTestTransport(transport)
    let paused = expectation(description: "paused")
    let failed = expectation(description: "failed")
    let capturedError = UnfairLock<NSError?>(nil)

    let task = storage().reference(withPath: "object").putFile(from: fileURL) { _, error in
      capturedError.withLock { $0 = error as NSError? }
      failed.fulfill()
    }
    task.observe(.pause) { _ in paused.fulfill() }
    await fulfillment(of: [chunkStarted], timeout: 10)

    task.pause()
    await fulfillment(of: [paused], timeout: 10)
    try FileManager.default.removeItem(at: fileURL)
    task.resume()
    await fulfillment(of: [failed, cancelSent], timeout: 10)

    let error = try XCTUnwrap(capturedError.value())
    XCTAssertEqual(error.domain, StorageErrorDomain)
    XCTAssertEqual(error.code, StorageErrorCode.unknown.rawValue)
    XCTAssertTrue(error.localizedDescription.contains("is not reachable"))
    XCTAssertEqual(transport.requests.map { Self.command(of: $0) },
                   ["start", "upload, finalize", "cancel"])
  }

  func testResumedSessionReturning404FailsWithoutRetrying() async throws {
    let chunkStarted = expectation(description: "chunkStarted")
    let cancelSent = expectation(description: "cancelSent")
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "query":
        return try self.reply(to: request, statusCode: 404)
      case "cancel":
        cancelSent.fulfill()
        return try self.reply(to: request, statusCode: 200)
      default:
        chunkStarted.fulfill()
        try await RetryBackoff.sleep(for: .infinity)
        throw CancellationError()
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let paused = expectation(description: "paused")
    let failed = expectation(description: "failed")
    let capturedError = UnfairLock<NSError?>(nil)

    let task = storage().reference(withPath: "object").putData(Data("Hi".utf8)) { _, error in
      capturedError.withLock { $0 = error as NSError? }
      failed.fulfill()
    }
    task.observe(.pause) { _ in paused.fulfill() }
    await fulfillment(of: [chunkStarted], timeout: 10)

    task.pause()
    await fulfillment(of: [paused], timeout: 10)
    task.resume()
    await fulfillment(of: [failed, cancelSent], timeout: 10)

    XCTAssertEqual(capturedError.value()?.code, StorageErrorCode.objectNotFound.rawValue)
    XCTAssertEqual(transport.requests.map { Self.command(of: $0) },
                   ["start", "upload, finalize", "query", "cancel"])
  }

  // MARK: - Retries

  func testRetryableQueryFailuresAreRetried() async throws {
    await StorageHTTPService.shared.updateInitialRetryIntervalForTesting(0.001)
    let queryCount = UnfairLock(0)
    let uploadCount = UnfairLock(0)
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "query":
        let count = queryCount.withLock { count -> Int in
          count += 1
          return count
        }
        return count == 1
          ? try self.reply(to: request, statusCode: 503)
          : try self.activeReply(to: request, receivedBytes: 0)
      default:
        let count = uploadCount.withLock { count -> Int in
          count += 1
          return count
        }
        return count == 1
          ? try self.reply(to: request, statusCode: 503)
          : try self.finalReply(to: request)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)

    let metadata = try await storage().reference(withPath: "object").putDataAsync(Data("Hi".utf8))

    XCTAssertEqual(metadata.name, "object")
    XCTAssertEqual(transport.requests.map { Self.command(of: $0) },
                   ["start", "upload, finalize", "query", "query", "upload, finalize"])
  }

  func testEachFailureAfterConfirmedProgressGetsTheWholeRetryTime() async throws {
    // A single retry fits in the retry time limit, but two in a row don't.
    await StorageHTTPService.shared.updateInitialRetryIntervalForTesting(0.015)
    let storage = self.storage()
    storage.maxUploadRetryTime = 0.02
    storage.uploadChunkSizeBytes = 1
    let receivedBytes = UnfairLock(0)
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "query":
        return try self.activeReply(to: request, receivedBytes: receivedBytes.value())
      case "upload":
        // The server receives the chunk, but its response is lost.
        let offset = Int(request.value(forHTTPHeaderField: "X-Goog-Upload-Offset") ?? "") ?? 0
        receivedBytes.withLock { $0 = offset + (request.httpBody?.count ?? 0) }
        return try self.reply(to: request, statusCode: 503)
      default:
        return try self.finalReply(to: request)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let content = Data(count: Int(3 * granularity + 1000))

    let metadata = try await storage.reference(withPath: "object").putDataAsync(content)

    XCTAssertEqual(metadata.name, "object")
    XCTAssertEqual(transport.requests.map { Self.command(of: $0) },
                   ["start", "upload", "query", "upload", "query", "upload, finalize"])
  }

  func testUploadsFailWhenTheServerKeepsTakingNoBytes() async throws {
    await StorageHTTPService.shared.updateInitialRetryIntervalForTesting(0.001)
    let cancelSent = expectation(description: "cancelSent")
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "cancel":
        cancelSent.fulfill()
        return try self.reply(to: request, statusCode: 200)
      default:
        // Neither the chunk nor the query reports any bytes received.
        return try self.activeReply(to: request, receivedBytes: 0)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let storage = self.storage()
    storage.maxUploadRetryTime = 0.2

    do {
      _ = try await storage.reference(withPath: "object").putDataAsync(Data("Hi".utf8))
      XCTFail("Expected an error")
    } catch {
      let error = error as NSError
      XCTAssertEqual(error.domain, StorageErrorDomain)
      XCTAssertEqual(error.code, StorageErrorCode.unknown.rawValue)
      XCTAssertEqual(error.userInfo["ResponseErrorDomain"] as? String, "com.google.HTTPStatus")
      XCTAssertEqual(error.userInfo["ResponseErrorCode"] as? Int, 501)
      XCTAssertGreaterThan(error.userInfo[StorageHTTPService.numberOfRetriesKey] as? Int ?? 0, 0)
    }
    await fulfillment(of: [cancelSent], timeout: 10)
  }

  func testUploadsFailWhenTheServerOnlyConfirmsBytesItAlreadyHad() async throws {
    // The server reports an offset that isn't a multiple of its granularity, so the next chunk
    // starts below it. The response to that chunk reports the same offset again.
    await StorageHTTPService.shared.updateInitialRetryIntervalForTesting(0.001)
    let misalignedOffset = Int(granularity) + 100
    let cancelSent = expectation(description: "cancelSent")
    let uploadCount = UnfairLock(0)
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "cancel":
        cancelSent.fulfill()
        return try self.reply(to: request, statusCode: 200)
      case "query":
        return try self.activeReply(to: request, receivedBytes: misalignedOffset)
      default:
        let count = uploadCount.withLock { count -> Int in
          count += 1
          return count
        }
        return count == 1
          ? try self.reply(to: request, statusCode: 503)
          : try self.activeReply(to: request, receivedBytes: misalignedOffset)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let storage = self.storage()
    storage.maxUploadRetryTime = 0.2
    storage.uploadChunkSizeBytes = 1
    let completed = expectation(description: "completed")

    storage.reference(withPath: "object")
      .putData(Data(count: Int(3 * granularity))) { _, error in
        XCTAssertEqual((error as NSError?)?.userInfo["ResponseErrorCode"] as? Int, 501)
        completed.fulfill()
      }

    await fulfillment(of: [completed, cancelSent], timeout: 10)
    let offsets = transport.requests.filter { Self.command(of: $0) == "upload" }
      .map { $0.value(forHTTPHeaderField: "X-Goog-Upload-Offset") }
    XCTAssertEqual(offsets.first, "0")
    XCTAssertEqual(Set(offsets.dropFirst()), ["\(granularity)"])
  }

  func testChunksThatTheServerDoesNotFindAreNotRetried() async throws {
    let cancelSent = expectation(description: "cancelSent")
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "cancel":
        cancelSent.fulfill()
        return try self.reply(to: request, statusCode: 200)
      default:
        // A 404 means that the session is gone, even with an active upload status.
        return try self.reply(to: request, statusCode: 404,
                              headers: ["X-Goog-Upload-Status": "active"])
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)

    do {
      _ = try await storage().reference(withPath: "object").putDataAsync(Data("Hi".utf8))
      XCTFail("Expected an error")
    } catch {
      XCTAssertEqual((error as NSError).code, StorageErrorCode.objectNotFound.rawValue)
    }
    await fulfillment(of: [cancelSent], timeout: 10)
    XCTAssertEqual(transport.requests.map { Self.command(of: $0) },
                   ["start", "upload, finalize", "cancel"])
  }

  func testQueryOmittingGranularityPreservesStartGranularity() async throws {
    await StorageHTTPService.shared.updateInitialRetryIntervalForTesting(0.001)
    let content = Data(count: Int(3 * granularity + 1000))
    let uploadCount = UnfairLock(0)
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "query":
        // Deliberately omit `X-Goog-Upload-Chunk-Granularity` and report a misaligned offset.
        return try self.reply(to: request, statusCode: 200, headers: [
          "X-Goog-Upload-Status": "active",
          "X-Goog-Upload-Size-Received": "\(self.granularity + 100)",
        ])
      case "upload":
        let count = uploadCount.withLock { count -> Int in
          count += 1
          return count
        }
        if count == 1 {
          return try self.reply(to: request, statusCode: 503)
        }
        let offset = Int(request.value(forHTTPHeaderField: "X-Goog-Upload-Offset") ?? "") ?? 0
        return try self.activeReply(to: request,
                                    receivedBytes: offset + (request.httpBody?.count ?? 0))
      default:
        return try self.finalReply(to: request)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let storage = self.storage()
    storage.uploadChunkSizeBytes = 1

    let metadata = try await storage.reference(withPath: "object").putDataAsync(content)

    XCTAssertEqual(metadata.name, "object")
    XCTAssertEqual(transport.requests.map { Self.command(of: $0) },
                   ["start", "upload", "query", "upload", "upload, finalize"])
    let resumedChunk = transport.requests[3]
    XCTAssertEqual(resumedChunk.value(forHTTPHeaderField: "X-Goog-Upload-Offset"),
                   "\(granularity)")
    XCTAssertEqual(resumedChunk.value(forHTTPHeaderField: "Content-Length"), "\(granularity)")
    let finalChunk = transport.requests[4]
    XCTAssertEqual(finalChunk.value(forHTTPHeaderField: "X-Goog-Upload-Offset"),
                   "\(2 * granularity)")
    XCTAssertEqual(finalChunk.value(forHTTPHeaderField: "Content-Length"),
                   "\(granularity + 1000)")
  }

  func testTruncatingFileMidUploadFailsWithCorruptFileError() async throws {
    let content = Data((0 ..< (2 * granularity + 1000)).map { UInt8($0 % 251) })
    let fileURL = try temporaryFileURL()
    try content.write(to: fileURL)
    let cancelSent = expectation(description: "cancelSent")
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "upload":
        try Data("short".utf8).write(to: fileURL)
        return try self.activeReply(to: request, receivedBytes: Int(self.granularity))
      case "cancel":
        cancelSent.fulfill()
        return try self.reply(to: request, statusCode: 200)
      default:
        XCTFail("Unexpected command \(Self.command(of: request))")
        return try self.finalReply(to: request)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)
    let storage = self.storage()
    storage.uploadChunkSizeBytes = 1

    do {
      _ = try await storage.reference(withPath: "object").putFileAsync(from: fileURL)
      XCTFail("Expected an error")
    } catch {
      let error = error as NSError
      XCTAssertEqual(error.domain, StorageErrorDomain)
      XCTAssertEqual(error.code, StorageErrorCode.unknown.rawValue)
      let underlying = try XCTUnwrap(error.userInfo[NSUnderlyingErrorKey] as? NSError)
      XCTAssertEqual(underlying.domain, NSCocoaErrorDomain)
      XCTAssertEqual(underlying.code, CocoaError.fileReadCorruptFile.rawValue)
      XCTAssertEqual(error.localizedDescription, underlying.localizedDescription)
      XCTAssertFalse(error.localizedDescription.contains("Unexpected 259 code from backend"))
    }
    await fulfillment(of: [cancelSent], timeout: 10)
  }

  func testStartReturningFinalOrCancelledFailsWith501() async throws {
    for status in ["final", "cancelled"] {
      let transport = StorageTestTransport { request in
        try self.reply(to: request, statusCode: 200, headers: [
          "X-Goog-Upload-Status": status,
          "X-Goog-Upload-URL": Self.uploadSessionURL,
        ])
      }
      await StorageHTTPService.shared.updateTestTransport(transport)

      do {
        _ = try await storage().reference(withPath: "object").putDataAsync(Data("Hi".utf8))
        XCTFail("Expected 501 for start status \(status)")
      } catch {
        let error = error as NSError
        XCTAssertEqual(error.userInfo["ResponseErrorDomain"] as? String, "com.google.HTTPStatus")
        XCTAssertEqual(error.userInfo["ResponseErrorCode"] as? Int, 501)
      }
    }
  }

  func testStartRejectsUntrustedDowngradedAndInvalidUploadURLs() async throws {
    let invalidURLs = [
      "https://evil.example/upload?upload_id=1",
      "https://notgoogleapis.com/upload?upload_id=1",
      "https://googleapis.com.evil.example/upload?upload_id=1",
      "https://localhost:9199/upload?upload_id=1",
      "http://127.0.0.1:9199/upload?upload_id=1",
      "http://firebasestorage.googleapis.com/upload?upload_id=1",
      "/relative/upload?upload_id=1",
      "file://localhost/tmp/upload",
      "ftp://firebasestorage.googleapis.com/upload",
    ]
    for badURL in invalidURLs {
      let transport = StorageTestTransport { request in
        try self.reply(to: request, statusCode: 200, headers: [
          "X-Goog-Upload-Status": "active",
          "X-Goog-Upload-URL": badURL,
        ])
      }
      await StorageHTTPService.shared.updateTestTransport(transport)

      do {
        _ = try await storage().reference(withPath: "object").putDataAsync(Data("Hi".utf8))
        XCTFail("Expected 501 for invalid upload URL \(badURL)")
      } catch {
        let error = error as NSError
        XCTAssertEqual(error.userInfo["ResponseErrorDomain"] as? String, "com.google.HTTPStatus",
                       badURL)
        XCTAssertEqual(error.userInfo["ResponseErrorCode"] as? Int, 501, badURL)
      }
      XCTAssertEqual(transport.requests.count, 1, "Must not send chunks to \(badURL)")
    }

    // Trusted Google host over https is allowed.
    let trustedTransport = StorageTestTransport { request in
      if Self.command(of: request) == "start" {
        return try self.reply(to: request, statusCode: 200, headers: [
          "X-Goog-Upload-Status": "active",
          "X-Goog-Upload-URL": "https://upload.googleapis.com/session?upload_id=trusted",
        ])
      }
      return try self.finalReply(to: request)
    }
    await StorageHTTPService.shared.updateTestTransport(trustedTransport)
    let trustedMetadata = try await storage().reference(withPath: "object")
      .putDataAsync(Data("Hi".utf8))
    XCTAssertEqual(trustedMetadata.name, "object")
    XCTAssertEqual(trustedTransport.requests.last?.url?.host, "upload.googleapis.com")

    // Emulator sessions allow loopback upload URLs, and still reject untrusted hosts.
    let emulatorStorage = storage()
    emulatorStorage.useEmulator(withHost: "localhost", port: 9199)
    let loopbackTransport = StorageTestTransport { request in
      if Self.command(of: request) == "start" {
        return try self.reply(to: request, statusCode: 200, headers: [
          "X-Goog-Upload-Status": "active",
          "X-Goog-Upload-URL": "http://127.0.0.1:9199/session?upload_id=emu",
        ])
      }
      return try self.finalReply(to: request)
    }
    await StorageHTTPService.shared.updateTestTransport(loopbackTransport)
    let emulatorMetadata = try await emulatorStorage.reference(withPath: "object")
      .putDataAsync(Data("Hi".utf8))
    XCTAssertEqual(emulatorMetadata.name, "object")
    XCTAssertEqual(loopbackTransport.requests.last?.url?.host, "127.0.0.1")

    let untrustedEmulatorTransport = StorageTestTransport { request in
      try self.reply(to: request, statusCode: 200, headers: [
        "X-Goog-Upload-Status": "active",
        "X-Goog-Upload-URL": "http://evil.example/session?upload_id=emu",
      ])
    }
    await StorageHTTPService.shared.updateTestTransport(untrustedEmulatorTransport)
    do {
      _ = try await emulatorStorage.reference(withPath: "object").putDataAsync(Data("Hi".utf8))
      XCTFail("Expected 501 for untrusted emulator upload URL")
    } catch {
      XCTAssertEqual((error as NSError).userInfo["ResponseErrorCode"] as? Int, 501)
    }
  }

  func testOversizedChunkGranularityFailsWith501WithoutAllocating() async throws {
    await StorageHTTPService.shared.updateInitialRetryIntervalForTesting(0.001)
    let oversizedValues = [
      "\(StorageResumableUpload.maxChunkBufferSize + 1)",
      "\(Int64.max)",
    ]
    for value in oversizedValues {
      // Oversized granularity on `start`.
      let startTransport = StorageTestTransport { request in
        try self.reply(to: request, statusCode: 200, headers: [
          "X-Goog-Upload-Status": "active",
          "X-Goog-Upload-URL": Self.uploadSessionURL,
          "X-Goog-Upload-Chunk-Granularity": value,
        ])
      }
      await StorageHTTPService.shared.updateTestTransport(startTransport)

      do {
        _ = try await storage().reference(withPath: "object").putDataAsync(Data("Hi".utf8))
        XCTFail("Expected 501 for start granularity \(value)")
      } catch {
        let error = error as NSError
        XCTAssertEqual(error.userInfo["ResponseErrorDomain"] as? String, "com.google.HTTPStatus")
        XCTAssertEqual(error.userInfo["ResponseErrorCode"] as? Int, 501)
      }
      XCTAssertEqual(startTransport.requests.count, 1)

      // Oversized granularity on `query`.
      let cancelSent = expectation(description: "cancelSent-\(value)")
      let queryTransport = StorageTestTransport { request in
        switch Self.command(of: request) {
        case "start":
          return try self.sessionReply(to: request)
        case "query":
          return try self.reply(to: request, statusCode: 200, headers: [
            "X-Goog-Upload-Status": "active",
            "X-Goog-Upload-Size-Received": "0",
            "X-Goog-Upload-Chunk-Granularity": value,
          ])
        case "cancel":
          cancelSent.fulfill()
          return try self.reply(to: request, statusCode: 200)
        default:
          return try self.reply(to: request, statusCode: 503)
        }
      }
      await StorageHTTPService.shared.updateTestTransport(queryTransport)

      do {
        _ = try await storage().reference(withPath: "object").putDataAsync(Data("Hi".utf8))
        XCTFail("Expected 501 for query granularity \(value)")
      } catch {
        let error = error as NSError
        XCTAssertEqual(error.userInfo["ResponseErrorDomain"] as? String, "com.google.HTTPStatus")
        XCTAssertEqual(error.userInfo["ResponseErrorCode"] as? Int, 501)
      }
      await fulfillment(of: [cancelSent], timeout: 10)
    }
  }

  func testSessionTransportErrorsRedactUploadIDFromFailingURLKeys() async throws {
    let sessionURL = try XCTUnwrap(URL(string: Self.uploadSessionURL))
    let expectedRedactedString =
      "https://firebasestorage.googleapis.com/upload/storage-session"
    let expectedRedactedURL = try XCTUnwrap(URL(string: expectedRedactedString))
    let nestedError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost, userInfo: [
      NSURLErrorFailingURLErrorKey: sessionURL,
      NSURLErrorFailingURLStringErrorKey: sessionURL.absoluteString,
    ])
    let transportError = NSError(
      domain: NSURLErrorDomain,
      code: NSURLErrorCannotFindHost,
      userInfo: [
        NSURLErrorFailingURLErrorKey: sessionURL,
        NSURLErrorFailingURLStringErrorKey: sessionURL.absoluteString,
        NSUnderlyingErrorKey: nestedError,
      ]
    )
    let cancelSent = expectation(description: "cancelSent")
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "cancel":
        cancelSent.fulfill()
        return try self.reply(to: request, statusCode: 200)
      default:
        throw transportError
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)

    do {
      _ = try await storage().reference(withPath: "object").putDataAsync(Data("Hi".utf8))
      XCTFail("Expected transport error")
    } catch {
      let error = error as NSError
      XCTAssertEqual(error.userInfo[NSURLErrorFailingURLErrorKey] as? URL, expectedRedactedURL)
      XCTAssertEqual(error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String,
                     expectedRedactedString)
      let underlying = try XCTUnwrap(error.userInfo[NSUnderlyingErrorKey] as? NSError)
      XCTAssertEqual(underlying.userInfo[NSURLErrorFailingURLErrorKey] as? URL,
                     expectedRedactedURL)
      XCTAssertEqual(underlying.userInfo[NSURLErrorFailingURLStringErrorKey] as? String,
                     expectedRedactedString)
      let nested = try XCTUnwrap(underlying.userInfo[NSUnderlyingErrorKey] as? NSError)
      XCTAssertEqual(nested.userInfo[NSURLErrorFailingURLErrorKey] as? URL, expectedRedactedURL)
      XCTAssertEqual(nested.userInfo[NSURLErrorFailingURLStringErrorKey] as? String,
                     expectedRedactedString)
      XCTAssertFalse("\(error)".contains("upload_id"))
    }
    await fulfillment(of: [cancelSent], timeout: 10)

    // Also verify retry-exhausted offline errors on `query` redact `upload_id`.
    await StorageHTTPService.shared.updateInitialRetryIntervalForTesting(0.001)
    let offlineError = NSError(
      domain: NSURLErrorDomain,
      code: NSURLErrorNotConnectedToInternet,
      userInfo: [
        NSURLErrorFailingURLErrorKey: sessionURL,
        NSURLErrorFailingURLStringErrorKey: sessionURL.absoluteString,
      ]
    )
    let offlineCancelSent = expectation(description: "offlineCancelSent")
    let offlineTransport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "cancel":
        offlineCancelSent.fulfill()
        throw offlineError
      default:
        throw offlineError
      }
    }
    await StorageHTTPService.shared.updateTestTransport(offlineTransport)
    let storage = self.storage()
    storage.maxUploadRetryTime = 0.02

    do {
      _ = try await storage.reference(withPath: "object").putDataAsync(Data("Hi".utf8))
      XCTFail("Expected offline error")
    } catch {
      let error = error as NSError
      XCTAssertEqual(error.userInfo[NSURLErrorFailingURLErrorKey] as? URL, expectedRedactedURL)
      XCTAssertEqual(error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String,
                     expectedRedactedString)
      XCTAssertFalse("\(error)".contains("upload_id"))
    }
    await fulfillment(of: [offlineCancelSent], timeout: 10)
  }

  func testCancelledStatusOnChunkOrQueryFailsWith501() async throws {
    await StorageHTTPService.shared.updateInitialRetryIntervalForTesting(0.001)
    for failOnQuery in [false, true] {
      let cancelSent = expectation(description: "cancelSent-\(failOnQuery)")
      let transport = StorageTestTransport { request in
        switch Self.command(of: request) {
        case "start":
          return try self.sessionReply(to: request)
        case "cancel":
          cancelSent.fulfill()
          return try self.reply(to: request, statusCode: 200)
        case "query":
          return try self.reply(to: request, statusCode: 200,
                                headers: ["X-Goog-Upload-Status": "cancelled"])
        default:
          return failOnQuery
            ? try self.reply(to: request, statusCode: 503)
            : try self.reply(to: request, statusCode: 200,
                             headers: ["X-Goog-Upload-Status": "cancelled"])
        }
      }
      await StorageHTTPService.shared.updateTestTransport(transport)

      do {
        _ = try await storage().reference(withPath: "object").putDataAsync(Data("Hi".utf8))
        XCTFail("Expected 501 when status is cancelled (failOnQuery=\(failOnQuery))")
      } catch {
        let error = error as NSError
        XCTAssertEqual(error.userInfo["ResponseErrorDomain"] as? String, "com.google.HTTPStatus")
        XCTAssertEqual(error.userInfo["ResponseErrorCode"] as? Int, 501)
      }
      await fulfillment(of: [cancelSent], timeout: 10)
    }
  }

  func testReceivedBytesExceedingLengthOnChunkOrQueryFailsWith501() async throws {
    await StorageHTTPService.shared.updateInitialRetryIntervalForTesting(0.001)
    let content = Data("Hi".utf8)
    for failOnQuery in [false, true] {
      let cancelSent = expectation(description: "cancelSent-\(failOnQuery)")
      let transport = StorageTestTransport { request in
        switch Self.command(of: request) {
        case "start":
          return try self.sessionReply(to: request)
        case "cancel":
          cancelSent.fulfill()
          return try self.reply(to: request, statusCode: 200)
        case "query":
          return try self.activeReply(to: request, receivedBytes: content.count + 1)
        default:
          return failOnQuery
            ? try self.reply(to: request, statusCode: 503)
            : try self.activeReply(to: request, receivedBytes: content.count + 1)
        }
      }
      await StorageHTTPService.shared.updateTestTransport(transport)

      do {
        _ = try await storage().reference(withPath: "object").putDataAsync(content)
        XCTFail("Expected 501 for oversized receivedBytes (failOnQuery=\(failOnQuery))")
      } catch {
        let error = error as NSError
        XCTAssertEqual(error.userInfo["ResponseErrorDomain"] as? String, "com.google.HTTPStatus")
        XCTAssertEqual(error.userInfo["ResponseErrorCode"] as? Int, 501)
      }
      await fulfillment(of: [cancelSent], timeout: 10)
    }
  }

  func testRetryAfterOn503IsHonoredForChunkAndQueryRetries() async throws {
    await StorageHTTPService.shared.updateInitialRetryIntervalForTesting(0.001)
    // A 503 chunk response with Retry-After exceeding maxUploadRetryTime stops immediately.
    let chunkCancelSent = expectation(description: "chunkCancelSent")
    let chunkTransport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "cancel":
        chunkCancelSent.fulfill()
        return try self.reply(to: request, statusCode: 200)
      default:
        return try self.reply(to: request, statusCode: 503, headers: ["Retry-After": "10"])
      }
    }
    await StorageHTTPService.shared.updateTestTransport(chunkTransport)
    let chunkStorage = storage()
    chunkStorage.maxUploadRetryTime = 0.05

    do {
      _ = try await chunkStorage.reference(withPath: "object").putDataAsync(Data("Hi".utf8))
      XCTFail("Expected 503")
    } catch {
      let error = error as NSError
      XCTAssertEqual(error.userInfo["ResponseErrorCode"] as? Int, 503)
      XCTAssertNil(error.userInfo[StorageHTTPService.numberOfRetriesKey])
    }
    await fulfillment(of: [chunkCancelSent], timeout: 10)
    XCTAssertEqual(chunkTransport.requests.map { Self.command(of: $0) },
                   ["start", "upload, finalize", "cancel"])

    // A 503 query response with Retry-After exceeding maxUploadRetryTime stops after 1 retry.
    let queryCancelSent = expectation(description: "queryCancelSent")
    let queryTransport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "query":
        return try self.reply(to: request, statusCode: 503, headers: ["Retry-After": "10"])
      case "cancel":
        queryCancelSent.fulfill()
        return try self.reply(to: request, statusCode: 200)
      default:
        return try self.reply(to: request, statusCode: 503)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(queryTransport)
    let queryStorage = storage()
    queryStorage.maxUploadRetryTime = 0.05

    do {
      _ = try await queryStorage.reference(withPath: "object").putDataAsync(Data("Hi".utf8))
      XCTFail("Expected 503")
    } catch {
      let error = error as NSError
      XCTAssertEqual(error.userInfo["ResponseErrorCode"] as? Int, 503)
      XCTAssertEqual(error.userInfo[StorageHTTPService.numberOfRetriesKey] as? Int, 1)
    }
    await fulfillment(of: [queryCancelSent], timeout: 10)
    XCTAssertEqual(queryTransport.requests.map { Self.command(of: $0) },
                   ["start", "upload, finalize", "query", "cancel"])
  }

  func testNonRetryableErrorAfterRetriesIncludesRetryMetadata() async throws {
    await StorageHTTPService.shared.updateInitialRetryIntervalForTesting(0.001)
    let cancelSent = expectation(description: "cancelSent")
    let transport = StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "query":
        return try self.reply(to: request, statusCode: 403)
      case "cancel":
        cancelSent.fulfill()
        return try self.reply(to: request, statusCode: 200)
      default:
        return try self.reply(to: request, statusCode: 503)
      }
    }
    await StorageHTTPService.shared.updateTestTransport(transport)

    do {
      _ = try await storage().reference(withPath: "object").putDataAsync(Data("Hi".utf8))
      XCTFail("Expected 403")
    } catch {
      let error = error as NSError
      XCTAssertEqual(error.code, StorageErrorCode.unauthorized.rawValue)
      XCTAssertEqual(error.userInfo[StorageHTTPService.numberOfRetriesKey] as? Int, 1)
      XCTAssertNotNil(error.userInfo[StorageHTTPService.elapsedTimeKey] as? TimeInterval)
    }
    await fulfillment(of: [cancelSent], timeout: 10)
  }

  // MARK: - Helpers

  private func makeUpload(source: StorageResumableUpload.Source = .data(Data()),
                          length: Int64, chunkSize: Int64 = .max,
                          usesBackgroundSession: Bool = false,
                          temporaryDirectory: URL = FileManager.default.temporaryDirectory)
    -> StorageResumableUpload {
    StorageResumableUpload(
      startRequest: URLRequest(url: objectURL()),
      source: source,
      length: length,
      contentType: "application/octet-stream",
      chunkSize: chunkSize,
      storage: storage(),
      usesBackgroundSession: usesBackgroundSession,
      temporaryDirectory: temporaryDirectory
    )
  }

  private func assertLayout(of upload: StorageResumableUpload, at offset: Int64,
                            granularity: Int64,
                            equals expected: (offset: Int64, length: Int64, command: String),
                            file: StaticString = #filePath, line: UInt = #line) {
    let layout = upload.chunkLayout(at: offset, granularity: granularity)
    XCTAssertEqual(layout.offset, expected.offset, "offset", file: file, line: line)
    XCTAssertEqual(layout.length, expected.length, "length", file: file, line: line)
    XCTAssertEqual(layout.command, expected.command, "command", file: file, line: line)
  }

  /// Asserts the headers that every request to an upload session has, and that it carries no
  /// Firebase credentials.
  private func assertSessionRequestHeaders(of request: URLRequest,
                                           file: StaticString = #filePath,
                                           line: UInt = #line) {
    XCTAssertEqual(request.value(forHTTPHeaderField: "X-Goog-Upload-Protocol"), "resumable",
                   file: file, line: line)
    XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"),
                   "\(HTTPUserAgent.standard) (GTMSUF/1)", file: file, line: line)
    XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), file: file, line: line)
    XCTAssertNil(request.value(forHTTPHeaderField: "X-Firebase-AppCheck"), file: file, line: line)
  }

  /// Returns a transport that opens an upload session, holds the first chunk until it's
  /// stopped, and answers `cancel`.
  private func holdingTransport(chunkStarted: XCTestExpectation,
                                cancelSent: XCTestExpectation) -> StorageTestTransport {
    StorageTestTransport { request in
      switch Self.command(of: request) {
      case "start":
        return try self.sessionReply(to: request)
      case "cancel":
        cancelSent.fulfill()
        return try self.reply(to: request, statusCode: 200,
                              headers: ["X-Goog-Upload-Status": "cancelled"])
      default:
        chunkStarted.fulfill()
        try await RetryBackoff.sleep(for: .infinity)
        throw CancellationError()
      }
    }
  }

  private static func command(of request: URLRequest) -> String {
    request.value(forHTTPHeaderField: "X-Goog-Upload-Command") ?? ""
  }

  private func sessionReply(to request: URLRequest) throws -> (Data, HTTPURLResponse) {
    try StorageTestHelpers.uploadResponse(to: request, finalBody: metadataJSON)
  }

  private func activeReply(to request: URLRequest,
                           receivedBytes: Int) throws -> (Data, HTTPURLResponse) {
    try reply(to: request, statusCode: 200, headers: [
      "X-Goog-Upload-Status": "active",
      "X-Goog-Upload-Size-Received": "\(receivedBytes)",
      "X-Goog-Upload-Chunk-Granularity": "\(granularity)",
    ])
  }

  private func finalReply(to request: URLRequest) throws -> (Data, HTTPURLResponse) {
    try (metadataJSON, StorageTestTransport.response(
      to: request, statusCode: 200, headers: ["X-Goog-Upload-Status": "final"]
    ))
  }

  private func reply(to request: URLRequest, statusCode: Int,
                     headers: [String: String]? = nil) throws -> (Data, HTTPURLResponse) {
    try (Data(), StorageTestTransport.response(to: request, statusCode: statusCode,
                                               headers: headers))
  }

  private func temporaryDirectory(function: String = #function) throws -> URL {
    let name = function.replacingOccurrences(of: "()", with: "")
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock {
      try? FileManager.default.removeItem(at: directory)
    }
    return directory
  }

  private func temporaryFileURL(function: String = #function) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let name = function.replacingOccurrences(of: "()", with: "")
    let fileURL = directory.appendingPathComponent("\(name)-\(UUID().uuidString).txt")
    addTeardownBlock {
      try? FileManager.default.removeItem(at: fileURL)
    }
    return fileURL
  }
}

/// Records `HTTPTransport.upload` calls, including whether each body was `.file` or `.data`,
/// the policy passed, and the uploaded bytes read before the temporary file is removed.
private final class UploadRecordingTransport: HTTPTransport, @unchecked Sendable {
  struct RecordedUpload {
    let request: URLRequest
    let fileURL: URL?
    let bytes: Data
    let policy: HTTPRequestPolicy
  }

  typealias Handler = (URLRequest, HTTPRequestPolicy) async throws -> (Data, HTTPURLResponse)

  private let reportsUploadProgress: Bool
  private let handler: Handler
  private let recordedUploads = UnfairLock<[RecordedUpload]>([])

  var uploads: [RecordedUpload] {
    recordedUploads.value()
  }

  init(reportsUploadProgress: Bool = true, _ handler: @escaping Handler) {
    self.reportsUploadProgress = reportsUploadProgress
    self.handler = handler
  }

  func data(for request: URLRequest,
            policy: HTTPRequestPolicy) async throws -> (Data, HTTPURLResponse) {
    try await handler(request, policy)
  }

  func upload(_ request: URLRequest,
              from body: HTTPUploadBody,
              policy: HTTPRequestPolicy,
              progress: @escaping @Sendable (HTTPTransferProgress) -> Void) async throws
    -> (Data, HTTPURLResponse) {
    let fileURL: URL?
    let bytes: Data
    switch body {
    case let .data(data):
      fileURL = nil
      bytes = data
    case let .file(url):
      fileURL = url
      bytes = try Data(contentsOf: url)
    }
    recordedUploads.withLock {
      $0.append(RecordedUpload(request: request, fileURL: fileURL, bytes: bytes, policy: policy))
    }
    let result = try await handler(request, policy)
    if reportsUploadProgress {
      let length = Int64(bytes.count)
      progress(HTTPTransferProgress(completedBytes: length, expectedBytes: length))
    }
    return result
  }
}

/// A one-shot async barrier that tests can open from another task.
private final class Gate: Sendable {
  private struct State {
    var isOpen = false
    var waiters: [CheckedContinuation<Void, Never>] = []
  }

  private let state = UnfairLock(State())

  var isOpen: Bool {
    state.withLock(\.isOpen)
  }

  func wait() async {
    await withCheckedContinuation { continuation in
      let shouldResume = state.withLock { state -> Bool in
        if state.isOpen {
          return true
        }
        state.waiters.append(continuation)
        return false
      }
      if shouldResume {
        continuation.resume()
      }
    }
  }

  func open() {
    let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
      state.isOpen = true
      let waiters = state.waiters
      state.waiters.removeAll()
      return waiters
    }
    for waiter in waiters {
      waiter.resume()
    }
  }
}
