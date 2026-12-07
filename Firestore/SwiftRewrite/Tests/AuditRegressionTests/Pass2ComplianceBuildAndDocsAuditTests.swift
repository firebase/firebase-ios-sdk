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

/// Second-pass audit regression and contract tests covering App Store privacy compliance,
/// CI gates, public ABI boundaries, SwiftPM manifests, test harness fidelity, documentation
/// accuracy, DocC coverage, and codebase style hygiene across `Firestore/SwiftRewrite`.
final class Pass2ComplianceBuildAndDocsAuditTests: XCTestCase {
  // MARK: - Subprocess, Build Product & Source Scanning Helpers

  // SAFETY: Synchronizes `storage` across the two background pipe-reader queues in `runCommand`.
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
  // SAFETY: Accesses to `cachedMacOSSDKPath` are serialized exclusively under `sdkPathLock`.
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

  private func resolveExecutable(named name: String,
                                 extraCandidates: [String] = []) throws -> String? {
    let candidates = extraCandidates + [
      "/opt/homebrew/bin/\(name)",
      "/usr/local/bin/\(name)",
      "/usr/bin/\(name)",
    ]
    if let direct = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
      return direct
    }
    let whichRes = try runCommand("/usr/bin/which", arguments: [name])
    if !whichRes.timedOut, whichRes.exitCode == 0 {
      let resolved = whichRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
      if !resolved.isEmpty, FileManager.default.isExecutableFile(atPath: resolved) {
        return resolved
      }
    }
    return nil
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
        domain: "Pass2ComplianceAudit",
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

  /// Resolves the build products directory dynamically relative to `Bundle(for: Self.self)` first
  /// so Release builds, custom `--scratch-path`, and Xcode `DerivedData` work reliably, falling
  /// back to `.build/debug` layouts if needed.
  private func candidateBuildProductDirectories() -> [URL] {
    let bundleProductsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
    let root = AuditPaths.swiftRewriteRoot
    var dirs = [
      bundleProductsDir,
      root.appendingPathComponent(".build/debug"),
      root.appendingPathComponent(".build/arm64-apple-macosx/debug"),
      root.appendingPathComponent(".build/x86_64-apple-macosx/debug"),
    ]
    var seen: Set<String> = []
    dirs = dirs.filter { seen.insert($0.standardizedFileURL.path).inserted }
    return dirs
  }

  private func resolveBuildProductsDirectory() -> URL? {
    for dir in candidateBuildProductDirectories() {
      let modPath = dir.appendingPathComponent("FirebaseFirestore.swiftmodule").path
      if FileManager.default.fileExists(atPath: modPath) {
        return dir
      }
    }
    return nil
  }

  private func locateObjCModuleMaps(near buildDir: URL) throws -> (urls: [URL], tempURLs: [URL]) {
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

    let includeDir = root.appendingPathComponent("Sources/FirebaseFirestoreObjCShim/include").path
    let tempURL = fm.temporaryDirectory
      .appendingPathComponent("FirebaseFirestoreObjCShim-\(UUID().uuidString).modulemap")
    let contents = [
      "module FirebaseFirestoreObjCShim {",
      "  umbrella \"\(includeDir)\"",
      "  export *",
      "}",
    ].joined(separator: "\n")
    try contents.write(to: tempURL, atomically: true, encoding: .utf8)
    return ([tempURL], [tempURL])
  }

