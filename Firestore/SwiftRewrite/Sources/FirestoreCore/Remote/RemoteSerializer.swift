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

import FirestoreTransport
import Foundation

private struct ClientTelemetryState: Sendable {
  var sdkVersion: String = RemoteSerializer.defaultSDKVersion
  var clientLanguage: String = "gl-swift/"
}

private let clientTelemetryState = LockedState(ClientTelemetryState())

public enum SerializerError: Error, Sendable, Equatable {
  case unimplemented(String)
  case invalidProto(String)
}

/// Decoded `google.firestore.v1.WriteResponse` payload.
public struct DecodedWriteResponse: Sendable, Equatable {
  public let streamID: String
  public let streamToken: Data
  public let commitTime: SnapshotVersion?
  public let writeResults: [MutationResult]

  public init(streamID: String = "",
              streamToken: Data = Data(),
              commitTime: SnapshotVersion? = nil,
              writeResults: [MutationResult] = []) {
    self.streamID = streamID
    self.streamToken = streamToken
    self.commitTime = commitTime
    self.writeResults = writeResults
  }
}

/// Decoded `google.firestore.v1.BatchGetDocumentsResponse` payload.
public enum DecodedBatchGetDocument: Sendable, Equatable {
  case found(MutableDocument)
  case missing(DocumentKey)
  case empty
}

/// Zero-dependency protobuf3 wire serializer between `FirestoreCore` domain types and
/// `google.firestore.v1` binary wire payloads.
///
/// Preserves exact raw-UTF-8 map keys (`RawUTF8Key`) across wire encode/decode so NFD and NFC
/// sibling keys never collapse under Swift `String` canonical Unicode equality.
public struct RemoteSerializer: Sendable {
  /// Fallback Firestore SDK version used in standalone builds without `FirebaseCore`.
  public static let defaultSDKVersion = "13.3.0"

  /// Firestore SDK version sent in `x-goog-api-client` telemetry headers.
  public static var sdkVersion: String {
    clientTelemetryState.withLock { $0.sdkVersion }
  }

  /// Overrides the SDK version reported in `x-goog-api-client` headers (for example, from
  /// `FirebaseCore.FirebaseVersion()`).
  public static func setSDKVersion(_ version: String) {
    guard !version.isEmpty else { return }
    clientTelemetryState.withLock { $0.sdkVersion = version }
  }

  /// Client language token sent in `x-goog-api-client` telemetry headers (defaults to
  /// `"gl-swift/"`).
  public static var clientLanguage: String {
    clientTelemetryState.withLock { $0.clientLanguage }
  }

  /// Overrides the client language token sent in `x-goog-api-client` headers for wrapper SDKs
  /// such as FlutterFire, Unity, and C++.
  public static func setClientLanguage(_ languageToken: String) {
    clientTelemetryState.withLock { $0.clientLanguage = languageToken }
  }

  /// Standard protobuf `Timestamp` inclusive bounds (`0001-01-01T00:00:00Z` ..
  /// `9999-12-31T23:59:59Z`).
  static let minTimestampSeconds: Int64 = -62_135_596_800
  static let maxTimestampSeconds: Int64 = 253_402_300_799

  /// Maximum logical container nesting depth supported for Firestore Enterprise documents,
  /// including unpacked `__serialized_map__` / `__serialized_array__` chunks.
  static let maxLogicalNestingDepth = 100
  private static let serializedMapFieldKey = RawUTF8Key("__serialized_map__")
  private static let serializedArrayFieldKey = RawUTF8Key("__serialized_array__")

  public let databaseID: DatabaseID

  public init(databaseID: DatabaseID) {
    self.databaseID = databaseID
  }

  public var databaseName: String {
    "projects/\(databaseID.projectID)/databases/\(databaseID.databaseID)"
  }

  public var documentsRootName: String {
    "\(databaseName)/documents"
  }

  public func encodeKey(_ key: DocumentKey) -> String {
    "\(documentsRootName)/\(key.canonicalString)"
  }

  public func encodeQueryPath(_ path: ResourcePath) -> String {
    if path.segments.isEmpty {
      return documentsRootName
    }
    return "\(documentsRootName)/\(path.canonicalString)"
  }

  /// Decodes a fully qualified Firestore document resource name into a `DocumentKey`.
  ///
  /// Matching and splitting operate on raw UTF-8 bytes so segments beginning with Unicode
  /// combining marks cannot merge with a preceding slash delimiter, and document paths are
  /// required to contain a non-empty even number of non-empty segments.
  public func decodeKey(_ name: String) throws -> DocumentKey {
    let prefix = "\(documentsRootName)/"
    let nameUTF8 = name.utf8
    let prefixUTF8 = prefix.utf8
    guard nameUTF8.starts(with: prefixUTF8) else {
      throw SerializerError.invalidProto("Document name does not match database prefix: \(name)")
    }
    let remainderStart = nameUTF8.index(nameUTF8.startIndex, offsetBy: prefixUTF8.count)
    let segments = try Self.splitUTF8PathSegments(name[...].utf8[remainderStart...])
    guard segments.count >= 2 && segments.count % 2 == 0 else {
      throw SerializerError.invalidProto(
        "Document path must have an even number of non-empty segments: \(name)"
      )
    }
    return DocumentKey(path: ResourcePath(segments))
  }

  static func splitUTF8PathSegments(_ utf8: Substring.UTF8View) throws -> [String] {
    guard !utf8.isEmpty else {
      throw SerializerError.invalidProto("Document path is empty")
    }
    var segments: [String] = []
    var start = utf8.startIndex
    var idx = start
    while idx < utf8.endIndex {
      if utf8[idx] == UInt8(ascii: "/") {
        if idx == start {
          throw SerializerError.invalidProto("Document path contains an empty segment")
        }
        segments.append(String(decoding: utf8[start ..< idx], as: UTF8.self))
        start = utf8.index(after: idx)
        idx = start
      } else {
        idx = utf8.index(after: idx)
      }
    }
    if start == utf8.endIndex {
      throw SerializerError.invalidProto("Document path contains a trailing slash")
    }
    segments.append(String(decoding: utf8[start ..< utf8.endIndex], as: UTF8.self))
    return segments
  }

  // MARK: - Mandatory GFE gRPC Routing & Auth Metadata

