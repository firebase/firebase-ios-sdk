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

/// Permanent verification harness for App Store compliance, SwiftPM manifests,
/// Swift and Objective-C public API/ABI compile probes, concurrency safety
/// contracts, and codebase hygiene invariants across `Firestore/SwiftRewrite`.
final class ComplianceContractsAndAPIProbeTests: XCTestCase {
  // MARK: - Subprocess & Path Helpers

  private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func set(_ data: Data) {
      lock.lock()
      storage = data
      lock.unlock()
    }

    func get() -> Data {
      lock.lock()
      defer { lock.unlock() }
      return storage
    }
  }

  private struct CommandResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String
    let timedOut: Bool
  }

  private static let sdkPathLock = NSLock()
  private nonisolated(unsafe) static var cachedMacOSSDKPath: String?

  private func runCommand(_ executablePath: String,
                          arguments: [String],
                          workingDirectory: URL? = nil,
                          timeoutSeconds: Double = 30.0) throws -> CommandResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executablePath)
    process.arguments = arguments
    if let workingDirectory {
      process.currentDirectoryURL = workingDirectory
    }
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
    let stdoutBox = LockedDataBox()
    let stderrBox = LockedDataBox()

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

    let waitOutcome = exitSemaphore.wait(timeout: .now() + timeoutSeconds)
    var timedOut = false
    if waitOutcome == .timedOut {
      timedOut = true
      process.terminate()
      _ = exitSemaphore.wait(timeout: .now() + 1.0)
      if process.isRunning {
        kill(process.processIdentifier, SIGKILL)
      }
    }

    _ = ioGroup.wait(timeout: .now() + 5.0)

    let stdout = String(data: stdoutBox.get(), encoding: .utf8) ?? ""
    let stderr = String(data: stderrBox.get(), encoding: .utf8) ?? ""
    return CommandResult(
      exitCode: timedOut ? -1 : process.terminationStatus,
      stdout: stdout,
      stderr: stderr,
      timedOut: timedOut
    )
  }

  private func macOSSDKPath() throws -> String {
    Self.sdkPathLock.lock()
    if let cached = Self.cachedMacOSSDKPath {
      Self.sdkPathLock.unlock()
      return cached
    }
    Self.sdkPathLock.unlock()

    let res = try runCommand("/usr/bin/xcrun", arguments: ["--show-sdk-path", "--sdk", "macosx"])
    guard !res.timedOut, res.exitCode == 0 else {
      throw NSError(
        domain: "ComplianceProbe",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Unable to resolve macOS SDK path: \(res.stderr)"]
      )
    }
    let path = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    Self.sdkPathLock.lock()
    Self.cachedMacOSSDKPath = path
    Self.sdkPathLock.unlock()
    return path
  }

  private func locateDebugBuildDirectory() -> URL? {
    let root = AuditPaths.swiftRewriteRoot
    let bundleProductsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
    let candidates = [
      bundleProductsDir,
      root.appendingPathComponent(".build/debug"),
      root.appendingPathComponent(".build/arm64-apple-macosx/debug"),
      root.appendingPathComponent(".build/x86_64-apple-macosx/debug"),
    ]
    for dir in candidates {
      let modPath = dir.appendingPathComponent("FirebaseFirestore.swiftmodule").path
      if FileManager.default.fileExists(atPath: modPath) {
        return dir
      }
    }
    return nil
  }

  private func locateOrCreateObjCModuleMaps(near buildDir: URL) throws -> (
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
        .appendingPathComponent("\(modName)-\(UUID().uuidString).modulemap")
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

  private func locateGeneratedSwiftHeader() -> URL? {
    let root = AuditPaths.swiftRewriteRoot
    let bundleProductsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
    let candidates = [
      bundleProductsDir
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent(
          "Intermediates.noindex/GeneratedModuleMaps/FirebaseFirestore-Swift.h"
        ),
      bundleProductsDir.appendingPathComponent(
        "FirebaseFirestore.build/FirebaseFirestore-Swift.h"
      ),
      root.appendingPathComponent(
        ".build/out/Intermediates.noindex/GeneratedModuleMaps/FirebaseFirestore-Swift.h"
      ),
      root.appendingPathComponent(
        ".build/arm64-apple-macosx/debug/FirebaseFirestore.build/FirebaseFirestore-Swift.h"
      ),
      root.appendingPathComponent(
        ".build/x86_64-apple-macosx/debug/FirebaseFirestore.build/FirebaseFirestore-Swift.h"
      ),
      root.appendingPathComponent(
        ".build/debug/FirebaseFirestore.build/FirebaseFirestore-Swift.h"
      ),
    ]
    for url in candidates where FileManager.default.fileExists(atPath: url.path) {
      return url
    }
    let buildDir = root.appendingPathComponent(".build")
    if let enumerator = FileManager.default.enumerator(
      at: buildDir,
      includingPropertiesForKeys: nil,
      options: [.skipsHiddenFiles]
    ) {
      for case let fileURL as URL in enumerator {
        if fileURL.lastPathComponent == "FirebaseFirestore-Swift.h" {
          return fileURL
        }
      }
    }
    return nil
  }

  private func runSwiftProbe(source: String,
                             extraFlags: [String] = [],
                             emitSIL: Bool = false) throws -> CommandResult {
    guard let debugDir = locateDebugBuildDirectory() else {
      throw NSError(
        domain: "ComplianceProbe",
        code: 2,
        userInfo: [
          NSLocalizedDescriptionKey:
            "Missing compiled FirebaseFirestore.swiftmodule under \(AuditPaths.swiftRewriteRoot.path)/.build",
        ]
      )
    }
    let sdk = try macOSSDKPath()
    let fm = FileManager.default
    let sourcesRoot = AuditPaths.swiftRewriteRoot.appendingPathComponent("Sources")
    let sourceDirs =
      (try? fm.contentsOfDirectory(at: sourcesRoot, includingPropertiesForKeys: nil)) ?? []
    let objcIncludeDirs = sourceDirs
      .filter { $0.lastPathComponent.hasPrefix("FirebaseFirestoreObjC") }
      .map { $0.appendingPathComponent("include") }
      .filter { fm.fileExists(atPath: $0.path) }
      .sorted { $0.path < $1.path }
    let moduleMaps = try locateOrCreateObjCModuleMaps(near: debugDir)
    defer {
      for tempURL in moduleMaps.tempURLs {
        try? fm.removeItem(at: tempURL)
      }
    }

    let probeURL = fm.temporaryDirectory
      .appendingPathComponent("firestore-swift-probe-\(UUID().uuidString).swift")
    try source.write(to: probeURL, atomically: true, encoding: .utf8)
    defer { try? fm.removeItem(at: probeURL) }

    var args = ["swiftc"]
    if emitSIL {
      args += ["-emit-sil", "-o", "/dev/null"]
    } else {
      args += ["-typecheck"]
    }
    args += [
      "-swift-version", "6",
      "-sdk", sdk,
      "-I", debugDir.path,
    ]
    for includeDir in objcIncludeDirs {
      args += ["-Xcc", "-I\(includeDir.path)"]
    }
    for mapURL in moduleMaps.urls {
      args += ["-Xcc", "-fmodule-map-file=\(mapURL.path)"]
    }
    args += extraFlags
    args.append(probeURL.path)

    return try runCommand("/usr/bin/xcrun", arguments: args)
  }

  private func allSwiftFiles(under directory: URL) throws -> [URL] {
    guard let enumerator = FileManager.default.enumerator(
      at: directory,
      includingPropertiesForKeys: [.isRegularFileKey],
      options: [.skipsHiddenFiles]
    ) else {
      return []
    }
    var files: [URL] = []
    for case let url as URL in enumerator where url.pathExtension == "swift" {
      files.append(url)
    }
    return files.sorted { $0.path < $1.path }
  }

  private func relativePath(_ url: URL, from base: URL) -> String {
    let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
    if url.path.hasPrefix(prefix) {
      return String(url.path.dropFirst(prefix.count))
    }
    return url.path
  }

  /// Strips `//` line comments, `/* ... */` block comments, and double-quoted string literal
  /// contents from a single source line while tracking multi-line block comment state.
  private func stripCommentsAndStrings(from line: String, inBlockComment: inout Bool) -> String {
    let chars = Array(line)
    var out: [Character] = []
    out.reserveCapacity(chars.count)
    var i = 0
    var inString = false
    while i < chars.count {
      if inBlockComment {
        if i + 1 < chars.count && chars[i] == "*" && chars[i + 1] == "/" {
          inBlockComment = false
          i += 2
        } else {
          i += 1
        }
        continue
      }
      if !inString && i + 1 < chars.count && chars[i] == "/" && chars[i + 1] == "/" {
        break
      }
      if !inString && i + 1 < chars.count && chars[i] == "/" && chars[i + 1] == "*" {
        inBlockComment = true
        i += 2
        continue
      }
      if chars[i] == "\"" {
        var backslashes = 0
        var j = i - 1
        while j >= 0 && chars[j] == "\\" {
          backslashes += 1
          j -= 1
        }
        if backslashes % 2 == 0 {
          inString.toggle()
          out.append("\"")
          i += 1
          continue
        }
      }
      if !inString {
        out.append(chars[i])
      }
      i += 1
    }
    return String(out)
  }

  private func extractBalancedBlock(in text: String,
                                    startingAfter marker: String) -> String? {
    guard let markerRange = text.range(of: marker) else { return nil }
    guard let openBrace = text[markerRange.upperBound...].firstIndex(of: "{") else {
      return nil
    }
    var depth = 0
    var idx = openBrace
    while idx < text.endIndex {
      let ch = text[idx]
      if ch == "{" {
        depth += 1
      } else if ch == "}" {
        depth -= 1
        if depth == 0 {
          return String(text[openBrace ... idx])
        }
      }
      idx = text.index(after: idx)
    }
    return nil
  }

  private func extractTargetBlock(in text: String, targetName: String) -> String? {
    let needle = "name: \"\(targetName)\""
    var searchStart = text.startIndex
    while let nameRange = text.range(of: needle, range: searchStart ..< text.endIndex) {
      if let openParen = text[..<nameRange.lowerBound].lastIndex(of: "(") {
        let prefix = text[..<openParen]
        let isTargetCall =
          prefix.hasSuffix(".target")
            || prefix.hasSuffix(".testTarget")
            || prefix.hasSuffix(".executableTarget")
            || prefix.hasSuffix(".binaryTarget")
        if isTargetCall {
          var depth = 0
          var idx = openParen
          while idx < text.endIndex {
            let ch = text[idx]
            if ch == "(" {
              depth += 1
            } else if ch == ")" {
              depth -= 1
              if depth == 0 {
                return String(text[openParen ... idx])
              }
            }
            idx = text.index(after: idx)
          }
        }
      }
      searchStart = nameRange.upperBound
    }
    return nil
  }

  // MARK: - P0-22: Required-Reason API Privacy Manifest Audit

  func testP0_22_RequiredReasonAPISymbolsDeclaredInPrivacyManifest() throws {
    let root = AuditPaths.swiftRewriteRoot
    let archiveDirs = [
      root.appendingPathComponent(".build/debug"),
      root.appendingPathComponent(".build/arm64-apple-macosx/debug"),
      root.appendingPathComponent(".build/x86_64-apple-macosx/debug"),
    ]
    let targetNames = [
      "FirestoreCore",
      "FirebaseFirestore",
      "FirestoreTransport",
    ]

    var binaries: [URL] = []
    for name in targetNames {
      let candidates = [
        "\(name).o",
        "lib\(name).a",
      ]
      if let found = archiveDirs
        .flatMap({ dir in candidates.map { dir.appendingPathComponent($0) } })
        .first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
        binaries.append(found)
      }
    }
    XCTAssertEqual(
      binaries.count,
      targetNames.count,
      "Expected compiled binaries (.o or lib*.a) for all 3 modules (\(targetNames.joined(separator: ", "))) under \(root.path)/.build"
    )
    guard !binaries.isEmpty else { return }

    let manifestURL = root.appendingPathComponent(
      "Sources/FirebaseFirestore/Resources/PrivacyInfo.xcprivacy"
    )
    let manifestData = try Data(contentsOf: manifestURL)
    let plistObj = try PropertyListSerialization.propertyList(
      from: manifestData,
      options: [],
      format: nil
    )
    let plist = try XCTUnwrap(
      plistObj as? [String: Any],
      "PrivacyInfo.xcprivacy must be a plist dictionary"
    )
    let apiTypes = (plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]]) ?? []

    var declaredCategories: [String: [String]] = [:]
    for entry in apiTypes {
      if let category = entry["NSPrivacyAccessedAPIType"] as? String {
        let reasons = (entry["NSPrivacyAccessedAPITypeReasons"] as? [String]) ?? []
        declaredCategories[category] = reasons
      }
    }

    let nmResult = try runCommand("/usr/bin/nm", arguments: ["-u"] + binaries.map(\.path))
    XCTAssertFalse(nmResult.timedOut, "nm -u timed out")
    XCTAssertEqual(nmResult.exitCode, 0, "nm -u failed: \(nmResult.stderr)")

    let exactSymbolToCategory: [String: String] = [
      "_stat": "NSPrivacyAccessedAPICategoryFileTimestamp",
      "_stat$INODE64": "NSPrivacyAccessedAPICategoryFileTimestamp",
      "_lstat": "NSPrivacyAccessedAPICategoryFileTimestamp",
      "_lstat$INODE64": "NSPrivacyAccessedAPICategoryFileTimestamp",
      "_fstat": "NSPrivacyAccessedAPICategoryFileTimestamp",
      "_fstat$INODE64": "NSPrivacyAccessedAPICategoryFileTimestamp",
      "_fstatat": "NSPrivacyAccessedAPICategoryFileTimestamp",
      "_getattrlist": "NSPrivacyAccessedAPICategoryFileTimestamp",
      "_fgetattrlist": "NSPrivacyAccessedAPICategoryFileTimestamp",
      "_getattrlistbulk": "NSPrivacyAccessedAPICategoryFileTimestamp",
      "_statfs": "NSPrivacyAccessedAPICategoryDiskSpace",
      "_statfs$INODE64": "NSPrivacyAccessedAPICategoryDiskSpace",
      "_fstatfs": "NSPrivacyAccessedAPICategoryDiskSpace",
      "_fstatfs$INODE64": "NSPrivacyAccessedAPICategoryDiskSpace",
      "_statvfs": "NSPrivacyAccessedAPICategoryDiskSpace",
      "_fstatvfs": "NSPrivacyAccessedAPICategoryDiskSpace",
      "_mach_absolute_time": "NSPrivacyAccessedAPICategorySystemBootTime",
      "_mach_continuous_time": "NSPrivacyAccessedAPICategorySystemBootTime",
    ]

    let substringSymbolToCategory: [(String, String)] = [
      ("NSURLContentModificationDateKey", "NSPrivacyAccessedAPICategoryFileTimestamp"),
      ("NSURLCreationDateKey", "NSPrivacyAccessedAPICategoryFileTimestamp"),
      ("NSURLAttributeModificationDateKey", "NSPrivacyAccessedAPICategoryFileTimestamp"),
      ("NSFileCreationDate", "NSPrivacyAccessedAPICategoryFileTimestamp"),
      ("NSFileModificationDate", "NSPrivacyAccessedAPICategoryFileTimestamp"),
      ("NSFileSystemFreeSize", "NSPrivacyAccessedAPICategoryDiskSpace"),
      ("NSFileSystemSize", "NSPrivacyAccessedAPICategoryDiskSpace"),
      ("NSURLVolumeAvailableCapacityKey", "NSPrivacyAccessedAPICategoryDiskSpace"),
      ("NSURLVolumeAvailableCapacityForImportantUsageKey", "NSPrivacyAccessedAPICategoryDiskSpace"),
      (
        "NSURLVolumeAvailableCapacityForOpportunisticUsageKey",
        "NSPrivacyAccessedAPICategoryDiskSpace"
      ),
      ("NSURLVolumeTotalCapacityKey", "NSPrivacyAccessedAPICategoryDiskSpace"),
      ("systemUptime", "NSPrivacyAccessedAPICategorySystemBootTime"),
      ("uptimeNanoseconds", "NSPrivacyAccessedAPICategorySystemBootTime"),
      ("NSUserDefaults", "NSPrivacyAccessedAPICategoryUserDefaults"),
      ("activeInputModes", "NSPrivacyAccessedAPICategoryActiveKeyboards"),
    ]

    var requiredByCategory: [String: Set<String>] = [:]
    for rawLine in nmResult.stdout.components(separatedBy: .newlines) {
      let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty || trimmed.hasSuffix(":") { continue }
      let symbol = trimmed.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? trimmed
      if let cat = exactSymbolToCategory[symbol] {
        requiredByCategory[cat, default: []].insert(symbol)
        continue
      }
      for (needle, cat) in substringSymbolToCategory where symbol.contains(needle) {
        requiredByCategory[cat, default: []].insert(symbol)
      }
    }

    var missingDeclarations: [String] = []
    for (category, symbols) in requiredByCategory.sorted(by: { $0.key < $1.key }) {
      let reasons = declaredCategories[category] ?? []
      if reasons.isEmpty {
        let sortedSymbols = symbols.sorted().joined(separator: ", ")
        missingDeclarations.append("\(category) (referenced symbols: \(sortedSymbols))")
      }
    }

    XCTAssertTrue(
      missingDeclarations.isEmpty,
      "PrivacyInfo.xcprivacy is missing required-reason API declarations for linked symbols (P0-22): \(missingDeclarations.joined(separator: "; "))"
    )
  }

  // MARK: - P0-25: Firestore.app Force-Cast Safety Gate

  func testP0_25_FirestoreAppDoesNotForceCastWeakReference() throws {
    let shimsURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirebaseFirestore/FirebaseInteropShims.swift")
    let content = try String(contentsOf: shimsURL, encoding: .utf8)

    var inBlockComment = false
    var violations: [String] = []
    for (idx, line) in content.components(separatedBy: .newlines).enumerated() {
      let code = stripCommentsAndStrings(from: line, inBlockComment: &inBlockComment)
      if code.contains("as! FirebaseApp") || code.contains("_firebaseApp!") {
        violations
          .append(
            "FirebaseInteropShims.swift:\(idx + 1): \(line.trimmingCharacters(in: .whitespaces))"
          )
      }
    }

    XCTAssertTrue(
      violations.isEmpty,
      "Firestore.app must not force-cast or force-unwrap _firebaseApp (P0-25): \(violations.joined(separator: "; "))"
    )
  }

  // MARK: - P1-43: FIRApp.m swiftComponents Registration Gate

  func testP1_43_FIRAppSwiftComponentsRegistersFSTFirestoreComponent() throws {
    let firAppURL = AuditPaths.firebaseIOSSDKRoot
      .appendingPathComponent("FirebaseCore/Sources/FIRApp.m")
    let content = try String(contentsOf: firAppURL, encoding: .utf8)

    let block = try XCTUnwrap(
      extractBalancedBlock(in: content, startingAfter: "+ (void)registerSwiftComponents"),
      "Could not locate +registerSwiftComponents in FirebaseCore/Sources/FIRApp.m"
    )
    let swiftComponentsBlock = try XCTUnwrap(
      extractBalancedBlock(in: block, startingAfter: "swiftComponents = @"),
      "Could not locate swiftComponents dictionary in +registerSwiftComponents"
    )

    let pattern = #"@"FSTFirestoreComponent"\s*:\s*@"fire-fst""#
    let regex = try NSRegularExpression(pattern: pattern)
    let range = NSRange(
      swiftComponentsBlock.startIndex ..< swiftComponentsBlock.endIndex,
      in: swiftComponentsBlock
    )
    XCTAssertNotNil(
      regex.firstMatch(in: swiftComponentsBlock, range: range),
      "FIRApp.m registerSwiftComponents swiftComponents dictionary must map @\"FSTFirestoreComponent\" to @\"fire-fst\" (P1-43)"
    )
  }

  // MARK: - P1-46: Transaction.getDocument @available(*, noasync) Probe

  func testP1_46_TransactionSyncGetDocumentRejectedInAsyncContext() throws {
    let probe = """
    import FirebaseFirestore

    func probeSyncTransactionGetInsideAsync(
      _ db: Firestore,
      _ ref: DocumentReference
    ) async throws {
      let _: String = try await db.runTransaction { tx in
        let snap = try tx.getDocument(ref)
        return snap.documentID
      }
    }
    """
    let res = try runSwiftProbe(source: probe)
    XCTAssertFalse(res.timedOut, "swiftc -typecheck timed out")
    let combined = res.stdout + "\n" + res.stderr
    XCTAssertNotEqual(
      res.exitCode,
      0,
      "Calling synchronous `try tx.getDocument(ref)` inside an async transaction closure must fail typecheck with a noasync diagnostic (P1-46)"
    )
    let hasNoAsyncDiag =
      combined.localizedCaseInsensitiveContains("unavailable from asynchronous contexts")
        || combined.localizedCaseInsensitiveContains("noasync")
    XCTAssertTrue(
      hasNoAsyncDiag,
      "Expected a noasync diagnostic when calling synchronous Transaction.getDocument inside an async context (P1-46); got: \(combined)"
    )
  }

  // MARK: - P1-51: Swift Public API Compile Probes

  func testP1_51_SwiftProbe_AggregateQueryGetAggregationCallback() throws {
    let probe = """
    import FirebaseFirestore

    func probe(_ aq: AggregateQuery) {
      aq.getAggregation(source: .server) { (_: AggregateQuerySnapshot?, _: (any Error)?) in }
    }
    """
    let res = try runSwiftProbe(source: probe)
    XCTAssertEqual(
      res.exitCode,
      0,
      "AggregateQuery.getAggregation(source:completion:) must compile in Swift (P1-51):\n\(res.stderr)"
    )
  }

  func testP1_51_SwiftProbe_RunTransactionWithOptionsBlockLabel() throws {
    let probe = """
    import FirebaseFirestore

    func probe(_ db: Firestore) {
      db.runTransaction(
        withOptions: TransactionOptions(),
        block: { _, _ in nil },
        completion: { _, _ in }
      )
    }
    """
    let res = try runSwiftProbe(source: probe)
    XCTAssertEqual(
      res.exitCode,
      0,
      "Firestore.runTransaction(withOptions:block:completion:) must accept the `block:` label in Swift (P1-51):\n\(res.stderr)"
    )
  }

  func testP1_51_SwiftProbe_FieldValueVectorFloatOverload() throws {
    let probe = """
    import FirebaseFirestore

    let _: VectorValue = FieldValue.vector([Float(1.0), Float(2.0)])
    """
    let res = try runSwiftProbe(source: probe)
    XCTAssertEqual(
      res.exitCode,
      0,
      "FieldValue.vector(_ array: [Float]) -> VectorValue overload must exist (P1-51):\n\(res.stderr)"
    )
  }

  func testP1_51_SwiftProbe_SnapshotsSequenceConcreteTypes() throws {
    let probe = """
    import FirebaseFirestore

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, visionOS 2.0, *)
    func probe(_ doc: DocumentReference, _ query: Query) {
      let _: DocumentReference.DocumentSnapshotsSequence = doc.snapshots
      let _: DocumentReference.DocumentSnapshotsSequence = doc.snapshots(includeMetadataChanges: true)
      let _: Query.QuerySnapshotsSequence = query.snapshots
      let _: Query.QuerySnapshotsSequence = query.snapshots(includeMetadataChanges: true)
    }
    """
    let res = try runSwiftProbe(source: probe)
    XCTAssertEqual(
      res.exitCode,
      0,
      "DocumentReference.DocumentSnapshotsSequence and Query.QuerySnapshotsSequence must exist and be returned by `.snapshots` (P1-51):\n\(res.stderr)"
    )
  }

  func testP1_51_SwiftProbe_SetIndexConfigurationAsyncOverloads() throws {
    let probe = """
    import FirebaseFirestore
    import Foundation

    func probe(_ db: Firestore) {
      let _: (String) async throws -> Void = db.setIndexConfiguration
      let _: (InputStream) async throws -> Void = db.setIndexConfiguration
    }
    """
    let res = try runSwiftProbe(source: probe)
    XCTAssertEqual(
      res.exitCode,
      0,
      "Firestore.setIndexConfiguration(_ json: String) async throws and (_ stream: InputStream) async throws must exist (P1-51):\n\(res.stderr)"
    )
  }

  func testP1_51_SwiftProbe_SettingsCacheSettingsNonOptional() throws {
    let probe = """
    import FirebaseFirestore

    func probe(_ settings: FirestoreSettings) -> any LocalCacheSettings {
      let c: any LocalCacheSettings = settings.cacheSettings
      return c
    }
    """
    let res = try runSwiftProbe(source: probe)
    XCTAssertEqual(
      res.exitCode,
      0,
      "FirestoreSettings.cacheSettings must be non-optional `any LocalCacheSettings` (P1-51):\n\(res.stderr)"
    )
  }

  func testP1_51_SwiftProbe_EnumRawValuesAreUInt() throws {
    let probe = """
    import FirebaseFirestore

    let _: UInt = FirestoreSource.default.rawValue
    let _: UInt = AggregateSource.server.rawValue
    let _: UInt = ListenSource.default.rawValue
    """
    let res = try runSwiftProbe(source: probe)
    XCTAssertEqual(
      res.exitCode,
      0,
      "FirestoreSource, AggregateSource, and ListenSource must use UInt raw values matching shipping NS_ENUM(NSUInteger, ...) (P1-51):\n\(res.stderr)"
    )
  }

  func testP1_51_SwiftProbe_DocumentChangeTypeIsFrozen() throws {
    let valueTypesURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirebaseFirestore/FirestoreValueTypes.swift")
    let source = try String(contentsOf: valueTypesURL, encoding: .utf8)
    let lines = source.components(separatedBy: .newlines)

    var foundDecl = false
    var hasFrozen = false
    for (idx, line) in lines.enumerated() {
      if line.contains("enum DocumentChangeType") {
        foundDecl = true
        let start = max(0, idx - 3)
        let context = lines[start ... idx].joined(separator: "\n")
        hasFrozen = context.contains("@frozen")
        break
      }
    }
    XCTAssertTrue(
      foundDecl,
      "Could not locate `enum DocumentChangeType` in FirestoreValueTypes.swift"
    )
    XCTAssertTrue(
      hasFrozen,
      "DocumentChangeType must be annotated @frozen to match shipping NS_CLOSED_ENUM (P1-51 / P2-41)"
    )

    let probe = """
    import FirebaseFirestore

    func probe(_ changeType: DocumentChangeType) -> Int {
      switch changeType {
      case .added: return 0
      case .modified: return 1
      case .removed: return 2
      }
    }
    """
    let res = try runSwiftProbe(source: probe, extraFlags: ["-warnings-as-errors"])
    XCTAssertEqual(
      res.exitCode,
      0,
      "Exhaustive switch over DocumentChangeType without @unknown default must compile cleanly under -warnings-as-errors (P1-51):\n\(res.stderr)"
    )
  }

  func testP1_51_SwiftProbe_AsyncRunTransactionUsesSending() throws {
    let probe = """
    import FirebaseFirestore

    func probe(_ db: Firestore) {
      let _: (@escaping (Transaction, NSErrorPointer) -> sending Any?) async throws -> sending Any? = { block in
        try await db.runTransaction(block)
      }
    }
    """
    let res = try runSwiftProbe(source: probe, emitSIL: true)
    XCTAssertEqual(
      res.exitCode,
      0,
      "Async Firestore.runTransaction must transfer non-Sendable results via `sending Any?` (P1-51):\n\(res.stderr)"
    )
  }

  // MARK: - P1-51: Objective-C Header Compile Probe

  func testP1_51_ObjCHeaderSurfaceAndNullabilityCompileProbe() throws {
    let swiftHeader = try XCTUnwrap(
      locateGeneratedSwiftHeader(),
      "Could not locate generated FirebaseFirestore-Swift.h under .build"
    )
    let sdk = try macOSSDKPath()
    let debugDir = try XCTUnwrap(locateDebugBuildDirectory())
    let shimInclude = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirebaseFirestoreObjCShim/include").path
    let moduleMaps = try locateOrCreateObjCModuleMaps(near: debugDir)
    defer {
      for tempURL in moduleMaps.tempURLs {
        try? FileManager.default.removeItem(at: tempURL)
      }
    }

    let objcSource = """
    @import Foundation;
    @import FirebaseFirestoreObjCShim;
    #import "FirebaseFirestore-Swift.h"

    void probeObjCSurface(
        FIRQuerySnapshot * _Nonnull querySnapshot,
        FIRSnapshotMetadata * _Nonnull metadata,
        FIRFirestoreSettings * _Nonnull settings) {
      FIRDocumentSnapshotBlock docBlock = ^(FIRDocumentSnapshot * _Nullable snapshot, NSError * _Nullable error) {
        (void)snapshot;
        (void)error;
      };
      FIRQuerySnapshotBlock queryBlock = ^(FIRQuerySnapshot * _Nullable snapshot, NSError * _Nullable error) {
        (void)snapshot;
        (void)error;
      };
      FIRLoadBundleObserverHandle handle = 0;
      BOOL isEmpty = querySnapshot.empty;
      BOOL fromCache = metadata.fromCache;
      BOOL pendingWrites = metadata.pendingWrites;
      NSString * _Nonnull host = settings.host;
      dispatch_queue_t _Nonnull queue = settings.dispatchQueue;
      (void)docBlock;
      (void)queryBlock;
      (void)handle;
      (void)isEmpty;
      (void)fromCache;
      (void)pendingWrites;
      (void)host;
      (void)queue;
    }
    """
    let probeURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("firestore-objc-probe-\(UUID().uuidString).m")
    try objcSource.write(to: probeURL, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: probeURL) }

    var clangArgs = [
      "clang",
      "-x", "objective-c",
      "-fsyntax-only",
      "-fobjc-arc",
      "-fmodules",
      "-Wnullable-to-nonnull-conversion",
      "-Werror=nullable-to-nonnull-conversion",
      "-isysroot", sdk,
      "-I", shimInclude,
      "-I", swiftHeader.deletingLastPathComponent().path,
    ]
    for mapURL in moduleMaps.urls where mapURL.lastPathComponent.contains("ObjCShim") {
      clangArgs.append("-fmodule-map-file=\(mapURL.path)")
    }
    clangArgs.append(probeURL.path)
    let res = try runCommand("/usr/bin/xcrun", arguments: clangArgs)
    XCTAssertFalse(res.timedOut, "clang -fsyntax-only timed out")
    XCTAssertEqual(
      res.exitCode,
      0,
      "Objective-C header surface probe failed (missing typedefs, property aliases, or nonnull host/dispatchQueue) (P1-51):\n\(res.stderr)"
    )
  }

  // MARK: - P1-57: Codable Not Sendable & FirestoreQueryObservable @MainActor

  func testP1_57_CodableNotSendableAndFirestoreQueryObservableMainActor() throws {
    let encoderProbe = """
    import FirebaseFirestore

    func requireSendable<T: Sendable>(_: T) {}
    func probe() {
      requireSendable(Firestore.Encoder())
    }
    """
    let encoderRes = try runSwiftProbe(source: encoderProbe)
    XCTAssertNotEqual(
      encoderRes.exitCode,
      0,
      "Mutable Firestore.Encoder must not conform to Sendable (P1-57)"
    )

    let decoderProbe = """
    import FirebaseFirestore

    func requireSendable<T: Sendable>(_: T) {}
    func probe() {
      requireSendable(Firestore.Decoder())
    }
    """
    let decoderRes = try runSwiftProbe(source: decoderProbe)
    XCTAssertNotEqual(
      decoderRes.exitCode,
      0,
      "Mutable Firestore.Decoder must not conform to Sendable (P1-57)"
    )

    // FirestoreQueryObservable.swift is gated on `#if canImport(SwiftUI) &&
    // canImport(FirebaseCore)`,
    // which is compiled out in standalone SwiftRewrite builds, so verify `@MainActor` isolation
    // directly on its source declaration.
    let observableURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent(
        "Sources/FirebaseFirestore/PropertyWrapper/FirestoreQueryObservable.swift"
      )
    let observableSource = try String(contentsOf: observableURL, encoding: .utf8)
    let lines = observableSource.components(separatedBy: .newlines)

    var foundClassDecl = false
    var hasMainActorOnClass = false
    for (idx, line) in lines.enumerated() {
      if line.contains("class FirestoreQueryObservable") {
        foundClassDecl = true
        let start = max(0, idx - 3)
        let context = lines[start ... idx].joined(separator: "\n")
        hasMainActorOnClass = context.contains("@MainActor")
        break
      }
    }
    XCTAssertTrue(foundClassDecl, "Could not locate class FirestoreQueryObservable")
    XCTAssertTrue(
      hasMainActorOnClass,
      "FirestoreQueryObservable must be @MainActor-isolated so @Published items and animations only mutate on the main actor (P1-57)"
    )
  }

  // MARK: - P1-59: Zero .unsafeFlags in Root Package.swift

  func testP1_59_RootPackageSwiftHasNoUnsafeFlagsInSwiftFirestoreBranch() throws {
    let rootPackageURL = AuditPaths.firebaseIOSSDKRoot.appendingPathComponent("Package.swift")
    let content = try String(contentsOf: rootPackageURL, encoding: .utf8)

    let firestoreTargetsBody = try XCTUnwrap(
      extractBalancedBlock(in: content, startingAfter: "func firestoreTargets() -> [Target]"),
      "Could not locate func firestoreTargets() in root Package.swift"
    )
    let swiftBranch = try XCTUnwrap(
      extractBalancedBlock(in: firestoreTargetsBody, startingAfter: "if shouldUseSwiftFirestore"),
      "Could not locate `if shouldUseSwiftFirestore` block inside firestoreTargets()"
    )

    XCTAssertFalse(
      swiftBranch.contains(".unsafeFlags("),
      "Root Package.swift must not pass `.unsafeFlags(` inside the shouldUseSwiftFirestore branch (P1-59)"
    )
  }

  // MARK: - P1-60: OverlayHeaders RunScheduledOperationsUntil Must Not Be a No-Op

  func testP1_60_OverlayHeadersRunScheduledOperationsUntilIsNotNoOp() throws {
    let headerURL = AuditPaths.swiftRewriteRoot.appendingPathComponent(
      "Tests/ObjCIntegrationSupport/OverlayHeaders/Firestore/Source/API/FIRFirestore+Internal.h"
    )
    let content = try String(contentsOf: headerURL, encoding: .utf8)

    let emptyStubRegex = try NSRegularExpression(
      pattern: #"RunScheduledOperationsUntil\s*\([^\)]*\)\s*\{\s*\}"#
    )
    let range = NSRange(content.startIndex ..< content.endIndex, in: content)
    XCTAssertNil(
      emptyStubRegex.firstMatch(in: content, range: range),
      "OverlayHeaders FIRFirestore+Internal.h must not stub RunScheduledOperationsUntil as an empty `{}` no-op (P1-60)"
    )
  }

  // MARK: - P1-62: Concurrency & Unsafe* // SAFETY: Contracts

  func testP1_62_ConcurrencyAndUnsafeSafetyContracts() throws {
    let sourcesRoot = AuditPaths.swiftRewriteRoot.appendingPathComponent("Sources")
    let coreRoot = sourcesRoot.appendingPathComponent("FirestoreCore")

    var coreUncheckedSendableViolations: [String] = []
    for fileURL in try allSwiftFiles(under: coreRoot) {
      let content = try String(contentsOf: fileURL, encoding: .utf8)
      var inBlockComment = false
      for (idx, line) in content.components(separatedBy: .newlines).enumerated() {
        let code = stripCommentsAndStrings(from: line, inBlockComment: &inBlockComment)
        if code.contains("@unchecked Sendable") {
          coreUncheckedSendableViolations.append(
            "\(relativePath(fileURL, from: sourcesRoot)):\(idx + 1): \(line.trimmingCharacters(in: .whitespaces))"
          )
        }
      }
    }
    XCTAssertTrue(
      coreUncheckedSendableViolations.isEmpty,
      "FirestoreCore must contain zero `@unchecked Sendable` declarations (P1-62): \(coreUncheckedSendableViolations.joined(separator: "; "))"
    )

    let unsafeRegex = try NSRegularExpression(
      pattern: #"\b(unsafeBitCast|Unsafe(?:Mutable)?(?:Raw)?(?:Buffer)?Pointer)\b|UInt\s*\(\s*bitPattern:"#
    )

    var nonisolatedUnsafeViolations: [String] = []
    var unsafePointerViolations: [String] = []

    for fileURL in try allSwiftFiles(under: sourcesRoot) {
      let content = try String(contentsOf: fileURL, encoding: .utf8)
      let lines = content.components(separatedBy: .newlines)
      var inBlockComment = false
      for (idx, line) in lines.enumerated() {
        let code = stripCommentsAndStrings(from: line, inBlockComment: &inBlockComment)

        if code.contains("nonisolated(unsafe)") {
          let start = max(0, idx - 3)
          let window = lines[start ... idx].joined(separator: "\n")
          if !window.contains("SAFETY:") {
            nonisolatedUnsafeViolations.append(
              "\(relativePath(fileURL, from: sourcesRoot)):\(idx + 1)"
            )
          }
        }

        let range = NSRange(code.startIndex ..< code.endIndex, in: code)
        if unsafeRegex.firstMatch(in: code, range: range) != nil {
          let start = max(0, idx - 4)
          let window = lines[start ... idx].joined(separator: "\n")
          if !window.contains("SAFETY:") {
            unsafePointerViolations.append(
              "\(relativePath(fileURL, from: sourcesRoot)):\(idx + 1)"
            )
          }
        }
      }
    }

    XCTAssertTrue(
      nonisolatedUnsafeViolations.isEmpty,
      "Every `nonisolated(unsafe)` declaration must have a `// SAFETY:` comment within the preceding 3 lines (P1-62): \(nonisolatedUnsafeViolations.joined(separator: ", "))"
    )
    XCTAssertTrue(
      unsafePointerViolations.isEmpty,
      "Every unsafe pointer / bitPattern site must have a `// SAFETY:` comment (P1-62; \(unsafePointerViolations.count) missing, first 10: \(unsafePointerViolations.prefix(10).joined(separator: ", ")))"
    )
  }

  // MARK: - P2-18: BundleReader Public API Hygiene

  func testP2_18_BundleReaderDoesNotExposeNSDictionaryOrAnyInPublicAPI() throws {
    let parseTimestampProbe = """
    import FirestoreCore

    func probe(_ reader: BundleReader) throws {
      _ = try reader.parseTimestamp(nil as Any?)
    }
    """
    let tsRes = try runSwiftProbe(source: parseTimestampProbe)
    XCTAssertNotEqual(
      tsRes.exitCode,
      0,
      "BundleReader.parseTimestamp(_: Any?) must not be exposed in the public Swift API (P2-18)"
    )

    let decodeRESTProbe = """
    import FirestoreCore
    import Foundation

    func probe(_ reader: BundleReader) throws {
      _ = try reader.decodeRESTValue(NSDictionary())
    }
    """
    let restRes = try runSwiftProbe(source: decodeRESTProbe)
    XCTAssertNotEqual(
      restRes.exitCode,
      0,
      "BundleReader.decodeRESTValue(_: NSDictionary) must not be exposed in the public Swift API (P2-18)"
    )
  }

  // MARK: - P2-41: Public API Surface Hygiene & Deprecations

  func testP2_41_PublicAPISurfaceHidesObjCShimsAndMarksDeprecations() throws {
    let leakedBridgeCalls: [(name: String, body: String)] = [
      ("Firestore._objcCollection", "_ = db._objcCollection(\"a\")"),
      ("Firestore._objcDocument", "_ = db._objcDocument(\"a/b\")"),
      ("Firestore._objcCollectionGroup", "_ = db._objcCollectionGroup(\"a\")"),
      ("FirestoreSettings._objcHost", "_ = settings._objcHost"),
      ("FirestoreSettings._objcDispatchQueue", "_ = settings._objcDispatchQueue"),
      ("FieldValue._objcVector", "_ = FieldValue._objcVector([])"),
      ("Blob._objcBlob", "_ = Blob._objcBlob(bytes: Data())"),
    ]

    var stillPublic: [String] = []
    for entry in leakedBridgeCalls {
      let probe = """
      import FirebaseFirestore
      import Foundation

      func probe(_ db: Firestore, _ settings: FirestoreSettings) {
        \(entry.body)
      }
      """
      let res = try runSwiftProbe(source: probe)
      if res.exitCode == 0 {
        stillPublic.append(entry.name)
      }
    }
    XCTAssertTrue(
      stillPublic.isEmpty,
      "Internal `_objc*` bridge methods must not be callable from public Swift (P2-41): \(stillPublic.joined(separator: ", "))"
    )

    let deprecationProbe = """
    import FirebaseFirestore
    import Foundation

    func probeDeprecations(_ db: Firestore, _ settings: FirestoreSettings) {
      settings.isPersistenceEnabled = false
      settings.cacheSizeBytes = 100 * 1024 * 1024
      db.setIndexConfiguration("{}") { _ in }
      db.setIndexConfiguration(InputStream(data: Data())) { _ in }
    }
    """
    let depRes = try runSwiftProbe(source: deprecationProbe)
    let diagnostics = depRes.stdout + "\n" + depRes.stderr
    let diagLines = diagnostics.components(separatedBy: .newlines)

    let expectedDeprecatedLines: [(line: Int, symbol: String)] = [
      (5, "FirestoreSettings.isPersistenceEnabled"),
      (6, "FirestoreSettings.cacheSizeBytes"),
      (7, "Firestore.setIndexConfiguration(_ json:completion:)"),
      (8, "Firestore.setIndexConfiguration(_ stream:completion:)"),
    ]
    var missingDeprecations: [String] = []
    for expected in expectedDeprecatedLines {
      let hasWarning = diagLines.contains { line in
        line.contains(":\(expected.line):") && line.localizedCaseInsensitiveContains("deprecated")
      }
      if !hasWarning {
        missingDeprecations.append(expected.symbol)
      }
    }
    XCTAssertTrue(
      missingDeprecations.isEmpty,
      "Deprecated Firestore APIs must emit `@available(*, deprecated, ...)` warnings in Swift (P2-41): \(missingDeprecations.joined(separator: ", "))"
    )
  }

  // MARK: - P2-42: FirebaseFirestoreTestingSupport FIRQueryFake Compatibility Gate

  func testP2_42_FirebaseFirestoreTestingSupportCompatibleWithSwiftFirestore() throws {
    let rootPackageURL = AuditPaths.firebaseIOSSDKRoot.appendingPathComponent("Package.swift")
    let packageSource = try String(contentsOf: rootPackageURL, encoding: .utf8)

    let queryFakeURL = AuditPaths.firebaseIOSSDKRoot
      .appendingPathComponent("FirebaseTestingSupport/Firestore/Sources/FIRQueryFake.mm")
    let queryFakeSource = try String(contentsOf: queryFakeURL, encoding: .utf8)

    let targetBlock = extractTargetBlock(
      in: packageSource,
      targetName: "FirebaseFirestoreTestingSupport"
    )
    let targetHandlesSwiftMode =
      packageSource.contains("firebaseFirestoreTestingSupportTarget")
        || (targetBlock?.contains("shouldUseSwiftFirestore") == true)

    let compilesShippingObjCHeaders =
      targetBlock?.contains("../../../Firestore/Source/Public/FirebaseFirestore") == true
    let skipsSuperInit = queryFakeSource.contains("return self;")
      && !queryFakeSource.contains("[super init")

    XCTAssertTrue(
      targetHandlesSwiftMode || !(compilesShippingObjCHeaders && skipsSuperInit),
      "FirebaseFirestoreTestingSupport must handle shouldUseSwiftFirestore instead of compiling uninitialized ObjC FIRQueryFake.mm against shipping C++ headers (P2-42)"
    )
  }

  // MARK: - P2-43: Manifest Hygiene Gate

  func testP2_43_ManifestHygieneInRootAndStandalonePackageSwift() throws {
    let rootPackageURL = AuditPaths.firebaseIOSSDKRoot.appendingPathComponent("Package.swift")
    let standalonePackageURL = AuditPaths.swiftRewriteRoot.appendingPathComponent("Package.swift")
    let rootContent = try String(contentsOf: rootPackageURL, encoding: .utf8)
    let standaloneContent = try String(contentsOf: standalonePackageURL, encoding: .utf8)

    // 1. Both manifests must use `.process("Resources/PrivacyInfo.xcprivacy")` rather than
    // `.copy(...)`.
    let rootSwiftBranch = try XCTUnwrap(
      extractBalancedBlock(
        in: XCTUnwrap(extractBalancedBlock(
          in: rootContent,
          startingAfter: "func firestoreTargets() -> [Target]"
        )),
        startingAfter: "if shouldUseSwiftFirestore"
      ),
      "Could not locate shouldUseSwiftFirestore branch in root Package.swift"
    )
    XCTAssertFalse(
      rootSwiftBranch.contains(".copy(\"Resources/PrivacyInfo.xcprivacy\")"),
      "Root Package.swift must not use `.copy` for PrivacyInfo.xcprivacy (P2-43)"
    )
    XCTAssertTrue(
      rootSwiftBranch.contains(".process(\"Resources/PrivacyInfo.xcprivacy\")"),
      "Root Package.swift must use `.process(\"Resources/PrivacyInfo.xcprivacy\")` (P2-43)"
    )
    XCTAssertFalse(
      standaloneContent.contains(".copy(\"Resources/PrivacyInfo.xcprivacy\")"),
      "Standalone Firestore/SwiftRewrite/Package.swift must not use `.copy` for PrivacyInfo.xcprivacy (P2-43)"
    )
    XCTAssertTrue(
      standaloneContent.contains(".process(\"Resources/PrivacyInfo.xcprivacy\")"),
      "Standalone Firestore/SwiftRewrite/Package.swift must use `.process(\"Resources/PrivacyInfo.xcprivacy\")` (P2-43)"
    )

    // 2. Standalone Package.swift must link Network and Security on FirestoreTransport.
    let standaloneTransport = try XCTUnwrap(
      extractTargetBlock(in: standaloneContent, targetName: "FirestoreTransport"),
      "Could not locate FirestoreTransport target in standalone Package.swift"
    )
    XCTAssertTrue(
      standaloneTransport.contains(".linkedFramework(\"Network\")"),
      "Standalone Package.swift FirestoreTransport target must link Network.framework (P2-43)"
    )
    XCTAssertTrue(
      standaloneTransport.contains(".linkedFramework(\"Security\")"),
      "Standalone Package.swift FirestoreTransport target must link Security.framework (P2-43)"
    )

    // 3. Root Package.swift must gate abseilDependency() and grpcDependency() on
    // !shouldUseSwiftFirestore.
    let depsBody = try XCTUnwrap(
      extractBalancedBlock(
        in: rootContent,
        startingAfter: "func packageDependencies() -> [Package.Dependency]"
      ),
      "Could not locate packageDependencies() in root Package.swift"
    )
    XCTAssertTrue(
      depsBody.contains("shouldUseSwiftFirestore"),
      "Root Package.swift packageDependencies() must gate abseilDependency() and grpcDependency() on !shouldUseSwiftFirestore (P2-43)"
    )

    // 4. `Firestore/SwiftRewrite/Example` has been moved out of the repository (Directive 1), so
    // neither the directory nor stale `"SwiftRewrite/Example"` excludes should remain in root
    // Package.swift.
    let exampleDir = AuditPaths.swiftRewriteRoot.appendingPathComponent("Example")
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: exampleDir.path),
      "Firestore/SwiftRewrite/Example should remain removed from the repository"
    )
    XCTAssertFalse(
      rootSwiftBranch.contains("\"SwiftRewrite/Example\""),
      "Root Package.swift must not keep stale \"SwiftRewrite/Example\" excludes after removal"
    )
  }

  // MARK: - P2-45: TypeTest.swift Re-enablement Gate

  func testP2_45_TypeTestSwiftNotExcludedFromShippingIntegrationTests() throws {
    let rootPackageURL = AuditPaths.firebaseIOSSDKRoot.appendingPathComponent("Package.swift")
    let rootContent = try String(contentsOf: rootPackageURL, encoding: .utf8)
    let shippingTarget = try XCTUnwrap(
      extractTargetBlock(
        in: rootContent,
        targetName: "FirebaseSwiftFirestoreShippingIntegrationTests"
      ),
      "Could not locate FirebaseSwiftFirestoreShippingIntegrationTests in root Package.swift"
    )

    let excludeRange = shippingTarget.range(of: "exclude:")
    let sourcesRange = shippingTarget.range(of: "sources:")
    if let excludeRange, let sourcesRange, excludeRange.lowerBound < sourcesRange.lowerBound {
      let excludeSection =
        String(shippingTarget[excludeRange.lowerBound ..< sourcesRange.lowerBound])
      let sourcesSection = String(shippingTarget[sourcesRange.lowerBound...])
      XCTAssertFalse(
        excludeSection.contains("\"Swift/Tests/Integration/TypeTest.swift\""),
        "FirebaseSwiftFirestoreShippingIntegrationTests must not exclude Swift/Tests/Integration/TypeTest.swift (P2-45)"
      )
      XCTAssertTrue(
        sourcesSection.contains("\"Swift/Tests/Integration/TypeTest.swift\""),
        "FirebaseSwiftFirestoreShippingIntegrationTests must include Swift/Tests/Integration/TypeTest.swift in sources (P2-45)"
      )
    } else {
      XCTFail(
        "Could not parse exclude/sources sections of FirebaseSwiftFirestoreShippingIntegrationTests"
      )
    }
  }

  // MARK: - P3-01: .swiftformat Lint Gate

  // TODO: Remove from XCTest once merged into main where repo CI (`scripts/style.sh`) enforces
  // `.swiftformat` across all modified Swift files; skips gracefully if `swiftformat` is absent.
  func testP3_01_SwiftFormatLintPasses() throws {
    let candidatePaths = [
      "/opt/homebrew/bin/swiftformat",
      "/usr/local/bin/swiftformat",
    ]
    var swiftFormatPath = candidatePaths.first { FileManager.default.isExecutableFile(atPath: $0) }
    if swiftFormatPath == nil {
      let whichRes = try runCommand("/usr/bin/which", arguments: ["swiftformat"])
      if whichRes.exitCode == 0 {
        let resolved = whichRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !resolved.isEmpty && FileManager.default.isExecutableFile(atPath: resolved) {
          swiftFormatPath = resolved
        }
      }
    }
    guard let executable = swiftFormatPath else {
      throw XCTSkip("swiftformat is not installed on this machine")
    }

    let configURL = AuditPaths.firebaseIOSSDKRoot.appendingPathComponent(".swiftformat")
    let sourcesURL = AuditPaths.swiftRewriteRoot.appendingPathComponent("Sources")
    let res = try runCommand(
      executable,
      arguments: ["--lint", "--config", configURL.path, sourcesURL.path],
      timeoutSeconds: 60.0
    )
    XCTAssertFalse(res.timedOut, "swiftformat --lint timed out")
    let summaryLines = (res.stderr + "\n" + res.stdout)
      .components(separatedBy: .newlines)
      .filter { !$0.isEmpty }
      .prefix(15)
      .joined(separator: "\n")
    XCTAssertEqual(
      res.exitCode,
      0,
      "swiftformat --lint failed against repo .swiftformat (P3-01):\n\(summaryLines)"
    )
  }

  // MARK: - P3-02: Public DocC Coverage Gate

  func testP3_02_PublicDocCCoverageAtLeast95Percent() throws {
    let facadeRoot = AuditPaths.swiftRewriteRoot.appendingPathComponent("Sources/FirebaseFirestore")
    let declRegex = try NSRegularExpression(
      pattern: #"^\s*(?:(?:@[\w]+(?:\([^\)]*\))?\s+)*)(?:public|open)\s+(?:(?:final|static|class|override|mutating|nonmutating|nonisolated|convenience|required|indirect|weak|unowned)\s+)*(class|struct|enum|protocol|actor|typealias|init|func|var|let|subscript)\b(.*)$"#
    )

    var totalDecls = 0
    var documentedDecls = 0
    var undocumentedSamples: [String] = []

    for fileURL in try allSwiftFiles(under: facadeRoot) {
      let content = try String(contentsOf: fileURL, encoding: .utf8)
      let lines = content.components(separatedBy: .newlines)
      for (idx, line) in lines.enumerated() {
        let nsRange = NSRange(line.startIndex ..< line.endIndex, in: line)
        guard let match = declRegex.firstMatch(in: line, range: nsRange) else { continue }
        guard let restRange = Range(match.range(at: 2), in: line) else { continue }
        let rest = String(line[restRange])
        if rest.contains("_objc") { continue }

        totalDecls += 1
        var hasDoc = false
        var k = idx - 1
        while k >= 0 {
          let prev = lines[k].trimmingCharacters(in: .whitespaces)
          if prev.hasPrefix("///") || prev.hasPrefix("/**") || prev.hasSuffix("*/") {
            hasDoc = true
            break
          }
          if prev.isEmpty {
            break
          }
          if prev.hasPrefix("@")
            || prev.hasPrefix("// SAFETY:")
            || prev.hasPrefix(")")
            || prev.hasPrefix("\"") {
            k -= 1
            continue
          }
          break
        }
        if hasDoc {
          documentedDecls += 1
        } else if undocumentedSamples.count < 15 {
          undocumentedSamples.append(
            "\(relativePath(fileURL, from: facadeRoot)):\(idx + 1): \(line.trimmingCharacters(in: .whitespaces))"
          )
        }
      }
    }

    XCTAssertGreaterThan(
      totalDecls,
      0,
      "Expected public declarations under Sources/FirebaseFirestore"
    )
    let coverage = Double(documentedDecls) / Double(max(1, totalDecls))
    let pctString = String(format: "%.1f%%", coverage * 100.0)
    XCTAssertGreaterThanOrEqual(
      coverage,
      0.95,
      "Public DocC coverage in Sources/FirebaseFirestore is \(pctString) (\(documentedDecls)/\(totalDecls)), below required 95.0% (P3-02). Sample undocumented declarations:\n\(undocumentedSamples.joined(separator: "\n"))"
    )
  }

  // MARK: - P3-03: Phase R2 File <= 800 LOC and Function <= 120 LOC Ceiling Gate

  func testP3_03_FileAndFunctionLineCountCeilings() throws {
    let sourcesRoot = AuditPaths.swiftRewriteRoot.appendingPathComponent("Sources")
    let funcDeclRegex = try NSRegularExpression(
      pattern: #"^\s*(?:(?:public|internal|private|fileprivate|open|static|class|final|override|mutating|nonmutating|nonisolated|convenience|required|@[\w\(\)\.\*\s,:"]+)+\s+)*(?:func\s+([^\s\(\<]+)|init\b|subscript\b)"#
    )

    var oversizedFiles: [String] = []
    var oversizedFunctions: [String] = []

    for fileURL in try allSwiftFiles(under: sourcesRoot) {
      let content = try String(contentsOf: fileURL, encoding: .utf8)
      let lines = content.components(separatedBy: .newlines)
      let rel = relativePath(fileURL, from: sourcesRoot)

      if lines.count > 800 {
        oversizedFiles.append("\(rel) (\(lines.count) LOC > 800)")
      }

      var inBlockComment = false
      let cleanLines = lines
        .map { stripCommentsAndStrings(from: $0, inBlockComment: &inBlockComment) }

      for i in 0 ..< cleanLines.count {
        let clean = cleanLines[i]
        let nsRange = NSRange(clean.startIndex ..< clean.endIndex, in: clean)
        guard funcDeclRegex.firstMatch(in: clean, range: nsRange) != nil else { continue }

        var j = i
        var depth = 0
        var started = false
        while j < cleanLines.count {
          let c = cleanLines[j]
          if !started {
            if c.contains("}") && !c.contains("{") {
              break
            }
            if c.contains("{") {
              started = true
            }
          }
          if started {
            for ch in c {
              if ch == "{" { depth += 1 }
              else if ch == "}" { depth -= 1 }
            }
            if depth <= 0 {
              let length = j - i + 1
              if length > 120 {
                oversizedFunctions.append(
                  "\(rel):\(i + 1)-\(j + 1) (\(length) LOC > 120): \(lines[i].trimmingCharacters(in: .whitespaces))"
                )
              }
              break
            }
          }
          j += 1
        }
      }
    }

    XCTAssertTrue(
      oversizedFiles.isEmpty,
      "Source files exceed the 800 LOC Phase R2 ceiling (P3-03): \(oversizedFiles.joined(separator: "; "))"
    )
    XCTAssertTrue(
      oversizedFunctions.isEmpty,
      "Functions exceed the 120 LOC Phase R2 ceiling (P3-03): \(oversizedFunctions.joined(separator: "; "))"
    )
  }

  // MARK: - P3-04: Force-Unwrap / Force-Cast Hygiene Gate

  func testP3_04_NoUnnecessaryForceCastsOrForceUnwraps() throws {
    let sourcesRoot = AuditPaths.swiftRewriteRoot.appendingPathComponent("Sources")
    let forceCastRegex = try NSRegularExpression(pattern: #"\bas!"#)
    let forceUnwrapRegex = try NSRegularExpression(pattern: #"(?:[A-Za-z0-9_\]\)\?])!(?!=)"#)

    var forceCasts: [String] = []
    var forceUnwraps: [String] = []

    for fileURL in try allSwiftFiles(under: sourcesRoot) {
      let content = try String(contentsOf: fileURL, encoding: .utf8)
      let lines = content.components(separatedBy: .newlines)
      let rel = relativePath(fileURL, from: sourcesRoot)
      var inBlockComment = false

      for (idx, line) in lines.enumerated() {
        let code = stripCommentsAndStrings(from: line, inBlockComment: &inBlockComment)
        let nsRange = NSRange(code.startIndex ..< code.endIndex, in: code)
        if forceCastRegex.firstMatch(in: code, range: nsRange) != nil {
          forceCasts.append("\(rel):\(idx + 1): \(line.trimmingCharacters(in: .whitespaces))")
        } else if forceUnwrapRegex.firstMatch(in: code, range: nsRange) != nil {
          forceUnwraps.append("\(rel):\(idx + 1): \(line.trimmingCharacters(in: .whitespaces))")
        }
      }
    }

    XCTAssertTrue(
      forceCasts.isEmpty,
      "Sources must not contain `as!` force-casts (P3-04; \(forceCasts.count) found):\n\(forceCasts.prefix(15).joined(separator: "\n"))"
    )
    XCTAssertTrue(
      forceUnwraps.isEmpty,
      "Sources must not contain unapproved force-unwraps or IUOs (P3-04; \(forceUnwraps.count) found):\n\(forceUnwraps.prefix(15).joined(separator: "\n"))"
    )
  }

  // MARK: - P3-06: Stale Documentation & Comments Gate

  func testP3_06_NoStaleDocumentationOrComments() throws {
    let root = AuditPaths.swiftRewriteRoot

    let readmeURL = root.appendingPathComponent("README.md")
    let readme = try String(contentsOf: readmeURL, encoding: .utf8)
    XCTAssertFalse(
      readme.contains("watchOS 8+"),
      "Firestore/SwiftRewrite/README.md must not claim unsupported `watchOS 8+` target (P3-06)"
    )

    let workerQueueURL = root.appendingPathComponent("Sources/FirestoreCore/Util/WorkerQueue.swift")
    if FileManager.default.fileExists(atPath: workerQueueURL.path) {
      let workerQueue = try String(contentsOf: workerQueueURL, encoding: .utf8)
      XCTAssertFalse(
        workerQueue.contains("watchOS 8"),
        "WorkerQueue.swift must not claim unsupported `watchOS 8` target (P3-06)"
      )
    }

    let orphanedMarker = "Serial FIFO task chain ensuring callback-based Firestore API initiations"
    let facadeFiles = [
      "Sources/FirebaseFirestore/FirestoreFacade.swift",
      "Sources/FirebaseFirestore/FirestoreFacade+Operations.swift",
    ]
    for rel in facadeFiles {
      let url = root.appendingPathComponent(rel)
      if FileManager.default.fileExists(atPath: url.path) {
        let content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(
          content.contains(orphanedMarker),
          "\(rel) still contains an orphaned SerialTaskQueue doc comment (P3-06)"
        )
      }
    }

    let compressionURL = root.appendingPathComponent(
      "Sources/FirestoreCore/Local/LocalBlobCompression.swift"
    )
    let compression = try String(contentsOf: compressionURL, encoding: .utf8)
    let hasThreshold256 = compression.contains("minCompressBytes = 256")
    let claims512 = compression.contains("raw.count > 512")
    XCTAssertFalse(
      hasThreshold256 && claims512,
      "LocalBlobCompression.swift doc comment claims `raw.count > 512` while `minCompressBytes` is 256 (P3-06)"
    )
  }

  // MARK: - P3-07: Release-Hygiene Hardcoded Literals Gate

  func testP3_07_NoHardcodedPrototypeLiterals() throws {
    let remoteDir = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreCore/Remote")
    var protoClientHits: [String] = []
    for fileURL in try allSwiftFiles(under: remoteDir) {
      let content = try String(contentsOf: fileURL, encoding: .utf8)
      for (idx, line) in content.components(separatedBy: .newlines).enumerated() {
        if line.contains("x-goog-api-client") && line.contains("-proto") {
          protoClientHits.append(
            "\(fileURL.lastPathComponent):\(idx + 1): \(line.trimmingCharacters(in: .whitespaces))"
          )
        }
      }
    }
    XCTAssertTrue(
      protoClientHits.isEmpty,
      "x-goog-api-client header must not hardcode `-proto` prototype version literal (P3-07): \(protoClientHits.joined(separator: "; "))"
    )

    let localStoreURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreCore/Local/LocalStore.swift")
    let localStore = try String(contentsOf: localStoreURL, encoding: .utf8)
    XCTAssertFalse(
      localStore.contains("projectID: \"test-project\""),
      "LocalStore.swift must not default `databaseID` projectID to `\"test-project\"` (P3-07)"
    )
  }

  // MARK: - P3-14: Cross-SDK Provenance Header Gate

  func testP3_14_CrossSDKProvenanceHeadersPresent() throws {
    let sourcesRoot = AuditPaths.swiftRewriteRoot.appendingPathComponent("Sources")
    let requiredDirs = [
      sourcesRoot.appendingPathComponent("FirestoreTransport"),
      sourcesRoot.appendingPathComponent("FirestoreCore"),
    ]

    var missing: [String] = []
    for dir in requiredDirs {
      for fileURL in try allSwiftFiles(under: dir) {
        let content = try String(contentsOf: fileURL, encoding: .utf8)
        let leadingLines = content.components(separatedBy: .newlines).prefix(25)
        let hasProvenance = leadingLines.contains { $0.hasPrefix("// Cross-SDK provenance:") }
        if !hasProvenance {
          missing.append(relativePath(fileURL, from: sourcesRoot))
        }
      }
    }

    XCTAssertTrue(
      missing.isEmpty,
      "Every Swift file in FirestoreTransport and FirestoreCore must begin with a `// Cross-SDK provenance:` header (P3-14). Missing: \(missing.joined(separator: ", "))"
    )
  }
}
