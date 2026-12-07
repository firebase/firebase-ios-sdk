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
import ObjectiveC
import XCTest

// MARK: - Private Test Support Types

private extension FirestoreClient {
  func pass2CurrentUser() -> User {
    localStore.currentUser
  }

  func pass2FieldIndexes(for collectionGroup: String) throws -> [FieldIndex] {
    try localStore.backend.fieldIndexes(for: collectionGroup)
  }
}

/// Thread-safe value box for Swift 6 `@Sendable` test closures.
private final class Pass2LockedBox<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: Value

  init(_ initial: Value) {
    storage = initial
  }

  func get() -> Value {
    lock.lock()
    defer { lock.unlock() }
    return storage
  }

  func set(_ newValue: Value) {
    lock.lock()
    storage = newValue
    lock.unlock()
  }

  func mutate(_ body: (inout Value) -> Void) {
    lock.lock()
    body(&storage)
    lock.unlock()
  }
}

/// Unchecked sendable holder for passing references into concurrent stress tasks regardless of
/// whether the wrapped type conforms to `Sendable`.
private struct Pass2UncheckedRef<Value>: @unchecked Sendable {
  let value: Value
}

/// One-shot async gate that blocks a queued `operationQueue` task until `open()` is called.
private final class Pass2AsyncGate: @unchecked Sendable {
  private let lock = NSLock()
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func open() {
    let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
      guard !isOpen else { return [] }
      isOpen = true
      let pending = waiters
      waiters.removeAll()
      return pending
    }
    for cont in toResume {
      cont.resume()
    }
  }

  func wait() async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      let alreadyOpen: Bool = lock.withLock {
        if isOpen { return true }
        waiters.append(cont)
        return false
      }
      if alreadyOpen {
        cont.resume()
      }
    }
  }
}

private func pass2WaitAsync(_ semaphore: DispatchSemaphore,
                            timeout: Double) async -> DispatchTimeoutResult {
  await withCheckedContinuation { cont in
    DispatchQueue.global(qos: .userInitiated).async {
      cont.resume(returning: semaphore.wait(timeout: .now() + timeout))
    }
  }
}

/// `InputStream` whose first `read(_:maxLength:)` waits on a semaphore so tests can verify
/// synchronous `markStarted()` and `operationQueue` FIFO ordering while stream reads are in flight.
private final class Pass2GatedInputStream: InputStream, @unchecked Sendable {
  private let payload: [UInt8]
  private let releaseSem = DispatchSemaphore(value: 0)
  private let readStartedSem = DispatchSemaphore(value: 0)
  private let stateLock = NSLock()
  private var offset = 0
  private var waitedOnce = false
  private var currentStatus: Stream.Status = .notOpen

  override init(data: Data) {
    payload = Array(data)
    super.init(data: Data())
  }

  func release() {
    releaseSem.signal()
  }

  func waitUntilReadStarted(timeoutSeconds: Double = 2.0) -> Bool {
    readStartedSem.wait(timeout: .now() + timeoutSeconds) == .success
  }

  override func open() {
    stateLock.withLock { currentStatus = .open }
  }

  override func close() {
    stateLock.withLock { currentStatus = .closed }
  }

  override var streamStatus: Stream.Status {
    stateLock.withLock { currentStatus }
  }

  override var streamError: (any Error)? {
    nil
  }

  override var hasBytesAvailable: Bool {
    stateLock.withLock { offset < payload.count }
  }

  override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
    let shouldWait: Bool = stateLock.withLock {
      guard currentStatus == .open else { return false }
      if !waitedOnce {
        waitedOnce = true
        return true
      }
      return false
    }
    if shouldWait {
      readStartedSem.signal()
      _ = releaseSem.wait(timeout: .now() + 3.0)
    }
    return stateLock.withLock {
      guard currentStatus == .open else { return -1 }
      guard offset < payload.count else {
        currentStatus = .atEnd
        return 0
      }
      let remaining = payload.count - offset
      let count = min(len, remaining)
      for i in 0 ..< count {
        buffer[i] = payload[offset + i]
      }
      offset += count
      if offset >= payload.count {
        currentStatus = .atEnd
      }
      return count
    }
  }

  override func getBuffer(_ buffer: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
                          length len: UnsafeMutablePointer<Int>) -> Bool {
    false
  }
}

/// Custom `Query` subclass overriding `getDocuments(source:completion:)` (mirroring `QueryFake`)
/// to verify `async throws` `Query.getDocuments(source:)` dispatches dynamically to subclasses.
private final class Pass2QuerySubclass: FirebaseFirestore.Query, @unchecked Sendable {
  let onGetDocuments:
    @Sendable (FirestoreSource, @escaping (QuerySnapshot?, Error?) -> Void) -> Void

  init(firestore: Firestore,
       coreQuery: FirestoreCore.Query,
       onGetDocuments: @escaping @Sendable (FirestoreSource,
                                            @escaping (QuerySnapshot?, Error?) -> Void) -> Void) {
    self.onGetDocuments = onGetDocuments
    super.init(firestore: firestore, coreQuery: coreQuery)
  }

  override func getDocuments(source: FirestoreSource = .default,
                             completion: @escaping (QuerySnapshot?, Error?) -> Void) {
    onGetDocuments(source, completion)
  }
}

/// Custom `NSCompoundPredicate` returning a non-`NSPredicate` element inside `subpredicates`,
/// mirroring untyped Objective-C arrays passed to `Query.filter(using:)`.
private final class Pass2BadCompoundPredicate: NSCompoundPredicate {
  init() {
    super.init(type: .and, subpredicates: [NSPredicate(format: "age > 10")])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override var compoundPredicateType: NSCompoundPredicate.LogicalType {
    .and
  }

  override var subpredicates: [Any] {
    [NSPredicate(format: "age > 10"), "not-a-predicate" as NSString]
  }
}

/// Dynamically constructs custom `NSNumber` subclasses whose `objCType` is `"B"` (C++ `bool` /
/// 64-bit `BOOL`) while NOT being `kCFBooleanTrue`/`kCFBooleanFalse`.
private enum Pass2ObjCBoolNSNumberFactory {
  private nonisolated(unsafe) static let typePointer: UnsafePointer<CChar> = {
    let ptr = UnsafeMutablePointer<CChar>.allocate(capacity: 2)
    ptr[0] = CChar(UInt8(ascii: "B"))
    ptr[1] = 0
    return UnsafePointer(ptr)
  }()

  private static let trueClass: AnyClass = makeSubclass(
    name: "FSTAuditPass2ObjCBoolTrueNumber",
    boolValue: true
  )

  private static let falseClass: AnyClass = makeSubclass(
    name: "FSTAuditPass2ObjCBoolFalseNumber",
    boolValue: false
  )

  private static func makeSubclass(name: String, boolValue: Bool) -> AnyClass {
    if let existing = objc_lookUpClass(name) {
      return existing
    }
    let cls: AnyClass = objc_allocateClassPair(NSNumber.self, name, 0)!
    let impType: @convention(c) (AnyObject, Selector) -> UnsafePointer<CChar> = { _, _ in
      Pass2ObjCBoolNSNumberFactory.typePointer
    }
    if boolValue {
      let impBool: @convention(c) (AnyObject, Selector) -> Bool = { _, _ in true }
      let impI64: @convention(c) (AnyObject, Selector) -> Int64 = { _, _ in 1 }
      let impDouble: @convention(c) (AnyObject, Selector) -> Double = { _, _ in 1.0 }
      class_addMethod(
        cls,
        #selector(getter: NSNumber.boolValue),
        unsafeBitCast(impBool, to: IMP.self),
        "B@:"
      )
      class_addMethod(
        cls,
        #selector(getter: NSNumber.int64Value),
        unsafeBitCast(impI64, to: IMP.self),
        "q@:"
      )
      class_addMethod(
        cls,
        #selector(getter: NSNumber.doubleValue),
        unsafeBitCast(impDouble, to: IMP.self),
        "d@:"
      )
    } else {
      let impBool: @convention(c) (AnyObject, Selector) -> Bool = { _, _ in false }
      let impI64: @convention(c) (AnyObject, Selector) -> Int64 = { _, _ in 0 }
      let impDouble: @convention(c) (AnyObject, Selector) -> Double = { _, _ in 0.0 }
      class_addMethod(
        cls,
        #selector(getter: NSNumber.boolValue),
        unsafeBitCast(impBool, to: IMP.self),
        "B@:"
      )
      class_addMethod(
        cls,
        #selector(getter: NSNumber.int64Value),
        unsafeBitCast(impI64, to: IMP.self),
        "q@:"
      )
      class_addMethod(
        cls,
        #selector(getter: NSNumber.doubleValue),
        unsafeBitCast(impDouble, to: IMP.self),
        "d@:"
      )
    }
    class_addMethod(
      cls,
      #selector(getter: NSValue.objCType),
      unsafeBitCast(impType, to: IMP.self),
      "*@:"
    )
    objc_registerClassPair(cls)
    return cls
  }

  static func make(boolValue: Bool) -> NSNumber {
    let cls: AnyClass = boolValue ? trueClass : falseClass
    // swiftformat:disable:next redundantInit
    return (cls as! NSNumber.Type).init()
  }
}

/// Iteratively built and torn-down deep `Encodable` chain for `P1-42` encoder depth tests.
private final class Pass2DeepNode: Encodable {
  var value: Int
  var next: Pass2DeepNode?

  init(value: Int, next: Pass2DeepNode? = nil) {
    self.value = value
    self.next = next
  }

  static func makeChain(depth: Int) -> Pass2DeepNode {
    var head = Pass2DeepNode(value: depth)
    if depth > 0 {
      for i in stride(from: depth - 1, through: 0, by: -1) {
        head = Pass2DeepNode(value: i, next: head)
      }
    }
    return head
  }

  static func unlink(_ root: Pass2DeepNode) {
    var current: Pass2DeepNode? = root
    while let node = current {
      current = node.next
      node.next = nil
    }
  }
}

// MARK: - Pass 2 Facade, Refs, Snapshots, Value Types, SwiftUI, Codable & UserDataConverter Tests

final class Pass2FacadeAndCodableAuditTests: XCTestCase {
  // MARK: - Shared Static Test Infrastructure (Zero `self` Capture Across `@Sendable` Closures)

  private struct ProbeCommandResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String
    let timedOut: Bool
  }

  private static let sdkPathLock = NSLock()
  private nonisolated(unsafe) static var cachedMacOSSDKPath: String?