  public func requiredGRPCMetadata(authToken: String?,
                                   appCheckToken: String?,
                                   gmpAppID: String? = nil,
                                   extraHeaders: [(String, String)] = []) -> GRPCMetadata {
    let languagePrefix = Self.clientLanguage.isEmpty ? "" : "\(Self.clientLanguage) "
    var md = GRPCMetadata([
      ("google-cloud-resource-prefix", databaseName),
      ("x-goog-request-params", databaseName),
      ("x-goog-api-client", "\(languagePrefix)fire/\(Self.sdkVersion) grpc/swift"),
    ])
    if let authToken, !authToken.isEmpty {
      md.append(name: "authorization", value: "Bearer \(authToken)")
    }
    if let appCheckToken, !appCheckToken.isEmpty {
      md.append(name: "x-firebase-appcheck", value: appCheckToken)
    }
    if let gmpAppID, !gmpAppID.isEmpty {
      md.append(name: "x-firebase-gmpid", value: gmpAppID)
    }
    for (name, value) in extraHeaders where !value.isEmpty {
      md.append(name: name, value: value)
    }
    return md
  }
}

/// Common wire-reading interface shared by `ProtobufReader` and `UnsafeProtobufReader`.
protocol ProtobufWireReading {
  mutating func nextTag() throws -> (fieldNumber: Int, wireType: ProtobufWireType)?
  mutating func readVarint() throws -> UInt64
  mutating func readInt32() throws -> Int32
  mutating func readInt64() throws -> Int64
  mutating func readBool() throws -> Bool
  mutating func readDouble() throws -> Double
  mutating func readBytes() throws -> Data
  mutating func readString() throws -> String
  mutating func readRawUTF8Key() throws -> RawUTF8Key
  mutating func readSubmessage() throws -> Self
  mutating func skip(wireType: ProtobufWireType, fieldNumber: Int?) throws
  func expectWireType(_ actual: ProtobufWireType, _ expected: ProtobufWireType) throws
}

extension ProtobufReader: ProtobufWireReading {}
extension UnsafeProtobufReader: ProtobufWireReading {}

public extension RemoteSerializer {
  // MARK: - Timestamp Encoding / Decoding (`google.protobuf.Timestamp`)

  func writeTimestamp(_ ts: Timestamp, to w: inout ProtobufWriter) {
    w.writeInt64(fieldNumber: 1, value: ts.seconds)
    w.writeInt32(fieldNumber: 2, value: ts.nanoseconds)
  }

  func readTimestamp(from r: inout ProtobufReader) throws -> Timestamp {
    try readTimestampGeneric(from: &r)
  }

  func readTimestamp(from r: inout UnsafeProtobufReader) throws -> Timestamp {
    try readTimestampGeneric(from: &r)
  }

