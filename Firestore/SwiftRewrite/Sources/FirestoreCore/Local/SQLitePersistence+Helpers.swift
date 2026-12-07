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

// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/leveldb_persistence.{h,cc}
//   Android: firebase-firestore/.../local/SQLitePersistence.java, EncodedPath.java
//   Web:     packages/firestore/src/local/indexeddb_persistence.ts
// Swift divergence: extracts `SQLiteError`, `EncodedPath`, and explicit-length UTF-8/BLOB
// binding and stepping helpers into a companion file to keep `SQLitePersistence.swift` concise.

import Foundation
import SQLite3

/// Errors raised by `SQLitePersistence` and SQLite-backed caches.
public enum SQLiteError: Error, Sendable, Equatable {
  case openFailed(code: Int32, message: String)
  case execFailed(code: Int32, message: String, sql: String)
  case prepareFailed(code: Int32, message: String, sql: String)
  case bindFailed(code: Int32, message: String, index: Int32)
  case stepFailed(code: Int32, message: String)
  case walNotEnabled(actual: String)
  case invalidEncodedPath(String)
  case unsupportedSchemaVersion(existing: Int32, supported: Int32)
}

/// Firestore SQLite EncodedPath helper matching Android `EncodedPath.java:78-208`.
/// Escapes `0x01` -> `0x01 0x11`, `0x00` -> `0x01 0x10`, separates segments with `0x01 0x01`,
/// and always terminates with `0x01 0x01` (including for `ResourcePath([])`).
public enum EncodedPath {
  private static let escapeByte: UInt8 = 0x01
  private static let encodedNullByte: UInt8 = 0x10
  private static let encodedEscapeByte: UInt8 = 0x11
  private static let encodedSeparatorByte: UInt8 = 0x01

  /// Encodes `path` into the order-preserving Firestore SQLite `EncodedPath` representation.
  public static func encode(_ path: ResourcePath) -> String {
    if path.segments.isEmpty {
      return "\u{01}\u{01}"
    }
    var bytes: [UInt8] = []
    var totalLen = 0
    for segment in path.segments {
      totalLen += segment.utf8.count + 2
    }
    bytes.reserveCapacity(totalLen)
    for segment in path.segments {
      for b in segment.utf8 {
        if b == escapeByte {
          bytes.append(escapeByte)
          bytes.append(encodedEscapeByte)
        } else if b == 0x00 {
          bytes.append(escapeByte)
          bytes.append(encodedNullByte)
        } else {
          bytes.append(b)
        }
      }
      bytes.append(escapeByte)
      bytes.append(encodedSeparatorByte)
    }
    return String(decoding: bytes, as: UTF8.self)
  }

  /// Decodes an `EncodedPath` string back into a `ResourcePath`, throwing
  /// `SQLiteError.invalidEncodedPath` if escape sequences or trailing separators are malformed.
  public static func decode(_ encoded: String) throws -> ResourcePath {
    if let result = try encoded.utf8.withContiguousStorageIfAvailable({ buf in
      try decodeUTF8(buf)
    }) {
      return result
    }
    let arr = Array(encoded.utf8)
    return try arr.withUnsafeBufferPointer { try decodeUTF8($0) }
  }

