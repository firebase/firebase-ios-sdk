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

internal import FirestoreCore
internal import FirestoreTransport
import Foundation

// MARK: - Index Configuration, Emulator, Host Parsing & Persistence Paths

public extension Firestore {
  /// Configures indexing for local query execution from a JSON string. Any previous index
  /// configuration is overridden.
  @available(
    *, deprecated,
    message:
    "Instead of creating cache indexes manually, consider using `PersistentCacheIndexManager.enableIndexAutoCreation()` to let the SDK decide whether to create cache indexes for queries running locally."
  )
  @objc(setIndexConfigurationFromJSON:completion:)
  func setIndexConfiguration(_ json: String,
                             completion: ((Error?) -> Void)? = nil) {
    verifyNotTerminated()
    let selfRef = self
    let completionBox = completion.map(UncheckedSendableBox.init)
    enqueueOperation {
      do {
        try await selfRef.applyIndexConfigurationJSON(json)
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(nil)
          }
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(mapped)
          }
        }
      }
    }
  }

  /// Configures indexing for local query execution from a JSON string. Any previous index
  /// configuration is overridden.
  @available(
    *, deprecated,
    message:
    "Instead of creating cache indexes manually, consider using `PersistentCacheIndexManager.enableIndexAutoCreation()` to let the SDK decide whether to create cache indexes for queries running locally."
  )
  func setIndexConfiguration(_ json: String) async throws {
    await drainPendingOperations()
    do {
      try await applyIndexConfigurationJSON(json)
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  /// Configures indexing for local query execution from an input stream. Any previous index
  /// configuration is overridden.
  @available(
    *, deprecated,
    message:
    "Instead of creating cache indexes manually, consider using `PersistentCacheIndexManager.enableIndexAutoCreation()` to let the SDK decide whether to create cache indexes for queries running locally."
  )
  @objc(setIndexConfigurationFromStream:completion:)
  func setIndexConfiguration(_ stream: InputStream,
                             completion: ((Error?) -> Void)? = nil) {
    verifyNotTerminated()
    let selfRef = self
    let streamBox = UncheckedSendableBox(value: stream)
    let completionBox = completion.map(UncheckedSendableBox.init)
    enqueueOperation {
      do {
        let data = try await Self.readAllStreamBytesAsync(from: streamBox.value)
        guard let json = String(data: data, encoding: .utf8) else {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Failed to decode index configuration stream as UTF-8."
          )
        }
        try await selfRef.applyIndexConfigurationJSON(json)
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(nil)
          }
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        if let completionBox {
          selfRef.dispatchUserCallback {
            completionBox.value(mapped)
          }
        }
      }
    }
  }

  /// Configures indexing for local query execution from an input stream. Any previous index
  /// configuration is overridden.
  @available(
    *, deprecated,
    message:
    "Instead of creating cache indexes manually, consider using `PersistentCacheIndexManager.enableIndexAutoCreation()` to let the SDK decide whether to create cache indexes for queries running locally."
  )
  func setIndexConfiguration(_ stream: InputStream) async throws {
    markStarted()
    await drainPendingOperations()
    let data = try await Self.readAllStreamBytesAsync(from: stream)
    guard let json = String(data: data, encoding: .utf8) else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Failed to decode index configuration stream as UTF-8."
      )
    }
    do {
      try await applyIndexConfigurationJSON(json)
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  private func applyIndexConfigurationJSON(_ json: String) async throws {
    let usesPersistent: Bool = {
      lock.lock()
      defer { lock.unlock() }
      return _settings.usesPersistentCache
    }()
    let engine = try ensureEngine()
    guard usesPersistent else {
      return
    }
    let indexes = try Self.parseIndexConfigurationJSON(json)
    try await engine.configureCompositeIndexes(indexes)
  }

  private static func parseIndexConfigurationJSON(_ json: String) throws -> [FieldIndex] {
    guard let data = json.data(using: .utf8) else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Failed to parse index configuration JSON as UTF-8."
      )
    }
    let parsedAny: Any
    do {
      parsedAny = try JSONSerialization.jsonObject(with: data, options: [])
    } catch {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Failed to parse index configuration JSON: \(error.localizedDescription)"
      )
    }
    guard let root = parsedAny as? [String: Any] else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid index configuration JSON: expected a JSON object."
      )
    }
    guard let rawIndexesValue = root["indexes"] else {
      return []
    }
    guard let rawIndexes = rawIndexesValue as? [[String: Any]] else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid index configuration JSON: 'indexes' must be an array of objects."
      )
    }
    return try rawIndexes.map(Self.parseIndexEntry)
  }

  private static func parseIndexEntry(_ entry: [String: Any]) throws -> FieldIndex {
    guard let collectionGroup = entry["collectionGroup"] as? String,
          !collectionGroup.isEmpty,
          let rawFields = entry["fields"] as? [[String: Any]],
          !rawFields.isEmpty
    else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid index entry in index configuration JSON."
      )
    }
    var segments: [FieldIndexSegment] = []
    segments.reserveCapacity(rawFields.count)
    for field in rawFields {
      guard let pathStr = field["fieldPath"] as? String, !pathStr.isEmpty else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "Invalid index field entry: missing 'fieldPath'."
        )
      }
      let fp = try FirestoreCore.FieldPath.parseServerFormat(pathStr)
      if let arrCfg = field["arrayConfig"] as? String {
        guard arrCfg == "CONTAINS" else {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Unsupported index arrayConfig '\(arrCfg)'."
          )
        }
        segments.append(FieldIndexSegment(fieldPath: fp, kind: .contains))
      } else if let order = field["order"] as? String {
        switch order {
        case "ASCENDING":
          segments.append(FieldIndexSegment(fieldPath: fp, kind: .ascending))
        case "DESCENDING":
          segments.append(FieldIndexSegment(fieldPath: fp, kind: .descending))
        default:
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Unsupported index field order '\(order)'."
          )
        }
      } else {
        segments.append(FieldIndexSegment(fieldPath: fp, kind: .descending))
      }
    }
    return FieldIndex(collectionGroup: collectionGroup, segments: segments)
  }

  /// Configures Firestore to connect to a local emulator host and port instead of the default
  /// backend.
  func useEmulator(withHost host: String, port: Int) {
    if host.isEmpty {
      throwInvalidArgument("Host cannot be nil or empty.")
    }
    if port <= 0 || port > Int(UInt16.max) {
      throwInvalidArgument("Port must be between 1 and \(UInt16.max).")
    }
    let formattedHost =
      (host.contains(":") && !host.hasPrefix("[")) ? "[\(host)]:\(port)" : "\(host):\(port)"
    lock.lock()
    let alreadyStarted =
      (_engine != nil || _started || _initializingEngine || _terminated || _terminating)
    if !alreadyStarted {
      _settings.host = formattedHost
      _settings.isSSLEnabled = false
    }
    lock.unlock()
    if alreadyStarted {
      throwIllegalState(
        "Cannot call useEmulator(withHost:port:) after Firestore has already been started."
      )
    }
  }

  /// Objective-C bridge for `useEmulator(withHost:port:)` validating non-nil `host`.
  @available(swift, obsoleted: 1.0)
  @objc(useEmulatorWithHost:port:)
  func _objcUseEmulator(withHost host: String?, port: Int) {
    guard let host else {
      throwInvalidArgument("Host cannot be nil or empty.")
    }
    useEmulator(withHost: host, port: port)
  }

  internal static func preparePersistenceDirectories(for fileURL: URL, customRoot: URL?) throws {
    var parentDir = fileURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
    var resourceValues = URLResourceValues()
    resourceValues.isExcludedFromBackup = true
    try? parentDir.setResourceValues(resourceValues)
    if customRoot == nil {
      // Also exclude the `firestore` root directory from iCloud backup.
      var firestoreRoot = parentDir
      for _ in 0 ..< 4 {
        firestoreRoot = firestoreRoot.deletingLastPathComponent()
      }
      if firestoreRoot.lastPathComponent == "firestore" {
        try? firestoreRoot.setResourceValues(resourceValues)
      }
    }
  }

  internal static func sanitizePathComponent(_ raw: String) -> String {
    if raw.isEmpty {
      return "%00"
    }
    if raw == "." {
      return "%2E"
    }
    if raw == ".." {
      return "%2E%2E"
    }
    let hexDigits = Array("0123456789ABCDEF")
    var out = ""
    out.reserveCapacity(raw.utf8.count)
    for byte in raw.utf8 {
      let isAlphaNum =
        (byte >= 0x30 && byte <= 0x39)
          || (byte >= 0x41 && byte <= 0x5A)
          || (byte >= 0x61 && byte <= 0x7A)
      let isSafePunct =
        byte == 0x2D || byte == 0x5F || byte == 0x2E || byte == 0x28 || byte == 0x29
      if isAlphaNum || isSafePunct {
        out.append(Character(UnicodeScalar(byte)))
      } else {
        out.append("%")
        out.append(hexDigits[Int(byte >> 4)])
        out.append(hexDigits[Int(byte & 0x0F)])
      }
    }
    return out
  }

  /// Path 3A beta persistence isolation:
  /// `Library/Application
  /// Support/firestore/<sanitizedAppName>/<projectID>/<databaseID>/sqlite_beta/main.sqlite3`
  /// (or `Library/Caches/...` on tvOS). Leaves any shipping `13.3.0` LevelDB `main/` directory
  /// untouched for safe downgrade.
  internal func resolvePersistenceFileURLLocked() -> URL {
    if let customDir = _settings.persistenceDirectoryURL {
      let safeName =
        "\(Self.sanitizePathComponent(persistenceKey))@\(Self.sanitizePathComponent(databaseID.projectID))@\(Self.sanitizePathComponent(databaseID.databaseID))"
      return customDir.appendingPathComponent("\(safeName).sqlite3")
    }
    #if os(tvOS)
      let baseDir =
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
          ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
          .appendingPathComponent("Library/Caches", isDirectory: true)
    #else
      let baseDir =
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
          ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
          .appendingPathComponent("Library/Application Support", isDirectory: true)
    #endif
    return baseDir
      .appendingPathComponent("firestore", isDirectory: true)
      .appendingPathComponent(Self.sanitizePathComponent(persistenceKey), isDirectory: true)
      .appendingPathComponent(Self.sanitizePathComponent(databaseID.projectID), isDirectory: true)
      .appendingPathComponent(Self.sanitizePathComponent(databaseID.databaseID), isDirectory: true)
      .appendingPathComponent("sqlite_beta", isDirectory: true)
      .appendingPathComponent("main.sqlite3")
  }

  internal static func parseHostAndPort(_ rawHost: String,
                                        defaultPort: UInt16) -> (String, UInt16) {
    if rawHost.hasPrefix("["), let closeBracket = rawHost.firstIndex(of: "]") {
      let hostStart = rawHost.index(after: rawHost.startIndex)
      let host = String(rawHost[hostStart ..< closeBracket])
      let afterBracket = rawHost.index(after: closeBracket)
      if afterBracket < rawHost.endIndex, rawHost[afterBracket] == ":" {
        let portStart = rawHost.index(after: afterBracket)
        if let port = UInt16(rawHost[portStart...]) {
          return (host, port)
        }
      }
      return (host, defaultPort)
    }
    if let firstColon = rawHost.firstIndex(of: ":"), let lastColon = rawHost.lastIndex(of: ":") {
      if firstColon != lastColon {
        return (rawHost, defaultPort)
      }
      if let port = UInt16(rawHost[rawHost.index(after: lastColon)...]) {
        return (String(rawHost[..<lastColon]), port)
      }
    }
    return (rawHost, defaultPort)
  }
}
