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

  public init(
    name: String,
    args: [PipelineValue] = [],
    options: [RawUTF8Key: PipelineValue] = [:]
  ) {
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

public struct PipelineExecutionResult: Sendable, Equatable {
  public let results: [MutableDocument]
  public let executionTime: SnapshotVersion?
  public let transaction: Data?

  public init(
    results: [MutableDocument],
    executionTime: SnapshotVersion? = nil,
    transaction: Data? = nil
  ) {
    self.results = results
    self.executionTime = executionTime
    self.transaction = transaction
  }
}

extension FirestoreSerializer {
  public func encodeExecutePipelineRequestBytes(
    pipeline: StructuredPipeline,
    readTime: SnapshotVersion? = nil
  ) throws -> Data {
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
    var docs: [MutableDocument] = []
    var execTime: SnapshotVersion? = nil
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        tx = try r.readBytes()
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        docs.append(try readDocument(from: &sub))
      case 3:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        execTime = try readTimestamp(from: &sub)
      default:
        try r.skip(wireType: wt)
      }
    }
    return PipelineExecutionResult(results: docs, executionTime: execTime, transaction: tx)
  }

  private func writeStructuredPipeline(_ sp: StructuredPipeline, to w: inout ProtobufWriter) throws {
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
    case .literal(let fv):
      try writeValue(fv, to: &w)
    case .fieldReference(let path):
      w.writeString(fieldNumber: 19, value: path, emitDefault: true)
    case .function(let name, let args, let options):
      try w.writeMessage(fieldNumber: 20) { fw in
        fw.writeString(fieldNumber: 1, value: name)
        for arg in args {
          try fw.writeMessage(fieldNumber: 2) { aw in
            try writePipelineValue(arg, to: &aw)
          }
        }
        try writePipelineMap(options, fieldNumber: 3, to: &fw)
      }
    case .pipeline(let stages):
      try w.writeMessage(fieldNumber: 21) { pw in
        for stage in stages {
          try pw.writeMessage(fieldNumber: 1) { sw in
            try writeStage(stage, to: &sw)
          }
        }
      }
    case .variableReference(let name):
      w.writeString(fieldNumber: 22, value: name, emitDefault: true)
    }
  }

  private func writePipelineMap(
    _ map: [RawUTF8Key: PipelineValue],
    fieldNumber: Int,
    to w: inout ProtobufWriter
  ) throws {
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

  /// Executes an Enterprise Firestore Pipeline via server-streaming `/google.firestore.v1.Firestore/ExecutePipeline`.
  public func executePipeline(
    _ pipeline: StructuredPipeline,
    readTime: SnapshotVersion? = nil
  ) async throws -> PipelineExecutionResult {
    let serializer = FirestoreSerializer(databaseID: databaseID)
    let reqBytes = try serializer.encodeExecutePipelineRequestBytes(pipeline: pipeline, readTime: readTime)
    return try await runRawServerStreamPipeline(path: Self.executePipelineRPCPath, requestBytes: reqBytes)
  }
}