  // SAFETY: `buf` is a caller-borrowed UTF-8 byte span valid for this synchronous call.
  static func decodeUTF8(_ buf: UnsafeBufferPointer<UInt8>) throws -> ResourcePath {
    let count = buf.count
    guard count >= 2,
          buf[count - 2] == escapeByte,
          buf[count - 1] == encodedSeparatorByte
    else {
      throw SQLiteError.invalidEncodedPath("Missing trailing separator")
    }
    if count == 2 {
      return ResourcePath([])
    }
    var segments: [String] = []
    segments.reserveCapacity(4)
    var segStart = 0
    var scratch: [UInt8] = []
    var hasEscape = false
    var i = 0
    while i < count {
      let b = buf[i]
      if b == escapeByte {
        guard i + 1 < count else {
          throw SQLiteError.invalidEncodedPath("Truncated escape sequence")
        }
        let next = buf[i + 1]
        if next == encodedSeparatorByte {
          if hasEscape {
            if i > segStart {
              // SAFETY: `segStart..<i` is bounded inside `buf` (`0 <= segStart < i < count`).
              scratch.append(contentsOf: UnsafeBufferPointer(rebasing: buf[segStart ..< i]))
            }
            segments.append(String(decoding: scratch, as: UTF8.self))
            scratch.removeAll(keepingCapacity: true)
            hasEscape = false
          } else {
            // SAFETY: `segStart..<i` is bounded inside `buf` (`0 <= segStart <= i < count`).
            let slice = UnsafeBufferPointer(rebasing: buf[segStart ..< i])
            segments.append(String(decoding: slice, as: UTF8.self))
          }
          i &+= 2
          segStart = i
        } else if next == encodedEscapeByte || next == encodedNullByte {
          if !hasEscape {
            hasEscape = true
            scratch.removeAll(keepingCapacity: true)
          }
          if i > segStart {
            // SAFETY: `segStart..<i` is bounded inside `buf` (`0 <= segStart < i < count`).
            scratch.append(contentsOf: UnsafeBufferPointer(rebasing: buf[segStart ..< i]))
          }
          scratch.append(next == encodedEscapeByte ? escapeByte : 0x00)
          i &+= 2
          segStart = i
        } else {
          throw SQLiteError.invalidEncodedPath("Unknown escape code: \(next)")
        }
      } else {
        i &+= 1
      }
    }
    return ResourcePath(segments)
  }

  /// Fast path for `getDocumentsInCollection`: decodes only the final document ID segment when
  /// the encoded path begins with the known encoded collection prefix.
  // SAFETY: `buf` is a caller-borrowed UTF-8 byte span valid for this synchronous call.
  static func decodeDocumentKey(_ buf: UnsafeBufferPointer<UInt8>,
                                knownCollectionPrefixUTF8 prefixLen: Int,
                                parentSegments: [String]) throws -> DocumentKey {
    let count = buf.count
    if count >= prefixLen + 2,
       buf[count - 2] == escapeByte,
       buf[count - 1] == encodedSeparatorByte {
      let tailStart = prefixLen
      let tailEnd = count - 2
      var needsUnescape = false
      var i = tailStart
      while i < tailEnd {
        if buf[i] == escapeByte {
          needsUnescape = true
          break
        }
        i &+= 1
      }
      if !needsUnescape {
        // SAFETY: `tailStart..<tailEnd` is within `0..<count` because `count >= prefixLen + 2`.
        let tailSlice = UnsafeBufferPointer(rebasing: buf[tailStart ..< tailEnd])
        let docID = String(decoding: tailSlice, as: UTF8.self)
        var segs = parentSegments
        segs.append(docID)
        return DocumentKey(path: ResourcePath(segs))
      }
    }
    return try DocumentKey(path: decodeUTF8(buf))
  }

  /// Computes the exclusive upper bound for prefix range queries on non-empty encoded paths.
  public static func prefixSuccessor(_ encoded: String) throws -> String {
    var bytes = Array(encoded.utf8)
    guard bytes.count >= 2,
          bytes[bytes.count - 2] == escapeByte,
          bytes[bytes.count - 1] == encodedSeparatorByte
    else {
      throw SQLiteError.invalidEncodedPath("EncodedPath must end with separator 0x01 0x01")
    }
    guard bytes.count > 2 else {
      throw SQLiteError.invalidEncodedPath("Cannot compute prefixSuccessor of empty root path")
    }
    bytes[bytes.count - 1] = 0x02
    return String(decoding: bytes, as: UTF8.self)
  }
}

// MARK: - Explicit-Length UTF-8, BLOB, and Step Helpers

extension SQLitePersistence {
  @inline(__always)
  private static func checkBind(_ rc: Int32, stmt: OpaquePointer, index: Int32) throws {
    guard rc == SQLITE_OK else {
      let msg = sqlite3_db_handle(stmt).map { String(cString: sqlite3_errmsg($0)) }
        ?? "SQLite bind failed"
      throw SQLiteError.bindFailed(code: rc, message: msg, index: index)
    }
  }

  /// Binds a 32-bit signed integer parameter and throws `SQLiteError.bindFailed` on error.
  @inline(__always)
  static func bindInt(_ stmt: OpaquePointer, index: Int32, _ value: Int32) throws {
    try checkBind(sqlite3_bind_int(stmt, index, value), stmt: stmt, index: index)
  }

