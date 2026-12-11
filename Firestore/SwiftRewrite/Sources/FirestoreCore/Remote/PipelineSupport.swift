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

/// Enterprise Firestore Pipeline expressions and values (`google.firestore.v1.Value`),
/// encoded directly over the zero-dependency `ProtobufWireCodec`.
public indirect enum PipelineValue: Sendable, Equatable {
  case value(FirestoreValue)
  case fieldReference(String)
  case function(name: String, args: [PipelineValue], options: [String: PipelineValue] = [:])
  case pipeline([PipelineStage])
  case variableReference(String)
  case referencePath(String)
  case map([RawUTF8Key: PipelineValue])
  case array([PipelineValue])

  /// Backwards-compatible alias for `.value(_:)`.
  public static func literal(_ value: FirestoreValue) -> PipelineValue {
    .value(value)
  }

  /// Convenience builder constructing `.map` from string-keyed entries.
  public static func mapFromStrings(_ fields: [String: PipelineValue]) -> PipelineValue {
    var out: [RawUTF8Key: PipelineValue] = [:]
    out.reserveCapacity(fields.count)
    for (k, v) in fields {
      out[RawUTF8Key(k)] = v
    }
    return .map(out)
  }
}

/// Single stage in `google.firestore.v1.Pipeline.Stage`.
public struct PipelineStage: Sendable, Equatable {
  public let name: String
  public let args: [PipelineValue]
  public let options: [String: PipelineValue]

  public init(name: String,
              args: [PipelineValue] = [],
              options: [String: PipelineValue] = [:]) {
    self.name = name
    self.args = args
    self.options = options
  }
}

/// Top-level `google.firestore.v1.StructuredPipeline` message.
public struct StructuredPipeline: Sendable, Equatable {
  public let stages: [PipelineStage]
  public let options: [String: PipelineValue]

  public init(stages: [PipelineStage], options: [String: PipelineValue] = [:]) {
    self.stages = stages
    self.options = options
  }
}

/// Execution options for `google.firestore.v1.ExecutePipelineRequest`.
public struct ExecutePipelineOptions: Sendable, Equatable {
  public var isAtomic: Bool
  public var transaction: Data?
  public var readTime: Timestamp?

  public init(isAtomic: Bool = false,
              transaction: Data? = nil,
              readTime: Timestamp? = nil) {
    self.isAtomic = isAtomic
    self.transaction = transaction
    self.readTime = readTime
  }
}

/// Single row returned in `google.firestore.v1.ExecutePipelineResponse.results`.
///
/// Projection, aggregation, and literal stages omit `Document.name` on the wire, so `key` is
/// optional and both `create_time` (field 3) and `update_time` (field 4) are preserved only when
/// present on the wire.
public struct PipelineDocumentResult: Sendable, Equatable {
  public let key: DocumentKey?
  public let data: ObjectValue
  public let createTime: Timestamp?
  public let updateTime: Timestamp?

  public init(key: DocumentKey? = nil,
              data: ObjectValue = ObjectValue(),
              createTime: Timestamp? = nil,
              updateTime: Timestamp? = nil) {
    self.key = key
    self.data = data
    self.createTime = createTime
    self.updateTime = updateTime
  }
}

/// Backwards-compatible alias for `PipelineDocumentResult`.
public typealias PipelineResult = PipelineDocumentResult

/// Merged result returned from executing an Enterprise Pipeline stream.
public struct PipelineExecutionResult: Sendable, Equatable {
  public let results: [PipelineDocumentResult]
  public let executionTime: Timestamp?
  public let transaction: Data?
  public let explainStatsBytes: Data?

  public init(results: [PipelineDocumentResult],
              executionTime: Timestamp? = nil,
              transaction: Data? = nil,
              explainStatsBytes: Data? = nil) {
    self.results = results
    self.executionTime = executionTime
    self.transaction = transaction
    self.explainStatsBytes = explainStatsBytes
  }
}