  private func readTimestampGeneric<R: ProtobufWireReading>(from r: inout R) throws -> Timestamp {
    var seconds: Int64 = 0
    var nanos: Int32 = 0
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .varint)
        seconds = try r.readInt64()
      case 2:
        try r.expectWireType(wt, .varint)
        nanos = try r.readInt32()
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    guard seconds >= Self.minTimestampSeconds && seconds <= Self.maxTimestampSeconds else {
      throw SerializerError.invalidProto("Timestamp seconds out of range: \(seconds)")
    }
    guard nanos >= 0 && nanos < 1_000_000_000 else {
      throw SerializerError.invalidProto("Timestamp nanoseconds out of range: \(nanos)")
    }
    return Timestamp(seconds: seconds, nanoseconds: nanos)
  }

  // MARK: - Value Encoding / Decoding (`google.firestore.v1.Value`)

  func encodeValueBytes(_ value: FirestoreValue) throws -> Data {
    var w = ProtobufWriter()
    try writeValue(value, to: &w)
    return w.data
  }

  func decodeValueBytes(_ data: Data) throws -> FirestoreValue {
    var r = ProtobufReader(data)
    return try readValue(from: &r)
  }

  func writeValue(_ value: FirestoreValue, to w: inout ProtobufWriter) throws {
    // All Value arms live in `oneof value_type`, so zero/empty defaults must always be emitted.
    switch value {
    case .null:
      w.writeEnum(fieldNumber: 11, rawValue: 0, emitDefault: true)
    case let .boolean(b):
      w.writeBool(fieldNumber: 1, value: b, emitDefault: true)
    case let .integer(i):
      w.writeInt64(fieldNumber: 2, value: i, emitDefault: true)
    case let .double(d):
      w.writeDouble(fieldNumber: 3, value: d, emitDefault: true)
    case let .timestamp(ts):
      w.writeMessage(fieldNumber: 10) { writeTimestamp(ts, to: &$0) }
    case let .serverTimestamp(ts, prev):
      var sentinel: [RawUTF8Key: FirestoreValue] = [
        RawUTF8Key("__type__"): .string("server_timestamp"),
        RawUTF8Key("__local_write_time__"): .timestamp(ts),
      ]
      if let prev {
        sentinel[RawUTF8Key("__previous_value__")] = prev
      }
      try w.writeMessage(fieldNumber: 6) { mw in
        try writeMapFields(sentinel, fieldNumber: 1, to: &mw)
      }
    case let .string(s):
      w.writeString(fieldNumber: 17, value: s, emitDefault: true)
    case let .bytes(data):
      w.writeBytes(fieldNumber: 18, value: data, emitDefault: true)
    case let .reference(ref):
      let full =
        "projects/\(ref.databaseID.projectID)/databases/\(ref.databaseID.databaseID)/documents/\(ref.key.canonicalString)"
      w.writeString(fieldNumber: 5, value: full, emitDefault: true)
    case let .geoPoint(gp):
      w.writeMessage(fieldNumber: 8) { gw in
        gw.writeDouble(fieldNumber: 1, value: gp.latitude)
        gw.writeDouble(fieldNumber: 2, value: gp.longitude)
      }
    case let .array(items):
      try w.writeMessage(fieldNumber: 9) { aw in
        try writeArrayValue(items, to: &aw)
      }
    case let .vector(vec):
      writeVectorValue(vec, to: &w)
    case let .map(fields):
      try w.writeMessage(fieldNumber: 6) { mw in
        try writeMapFields(fields, fieldNumber: 1, to: &mw)
      }
    }
  }

  private func writeVectorValue(_ vec: VectorValue, to w: inout ProtobufWriter) {
    w.writeMessage(fieldNumber: 6) { mw in
      mw.writeMessage(fieldNumber: 1) { entry in
        entry.writeString(fieldNumber: 1, value: "__type__")
        entry.writeMessage(fieldNumber: 2) { vw in
          vw.writeString(fieldNumber: 17, value: "__vector__", emitDefault: true)
        }
      }
      mw.writeMessage(fieldNumber: 1) { entry in
        entry.writeString(fieldNumber: 1, value: "value")
        entry.writeMessage(fieldNumber: 2) { vw in
          vw.writeMessage(fieldNumber: 9) { aw in
            for d in vec.values {
              aw.writeMessage(fieldNumber: 1) { ew in
                ew.writeDouble(fieldNumber: 3, value: d, emitDefault: true)
              }
            }
          }
        }
      }
    }
  }

  internal func writeArrayValue(_ items: [FirestoreValue], to w: inout ProtobufWriter) throws {
    for item in items {
      try w.writeMessage(fieldNumber: 1) { ew in
        try writeValue(item, to: &ew)
      }
    }
  }

  /// Writes a `map<string, Value>` deterministically ordered by raw UTF-8 key bytes.
  internal func writeMapFields(_ fields: [RawUTF8Key: FirestoreValue],
                               fieldNumber: Int,
                               to w: inout ProtobufWriter) throws {
    for key in fields.keys.sorted() {
      guard let val = fields[key] else { continue }
      try w.writeMessage(fieldNumber: fieldNumber) { entry in
        entry.writeString(fieldNumber: 1, value: key.rawValue)
        try entry.writeMessage(fieldNumber: 2) { vw in
          try writeValue(val, to: &vw)
        }
      }
    }
  }

  func readValue(from r: inout ProtobufReader,
                 logicalDepth: Int = 0,
                 unpackSerializedContainers: Bool = true) throws -> FirestoreValue {
    try readValueGeneric(
      from: &r,
      logicalDepth: logicalDepth,
      unpackSerializedContainers: unpackSerializedContainers
    )
  }

  func readValue(from r: inout UnsafeProtobufReader,
                 logicalDepth: Int = 0,
                 unpackSerializedContainers: Bool = true) throws -> FirestoreValue {
    try readValueGeneric(
      from: &r,
      logicalDepth: logicalDepth,
      unpackSerializedContainers: unpackSerializedContainers
    )
  }

  internal func readArrayValue<R: ProtobufWireReading>(from r: inout R,
                                                       logicalDepth: Int = 0,
                                                       unpackSerializedContainers: Bool = true)
    throws -> [FirestoreValue] {
    guard logicalDepth <= Self.maxLogicalNestingDepth else {
      throw ProtobufWireError.recursionLimitExceeded
    }
    var out: [FirestoreValue] = []
    out.reserveCapacity(4)
    while let (fn, wt) = try r.nextTag() {
      if fn == 1 {
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try out.append(
          readValueGeneric(
            from: &sub,
            logicalDepth: logicalDepth,
            unpackSerializedContainers: unpackSerializedContainers
          )
        )
      } else {
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    return out
  }

  /// Reads one protobuf `map<string, Value>` entry submessage (`key = 1`, `value = 2`),
  /// preserving exact raw-UTF-8 keys (`RawUTF8Key`) and requiring a present `value` field.
  internal func readMapEntry<R: ProtobufWireReading>(from r: inout R,
                                                     logicalDepth: Int = 0,
                                                     unpackSerializedContainers: Bool = true) throws
    -> (RawUTF8Key, FirestoreValue) {
    var key = RawUTF8Key("")
    var value: FirestoreValue?
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        key = try r.readRawUTF8Key()
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        value = try readValueGeneric(
          from: &sub,
          logicalDepth: logicalDepth,
          unpackSerializedContainers: unpackSerializedContainers
        )
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    guard let value else {
      throw SerializerError
        .invalidProto("Map entry missing required value for key: \(key.rawValue)")
    }
    return (key, value)
  }

  private func readValueGeneric<R: ProtobufWireReading>(from r: inout R,
                                                        logicalDepth: Int,
                                                        unpackSerializedContainers: Bool) throws
    -> FirestoreValue {
    var decoded: FirestoreValue? = nil
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1: // boolean_value
        try r.expectWireType(wt, .varint)
        decoded = try .boolean(r.readBool())
      case 2: // integer_value
        try r.expectWireType(wt, .varint)
        decoded = try .integer(r.readInt64())
      case 3: // double_value
        try r.expectWireType(wt, .fixed64)
        decoded = try .double(r.readDouble())
      case 5: // reference_value
        try r.expectWireType(wt, .lengthDelimited)
        decoded = try readReferenceValue(r.readString())
      case 6: // map_value
        try r.expectWireType(wt, .lengthDelimited)
        let nextDepth = logicalDepth + 1
        guard nextDepth <= Self.maxLogicalNestingDepth else {
          throw ProtobufWireError.recursionLimitExceeded
        }
        var mapReader = try r.readSubmessage()
        decoded = try readMapValue(
          from: &mapReader,
          logicalDepth: nextDepth,
          allowSerializedWrapper: unpackSerializedContainers,
          unpackSerializedContainers: unpackSerializedContainers
        )
      case 8: // geo_point_value (`google.type.LatLng`)
        try r.expectWireType(wt, .lengthDelimited)
        var gpReader = try r.readSubmessage()
        decoded = try readGeoPoint(from: &gpReader)
      case 9: // array_value
        try r.expectWireType(wt, .lengthDelimited)
        let nextDepth = logicalDepth + 1
        guard nextDepth <= Self.maxLogicalNestingDepth else {
          throw ProtobufWireError.recursionLimitExceeded
        }
        var arrReader = try r.readSubmessage()
        decoded = try .array(
          readArrayValue(
            from: &arrReader,
            logicalDepth: nextDepth,
            unpackSerializedContainers: unpackSerializedContainers
          )
        )
      case 10: // timestamp_value
        try r.expectWireType(wt, .lengthDelimited)
        var tsReader = try r.readSubmessage()
        decoded = try .timestamp(readTimestampGeneric(from: &tsReader))
      case 11: // null_value
        try r.expectWireType(wt, .varint)
        _ = try r.readVarint()
        decoded = .null
      case 17: // string_value
        try r.expectWireType(wt, .lengthDelimited)
        decoded = try .string(r.readString())
      case 18: // bytes_value
        try r.expectWireType(wt, .lengthDelimited)
        decoded = try .bytes(r.readBytes())
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    guard let decoded else {
      throw SerializerError.invalidProto("Empty Value.valueType")
    }
    return decoded
  }

  private func readReferenceValue(_ full: String) throws -> FirestoreValue {
    let parts = try Self.splitUTF8PathSegments(full[...].utf8)
    guard parts.count >= 7,
          parts[0] == "projects",
          parts[2] == "databases",
          parts[4] == "documents",
          (parts.count - 5) % 2 == 0
    else {
      throw SerializerError.invalidProto("Invalid referenceValue: \(full)")
    }
    return .reference(
      DocumentReferenceValue(
        databaseID: DatabaseID(projectID: parts[1], databaseID: parts[3]),
        key: DocumentKey(path: ResourcePath(Array(parts[5...])))
      )
    )
  }

  private func readGeoPoint<R: ProtobufWireReading>(from gpReader: inout R) throws
    -> FirestoreValue {
    var lat = 0.0
    var lng = 0.0
    while let (gfn, gwt) = try gpReader.nextTag() {
      switch gfn {
      case 1:
        try gpReader.expectWireType(gwt, .fixed64)
        lat = try gpReader.readDouble()
      case 2:
        try gpReader.expectWireType(gwt, .fixed64)
        lng = try gpReader.readDouble()
      default:
        try gpReader.skip(wireType: gwt, fieldNumber: gfn)
      }
    }
    return .geoPoint(GeoPoint(latitude: lat, longitude: lng))
  }

  private func readMapValue<R: ProtobufWireReading>(from mapReader: inout R,
                                                    logicalDepth: Int,
                                                    allowSerializedWrapper: Bool,
                                                    unpackSerializedContainers: Bool) throws
    -> FirestoreValue {
    guard logicalDepth <= Self.maxLogicalNestingDepth else {
      throw ProtobufWireError.recursionLimitExceeded
    }
    var fields: [RawUTF8Key: FirestoreValue] = [:]
    fields.reserveCapacity(4)
    var sawTypeKey = false
    while let (mfn, mwt) = try mapReader.nextTag() {
      if mfn == 1 {
        try mapReader.expectWireType(mwt, .lengthDelimited)
        var entryReader = try mapReader.readSubmessage()
        let (k, v) = try readMapEntry(
          from: &entryReader,
          logicalDepth: logicalDepth,
          unpackSerializedContainers: unpackSerializedContainers
        )
        if !sawTypeKey && k.rawValue.utf8.count == 8 && FirestoreCompare.utf8Equal(
          k.rawValue,
          "__type__"
        ) {
          sawTypeKey = true
        }
        fields[k] = v
      } else {
        try mapReader.skip(wireType: mwt, fieldNumber: mfn)
      }
    }
    if allowSerializedWrapper && fields.count == 1, let (soleKey, soleValue) = fields.first {
      if soleKey == Self.serializedMapFieldKey {
        guard case let .bytes(serializedBytes) = soleValue else {
          throw SerializerError.invalidProto("Invalid __serialized_map__ value: expected bytes.")
        }
        var innerReader = ProtobufReader(
          serializedBytes,
          maxDepth: ProtobufReader.defaultMaxDepth
        )
        return try readMapValue(
          from: &innerReader,
          logicalDepth: logicalDepth,
          allowSerializedWrapper: false,
          unpackSerializedContainers: unpackSerializedContainers
        )
      }
      if soleKey == Self.serializedArrayFieldKey {
        guard case let .bytes(serializedBytes) = soleValue else {
          throw SerializerError.invalidProto("Invalid __serialized_array__ value: expected bytes.")
        }
        var innerReader = ProtobufReader(
          serializedBytes,
          maxDepth: ProtobufReader.defaultMaxDepth
        )
        return try .array(
          readArrayValue(
            from: &innerReader,
            logicalDepth: logicalDepth,
            unpackSerializedContainers: unpackSerializedContainers
          )
        )
      }
    }
    if sawTypeKey, case let .string(typeStr) = fields[RawUTF8Key("__type__")] {
      if typeStr == "__vector__",
         fields.count == 2,
         case let .array(vecElems) = fields[RawUTF8Key("value")] {
        var doubles: [Double] = []
        doubles.reserveCapacity(vecElems.count)
        var allNumeric = true
        for elem in vecElems {
          switch elem {
          case let .double(d): doubles.append(d)
          case let .integer(i): doubles.append(Double(i))
          default: allNumeric = false
          }
          if !allNumeric { break }
        }
        if allNumeric {
          return .vector(VectorValue(doubles))
        }
      }
      if typeStr == "server_timestamp",
         case let .timestamp(localTime) = fields[RawUTF8Key("__local_write_time__")] {
        return .serverTimestamp(
          localWriteTime: localTime,
          previousValue: fields[RawUTF8Key("__previous_value__")]
        )
      }
    }
    return .map(fields)
  }

  // MARK: - Document Encoding / Decoding (`google.firestore.v1.Document`)

  func encodeDocumentBytes(key: DocumentKey, data: ObjectValue) throws -> Data {
    var w = ProtobufWriter()
    try writeDocument(key: key, data: data, to: &w)
    return w.data
  }

  func decodeDocumentBytes(_ data: Data) throws -> MutableDocument {
    var r = ProtobufReader(data)
    return try readDocument(from: &r)
  }

  func writeDocument(key: DocumentKey, data: ObjectValue, to w: inout ProtobufWriter) throws {
    w.writeString(fieldNumber: 1, value: encodeKey(key))
    try writeMapFields(data.fields, fieldNumber: 2, to: &w)
  }

  func readDocument(from r: inout ProtobufReader,
                    requireUpdateTime: Bool = false,
                    unpackSerializedContainers: Bool = true) throws -> MutableDocument {
    var name = ""
    var fields: [RawUTF8Key: FirestoreValue] = [:]
    var updateTime: SnapshotVersion?
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1: // name
        try r.expectWireType(wt, .lengthDelimited)
        name = try r.readString()
      case 2: // fields map entry
        try r.expectWireType(wt, .lengthDelimited)
        var entryReader = try r.readSubmessage()
        let (k, v) = try readMapEntry(
          from: &entryReader,
          logicalDepth: 1,
          unpackSerializedContainers: unpackSerializedContainers
        )
        fields[k] = v
      case 4: // update_time
        try r.expectWireType(wt, .lengthDelimited)
        var tsReader = try r.readSubmessage()
        updateTime = try readTimestamp(from: &tsReader)
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    let key = try decodeKey(name)
    let resolvedUpdateTime: SnapshotVersion
    if requireUpdateTime {
      guard let updateTime else {
        throw SerializerError.invalidProto("Got a document response with no snapshot version")
      }
      resolvedUpdateTime = updateTime
    } else {
      resolvedUpdateTime = updateTime ?? .zero
    }
    return MutableDocument(
      key: key,
      state: .found,
      version: resolvedUpdateTime,
      readTime: resolvedUpdateTime,
      data: ObjectValue(fields),
      syncState: .synced
    )
  }

  /// Writes only `Document.fields` (field 2), omitting field 1 (`name`) and map-key sorting,
  /// for compact local SQLite `remote_documents` persistence payloads.
  internal func writeDocumentFieldsLocal(data: ObjectValue, to w: inout ProtobufWriter) throws {
    for (key, val) in data.fields {
      try w.writeMessage(fieldNumber: 2) { entry in
        entry.writeString(fieldNumber: 1, value: key.rawValue)
        try entry.writeMessage(fieldNumber: 2) { vw in
          try writeValue(val, to: &vw)
        }
      }
    }
  }

  /// Decodes `Document.fields` (field 2) directly into an `ObjectValue`, ignoring legacy
  /// field 1 (`name`) when present.
  func readDocumentFields(from r: inout UnsafeProtobufReader,
                          unpackSerializedContainers: Bool = false) throws -> ObjectValue {
    var fields: [RawUTF8Key: FirestoreValue] = [:]
    fields.reserveCapacity(12)
    while let (fn, wt) = try r.nextTag() {
      if fn == 2 {
        try r.expectWireType(wt, .lengthDelimited)
        var entryReader = try r.readSubmessage()
        let (k, v) = try readMapEntry(
          from: &entryReader,
          logicalDepth: 1,
          unpackSerializedContainers: unpackSerializedContainers
        )
        fields[k] = v
      } else {
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    return ObjectValue(fields)
  }
}

public extension RemoteSerializer {
  // MARK: - Precondition, FieldTransform, Mutation (`google.firestore.v1.Write`)

  private func writePrecondition(_ precondition: Precondition, fieldNumber: Int,
                                 to w: inout ProtobufWriter) {
    switch precondition {
    case .none:
      return
    case let .exists(exists):
      w.writeMessage(fieldNumber: fieldNumber) { pw in
        pw.writeBool(fieldNumber: 1, value: exists, emitDefault: true)
      }
    case let .updateTime(ver):
      w.writeMessage(fieldNumber: fieldNumber) { pw in
        pw.writeMessage(fieldNumber: 2) { writeTimestamp(ver, to: &$0) }
      }
    }
  }

  private func readPrecondition(from r: inout ProtobufReader) throws -> Precondition {
    var pre: Precondition = .none
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1: // exists
        try r.expectWireType(wt, .varint)
        pre = try .exists(r.readBool())
      case 2: // update_time
        try r.expectWireType(wt, .lengthDelimited)
        var tsReader = try r.readSubmessage()
        pre = try .updateTime(readTimestamp(from: &tsReader))
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    return pre
  }

  private func writeFieldTransform(_ transform: FieldTransform, to w: inout ProtobufWriter) throws {
    w.writeString(fieldNumber: 1, value: transform.fieldPath.serverFormatString)
    switch transform.operation {
    case .serverTimestamp:
      w.writeEnum(fieldNumber: 2, rawValue: 1, emitDefault: true) // REQUEST_TIME = 1
    case let .increment(operand):
      try w.writeMessage(fieldNumber: 3) { try writeValue(operand, to: &$0) }
    case let .maximum(operand):
      try w.writeMessage(fieldNumber: 4) { try writeValue(operand, to: &$0) }
    case let .minimum(operand):
      try w.writeMessage(fieldNumber: 5) { try writeValue(operand, to: &$0) }
    case let .arrayUnion(elems):
      try w.writeMessage(fieldNumber: 6) { try writeArrayValue(elems, to: &$0) }
    case let .arrayRemove(elems):
      try w.writeMessage(fieldNumber: 7) { try writeArrayValue(elems, to: &$0) }
    }
  }

  private func readFieldTransform(from r: inout ProtobufReader,
                                  unpackSerializedContainers: Bool = false) throws
    -> FieldTransform {
    var fieldPathStr = ""
    var op: FieldTransformOperation? = nil
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        fieldPathStr = try r.readString()
      case 2: // set_to_server_value (REQUEST_TIME = 1)
        try r.expectWireType(wt, .varint)
        let rawServerValue = try r.readInt32()
        guard rawServerValue == 1 else {
          throw SerializerError
            .invalidProto("Invalid FieldTransform.set_to_server_value: \(rawServerValue)")
        }
        op = .serverTimestamp
      case 3: // increment
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = try .increment(
          readValue(from: &sub, unpackSerializedContainers: unpackSerializedContainers)
        )
      case 4: // maximum
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = try .maximum(
          readValue(from: &sub, unpackSerializedContainers: unpackSerializedContainers)
        )
      case 5: // minimum
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = try .minimum(
          readValue(from: &sub, unpackSerializedContainers: unpackSerializedContainers)
        )
      case 6: // append_missing_elements
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = try .arrayUnion(
          readArrayValue(
            from: &sub,
            logicalDepth: 1,
            unpackSerializedContainers: unpackSerializedContainers
          )
        )
      case 7: // remove_all_from_array
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = try .arrayRemove(
          readArrayValue(
            from: &sub,
            logicalDepth: 1,
            unpackSerializedContainers: unpackSerializedContainers
          )
        )
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    let fp = try FieldPath.parseServerFormat(fieldPathStr)
    guard let op else {
      throw SerializerError.invalidProto("Empty FieldTransform.transformType")
    }
    return FieldTransform(fieldPath: fp, operation: op)
  }

  func encodeMutationBytes(_ mutation: Mutation) throws -> Data {
    var w = ProtobufWriter()
    try writeMutation(mutation, to: &w)
    return w.data
  }

  func decodeMutationBytes(_ data: Data,
                           maxDepth: Int = LocalSerializer.trustedLocalMaxDepth,
                           unpackSerializedContainers: Bool = false) throws -> Mutation {
    var r = ProtobufReader(data, maxDepth: maxDepth)
    return try readMutation(from: &r, unpackSerializedContainers: unpackSerializedContainers)
  }

  func writeMutation(_ mutation: Mutation, to w: inout ProtobufWriter) throws {
    switch mutation {
    case let .set(key, data, precondition, transforms):
      try w.writeMessage(fieldNumber: 1) { try writeDocument(key: key, data: data, to: &$0) }
      writePrecondition(precondition, fieldNumber: 4, to: &w)
      for t in transforms {
        try w.writeMessage(fieldNumber: 7) { try writeFieldTransform(t, to: &$0) }
      }
    case let .patch(key, data, mask, precondition, transforms):
      try w.writeMessage(fieldNumber: 1) { try writeDocument(key: key, data: data, to: &$0) }
      w.writeMessage(fieldNumber: 3) { mw in
        for fp in mask.sorted() {
          mw.writeString(fieldNumber: 1, value: fp.serverFormatString)
        }
      }
      writePrecondition(precondition, fieldNumber: 4, to: &w)
      for t in transforms {
        try w.writeMessage(fieldNumber: 7) { try writeFieldTransform(t, to: &$0) }
      }
    case let .delete(key, precondition):
      w.writeString(fieldNumber: 2, value: encodeKey(key), emitDefault: true)
      writePrecondition(precondition, fieldNumber: 4, to: &w)
    case let .verify(key, precondition):
      w.writeString(fieldNumber: 5, value: encodeKey(key), emitDefault: true)
      writePrecondition(precondition, fieldNumber: 4, to: &w)
    }
  }

  func readMutation(from r: inout ProtobufReader,
                    unpackSerializedContainers: Bool = false) throws -> Mutation {
    enum Op {
      case update(MutableDocument)
      case delete(String)
      case verify(String)
      case legacyTransform
    }
    var op: Op? = nil
    var hasMask = false
    var maskPaths: [String] = []
    var precondition: Precondition = .none
    var transforms: [FieldTransform] = []

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1: // update (Document)
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = try .update(
          readDocument(from: &sub, unpackSerializedContainers: unpackSerializedContainers)
        )
      case 2: // delete
        try r.expectWireType(wt, .lengthDelimited)
        op = try .delete(r.readString())
      case 3: // update_mask (DocumentMask)
        try r.expectWireType(wt, .lengthDelimited)
        hasMask = true
        var sub = try r.readSubmessage()
        while let (mfn, mwt) = try sub.nextTag() {
          if mfn == 1 {
            try sub.expectWireType(mwt, .lengthDelimited)
            try maskPaths.append(sub.readString())
          } else {
            try sub.skip(wireType: mwt, fieldNumber: mfn)
          }
        }
      case 4: // current_document (Precondition)
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        precondition = try readPrecondition(from: &sub)
      case 5: // verify
        try r.expectWireType(wt, .lengthDelimited)
        op = try .verify(r.readString())
      case 6: // legacy transform
        try r.skip(wireType: wt, fieldNumber: fn)
        op = .legacyTransform
      case 7: // update_transforms
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try transforms.append(
          readFieldTransform(from: &sub, unpackSerializedContainers: unpackSerializedContainers)
        )
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }

    guard let op else {
      throw SerializerError.invalidProto("Empty Write.operation")
    }
    switch op {
    case let .update(doc):
      if hasMask {
        let paths = try Set(maskPaths.map { try FieldPath.parseServerFormat($0) })
        return .patch(
          key: doc.key,
          data: doc.data,
          mask: paths,
          precondition: precondition,
          transforms: transforms
        )
      }
      return .set(key: doc.key, data: doc.data, precondition: precondition, transforms: transforms)
    case let .delete(name):
      return try .delete(key: decodeKey(name), precondition: precondition)
    case let .verify(name):
      return try .verify(key: decodeKey(name), precondition: precondition)
    case .legacyTransform:
      throw SerializerError.invalidProto("Legacy Write.transform not supported")
    }
  }

  // MARK: - Target & StructuredQuery Encoding (`google.firestore.v1.Target`)

  func encodeTargetBytes(query: Query,
                         targetID: Int32,
                         resumeToken: Data = Data(),
                         readTime: SnapshotVersion = .zero,
                         expectedCount: Int32? = nil) throws -> Data {
    let target = query.toTarget()
    var w = ProtobufWriter()
    try writeTarget(
      target: target,
      targetID: targetID,
      resumeToken: resumeToken,
      readTime: readTime,
      expectedCount: expectedCount,
      to: &w
    )
    return w.data
  }

  internal func writeTarget(target: Target,
                            targetID: Int32,
                            resumeToken: Data,
                            readTime: SnapshotVersion = .zero,
                            expectedCount: Int32?,
                            to w: inout ProtobufWriter) throws {
    if target.isDocumentQuery {
      w.writeMessage(fieldNumber: 3) { dw in
        dw.writeString(fieldNumber: 2, value: encodeQueryPath(target.path))
      }
    } else {
      try w.writeMessage(fieldNumber: 2) { qw in
        try writeQueryTarget(target, to: &qw)
      }
    }
    if !resumeToken.isEmpty {
      w.writeBytes(fieldNumber: 4, value: resumeToken, emitDefault: true)
      if let expectedCount {
        w.writeMessage(fieldNumber: 12) { ew in
          ew.writeInt32(fieldNumber: 1, value: expectedCount)
        }
      }
    } else if readTime != .zero {
      w.writeMessage(fieldNumber: 11) { writeTimestamp(readTime, to: &$0) }
      if let expectedCount {
        w.writeMessage(fieldNumber: 12) { ew in
          ew.writeInt32(fieldNumber: 1, value: expectedCount)
        }
      }
    }
    w.writeInt32(fieldNumber: 5, value: targetID)
  }

  private func writeStructuredQuery(_ target: Target, to sq: inout ProtobufWriter) throws {
    let collectionID: String
    let allDescendants: Bool
    if let cg = target.collectionGroup {
      collectionID = cg
      allDescendants = true
    } else {
      collectionID = target.path.lastSegment ?? ""
      allDescendants = false
    }
    // from = 2 (CollectionSelector { collection_id = 2, all_descendants = 3 })
    sq.writeMessage(fieldNumber: 2) { sel in
      sel.writeString(fieldNumber: 2, value: collectionID)
      sel.writeBool(fieldNumber: 3, value: allDescendants)
    }
    if !target.filters.isEmpty {
      try sq.writeMessage(fieldNumber: 3) { fw in
        if target.filters.count == 1 {
          try writeFilter(target.filters[0], to: &fw)
        } else {
          try writeFilter(.and(target.filters), to: &fw)
        }
      }
    }
    for ob in target.orderBy {
      sq.writeMessage(fieldNumber: 4) { ow in
        ow.writeMessage(fieldNumber: 1) { fr in
          fr.writeString(fieldNumber: 2, value: ob.field.serverFormatString)
        }
        // Direction: ASCENDING = 1, DESCENDING = 2
        ow.writeEnum(fieldNumber: 2, rawValue: ob.direction == .descending ? 2 : 1)
      }
    }
    if let limit = target.limit {
      guard let limit32 = Int32(exactly: limit) else {
        throw SerializerError.invalidProto("Query limit exceeds Int32 range: \(limit)")
      }
      sq.writeMessage(fieldNumber: 5) { lw in
        lw.writeInt32(fieldNumber: 1, value: limit32)
      }
    }
    if let startAt = target.startAt {
      try sq.writeMessage(fieldNumber: 7) { cw in
        for v in startAt.position {
          try cw.writeMessage(fieldNumber: 1) { try writeValue(v, to: &$0) }
        }
        cw.writeBool(fieldNumber: 2, value: startAt.inclusive)
      }
    }
    if let endAt = target.endAt {
      try sq.writeMessage(fieldNumber: 8) { cw in
        for v in endAt.position {
          try cw.writeMessage(fieldNumber: 1) { try writeValue(v, to: &$0) }
        }
        cw.writeBool(fieldNumber: 2, value: !endAt.inclusive)
      }
    }
  }

  private func writeQueryTarget(_ target: Target, to w: inout ProtobufWriter) throws {
    let parentPath = (target.collectionGroup != nil)
      ? encodeQueryPath(target.path)
      : encodeQueryPath(target.path.parent)
    w.writeString(fieldNumber: 1, value: parentPath)
    try w.writeMessage(fieldNumber: 2) { sq in
      try writeStructuredQuery(target, to: &sq)
    }
  }

  // MARK: - RunAggregationQuery Encoding / Decoding

  func encodeRunAggregationQueryRequestBytes(query: Query,
                                             aggregates: [AggregateField]) throws -> Data {
    let target = query.toAggregateTarget()
    let parentPath = (target.collectionGroup != nil)
      ? encodeQueryPath(target.path)
      : encodeQueryPath(target.path.parent)
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: parentPath)
    try w.writeMessage(fieldNumber: 2) { saq in
      try saq.writeMessage(fieldNumber: 1) { sq in
        try writeStructuredQuery(target, to: &sq)
      }
      for agg in aggregates {
        writeAggregateField(agg, to: &saq)
      }
    }
    return w.data
  }

  private func writeAggregateField(_ agg: AggregateField, to saq: inout ProtobufWriter) {
    saq.writeMessage(fieldNumber: 3) { aw in
      switch agg {
      case let .count(alias, upTo):
        aw.writeMessage(fieldNumber: 1) { cw in
          if let upTo {
            cw.writeMessage(fieldNumber: 1) { iw in
              iw.writeInt64(fieldNumber: 1, value: upTo)
            }
          }
        }
        aw.writeString(fieldNumber: 7, value: alias)
      case let .sum(field, alias):
        aw.writeMessage(fieldNumber: 2) { sw in
          sw.writeMessage(fieldNumber: 1) { fr in
            fr.writeString(fieldNumber: 2, value: field.serverFormatString)
          }
        }
        aw.writeString(fieldNumber: 7, value: alias)
      case let .average(field, alias):
        aw.writeMessage(fieldNumber: 3) { avgw in
          avgw.writeMessage(fieldNumber: 1) { fr in
            fr.writeString(fieldNumber: 2, value: field.serverFormatString)
          }
        }
        aw.writeString(fieldNumber: 7, value: alias)
      }
    }
  }

  func decodeRunAggregationQueryResponseBytes(_ data: Data) throws -> [String: FirestoreValue] {
    var r = ProtobufReader(data)
    var results: [String: FirestoreValue] = [:]
    while let (fn, wt) = try r.nextTag() {
      if fn == 1 { // result (`AggregationResult`)
        try r.expectWireType(wt, .lengthDelimited)
        var ar = try r.readSubmessage()
        while let (afn, awt) = try ar.nextTag() {
          if afn == 2 { // aggregate_fields (map<string, Value>)
            try ar.expectWireType(awt, .lengthDelimited)
            var entry = try ar.readSubmessage()
            let (k, v) = try readMapEntry(from: &entry)
            results[k.rawValue] = v
          } else {
            try ar.skip(wireType: awt, fieldNumber: afn)
          }
        }
      } else {
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    return results
  }

  private func writeFilter(_ filter: Filter, to w: inout ProtobufWriter) throws {
    switch filter {
    case let .and(sub):
      if sub.count == 1 {
        try writeFilter(sub[0], to: &w)
        return
      }
      try w.writeMessage(fieldNumber: 1) { cf in
        cf.writeEnum(fieldNumber: 1, rawValue: 1) // AND = 1
        for child in sub {
          try cf.writeMessage(fieldNumber: 2) { try writeFilter(child, to: &$0) }
        }
      }
    case let .or(sub):
      if sub.count == 1 {
        try writeFilter(sub[0], to: &w)
        return
      }
      try w.writeMessage(fieldNumber: 1) { cf in
        cf.writeEnum(fieldNumber: 1, rawValue: 2) // OR = 2
        for child in sub {
          try cf.writeMessage(fieldNumber: 2) { try writeFilter(child, to: &$0) }
        }
      }
    case let .field(fp, op, val):
      if op == .equal || op == .notEqual {
        if case .null = val {
          w.writeMessage(fieldNumber: 3) { uf in
            // IS_NULL = 3, IS_NOT_NULL = 5
            uf.writeEnum(fieldNumber: 1, rawValue: op == .equal ? 3 : 5)
            uf.writeMessage(fieldNumber: 2) { fr in
              fr.writeString(fieldNumber: 2, value: fp.serverFormatString)
            }
          }
          return
        }
        if val.isNaNValue {
          w.writeMessage(fieldNumber: 3) { uf in
            // IS_NAN = 2, IS_NOT_NAN = 4
            uf.writeEnum(fieldNumber: 1, rawValue: op == .equal ? 2 : 4)
            uf.writeMessage(fieldNumber: 2) { fr in
              fr.writeString(fieldNumber: 2, value: fp.serverFormatString)
            }
          }
          return
        }
      }
      try w.writeMessage(fieldNumber: 2) { ff in
        ff.writeMessage(fieldNumber: 1) { fr in
          fr.writeString(fieldNumber: 2, value: fp.serverFormatString)
        }
        ff.writeEnum(fieldNumber: 2, rawValue: fieldFilterOpRawValue(op))
        try ff.writeMessage(fieldNumber: 3) { try writeValue(val, to: &$0) }
      }
    }
  }

  private func fieldFilterOpRawValue(_ op: FilterOperator) -> Int32 {
    switch op {
    case .lessThan: return 1
    case .lessThanOrEqual: return 2
    case .greaterThan: return 3
    case .greaterThanOrEqual: return 4
    case .equal: return 5
    case .notEqual: return 6
    case .arrayContains: return 7
    case .in: return 8
    case .arrayContainsAny: return 9
    case .notIn: return 10
    }
  }

  // MARK: - RPC Request / Response Codecs (`Commit`, `BatchGetDocuments`, `Write`)

  func encodeCommitRequestBytes(mutations: [Mutation], transaction: Data = Data()) throws -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    for m in mutations {
      try w.writeMessage(fieldNumber: 2) { try writeMutation(m, to: &$0) }
    }
    w.writeBytes(fieldNumber: 3, value: transaction)
    return w.data
  }

  func encodeBatchGetDocumentsRequestBytes(keys: [DocumentKey]) -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    for k in keys {
      w.writeString(fieldNumber: 2, value: encodeKey(k))
    }
    return w.data
  }

  func decodeBatchGetDocumentsResponseBytes(_ data: Data) throws -> DecodedBatchGetDocument {
    let parsed = try decodeBatchGetDocumentFields(data)
    if let doc = parsed.found {
      return .found(doc)
    }
    if let missingKey = parsed.missingKey {
      return .missing(missingKey)
    }
    return .empty
  }

  /// Decodes a `BatchGetDocumentsResponse` into a `MutableDocument` while preserving field 4
  /// (`read_time`) on both found and missing document responses.
  internal func decodeBatchGetDocumentResult(_ data: Data) throws -> MutableDocument? {
    let parsed = try decodeBatchGetDocumentFields(data)
    if let doc = parsed.found {
      return doc
    }
    if let missingKey = parsed.missingKey {
      guard let rt = parsed.readTime, rt != .zero else {
        throw SerializerError.invalidProto("Got a no document response with no snapshot version")
      }
      return MutableDocument(key: missingKey, state: .noDocument, version: rt, readTime: rt)
    }
    return nil
  }

  private func decodeBatchGetDocumentFields(_ data: Data) throws -> (
    found: MutableDocument?,
    missingKey: DocumentKey?,
    readTime: SnapshotVersion?
  ) {
    var r = ProtobufReader(data)
    var foundDoc: MutableDocument?
    var missingKey: DocumentKey?
    var readTime: SnapshotVersion?
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1: // found (Document)
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        let decoded = try readDocument(from: &sub, requireUpdateTime: true)
        guard decoded.version != .zero else {
          throw SerializerError.invalidProto("Got a document response with no snapshot version")
        }
        foundDoc = decoded
      case 2: // missing (string)
        try r.expectWireType(wt, .lengthDelimited)
        missingKey = try decodeKey(r.readString())
      case 4: // read_time (Timestamp)
        try r.expectWireType(wt, .lengthDelimited)
        var ts = try r.readSubmessage()
        readTime = try readTimestamp(from: &ts)
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    if let doc = foundDoc, let rt = readTime {
      foundDoc = MutableDocument(
        key: doc.key,
        state: doc.state,
        version: doc.version,
        readTime: rt,
        data: doc.data,
        syncState: doc.syncState
      )
    }
    return (foundDoc, missingKey, readTime)
  }

  func encodeWriteHandshakeBytes() -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    return w.data
  }

  func encodeWriteMutationsBytes(mutations: [Mutation], streamToken: Data) throws -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    for m in mutations {
      try w.writeMessage(fieldNumber: 3) { try writeMutation(m, to: &$0) }
    }
    w.writeBytes(fieldNumber: 4, value: streamToken)
    return w.data
  }

  func decodeWriteResponseBytes(_ data: Data) throws -> DecodedWriteResponse {
    var r = ProtobufReader(data)
    var streamID = ""
    var streamToken = Data()
    var commitTime: SnapshotVersion? = nil
    var rawResults: [(updateTime: SnapshotVersion?, transformResults: [FirestoreValue?])] = []

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1: // stream_id
        try r.expectWireType(wt, .lengthDelimited)
        streamID = try r.readString()
      case 2: // stream_token
        try r.expectWireType(wt, .lengthDelimited)
        streamToken = try r.readBytes()
      case 3: // write_results (repeated WriteResult)
        try r.expectWireType(wt, .lengthDelimited)
        var wr = try r.readSubmessage()
        var upd: SnapshotVersion? = nil
        var tr: [FirestoreValue?] = []
        while let (wfn, wwt) = try wr.nextTag() {
          switch wfn {
          case 1: // update_time
            try wr.expectWireType(wwt, .lengthDelimited)
            var ts = try wr.readSubmessage()
            upd = try readTimestamp(from: &ts)
          case 2: // transform_results
            try wr.expectWireType(wwt, .lengthDelimited)
            var vs = try wr.readSubmessage()
            try tr.append(readValue(from: &vs))
          default:
            try wr.skip(wireType: wwt, fieldNumber: wfn)
          }
        }
        rawResults.append((upd, tr))
      case 4: // commit_time
        try r.expectWireType(wt, .lengthDelimited)
        var ts = try r.readSubmessage()
        commitTime = try readTimestamp(from: &ts)
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }

    let fallback = commitTime ?? .zero
    let results = rawResults.map {
      MutationResult(version: $0.updateTime ?? fallback, transformResults: $0.transformResults)
    }
    return DecodedWriteResponse(
      streamID: streamID,
      streamToken: streamToken,
      commitTime: commitTime,
      writeResults: results
    )
  }
}
