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

import Darwin
import FirestoreCore
import Foundation

/// Minimal macOS 10.15+ / iOS 15+ lock-protected box for test callbacks.
// SAFETY: All reads and writes to `value` are serialized by `lock`.
final class TestLockBox<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Value

  init(_ value: Value) {
    self.value = value
  }

  func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
    lock.lock()
    defer { lock.unlock() }
    return try body(&value)
  }
}

/// Fixed oracle root resolver. Intentionally does NOT honor environment variable overrides
/// so an autonomous coding agent cannot redirect oracle paths to fake fixtures.
enum OraclePaths {
  static var testsDir: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent() // CoreOracleTests
  }

  static var firestoreRoot: URL {
    testsDir
      .deletingLastPathComponent() // Tests
      .deletingLastPathComponent() // SwiftRewrite
      .deletingLastPathComponent() // Firestore
  }

  static var fixturesDir: URL {
    testsDir.appendingPathComponent("Fixtures", isDirectory: true)
  }

  static var bloomGoldensDir: URL {
    firestoreRoot.appendingPathComponent(
      "core/test/unit/remote/bloom_filter_golden_test_data",
      isDirectory: true
    )
  }

  static var specJSONDir: URL {
    firestoreRoot.appendingPathComponent("Example/Tests/SpecTests/json", isDirectory: true)
  }

  static var cppDiffDir: URL {
    fixturesDir
  }

  static var hpackVectorsFile: URL {
    fixturesDir.appendingPathComponent("rfc7541_vectors.json")
  }

  static var serializerGoldensFile: URL {
    fixturesDir.appendingPathComponent("serializer_goldens.json")
  }

  static var http2FaultServerSourceDir: URL {
    fixturesDir.appendingPathComponent("http2-fault-server", isDirectory: true)
  }
}

enum OracleCodecError: Error {
  case invalidValue(String)
  case invalidHex(String)
  case invalidUTF8(String)
}

/// Strict canonical JSON encoder/decoder matching `cpp-diff-oracle/main.cc`.
/// Uses the POSIX `"C"` numeric locale for floating-point formatting and throws on any malformed
/// data.
enum DiffOracleCodec {
  private static func formatCppDouble(_ d: Double) -> String {
    var buf = [CChar](repeating: 0, count: 64)
    let cLocale = newlocale(LC_NUMERIC_MASK, "C", nil)
    defer {
      if let cLocale {
        freelocale(cLocale)
      }
    }
    let previousLocale = cLocale.flatMap { uselocale($0) }
    defer {
      if let previousLocale {
        _ = uselocale(previousLocale)
      }
    }
    let len = withVaList([d]) { vsnprintf(&buf, buf.count, "%.17g", $0) }
    let clamped = max(0, min(buf.count - 1, Int(len)))
    let bytes = buf.prefix(clamped).map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
  }