extension RemoteSerializer {
  /// `TransactionOptions.ConcurrencyMode.OPTIMISTIC` enum wire value.
  private static let transactionConcurrencyModeOptimistic: Int32 = 1

  /// Encodes a `google.firestore.v1.ExecutePipelineRequest` message to protobuf wire bytes.
  public func encodeExecutePipelineRequestBytes(_ pipeline: StructuredPipeline,
                                                options: ExecutePipelineOptions = .init()) throws
    -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    try w.writeMessage(fieldNumber: 2) { spw in
      try writeStructuredPipeline(pipeline, to: &spw)
    }
    if let tx = options.transaction {
      w.writeBytes(fieldNumber: 5, value: tx, emitDefault: true)
      if options.isAtomic {
        w.writeBool(fieldNumber: 9, value: true)
      }
    } else if options.isAtomic {
      // Field 6 (`new_transaction`): TransactionOptions {
      //   read_write (3): ReadWrite { concurrency_mode (2): OPTIMISTIC (1) }
      // }
      w.writeMessage(fieldNumber: 6) { txOpts in
        txOpts.writeMessage(fieldNumber: 3) { rw in
          rw.writeEnum(fieldNumber: 2, rawValue: Self.transactionConcurrencyModeOptimistic)
        }
      }
      // Field 9 (`auto_commit_transaction`): true
      w.writeBool(fieldNumber: 9, value: true)
    } else if let readTime = options.readTime {
      w.writeMessage(fieldNumber: 7) { tw in
        writeTimestamp(readTime, to: &tw)
      }
    }
    return w.data
  }

  /// Backwards-compatible overload accepting `pipeline:` and optional `readTime:`.
  public func encodeExecutePipelineRequestBytes(pipeline: StructuredPipeline,
                                                readTime: SnapshotVersion? = nil) throws -> Data {
    try encodeExecutePipelineRequestBytes(
      pipeline,
      options: ExecutePipelineOptions(readTime: readTime)
    )
  }

  /// Encodes a standalone `PipelineValue` into `google.firestore.v1.Value` wire bytes.
  public func encodePipelineValueBytes(_ value: PipelineValue) throws -> Data {
    var w = ProtobufWriter()
    try writePipelineValue(value, to: &w)
    return w.data
  }

  /// Decodes a single `google.firestore.v1.ExecutePipelineResponse` frame from wire bytes.
  public func decodeExecutePipelineResponseBytes(_ data: Data) throws -> PipelineExecutionResult {
    var r = ProtobufReader(data)
    var tx: Data? = nil
    var rows: [PipelineDocumentResult] = []
    var execTime: Timestamp? = nil
    var explainStatsBytes: Data? = nil
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1: // transaction
        try r.expectWireType(wt, .lengthDelimited)
        tx = try r.readBytes()
      case 2: // results (repeated Document)
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try rows.append(readPipelineDocument(from: &sub))
      case 3: // execution_time
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        execTime = try readTimestamp(from: &sub)
      case 4: // explain_stats (ExplainStats)
        try r.expectWireType(wt, .lengthDelimited)
        explainStatsBytes = try r.readBytes()
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    return PipelineExecutionResult(
      results: rows,
      executionTime: execTime,
      transaction: tx,
      explainStatsBytes: explainStatsBytes
    )
  }

  private func readPipelineDocument(from r: inout ProtobufReader) throws -> PipelineDocumentResult {
    var name: String? = nil
    var fields: [RawUTF8Key: FirestoreValue] = [:]
    var createTime: Timestamp? = nil
    var updateTime: Timestamp? = nil
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1: // name (optional in pipeline results)
        try r.expectWireType(wt, .lengthDelimited)
        let rawName = try r.readString()
        if !rawName.isEmpty {
          name = rawName
        }
      case 2: // fields map entry
        try r.expectWireType(wt, .lengthDelimited)
        var entryReader = try r.readSubmessage()
        let (k, v) = try readMapEntry(from: &entryReader, logicalDepth: 1)
        fields[k] = v
      case 3: // create_time
        try r.expectWireType(wt, .lengthDelimited)
        var tsReader = try r.readSubmessage()
        createTime = try readTimestamp(from: &tsReader)
      case 4: // update_time
        try r.expectWireType(wt, .lengthDelimited)
        var tsReader = try r.readSubmessage()
        updateTime = try readTimestamp(from: &tsReader)
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    let key = try name.map { try decodeKey($0) }
    return PipelineDocumentResult(
      key: key,
      data: ObjectValue(fields),
      createTime: createTime,
      updateTime: updateTime
    )
  }

  private func writeStructuredPipeline(_ sp: StructuredPipeline,
                                       to w: inout ProtobufWriter) throws {
    try w.writeMessage(fieldNumber: 1) { pw in
      for stage in sp.stages {
        try pw.writeMessage(fieldNumber: 1) { sw in
          try writeStage(stage, to: &sw)
        }
      }
    }
    try writePipelineStringMap(sp.options, fieldNumber: 2, to: &w)
  }

  private func writeStage(_ stage: PipelineStage, to w: inout ProtobufWriter) throws {
    w.writeString(fieldNumber: 1, value: stage.name)
    for arg in stage.args {
      try w.writeMessage(fieldNumber: 2) { vw in
        try writePipelineValue(arg, to: &vw)
      }
    }
    try writePipelineStringMap(stage.options, fieldNumber: 3, to: &w)
  }

  private func writePipelineValue(_ value: PipelineValue, to w: inout ProtobufWriter) throws {
    switch value {
    case let .value(fv):
      try writeValue(fv, to: &w)
    case let .referencePath(path):
      // Oneof arm: always emit tag even for empty `""` (required by `collection_group` args[0]).
      w.writeString(fieldNumber: 5, value: path, emitDefault: true)
    case let .map(entries):
      try w.writeMessage(fieldNumber: 6) { mw in
        for key in entries.keys.sorted() {
          guard let val = entries[key] else { continue }
          try mw.writeMessage(fieldNumber: 1) { entry in
            entry.writeString(fieldNumber: 1, value: key.rawValue)
            try entry.writeMessage(fieldNumber: 2) { vw in
              try writePipelineValue(val, to: &vw)
            }
          }
        }
      }
    case let .array(elements):
      try w.writeMessage(fieldNumber: 9) { aw in
        for element in elements {
          try aw.writeMessage(fieldNumber: 1) { ew in
            try writePipelineValue(element, to: &ew)
          }
        }
      }
    case let .fieldReference(path):
      w.writeString(fieldNumber: 19, value: path, emitDefault: true)
    case let .function(name, args, options):
      try w.writeMessage(fieldNumber: 20) { fw in
        fw.writeString(fieldNumber: 1, value: name)
        for arg in args {
          try fw.writeMessage(fieldNumber: 2) { aw in
            try writePipelineValue(arg, to: &aw)
          }
        }
        try writePipelineStringMap(options, fieldNumber: 3, to: &fw)
      }
    case let .pipeline(stages):
      try w.writeMessage(fieldNumber: 21) { pw in
        for stage in stages {
          try pw.writeMessage(fieldNumber: 1) { sw in
            try writeStage(stage, to: &sw)
          }
        }
      }
    case let .variableReference(name):
      w.writeString(fieldNumber: 22, value: name, emitDefault: true)
    }
  }

  private func writePipelineStringMap(_ map: [String: PipelineValue],
                                      fieldNumber: Int,
                                      to w: inout ProtobufWriter) throws {
    let sortedKeys = map.keys.sorted { FirestoreCompare.utf8($0, $1) == .ascending }
    for key in sortedKeys {
      guard let val = map[key] else { continue }
      try w.writeMessage(fieldNumber: fieldNumber) { entry in
        entry.writeString(fieldNumber: 1, value: key)
        try entry.writeMessage(fieldNumber: 2) { vw in
          try writePipelineValue(val, to: &vw)
        }
      }
    }
  }
}
