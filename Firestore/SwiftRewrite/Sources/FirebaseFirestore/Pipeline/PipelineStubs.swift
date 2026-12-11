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
import Foundation

// MARK: - Internal Deferred Stub Primitives

/// Internal placeholder stage for Enterprise features that are not yet supported in the Firestore
/// Emulator. Emits zero wire payload and fails with `FirestoreErrorCode.unimplemented` at
/// `Pipeline.execute()`.
struct StubbedStage: PipelineStageNode {
  let name: String = ""
  let message: String

  var deferredError: PipelineDeferredError? {
    .unimplemented(message)
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    throw FirestoreErrorCode.unimplemented.makeNSError(description: message)
  }
}

/// Internal placeholder expression for Enterprise features that are not yet supported in the
/// Firestore Emulator. Emits zero wire payload and fails with `FirestoreErrorCode.unimplemented` at
/// `Pipeline.execute()`.
struct StubbedExpression: Expression, PipelineExpressionConvertible {
  let message: String

  var deferredError: PipelineDeferredError? {
    .unimplemented(message)
  }

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    throw FirestoreErrorCode.unimplemented.makeNSError(description: message)
  }
}

// MARK: - Search Public Skeleton Stubs

/// A full-text search against all indexed search fields in the document.
///
/// TODO: Implement `DocumentMatches` once Firestore Emulator supports Search.
public struct DocumentMatches: BooleanExpression, PipelineExpressionConvertible,
  @unchecked Sendable {
  private let stubMessage =
    "TODO: DocumentMatches is not yet implemented pending Firestore Emulator support."

  var deferredError: PipelineDeferredError? {
    .unimplemented(stubMessage)
  }

  /// Creates a document search expression.
  ///
  /// - Parameter query: The text to search for.
  public init(_ query: String) {
    // TODO: Implement DocumentMatches once Firestore Emulator supports Search.
    _ = query
  }

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    throw FirestoreErrorCode.unimplemented.makeNSError(description: stubMessage)
  }
}

/// Represents the relevance score of a document against a search query.
///
/// TODO: Implement `Score` once Firestore Emulator supports Search.
public struct Score: Expression, PipelineExpressionConvertible, @unchecked Sendable {
  private let stubMessage =
    "TODO: Score is not yet implemented pending Firestore Emulator support."

  var deferredError: PipelineDeferredError? {
    .unimplemented(stubMessage)
  }

  /// Creates a search relevance score expression.
  public init() {
    // TODO: Implement Score once Firestore Emulator supports Search.
  }

  func toPipelineValue(databaseID: DatabaseID) throws -> PipelineValue {
    throw FirestoreErrorCode.unimplemented.makeNSError(description: stubMessage)
  }
}

public extension Field {
  /// Calculates the distance between the GeoPoint in this field and a target location.
  ///
  /// TODO: Implement `Field.geoDistance(_:)` once Firestore Emulator supports Search.
  ///
  /// - Parameter location: The target `GeoPoint`.
  /// - Returns: An `Expression` representing the distance in meters.
  func geoDistance(_ location: GeoPoint) -> Expression {
    // TODO: Implement Field.geoDistance(_:) once Firestore Emulator supports Search.
    _ = location
    return StubbedExpression(
      message: "TODO: Field.geoDistance(_:) is not yet implemented pending Firestore Emulator support."
    )
  }
}

public extension Pipeline {
  /// Adds a search stage to the pipeline.
  ///
  /// TODO: Implement `Pipeline.search(...)` once Firestore Emulator supports Search.
  func search(query: Expression,
              languageCode: String? = nil,
              retrievalDepth: Int? = nil,
              sort: [Ordering]? = nil,
              offset: Int? = nil,
              limit: Int? = nil,
              addFields: [Selectable]? = nil) -> Pipeline {
    // TODO: Implement Pipeline.search(...) once Firestore Emulator supports Search.
    _ = (query, languageCode, retrievalDepth, sort, offset, limit, addFields)
    let stage = StubbedStage(
      message: "TODO: Pipeline.search(...) is not yet implemented pending Firestore Emulator support."
    )
    return Pipeline(stages: stages + [stage], db: db)
  }

  /// Adds a search stage to the pipeline using a raw query string.
  ///
  /// TODO: Implement `Pipeline.search(...)` once Firestore Emulator supports Search.
  func search(query: String,
              languageCode: String? = nil,
              retrievalDepth: Int? = nil,
              sort: [Ordering]? = nil,
              offset: Int? = nil,
              limit: Int? = nil,
              addFields: [Selectable]? = nil) -> Pipeline {
    // TODO: Implement Pipeline.search(...) once Firestore Emulator supports Search.
    search(
      query: DocumentMatches(query),
      languageCode: languageCode,
      retrievalDepth: retrievalDepth,
      sort: sort,
      offset: offset,
      limit: limit,
      addFields: addFields
    )
  }
}

// MARK: - ErrorExpression Stub

/// An expression that produces an error with a custom error message.
///
/// TODO: Implement `ErrorExpression` once Firestore Emulator supports this expression.
public class ErrorExpression: FunctionExpression, @unchecked Sendable {
  /// Creates an `ErrorExpression` stub.
  ///
  /// - Parameter errorMessage: The custom error message.
  public init(_ errorMessage: String) {
    // TODO: Implement ErrorExpression once Firestore Emulator supports this expression.
    _ = errorMessage
    super.init(
      deferredStubMessage: "TODO: ErrorExpression is not yet implemented pending Firestore Emulator support."
    )
  }
}