  static func decodeValue(_ raw: Any) throws -> FirestoreValue {
    guard let dict = raw as? NSDictionary, let tag = dict["t"] as? String else {
      throw OracleCodecError.invalidValue("Invalid value object: \(raw)")
    }
    switch tag {
    case "null":
      return .null
    case "bool":
      guard let b = dict["v"] as? Bool else {
        throw OracleCodecError.invalidValue("Missing bool value")
      }
      return .boolean(b)
    case "int":
      guard let n = dict["v"] as? NSNumber else {
        throw OracleCodecError.invalidValue("Missing int value")
      }
      return .integer(n.int64Value)
    case "double":
      if let s = dict["v"] as? String {
        switch s {
        case "NaN": return .double(.nan)
        case "Inf": return .double(.infinity)
        case "-Inf": return .double(-.infinity)
        case "-0.0": return .double(-0.0)
        default:
          guard let d = Double(s) else {
            throw OracleCodecError.invalidValue("Invalid double string: \(s)")
          }
          return .double(d)
        }
      }
      if let n = dict["v"] as? NSNumber {
        return .double(n.doubleValue)
      }
      throw OracleCodecError.invalidValue("Missing double value")
    case "ts":
      guard let sec = (dict["s"] as? NSNumber)?.int64Value,
            let nanos = (dict["n"] as? NSNumber)?.int32Value
      else {
        throw OracleCodecError.invalidValue("Missing timestamp seconds/nanos")
      }
      return .timestamp(Timestamp(seconds: sec, nanoseconds: nanos))
    case "str":
      if let hex = dict["hex"] as? String {
        let bytes = try decodeHex(hex)
        guard let decoded = String(bytes: bytes, encoding: .utf8) else {
          throw OracleCodecError.invalidUTF8(hex)
        }
        return .string(decoded)
      }
      guard let s = dict["v"] as? String else {
        throw OracleCodecError.invalidValue("Missing string value")
      }
      return .string(s)
    case "bytes":
      guard let hex = dict["hex"] as? String else {
        throw OracleCodecError.invalidValue("Missing bytes hex")
      }
      return try .bytes(Data(decodeHex(hex)))
    case "ref":
      guard let full = dict["v"] as? String else {
        throw OracleCodecError.invalidValue("Missing ref path")
      }
      let parts = full.split(separator: "/").map(String.init)
      guard parts.count >= 6, parts[0] == "projects", parts[2] == "databases",
            parts[4] == "documents" else {
        throw OracleCodecError.invalidValue("Malformed ref path: \(full)")
      }
      let dbID = DatabaseID(projectID: parts[1], databaseID: parts[3])
      let key = DocumentKey(path: ResourcePath(Array(parts[5...])))
      return .reference(DocumentReferenceValue(databaseID: dbID, key: key))
    case "geo":
      guard let lat = (dict["lat"] as? NSNumber)?.doubleValue,
            let lng = (dict["lng"] as? NSNumber)?.doubleValue
      else {
        throw OracleCodecError.invalidValue("Missing geo lat/lng")
      }
      return .geoPoint(GeoPoint(latitude: lat, longitude: lng))
    case "arr":
      guard let items = dict["v"] as? [Any] else {
        throw OracleCodecError.invalidValue("Missing array value")
      }
      return try .array(items.map { try decodeValue($0) })
    case "map":
      guard let nsFields = (raw as? NSDictionary)?["v"] as? NSDictionary else {
        throw OracleCodecError.invalidValue("Missing map value")
      }
      var out: [RawUTF8Key: FirestoreValue] = [:]
      out.reserveCapacity(nsFields.count)
      for (rawK, rawV) in nsFields {
        guard let nsKey = rawK as? NSString else { continue }
        let k = nsKey as String
        out[RawUTF8Key(k)] = try decodeValue(rawV)
      }
      return .map(out)
    default:
      throw OracleCodecError.invalidValue("Unsupported value tag: \(tag)")
    }
  }

  static func decodeHex(_ hex: String) throws -> [UInt8] {
    let utf8 = Array(hex.utf8)
    guard utf8.count % 2 == 0 else {
      throw OracleCodecError.invalidHex("Odd-length hex string")
    }
    var out: [UInt8] = []
    out.reserveCapacity(utf8.count / 2)
    func nibble(_ b: UInt8) throws -> UInt8 {
      switch b {
      case 0x30 ... 0x39: return b - 0x30
      case 0x61 ... 0x66: return b - 0x61 + 10
      case 0x41 ... 0x46: return b - 0x41 + 10
      default: throw OracleCodecError.invalidHex("Invalid hex byte: \(b)")
      }
    }
    var i = 0
    while i < utf8.count {
      let hi = try nibble(utf8[i])
      let lo = try nibble(utf8[i + 1])
      out.append((hi << 4) | lo)
      i += 2
    }
    return out
  }

  static func encodeHex(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
  }