  private static func makeTempDir(prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("pass2-\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private static func makeMemoryFirestore(projectID: String = "pass2-project",
                                          databaseID: String = "(default)",
                                          initialUser: User = .unauthenticated,
                                          dispatchQueue: DispatchQueue = DispatchQueue(
                                            label: "pass2.firestore.callback.\(UUID().uuidString)"
                                          ),
                                          transport: any FirestoreTransport =
                                            AuditControllableTransport(
                                            )) -> Firestore {
    let settings = FirestoreSettings()
    settings.cacheSettings = MemoryCacheSettings()
    settings.dispatchQueue = dispatchQueue
    return Firestore(
      projectID: projectID,
      databaseID: databaseID,
      initialUser: initialUser,
      settings: settings,
      transport: transport
    )
  }

  private static func makeSQLiteFirestore(projectID: String = "pass2-project",
                                          databaseID: String = "(default)",
                                          persistenceKey: String = "pass2-app",
                                          initialUser: User = .unauthenticated,
                                          directory: URL,
                                          dispatchQueue: DispatchQueue = DispatchQueue(
                                            label: "pass2.firestore.sqlite.\(UUID().uuidString)"
                                          ),
                                          transport: any FirestoreTransport =
                                            AuditControllableTransport(
                                            )) -> Firestore {
    let settings = FirestoreSettings()
    settings.cacheSettings = PersistentCacheSettings()
    settings.persistenceDirectoryURL = directory
    settings.dispatchQueue = dispatchQueue
    return Firestore(
      projectID: projectID,
      databaseID: databaseID,
      persistenceKey: persistenceKey,
      initialUser: initialUser,
      settings: settings,
      transport: transport
    )
  }

  private static func drainQueue(_ queue: DispatchQueue) async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      queue.async {
        cont.resume()
      }
    }
  }

  private static func makeBundleElement(_ json: String) -> Data {
    let payload = Data(json.utf8)
    var out = Data("\(payload.count)".utf8)
    out.append(payload)
    return out
  }

  private static func makeNamedQueryBundle(projectID: String,
                                           bundleID: String,
                                           queryName: String) -> Data {
    let parent = "projects/\(projectID)/databases/(default)/documents"
    let nqJSON =
      #"{"namedQuery":{"name":"\#(queryName)","readTime":"2024-01-01T00:00:01Z","#
        + #""bundledQuery":{"parent":"\#(parent)","limitType":"FIRST","#
        + #""structuredQuery":{"from":[{"collectionId":"items"}]}}}}"#
    let body = makeBundleElement(nqJSON)
    let meta =
      #"{"metadata":{"id":"\#(bundleID)","version":1,"createTime":"2024-01-01T00:00:01Z","#
        + #""totalDocuments":0,"totalBytes":"\#(body.count)"}}"#
    var full = makeBundleElement(meta)
    full.append(body)
    return full
  }

  private static func runProcess(_ executablePath: String,
                                 arguments: [String],
                                 timeoutSeconds: Double = 30.0) throws -> ProbeCommandResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executablePath)
    process.arguments = arguments
    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    let exitSemaphore = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in
      exitSemaphore.signal()
    }
    try process.run()

    let ioGroup = DispatchGroup()
    let stdoutBox = Pass2LockedBox(Data())
    let stderrBox = Pass2LockedBox(Data())

    ioGroup.enter()
    DispatchQueue.global(qos: .utility).async {
      stdoutBox.set(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
      ioGroup.leave()
    }
    ioGroup.enter()
    DispatchQueue.global(qos: .utility).async {
      stderrBox.set(stderrPipe.fileHandleForReading.readDataToEndOfFile())
      ioGroup.leave()
    }

    var timedOut = false
    if exitSemaphore.wait(timeout: .now() + timeoutSeconds) == .timedOut {
      timedOut = true
      process.terminate()
      _ = exitSemaphore.wait(timeout: .now() + 1.0)
      if process.isRunning {
        kill(process.processIdentifier, SIGKILL)
      }
    }
    _ = ioGroup.wait(timeout: .now() + 5.0)
    return ProbeCommandResult(
      exitCode: timedOut ? -1 : process.terminationStatus,
      stdout: String(data: stdoutBox.get(), encoding: .utf8) ?? "",
      stderr: String(data: stderrBox.get(), encoding: .utf8) ?? "",
      timedOut: timedOut
    )
  }

  private static func resolveMacOSSDKPath() throws -> String {
    sdkPathLock.lock()
    if let cached = cachedMacOSSDKPath {
      sdkPathLock.unlock()
      return cached
    }
    sdkPathLock.unlock()

    let res = try runProcess("/usr/bin/xcrun", arguments: ["--show-sdk-path", "--sdk", "macosx"])
    guard !res.timedOut, res.exitCode == 0 else {
      throw NSError(
        domain: "Pass2SwiftProbe",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Unable to resolve macOS SDK path: \(res.stderr)"]
      )
    }
    let path = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    sdkPathLock.lock()
    cachedMacOSSDKPath = path
    sdkPathLock.unlock()
    return path
  }

  private static func locateBuiltModuleDirectory() -> URL? {
    let bundleParent = Bundle(for: Pass2FacadeAndCodableAuditTests.self)
      .bundleURL
      .deletingLastPathComponent()
    let root = AuditPaths.swiftRewriteRoot
    let candidates = [
      bundleParent,
      bundleParent.deletingLastPathComponent(),
      root.appendingPathComponent(".build/debug"),
      root.appendingPathComponent(".build/arm64-apple-macosx/debug"),
      root.appendingPathComponent(".build/x86_64-apple-macosx/debug"),
      root.appendingPathComponent(".build/release"),
      root.appendingPathComponent(".build/arm64-apple-macosx/release"),
      root.appendingPathComponent(".build/x86_64-apple-macosx/release"),
    ]
    for dir in candidates {
      let modPath = dir.appendingPathComponent("FirebaseFirestore.swiftmodule").path
      if FileManager.default.fileExists(atPath: modPath) {
        return dir
      }
    }
    return nil
  }

  private static func locateOrCreateObjCModuleMaps(near buildDir: URL) throws -> (
    urls: [URL],
    tempURLs: [URL]
  ) {
    let fm = FileManager.default
    let root = AuditPaths.swiftRewriteRoot
    let generatedDirs = [
      buildDir
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Intermediates.noindex/GeneratedModuleMaps"),
      root.appendingPathComponent(".build/out/Intermediates.noindex/GeneratedModuleMaps"),
    ]
    var maps: [URL] = []
    var seenNames: Set<String> = []
    for dir in generatedDirs where fm.fileExists(atPath: dir.path) {
      let entries = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
      for url in entries where url.pathExtension == "modulemap" {
        let name = url.lastPathComponent
        if name.hasPrefix("FirebaseFirestoreObjC"), seenNames.insert(name).inserted {
          maps.append(url)
        }
      }
      if !maps.isEmpty {
        return (maps.sorted { $0.path < $1.path }, [])
      }
    }
    let sourcesRoot = root.appendingPathComponent("Sources")
    let sourceDirs =
      (try? fm.contentsOfDirectory(at: sourcesRoot, includingPropertiesForKeys: nil)) ?? []
    var tempMaps: [URL] = []
    for dir in sourceDirs where dir.lastPathComponent.hasPrefix("FirebaseFirestoreObjC") {
      let includeDir = dir.appendingPathComponent("include").path
      guard fm.fileExists(atPath: includeDir) else { continue }
      let modName = dir.lastPathComponent
      let tempURL = fm.temporaryDirectory
        .appendingPathComponent("Pass2-\(modName)-\(UUID().uuidString).modulemap")
      let contents = """
      module \(modName) {
        umbrella "\(includeDir)"
        export *
      }
      """
      try contents.write(to: tempURL, atomically: true, encoding: .utf8)
      tempMaps.append(tempURL)
    }
    return (tempMaps.sorted { $0.path < $1.path }, tempMaps)
  }

  private static func runSwift6CompileProbe(source: String) throws -> ProbeCommandResult {
    guard let buildDir = locateBuiltModuleDirectory() else {
      throw NSError(
        domain: "Pass2SwiftProbe",
        code: 2,
        userInfo: [
          NSLocalizedDescriptionKey:
            "Missing compiled FirebaseFirestore.swiftmodule alongside test bundle or .build",
        ]
      )
    }
    let sdk = try resolveMacOSSDKPath()
    let fm = FileManager.default
    let sourcesRoot = AuditPaths.swiftRewriteRoot.appendingPathComponent("Sources")
    let sourceDirs =
      (try? fm.contentsOfDirectory(at: sourcesRoot, includingPropertiesForKeys: nil)) ?? []
    let objcIncludeDirs = sourceDirs
      .filter { $0.lastPathComponent.hasPrefix("FirebaseFirestoreObjC") }
      .map { $0.appendingPathComponent("include") }
      .filter { fm.fileExists(atPath: $0.path) }
      .sorted { $0.path < $1.path }
    let moduleMaps = try locateOrCreateObjCModuleMaps(near: buildDir)
    defer {
      for tempURL in moduleMaps.tempURLs {
        try? fm.removeItem(at: tempURL)
      }
    }

    let probeURL = fm.temporaryDirectory
      .appendingPathComponent("pass2-swift6-probe-\(UUID().uuidString).swift")
    try source.write(to: probeURL, atomically: true, encoding: .utf8)
    defer { try? fm.removeItem(at: probeURL) }

    var args = [
      "swiftc",
      "-typecheck",
      "-swift-version", "6",
      "-sdk", sdk,
      "-I", buildDir.path,
    ]
    for includeDir in objcIncludeDirs {
      args += ["-Xcc", "-I\(includeDir.path)"]
    }
    for mapURL in moduleMaps.urls {
      args += ["-Xcc", "-fmodule-map-file=\(mapURL.path)"]
    }
    args.append(probeURL.path)

    return try runProcess("/usr/bin/xcrun", arguments: args)
  }

  private static func assertFailedPreconditionNSError(_ error: any Error,
                                                      label: String,
                                                      file: StaticString = #filePath,
                                                      line: UInt = #line) {
    XCTAssertFalse(
      error is EngineError,
      "\(label) leaked internal FirestoreCore.EngineError instead of NSError: \(error)",
      file: file,
      line: line
    )
    let nsErr = error as NSError
    XCTAssertEqual(
      nsErr.domain,
      FirestoreErrorDomain,
      "\(label) expected domain \(FirestoreErrorDomain), got \(nsErr.domain)",
      file: file,
      line: line
    )
    XCTAssertEqual(
      nsErr.code,
      FirestoreErrorCode.failedPrecondition.rawValue,
      "\(label) expected code failedPrecondition, got \(nsErr.code)",
      file: file,
      line: line
    )
  }

  // MARK: - P0-08 (FC-01): Startup Auth User Change Race

  func testP0_08_StartupAuthUserChangeRaceSyncsEngineUser() async throws {
    try await withAuditTimeout(seconds: 10.0, description: "P0-08 startup auth race") {
      let targetUser = User(uid: "user-B")
      for trial in 0 ..< 15 {
        let dir = try Self.makeTempDir(prefix: "p0-08-\(trial)")
        let db = Self.makeSQLiteFirestore(
          persistenceKey: "p0-08-\(trial)",
          initialUser: .unauthenticated,
          directory: dir
        )

        let startBarrier = DispatchSemaphore(value: 0)
        let authFinished = DispatchSemaphore(value: 0)
        let stopPolling = Pass2LockedBox(false)

        // Poll for the window after `captureEngineStartupSnapshot()` sets `_started = true`
        // while `buildEngine(from:)` is opening SQLite on disk with `_engine == nil`.
        DispatchQueue.global(qos: .userInteractive).async {
          startBarrier.signal()
          let deadline = Date().addingTimeInterval(2.0)
          while Date() < deadline && !stopPolling.get() {
            let started = db.lock.withLock { db._started }
            if started {
              db.handleAuthUserChange(targetUser)
              authFinished.signal()
              return
            }
          }
          db.handleAuthUserChange(targetUser)
          authFinished.signal()
        }

        _ = await pass2WaitAsync(startBarrier, timeout: 2.0)
        let engine = try db.ensureEngine()
        stopPolling.set(true)
        _ = await pass2WaitAsync(authFinished, timeout: 2.0)

        await db.awaitStartupIfNeeded()
        await db.drainPendingOperations()
        let activeUser = await engine.pass2CurrentUser()

        try await db.terminate()
        try? FileManager.default.removeItem(at: dir)

        XCTAssertEqual(
          activeUser,
          targetUser,
          "Trial \(trial): engine stayed on stale user \(String(describing: activeUser.uid)) "
            + "instead of \(String(describing: targetUser.uid)) (P0-08)"
        )
        if activeUser != targetUser {
          return
        }
      }
    }
  }

  // MARK: - P0-12 (CU-01): Decimal Decoding SIGTRAP & Finite Overflow

  func testP0_12_DecimalDecodeInfinityProbesAndFiniteOverflow() throws {
    assertCrashProbeExitsCleanly("decimal-decode-pos-inf")
    assertCrashProbeExitsCleanly("decimal-decode-neg-inf")

    struct DecBox: Decodable {
      let v: Decimal
    }

    let decoder = Firestore.Decoder()
    for overflowing in [1e300, -1e300] {
      do {
        let decoded = try decoder.decode(DecBox.self, from: ["v": overflowing])
        XCTFail(
          "Expected DecodingError.dataCorrupted for overflowing Double \(overflowing), "
            + "got \(decoded.v) (P0-12)"
        )
      } catch DecodingError.dataCorrupted {
        // Expected clean dataCorrupted error rather than silent Decimal.nan.
      } catch {
        XCTFail("Expected DecodingError.dataCorrupted for \(overflowing), got \(error) (P0-12)")
      }
    }

    let validInt = try decoder.decode(DecBox.self, from: ["v": 42])
    XCTAssertEqual(validInt.v, Decimal(42))
    let validDouble = try decoder.decode(DecBox.self, from: ["v": 12.5])
    XCTAssertEqual(validDouble.v, Decimal(string: "12.5"))
  }

  // MARK: - P1-28 (FC-02): Terminated Async Entry Points Map Errors to FirestoreErrorDomain

  func testP1_28_TerminatedAsyncEntryPointsMapToFirestoreErrorDomain() async throws {
    try await withAuditTimeout(seconds: 5.0, description: "P1-28 terminated async mapping") {
      let db = Self.makeMemoryFirestore()
      try await db.terminate()

      // 1. runTransaction<T>
      do {
        let _: Int = try await db.runTransaction { (_: Transaction) async throws -> Int in 1 }
        XCTFail("Expected runTransaction<T> to throw on terminated Firestore")
      } catch {
        Self.assertFailedPreconditionNSError(error, label: "runTransaction<T>")
      }

      // 2. runTransaction(_:)
      do {
        let _: Any? = try await db.runTransaction { (_: Transaction, _: NSErrorPointer) -> Any? in
          nil
        }
        XCTFail("Expected runTransaction(_:) to throw on terminated Firestore")
      } catch {
        Self.assertFailedPreconditionNSError(error, label: "runTransaction(_:)")
      }

      // 3. loadBundle(Data)
      do {
        let _: FirebaseFirestore.LoadBundleTaskProgress = try await db.loadBundle(Data("x".utf8))
        XCTFail("Expected loadBundle(Data) to throw on terminated Firestore")
      } catch {
        Self.assertFailedPreconditionNSError(error, label: "loadBundle(Data)")
      }

      // 4. loadBundle(InputStream)
      do {
        let stream = InputStream(data: Data("x".utf8))
        let _: FirebaseFirestore.LoadBundleTaskProgress = try await db.loadBundle(stream)
        XCTFail("Expected loadBundle(InputStream) to throw on terminated Firestore")
      } catch {
        Self.assertFailedPreconditionNSError(error, label: "loadBundle(InputStream)")
      }

      // 5. enableNetwork()
      do {
        try await db.enableNetwork()
        XCTFail("Expected enableNetwork() to throw on terminated Firestore")
      } catch {
        Self.assertFailedPreconditionNSError(error, label: "enableNetwork()")
      }

      // 6. disableNetwork()
      do {
        try await db.disableNetwork()
        XCTFail("Expected disableNetwork() to throw on terminated Firestore")
      } catch {
        Self.assertFailedPreconditionNSError(error, label: "disableNetwork()")
      }

      // 7. waitForPendingWrites()
      do {
        try await db.waitForPendingWrites()
        XCTFail("Expected waitForPendingWrites() to throw on terminated Firestore")
      } catch {
        Self.assertFailedPreconditionNSError(error, label: "waitForPendingWrites()")
      }

      // 8. getAggregation(source:)
      do {
        _ = try await db.collection("items").count.getAggregation(source: .server)
        XCTFail("Expected getAggregation(source:) to throw on terminated Firestore")
      } catch {
        Self.assertFailedPreconditionNSError(error, label: "getAggregation(source:)")
      }

      // 9a. batch().commit() on terminated Firestore
      do {
        try await db.batch().commit()
        XCTFail("Expected batch().commit() to throw on terminated Firestore")
      } catch {
        Self.assertFailedPreconditionNSError(error, label: "batch().commit() terminated")
      }

      // 9b. batch().commit() when ensureEngine() fails (clearing persistence)
      let db2 = Self.makeMemoryFirestore()
      let batch2 = db2.batch()
      db2.lock.withLock { db2._clearingPersistence = true }
      defer { db2.lock.withLock { db2._clearingPersistence = false } }
      do {
        try await batch2.commit()
        XCTFail("Expected batch().commit() to throw while clearing persistence")
      } catch {
        Self.assertFailedPreconditionNSError(error, label: "batch().commit() clearingPersistence")
      }
    }
  }

  // MARK: - P1-29 (FC-03): Lifecycle Races Across ensureEngine / terminate / clearPersistence

  func testP1_29_LifecycleRacesBetweenEnsureEngineTerminateAndClearPersistence() async throws {
    try await withAuditTimeout(seconds: 10.0, description: "P1-29 lifecycle races") {
      // Gap 3 (deterministic): overlapping clearPersistence() must fail with failedPrecondition.
      let dirOverlap = try Self.makeTempDir(prefix: "p1-29-overlap")
      defer { try? FileManager.default.removeItem(at: dirOverlap) }
      let dbOverlap = Self.makeSQLiteFirestore(directory: dirOverlap)
      dbOverlap.lock.withLock { dbOverlap._clearingPersistence = true }
      var overlapRejected = false
      do {
        try await dbOverlap.clearPersistence()
      } catch {
        overlapRejected = true
        Self.assertFailedPreconditionNSError(error, label: "overlapping clearPersistence()")
      }
      let flagStillTrue = dbOverlap.lock.withLock { dbOverlap._clearingPersistence }
      dbOverlap.lock.withLock { dbOverlap._clearingPersistence = false }
      XCTAssertTrue(
        overlapRejected,
        "Overlapping clearPersistence() while _clearingPersistence is true must fail (P1-29)"
      )
      XCTAssertTrue(
        flagStillTrue,
        "Rejected overlapping clearPersistence() must preserve _clearingPersistence (P1-29)"
      )

      // Gap 4: back-to-back detachAndTerminateForAppDeletion -> terminate -> clearPersistence.
      for trial in 0 ..< 15 {
        let dir = try Self.makeTempDir(prefix: "p1-29-detach-\(trial)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = Self.makeSQLiteFirestore(persistenceKey: "detach-\(trial)", directory: dir)
        try await db.disableNetwork()
        db.collection("items").document("d1").setData(["v": trial], completion: nil)
        await db.drainPendingOperations()

        db.detachAndTerminateForAppDeletion()
        try await db.terminate()
        let stillTerminating = db.lock.withLock { db._terminating }
        XCTAssertFalse(
          stillTerminating,
          "Trial \(trial): _terminating must be false once terminate() returns after "
            + "detachAndTerminateForAppDeletion() (P1-29)"
        )
        try await db.clearPersistence()
      }

      // Gap 1 & Gap 2: ensureEngine() racing with terminate() followed by clearPersistence().
      for trial in 0 ..< 10 {
        let dir = try Self.makeTempDir(prefix: "p1-29-init-\(trial)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = Self.makeSQLiteFirestore(persistenceKey: "init-\(trial)", directory: dir)
        let initTask = Task.detached {
          _ = try? db.ensureEngine()
        }
        try await db.terminate()
        await initTask.value
        try await db.clearPersistence()
      }

      // Gap 3 (concurrent): two simultaneous clearPersistence() calls must never throw .unknown.
      let dirConc = try Self.makeTempDir(prefix: "p1-29-conc-clear")
      defer { try? FileManager.default.removeItem(at: dirConc) }
      let dbConc = Self.makeSQLiteFirestore(persistenceKey: "conc-clear", directory: dirConc)
      try await dbConc.disableNetwork()
      dbConc.collection("items").document("d1").setData(["v": 1], completion: nil)
      await dbConc.drainPendingOperations()
      try await dbConc.terminate()

      let t1 = Task<Error?, Never> {
        do {
          try await dbConc.clearPersistence()
          return nil
        } catch {
          return error
        }
      }
      let t2 = Task<Error?, Never> {
        do {
          try await dbConc.clearPersistence()
          return nil
        } catch {
          return error
        }
      }
      let errors = [await t1.value, await t2.value].compactMap { $0 }
      XCTAssertLessThanOrEqual(
        errors.count,
        1,
        "At least one concurrent clearPersistence() must succeed"
      )
      for err in errors {
        Self.assertFailedPreconditionNSError(err, label: "concurrent clearPersistence()")
      }
    }
  }

  // MARK: - P1-31 (FC-05): addSnapshotsInSyncListener Non-@Sendable Closure in Swift 6

  func testP1_31_AddSnapshotsInSyncListenerAcceptsNonSendableClosureInSwift6() async throws {
    let probeSource = """
    import FirebaseFirestore

    final class NonSendableCounter {
      var count = 0
    }

    func probe(db: Firestore) -> any ListenerRegistration {
      let counter = NonSendableCounter()
      return db.addSnapshotsInSyncListener {
        counter.count += 1
      }
    }
    """
    let probeResult = try Self.runSwift6CompileProbe(source: probeSource)
    XCTAssertFalse(probeResult.timedOut, "Swift 6 compile probe timed out")
    XCTAssertEqual(
      probeResult.exitCode,
      0,
      "addSnapshotsInSyncListener must accept a non-@Sendable closure capturing mutable "
        + "non-Sendable state in Swift 6 mode (P1-31):\n\(probeResult.stderr)"
    )

    // Runtime check: verify callback fires on the configured user dispatchQueue.
    try await withAuditTimeout(seconds: 5.0, description: "P1-31 runtime snapshots-in-sync") {
      let callbackQueue = DispatchQueue(label: "pass2.p1-31.callback")
      let queueKey = DispatchSpecificKey<String>()
      callbackQueue.setSpecific(key: queueKey, value: "pass2.p1-31")
      let db = Self.makeMemoryFirestore(dispatchQueue: callbackQueue)
      try await db.disableNetwork()

      let firedOnCallbackQueue = Pass2LockedBox(false)
      let firedSem = DispatchSemaphore(value: 0)
      let docReg = db.collection("items").document("d1").addSnapshotListener { _, _ in }
      let syncReg = db.addSnapshotsInSyncListener {
        if DispatchQueue.getSpecific(key: queueKey) == "pass2.p1-31" {
          firedOnCallbackQueue.set(true)
        }
        firedSem.signal()
      }
      db.collection("items").document("d1").setData(["v": 1], completion: nil)
      await db.drainPendingOperations()

      XCTAssertEqual(
        firedSem.wait(timeout: .now() + 2.0),
        .success,
        "Expected addSnapshotsInSyncListener to fire after local write"
      )
      XCTAssertTrue(firedOnCallbackQueue.get(), "Callback must execute on settings.dispatchQueue")
      syncReg.remove()
      docReg.remove()
      try await db.terminate()
    }
  }

  // MARK: - P1-32 (FC-06): FirestoreSettings Thread Safety & Defensive Copy

  func testP1_32_FirestoreSettingsThreadSafetyAndDefensiveCopy() async throws {
    let sendableProbe = """
    import FirebaseFirestore

    func requireSendable<T: Sendable>(_: T) {}
    func probe() {
      requireSendable(FirestoreSettings())
    }
    """
    let sendableResult = try Self.runSwift6CompileProbe(source: sendableProbe)
    XCTAssertFalse(sendableResult.timedOut, "Swift 6 Sendable probe timed out")
    let conformsToSendable = (sendableResult.exitCode == 0)

    if conformsToSendable {
      // EPHEMERAL: detects unsynchronized `@unchecked Sendable` on `FirestoreSettings` even when
      // tests run without ThreadSanitizer (without risking an in-process ARC double-free crash on
      // unfixed `1c15ef63b`). Slice starting at `class FirestoreSettings` so `SerialTaskQueue`'s
      // lock earlier in the file is not matched.
      let settingsURL = AuditPaths.swiftRewriteRoot
        .appendingPathComponent("Sources/FirebaseFirestore/FirestoreSettings.swift")
      let source = try String(contentsOf: settingsURL, encoding: .utf8)
      guard let classRange = source.range(of: "public final class FirestoreSettings") else {
        XCTFail("Could not locate public final class FirestoreSettings in FirestoreSettings.swift")
        return
      }
      let settingsBody = String(source[classRange.lowerBound...])
      let hasSynchronization =
        settingsBody.contains("NSLock") || settingsBody.contains("OSAllocatedUnfairLock")
      XCTAssertTrue(
        hasSynchronization,
        "FirestoreSettings declares @unchecked Sendable without locking mutable fields (P1-32)"
      )

      if hasSynchronization {
        // Concurrent multi-task read/write/defensiveCopy/equality stress test (catches races under
        // TSan and verifies lock release on invalid cacheSizeBytes exception).
        try await withAuditTimeout(seconds: 5.0, description: "P1-32 settings stress") {
          let shared = Pass2UncheckedRef(value: FirestoreSettings())
          let qA = DispatchQueue(label: "pass2.p1-32.a")
          let qB = DispatchQueue(label: "pass2.p1-32.b")

          await withTaskGroup(of: Void.self) { group in
            for worker in 0 ..< 6 {
              group.addTask {
                for i in 0 ..< 250 {
                  if worker % 2 == 0 {
                    shared.value.host = (i % 2 == 0) ? "host-a.local:8080" : "host-b.local:9090"
                    shared.value.isSSLEnabled = (i % 2 == 0)
                    shared.value.dispatchQueue = (i % 2 == 0) ? qA : qB
                    shared.value.cacheSettings =
                      (i % 2 == 0) ? MemoryCacheSettings() : PersistentCacheSettings()
                  } else {
                    let copy = shared.value.defensiveCopy()
                    _ = copy.host
                    _ = copy.isSSLEnabled
                    _ = copy.cacheSettings
                    _ = copy.isEqual(shared.value)
                    _ = copy.hash
                  }
                }
              }
            }
          }

          let exc = catchObjCException {
            shared.value.cacheSizeBytes = 10
          }
          XCTAssertEqual(exc?.domain, "FIRInvalidArgumentException")
          // Lock must have been released before raising so subsequent reads do not deadlock.
          _ = shared.value.cacheSizeBytes
        }
      }
    }
  }

  // MARK: - P1-33 (FC-07): Query Subclass Override Invoked by Async getDocuments

  func testP1_33_QuerySubclassOverrideInvokedByAsyncGetDocuments() async throws {
    try await withAuditTimeout(seconds: 5.0, description: "P1-33 Query subclass async dispatch") {
      let transport = AuditControllableTransport()
      await transport.setOpenBidiHook { _, _ in
        throw TransportError.connectionClosed("Subclass override should never dial transport")
      }
      let db = Self.makeMemoryFirestore(transport: transport)
      let baseQuery = db.collection("items")
      let overrideInvoked = Pass2LockedBox(false)
      let observedSource = Pass2LockedBox<FirestoreSource?>(nil)

      let fakeKey = DocumentKey(path: ResourcePath(["items", "fake-doc"]))
      let fakeDoc = MutableDocument(
        key: fakeKey,
        state: .found,
        version: SnapshotVersion(seconds: 1, nanoseconds: 0),
        data: ObjectValue([RawUTF8Key("title"): .string("stubbed")])
      )
      let fakeViewSnap = ViewSnapshot(
        query: baseQuery.coreQuery,
        documents: [fakeDoc],
        documentChanges: [
          FirestoreCore.DocumentChange(type: .added, document: fakeDoc, oldIndex: nil, newIndex: 0),
        ],
        isFromCache: false,
        hasPendingWrites: false,
        syncStateChanged: true
      )
      let fakeSnapshot = QuerySnapshot(
        firestore: db,
        query: baseQuery,
        snapshot: fakeViewSnap,
        excludesMetadataChanges: false
      )

      let customQuery = Pass2QuerySubclass(firestore: db, coreQuery: baseQuery.coreQuery) {
        source, completion in
        overrideInvoked.set(true)
        observedSource.set(source)
        completion(fakeSnapshot, nil)
      }

      let snap = try await customQuery.getDocuments(source: .default)
      XCTAssertTrue(
        overrideInvoked.get(),
        "Query.getDocuments(source:) async throws must dynamically invoke subclass override (P1-33)"
      )
      XCTAssertEqual(observedSource.get(), .default)
      XCTAssertEqual(snap.documents.map(\.documentID), ["fake-doc"])

      let openedStreams = await transport.openedBidiStreams
      XCTAssertTrue(
        openedStreams.isEmpty,
        "Subclass override must not open any live Firestore transport streams (P1-33)"
      )
      try await db.terminate()
    }
  }

  // MARK: - P1-35 (FR-01): Query.limit(to: NSNotFound / Int32.max) Clears Limit

  func testP1_35_QueryLimitNSNotFoundAndInt32MaxClearLimit() async throws {
    try await withAuditTimeout(seconds: 5.0, description: "P1-35 Query limit NSNotFound") {
      let db = Self.makeMemoryFirestore()
      try await db.disableNetwork()
      let base = db.collection("items")
      // In shipping FIRQuery.mm:158, CollectionReference and Query have distinct runtime classes;
      // compare limit-cleared Query instances against an equivalent unlimited Query.
      let baseQuery = FirebaseFirestore.Query(firestore: db, coreQuery: base.coreQuery)

      let limitNotFound = base.limit(to: NSNotFound)
      XCTAssertNil(
        limitNotFound.coreQuery.limit,
        "limit(to: NSNotFound) must clear limit to nil (kNoLimit) (P1-35)"
      )
      XCTAssertEqual(limitNotFound.coreQuery, base.coreQuery)
      XCTAssertTrue(
        limitNotFound.isEqual(baseQuery),
        "limit(to: NSNotFound) must compare equal to unlimited query (P1-35)"
      )
      XCTAssertEqual(limitNotFound.hash, baseQuery.hash)

      let limitInt32Max = base.limit(to: Int(Int32.max))
      XCTAssertNil(
        limitInt32Max.coreQuery.limit,
        "limit(to: Int(Int32.max)) must clear limit to nil (kNoLimit) (P1-35)"
      )
      XCTAssertTrue(limitInt32Max.isEqual(baseQuery))

      let clearedExisting = base.limit(to: 5).limit(to: NSNotFound)
      XCTAssertNil(clearedExisting.coreQuery.limit)
      XCTAssertTrue(clearedExisting.isEqual(baseQuery))

      let limitToLastNotFound = base.limit(toLast: NSNotFound)
      XCTAssertNil(
        limitToLastNotFound.coreQuery.limit,
        "limit(toLast: NSNotFound) must clear limit to nil (P1-35)"
      )
      XCTAssertTrue(limitToLastNotFound.isEqual(baseQuery))

      // Must NOT throw or raise even without order(by:).
      let asyncSnap = try await limitToLastNotFound.getDocuments(source: .cache)
      XCTAssertTrue(asyncSnap.isEmpty)

      let cbSem = DispatchSemaphore(value: 0)
      let cbErr = Pass2LockedBox<Error?>(nil)
      let exc = catchObjCException {
        limitToLastNotFound.getDocuments(source: .cache) { _, error in
          cbErr.set(error)
          cbSem.signal()
        }
      }
      XCTAssertNil(
        exc,
        "limit(toLast: NSNotFound) without order(by:) must not raise an exception (P1-35)"
      )
      if exc == nil {
        XCTAssertEqual(cbSem.wait(timeout: .now() + 2.0), .success)
        XCTAssertNil(cbErr.get())
      }

      XCTAssertEqual(
        catchObjCException { _ = base.limit(to: 0) }?.domain,
        "FIRInvalidArgumentException"
      )
      XCTAssertEqual(
        catchObjCException { _ = base.limit(toLast: -1) }?.domain,
        "FIRInvalidArgumentException"
      )
      try await db.terminate()
    }
  }

  // MARK: - P1-36 (FR-02): FirestoreQueryObservable FIFO Delivery & Error Projection Order

  func testP1_36_FirestoreQueryObservableFIFODeliveryAndErrorOrder() throws {
    // EPHEMERAL: `FirestoreQueryObservable.swift` is gated on
    // `#if canImport(SwiftUI) && canImport(FirebaseCore)`, which is compiled out in standalone
    // `SwiftRewrite` package builds without `FirebaseCore`. Verify both `FR-02` contracts
    // (deterministic FIFO `DispatchQueue.main.async` / `MainActor.assumeIsolated` delivery without
    // unstructured `Task { @MainActor`, and projecting `configuration.error` before updating
    // `@Published var items`) directly on `FirestoreQueryObservable.swift`.
    let observableURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent(
        "Sources/FirebaseFirestore/PropertyWrapper/FirestoreQueryObservable.swift"
      )
    let source = try String(contentsOf: observableURL, encoding: .utf8)

    // 1. Verify setupListener() does not spawn independent unstructured `Task { @MainActor` hops.
    guard let setupRange = source.range(of: "private func setupListener()") else {
      XCTFail("Could not locate setupListener() in FirestoreQueryObservable.swift")
      return
    }
    let afterSetup = source[setupRange.lowerBound...]
    let nextFuncRange = afterSetup.range(of: "private func projectError")
    let setupBody = String(
      nextFuncRange.map { afterSetup[..<$0.lowerBound] } ?? afterSetup
    )
    XCTAssertFalse(
      setupBody.contains("Task { @MainActor"),
      "setupListener() must not dispatch snapshots via unstructured Task { @MainActor } (P1-36)"
    )
    let hasFIFOMainDispatch =
      setupBody.contains("DispatchQueue.main.async")
        && setupBody.contains("MainActor.assumeIsolated")
    XCTAssertTrue(
      hasFIFOMainDispatch,
      "setupListener() must preserve FIFO delivery via DispatchQueue.main.async + "
        + "MainActor.assumeIsolated (P1-36)"
    )

    // 2. Verify error branch projects `configuration.error` BEFORE updating `@Published var items`.
    guard let errorBranchStart = source.range(of: "if let error {") else {
      XCTFail("Could not locate `if let error {` branch in makeSnapshotHandler")
      return
    }
    let afterErrorBranch = source[errorBranchStart.lowerBound...]
    guard let returnRange = afterErrorBranch.range(of: "return") else {
      XCTFail("Could not locate end of `if let error` branch")
      return
    }
    let errorBranchBody = String(afterErrorBranch[..<returnRange.lowerBound])
    let projectIdx = errorBranchBody.range(of: "projectError(error)")?.lowerBound
    let itemsIdx = errorBranchBody.range(of: "items = makeFailure(error)")?.lowerBound
    XCTAssertNotNil(projectIdx, "Missing projectError(error) in error branch")
    XCTAssertNotNil(itemsIdx, "Missing items = makeFailure(error) in error branch")
    if let p = projectIdx, let i = itemsIdx {
      XCTAssertLessThan(
        p,
        i,
        "configuration.error must be updated via projectError(error) BEFORE mutating @Published "
          + "items triggers objectWillChange (P1-36)"
      )
    }
  }

  // MARK: - P1-38 (FR-04): Snapshot Listeners Suppress Post-Termination Error Callbacks

  func testP1_38_SnapshotListenersDoNotEmitPostTerminationErrors() async throws {
    try await withAuditTimeout(seconds: 5.0, description: "P1-38 post-termination errors") {
      let callbackQueue = DispatchQueue(label: "pass2.p1-38.callback")
      let db = Self.makeMemoryFirestore(dispatchQueue: callbackQueue)
      let gate = Pass2AsyncGate()
      let gateEntered = DispatchSemaphore(value: 0)

      // Block `operationQueue` so listeners pass `verifyNotTerminated()` and queue behind `gate`.
      db.enqueueOperation {
        gateEntered.signal()
        await gate.wait()
      }
      XCTAssertEqual(gateEntered.wait(timeout: .now() + 2.0), .success)

      let docErrors = Pass2LockedBox<[Error]>([])
      let queryErrors = Pass2LockedBox<[Error]>([])

      let docReg = db.collection("items").document("d1").addSnapshotListener { _, err in
        if let err { docErrors.mutate { $0.append(err) } }
      }
      let queryReg = db.collection("items").addSnapshotListener { _, err in
        if let err { queryErrors.mutate { $0.append(err) } }
      }

      // Terminate synchronously before the queued listener closures run on `operationQueue`.
      db.detachAndTerminateForAppDeletion()
      gate.open()

      await db.drainPendingOperations()
      await Self.drainQueue(callbackQueue)

      XCTAssertTrue(
        docErrors.get().isEmpty,
        "DocumentReference.addSnapshotListener emitted post-termination error: "
          + "\(docErrors.get()) (P1-38)"
      )
      XCTAssertTrue(
        queryErrors.get().isEmpty,
        "Query.addSnapshotListener emitted post-termination error: \(queryErrors.get()) (P1-38)"
      )
      docReg.remove()
      queryReg.remove()
      try await db.terminate()
    }
  }

  // MARK: - P1-39 (FR-05): QuerySnapshot.isEqual Includes documentChanges & Flags

  func testP1_39_QuerySnapshotEqualityIncludesDocumentChangesAndFlags() {
    let db = Self.makeMemoryFirestore()
    let query = db.collection("items")
    let docKey = DocumentKey(path: ResourcePath(["items", "d1"]))
    let doc = MutableDocument(
      key: docKey,
      state: .found,
      version: SnapshotVersion(seconds: 10, nanoseconds: 0),
      data: ObjectValue([RawUTF8Key("name"): .string("alpha")])
    )

    let initialView = ViewSnapshot(
      query: query.coreQuery,
      documents: [doc],
      documentChanges: [
        FirestoreCore.DocumentChange(type: .added, document: doc, oldIndex: nil, newIndex: 0),
      ],
      isFromCache: false,
      hasPendingWrites: false,
      syncStateChanged: true,
      hasCachedResults: false,
      mutatedKeys: [],
      synthesizeInitialAddedChanges: false,
      excludesMetadataChanges: false
    )
    let noOpView = ViewSnapshot(
      query: query.coreQuery,
      documents: [doc],
      documentChanges: [],
      isFromCache: false,
      hasPendingWrites: false,
      syncStateChanged: false,
      hasCachedResults: false,
      mutatedKeys: [],
      synthesizeInitialAddedChanges: false,
      excludesMetadataChanges: false
    )
    let synthInitialView = ViewSnapshot(
      query: query.coreQuery,
      documents: [doc],
      documentChanges: [],
      isFromCache: false,
      hasPendingWrites: false,
      syncStateChanged: false,
      hasCachedResults: false,
      mutatedKeys: [],
      synthesizeInitialAddedChanges: true,
      excludesMetadataChanges: false
    )
    let cachedResultsView = ViewSnapshot(
      query: query.coreQuery,
      documents: [doc],
      documentChanges: [],
      isFromCache: false,
      hasPendingWrites: false,
      syncStateChanged: false,
      hasCachedResults: true,
      mutatedKeys: [],
      synthesizeInitialAddedChanges: false,
      excludesMetadataChanges: false
    )

    let snapInitial = QuerySnapshot(
      firestore: db, query: query, snapshot: initialView, excludesMetadataChanges: false
    )
    let snapInitialCopy = QuerySnapshot(
      firestore: db, query: query, snapshot: initialView, excludesMetadataChanges: false
    )
    let snapNoOp = QuerySnapshot(
      firestore: db, query: query, snapshot: noOpView, excludesMetadataChanges: false
    )
    let snapSynth = QuerySnapshot(
      firestore: db, query: query, snapshot: synthInitialView, excludesMetadataChanges: false
    )
    let snapCached = QuerySnapshot(
      firestore: db, query: query, snapshot: cachedResultsView, excludesMetadataChanges: false
    )

    XCTAssertEqual(snapInitial.documentChanges.count, 1)
    XCTAssertTrue(snapNoOp.documentChanges.isEmpty)
    XCTAssertEqual(snapSynth.documentChanges.count, 1)

    XCTAssertTrue(snapInitial.isEqual(snapInitialCopy))
    XCTAssertEqual(snapInitial.hash, snapInitialCopy.hash)
    XCTAssertFalse(
      snapInitial.isEqual(snapNoOp),
      "QuerySnapshots with different documentChanges must not compare equal (P1-39)"
    )
    XCTAssertFalse(
      snapNoOp.isEqual(snapInitial),
      "QuerySnapshot.isEqual must be symmetric for different documentChanges (P1-39)"
    )
    XCTAssertFalse(
      snapSynth.isEqual(snapNoOp),
      "QuerySnapshots differing in synthesizeInitialAddedChanges must not compare equal (P1-39)"
    )
    XCTAssertFalse(
      snapCached.isEqual(snapNoOp),
      "QuerySnapshots differing in hasCachedResults must not compare equal (P1-39)"
    )
  }

  // MARK: - P1-40 (FR-06): Objective-C setData:mergeFields: Handles nil & Non-Array Safely

  func testP1_40_ObjCSetDataMergeFieldsHandlesNilAndRejectsNonArray() async throws {
    assertCrashProbeExitsCleanly("objc-setdata-nil-mergefields")

    try await withAuditTimeout(seconds: 5.0, description: "P1-40 ObjC non-array mergeFields") {
      let db = Self.makeMemoryFirestore()
      try await db.disableNetwork()
      let docRef = db.collection("items").document("d1")

      let sel2 = NSSelectorFromString("setData:mergeFields:")
      let imp2 = try XCTUnwrap(docRef.method(for: sel2))
      typealias SetMerge2Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?) -> Void
      let fn2 = unsafeBitCast(imp2, to: SetMerge2Fn.self)
      let exc2 = catchObjCException {
        fn2(docRef, sel2, ["a": 1] as NSDictionary, NSNumber(value: 42))
      }
      XCTAssertEqual(
        exc2?.domain,
        "FIRInvalidArgumentException",
        "Non-array mergeFields in setData:mergeFields: must raise FIRInvalidArgumentException "
          + "instead of NSInvalidArgumentException unrecognized selector (P1-40)"
      )

      let sel3 = NSSelectorFromString("setData:mergeFields:completion:")
      let imp3 = try XCTUnwrap(docRef.method(for: sel3))
      typealias SetMerge3Fn =
        @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?, AnyObject?) -> Void
      let fn3 = unsafeBitCast(imp3, to: SetMerge3Fn.self)
      let exc3 = catchObjCException {
        fn3(docRef, sel3, ["a": 1] as NSDictionary, NSNumber(value: 42), nil)
      }
      XCTAssertEqual(
        exc3?.domain,
        "FIRInvalidArgumentException",
        "Non-array mergeFields in setData:mergeFields:completion: must raise "
          + "FIRInvalidArgumentException (P1-40)"
      )
      try await db.terminate()
    }
  }

  // MARK: - P1-42 (CU-03): Firestore.Encoder Max Nesting Depth

  func testP1_42_EncoderEnforcesMaxNestingDepthWithoutStackOverflow() async throws {
    assertCrashProbeExitsCleanly("encoder-deep-recursion")

    try await withAuditTimeout(seconds: 5.0, description: "P1-42 direct encoder nesting depth") {
      let db = Self.makeMemoryFirestore()
      try await db.disableNetwork()
      let docRef = db.collection("items").document("deep")

      let shallow = Pass2DeepNode.makeChain(depth: 10)
      defer { Pass2DeepNode.unlink(shallow) }
      XCTAssertNoThrow(try docRef.setData(from: shallow))

      let deep120 = Pass2DeepNode.makeChain(depth: 120)
      defer { Pass2DeepNode.unlink(deep120) }
      do {
        try docRef.setData(from: deep120)
        XCTFail(
          "Expected 120-level nested Encodable to throw EncodingError in setData(from:) (P1-42)"
        )
      } catch is EncodingError {
        // Expected.
      } catch {
        XCTFail("Expected EncodingError for 120-level nested Encodable, got \(error) (P1-42)")
      }

      do {
        _ = try Firestore.Encoder().encode(deep120)
        XCTFail(
          "Expected 120-level nested Encodable to throw EncodingError in encode(_:) (P1-42)"
        )
      } catch is EncodingError {
        // Expected.
      } catch {
        XCTFail("Expected EncodingError in Encoder.encode(_:), got \(error) (P1-42)")
      }
      try await db.terminate()
    }
  }

  // MARK: - P1-43 (CU-04): FirestoreEncoder.encodeDate(.timestamp) Microsecond Truncation

  func testP1_43_EncoderDateTimestampTruncatesToMicroseconds() async throws {
    try await withAuditTimeout(seconds: 5.0, description: "P1-43 Date microsecond truncation") {
      struct DateModel: Codable {
        let createdAt: Date
      }

      let date = Date(timeIntervalSince1970: 1_000_000.000_001_5)
      let rawTS = FirebaseFirestore.Timestamp(date: date)
      XCTAssertNotEqual(
        rawTS.nanoseconds % 1000,
        0,
        "Test input Date must have non-multiple-of-1000 nanoseconds"
      )
      let expectedNanos = (rawTS.nanoseconds / 1000) * 1000

      let db = Self.makeMemoryFirestore()
      try await db.disableNetwork()

      // Direct encodeToParsedData check
      let parsed = try Firestore.Encoder().encodeToParsedData(
        DateModel(createdAt: date),
        databaseID: db.databaseID,
        allowDelete: false,
        collectMask: false
      )
      guard case let .timestamp(encodedTS) = parsed.data.value(
        for: FirestoreCore.FieldPath(["createdAt"])
      ) else {
        XCTFail("Expected .timestamp value for encoded Date")
        try await db.terminate()
        return
      }
      XCTAssertEqual(
        encodedTS.nanoseconds,
        expectedNanos,
        "encodeToParsedData must truncate Date (.timestamp) to microseconds (P1-43)"
      )

      // End-to-end parity between setData(from:) and setData(from:mergeFields:)
      let docDirect = db.collection("dates").document("direct")
      let docMerge = db.collection("dates").document("merge")
      try docDirect.setData(from: DateModel(createdAt: date))
      try docMerge.setData(from: DateModel(createdAt: date), mergeFields: ["createdAt"])

      let snapDirect = try await docDirect.getDocument(source: .cache)
      let snapMerge = try await docMerge.getDocument(source: .cache)
      let tsDirect = try XCTUnwrap(snapDirect.data()?["createdAt"] as? FirebaseFirestore.Timestamp)
      let tsMerge = try XCTUnwrap(snapMerge.data()?["createdAt"] as? FirebaseFirestore.Timestamp)

      XCTAssertEqual(tsDirect.nanoseconds % 1000, 0)
      XCTAssertEqual(
        tsDirect,
        tsMerge,
        "setData(from:) and setData(from:mergeFields:) must store identical microsecond "
          + "Timestamps (P1-43)"
      )
      try await db.terminate()
    }
  }

  // MARK: - P1-44 (CU-05): NSDictionary Preserves NFC and NFD Sibling Keys

  func testP1_44_NSDictionaryPreservesNFCAndNFDSiblingKeys() throws {
    let nfc = "caf\u{00E9}"
    let nfd = "cafe\u{0301}"
    let nsDict = NSMutableDictionary()
    nsDict.setObject(NSNumber(value: 1), forKey: nfc as NSString)
    nsDict.setObject(NSNumber(value: 2), forKey: nfd as NSString)
    XCTAssertEqual(nsDict.count, 2)

    let dbID = DatabaseID(projectID: "pass2-project")

    // 1. UserDataConverter.parseSetData with nested NSDictionary
    let parsed = try UserDataConverter.parseSetData(["nested": nsDict], databaseID: dbID)
    guard case let .map(nestedMap) = parsed.data.value(for: FirestoreCore.FieldPath(["nested"]))
    else {
      XCTFail("Expected .map for nested NSDictionary")
      return
    }
    XCTAssertEqual(
      nestedMap.count,
      2,
      "UserDataConverter.parseSetData must preserve both NFC and NFD keys in NSDictionary (P1-44)"
    )
    XCTAssertEqual(nestedMap[RawUTF8Key(nfc)], .integer(1))
    XCTAssertEqual(nestedMap[RawUTF8Key(nfd)], .integer(2))

    // 2. UserDataConverter.parseValueForDecoding with NSDictionary
    var refs: UserDataConverter.PassthroughReferenceMap = [:]
    let decodedVal = try UserDataConverter.parseValueForDecoding(
      nsDict,
      databaseID: dbID,
      passthroughRefs: &refs
    )
    guard case let .map(decodedMap) = decodedVal else {
      XCTFail("Expected .map from parseValueForDecoding")
      return
    }
    XCTAssertEqual(
      decodedMap.count,
      2,
      "parseValueForDecoding must preserve both NFC and NFD keys in NSDictionary (P1-44)"
    )
    XCTAssertEqual(decodedMap[RawUTF8Key(nfc)], .integer(1))
    XCTAssertEqual(decodedMap[RawUTF8Key(nfd)], .integer(2))
  }

  // MARK: - P1-45 (CU-06): No Orphaned Transforms or Delete Masks on Collision / Caught Error

  func testP1_45_EncoderNoOrphanedTransformsOnCollisionOrCaughtError() throws {
    let dbID = DatabaseID(projectID: "pass2-project")

    // (a) .convertToSnakeCase collision: updatedAt (@ServerTimestamp nil) overwritten by updated_at
    struct SnakeCollisionModel: Encodable {
      @ServerTimestamp var updatedAt: Date?
      let updated_at: Date
    }
    let explicitDate = Date(timeIntervalSince1970: 1_700_000_000)
    let snakeEncoder = Firestore.Encoder()
    snakeEncoder.keyEncodingStrategy = .convertToSnakeCase
    let parsedCollision = try snakeEncoder.encodeToParsedData(
      SnakeCollisionModel(updatedAt: nil, updated_at: explicitDate),
      databaseID: dbID,
      allowDelete: false,
      collectMask: false
    )
    XCTAssertTrue(
      parsedCollision.transforms.isEmpty,
      "Overwritten @ServerTimestamp under .convertToSnakeCase must not leave an orphaned "
        + "transform (P1-45)"
    )
    XCTAssertEqual(
      parsedCollision.data.value(for: FirestoreCore.FieldPath(["updated_at"])),
      .timestamp(FirestoreCore.Timestamp(seconds: 1_700_000_000, nanoseconds: 0))
    )

    // (b) Custom encode(to:) catching a failing child that encoded @ServerTimestamp
    struct FailingChild: Encodable {
      @ServerTimestamp var stamped: Date?
      enum CodingKeys: String, CodingKey { case stamped }
      func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(_stamped, forKey: .stamped)
        throw NSError(domain: "Pass2EncodeFail", code: 7)
      }
    }
    struct CatchingParent: Encodable {
      enum CodingKeys: String, CodingKey { case sub, ok }
      func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        _ = try? c.encode(FailingChild(stamped: nil), forKey: .sub)
        try c.encode("recovered", forKey: .sub)
        try c.encode(true, forKey: .ok)
      }
    }
    let parsedCaught = try Firestore.Encoder().encodeToParsedData(
      CatchingParent(),
      databaseID: dbID,
      allowDelete: true,
      collectMask: true
    )
    XCTAssertTrue(
      parsedCaught.transforms.isEmpty,
      "Caught failing child encode must not leak @ServerTimestamp transform (P1-45)"
    )
    XCTAssertEqual(
      parsedCaught.data.value(for: FirestoreCore.FieldPath(["sub"])),
      .string("recovered")
    )

    // (c) Custom encode(to:) overwriting FieldValue.increment(1) with literal 42
    struct OverwriteSentinelModel: Encodable {
      enum CodingKeys: String, CodingKey { case count }
      func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(FieldValue.increment(Int64(1)), forKey: .count)
        try c.encode(42, forKey: .count)
      }
    }
    let parsedOverwrite = try Firestore.Encoder().encodeToParsedData(
      OverwriteSentinelModel(),
      databaseID: dbID,
      allowDelete: true,
      collectMask: true
    )
    XCTAssertTrue(
      parsedOverwrite.transforms.isEmpty,
      "Overwriting FieldValue.increment with a concrete value must drop the transform (P1-45)"
    )
    XCTAssertEqual(
      parsedOverwrite.data.value(for: FirestoreCore.FieldPath(["count"])),
      .integer(42)
    )
  }

  // MARK: - P1-46 (CU-07): Non-Sentinel Nested Maps, Array Elements & Empty superEncoder

  func testP1_46_EncoderPreservesNonSentinelNestedMapsArrayElementsAndEmptySuper() throws {
    let dbID = DatabaseID(projectID: "pass2-project")

    // (a1) Array of structs where element 0's nested map has only an empty/failed child must NOT
    // drop element 0 from the array.
    struct AlwaysThrows: Encodable {
      func encode(to encoder: any Encoder) throws {
        throw NSError(domain: "Pass2EmptyChild", code: 1)
      }
    }
    struct ElementWithEmptyChild: Encodable {
      let label: String?
      enum CodingKeys: String, CodingKey { case label, failed }
      func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if let label {
          try c.encode(label, forKey: .label)
        } else {
          _ = try? c.encode(AlwaysThrows(), forKey: .failed)
        }
      }
    }
    struct ArrayHolder: Encodable {
      let items: [ElementWithEmptyChild]
    }
    let parsedArr = try Firestore.Encoder().encodeToParsedData(
      ArrayHolder(items: [ElementWithEmptyChild(label: nil), ElementWithEmptyChild(label: "kept")]),
      databaseID: dbID,
      allowDelete: false,
      collectMask: false
    )
    guard case let .array(elems) = parsedArr.data.value(for: FirestoreCore.FieldPath(["items"]))
    else {
      XCTFail("Expected array for items")
      return
    }
    XCTAssertEqual(
      elems.count,
      2,
      "Array element whose nested entries evaluated to empty must not be dropped (P1-46)"
    )
    XCTAssertEqual(elems.first, .map([:]))
    XCTAssertEqual(elems.last, .map([RawUTF8Key("label"): .string("kept")]))

    // (a2) Non-array nested map with a DocumentID-only child via singleValueContainer must NOT be
    // dropped (unlike FieldValue sentinel-only maps under merge).
    struct SingleValueDocIDBox: Encodable {
      func encode(to encoder: any Encoder) throws {
        var svc = encoder.singleValueContainer()
        try svc.encode(DocumentID<String>(wrappedValue: nil))
      }
    }
    struct NestedDocIDMap: Encodable {
      let idWrapper: SingleValueDocIDBox
    }
    struct DocWithNestedDocIDMap: Encodable {
      let nested: NestedDocIDMap
      let title: String
    }
    let parsedNested = try Firestore.Encoder().encodeToParsedData(
      DocWithNestedDocIDMap(nested: NestedDocIDMap(idWrapper: SingleValueDocIDBox()), title: "ok"),
      databaseID: dbID,
      allowDelete: false,
      collectMask: false
    )
    XCTAssertEqual(
      parsedNested.data.value(for: FirestoreCore.FieldPath(["nested"])),
      .map([:]),
      "Nested map with only an omitted DocumentID wrapper must encode as [:] (P1-46)"
    )

    // (b) Subclass calling super.encode(to: container.superEncoder()) on an empty base class must
    // emit `"super": [:]` instead of dropping `"super"`.
    class EmptyBase: Encodable {
      func encode(to encoder: any Encoder) throws {}
    }
    final class ChildWithEmptyBase: EmptyBase {
      let name = "child"
      enum CodingKeys: String, CodingKey { case name }
      override func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try super.encode(to: c.superEncoder())
      }
    }
    let parsedSuper = try Firestore.Encoder().encodeToParsedData(
      ChildWithEmptyBase(),
      databaseID: dbID,
      allowDelete: false,
      collectMask: false
    )
    XCTAssertEqual(
      parsedSuper.data.value(for: FirestoreCore.FieldPath(["super"])),
      .map([:]),
      "Empty superEncoder() must emit \"super\": [:] in encodeToParsedData (P1-46)"
    )
    let encodedSuperAny = try Firestore.Encoder().encode(ChildWithEmptyBase())
    let superDict = encodedSuperAny["super"] as? [String: Any]
    XCTAssertNotNil(
      superDict,
      "Empty superEncoder() must emit \"super\": [:] in Encoder.encode(_:) (P1-46)"
    )
    XCTAssertTrue(superDict?.isEmpty == true)
  }

  // MARK: - P1-47 (CU-08): Combining Marks After Punctuation Trigger Validation

  func testP1_47_UserDataConverterCombiningMarksTriggerValidation() throws {
    let dbID = DatabaseID(projectID: "pass2-project")

    // 1. Leading dot followed by combining acute accent: ".\u{0301}"
    XCTAssertThrowsError(
      try UserDataConverter.parseDottedFieldPath(".\u{0301}"),
      "Leading dot with combining mark must be rejected as leading '.' (P1-47)"
    )

    // 2. Consecutive dots followed by combining mark: "a..\u{0301}b"
    XCTAssertThrowsError(
      try UserDataConverter.parseDottedFieldPath("a..\u{0301}b"),
      "Consecutive dots with combining mark must be rejected as '..' (P1-47)"
    )

    // 3. Single dot followed by combining mark: "a.\u{0301}b" must split at '.'
    let splitPath = try UserDataConverter.parseDottedFieldPath("a.\u{0301}b")
    XCTAssertEqual(
      splitPath.segments,
      ["a", "\u{0301}b"],
      "Dotted field path with combining mark after '.' must split into two segments (P1-47)"
    )

    // 4. Reserved field name with combining mark after leading "__": "__\u{0301}__"
    XCTAssertThrowsError(
      try UserDataConverter.validateFieldName("__\u{0301}__", path: ["__\u{0301}__"]),
      "Reserved field name with combining mark after '__' must be rejected (P1-47)"
    )
    XCTAssertThrowsError(
      try UserDataConverter.parseSetData(["__\u{0301}__": 1], databaseID: dbID),
      "parseSetData must reject reserved field name '__\\u{0301}__' (P1-47)"
    )

    // 5. Document ID with combining mark after '/': "foo/\u{0301}bar"
    XCTAssertThrowsError(
      try UserDataConverter.parseSingleDocumentKeyValue(
        "foo/\u{0301}bar",
        databaseID: dbID,
        collectionPath: ResourcePath(["items"]),
        isCollectionGroup: false
      ),
      "Document ID containing '/' followed by combining mark must be rejected (P1-47)"
    )
  }

  // MARK: - P2-33 (FC-08): terminate() Sets _started & clearPersistence Rejects Started-Lazy

  func testP2_33_TerminateAsyncSetsStartedAndClearPersistenceRejectsStartedLazyInstance()
    async throws {
    try await withAuditTimeout(seconds: 5.0, description: "P2-33 lifecycle state") {
      // 1. terminate() async on fresh instance blocks subsequent settings= and useEmulator
      let db1 = Self.makeMemoryFirestore()
      try await db1.terminate()

      let customSettings = FirestoreSettings()
      customSettings.host = "other.example.com"
      let excSettings1 = catchObjCException { db1.settings = customSettings }
      XCTAssertEqual(
        excSettings1?.domain,
        "FIRIllegalStateException",
        "Setting db.settings after terminate() async must raise FIRIllegalStateException (P2-33)"
      )
      let excEmu1 = catchObjCException { db1.useEmulator(withHost: "127.0.0.1", port: 8080) }
      XCTAssertEqual(
        excEmu1?.domain,
        "FIRIllegalStateException",
        "Calling useEmulator after terminate() async must raise FIRIllegalStateException (P2-33)"
      )

      // 2. detachAndTerminateForAppDeletion() on fresh instance also blocks settings= / useEmulator
      let db2 = Self.makeMemoryFirestore()
      db2.detachAndTerminateForAppDeletion()
      let excSettings2 = catchObjCException { db2.settings = customSettings }
      XCTAssertEqual(excSettings2?.domain, "FIRIllegalStateException")
      let excEmu2 = catchObjCException { db2.useEmulator(withHost: "127.0.0.1", port: 8080) }
      XCTAssertEqual(excEmu2?.domain, "FIRIllegalStateException")

      // 3. Started-but-lazy instance (collection() called, _engine == nil) rejects clearPersistence
      let dir = try Self.makeTempDir(prefix: "p2-33-lazy")
      defer { try? FileManager.default.removeItem(at: dir) }
      let db3 = Self.makeSQLiteFirestore(directory: dir)
      _ = db3.collection("c")
      do {
        try await db3.clearPersistence()
        XCTFail(
          "clearPersistence() must fail with failedPrecondition after collection() started "
            + "Firestore (P2-33)"
        )
      } catch {
        Self.assertFailedPreconditionNSError(error, label: "clearPersistence() after collection()")
      }
      // After terminate(), clearPersistence() succeeds.
      try await db3.terminate()
      try await db3.clearPersistence()
    }
  }

  // MARK: - P2-34 (FC-09): Reassigning Equal Settings After Start Succeeds

  func testP2_34_ReassigningEqualSettingsAfterStartSucceeds() async throws {
    try await withAuditTimeout(seconds: 5.0, description: "P2-34 equal settings reassignment") {
      let db = Self.makeMemoryFirestore()
      _ = db.collection("items")

      let sameSettings = db.settings
      let excLazy = catchObjCException { db.settings = sameSettings }
      XCTAssertNil(
        excLazy,
        "Reassigning equal settings after lazy start must succeed without exception (P2-34)"
      )

      try await db.disableNetwork()
      let sameSettingsRunning = db.settings
      let excRunning = catchObjCException { db.settings = sameSettingsRunning }
      XCTAssertNil(
        excRunning,
        "Reassigning equal settings while engine is running must succeed without exception (P2-34)"
      )

      let modified = db.settings
      modified.host = "mutated.example.com"
      let excModified = catchObjCException { db.settings = modified }
      XCTAssertEqual(
        excModified?.domain,
        "FIRIllegalStateException",
        "Assigning different settings after start must still raise FIRIllegalStateException"
      )
      try await db.terminate()
    }
  }

  // MARK: - P2-35 (FC-10): LoadBundleTask Observer Removal Cancels Queued Final / Late Callbacks

  func testP2_35_LoadBundleTaskRemoveObserverCancelsQueuedFinalAndLateReplayCallbacks() throws {
    let callbackQueue = DispatchQueue(label: "pass2.p2-35.callback")
    let db = Self.makeMemoryFirestore(dispatchQueue: callbackQueue)

    let queueBlocked = DispatchSemaphore(value: 0)
    let releaseQueue = DispatchSemaphore(value: 0)
    defer { releaseQueue.signal() }

    callbackQueue.async {
      queueBlocked.signal()
      _ = releaseQueue.wait(timeout: .now() + 5.0)
    }
    XCTAssertEqual(queueBlocked.wait(timeout: .now() + 2.0), .success)

    let obs1Fired = Pass2LockedBox(false)
    let obs2Fired = Pass2LockedBox(false)
    let completionFired = Pass2LockedBox(false)
    let late1Fired = Pass2LockedBox(false)
    let late2Fired = Pass2LockedBox(false)

    let task = LoadBundleTask(firestore: db) { _, _ in
      completionFired.set(true)
    }
    let handle1 = task.addObserver { _ in obs1Fired.set(true) }
    _ = task.addObserver { _ in obs2Fired.set(true) }

    let finalProgress = FirebaseFirestore.LoadBundleTaskProgress(
      documentsLoaded: 1,
      totalDocuments: 1,
      bytesLoaded: 32,
      totalBytes: 32,
      state: .success
    )
    // Enqueues final observer and completion callbacks onto the paused callbackQueue.
    task.complete(progress: finalProgress)

    // Remove synchronously before callbackQueue drains.
    task.removeObserverWith(handle: handle1)
    task.removeAllObservers()

    // Register late-replay observers after completion and remove them before callbackQueue drains.
    let lateHandle1 = task.addObserver { _ in late1Fired.set(true) }
    task.removeObserverWith(handle: lateHandle1)
    _ = task.addObserver { _ in late2Fired.set(true) }
    task.removeAllObservers()

    releaseQueue.signal()
    let drained = DispatchSemaphore(value: 0)
    callbackQueue.async { drained.signal() }
    XCTAssertEqual(drained.wait(timeout: .now() + 2.0), .success)

    XCTAssertFalse(
      obs1Fired.get(),
      "removeObserverWith(handle:) after finish() must suppress queued callback (P2-35)"
    )
    XCTAssertFalse(
      obs2Fired.get(),
      "removeAllObservers() after finish() must suppress queued observer callback (P2-35)"
    )
    XCTAssertFalse(
      completionFired.get(),
      "removeAllObservers() after finish() must suppress queued completion callback (P2-35)"
    )
    XCTAssertFalse(
      late1Fired.get(),
      "removeObserverWith(handle:) after late-replay addObserver must suppress callback (P2-35)"
    )
    XCTAssertFalse(
      late2Fired.get(),
      "removeAllObservers() after late-replay addObserver must suppress queued callback (P2-35)"
    )
  }

  // MARK: - P2-36 (FC-11): InputStream Overloads Mark Started & Preserve FIFO Ordering

  func testP2_36_InputStreamOverloadsMarkStartedAndPreserveOperationQueueFIFO() async throws {
    try await withAuditTimeout(seconds: 6.0, description: "P2-36 InputStream FIFO") {
      // 1. setIndexConfiguration(_ stream:completion:) must call markStarted() synchronously.
      let db1 = Self.makeMemoryFirestore()
      let gatedIndex1 = Pass2GatedInputStream(data: Data(#"{"indexes":[]}"#.utf8))
      let done1 = DispatchSemaphore(value: 0)
      defer { gatedIndex1.release() }
      db1.setIndexConfiguration(gatedIndex1) { _ in done1.signal() }

      let newSettings = FirestoreSettings()
      newSettings.host = "too-late.example.com"
      let exc = catchObjCException { db1.settings = newSettings }
      XCTAssertEqual(
        exc?.domain,
        "FIRIllegalStateException",
        "setIndexConfiguration(_ stream:) must call markStarted() synchronously (P2-36)"
      )
      gatedIndex1.release()
      XCTAssertEqual(done1.wait(timeout: .now() + 2.0), .success)
      try await db1.terminate()

      // 2. loadBundle(_ stream:completion:) must preserve FIFO order ahead of getQuery(named:).
      let db2 = Self.makeMemoryFirestore()
      let bundleData = Self.makeNamedQueryBundle(
        projectID: "pass2-project",
        bundleID: "fifo-bundle",
        queryName: "fifo-query"
      )
      let gatedBundle = Pass2GatedInputStream(data: bundleData)
      let bundleDone = DispatchSemaphore(value: 0)
      let queryDone = DispatchSemaphore(value: 0)
      let loadedQuery = Pass2LockedBox<FirebaseFirestore.Query?>(nil)
      defer { gatedBundle.release() }

      db2.loadBundle(gatedBundle) { _, _ in bundleDone.signal() }
      db2.getQuery(named: "fifo-query") { q in
        loadedQuery.set(q)
        queryDone.signal()
      }
      _ = gatedBundle.waitUntilReadStarted(timeoutSeconds: 2.0)
      try await Task.sleep(nanoseconds: 50_000_000)
      gatedBundle.release()

      XCTAssertEqual(bundleDone.wait(timeout: .now() + 2.0), .success)
      XCTAssertEqual(queryDone.wait(timeout: .now() + 2.0), .success)
      XCTAssertNotNil(
        loadedQuery.get(),
        "getQuery(named:) after loadBundle(InputStream) must wait in FIFO order (P2-36)"
      )
      try await db2.terminate()

      // 3. setIndexConfiguration(_ stream:completion:) FIFO order ahead of subsequent JSON call.
      let dir = try Self.makeTempDir(prefix: "p2-36-index-fifo")
      defer { try? FileManager.default.removeItem(at: dir) }
      let db3 = Self.makeSQLiteFirestore(directory: dir)
      let oneIndexJSON =
        #"{"indexes":[{"collectionGroup":"items","#
          + #""fields":[{"fieldPath":"score","order":"ASCENDING"}]}]}"#
      let gatedIndex3 = Pass2GatedInputStream(data: Data(oneIndexJSON.utf8))
      let streamDone = DispatchSemaphore(value: 0)
      let clearDone = DispatchSemaphore(value: 0)
      defer { gatedIndex3.release() }

      // Call #1 (stream): configure 1 index. Call #2 (JSON): clear to 0 indexes.
      db3.setIndexConfiguration(gatedIndex3) { _ in streamDone.signal() }
      db3.setIndexConfiguration(#"{"indexes":[]}"#) { _ in clearDone.signal() }
      _ = gatedIndex3.waitUntilReadStarted(timeoutSeconds: 2.0)
      try await Task.sleep(nanoseconds: 50_000_000)
      gatedIndex3.release()

      XCTAssertEqual(streamDone.wait(timeout: .now() + 2.0), .success)
      XCTAssertEqual(clearDone.wait(timeout: .now() + 2.0), .success)
      await db3.drainPendingOperations()

      let engine3 = try db3.ensureEngine()
      let finalIndexes = try await engine3.pass2FieldIndexes(for: "items")
      XCTAssertTrue(
        finalIndexes.isEmpty,
        "setIndexConfiguration(InputStream) must run BEFORE subsequent JSON clear (P2-36)"
      )
      try await db3.terminate()
    }
  }

  // MARK: - P2-37 (FC-12): AggregateQuery Deduplicates Duplicate Fields on Wire

  private static func parseAggregationAliases(from requestBytes: Data) throws -> [String] {
    var reader = ProtobufReader(requestBytes)
    var aliases: [String] = []
    while let (fn, wt) = try reader.nextTag() {
      if fn == 2 { // structured_aggregation_query
        try reader.expectWireType(wt, .lengthDelimited)
        var saq = try reader.readSubmessage()
        while let (sfn, swt) = try saq.nextTag() {
          if sfn == 3 { // aggregations
            try saq.expectWireType(swt, .lengthDelimited)
            var agg = try saq.readSubmessage()
            var alias = ""
            while let (afn, awt) = try agg.nextTag() {
              if afn == 7 {
                try agg.expectWireType(awt, .lengthDelimited)
                alias = try agg.readString()
              } else {
                try agg.skip(wireType: awt, fieldNumber: afn)
              }
            }
            aliases.append(alias)
          } else {
            try saq.skip(wireType: swt, fieldNumber: sfn)
          }
        }
      } else {
        try reader.skip(wireType: wt, fieldNumber: fn)
      }
    }
    return aliases
  }

  private static func encodeAggregationResponse(aliases: [String], value: Int64) -> Data {
    var w = ProtobufWriter()
    w.writeMessage(fieldNumber: 1) { ar in
      for alias in aliases {
        ar.writeMessage(fieldNumber: 2) { entry in
          entry.writeString(fieldNumber: 1, value: alias)
          entry.writeMessage(fieldNumber: 2) { val in
            val.writeInt64(fieldNumber: 2, value: value, emitDefault: true)
          }
        }
      }
    }
    return w.data
  }

  func testP2_37_AggregateQueryDeduplicatesDuplicateFieldsOnWire() async throws {
    try await withAuditTimeout(seconds: 5.0, description: "P2-37 aggregate deduplication") {
      let sentAliasCounts = Pass2LockedBox<[Int]>([])
      let transport = MockFirestoreTransport(serverStreamHandler: { _, requestBytes, _ in
        let aliases = try Self.parseAggregationAliases(from: requestBytes)
        sentAliasCounts.mutate { $0.append(aliases.count) }
        if aliases.count > 5 {
          return [
            .closed(GRPCStatus(code: .invalidArgument, message: "Maximum 5 aggregations exceeded")),
          ]
        }
        let resp = Self.encodeAggregationResponse(aliases: aliases, value: 7)
        return [.initialHeaders(GRPCMetadata()), .message(resp), .closed(GRPCStatus(code: .ok))]
      })

      let db = Self.makeMemoryFirestore(transport: transport)
      let base = db.collection("items")

      // Case 1: 6 duplicate .count() fields should deduplicate to 1 wire aggregation.
      let sixCounts = Array(repeating: FirebaseFirestore.AggregateField.count(), count: 6)
      let snap1 = try await base.aggregate(sixCounts).getAggregation(source: .server)
      XCTAssertEqual(snap1.count, 7)

      // Case 2: 5 distinct aggregations + 1 duplicate .count() -> 5 wire aggregations (<= 5).
      let mixedWithDup: [FirebaseFirestore.AggregateField] = [
        .count(),
        .sum("a"),
        .sum("b"),
        .average("c"),
        .average("d"),
        .count(),
      ]
      let snap2 = try await base.aggregate(mixedWithDup).getAggregation(source: .server)
      XCTAssertEqual(snap2.count, 7)
      XCTAssertEqual(snap2.get(.sum("a")) as? NSNumber, 7)
      XCTAssertEqual(snap2.get(.average("d")) as? NSNumber, 7)

      let counts = sentAliasCounts.get()
      XCTAssertEqual(
        counts,
        [1, 5],
        "AggregateQuery must deduplicate identical AggregateFields on the wire (P2-37)"
      )
      try await db.terminate()
    }
  }

  // MARK: - P2-39 (FC-14): Escaped Transaction Rejects Post-Commit Writes

  func testP2_39_EscapedTransactionRejectsPostCommitWrites() async throws {
    try await withAuditTimeout(seconds: 5.0, description: "P2-39 escaped Transaction writes") {
      let db = Self.makeMemoryFirestore()
      let docRef = db.collection("items").document("d1")

      // 1. Generic async runTransaction<T>
      let escapedAsync = Pass2LockedBox<Transaction?>(nil)
      let _: Int = try await db.runTransaction { (tx: Transaction) async throws -> Int in
        escapedAsync.set(tx)
        return 1
      }
      let tx1 = try XCTUnwrap(escapedAsync.get())
      XCTAssertEqual(
        catchObjCException { tx1.setData(["a": 1], forDocument: docRef) }?.domain,
        "FIRIllegalStateException",
        "Escaped Transaction.setData must raise FIRIllegalStateException (P2-39)"
      )
      XCTAssertEqual(
        catchObjCException { tx1.updateData(["a": 2], forDocument: docRef) }?.domain,
        "FIRIllegalStateException",
        "Escaped Transaction.updateData must raise FIRIllegalStateException (P2-39)"
      )
      XCTAssertEqual(
        catchObjCException { tx1.deleteDocument(docRef) }?.domain,
        "FIRIllegalStateException",
        "Escaped Transaction.deleteDocument must raise FIRIllegalStateException (P2-39)"
      )

      // 2. Async (Transaction, NSErrorPointer) -> sending Any?
      let escapedObjCAsync = Pass2LockedBox<Transaction?>(nil)
      let _: Any? = try await db.runTransaction { (tx: Transaction, _: NSErrorPointer) -> Any? in
        escapedObjCAsync.set(tx)
        return "ok"
      }
      let tx2 = try XCTUnwrap(escapedObjCAsync.get())
      XCTAssertEqual(
        catchObjCException { tx2.setData(["a": 1], forDocument: docRef) }?.domain,
        "FIRIllegalStateException"
      )

      // 3. Callback runTransaction(_:completion:)
      let escapedCallback = Pass2LockedBox<Transaction?>(nil)
      let cbDone = DispatchSemaphore(value: 0)
      db.runTransaction({ tx, _ in
        escapedCallback.set(tx)
        return "ok"
      }) { _, _ in
        cbDone.signal()
      }
      XCTAssertEqual(cbDone.wait(timeout: .now() + 2.0), .success)
      let tx3 = try XCTUnwrap(escapedCallback.get())
      XCTAssertEqual(
        catchObjCException { tx3.deleteDocument(docRef) }?.domain,
        "FIRIllegalStateException"
      )

      try await db.terminate()
    }
  }

  // MARK: - P2-40 (FC-15): Firestore.enableLogging(_:) Propagates Beyond Write-Only Flag

  func testP2_40_EnableLoggingPropagatesBeyondWriteOnlyFlag() throws {
    let original = Firestore.isLoggingEnabled
    defer { Firestore.enableLogging(original) }

    Firestore.enableLogging(true)
    XCTAssertTrue(Firestore.isLoggingEnabled)
    Firestore.enableLogging(false)
    XCTAssertFalse(Firestore.isLoggingEnabled)

    // EPHEMERAL: `FirestoreCore` has no logger symbol on unmodified `1c15ef63b`, so verify
    // `enableLogging(_:)` is wired into actual logging behavior rather than remaining a
    // write-only static boolean with zero readers across `Sources/`.
    let sourcesRoot = AuditPaths.swiftRewriteRoot.appendingPathComponent("Sources")
    let facadeURL = sourcesRoot.appendingPathComponent("FirebaseFirestore/FirestoreFacade.swift")
    let facadeSource = try String(contentsOf: facadeURL, encoding: .utf8)

    var enableLoggingBodyCallsExternal = false
    if let range = facadeSource.range(of: "public class func enableLogging(_ logging: Bool)") {
      let after = facadeSource[range.upperBound...]
      if let nextDecl = after.range(of: "static var isLoggingEnabled") {
        let body = String(after[..<nextDecl.lowerBound])
        let bodyLines = body.components(separatedBy: .newlines).map {
          $0.trimmingCharacters(in: .whitespaces)
        }
        // Any call other than locking/setting `loggingEnabled` indicates propagation to a logger.
        enableLoggingBodyCallsExternal = bodyLines.contains { line in
          !line.isEmpty
            && line != "{"
            && line != "}"
            && !line.hasPrefix("//")
            && !line.hasPrefix("loggingLock.")
            && !line.hasPrefix("loggingEnabled =")
        }
      }
    }

    var isLoggingEnabledReaderCount = 0
    if let enumerator = FileManager.default.enumerator(
      at: sourcesRoot,
      includingPropertiesForKeys: nil,
      options: [.skipsHiddenFiles]
    ) {
      for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
        let text = try String(contentsOf: fileURL, encoding: .utf8)
        for line in text.components(separatedBy: .newlines) {
          if line.contains("isLoggingEnabled")
            && !line.contains("static var isLoggingEnabled") {
            isLoggingEnabledReaderCount += 1
          }
        }
      }
    }

    XCTAssertTrue(
      enableLoggingBodyCallsExternal || isLoggingEnabledReaderCount > 0,
      "Firestore.enableLogging(_:) must propagate to FirestoreCore/Transport logging rather "
        + "than remaining write-only dead state (P2-40)"
    )
  }

  // MARK: - P2-41 (FR-07): FieldValue.isEqual Reflexivity on NaN & Bool vs Int

  func testP2_41_FieldValueEqualityHandlesNaNReflexivityAndBoolVsInt() {
    let incNaN = FieldValue.increment(Double.nan)
    XCTAssertTrue(
      incNaN.isEqual(incNaN),
      "FieldValue.increment(.nan).isEqual(itself) must be true (P2-41)"
    )
    XCTAssertTrue(incNaN.isEqual(FieldValue.increment(Double.nan)))
    XCTAssertEqual(incNaN.hash, FieldValue.increment(Double.nan).hash)

    let minNaN = FieldValue.minimum(Double.nan)
    XCTAssertTrue(minNaN.isEqual(minNaN))
    let maxNaN = FieldValue.maximum(Double.nan)
    XCTAssertTrue(maxNaN.isEqual(maxNaN))

    XCTAssertFalse(
      FieldValue.arrayUnion([true]).isEqual(FieldValue.arrayUnion([1])),
      "FieldValue.arrayUnion([true]) must not equal FieldValue.arrayUnion([1]) (P2-41)"
    )
    XCTAssertFalse(
      FieldValue.arrayUnion([false]).isEqual(FieldValue.arrayUnion([0])),
      "FieldValue.arrayUnion([false]) must not equal FieldValue.arrayUnion([0]) (P2-41)"
    )
    XCTAssertFalse(
      FieldValue.arrayRemove([true]).isEqual(FieldValue.arrayRemove([1])),
      "FieldValue.arrayRemove([true]) must not equal FieldValue.arrayRemove([1]) (P2-41)"
    )
    XCTAssertFalse(
      FieldValue.arrayUnion([["flag": true]]).isEqual(FieldValue.arrayUnion([["flag": 1]])),
      "Nested Bool vs Int inside arrayUnion maps must not compare equal (P2-41)"
    )
    XCTAssertTrue(FieldValue.arrayUnion([true]).isEqual(FieldValue.arrayUnion([true])))
    XCTAssertTrue(FieldValue.arrayUnion([1]).isEqual(FieldValue.arrayUnion([1])))
  }

  // MARK: - P2-42 (FR-08): Filter.isEqual & hash for Nested Bool vs Int & NaN

  func testP2_42_FilterEqualityHandlesNestedDictBoolVsIntAndNaN() {
    let filterBool = FirebaseFirestore.Filter.whereField("m", isEqualTo: ["flag": true])
    let filterInt = FirebaseFirestore.Filter.whereField("m", isEqualTo: ["flag": 1])
    XCTAssertFalse(
      filterBool.isEqual(filterInt),
      "Filter with nested Bool must not equal Filter with nested Int 1 (P2-42)"
    )
    XCTAssertFalse(filterInt.isEqual(filterBool))

    let deepBool = FirebaseFirestore.Filter.whereField("m", isEqualTo: ["a": ["flag": false]])
    let deepInt = FirebaseFirestore.Filter.whereField("m", isEqualTo: ["a": ["flag": 0]])
    XCTAssertFalse(deepBool.isEqual(deepInt))

    let filterBoolCopy = FirebaseFirestore.Filter.whereField("m", isEqualTo: ["flag": true])
    XCTAssertTrue(filterBool.isEqual(filterBoolCopy))
    XCTAssertEqual(filterBool.hash, filterBoolCopy.hash)

    let nanFilter1 = FirebaseFirestore.Filter.whereField("x", isEqualTo: Double.nan)
    let nanFilter2 = FirebaseFirestore.Filter.whereField("x", isEqualTo: Double.nan)
    XCTAssertTrue(
      nanFilter1.isEqual(nanFilter2),
      "Two Filter.whereField(..., isEqualTo: Double.nan) must compare equal (P2-42)"
    )
    XCTAssertEqual(
      nanFilter1.hash,
      nanFilter2.hash,
      "Equal NaN filters must produce equal hash values (P2-42)"
    )
  }

  // MARK: - P2-43 (FR-09): FirestoreValueSnapshot.copy Preserves Non-NSCopying Keys

  func testP2_43_ValueSnapshotCopyPreservesNonNSCopyingKeysForValidation() {
    let db = Self.makeMemoryFirestore()
    let badDict: [AnyHashable: Any] = [NSObject(): "x"]

    let fv = FieldValue.arrayUnion([badDict])
    XCTAssertThrowsError(
      try UserDataConverter.parseSetData(["tags": fv], databaseID: db.databaseID),
      "FieldValue.arrayUnion([[NSObject(): \"x\"]]) must fail validation instead of [[:]] (P2-43)"
    )

    let badFilter = FirebaseFirestore.Filter.whereField("m", isEqualTo: badDict)
    let filterExc = catchObjCException {
      _ = db.collection("items").whereFilter(badFilter)
    }
    XCTAssertEqual(
      filterExc?.domain,
      "FIRInvalidArgumentException",
      "Filter with non-NSCopying dictionary key must raise FIRInvalidArgumentException (P2-43)"
    )
  }

  // MARK: - P2-44 (FR-10): Concurrent Second Listener remove() Blocks Until Callback Completes

  func testP2_44_ConcurrentSecondListenerRemoveBlocksUntilCallbackCompletes() async throws {
    try await withAuditTimeout(seconds: 5.0, description: "P2-44 concurrent second remove()") {
      let callbackQueue = DispatchQueue(label: "pass2.p2-44.callback")
      let db = Self.makeMemoryFirestore(dispatchQueue: callbackQueue)
      try await db.disableNetwork()

      let docRef = db.collection("items").document("d1")
      docRef.setData(["v": 1], completion: nil)
      await db.drainPendingOperations()

      let enteredCallback = DispatchSemaphore(value: 0)
      let releaseCallback = DispatchSemaphore(value: 0)
      let callbackCompleted = Pass2LockedBox(false)
      defer { releaseCallback.signal() }

      let registration = docRef.addSnapshotListener(
        options: SnapshotListenOptions(includeMetadataChanges: false, source: .cache)
      ) { _, _ in
        enteredCallback.signal()
        _ = releaseCallback.wait(timeout: .now() + 3.0)
        callbackCompleted.set(true)
      }

      XCTAssertEqual(
        enteredCallback.wait(timeout: .now() + 2.0),
        .success,
        "Expected initial cache snapshot callback to enter"
      )

      let regRef = Pass2UncheckedRef(value: registration)
      let firstRemoveDone = DispatchSemaphore(value: 0)
      let secondRemoveDone = DispatchSemaphore(value: 0)
      let secondReturnedEarly = Pass2LockedBox(false)

      DispatchQueue.global(qos: .userInitiated).async {
        regRef.value.remove()
        firstRemoveDone.signal()
      }
      // Give Thread 1 time to flip `removed = true` and block on `callbackLock`.
      try await Task.sleep(nanoseconds: 50_000_000)

      DispatchQueue.global(qos: .userInitiated).async {
        regRef.value.remove()
        if !callbackCompleted.get() {
          secondReturnedEarly.set(true)
        }
        secondRemoveDone.signal()
      }

      let earlyResult = await pass2WaitAsync(secondRemoveDone, timeout: 0.15)
      releaseCallback.signal()
      let firstDone = await pass2WaitAsync(firstRemoveDone, timeout: 2.0)
      XCTAssertEqual(firstDone, .success)
      if earlyResult == .timedOut {
        let secondDone = await pass2WaitAsync(secondRemoveDone, timeout: 2.0)
        XCTAssertEqual(secondDone, .success)
      }

      XCTAssertFalse(
        secondReturnedEarly.get(),
        "Concurrent second remove() must block until the in-flight callback completes (P2-44)"
      )
      try await db.terminate()
    }
  }

  // MARK: - P2-47 (CU-09): UserDataConverter Depth Limit 60 Succeeds, 101 Fails

  func testP2_47_UserDataConverterAllows60LevelMapsAndRejects101Level() throws {
    let dbID = DatabaseID(projectID: "pass2-project")

    func makeNestedMap(levels: Int) -> [String: Any] {
      var dict: [String: Any] = ["leaf": 1]
      for _ in 0 ..< levels {
        dict = ["n": dict]
      }
      return dict
    }

    let valid60 = makeNestedMap(levels: 60)
    XCTAssertNoThrow(
      try UserDataConverter.parseSetData(valid60, databaseID: dbID),
      "60-level nested dictionary must succeed within maxNestingDepth = 100 (P2-47)"
    )

    let invalid101 = makeNestedMap(levels: 101)
    XCTAssertThrowsError(
      try UserDataConverter.parseSetData(invalid101, databaseID: dbID),
      "101-level nested dictionary must fail maxNestingDepth = 100 validation (P2-47)"
    )
  }

  // MARK: - P2-48 (CU-10): Firestore.Decoder Ignores Unused Non-Firestore Fields

  func testP2_48_DecoderIgnoresUnusedNonFirestoreFields() throws {
    struct SmallStruct: Decodable, Equatable {
      let name: String
    }

    let unusedURL = try XCTUnwrap(URL(string: "https://example.com"))
    let input: [String: Any] = [
      "name": "Alice",
      "unused": unusedURL,
      "unusedSentinel": FieldValue.serverTimestamp(),
    ]
    let decoded = try Firestore.Decoder().decode(SmallStruct.self, from: input)
    XCTAssertEqual(
      decoded,
      SmallStruct(name: "Alice"),
      "Firestore.Decoder must ignore unused non-Firestore fields when decoding (P2-48)"
    )

    // Requesting the unsupported field itself must still fail cleanly.
    struct RequestsUnused: Decodable {
      let unusedSentinel: String
    }
    XCTAssertThrowsError(
      try Firestore.Decoder().decode(RequestsUnused.self, from: input),
      "Decoding a requested unsupported field must still throw an error"
    )
  }

  // MARK: - P2-49 (CU-11): Array Transform Elements Allow Reserved __*__ Field Names

  func testP2_49_ArrayTransformElementsAllowReservedFieldNames() throws {
    let dbID = DatabaseID(projectID: "pass2-project")

    let parsedSet = try UserDataConverter.parseSetData(
      ["tags": FieldValue.arrayUnion([["__reserved__": 1]])],
      databaseID: dbID
    )
    XCTAssertEqual(parsedSet.transforms.count, 1)
    XCTAssertEqual(
      parsedSet.transforms.first?.operation,
      .arrayUnion([.map([RawUTF8Key("__reserved__"): .integer(1)])])
    )

    let (_, _, updateTransforms) = try UserDataConverter.parseUpdateData(
      ["tags": FieldValue.arrayRemove([["__reserved__": 2]])],
      databaseID: dbID
    )
    XCTAssertEqual(updateTransforms.count, 1)
    XCTAssertEqual(
      updateTransforms.first?.operation,
      .arrayRemove([.map([RawUTF8Key("__reserved__"): .integer(2)])])
    )

    // Top-level reserved field names must still be rejected.
    XCTAssertThrowsError(
      try UserDataConverter.parseSetData(["__reserved__": 1], databaseID: dbID)
    )
  }

  // MARK: - P2-50 (CU-12): setData(from:mergeFields:) Throws Swift Error & Validates Doc First

  func testP2_50_SetDataFromMergeFieldsThrowsSwiftErrorAndValidatesDocumentFirst() async throws {
    try await withAuditTimeout(seconds: 5.0, description: "P2-50 setData(from:mergeFields:)") {
      struct BadNestedArrayModel: Encodable {
        let a: [[Int]]
      }
      struct EncodingSpyModel: Encodable, Sendable {
        let didEncode: Pass2LockedBox<Bool>
        func encode(to encoder: any Encoder) throws {
          didEncode.set(true)
          throw NSError(domain: "Pass2EncodingSpy", code: 99)
        }
      }

      let db1 = Self.makeMemoryFirestore(projectID: "pass2-db1")
      let db2 = Self.makeMemoryFirestore(projectID: "pass2-db2")
      try await db1.disableNetwork()

      let docRef = db1.collection("items").document("d1")
      let thrownSwiftError = Pass2LockedBox<(any Error)?>(nil)
      let docExc = catchObjCException {
        do {
          try docRef.setData(from: BadNestedArrayModel(a: [[1, 2]]), mergeFields: ["a"])
        } catch {
          thrownSwiftError.set(error)
        }
      }
      XCTAssertNil(
        docExc,
        "docRef.setData(from:mergeFields:) must throw a Swift Error, not NSException (P2-50)"
      )
      XCTAssertNotNil(
        thrownSwiftError.get(),
        "docRef.setData(from:mergeFields:) must throw an Error for nested arrays (P2-50)"
      )

      // WriteBatch must validate document instance BEFORE encoding.
      let wrongDBDoc = db2.collection("items").document("foreign")
      let batch = db1.batch()
      let batchEncoded = Pass2LockedBox(false)
      let batchSwiftErr = Pass2LockedBox<(any Error)?>(nil)
      let batchExc = catchObjCException {
        do {
          try batch.setData(
            from: EncodingSpyModel(didEncode: batchEncoded),
            forDocument: wrongDBDoc,
            mergeFields: ["a"]
          )
        } catch {
          batchSwiftErr.set(error)
        }
      }
      XCTAssertEqual(
        batchExc?.domain,
        "FIRInvalidArgumentException",
        "WriteBatch.setData(from:forDocument:mergeFields:) must validate wrong-DB doc first "
          + "(P2-50)"
      )
      XCTAssertNil(batchSwiftErr.get())
      XCTAssertFalse(
        batchEncoded.get(),
        "WriteBatch must not encode model before validating document instance (P2-50)"
      )

      // Transaction must also validate document instance BEFORE encoding.
      let txEncoded = Pass2LockedBox(false)
      let txExcBox = Pass2LockedBox<NSError?>(nil)
      let _: Int = try await db1.runTransaction { (tx: Transaction) async throws -> Int in
        let exc = catchObjCException {
          _ = try? tx.setData(
            from: EncodingSpyModel(didEncode: txEncoded),
            forDocument: wrongDBDoc,
            mergeFields: ["a"]
          )
        }
        txExcBox.set(exc)
        return 1
      }
      XCTAssertEqual(
        txExcBox.get()?.domain,
        "FIRInvalidArgumentException",
        "Transaction.setData(from:forDocument:mergeFields:) must validate wrong-DB doc first "
          + "(P2-50)"
      )
      XCTAssertFalse(txEncoded.get())

      try await db1.terminate()
      try await db2.terminate()
    }
  }

  // MARK: - P2-51 (CU-13): Codable Error-Type & Edge-Case Parity Gaps

  func testP2_51_CodableEdgeCaseErrorTypesAndDocumentIDValidation() throws {
    let dbID = DatabaseID(projectID: "pass2-project")

    // (a) Invalid Base64 string under .blob must throw DecodingError.typeMismatch.
    struct BlobHolder: Decodable {
      let raw: Data
    }
    do {
      _ = try Firestore.Decoder().decode(BlobHolder.self, from: ["raw": "!!!not-base64!!!"])
      XCTFail("Expected invalid Base64 under .blob to throw DecodingError.typeMismatch")
    } catch let DecodingError.typeMismatch(expectedType, _) {
      XCTAssertTrue(expectedType == Data.self)
    } catch {
      XCTFail("Expected DecodingError.typeMismatch under .blob, got \(error) (P2-51)")
    }

    // (b) Unkeyed container isAtEnd must throw valueNotFound with concrete T.self and index path.
    struct OverReadingArray: Decodable {
      enum CodingKeys: String, CodingKey { case items }
      init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var arr = try c.nestedUnkeyedContainer(forKey: .items)
        _ = try arr.decode(Int.self)
        _ = try arr.decode(String.self)
      }
    }
    do {
      _ = try Firestore.Decoder().decode(OverReadingArray.self, from: ["items": [1]])
      XCTFail("Expected valueNotFound past end of unkeyed container")
    } catch let DecodingError.valueNotFound(expectedType, context) {
      XCTAssertTrue(
        expectedType == String.self,
        "Expected concrete requested type String.self, got \(expectedType) (P2-51)"
      )
      let pathStrings = context.codingPath.map(\.stringValue)
      XCTAssertEqual(
        pathStrings,
        ["items", "1"],
        "Expected codingPath to include index 1, got \(pathStrings) (P2-51)"
      )
      XCTAssertEqual(context.codingPath.last?.intValue, 1)
    } catch {
      XCTFail("Expected DecodingError.valueNotFound, got \(error) (P2-51)")
    }

    // (c) Encoding [DocumentID<String>] inside an array must throw encodingIsNotSupported.
    struct ArrayOfDocumentIDs: Encodable {
      let ids: [DocumentID<String>]
    }
    do {
      _ = try Firestore.Encoder().encodeToParsedData(
        ArrayOfDocumentIDs(ids: [DocumentID(wrappedValue: nil)]),
        databaseID: dbID,
        allowDelete: false,
        collectMask: false
      )
      XCTFail(
        "Expected [DocumentID<String>] in array to throw encodingIsNotSupported (P2-51)"
      )
    } catch FirestoreEncodingError.encodingIsNotSupported {
      // Expected.
    } catch {
      XCTFail("Expected FirestoreEncodingError.encodingIsNotSupported, got \(error) (P2-51)")
    }

    // (d) [String: DocumentID<String>] with key "__id__" skips DocumentID before key validation.
    struct DictWithReservedDocID: Encodable {
      let map: [String: DocumentID<String>]
    }
    let parsedDict = try Firestore.Encoder().encodeToParsedData(
      DictWithReservedDocID(map: ["__id__": DocumentID(wrappedValue: nil)]),
      databaseID: dbID,
      allowDelete: false,
      collectMask: false
    )
    XCTAssertEqual(
      parsedDict.data.value(for: FirestoreCore.FieldPath(["map"])),
      .map([:]),
      "[String: DocumentID<String>] must skip DocumentID before reserved-key validation (P2-51)"
    )
  }

  // MARK: - P2-52 (CU-14): Custom objCType == "B" NSNumber & Collection Group Path Diagnostics

  func testP2_52_CustomObjCBoolNSNumberAndCollectionGroupPathErrorDiagnostics() throws {
    let dbID = DatabaseID(projectID: "pass2-project")
    let customTrue = Pass2ObjCBoolNSNumberFactory.make(boolValue: true)
    let customFalse = Pass2ObjCBoolNSNumberFactory.make(boolValue: false)
    XCTAssertNotEqual(CFGetTypeID(customTrue), CFBooleanGetTypeID())
    XCTAssertEqual(String(cString: customTrue.objCType), "B")

    let parsedSet = try UserDataConverter.parseSetData(
      ["t": customTrue, "f": customFalse],
      databaseID: dbID
    )
    XCTAssertEqual(
      parsedSet.data.value(for: FirestoreCore.FieldPath(["t"])),
      .boolean(true),
      "Custom NSNumber with objCType == \"B\" must encode as .boolean(true) (P2-52)"
    )
    XCTAssertEqual(
      parsedSet.data.value(for: FirestoreCore.FieldPath(["f"])),
      .boolean(false),
      "Custom NSNumber with objCType == \"B\" must encode as .boolean(false) (P2-52)"
    )

    var refs: UserDataConverter.PassthroughReferenceMap = [:]
    let decodedTrue = try UserDataConverter.parseValueForDecoding(
      customTrue,
      databaseID: dbID,
      passthroughRefs: &refs
    )
    XCTAssertEqual(decodedTrue, .boolean(true))

    // Invalid collection-group document path must produce a descriptive invalidArgument message.
    do {
      _ = try UserDataConverter.parseSingleDocumentKeyValue(
        "a//b",
        databaseID: dbID,
        collectionPath: ResourcePath([]),
        isCollectionGroup: true
      )
      XCTFail("Expected invalid collection-group document path to throw")
    } catch {
      let nsErr = error as NSError
      XCTAssertEqual(
        nsErr.domain,
        FirestoreErrorDomain,
        "Invalid collection-group doc path must throw FirestoreErrorDomain invalidArgument (P2-52)"
      )
      XCTAssertEqual(nsErr.code, FirestoreErrorCode.invalidArgument.rawValue)
      XCTAssertFalse(
        error.localizedDescription.contains("PathError"),
        "Error must be descriptive rather than PathError error 0: "
          + "\(error.localizedDescription) (P2-52)"
      )
    }

    let db = Self.makeMemoryFirestore()
    let queryExc = catchObjCException {
      _ = db.collectionGroup("items").whereField(
        FirebaseFirestore.FieldPath.documentID(),
        isEqualTo: "a//b"
      )
    }
    XCTAssertEqual(queryExc?.domain, "FIRInvalidArgumentException")
    let reason = (queryExc?.userInfo["ExceptionReason"] as? String) ?? ""
    XCTAssertFalse(reason.isEmpty, "Expected non-empty ExceptionReason")
    XCTAssertFalse(
      reason.contains("PathError"),
      "Collection-group query exception reason must not contain PathError: \(reason) (P2-52)"
    )
  }

  // MARK: - P3-18 (FC-17): Init Validation, getQuery async, Extended SQLite Codes & parseIndexEntry

  func testP3_18_InitValidationExtendedSQLiteCodesAndParseIndexEntry() async throws {
    // 1. Firestore.init(projectID:databaseID:settings:) validation
    XCTAssertEqual(
      catchObjCException { _ = Firestore(projectID: "") }?.domain,
      "FIRInvalidArgumentException",
      "Firestore(projectID: \"\") must raise FIRInvalidArgumentException (P3-18)"
    )
    XCTAssertEqual(
      catchObjCException { _ = Firestore(projectID: "p", databaseID: "") }?.domain,
      "FIRInvalidArgumentException",
      "Firestore(projectID:databaseID: \"\") must raise FIRInvalidArgumentException (P3-18)"
    )
    let mixedSettings = FirestoreSettings()
    mixedSettings.isPersistenceEnabled = false
    mixedSettings.cacheSettings = MemoryCacheSettings()
    XCTAssertEqual(
      catchObjCException { _ = Firestore(projectID: "p", settings: mixedSettings) }?.domain,
      "FIRInvalidArgumentException",
      "Firestore(projectID:settings:) must reject mixed cache settings (P3-18)"
    )
    let noSSLDefaultHost = FirestoreSettings()
    noSSLDefaultHost.isSSLEnabled = false
    XCTAssertEqual(
      catchObjCException { _ = Firestore(projectID: "p", settings: noSSLDefaultHost) }?.domain,
      "FIRIllegalStateException",
      "Firestore(projectID:settings:) must reject sslEnabled == false with default host (P3-18)"
    )

    // 2. getQuery(named:) async raises FIRIllegalStateException on terminated client
    assertCrashProbeExitsCleanly("get-query-terminated")

    // 3. mapSQLiteError masks extended SQLite result codes (`status & 0xFF`)
    let corruptVtab = FirestoreErrorMapper.map(
      SQLiteError.stepFailed(code: 11 | (1 << 8), message: "SQLITE_CORRUPT_VTAB")
    )
    XCTAssertEqual(corruptVtab.domain, FirestoreErrorDomain)
    XCTAssertEqual(
      corruptVtab.code,
      FirestoreErrorCode.dataLoss.rawValue,
      "SQLITE_CORRUPT_VTAB (267) must map to .dataLoss via status & 0xFF (P3-18)"
    )
    let fullExtended = FirestoreErrorMapper.map(
      SQLiteError.openFailed(code: 13 | (1 << 8), message: "SQLITE_FULL_EXT")
    )
    XCTAssertEqual(
      fullExtended.code,
      FirestoreErrorCode.resourceExhausted.rawValue,
      "Extended SQLITE_FULL must map to .resourceExhausted via status & 0xFF (P3-18)"
    )
    let ioErrBase = FirestoreErrorMapper.map(
      SQLiteError.stepFailed(code: 10, message: "SQLITE_IOERR")
    )
    let ioErrRead = FirestoreErrorMapper.map(
      SQLiteError.stepFailed(code: 10 | (1 << 8), message: "SQLITE_IOERR_READ")
    )
    XCTAssertEqual(ioErrRead.domain, FirestoreErrorDomain)
    XCTAssertEqual(ioErrRead.code, ioErrBase.code)

    // 4. parseIndexEntry checks arrayConfig before order and defaults missing mode to .descending
    try await withAuditTimeout(seconds: 5.0, description: "P3-18 parseIndexEntry") {
      let dir = try Self.makeTempDir(prefix: "p3-18-index")
      defer { try? FileManager.default.removeItem(at: dir) }
      let db = Self.makeSQLiteFirestore(directory: dir)
      let json = """
      {
        "indexes": [
          {
            "collectionGroup": "items",
            "fields": [
              {"fieldPath": "tags", "order": "ASCENDING", "arrayConfig": "CONTAINS"},
              {"fieldPath": "createdAt"}
            ]
          }
        ]
      }
      """
      try await db.setIndexConfiguration(json)
      let engine = try db.ensureEngine()
      let indexes = try await engine.pass2FieldIndexes(for: "items")
      XCTAssertEqual(indexes.count, 1)
      let segments = indexes.first?.segments ?? []
      XCTAssertEqual(segments.count, 2)
      XCTAssertEqual(
        segments.first?.kind,
        .contains,
        "parseIndexEntry must check arrayConfig before order (P3-18)"
      )
      XCTAssertEqual(
        segments.last?.kind,
        .descending,
        "parseIndexEntry must default omitted order/arrayConfig to .descending (P3-18)"
      )
      try await db.terminate()
    }
  }

  // MARK: - P3-19 (FC-18): Dead AuthCredentialsProvider / AppCheckTokenProvider Removal

  func testP3_19_DeadAuthCredentialsAndAppCheckProviderRemoved() throws {
    // EPHEMERAL: Dead internal protocol/struct declarations cannot be detected purely behaviorally
    // after deletion; verify directly that the unused stubs are removed from FirebaseInteropShims.
    let shimsURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirebaseFirestore/FirebaseInteropShims.swift")
    let source = try String(contentsOf: shimsURL, encoding: .utf8)

    let deadDecls = [
      "protocol AuthCredentialsProvider",
      "protocol AppCheckTokenProvider",
      "struct EmptyAuthCredentialsProvider",
      "struct EmptyAppCheckTokenProvider",
    ]
    for decl in deadDecls {
      XCTAssertFalse(
        source.contains(decl),
        "Dead declaration `\(decl)` must be removed from FirebaseInteropShims.swift (P3-19)"
      )
    }
  }

  // MARK: - P3-20 (FR-13): DocumentSnapshot Access Level Is public (Not open)

  func testP3_20_DocumentSnapshotIsPublicNotOpen() throws {
    let probeSource = """
    import FirebaseFirestore

    final class ExternalDocumentSnapshotSubclass: DocumentSnapshot {}
    """
    let res = try Self.runSwift6CompileProbe(source: probeSource)
    XCTAssertFalse(res.timedOut, "Swift 6 compile probe timed out")
    XCTAssertNotEqual(
      res.exitCode,
      0,
      "DocumentSnapshot has no public/open init and must be `public` rather than `open` (P3-20)"
    )
    XCTAssertTrue(
      res.stderr.contains("non-open"),
      "Expected non-open inheritance diagnostic from swiftc, got:\n\(res.stderr)"
    )
  }

  // MARK: - P3-21 (FR-14): NSCompoundPredicate Rejects Non-NSPredicate Subpredicates

  func testP3_21_CompoundPredicateRejectsNonPredicateElements() {
    let db = Self.makeMemoryFirestore()
    let badCompound = Pass2BadCompoundPredicate()
    let exc = catchObjCException {
      _ = db.collection("items").filter(using: badCompound)
    }
    XCTAssertEqual(
      exc?.domain,
      "FIRInvalidArgumentException",
      "Query.filter(using:) must raise FIRInvalidArgumentException for non-NSPredicate "
        + "elements in NSCompoundPredicate.subpredicates (P3-21)"
    )
  }

  // MARK: - P3-27 (CU-18): getDocument(as:decoder:completion:) Snapshots Decoder Synchronously

  func testP3_27_GetDocumentCodableSnapshotsDecoderStrategiesSynchronously() async throws {
    try await withAuditTimeout(seconds: 5.0, description: "P3-27 decoder snapshot") {
      struct PersonRecord: Decodable, Equatable, Sendable {
        let firstName: String
        let joinedAt: Date
      }

      let db = Self.makeMemoryFirestore()
      try await db.disableNetwork()
      let docRef = db.collection("people").document("p1")
      let expectedEpoch: Double = 1_700_000_000
      docRef.setData(
        ["first_name": "Alice", "joined_at": expectedEpoch],
        completion: nil
      )
      await db.drainPendingOperations()

      // Pause `operationQueue` so we can mutate `decoder` immediately after calling `getDocument`
      // and before the read completion callback executes.
      let gate = Pass2AsyncGate()
      let gateEntered = DispatchSemaphore(value: 0)
      db.enqueueOperation {
        gateEntered.signal()
        await gate.wait()
      }
      XCTAssertEqual(gateEntered.wait(timeout: .now() + 2.0), .success)

      let decoder = Firestore.Decoder()
      decoder.keyDecodingStrategy = .convertFromSnakeCase
      decoder.dateDecodingStrategy = .secondsSince1970

      let decodedResult = Pass2LockedBox<Result<PersonRecord, Error>?>(nil)
      let doneSem = DispatchSemaphore(value: 0)
      docRef.getDocument(as: PersonRecord.self, decoder: decoder, source: .cache) { result in
        decodedResult.set(result)
        doneSem.signal()
      }

      // Immediately mutate the caller's decoder before the async callback runs.
      decoder.keyDecodingStrategy = .useDefaultKeys
      decoder.dateDecodingStrategy = .iso8601
      gate.open()

      XCTAssertEqual(doneSem.wait(timeout: .now() + 2.0), .success)
      let outcome = try XCTUnwrap(decodedResult.get())
      switch outcome {
      case let .success(person):
        XCTAssertEqual(
          person,
          PersonRecord(
            firstName: "Alice",
            joinedAt: Date(timeIntervalSince1970: expectedEpoch)
          ),
          "getDocument(as:decoder:completion:) must snapshot decoder strategies (P3-27)"
        )
      case let .failure(error):
        XCTFail(
          "Mutating decoder after calling getDocument(as:decoder:completion:) broke "
            + "decoding: \(error) (P3-27)"
        )
      }
      try await db.terminate()
    }
  }

  // MARK: - P3-26 (CU-17): Cross-Database DocumentReference Diagnostic Warning

  // EPHEMERAL: Verifies both UserDataConverter+Values.swift and FirestoreDecoder.swift detect
  // cross-database DocumentReference values and log a diagnostic warning matching shipping
  // FSTUserDataWriter.mm:306-318.
  func testP3_26_CrossDatabaseDocumentReferenceLogsDiagnosticWarning() throws {
    let valuesURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirebaseFirestore/UserDataConverter+Values.swift")
    let decoderURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirebaseFirestore/FirestoreDecoder.swift")
    let valuesSource = try String(contentsOf: valuesURL, encoding: .utf8)
    let decoderSource = try String(contentsOf: decoderURL, encoding: .utf8)

    XCTAssertTrue(
      valuesSource.contains("ref.databaseID != firestore.databaseID")
        || valuesSource.contains("databaseID != firestore.databaseID"),
      "UserDataConverter+Values.swift must check for cross-database DocumentReference mismatch "
        + "and emit a diagnostic warning matching FSTUserDataWriter.mm (P3-26)"
    )
    XCTAssertTrue(
      decoderSource.contains("ref.databaseID != firestore.databaseID")
        || decoderSource.contains("databaseID != firestore.databaseID"),
      "FirestoreDecoder.swift must check for cross-database DocumentReference mismatch and emit "
        + "a diagnostic warning matching FSTUserDataWriter.mm (P3-26)"
    )
  }
}
