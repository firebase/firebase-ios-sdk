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
//   C++:     Firestore/core/src/core/pipeline_util.{h,cc}, remote/serializer.cc (`ExecutePipeline`)
//   Android: firebase-firestore/.../Pipeline.java
//   Web:     packages/firestore/src/core/pipeline.ts
// Swift divergence: encodes and decodes `ExecutePipeline` protobuf wire payloads directly via
// `ProtobufWireCodec` on `FirestoreSerializer`.

import FirestoreTransport
import Foundation

/// Enterprise Firestore Pipeline expressions and stages (`google.firestore.v1.StructuredPipeline`),
/// encoded directly over the zero-dependency `ProtobufWireCodec`.
public indirect enum PipelineValue: Sendable, Equatable {
  case literal(FirestoreValue)
  case fieldReference(String)
  case variableReference(String)
  case function(name: String, args: [PipelineValue], options: [RawUTF8Key: PipelineValue] = [:])
  case pipeline([PipelineStage])
}

public struct PipelineStage: Sendable, Equatable {
  public let name: String
  public let args: [PipelineValue]
  public let options: [RawUTF8Key: PipelineValue]

  public init(name: String,
              args: [PipelineValue] = [],
              options: [RawUTF8Key: PipelineValue] = [:]) {
    self.name = name
    self.args = args
    self.options = options
  }
}

public struct StructuredPipeline: Sendable, Equatable {
  public let stages: [PipelineStage]
  public let options: [RawUTF8Key: PipelineValue]

  public init(stages: [PipelineStage], options: [RawUTF8Key: PipelineValue] = [:]) {
    self.stages = stages
    self.options = options
  }
}

/// Single row returned in `google.firestore.v1.ExecutePipelineResponse.results`.
///
/// Projection, aggregation, and computed stages omit `Document.name` on the wire, so `key` is
/// optional and both `create_time` (field 3) and `update_time` (field 4) are preserved.
public struct PipelineResult: Sendable, Equatable {
  public let key: DocumentKey?
  public let data: ObjectValue
  public let createTime: SnapshotVersion?
  public let updateTime: SnapshotVersion?

  public init(key: DocumentKey? = nil,
              data: ObjectValue = ObjectValue(),
              createTime: SnapshotVersion? = nil,
              updateTime: SnapshotVersion? = nil) {
    self.key = key
    self.data = data
    self.createTime = createTime
    self.updateTime = updateTime
  }
}

public struct PipelineExecutionResult: Sendable, Equatable {
  public let results: [PipelineResult]
  public let executionTime: SnapshotVersion?
  public let transaction: Data?

  public init(results: [PipelineResult],
              executionTime: SnapshotVersion? = nil,
              transaction: Data? = nil) {
    self.results = results
    self.executionTime = executionTime
    self.transaction = transaction
  }
}

extension FirestoreSerializer {
  public func encodeExecutePipelineRequestBytes(pipeline: StructuredPipeline,
                                                readTime: SnapshotVersion? = nil) throws -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    try w.writeMessage(fieldNumber: 2) { spw in
      try writeStructuredPipeline(pipeline, to: &spw)
    }
    if let readTime {
      w.writeMessage(fieldNumber: 7) { tw in
        writeTimestamp(readTime, to: &tw)
      }
    }
    return w.data
  }

  public func decodeExecutePipelineResponseBytes(_ data: Data) throws -> PipelineExecutionResult {
    var r = ProtobufReader(data)
    var tx: Data? = nil
    var rows: [PipelineResult] = []
    var execTime: SnapshotVersion? = nil
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        tx = try r.readBytes()
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try rows.append(readPipelineDocument(from: &sub))
      case 3:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        execTime = try readTimestamp(from: &sub)
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    return PipelineExecutionResult(results: rows, executionTime: execTime, transaction: tx)
  }

  private func readPipelineDocument(from r: inout ProtobufReader) throws -> PipelineResult {
    var name: String? = nil
    var fields: [RawUTF8Key: FirestoreValue] = [:]
    var createTime: SnapshotVersion? = nil
    var updateTime: SnapshotVersion? = nil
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
        let (k, v) = try readMapEntry(from: &entryReader)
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
    return PipelineResult(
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
    try writePipelineMap(sp.options, fieldNumber: 2, to: &w)
  }

  private func writeStage(_ stage: PipelineStage, to w: inout ProtobufWriter) throws {
    w.writeString(fieldNumber: 1, value: stage.name)
    for arg in stage.args {
      try w.writeMessage(fieldNumber: 2) { vw in
        try writePipelineValue(arg, to: &vw)
      }
    }
    try writePipelineMap(stage.options, fieldNumber: 3, to: &w)
  }

  private func writePipelineValue(_ value: PipelineValue, to w: inout ProtobufWriter) throws {
    switch value {
    case let .literal(fv):
      try writeValue(fv, to: &w)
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
        try writePipelineMap(options, fieldNumber: 3, to: &fw)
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

  private func writePipelineMap(_ map: [RawUTF8Key: PipelineValue],
                                fieldNumber: Int,
                                to w: inout ProtobufWriter) throws {
    for key in map.keys.sorted() {
      guard let val = map[key] else { continue }
      try w.writeMessage(fieldNumber: fieldNumber) { entry in
        entry.writeString(fieldNumber: 1, value: key.rawValue)
        try entry.writeMessage(fieldNumber: 2) { vw in
          try writePipelineValue(val, to: &vw)
        }
      }
    }
  }
}

extension FirestoreEngine {
  private static let executePipelineRPCPath = "/google.firestore.v1.Firestore/ExecutePipeline"

  /// Executes an Enterprise Firestore Pipeline via server-streaming
  /// `/google.firestore.v1.Firestore/ExecutePipeline`.
  public func executePipeline(_ pipeline: StructuredPipeline,
                              readTime: SnapshotVersion? = nil) async throws
    -> PipelineExecutionResult {
    let reqBytes = try serializer.encodeExecutePipelineRequestBytes(
      pipeline: pipeline,
      readTime: readTime
    )
    return try await runRawServerStreamPipeline(
      path: Self.executePipelineRPCPath,
      requestBytes: reqBytes
    )
  }
}