  /// Binds a 64-bit signed integer parameter and throws `SQLiteError.bindFailed` on error.
  @inline(__always)
  static func bindInt64(_ stmt: OpaquePointer, index: Int32, _ value: Int64) throws {
    try checkBind(sqlite3_bind_int64(stmt, index, value), stmt: stmt, index: index)
  }

  /// Binds a UTF-8 string using its exact byte length so embedded NUL (`\u{0000}`) bytes are
  /// preserved verbatim rather than truncated at the first NUL byte.
  @inline(__always)
  static func bindUTF8(_ stmt: OpaquePointer, index: Int32, _ value: String) throws {
    if value.isEmpty {
      try checkBind(
        sqlite3_bind_text(stmt, index, "", 0, staticDestructor),
        stmt: stmt,
        index: index
      )
      return
    }
    let bound: Bool? = try value.utf8.withContiguousStorageIfAvailable { buf in
      guard let base = buf.baseAddress else { return false }
      guard let byteCount = Int32(exactly: buf.count) else {
        throw SQLiteError.bindFailed(
          code: SQLITE_TOOBIG,
          message: "UTF-8 bind length \(buf.count) exceeds Int32.max",
          index: index
        )
      }
      // SAFETY: `base` points to `buf.count` valid UTF-8 bytes for the duration of this closure;
      // `transientDestructor` instructs SQLite to copy the bytes immediately before returning.
      let rawPtr = UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self)
      let rc = sqlite3_bind_text(stmt, index, rawPtr, byteCount, transientDestructor)
      try checkBind(rc, stmt: stmt, index: index)
      return true
    }
    if bound != true {
      let bytes = Array(value.utf8)
      try bytes.withUnsafeBufferPointer { buf in
        guard let base = buf.baseAddress else { return }
        guard let byteCount = Int32(exactly: buf.count) else {
          throw SQLiteError.bindFailed(
            code: SQLITE_TOOBIG,
            message: "UTF-8 bind length \(buf.count) exceeds Int32.max",
            index: index
          )
        }
        // SAFETY: `base` points to `buf.count` bytes in `bytes`; `transientDestructor` copies
        // them before returning.
        let rawPtr = UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self)
        let rc = sqlite3_bind_text(stmt, index, rawPtr, byteCount, transientDestructor)
        try checkBind(rc, stmt: stmt, index: index)
      }
    }
  }

  /// Binds a `Data` BLOB using `sqlite3_bind_zeroblob` for empty data and `transientDestructor`
  /// for non-empty data so SQLite never binds `SQLITE_NULL` for empty BLOBs.
  @inline(__always)
  static func bindBlob(_ stmt: OpaquePointer, index: Int32, _ value: Data) throws {
    if value.isEmpty {
      try checkBind(sqlite3_bind_zeroblob(stmt, index, 0), stmt: stmt, index: index)
      return
    }
    try value.withUnsafeBytes { raw in
      guard let byteCount = Int32(exactly: raw.count) else {
        throw SQLiteError.bindFailed(
          code: SQLITE_TOOBIG,
          message: "BLOB bind length \(raw.count) exceeds Int32.max",
          index: index
        )
      }
      let rc = sqlite3_bind_blob(stmt, index, raw.baseAddress, byteCount, transientDestructor)
      try checkBind(rc, stmt: stmt, index: index)
    }
  }

  /// Binds a `Data` BLOB with `staticDestructor` for the duration of `body` to avoid copying
  /// multi-KB document payloads, clearing the binding via `sqlite3_bind_null` in `defer` before
  /// leaving `withUnsafeBytes` so SQLite never retains a dangling pointer.
  @inline(__always)
  static func withStaticBlob<R>(_ stmt: OpaquePointer,
                                index: Int32,
                                _ value: Data,
                                _ body: () throws -> R) throws -> R {
    if value.isEmpty {
      try checkBind(sqlite3_bind_zeroblob(stmt, index, 0), stmt: stmt, index: index)
      defer { _ = sqlite3_bind_null(stmt, index) }
      return try body()
    }
    return try value.withUnsafeBytes { raw in
      guard let byteCount = Int32(exactly: raw.count) else {
        throw SQLiteError.bindFailed(
          code: SQLITE_TOOBIG,
          message: "Static BLOB bind length \(raw.count) exceeds Int32.max",
          index: index
        )
      }
      let rc = sqlite3_bind_blob(stmt, index, raw.baseAddress, byteCount, staticDestructor)
      try checkBind(rc, stmt: stmt, index: index)
      defer { _ = sqlite3_bind_null(stmt, index) }
      return try body()
    }
  }

  /// Reads a TEXT column by calling `sqlite3_column_text` before `sqlite3_column_bytes` per the
  /// SQLite C API contract, preserving embedded NUL bytes and surfacing `SQLITE_NOMEM` errors.
  @inline(__always)
  static func columnUTF8(_ stmt: OpaquePointer, index: Int32) throws -> String? {
    guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
    let ptr = sqlite3_column_text(stmt, index)
    let byteCount = Int(sqlite3_column_bytes(stmt, index))
    if let ptr {
      if byteCount == 0 { return "" }
      // SAFETY: SQLite keeps `ptr` valid for `byteCount` bytes until the next step or reset.
      return String(decoding: UnsafeBufferPointer(start: ptr, count: byteCount), as: UTF8.self)
    }
    let db = sqlite3_db_handle(stmt)
    if byteCount == 0 {
      if let db, sqlite3_errcode(db) == SQLITE_NOMEM {
        throw SQLiteError.stepFailed(
          code: SQLITE_NOMEM,
          message: String(cString: sqlite3_errmsg(db))
        )
      }
      return ""
    }
    let code = db.map { sqlite3_errcode($0) } ?? SQLITE_NOMEM
    let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite column_text failed"
    throw SQLiteError.stepFailed(code: code, message: msg)
  }

  /// Reads a BLOB column by calling `sqlite3_column_blob` before `sqlite3_column_bytes`, returning
  /// `Data()` for zero-byte BLOBs, `nil` for `SQLITE_NULL`, and throwing on OOM allocation errors.
  @inline(__always)
  static func columnBlob(_ stmt: OpaquePointer, index: Int32) throws -> Data? {
    guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
    let ptr = sqlite3_column_blob(stmt, index)
    let byteCount = Int(sqlite3_column_bytes(stmt, index))
    if let ptr {
      if byteCount == 0 { return Data() }
      return Data(bytes: ptr, count: byteCount)
    }
    let db = sqlite3_db_handle(stmt)
    if byteCount == 0 {
      if let db, sqlite3_errcode(db) == SQLITE_NOMEM {
        throw SQLiteError.stepFailed(
          code: SQLITE_NOMEM,
          message: String(cString: sqlite3_errmsg(db))
        )
      }
      return Data()
    }
    let code = db.map { sqlite3_errcode($0) } ?? SQLITE_NOMEM
    let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite column_blob failed"
    throw SQLiteError.stepFailed(code: code, message: msg)
  }

  /// Steps a statement expected to complete with `SQLITE_DONE`, throwing on any SQLite error.
  @inline(__always)
  func stepDone(_ stmt: OpaquePointer, isWrite: Bool = true) throws {
    let rc = sqlite3_step(stmt)
    guard rc == SQLITE_DONE else {
      let msg = rawDB.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite step failed"
      throw SQLiteError.stepFailed(code: rc, message: msg)
    }
    if isWrite {
      ensureSidecarsExcludedFromBackupIfNeeded()
    }
  }

  /// Steps a single-row query statement, returning `true` for `SQLITE_ROW`, `false` for
  /// `SQLITE_DONE`, and throwing `SQLiteError.stepFailed` for any error status.
  @inline(__always)
  func stepRow(_ stmt: OpaquePointer) throws -> Bool {
    let rc = sqlite3_step(stmt)
    if rc == SQLITE_ROW { return true }
    if rc == SQLITE_DONE { return false }
    let msg = rawDB.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite step failed"
    throw SQLiteError.stepFailed(code: rc, message: msg)
  }

  /// Steps through all result rows of a statement, invoking `onRow` for each `SQLITE_ROW` and
  /// throwing `SQLiteError.stepFailed` if iteration terminates with anything other than
  /// `SQLITE_DONE`.
  @inline(__always)
  func stepRows(_ stmt: OpaquePointer, _ onRow: () throws -> Void) throws {
    while true {
      let rc = sqlite3_step(stmt)
      if rc == SQLITE_ROW {
        try onRow()
      } else if rc == SQLITE_DONE {
        return
      } else {
        let msg = rawDB.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite step failed"
        throw SQLiteError.stepFailed(code: rc, message: msg)
      }
    }
  }
}