  static func canonicalJSONString(for value: FirestoreValue) -> String {
    switch value {
    case .null:
      return #"{"t":"null"}"#
    case let .boolean(b):
      return #"{"t":"bool","v":\#(b ? "true" : "false")}"#
    case let .integer(i):
      return #"{"t":"int","v":\#(i)}"#
    case let .double(d):
      if d.isNaN { return #"{"t":"double","v":"NaN"}"# }
      if d
        .isInfinite { return d > 0 ? #"{"t":"double","v":"Inf"}"# : #"{"t":"double","v":"-Inf"}"# }
      if d == 0.0 && d.sign == .minus { return #"{"t":"double","v":"-0.0"}"# }
      let formatted = formatCppDouble(d)
      return #"{"t":"double","v":\#(formatted)}"#
    case let .timestamp(ts):
      return #"{"t":"ts","s":\#(ts.seconds),"n":\#(ts.nanoseconds)}"#
    case let .serverTimestamp(ts, _):
      return #"{"t":"server_ts","s":\#(ts.seconds),"n":\#(ts.nanoseconds)}"#
    case let .string(s):
      return #"{"t":"str","v":\#(escapeJSONString(s)),"hex":"\#(encodeHex(s.utf8))"}"#
    case let .bytes(data):
      return #"{"t":"bytes","hex":"\#(encodeHex(data))"}"#
    case let .reference(ref):
      let full =
        "projects/\(ref.databaseID.projectID)/databases/\(ref.databaseID.databaseID)/documents/\(ref.key.canonicalString)"
      return #"{"t":"ref","v":\#(escapeJSONString(full))}"#
    case let .geoPoint(gp):
      let lat = formatCppDouble(gp.latitude)
      let lng = formatCppDouble(gp.longitude)
      return #"{"t":"geo","lat":\#(lat),"lng":\#(lng)}"#
    case let .array(arr):
      let inner = arr.map { canonicalJSONString(for: $0) }.joined(separator: ",")
      return #"{"t":"arr","v":[\#(inner)]}"#
    case let .vector(vec):
      let items = vec.values.map { canonicalJSONString(for: .double($0)) }.joined(separator: ",")
      return #"{"t":"map","v":{"__type__":{"t":"str","v":"__vector__","hex":"5f5f766563746f725f5f"},"value":{"t":"arr","v":[\#(items)]}}}"#
    case let .map(map):
      let keys = map.keys.sorted()
      let inner = keys.map { k in
        "\(escapeJSONString(k.rawValue)):\(canonicalJSONString(for: map[k]!))"
      }.joined(separator: ",")
      return #"{"t":"map","v":{\#(inner)}}"#
    }
  }

  static func canonicalQueryResultLine(queryName: String,
                                       canonicalID: String,
                                       docs: [MutableDocument]) -> String {
    let encodedDocs = docs.map { doc in
      let fieldsJSON = canonicalJSONString(for: .map(doc.data.fields))
      return #"{"key":\#(escapeJSONString(doc.key.canonicalString)),"has_local_mutations":\#(doc.hasLocalMutations ? "true" : "false"),"fields":\#(fieldsJSON)}"#
    }.joined(separator: ",")
    return #"{"query":\#(escapeJSONString(queryName)),"canonical_id":\#(escapeJSONString(canonicalID)),"count":\#(docs.count),"docs":[\#(encodedDocs)]}"#
  }

  private static func escapeJSONString(_ s: String) -> String {
    var out = "\""
    for scalar in s.unicodeScalars {
      switch scalar.value {
      case 0x22: out += "\\\""
      case 0x5C: out += "\\\\"
      case 0x08: out += "\\b"
      case 0x0C: out += "\\f"
      case 0x0A: out += "\\n"
      case 0x0D: out += "\\r"
      case 0x09: out += "\\t"
      case 0x00 ..< 0x20: out += String(format: "\\u%04x", scalar.value)
      default: out.unicodeScalars.append(scalar)
      }
    }
    out += "\""
    return out
  }
}