  private func runSwiftProbe(source: String,
                             extraFlags: [String] = []) throws -> CommandResult {
    guard let buildDir = resolveBuildProductsDirectory() else {
      throw NSError(
        domain: "Pass2ComplianceAudit",
        code: 2,
        userInfo: [
          NSLocalizedDescriptionKey:
            "Missing compiled FirebaseFirestore.swiftmodule near test bundle or .build",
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

    let moduleMaps = try locateObjCModuleMaps(near: buildDir)
    defer {
      for tempURL in moduleMaps.tempURLs {
        try? fm.removeItem(at: tempURL)
      }
    }

    let probeURL = fm.temporaryDirectory
      .appendingPathComponent("firestore-pass2-probe-\(UUID().uuidString).swift")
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
    args += extraFlags
    args.append(probeURL.path)

    return try runCommand("/usr/bin/xcrun", arguments: args)
  }

  private func files(under directory: URL,
                     extensions: Set<String>,
                     excludedDirectories: Set<String> = [".build", "Example"]) -> [URL] {
    let fm = FileManager.default
    guard let enumerator = fm.enumerator(
      at: directory,
      includingPropertiesForKeys: [.isDirectoryKey],
      options: [.skipsHiddenFiles]
    ) else {
      return []
    }
    var result: [URL] = []
    for case let url as URL in enumerator {
      if let isDir = try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory,
         isDir,
         excludedDirectories.contains(url.lastPathComponent) {
        enumerator.skipDescendants()
        continue
      }
      if extensions.contains(url.pathExtension) {
        result.append(url)
      }
    }
    return result.sorted { $0.path < $1.path }
  }

  private func relativePath(_ url: URL, from base: URL) -> String {
    let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
    if url.path.hasPrefix(prefix) {
      return String(url.path.dropFirst(prefix.count))
    }
    return url.path
  }

  private func stripCommentsAndStrings(from line: String, inBlockComment: inout Bool) -> String {
    let chars = Array(line)
    var out: [Character] = []
    out.reserveCapacity(chars.count)
    var i = 0
    var inString = false
    while i < chars.count {
      if inBlockComment {
        if i + 1 < chars.count, chars[i] == "*", chars[i + 1] == "/" {
          inBlockComment = false
          i += 2
        } else {
          i += 1
        }
        continue
      }
      if !inString, i + 1 < chars.count, chars[i] == "/", chars[i + 1] == "/" {
        break
      }
      if !inString, i + 1 < chars.count, chars[i] == "/", chars[i + 1] == "*" {
        inBlockComment = true
        i += 2
        continue
      }
      if chars[i] == "\"" {
        var backslashes = 0
        var j = i - 1
        while j >= 0, chars[j] == "\\" {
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

  private func stripCommentsPreservingStrings(from text: String) -> String {
    var inBlock = false
    let lines = text.components(separatedBy: .newlines)
    var output: [String] = []
    output.reserveCapacity(lines.count)
    for line in lines {
      let chars = Array(line)
      var out: [Character] = []
      var i = 0
      var inString = false
      while i < chars.count {
        if inBlock {
          if i + 1 < chars.count, chars[i] == "*", chars[i + 1] == "/" {
            inBlock = false
            i += 2
          } else {
            i += 1
          }
          continue
        }
        if !inString, i + 1 < chars.count, chars[i] == "/", chars[i + 1] == "/" {
          break
        }
        if !inString, i + 1 < chars.count, chars[i] == "/", chars[i + 1] == "*" {
          inBlock = true
          i += 2
          continue
        }
        if chars[i] == "\"" {
          var backslashes = 0
          var j = i - 1
          while j >= 0, chars[j] == "\\" {
            backslashes += 1
            j -= 1
          }
          if backslashes % 2 == 0 {
            inString.toggle()
          }
        }
        out.append(chars[i])
        i += 1
      }
      output.append(String(out))
    }
    return output.joined(separator: "\n")
  }

  private func extractBalancedDelimiter(in text: String,
                                        startingAfter marker: String,
                                        open: Character = "{",
                                        close: Character = "}") -> String? {
    guard let markerRange = text.range(of: marker) else { return nil }
    guard let openIndex = text[markerRange.upperBound...].firstIndex(of: open) else {
      return nil
    }
    var depth = 0
    var idx = openIndex
    while idx < text.endIndex {
      let ch = text[idx]
      if ch == open {
        depth += 1
      } else if ch == close {
        depth -= 1
        if depth == 0 {
          return String(text[openIndex ... idx])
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

  private func hasDocComment(above lineIndex: Int, in lines: [String]) -> Bool {
    var k = lineIndex - 1
    var parenDepth = 0
    while k >= 0 {
      let prev = lines[k].trimmingCharacters(in: .whitespaces)
      if prev.hasPrefix("///") || prev.hasPrefix("/**") || prev.hasSuffix("*/") {
        return true
      }
      if prev.isEmpty {
        return false
      }
      if parenDepth > 0 {
        let closes = prev.filter { $0 == ")" }.count
        let opens = prev.filter { $0 == "(" }.count
        parenDepth += closes - opens
        k -= 1
        continue
      }
      if prev.hasPrefix("@")
        || prev.hasPrefix("#if")
        || prev.hasPrefix("#else")
        || prev.hasPrefix("#endif")
        || (prev.hasPrefix("//") && !prev.hasPrefix("// MARK:")) {
        k -= 1
        continue
      }
      let closes = prev.filter { $0 == ")" }.count
      let opens = prev.filter { $0 == "(" }.count
      if prev.hasSuffix(")"), closes > opens {
        parenDepth += closes - opens
        k -= 1
        continue
      }
      return false
    }
    return false
  }

  private func isSwiftObsoleted(at lineIndex: Int, in lines: [String]) -> Bool {
    let start = max(0, lineIndex - 6)
    for k in start ... lineIndex {
      if lines[k].contains("obsoleted: 1.0") {
        return true
      }
    }
    return false
  }

  private func hostMacOS14TargetTriple() -> String {
    #if arch(arm64)
      return "arm64-apple-macosx14.0"
    #else
      return "x86_64-apple-macosx14.0"
    #endif
  }

  // MARK: - P0-13 (TB-01 / SQ-11): Required-Reason API Privacy Manifest & Products Contract

  func testP0_13_CompiledArchivesHaveZeroUndeclaredRequiredReasonAPISymbols() throws {
    let searchDirs = candidateBuildProductDirectories()
    let targetNames = [
      "FirestoreCore",
      "FirestoreTransport",
      "FirebaseFirestore",
    ]

    var binaries: [URL] = []
    for targetName in targetNames {
      let archiveName = "lib\(targetName).a"
      let objectName = "\(targetName).o"
      if let foundObject = searchDirs
        .map({ $0.appendingPathComponent(objectName) })
        .first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
        binaries.append(foundObject)
      } else if let foundArchive = searchDirs
        .map({ $0.appendingPathComponent(archiveName) })
        .first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
        binaries.append(foundArchive)
      }
    }

    let searchedPaths = searchDirs.map(\.path).joined(separator: ", ")
    XCTAssertEqual(
      binaries.count,
      targetNames.count,
      "Expected compiled binaries for \(targetNames.joined(separator: ", ")) in [\(searchedPaths)]"
    )
    guard binaries.count == targetNames.count else { return }

    let manifestURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirebaseFirestore/Resources/PrivacyInfo.xcprivacy")
    let manifestData = try Data(contentsOf: manifestURL)
    let plistObj = try PropertyListSerialization.propertyList(
      from: manifestData,
      options: [],
      format: nil
    )
    let plist = try XCTUnwrap(
      plistObj as? [String: Any],
      "PrivacyInfo.xcprivacy must deserialize as a property list dictionary"
    )
    let apiTypes = (plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]]) ?? []
    var declaredCategories: [String: Set<String>] = [:]
    for entry in apiTypes {
      if let category = entry["NSPrivacyAccessedAPIType"] as? String {
        let reasons = (entry["NSPrivacyAccessedAPITypeReasons"] as? [String]) ?? []
        declaredCategories[category, default: []].formUnion(reasons)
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
      "_clock_gettime_nsec_np": "NSPrivacyAccessedAPICategorySystemBootTime",
      "_clock_gettime": "NSPrivacyAccessedAPICategorySystemBootTime",
    ]

    let substringSymbolToCategory: [(String, String)] = [
      ("attributesOfItemAtPath:", "NSPrivacyAccessedAPICategoryFileTimestamp"),
      ("attributesOfFileSystemForPath:", "NSPrivacyAccessedAPICategoryDiskSpace"),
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
      ("UserDefaults", "NSPrivacyAccessedAPICategoryUserDefaults"),
      ("systemUptime", "NSPrivacyAccessedAPICategorySystemBootTime"),
      ("uptimeNanoseconds", "NSPrivacyAccessedAPICategorySystemBootTime"),
      ("activeInputModes", "NSPrivacyAccessedAPICategoryActiveKeyboards"),
    ]

    var referencedByCategory: [String: Set<String>] = [:]
    var sawClockGettimeNsecNP = false
    for rawLine in nmResult.stdout.components(separatedBy: .newlines) {
      let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty { continue }
      // Skip `nm` file/archive member headers (e.g. `libFoo.a(Bar.o):` or `/path/Foo.o:`), while
      // preserving Objective-C selector stubs that legitimately end in `:` (such as
      // `_objc_msgSend$attributesOfItemAtPath:error:`).
      if trimmed.hasSuffix(".o):") || trimmed.hasSuffix(".o:") || trimmed.hasSuffix(".a:") {
        continue
      }
      let symbol = trimmed.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? trimmed
      if symbol == "_clock_gettime_nsec_np" {
        sawClockGettimeNsecNP = true
      }
      if let category = exactSymbolToCategory[symbol] {
        referencedByCategory[category, default: []].insert(symbol)
        continue
      }
      for (needle, category) in substringSymbolToCategory where symbol.contains(needle) {
        referencedByCategory[category, default: []].insert(symbol)
      }
    }

    var undeclared: [String] = []
    for (category, symbols) in referencedByCategory.sorted(by: { $0.key < $1.key }) {
      if declaredCategories[category, default: []].isEmpty {
        undeclared.append("\(category) (\(symbols.sorted().joined(separator: ", ")))")
      }
    }
    XCTAssertTrue(
      undeclared.isEmpty,
      "Compiled Firestore binaries link undeclared Required-Reason API symbols (P0-13): "
        + undeclared.joined(separator: "; ")
    )

    if sawClockGettimeNsecNP {
      let bootTimeReasons =
        declaredCategories["NSPrivacyAccessedAPICategorySystemBootTime"] ?? []
      XCTAssertTrue(
        bootTimeReasons.contains("35F9.1"),
        "PrivacyInfo.xcprivacy must declare NSPrivacyAccessedAPICategorySystemBootTime reason "
          + "35F9.1 for _clock_gettime_nsec_np (P0-13)"
      )
    }
  }

  func testP0_13_StandalonePackageDoesNotExportCoreOrTransportWithoutPrivacyManifest() throws {
    let manifestURL = AuditPaths.swiftRewriteRoot.appendingPathComponent("Package.swift")
    let content = try String(contentsOf: manifestURL, encoding: .utf8)
    let productsBlock = try XCTUnwrap(
      extractBalancedDelimiter(in: content, startingAfter: "products:", open: "[", close: "]"),
      "Could not locate products array in Firestore/SwiftRewrite/Package.swift"
    )

    var violations: [String] = []
    for productName in ["FirestoreCore", "FirestoreTransport"] {
      let exportedAsLibrary =
        productsBlock.contains("name: \"\(productName)\"")
          || productsBlock.contains("targets: [\"\(productName)\"]")
      if exportedAsLibrary {
        let targetBlock = extractTargetBlock(in: content, targetName: productName) ?? ""
        if !targetBlock.contains("PrivacyInfo.xcprivacy") {
          violations.append(productName)
        }
      }
    }
    XCTAssertTrue(
      violations.isEmpty,
      "Standalone Firestore/SwiftRewrite/Package.swift exports library product(s) without "
        + "a PrivacyInfo.xcprivacy resource (P0-13): \(violations.joined(separator: ", "))"
    )
  }

  // MARK: - P0-14 (TB-02, Directive 4): Copyright Headers, Provenance Window & Style Gates

  // EPHEMERAL: Repository copyright gate for Firestore/SwiftRewrite until all files carry
  // Apache 2.0 headers and repo CI (`scripts/check_copyright.sh`) enforces them on merge.
  func testP0_14_CopyrightHeadersPresentAcrossSwiftRewrite() throws {
    let repoRoot = AuditPaths.firebaseIOSSDKRoot
    let scriptURL = repoRoot.appendingPathComponent("scripts/check_copyright.sh")
    if FileManager.default.fileExists(atPath: scriptURL.path) {
      let res = try runCommand(
        "/bin/bash",
        arguments: [scriptURL.path],
        workingDirectory: repoRoot,
        timeoutSeconds: 30.0
      )
      XCTAssertFalse(res.timedOut, "scripts/check_copyright.sh timed out")
      let swiftRewriteFailures = (res.stdout + "\n" + res.stderr)
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { $0.hasPrefix("Firestore/SwiftRewrite/") }
      XCTAssertTrue(
        swiftRewriteFailures.isEmpty,
        "scripts/check_copyright.sh reported \(swiftRewriteFailures.count) file(s) missing "
          + "copyright headers under Firestore/SwiftRewrite/ (P0-14; first 10): "
          + swiftRewriteFailures.prefix(10).joined(separator: ", ")
      )
    }

    let copyrightRegex = try NSRegularExpression(pattern: #"Copyright 20\d{2}.*Google LLC"#)
    let swiftRewriteRoot = AuditPaths.swiftRewriteRoot
    let codeExtensions: Set<String> = ["swift", "m", "mm", "h"]
    var filesToCheck = [swiftRewriteRoot.appendingPathComponent("Package.swift")]
    filesToCheck += files(
      under: swiftRewriteRoot.appendingPathComponent("Sources"),
      extensions: codeExtensions
    )
    filesToCheck += files(
      under: swiftRewriteRoot.appendingPathComponent("Tests"),
      extensions: codeExtensions
    )

    var missingHeaders: [String] = []
    for fileURL in filesToCheck where FileManager.default.fileExists(atPath: fileURL.path) {
      let content = try String(contentsOf: fileURL, encoding: .utf8)
      let header = content.components(separatedBy: .newlines).prefix(25).joined(separator: "\n")
      let range = NSRange(header.startIndex ..< header.endIndex, in: header)
      let hasCopyright = copyrightRegex.firstMatch(in: header, range: range) != nil
      let hasApache = header.contains("Apache License")
      if !hasCopyright || !hasApache {
        missingHeaders.append(relativePath(fileURL, from: swiftRewriteRoot))
      }
    }
    XCTAssertTrue(
      missingHeaders.isEmpty,
      "Files under Firestore/SwiftRewrite/ missing Apache 2.0 Google LLC headers (P0-14; "
        + "\(missingHeaders.count) missing, first 10): "
        + missingHeaders.prefix(10).joined(separator: ", ")
    )
  }

  // EPHEMERAL: Guards against testP3_14 breaking when 14-line Apache 2.0 headers are added;
  // remove once testP3_14 uses a >= 20-line search window and copyright headers have landed.
  func testP0_14_ProvenanceHeaderCheckWindowAccommodatesCopyrightHeaders() throws {
    let url = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Tests/AuditRegressionTests")
      .appendingPathComponent("ComplianceContractsAndAPIProbeTests.swift")
    let content = try String(contentsOf: url, encoding: .utf8)
    let block = try XCTUnwrap(
      extractBalancedDelimiter(
        in: content,
        startingAfter: "func testP3_14_CrossSDKProvenanceHeadersPresent()"
      ),
      "Could not locate testP3_14_CrossSDKProvenanceHeadersPresent"
    )

    XCTAssertFalse(
      block.contains(".prefix(5)"),
      "testP3_14_CrossSDKProvenanceHeadersPresent must widen its search past .prefix(5) to "
        + "accommodate the 14-line Apache 2.0 copyright header (P0-14)"
    )
    let prefixRegex = try NSRegularExpression(pattern: #"\.prefix\(\s*(\d+)\s*\)"#)
    let range = NSRange(block.startIndex ..< block.endIndex, in: block)
    if let match = prefixRegex.firstMatch(in: block, range: range),
       let numRange = Range(match.range(at: 1), in: block),
       let window = Int(block[numRange]) {
      XCTAssertGreaterThanOrEqual(
        window,
        20,
        "testP3_14 provenance search window (.prefix(\(window))) must be at least 20 lines (P0-14)"
      )
    }
  }

  // EPHEMERAL: External swiftformat lint gate for Tests/; remove after merge where repo CI
  // (`scripts/style.sh`) enforces `.swiftformat` across all modified Swift files.
  func testP0_14_SwiftFormatLintPassesOnTestsDirectory() throws {
    guard let executable = try resolveExecutable(named: "swiftformat") else {
      throw XCTSkip("swiftformat is not installed on this machine")
    }
    let configURL = AuditPaths.firebaseIOSSDKRoot.appendingPathComponent(".swiftformat")
    let testsURL = AuditPaths.swiftRewriteRoot.appendingPathComponent("Tests")
    let res = try runCommand(
      executable,
      arguments: ["--config", configURL.path, "--lint", testsURL.path],
      timeoutSeconds: 60.0
    )
    XCTAssertFalse(res.timedOut, "swiftformat --lint on Tests/ timed out")
    let combined = res.stderr + "\n" + res.stdout
    XCTAssertFalse(
      combined.localizedCaseInsensitiveContains("failed to terminate"),
      "swiftformat failed to terminate on one or more files in Tests/ (P0-14)"
    )
    let summary = combined
      .components(separatedBy: .newlines)
      .filter { !$0.isEmpty }
      .prefix(15)
      .joined(separator: "\n")
    XCTAssertEqual(
      res.exitCode,
      0,
      "swiftformat --lint failed on Firestore/SwiftRewrite/Tests (P0-14):\n\(summary)"
    )
  }

  // EPHEMERAL: External clang-format lint gate for ObjC/C/C++ files under Firestore/SwiftRewrite/;
  // remove after merge where repo CI (`scripts/style.sh`) enforces `.clang-format`.
  func testP0_14_ClangFormatCleanAcrossSwiftRewriteObjCAndHeaders() throws {
    guard let executable = try resolveExecutable(
      named: "clang-format",
      extraCandidates: ["/opt/homebrew/opt/llvm/bin/clang-format"]
    ) else {
      throw XCTSkip("clang-format is not installed on this machine")
    }

    let swiftRewriteRoot = AuditPaths.swiftRewriteRoot
    let objcExtensions: Set<String> = ["m", "mm", "h"]
    var objcFiles = files(
      under: swiftRewriteRoot.appendingPathComponent("Sources"),
      extensions: objcExtensions
    )
    objcFiles += files(
      under: swiftRewriteRoot.appendingPathComponent("Tests"),
      extensions: objcExtensions
    )
    XCTAssertFalse(objcFiles.isEmpty, "Expected ObjC/C/C++ files under Firestore/SwiftRewrite/")

    var failing: [String] = []
    for fileURL in objcFiles {
      let res = try runCommand(
        executable,
        arguments: ["-style=file", "-output-replacements-xml", fileURL.path],
        workingDirectory: AuditPaths.firebaseIOSSDKRoot,
        timeoutSeconds: 15.0
      )
      XCTAssertFalse(res.timedOut, "clang-format timed out on \(fileURL.lastPathComponent)")
      XCTAssertEqual(
        res.exitCode,
        0,
        "clang-format failed on \(fileURL.lastPathComponent): \(res.stderr)"
      )
      let replacementCount = res.stdout.components(separatedBy: "<replacement ").count - 1
      if replacementCount > 0 {
        failing.append("\(relativePath(fileURL, from: swiftRewriteRoot)) (\(replacementCount))")
      }
    }
    XCTAssertTrue(
      failing.isEmpty,
      "clang-format reported formatting replacements under Firestore/SwiftRewrite/ (P0-14): "
        + failing.joined(separator: ", ")
    )
  }

  // MARK: - P1-34 (TB-03 / FC-16): Internal ObjC Helpers Excluded from Public ABI

  func testP1_34_InternalObjCTrampolinesAndSwizzlerNotExportedInPublicAPI() throws {
    let swiftRewriteRoot = AuditPaths.swiftRewriteRoot
    let facadeRoot = swiftRewriteRoot.appendingPathComponent("Sources/FirebaseFirestore")
    let standaloneManifest = try String(
      contentsOf: swiftRewriteRoot.appendingPathComponent("Package.swift"),
      encoding: .utf8
    )

    let exportRegex = try NSRegularExpression(pattern: #"@_exported\s+import\s+([A-Za-z0-9_]+)"#)
    var exportedLocalTargets: Set<String> = ["FirebaseFirestoreObjCShim"]
    for fileURL in files(under: facadeRoot, extensions: ["swift"]) {
      let content = try String(contentsOf: fileURL, encoding: .utf8)
      let stripped = stripCommentsPreservingStrings(from: content)
      let range = NSRange(stripped.startIndex ..< stripped.endIndex, in: stripped)
      for match in exportRegex.matches(in: stripped, range: range) {
        if let modRange = Range(match.range(at: 1), in: stripped) {
          let moduleName = String(stripped[modRange])
          if extractTargetBlock(in: standaloneManifest, targetName: moduleName) != nil {
            exportedLocalTargets.insert(moduleName)
          }
        }
      }
    }

    let forbiddenSymbols = [
      "_FSTInvokeWithObjCFinally",
      "_FSTInvokeCatchingObjCException",
      "_FSTInstallSettingsNilGuards",
    ]
    let pathRegex = try NSRegularExpression(pattern: #"path:\s*"([^"]+)""#)
    let publicHeadersRegex = try NSRegularExpression(pattern: #"publicHeadersPath:\s*"([^"]+)""#)

    var headerViolations: [String] = []
    var checkedHeaderCount = 0
    for targetName in exportedLocalTargets.sorted() {
      let targetBlock = extractTargetBlock(in: standaloneManifest, targetName: targetName) ?? ""
      var targetRelPath = "Sources/\(targetName)"
      if let match = pathRegex.firstMatch(
        in: targetBlock,
        range: NSRange(targetBlock.startIndex ..< targetBlock.endIndex, in: targetBlock)
      ), let r = Range(match.range(at: 1), in: targetBlock) {
        targetRelPath = String(targetBlock[r])
      }
      var publicHeadersRel = "include"
      if let match = publicHeadersRegex.firstMatch(
        in: targetBlock,
        range: NSRange(targetBlock.startIndex ..< targetBlock.endIndex, in: targetBlock)
      ), let r = Range(match.range(at: 1), in: targetBlock) {
        publicHeadersRel = String(targetBlock[r])
      }

      let headersDir = swiftRewriteRoot
        .appendingPathComponent(targetRelPath)
        .appendingPathComponent(publicHeadersRel)
      guard FileManager.default.fileExists(atPath: headersDir.path) else { continue }
      for headerURL in files(under: headersDir, extensions: ["h"]) {
        checkedHeaderCount += 1
        let raw = try String(contentsOf: headerURL, encoding: .utf8)
        let stripped = stripCommentsPreservingStrings(from: raw)
        for symbol in forbiddenSymbols where stripped.contains(symbol) {
          headerViolations.append("\(relativePath(headerURL, from: swiftRewriteRoot)): \(symbol)")
        }
      }
    }

    XCTAssertGreaterThan(
      checkedHeaderCount,
      0,
      "Expected at least one public header in @_exported ObjC shim targets"
    )
    XCTAssertTrue(
      headerViolations.isEmpty,
      "Internal ObjC runtime helpers must not be declared in publicHeadersPath of any "
        + "@_exported target (P1-34): \(headerViolations.joined(separator: ", "))"
    )

    // Behavioral public module boundary check via swiftc -typecheck.
    let baselineSource = [
      "import FirebaseFirestore",
      "",
      "func baseline(_ settings: FirestoreSettings) -> String {",
      "  settings.host",
      "}",
    ].joined(separator: "\n")
    let baseline = try runSwiftProbe(source: baselineSource)
    XCTAssertEqual(
      baseline.exitCode,
      0,
      "Baseline FirebaseFirestore import probe failed:\n\(baseline.stderr)"
    )

    let internalCallProbes: [(symbol: String, body: String)] = [
      ("_FSTInvokeWithObjCFinally", "_FSTInvokeWithObjCFinally({}, {})"),
      (
        "_FSTInvokeCatchingObjCException",
        "var ex: NSException?; _ = _FSTInvokeCatchingObjCException({}, &ex)"
      ),
      ("_FSTInstallSettingsNilGuards", "_FSTInstallSettingsNilGuards(FirestoreSettings.self)"),
    ]
    var leakedInSwift: [String] = []
    for entry in internalCallProbes {
      let probeSource = [
        "import FirebaseFirestore",
        "import Foundation",
        "",
        "func probe() {",
        "  \(entry.body)",
        "}",
      ].joined(separator: "\n")
      let res = try runSwiftProbe(source: probeSource)
      if res.exitCode == 0 {
        leakedInSwift.append(entry.symbol)
      }
    }
    XCTAssertTrue(
      leakedInSwift.isEmpty,
      "Internal ObjC helpers must not be callable from public `import FirebaseFirestore` "
        + "(P1-34): \(leakedInSwift.joined(separator: ", "))"
    )
  }

  // MARK: - P1-48 & P1-53 (TB-04 / TB-09, Directive 1): Root Manifest & Example/Tally Move

  func testP1_48_RootPackageSwiftTestingSupportUsesTraitConditionAndNoExampleExcludes() throws {
    let rootPackageURL = AuditPaths.firebaseIOSSDKRoot.appendingPathComponent("Package.swift")
    let content = try String(contentsOf: rootPackageURL, encoding: .utf8)

    let testingSupportFn = try XCTUnwrap(
      extractBalancedDelimiter(
        in: content,
        startingAfter: "func firebaseFirestoreTestingSupportTarget() -> Target"
      ),
      "Could not locate firebaseFirestoreTestingSupportTarget() in root Package.swift"
    )
    let swiftBranch = try XCTUnwrap(
      extractBalancedDelimiter(in: testingSupportFn, startingAfter: "if shouldUseSwiftFirestore"),
      "Could not locate `if shouldUseSwiftFirestore` branch in "
        + "firebaseFirestoreTestingSupportTarget()"
    )

    XCTAssertTrue(
      swiftBranch.contains("firestoreTraitDependencyCondition"),
      "firebaseFirestoreTestingSupportTarget() under shouldUseSwiftFirestore must apply "
        + "firestoreTraitDependencyCondition instead of an unconditional dependency (P1-48)"
    )
    XCTAssertFalse(
      swiftBranch.contains("dependencies: [\"FirebaseFirestore\"]"),
      "firebaseFirestoreTestingSupportTarget() under shouldUseSwiftFirestore must not use "
        + "bare `dependencies: [\"FirebaseFirestore\"]` (P1-48)"
    )
    XCTAssertFalse(
      content.contains("\"SwiftRewrite/Example\""),
      "Root Package.swift must contain zero \"SwiftRewrite/Example\" excludes (P1-48 / Directive 1)"
    )
  }

  // EPHEMERAL: Directive 1 migration check verifying Example/Tally moved to ~/workspace/Tally
  // and testP2_46 was removed from ComplianceContractsAndAPIProbeTests; delete after move lands.
  func testP1_53_ExampleTallyMovedOutOfRepoAndTestP2_46Removed() throws {
    let repoExampleURL = AuditPaths.swiftRewriteRoot.appendingPathComponent("Example")
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: repoExampleURL.path),
      "Firestore/SwiftRewrite/Example must be removed from the repository (P1-53 / Directive 1)"
    )

    let movedPbxprojURL = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("workspace/Tally/Tally.xcodeproj/project.pbxproj")
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: movedPbxprojURL.path),
      "Expected moved Tally project at \(movedPbxprojURL.path) (P1-53 / Directive 1)"
    )
    if FileManager.default.fileExists(atPath: movedPbxprojURL.path) {
      let pbxproj = try String(contentsOf: movedPbxprojURL, encoding: .utf8)
      XCTAssertFalse(
        pbxproj.contains("relativePath = ../../../..;"),
        "Moved Tally.xcodeproj must update its local SwiftPM package path from ../../../.. "
          + "to point at firebase-ios-sdk outside the repo (P1-53 / Directive 1)"
      )
    }

    let complianceURL = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Tests/AuditRegressionTests")
      .appendingPathComponent("ComplianceContractsAndAPIProbeTests.swift")
    let complianceSource = try String(contentsOf: complianceURL, encoding: .utf8)
    XCTAssertFalse(
      complianceSource.contains("testP2_46_ExampleTallyUsesShippingAPIsAndChunksBatchDeletes"),
      "testP2_46_ExampleTallyUsesShippingAPIsAndChunksBatchDeletes must be removed from "
        + "ComplianceContractsAndAPIProbeTests.swift (P1-53 / Directive 1)"
    )
  }

  // MARK: - P1-49 (TB-05, Standard-Edition Items): Shipping Integration Harness Fidelity

  // EPHEMERAL: Source-level audit of shipping ObjC/Swift integration harnesses and timer bridge
  // for Standard-edition P1-49 fixes; remove once verified in root integration CI.
  func testP1_49_ShippingIntegrationHarnessesMatchStandardEditionContracts() throws {
    let root = AuditPaths.swiftRewriteRoot

    // 1. FSTObjCIntegrationHarness.mm
    let objcHarnessURL = root
      .appendingPathComponent("Tests/ObjCIntegrationSupport/FSTObjCIntegrationHarness.mm")
    let objcHarness = try String(contentsOf: objcHarnessURL, encoding: .utf8)
    XCTAssertFalse(
      objcHarness.contains("setPersistenceDirectoryURL:"),
      "FSTObjCIntegrationHarness.mm must not probe non-@objc selector "
        + "setPersistenceDirectoryURL: (P1-49)"
    )

    let objcDBIDBlock = try XCTUnwrap(
      extractBalancedDelimiter(in: objcHarness, startingAfter: "+ (NSString *)databaseID"),
      "Could not locate +databaseID in FSTObjCIntegrationHarness.mm"
    )
    XCTAssertTrue(
      objcDBIDBlock.contains("\"TARGET_DATABASE_ID\"") && objcDBIDBlock.contains("\"DATABASE_ID\""),
      "FSTObjCIntegrationHarness.mm +databaseID must read TARGET_DATABASE_ID with DATABASE_ID "
        + "fallback (P1-49)"
    )

    let objcNoEventsBlock = try XCTUnwrap(
      extractBalancedDelimiter(in: objcHarness, startingAfter: "- (void)assertNoAdditionalEvents"),
      "Could not locate -assertNoAdditionalEvents in FSTObjCIntegrationHarness.mm"
    )
    XCTAssertTrue(
      objcNoEventsBlock.contains("_rejectAdditionalEvents = YES"),
      "FSTObjCIntegrationHarness.mm assertNoAdditionalEvents must latch _rejectAdditionalEvents"
    )
    XCTAssertFalse(
      objcNoEventsBlock.contains("_rejectAdditionalEvents = NO"),
      "FSTObjCIntegrationHarness.mm assertNoAdditionalEvents must not reset "
        + "_rejectAdditionalEvents = NO after sleeping (P1-49)"
    )

    let objcHandlerBlock = try XCTUnwrap(
      extractBalancedDelimiter(
        in: objcHarness,
        startingAfter: "- (FSTValueEventHandler)valueEventHandler"
      ),
      "Could not locate -valueEventHandler in FSTObjCIntegrationHarness.mm"
    )
    XCTAssertTrue(
      objcHandlerBlock.contains("NSNull"),
      "FSTObjCIntegrationHarness.mm valueEventHandler must record [NSNull null] for nil "
        + "events (P1-49)"
    )
    XCTAssertFalse(
      objcHandlerBlock.contains("if (!value) return;"),
      "FSTObjCIntegrationHarness.mm valueEventHandler must not silently drop nil events (P1-49)"
    )

    // 2. FSTIntegrationTestCase.swift
    let swiftHarnessURL = root
      .appendingPathComponent("Tests/ShippingIntegrationSupport/FSTIntegrationTestCase.swift")
    let swiftHarness = try String(contentsOf: swiftHarnessURL, encoding: .utf8)

    let swiftDBIDBlock = try XCTUnwrap(
      extractBalancedDelimiter(
        in: swiftHarness,
        startingAfter: "class func databaseID() -> String"
      ),
      "Could not locate databaseID() in FSTIntegrationTestCase.swift"
    )
    XCTAssertTrue(
      swiftDBIDBlock.contains("\"TARGET_DATABASE_ID\""),
      "FSTIntegrationTestCase.swift databaseID() must read TARGET_DATABASE_ID (P1-49)"
    )

    let swiftNoEventsBlock = try XCTUnwrap(
      extractBalancedDelimiter(in: swiftHarness, startingAfter: "func assertNoAdditionalEvents()"),
      "Could not locate assertNoAdditionalEvents() in FSTIntegrationTestCase.swift"
    )
    XCTAssertTrue(
      swiftNoEventsBlock.contains("rejectAdditionalEvents = true"),
      "FSTIntegrationTestCase.swift assertNoAdditionalEvents must latch rejectAdditionalEvents"
    )
    XCTAssertFalse(
      swiftNoEventsBlock.contains("rejectAdditionalEvents = false"),
      "FSTIntegrationTestCase.swift assertNoAdditionalEvents must not reset "
        + "rejectAdditionalEvents = false after sleeping (P1-49)"
    )

    // 3. ObjCIntegrationBridge.swift
    let bridgeURL = root
      .appendingPathComponent("Tests/ObjCIntegrationBridge/ObjCIntegrationBridge.swift")
    let bridgeSource = try String(contentsOf: bridgeURL, encoding: .utf8)
    let timerBlock = try XCTUnwrap(
      extractBalancedDelimiter(in: bridgeSource, startingAfter: "func runTimerOperation"),
      "Could not locate runTimerOperation in ObjCIntegrationBridge.swift"
    )
    let strippedTimerBlock = stripCommentsPreservingStrings(from: timerBlock)
    let silentDefaultRegex = try NSRegularExpression(pattern: #"default\s*:\s*break\b"#)
    let timerRange = NSRange(
      strippedTimerBlock.startIndex ..< strippedTimerBlock.endIndex,
      in: strippedTimerBlock
    )
    XCTAssertNil(
      silentDefaultRegex.firstMatch(in: strippedTimerBlock, range: timerRange),
      "ObjCIntegrationBridge.swift runTimerOperation must not silently ignore unknown TimerId "
        + "values with `default: break` (P1-49)"
    )
    let hasCase5 = strippedTimerBlock.contains("case 5")
    let hasCase8 = strippedTimerBlock.contains("case 8")
    XCTAssertTrue(
      hasCase5 && hasCase8,
      "ObjCIntegrationBridge.swift runTimerOperation must explicitly handle TimerId cases 5 "
        + "(HealthCheckTimeout) and 8 (RetryTransaction) (P1-49)"
    )
  }

  // MARK: - P1-51 (TB-07): Hermetic Tests & Awaited Cleanup

  // EPHEMERAL: Source-level audit for hermetic test gating and awaited teardown (P1-51);
  // remove once Wave 4 test hardening is complete.
  func testP1_51_TestsAreHermeticAndAvoidUnawaitedDeferTaskTeardown() throws {
    let root = AuditPaths.swiftRewriteRoot

    // 1. InteropAndSwiftUICoverageTests.swift
    let interopURL = root
      .appendingPathComponent("Tests/FirebaseCoreInteropTests/InteropAndSwiftUICoverageTests.swift")
    let interopSource = try String(contentsOf: interopURL, encoding: .utf8)
    let swiftUITestBlock = try XCTUnwrap(
      extractBalancedDelimiter(
        in: interopSource,
        startingAfter: "func testFirestoreQueryObservableDecodingStrategiesAndPredicates()"
      ),
      "Could not locate testFirestoreQueryObservableDecodingStrategiesAndPredicates"
    )
    let guardsOnEmulator =
      swiftUITestBlock.contains("FIRESTORE_EMULATOR_HOST")
        && swiftUITestBlock.contains("XCTSkip")
    let usesOfflineMode =
      swiftUITestBlock.contains("disableNetwork(")
        || interopSource.contains("disableNetwork(")
    XCTAssertTrue(
      guardsOnEmulator || usesOfflineMode,
      "testFirestoreQueryObservableDecodingStrategiesAndPredicates must guard on "
        + "FIRESTORE_EMULATOR_HOST or run in offline mode instead of dialing production (P1-51)"
    )

    let hasDefaultAppCleanupInTearDown: Bool = {
      guard let tearDownBlock = extractBalancedDelimiter(
        in: interopSource,
        startingAfter: "func tearDown"
      ) else {
        return false
      }
      return tearDownBlock.contains("FirebaseApp.app()") && tearDownBlock.contains("delete")
    }()
    let deletesDefaultAppInTest =
      swiftUITestBlock.contains("FirebaseApp.app()") && swiftUITestBlock.contains("delete")
    XCTAssertTrue(
      hasDefaultAppCleanupInTearDown || deletesDefaultAppInTest,
      "InteropAndSwiftUICoverageTests must clean up the default FirebaseApp after tests (P1-51)"
    )

    // 2. TransportHardeningTests.swift
    let transportURL = root
      .appendingPathComponent("Tests/TransportHardeningTests/TransportHardeningTests.swift")
    let transportSource = try String(contentsOf: transportURL, encoding: .utf8)
    let liveProdBlock = try XCTUnwrap(
      extractBalancedDelimiter(
        in: transportSource,
        startingAfter: "func testLiveProductionFirestoreGoogleapisTLS13ALPNAndHTTP2Ping()"
      ),
      "Could not locate testLiveProductionFirestoreGoogleapisTLS13ALPNAndHTTP2Ping"
    )
    if let dialRange = liveProdBlock.range(of: "NWConnectionHTTP2Transport(") {
      let preamble = String(liveProdBlock[..<dialRange.lowerBound])
      let hasEnvOptIn =
        preamble.contains("environment")
          && preamble.contains("XCTSkip")
      XCTAssertTrue(
        hasEnvOptIn,
        "testLiveProductionFirestoreGoogleapisTLS13ALPNAndHTTP2Ping must guard dialing live "
          + "firestore.googleapis.com on an explicit opt-in environment variable (P1-51)"
      )
    } else {
      XCTFail("Expected NWConnectionHTTP2Transport call in live production test")
    }

    let strippedTransport = stripCommentsPreservingStrings(from: transportSource)
    let deferTaskRegex = try NSRegularExpression(pattern: #"defer\s*\{\s*Task(?:\.detached)?\s*\{"#)
    let fullRange = NSRange(
      strippedTransport.startIndex ..< strippedTransport.endIndex,
      in: strippedTransport
    )
    let matches = deferTaskRegex.matches(in: strippedTransport, range: fullRange)
    XCTAssertEqual(
      matches.count,
      0,
      "TransportHardeningTests.swift must contain zero unawaited `defer { Task { ... } }` "
        + "teardown blocks (found \(matches.count)) (P1-51)"
    )
  }

  // MARK: - P1-52 (TB-08): Audit Harness Portability, Release Safety & Expanded DocC Gate

  // EPHEMERAL: Audit harness portability and crash-probe hygiene check for P1-52; remove once
  // AuditTestHelpers, ComplianceContractsAndAPIProbeTests, AuditCrashProbe, and
  // ObjCModuleImportTests are updated.
  func testP1_52_AuditHarnessesResolveBuildProductsDynamicallyAndAvoidReleaseBreakage() throws {
    let root = AuditPaths.swiftRewriteRoot

    let helpersSource = try String(
      contentsOf: root.appendingPathComponent("Tests/AuditRegressionTests/AuditTestHelpers.swift"),
      encoding: .utf8
    )
    XCTAssertTrue(
      helpersSource.contains("Bundle(for:"),
      "AuditTestHelpers.swift must resolve build products relative to Bundle(for:) instead of "
        + "only hardcoded .build/debug paths (P1-52)"
    )

    let complianceSource = try String(
      contentsOf: root.appendingPathComponent(
        "Tests/AuditRegressionTests/ComplianceContractsAndAPIProbeTests.swift"
      ),
      encoding: .utf8
    )
    XCTAssertTrue(
      complianceSource.contains("Bundle(for:"),
      "ComplianceContractsAndAPIProbeTests.swift must resolve build products relative to "
        + "Bundle(for:) instead of only hardcoded .build/debug paths (P1-52)"
    )

    let crashProbeSource = try String(
      contentsOf: root.appendingPathComponent("Tests/AuditCrashProbe/main.swift"),
      encoding: .utf8
    )
    let serverBlock = try XCTUnwrap(
      extractBalancedDelimiter(
        in: crashProbeSource,
        startingAfter: "class LoopbackAcceptCloseServer"
      ),
      "Could not locate LoopbackAcceptCloseServer in AuditCrashProbe/main.swift"
    )
    let synchronizesStopped =
      serverBlock.contains("NSLock")
        || serverBlock.contains("OSAllocatedUnfairLock")
        || serverBlock.contains("os_unfair_lock")
        || serverBlock.contains("Mutex")
        || serverBlock.contains("Atomic")
        || serverBlock.contains("queue.sync")
    XCTAssertTrue(
      synchronizesStopped,
      "AuditCrashProbe LoopbackAcceptCloseServer.stopped must be synchronized with a lock or "
        + "atomic to avoid TSan data races (P1-52)"
    )

    let releaseBrokenProbes = [
      ("sqlite-next-batches-limit-overflow", "worker-executor-check-isolated"),
      ("worker-executor-check-isolated", "standalone-timestamp-overflow"),
    ]
    for (probeCase, nextCase) in releaseBrokenProbes {
      if let start = crashProbeSource.range(of: "case \"\(probeCase)\":"),
         let end = crashProbeSource.range(of: "case \"\(nextCase)\":") {
        let slice = String(crashProbeSource[start.lowerBound ..< end.lowerBound])
        XCTAssertFalse(
          slice.contains("exit(2)"),
          "AuditCrashProbe subcommand `\(probeCase)` must not exit with code 2 under Release "
            + "builds (P1-52)"
        )
      }
    }

    let objcImportURL = root
      .appendingPathComponent("Tests/ObjCModuleImportTests/ObjCModuleImportTests.m")
    let objcImportSource = try String(contentsOf: objcImportURL, encoding: .utf8)
    XCTAssertFalse(
      objcImportSource.contains("&& !shimHasObjCTry"),
      "ObjCModuleImportTests.m must not rely on the vacuous `&& !shimHasObjCTry` check (P1-52)"
    )
  }

  func testP1_52_ExpandedDocCScannerEnforces100PercentSwiftVisibleCoverage() throws {
    let facadeRoot = AuditPaths.swiftRewriteRoot.appendingPathComponent("Sources/FirebaseFirestore")
    let attrPrefix = #"^\s*(?:(?:@[\w]+(?:\([^\)]*\))?\s+)*)"#
    let declMods =
      #"(?:(?:final|static|class|override|mutating|nonmutating|nonisolated|"#
        + #"convenience|required|indirect|weak|unowned)\s+)*"#
    let declKinds = #"(class|struct|enum|protocol|actor|typealias|init|func|var|let|subscript)\b"#
    let protoMods = #"(?:(?:static|class|mutating|nonmutating|nonisolated)\s+)*"#
    let protoKinds = #"(associatedtype|typealias|init|func|var|let|subscript)\b"#

    let directRegex = try NSRegularExpression(
      pattern: attrPrefix + #"(?:public|open)\s+"# + declMods + declKinds + #"(.*)$"#
    )
    let extensionMemberRegex = try NSRegularExpression(
      pattern: attrPrefix + declMods + declKinds + #"(.*)$"#
    )
    let nonPublicModifierRegex = try NSRegularExpression(
      pattern: attrPrefix + #"(?:private|fileprivate|internal)\b"#
    )
    let enumCaseRegex = try NSRegularExpression(pattern: #"^\s*(?:indirect\s+)?case\s+(.+)$"#)
    let protocolReqRegex = try NSRegularExpression(
      pattern: attrPrefix + protoMods + protoKinds + #"(.*)$"#
    )
    let containerRegex = try NSRegularExpression(
      pattern: attrPrefix + #"(?:public|open)\s+(extension|enum|protocol)\b"#
    )

    var totalDecls = 0
    var undocumented: [String] = []

    for fileURL in files(under: facadeRoot, extensions: ["swift"]) {
      let content = try String(contentsOf: fileURL, encoding: .utf8)
      let lines = content.components(separatedBy: .newlines)
      let rel = relativePath(fileURL, from: facadeRoot)
      var inBlockComment = false
      var braceDepth = 0
      var containerStack: [(kind: String, bodyDepth: Int)] = []
      var pendingContainerKind: String?

      for (idx, line) in lines.enumerated() {
        let clean = stripCommentsAndStrings(from: line, inBlockComment: &inBlockComment)
        let nsRange = NSRange(clean.startIndex ..< clean.endIndex, in: clean)

        var matchedDecl = false
        if directRegex.firstMatch(in: clean, range: nsRange) != nil {
          matchedDecl = true
        } else if let top = containerStack.last, braceDepth == top.bodyDepth {
          switch top.kind {
          case "extension":
            let isNonPublic = nonPublicModifierRegex.firstMatch(in: clean, range: nsRange) != nil
            if !isNonPublic, extensionMemberRegex.firstMatch(in: clean, range: nsRange) != nil {
              matchedDecl = true
            }
          case "enum":
            if enumCaseRegex.firstMatch(in: clean, range: nsRange) != nil {
              matchedDecl = true
            }
          case "protocol":
            if protocolReqRegex.firstMatch(in: clean, range: nsRange) != nil {
              matchedDecl = true
            }
          default:
            break
          }
        }

        if matchedDecl, !isSwiftObsoleted(at: idx, in: lines), !clean.contains("_objc") {
          totalDecls += 1
          if !hasDocComment(above: idx, in: lines) {
            undocumented.append("\(rel):\(idx + 1): \(line.trimmingCharacters(in: .whitespaces))")
          }
        }

        if let containerMatch = containerRegex.firstMatch(in: clean, range: nsRange),
           let kindRange = Range(containerMatch.range(at: 1), in: clean) {
          pendingContainerKind = String(clean[kindRange])
        }

        let opens = clean.filter { $0 == "{" }.count
        let closes = clean.filter { $0 == "}" }.count
        if let kind = pendingContainerKind, opens > 0 {
          if braceDepth + opens - closes > braceDepth {
            containerStack.append((kind: kind, bodyDepth: braceDepth + 1))
          }
          pendingContainerKind = nil
        }
        braceDepth += opens - closes
        while let last = containerStack.last, braceDepth < last.bodyDepth {
          containerStack.removeLast()
        }
      }
    }

    XCTAssertGreaterThan(
      totalDecls,
      400,
      "Expected expanded DocC scanner to find > 400 Swift-visible declarations"
    )
    XCTAssertTrue(
      undocumented.isEmpty,
      "Expected 100% Swift-visible DocC coverage across Sources/FirebaseFirestore/ including "
        + "public extensions, enum cases, and protocol requirements (P1-52; \(undocumented.count) "
        + "missing):\n\(undocumented.prefix(20).joined(separator: "\n"))"
    )
  }

  // MARK: - P2-53 (TB-10 / TR-14): DECISIONS.md & README.md Technical Accuracy

  // EPHEMERAL: Documentation accuracy check for DECISIONS.md and README.md (P2-53); remove once
  // docs are corrected.
  func testP2_53_DecisionsAndReadmeAreAccurateAndUpToDate() throws {
    let root = AuditPaths.swiftRewriteRoot
    let decisions = try String(
      contentsOf: root.appendingPathComponent("DECISIONS.md"),
      encoding: .utf8
    )
    let readme = try String(
      contentsOf: root.appendingPathComponent("README.md"),
      encoding: .utf8
    )

    XCTAssertFalse(
      decisions.contains("ProxySupport.swift"),
      "DECISIONS.md must not reference nonexistent Sources/FirestoreTransport/ProxySupport.swift "
        + "(P2-53)"
    )
    XCTAssertFalse(
      decisions.contains("Example/Tally"),
      "DECISIONS.md must not describe moved Example/Tally as landed in-repo (P2-53 / Directive 1)"
    )
    XCTAssertTrue(
      decisions.contains("macCatalyst") && decisions.contains("visionOS"),
      "DECISIONS.md must list macCatalyst and visionOS in package deployment platforms (P2-53)"
    )
    XCTAssertFalse(
      decisions.contains("iOS 15 / macOS 11 / tvOS 15."),
      "DECISIONS.md ADR-02 must include macCatalyst 15 and visionOS 1 alongside iOS/macOS/tvOS "
        + "(P2-53)"
    )

    XCTAssertTrue(
      readme.contains("TLS 1.2"),
      "README.md must document TLS 1.2+ support rather than TLS 1.3-only (P2-53)"
    )
    XCTAssertFalse(
      readme.contains("+ TLS 1.3 ALPN"),
      "README.md must not claim TLS 1.3-only ALPN when HTTP2Connection allows TLS 1.2+ (P2-53)"
    )
    XCTAssertTrue(
      readme.contains("Swift 6.2.3+"),
      "README.md must state Swift 6.2.3+ for root firebase-ios-sdk builds (P2-53)"
    )
    XCTAssertFalse(
      readme.contains("(Swift 6.2+)"),
      "README.md must not understate the root firebase-ios-sdk compiler floor as Swift 6.2+ (P2-53)"
    )

    let pipelineLines = readme
      .components(separatedBy: .newlines)
      .filter { $0.contains("ExecutePipeline") }
    for line in pipelineLines {
      let clarifiesCoreOnly =
        line.localizedCaseInsensitiveContains("core-layer")
          || line.localizedCaseInsensitiveContains("core layer")
          || line.localizedCaseInsensitiveContains("core only")
          || line.localizedCaseInsensitiveContains("internal")
          || line.localizedCaseInsensitiveContains("not public")
          || line.localizedCaseInsensitiveContains("no public")
          || line.localizedCaseInsensitiveContains("non-public")
          || line.localizedCaseInsensitiveContains("not exposed")
      XCTAssertTrue(
        clarifiesCoreOnly,
        "README.md must clarify that ExecutePipeline is core-layer only and not public API "
          + "(P2-53): \(line)"
      )
    }
  }

  // MARK: - P2-54 (TB-11 / FC-17, Directive 3): Public API Parity, Availability & Foundation Export

  func testP2_54_PrototypeAPIsRemovedAndSnapshotsMatchShippingAvailability() throws {
    let targetTriple = hostMacOS14TargetTriple()

    // Sanity check that baseline FirebaseFirestore imports compile cleanly under macOS 14.0 target.
    let baselineSource = [
      "import FirebaseFirestore",
      "",
      "func baseline(_ settings: FirestoreSettings) -> String {",
      "  settings.host",
      "}",
    ].joined(separator: "\n")
    let baseline = try runSwiftProbe(
      source: baselineSource,
      extraFlags: ["-target", targetTriple]
    )
    XCTAssertEqual(
      baseline.exitCode,
      0,
      "Baseline FirebaseFirestore typecheck failed under \(targetTriple):\n\(baseline.stderr)"
    )

    let removedPrototypeProbes: [(label: String, source: String)] = [
      (
        "AggregateQuery.aggregation(source:)",
        [
          "import FirebaseFirestore",
          "",
          "func probe(_ aq: AggregateQuery) async throws {",
          "  _ = try await aq.aggregation(source: .server)",
          "}",
        ].joined(separator: "\n")
      ),
      (
        "FirestoreSettings.persistenceDirectoryURL",
        [
          "import FirebaseFirestore",
          "import Foundation",
          "",
          "func probe(_ settings: FirestoreSettings) -> URL? {",
          "  settings.persistenceDirectoryURL",
          "}",
        ].joined(separator: "\n")
      ),
      (
        "PersistentCacheSettings.sizeBytes",
        [
          "import FirebaseFirestore",
          "import Foundation",
          "",
          "func probe(_ cache: PersistentCacheSettings) -> NSNumber {",
          "  cache.sizeBytes",
          "}",
        ].joined(separator: "\n")
      ),
      (
        "MemoryLRUGCSettings.sizeBytes",
        [
          "import FirebaseFirestore",
          "import Foundation",
          "",
          "func probe(_ gc: MemoryLRUGCSettings) -> NSNumber {",
          "  gc.sizeBytes",
          "}",
        ].joined(separator: "\n")
      ),
    ]

    var stillPublic: [String] = []
    for probe in removedPrototypeProbes {
      let res = try runSwiftProbe(source: probe.source)
      if res.exitCode == 0 {
        stillPublic.append(probe.label)
      }
    }
    XCTAssertTrue(
      stillPublic.isEmpty,
      "Non-shipping prototype APIs must not remain public in FirebaseFirestore (P2-54): "
        + stillPublic.joined(separator: ", ")
    )

    // Verify DocumentReference.snapshots and Query.snapshots require macOS 15.0+ availability.
    let docSnapshotsSource = [
      "import FirebaseFirestore",
      "",
      "func probe(_ doc: DocumentReference) {",
      "  _ = doc.snapshots",
      "  _ = doc.snapshots(includeMetadataChanges: false)",
      "}",
    ].joined(separator: "\n")
    let docSnapshotsProbe = try runSwiftProbe(
      source: docSnapshotsSource,
      extraFlags: ["-target", targetTriple]
    )
    XCTAssertNotEqual(
      docSnapshotsProbe.exitCode,
      0,
      "DocumentReference.snapshots must require @available(macOS 15.0, iOS 18.0, tvOS 18.0, "
        + "visionOS 2.0, *) matching shipping SDK (P2-54 / Directive 3)"
    )
    XCTAssertTrue(
      docSnapshotsProbe.stderr.contains("15.0")
        || docSnapshotsProbe.stderr.localizedCaseInsensitiveContains("only available"),
      "Expected macOS 15.0 availability diagnostic for DocumentReference.snapshots; got: "
        + docSnapshotsProbe.stderr
    )

    let querySnapshotsSource = [
      "import FirebaseFirestore",
      "",
      "func probe(_ query: Query) {",
      "  _ = query.snapshots",
      "  _ = query.snapshots(includeMetadataChanges: false)",
      "}",
    ].joined(separator: "\n")
    let querySnapshotsProbe = try runSwiftProbe(
      source: querySnapshotsSource,
      extraFlags: ["-target", targetTriple]
    )
    XCTAssertNotEqual(
      querySnapshotsProbe.exitCode,
      0,
      "Query.snapshots must require @available(macOS 15.0, iOS 18.0, tvOS 18.0, visionOS 2.0, *) "
        + "matching shipping SDK (P2-54 / Directive 3)"
    )
    XCTAssertTrue(
      querySnapshotsProbe.stderr.contains("15.0")
        || querySnapshotsProbe.stderr.localizedCaseInsensitiveContains("only available"),
      "Expected macOS 15.0 availability diagnostic for Query.snapshots; got: "
        + querySnapshotsProbe.stderr
    )
  }

  // EPHEMERAL: Source-level audit for Directive 3 inline `// TODO:` notes on `.snapshots`
  // availability guards and `@_exported import Foundation` deduplication (P2-54); remove after
  // Wave 3 lands.
  func testP2_54_SnapshotsAvailabilityTodosAndSingleExportedFoundationImport() throws {
    let facadeRoot = AuditPaths.swiftRewriteRoot.appendingPathComponent("Sources/FirebaseFirestore")
    let snapshotFiles = [
      ("DocumentReference.swift", "var snapshots:"),
      ("Query+Execution.swift", "var snapshots:"),
    ]

    for (fileName, needle) in snapshotFiles {
      let url = facadeRoot.appendingPathComponent(fileName)
      let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
      guard let idx = lines.firstIndex(where: { $0.contains(needle) }) else {
        XCTFail("Could not locate `\(needle)` in \(fileName)")
        continue
      }
      let start = max(0, idx - 15)
      let context = lines[start ... idx].joined(separator: "\n")
      let hasAllPlatforms =
        context.contains("@available(")
          && context.contains("macOS 15.0")
          && context.contains("iOS 18.0")
          && context.contains("tvOS 18.0")
          && context.contains("visionOS 2.0")
      XCTAssertTrue(
        hasAllPlatforms,
        "\(fileName) `\(needle)` must carry @available(macOS 15.0, iOS 18.0, tvOS 18.0, "
          + "visionOS 2.0, *) (P2-54 / Directive 3)"
      )
      XCTAssertTrue(
        context.contains("TODO:"),
        "\(fileName) `\(needle)` must include an inline `// TODO:` comment explaining the "
          + "legacy availability constraint (P2-54 / Directive 3)"
      )
    }

    var exportedFoundationSites: [String] = []
    for fileURL in files(under: facadeRoot, extensions: ["swift"]) {
      let content = try String(contentsOf: fileURL, encoding: .utf8)
      var inBlockComment = false
      for (idx, line) in content.components(separatedBy: .newlines).enumerated() {
        let code = stripCommentsAndStrings(from: line, inBlockComment: &inBlockComment)
        if code.contains("@_exported import Foundation") {
          exportedFoundationSites.append("\(relativePath(fileURL, from: facadeRoot)):\(idx + 1)")
        }
      }
    }
    XCTAssertLessThanOrEqual(
      exportedFoundationSites.count,
      1,
      "`@_exported import Foundation` must appear at most once across Sources/FirebaseFirestore/ "
        + "(P2-54; found \(exportedFoundationSites.count)): "
        + exportedFoundationSites.joined(separator: ", ")
    )
  }

  // MARK: - P2-55 (TB-12): Fault Server & Integration Test Runner Robustness

  // EPHEMERAL: Source-level test-runner robustness audit for P2-55; remove once Wave 4 lands.
  func testP2_55_FaultServerAndIntegrationTestRunnersAreBoundedAndConsistent() throws {
    let root = AuditPaths.swiftRewriteRoot

    // 1. HTTP2FaultServerTests.swift
    let faultServerURL = root
      .appendingPathComponent("Tests/CoreOracleTests/HTTP2FaultServerTests.swift")
    let faultServerSource = try String(contentsOf: faultServerURL, encoding: .utf8)
    let ensureBinaryBlock = try XCTUnwrap(
      extractBalancedDelimiter(
        in: faultServerSource,
        startingAfter: "func ensureFaultServerBinary()"
      ),
      "Could not locate ensureFaultServerBinary() in HTTP2FaultServerTests.swift"
    )
    let hasUniqueOrAtomicBinaryPath =
      ensureBinaryBlock.contains("UUID")
        || ensureBinaryBlock.contains("processIdentifier")
        || ensureBinaryBlock.contains("moveItem")
        || ensureBinaryBlock.contains("replaceItem")
        || !ensureBinaryBlock.contains("\"firestore-swift-http2-fault-server\"")
    XCTAssertTrue(
      hasUniqueOrAtomicBinaryPath,
      "HTTP2FaultServerTests.ensureFaultServerBinary() must not race on a single hardcoded "
        + "shared temporary binary path (P2-55)"
    )

    let runningServerBlock = try XCTUnwrap(
      extractBalancedDelimiter(in: faultServerSource, startingAfter: "struct RunningServer"),
      "Could not locate RunningServer in HTTP2FaultServerTests.swift"
    )
    let stopBlock = try XCTUnwrap(
      extractBalancedDelimiter(in: runningServerBlock, startingAfter: "func stop()"),
      "Could not locate RunningServer.stop() in HTTP2FaultServerTests.swift"
    )
    let hasBoundedStop =
      stopBlock.contains("SIGKILL")
        || stopBlock.localizedCaseInsensitiveContains("timeout")
        || stopBlock.contains("deadline")
        || stopBlock.contains("DispatchSemaphore")
    XCTAssertTrue(
      hasBoundedStop,
      "HTTP2FaultServerTests RunningServer.stop() must bound process shutdown with a timeout "
        + "and SIGKILL fallback instead of an unbounded waitUntilExit() (P2-55)"
    )

    // 2. PublicAPIIntegrationTests.swift
    let publicAPIURL = root
      .appendingPathComponent("Tests/PublicAPIIntegrationTests/PublicAPIIntegrationTests.swift")
    let publicAPISource = try String(contentsOf: publicAPIURL, encoding: .utf8)
    XCTAssertTrue(
      publicAPISource.contains("\"TARGET_DATABASE_ID\""),
      "PublicAPIIntegrationTests.swift must read TARGET_DATABASE_ID (P2-55)"
    )
    let streamTestBlock = try XCTUnwrap(
      extractBalancedDelimiter(
        in: publicAPISource,
        startingAfter: "func testFirestoreSourceAndRealtimeSnapshotsAsyncStream()"
      ),
      "Could not locate testFirestoreSourceAndRealtimeSnapshotsAsyncStream"
    )
    let boundsStreamTask =
      streamTestBlock.contains("withThrowingTaskGroup")
        || streamTestBlock.localizedCaseInsensitiveContains("timeout")
        || streamTestBlock.contains("deadline")
        || streamTestBlock.contains("streamTask.cancel()")
    XCTAssertTrue(
      boundsStreamTask,
      "PublicAPIIntegrationTests must bound awaiting streamTask.value with a timeout (P2-55)"
    )

    // 3. TransportHardeningTests.swift
    let transportURL = root
      .appendingPathComponent("Tests/TransportHardeningTests/TransportHardeningTests.swift")
    let transportSource = try String(contentsOf: transportURL, encoding: .utf8)
    XCTAssertTrue(
      transportSource.contains("\"TARGET_DATABASE_ID\""),
      "TransportHardeningTests.swift must read TARGET_DATABASE_ID (P2-55)"
    )
  }

  // MARK: - P3-28 & P3-29 (TB-13 / TB-14): Remaining DocC & Style Hygiene

  // EPHEMERAL: DocC check for ListenSource cases and `@available(swift, obsoleted: 1.0)` `_objc*`
  // bridge declarations (P3-28); remove once documented.
  func testP3_28_ListenSourceCasesAndObjCBridgeDeclarationsHaveDocComments() throws {
    let facadeRoot = AuditPaths.swiftRewriteRoot.appendingPathComponent("Sources/FirebaseFirestore")

    let cacheSettingsURL = facadeRoot.appendingPathComponent("CacheSettingsAndIndexManager.swift")
    let cacheLines = try String(contentsOf: cacheSettingsURL, encoding: .utf8)
      .components(separatedBy: .newlines)
    for enumCase in ["case `default`", "case cache"] {
      guard let idx = cacheLines.firstIndex(where: { $0.contains(enumCase) }) else {
        XCTFail("Could not locate `\(enumCase)` in CacheSettingsAndIndexManager.swift")
        continue
      }
      XCTAssertTrue(
        hasDocComment(above: idx, in: cacheLines),
        "ListenSource `\(enumCase)` must have a `///` DocC comment (P3-28)"
      )
    }

    let declKeywordRegex = try NSRegularExpression(pattern: #"\b(func|var|let|init|subscript)\b"#)
    var obsoletedObjCCount = 0
    var undocumentedObjC: [String] = []

    for fileURL in files(under: facadeRoot, extensions: ["swift"]) {
      let content = try String(contentsOf: fileURL, encoding: .utf8)
      let lines = content.components(separatedBy: .newlines)
      let rel = relativePath(fileURL, from: facadeRoot)
      for (idx, line) in lines.enumerated() where line.contains("obsoleted: 1.0") {
        var declIndex: Int?
        let upper = min(idx + 5, lines.count - 1)
        if idx <= upper {
          for j in idx ... upper {
            let candidate = lines[j]
            let range = NSRange(candidate.startIndex ..< candidate.endIndex, in: candidate)
            if declKeywordRegex.firstMatch(in: candidate, range: range) != nil {
              declIndex = j
              break
            }
          }
        }
        guard let foundDeclIdx = declIndex, lines[foundDeclIdx].contains("_objc") else {
          continue
        }
        obsoletedObjCCount += 1
        if !hasDocComment(above: foundDeclIdx, in: lines) {
          let snippet = lines[foundDeclIdx].trimmingCharacters(in: .whitespaces)
          undocumentedObjC.append("\(rel):\(foundDeclIdx + 1): \(snippet)")
        }
      }
    }

    XCTAssertGreaterThan(
      obsoletedObjCCount,
      0,
      "Expected @available(swift, obsoleted: 1.0) _objc* bridge declarations in "
        + "Sources/FirebaseFirestore/"
    )
    XCTAssertTrue(
      undocumentedObjC.isEmpty,
      "All @available(swift, obsoleted: 1.0) _objc* bridge declarations must have `///` DocC "
        + "comments (P3-28; \(undocumentedObjC.count)/\(obsoletedObjCCount) missing, first 15):\n"
        + undocumentedObjC.prefix(15).joined(separator: "\n")
    )
  }

  // EPHEMERAL: Style hygiene check for stale `> 512 B` test comments and `<= 100`-column code
  // lines in `Sources/` (P3-29); remove once Wave 5 polish lands.
  func testP3_29_NoStale512BCommentsAndSourcesCodeLinesWithin100Columns() throws {
    let root = AuditPaths.swiftRewriteRoot

    let waveO3URL = root
      .appendingPathComponent("Tests/TransportHardeningTests/WaveO3CodecAndFilterTests.swift")
    let waveO3Source = try String(contentsOf: waveO3URL, encoding: .utf8)
    XCTAssertFalse(
      waveO3Source.contains("> 512 B") || waveO3Source.contains(">512B"),
      "WaveO3CodecAndFilterTests.swift still contains stale `> 512 B` comments after threshold "
        + "changed to 256 B (P3-29)"
    )

    let sourcesRoot = root.appendingPathComponent("Sources")
    var longCodeLines: [String] = []
    for fileURL in files(under: sourcesRoot, extensions: ["swift"]) {
      let content = try String(contentsOf: fileURL, encoding: .utf8)
      let rel = relativePath(fileURL, from: sourcesRoot)
      var inBlockComment = false
      for (idx, line) in content.components(separatedBy: .newlines).enumerated() {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let startedInBlock = inBlockComment
        _ = stripCommentsAndStrings(from: line, inBlockComment: &inBlockComment)

        guard line.count > 100 else { continue }
        if startedInBlock
          || trimmed.hasPrefix("//")
          || trimmed.hasPrefix("/*")
          || trimmed.hasPrefix("*") {
          continue
        }
        if line.contains("\"") {
          continue
        }
        longCodeLines.append("\(rel):\(idx + 1) (\(line.count) cols): \(trimmed)")
      }
    }
    XCTAssertTrue(
      longCodeLines.isEmpty,
      "Non-comment, non-string code lines in Sources/ must stay <= 100 columns (P3-29; "
        + "\(longCodeLines.count) found):\n\(longCodeLines.joined(separator: "\n"))"
    )
  }

  // EPHEMERAL: Guard for P2-46 (ObjC bridging wrappers in CollectionReference/DocumentReference
  // narrowing static parameter types or documenting the Swift-thunk-trap trade-off in
  // DECISIONS.md).
  func testP2_46_ObjCWrapperParameterTypesOrDecisionsTradeoffDocumented() throws {
    let root = AuditPaths.swiftRewriteRoot
    let decisions = try String(
      contentsOf: root.appendingPathComponent("DECISIONS.md"),
      encoding: .utf8
    )
    let colSource = try String(
      contentsOf: root
        .appendingPathComponent("Sources/FirebaseFirestore/CollectionReference.swift"),
      encoding: .utf8
    )
    let docSource = try String(
      contentsOf: root.appendingPathComponent("Sources/FirebaseFirestore/DocumentReference.swift"),
      encoding: .utf8
    )
    let narrowedInCode =
      !colSource.contains("_ rawData: Any?") && !docSource.contains("_ rawData: Any?")
    let documentedInDecisions =
      decisions.contains("id _Nullable")
        || decisions.contains("_objcSetData")
        || decisions.contains("NSDictionary")
        || decisions.contains("P2-46")
    XCTAssertTrue(
      narrowedInCode || documentedInDecisions,
      "CollectionReference/DocumentReference ObjC wrappers must either narrow rawData to "
        + "NSDictionary? or explicitly document the Swift-thunk-trap trade-off in DECISIONS.md "
        + "(P2-46)"
    )
  }

  // EPHEMERAL: Guard for P3-22 (standalone `!canImport(FirebaseCore)` `Timestamp(date:)` clamping
  // divergence documented in DECISIONS.md).
  func testP3_22_StandaloneTimestampClampingDocumentedInDecisions() throws {
    let decisions = try String(
      contentsOf: AuditPaths.swiftRewriteRoot.appendingPathComponent("DECISIONS.md"),
      encoding: .utf8
    )
    XCTAssertTrue(
      decisions.contains("Timestamp(date:)"),
      "DECISIONS.md must explicitly document standalone `!canImport(FirebaseCore)` "
        + "`Timestamp(date:)` clamping divergence from `FirebaseCore.Timestamp` (P3-22)"
    )
  }

  // EPHEMERAL: Guard for P3-23 (public API audit: remove `@discardableResult` from async
  // `getDocument`/`getDocuments`, accurate `UncheckedSendableBox` SAFETY comment, and audit
  // `DocumentSnapshot.firestore` / `GeoPoint.compare(_:)`).
  func testP3_23_PublicAPIAuditNoDiscardableResultOnAsyncGetsAndAccurateSafetyComment() throws {
    let root = AuditPaths.swiftRewriteRoot
    let docSource = try String(
      contentsOf: root.appendingPathComponent("Sources/FirebaseFirestore/DocumentReference.swift"),
      encoding: .utf8
    )
    let queryExecSource = try String(
      contentsOf: root.appendingPathComponent("Sources/FirebaseFirestore/Query+Execution.swift"),
      encoding: .utf8
    )
    let valueTypesSource = try String(
      contentsOf: root
        .appendingPathComponent("Sources/FirebaseFirestore/FirestoreValueTypes.swift"),
      encoding: .utf8
    )
    let snapshotsSource = try String(
      contentsOf: root.appendingPathComponent("Sources/FirebaseFirestore/Snapshots.swift"),
      encoding: .utf8
    )
    let decisions = try String(
      contentsOf: root.appendingPathComponent("DECISIONS.md"),
      encoding: .utf8
    )

    XCTAssertFalse(
      docSource.contains("@discardableResult\n  public func getDocument(")
        || docSource.contains("@discardableResult\n  open func getDocument("),
      "Async DocumentReference.getDocument(source:) must not be @discardableResult (P3-23)"
    )
    XCTAssertFalse(
      queryExecSource.contains("@discardableResult\n  func getDocuments(")
        || queryExecSource.contains("@discardableResult\n  public func getDocuments(")
        || queryExecSource.contains("@discardableResult\n  open func getDocuments("),
      "Async Query.getDocuments(source:) must not be @discardableResult (P3-23)"
    )
    let auditedSnapshotsFirestore =
      !snapshotsSource.contains("public let firestore: Firestore")
        || decisions.contains("DocumentSnapshot.firestore")
    XCTAssertTrue(
      auditedSnapshotsFirestore,
      "DocumentSnapshot.firestore must either be internal or documented in DECISIONS.md (P3-23)"
    )
    let auditedGeoPointCompare =
      !valueTypesSource.contains("public func compare(_ other: GeoPoint)")
        || decisions.contains("GeoPoint.compare")
    XCTAssertTrue(
      auditedGeoPointCompare,
      "GeoPoint.compare(_:) must either be internal/removed or documented in DECISIONS.md (P3-23)"
    )
    XCTAssertFalse(
      valueTypesSource.contains("defensively copy mutable Foundation collections"),
      "UncheckedSendableBox SAFETY comment must accurately describe its actual callers (P3-23)"
    )
  }

  // EPHEMERAL: Guard for P3-25 (document Codable strategy enum divergence from
  // `FirebaseDataEncoder`/`Decoder` in DECISIONS.md).
  func testP3_25_CodableStrategyDivergenceDocumentedInDecisions() throws {
    let decisions = try String(
      contentsOf: AuditPaths.swiftRewriteRoot.appendingPathComponent("DECISIONS.md"),
      encoding: .utf8
    )
    XCTAssertTrue(
      decisions.contains("FirebaseDataEncoder") || decisions.contains("KeyEncodingStrategy"),
      "DECISIONS.md must document Firestore.Encoder/Decoder strategy enum divergence from "
        + "FirebaseDataEncoder/Decoder (P3-25)"
    )
  }
}
