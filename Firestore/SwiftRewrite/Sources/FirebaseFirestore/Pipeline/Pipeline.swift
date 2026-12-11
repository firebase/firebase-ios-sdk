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

/// The `Pipeline` class provides a flexible and expressive framework for building complex data
/// transformation and query pipelines for Firestore.
public class Pipeline: @unchecked Sendable {
  let stages: [any PipelineStageNode]
  let db: Firestore?

  var deferredError: PipelineDeferredError? {
    let errors = stages.compactMap(\.deferredError)
    return PipelineDeferredError.combine(errors, separator: ", ")
  }

  init(stages: [any PipelineStageNode], db: Firestore?) {
    self.stages = stages
    self.db = db
  }

  /// Options that control the execution of a `Pipeline`.
  public struct ExecuteOptions: Sendable {
    /// Whether the pipeline should execute atomically inside a single transaction.
    public var isAtomic: Bool

    public init(isAtomic: Bool = false) {
      self.isAtomic = isAtomic
    }
  }

  /// A `Pipeline.Snapshot` contains the results of a pipeline execution.
  public struct Snapshot: Sendable {
    /// An array of all the results in the `Pipeline.Snapshot`.
    public let results: [PipelineResult]

    /// The time at which the pipeline producing this result was executed.
    public let executionTime: Timestamp

    init(coreResult: PipelineExecutionResult, firestore: Firestore) {
      executionTime = coreResult.executionTime.map(toPublicTimestamp)
        ?? toPublicTimestamp(FirestoreCore.Timestamp(seconds: 0, nanoseconds: 0))
      results = coreResult.results.map {
        PipelineResult(coreResult: $0, firestore: firestore)
      }
    }
  }

  func buildCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let err = deferredError {
      throw err.toNSError()
    }
    var out: [PipelineStage] = []
    out.reserveCapacity(stages.count)
    for stage in stages {
      try out.append(contentsOf: stage.toCoreStages(databaseID: databaseID))
    }
    return out
  }

  func buildStructuredPipeline(databaseID: DatabaseID) throws -> StructuredPipeline {
    try StructuredPipeline(stages: buildCoreStages(databaseID: databaseID))
  }

  /// Executes the defined pipeline and returns a `Pipeline.Snapshot` containing the results.
  public func execute() async throws -> Pipeline.Snapshot {
    try await execute(options: .init())
  }

  /// Executes the defined pipeline with the specified options and returns a `Pipeline.Snapshot`
  /// containing the results.
  public func execute(options: Pipeline.ExecuteOptions) async throws -> Pipeline.Snapshot {
    // Check if isolated subcollection execution is being attempted.
    guard let db else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "This pipeline was created without a database (e.g., as a subcollection pipeline) and cannot be executed directly. It can only be used as part of another pipeline."
      )
    }

    // Check if any deferred validation or unimplemented stub errors occurred during construction.
    if let err = deferredError {
      throw err.toNSError()
    }

    let structuredPipeline: StructuredPipeline
    do {
      structuredPipeline = try buildStructuredPipeline(databaseID: db.databaseID)
    } catch {
      throw FirestoreErrorMapper.map(error)
    }

    let coreOptions = ExecutePipelineOptions(isAtomic: options.isAtomic)
    let coreResult = try await db.executePipeline(structuredPipeline, options: coreOptions)
    return Pipeline.Snapshot(coreResult: coreResult, firestore: db)
  }

  /// Adds new fields to outputs from previous stages.
  public func addFields(_ selectables: [Selectable]) -> Pipeline {
    Pipeline(stages: stages + [AddFieldsStage(selectables: selectables)], db: db)
  }

  /// Adds window function results to the output documents of the pipeline.
  public func addWindowFields(window: WindowSpec = WindowSpec(),
                              fields: [WindowField],
                              options: [String: Sendable]? = nil) -> Pipeline {
    let stage = AddWindowFieldsStage(window: window, fields: fields, options: options)
    return Pipeline(stages: stages + [stage], db: db)
  }

  /// Removes fields from outputs of previous stages.
  public func removeFields(_ fields: [Field]) -> Pipeline {
    Pipeline(stages: stages + [RemoveFieldsStage(fields: fields)], db: db)
  }

  /// Removes fields from outputs of previous stages using field names.
  public func removeFields(_ fields: [String]) -> Pipeline {
    Pipeline(stages: stages + [RemoveFieldsStage(fields: fields)], db: db)
  }

  /// Selects or creates a set of fields from the outputs of previous stages.
  public func select(_ selections: [Selectable]) -> Pipeline {
    Pipeline(stages: stages + [SelectStage(selections: selections)], db: db)
  }

  /// Selects a set of fields from the outputs of previous stages using field names.
  public func select(_ selections: [String]) -> Pipeline {
    let fieldSelections = selections.map { Field($0) }
    return Pipeline(stages: stages + [SelectStage(selections: fieldSelections)], db: db)
  }

  /// Filters documents from previous stages, including only those matching `condition`.
  public func `where`(_ condition: BooleanExpression) -> Pipeline {
    Pipeline(stages: stages + [WhereStage(condition: condition)], db: db)
  }

  /// Skips the first `offset` number of documents from the results of previous stages.
  public func offset(_ offset: Int32) -> Pipeline {
    Pipeline(stages: stages + [OffsetStage(offset)], db: db)
  }

  /// Limits the maximum number of documents returned by previous stages to `limit`.
  public func limit(_ limit: Int32) -> Pipeline {
    Pipeline(stages: stages + [LimitStage(limit)], db: db)
  }

  /// Defines one or more variables in the pipeline's scope.
  public func define(_ variables: [AliasedExpression]) -> Pipeline {
    Pipeline(stages: stages + [DefineStage(variables: variables)], db: db)
  }

  /// Returns a set of distinct documents based on specified grouping field names.
  public func distinct(_ groups: [String]) -> Pipeline {
    let fieldGroups = groups.map { Field($0) }
    return Pipeline(stages: stages + [DistinctStage(groups: fieldGroups)], db: db)
  }

  /// Returns a set of distinct documents based on specified `Selectable` expressions.
  public func distinct(_ groups: [Selectable]) -> Pipeline {
    Pipeline(stages: stages + [DistinctStage(groups: groups)], db: db)
  }

  /// Performs optionally grouped aggregation operations on documents from previous stages.
  public func aggregate(_ aggregates: [AliasedAggregate],
                        groups: [Selectable]? = nil) -> Pipeline {
    let stage = AggregateStage(accumulators: aggregates, groups: groups)
    return Pipeline(stages: stages + [stage], db: db)
  }

  /// Performs a vector similarity search, ordering results by similarity.
  public func findNearest(field: Field,
                          vectorValue: VectorValue,
                          distanceMeasure: DistanceMeasure,
                          limit: Int? = nil,
                          distanceField: String? = nil) -> Pipeline {
    let stage = FindNearestStage(
      field: field,
      vectorValue: vectorValue,
      distanceMeasure: distanceMeasure,
      limit: limit,
      distanceField: distanceField
    )
    return Pipeline(stages: stages + [stage], db: db)
  }

  /// Sorts documents from previous stages based on one or more `Ordering` criteria.
  public func sort(_ orderings: [Ordering]) -> Pipeline {
    Pipeline(stages: stages + [SortStage(orderings: orderings)], db: db)
  }

  /// Fully overwrites document fields with those from a nested map identified by `expression`.
  public func replace(with expression: Expression) -> Pipeline {
    Pipeline(stages: stages + [ReplaceWithStage(expr: expression)], db: db)
  }

  /// Fully overwrites document fields with those from a nested map identified by `fieldName`.
  public func replace(with fieldName: String) -> Pipeline {
    Pipeline(stages: stages + [ReplaceWithStage(expr: Field(fieldName))], db: db)
  }

  /// Performs pseudo-random sampling of input documents, returning a specific count.
  public func sample(count: Int64) -> Pipeline {
    Pipeline(stages: stages + [SampleStage(count: count)], db: db)
  }

  /// Performs pseudo-random sampling of input documents, returning a percentage.
  public func sample(percentage: Double) -> Pipeline {
    Pipeline(stages: stages + [SampleStage(percentage: percentage)], db: db)
  }

  /// Performs a union of all documents from this pipeline and `other`, including duplicates.
  public func union(with other: Pipeline) -> Pipeline {
    Pipeline(stages: stages + [UnionStage(other: other)], db: db)
  }

  /// Takes an array field from input documents and outputs a new document for each element.
  public func unnest(_ field: Selectable, indexField: String? = nil) -> Pipeline {
    Pipeline(stages: stages + [UnnestStage(field: field, indexField: indexField)], db: db)
  }

  /// Adds a generic stage to the pipeline by specifying its name and parameters.
  public func rawStage(name: String,
                       params: [Sendable],
                       options: [String: Sendable]? = nil) -> Pipeline {
    let stage = RawStage(name: name, params: params, options: options)
    return Pipeline(stages: stages + [stage], db: db)
  }

  /// Converts this `Pipeline` into an expression that evaluates to an array of results.
  public func toArrayExpression() -> Expression {
    FunctionExpression(functionName: "array", args: [PipelineExpression(self)])
  }

  /// Converts this `Pipeline` into an expression that evaluates to a single scalar result.
  public func toScalarExpression() -> Expression {
    FunctionExpression(functionName: "scalar", args: [PipelineExpression(self)])
  }

  /// Appends a `delete` stage to the pipeline.
  public func delete() -> Pipeline {
    Pipeline(stages: stages + [DeleteStage()], db: db)
  }

  /// Appends an `update` stage modifying specified fields using variadic expressions.
  public func update(_ fields: Selectable...) -> Pipeline {
    update(fields)
  }

  /// Appends an `update` stage modifying specified fields using an array of expressions.
  public func update(_ fields: [Selectable]) -> Pipeline {
    Pipeline(stages: stages + [UpdateStage(fields: fields)], db: db)
  }

  /// Appends an `insert` stage to the pipeline to create new documents in Firestore.
  public func insert(collectionPath: String? = nil,
                     documentIdExpression: Expression? = nil) -> Pipeline {
    let stage = InsertStage(
      collectionPath: collectionPath,
      documentIdExpression: documentIdExpression
    )
    return Pipeline(stages: stages + [stage], db: db)
  }

  /// Appends an in-place `upsert` stage using variadic additional fields.
  public func upsert(_ additionalFields: Selectable...) -> Pipeline {
    upsert(additionalFields)
  }

  /// Appends an in-place `upsert` stage using an array of additional fields.
  public func upsert(_ additionalFields: [Selectable]) -> Pipeline {
    let stage = UpsertStage(
      additionalFields: additionalFields,
      collectionPath: nil,
      documentIdExpression: nil
    )
    return Pipeline(stages: stages + [stage], db: db)
  }

  /// Appends a target-collection `upsert` stage writing each document into `collectionPath`.
  public func upsert(collectionPath: String,
                     documentIdExpression: Expression? = nil,
                     additionalFields: [Selectable] = []) -> Pipeline {
    let stage = UpsertStage(
      additionalFields: additionalFields,
      collectionPath: collectionPath,
      documentIdExpression: documentIdExpression
    )
    return Pipeline(stages: stages + [stage], db: db)
  }
}
