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

// MARK: - Source Stages

struct CollectionSource: PipelineStageNode {
  let name: String = "collection"
  private let path: String

  init(collection: CollectionReference, db: Firestore) {
    if collection.firestore.databaseID != db.databaseID {
      let refDB = collection.firestore.databaseID
      let targetDB = db.databaseID
      throwInvalidArgument(
        "Invalid CollectionReference. The project ID (\"\(refDB.projectID)\") or the database "
          + "(\"\(refDB.databaseID)\") does not match the project ID (\"\(targetDB.projectID)\") "
          + "and database (\"\(targetDB.databaseID)\") of the target database of this Pipeline."
      )
    }
    path = collection.path
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    _ = databaseID
    return [
      PipelineStage(
        name: name,
        args: [.referencePath(PipelineHelper.ensureLeadingSlash(path))]
      ),
    ]
  }
}

struct SubcollectionStage: PipelineStageNode {
  let name: String = "subcollection"
  private let path: String

  init(path: String) {
    self.path = path
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    _ = databaseID
    return [
      PipelineStage(
        name: name,
        args: [.value(.string(path))]
      ),
    ]
  }
}

struct CollectionGroupSource: PipelineStageNode {
  let name: String = "collection_group"
  private let collectionId: String

  init(collectionId: String) {
    self.collectionId = collectionId
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    _ = databaseID
    return [
      PipelineStage(
        name: name,
        args: [.referencePath(""), .value(.string(collectionId))]
      ),
    ]
  }
}

struct DatabaseSource: PipelineStageNode {
  let name: String = "database"

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    _ = databaseID
    return [PipelineStage(name: name)]
  }
}

struct DocumentsSource: PipelineStageNode {
  let name: String = "documents"
  private let documentPaths: [String]

  init(docs: [DocumentReference], db: Firestore) {
    var paths: [String] = []
    paths.reserveCapacity(docs.count)
    for doc in docs {
      if doc.firestore.databaseID != db.databaseID {
        let refDB = doc.firestore.databaseID
        let targetDB = db.databaseID
        throwInvalidArgument(
          "Invalid DocumentReference. The project ID (\"\(refDB.projectID)\") or the database "
            + "(\"\(refDB.databaseID)\") does not match the project ID "
            + "(\"\(targetDB.projectID)\") and database (\"\(targetDB.databaseID)\") of the "
            + "target database of this Pipeline."
        )
      }
      paths.append(PipelineHelper.ensureLeadingSlash(doc.path))
    }
    documentPaths = paths
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    _ = databaseID
    return [
      PipelineStage(
        name: name,
        args: documentPaths.map { .referencePath($0) }
      ),
    ]
  }
}

struct LiteralsSource: PipelineStageNode {
  let name: String = "literals"
  private let documents: [[String: Expression]]
  let deferredError: PipelineDeferredError?

  init(data: [[String: Sendable]]) {
    if data.isEmpty {
      documents = []
      deferredError = .invalidArgument("The 'literals' stage requires at least one document.")
      return
    }
    var errors: [PipelineDeferredError] = []
    var parsedDocs: [[String: Expression]] = []
    parsedDocs.reserveCapacity(data.count)

    for doc in data {
      var docExprs: [String: Expression] = [:]
      docExprs.reserveCapacity(doc.count)
      for key in doc.keys.sorted() {
        let val = doc[key]
        let validationErrors = PipelineHelper.validateLiteralsValue(val, fieldPath: key)
        if !validationErrors.isEmpty {
          for msg in validationErrors {
            errors.append(.invalidArgument(msg))
          }
          docExprs[key] = Constant.nil
        } else {
          let expr = PipelineHelper.sendableToExpr(val)
          if let err = PipelineHelper.deferredError(for: expr) {
            errors.append(err)
          }
          docExprs[key] = expr
        }
      }
      parsedDocs.append(docExprs)
    }

    documents = parsedDocs
    deferredError = PipelineDeferredError.combine(errors)
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let deferredError {
      throw deferredError.toNSError()
    }
    let args: [PipelineValue] = try documents.map { doc in
      var fields: [RawUTF8Key: PipelineValue] = [:]
      fields.reserveCapacity(doc.count)
      for (key, expr) in doc {
        fields[RawUTF8Key(key)] = try PipelineHelper.toPipelineValue(expr, databaseID: databaseID)
      }
      return .map(fields)
    }
    return [PipelineStage(name: name, args: args)]
  }
}

struct QueryConvertedStages: PipelineStageNode {
  let name: String
  private let coreStages: [PipelineStage]

  init(stages: [PipelineStage]) {
    coreStages = stages
    name = stages.first?.name ?? "query"
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    _ = databaseID
    return coreStages
  }
}

struct DeferredErrorStage: PipelineStageNode {
  let name: String
  let deferredError: PipelineDeferredError?

  init(name: String, error: PipelineDeferredError) {
    self.name = name
    deferredError = error
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    _ = databaseID
    if let deferredError {
      throw deferredError.toNSError()
    }
    return []
  }
}

// MARK: - Transformation & Query Stages

struct WhereStage: PipelineStageNode {
  let name: String = "where"
  private let condition: BooleanExpression
  let deferredError: PipelineDeferredError?

  init(condition: BooleanExpression) {
    self.condition = condition
    deferredError = PipelineHelper.deferredError(for: condition)
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let deferredError {
      throw deferredError.toNSError()
    }
    let val = try PipelineHelper.toPipelineValue(condition, databaseID: databaseID)
    return [PipelineStage(name: name, args: [val])]
  }
}

struct LimitStage: PipelineStageNode {
  let name: String = "limit"
  private let limit: Int32

  init(_ limit: Int32) {
    self.limit = limit
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    _ = databaseID
    return [PipelineStage(name: name, args: [.value(.integer(Int64(limit)))])]
  }
}

struct OffsetStage: PipelineStageNode {
  let name: String = "offset"
  private let offset: Int32

  init(_ offset: Int32) {
    self.offset = offset
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    _ = databaseID
    return [PipelineStage(name: name, args: [.value(.integer(Int64(offset)))])]
  }
}

struct AddFieldsStage: PipelineStageNode {
  let name: String = "add_fields"
  private let fields: [String: Expression]
  let deferredError: PipelineDeferredError?

  init(selectables: [Selectable]) {
    let (map, error) = PipelineHelper.selectablesToMap(selectables)
    fields = map
    deferredError = error
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let deferredError {
      throw deferredError.toNSError()
    }
    var entries: [RawUTF8Key: PipelineValue] = [:]
    entries.reserveCapacity(fields.count)
    for (key, expr) in fields {
      entries[RawUTF8Key(key)] = try PipelineHelper.toPipelineValue(expr, databaseID: databaseID)
    }
    return [PipelineStage(name: name, args: [.map(entries)])]
  }
}

struct AddWindowFieldsStage: PipelineStageNode {
  let name: String = "add_window_fields"
  private let window: WindowSpec
  private let fields: [String: any PipelineWindowFieldConvertible]
  private let options: [String: Sendable]?
  let deferredError: PipelineDeferredError?

  init(window: WindowSpec, fields: [WindowField], options: [String: Sendable]? = nil) {
    self.window = window
    self.options = options
    var errors: [PipelineDeferredError] = []
    if let winErr = window.deferredError {
      errors.append(winErr)
    }
    let (fieldMap, fieldsErr) = PipelineHelper.windowFieldsToMap(fields)
    if let fieldsErr {
      errors.append(fieldsErr)
    }
    if let options {
      for key in options.keys.sorted() {
        let expr = PipelineHelper.sendableToExpr(options[key])
        if let err = PipelineHelper.deferredError(for: expr) {
          errors.append(err)
        }
      }
    }
    self.fields = fieldMap
    deferredError = PipelineDeferredError.combine(errors)
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let deferredError {
      throw deferredError.toNSError()
    }
    let windowVal = try window.toPipelineValue(databaseID: databaseID)
    var fieldEntries: [RawUTF8Key: PipelineValue] = [:]
    fieldEntries.reserveCapacity(fields.count)
    for (key, field) in fields {
      fieldEntries[RawUTF8Key(key)] = try field.toPipelineValue(databaseID: databaseID)
    }
    var resolvedOptions: [String: PipelineValue] = [:]
    if let options {
      resolvedOptions.reserveCapacity(options.count)
      for (key, val) in options {
        resolvedOptions[key] = try PipelineHelper.toPipelineValue(
          PipelineHelper.sendableToExpr(val),
          databaseID: databaseID
        )
      }
    }
    return [
      PipelineStage(
        name: name,
        args: [windowVal, .map(fieldEntries)],
        options: resolvedOptions
      ),
    ]
  }
}

struct RemoveFieldsStage: PipelineStageNode {
  let name: String = "remove_fields"
  private let fields: [String]

  init(fields: [String]) {
    self.fields = fields.map { Field($0).fieldName }
  }

  init(fields: [Field]) {
    self.fields = fields.map(\.fieldName)
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    _ = databaseID
    return [PipelineStage(name: name, args: fields.map { .fieldReference($0) })]
  }
}

struct DefineStage: PipelineStageNode {
  let name: String = "let"
  private let variables: [String: Expression]
  let deferredError: PipelineDeferredError?

  init(variables: [Selectable]) {
    let (map, error) = PipelineHelper.selectablesToMap(variables)
    self.variables = map
    deferredError = error
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let deferredError {
      throw deferredError.toNSError()
    }
    var entries: [RawUTF8Key: PipelineValue] = [:]
    entries.reserveCapacity(variables.count)
    for (key, expr) in variables {
      entries[RawUTF8Key(key)] = try PipelineHelper.toPipelineValue(expr, databaseID: databaseID)
    }
    return [PipelineStage(name: name, args: [.map(entries)])]
  }
}

struct SelectStage: PipelineStageNode {
  let name: String = "select"
  private let selections: [String: Expression]
  let deferredError: PipelineDeferredError?

  init(selections: [Selectable]) {
    let (map, error) = PipelineHelper.selectablesToMap(selections)
    self.selections = map
    deferredError = error
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let deferredError {
      throw deferredError.toNSError()
    }
    var entries: [RawUTF8Key: PipelineValue] = [:]
    entries.reserveCapacity(selections.count)
    for (key, expr) in selections {
      entries[RawUTF8Key(key)] = try PipelineHelper.toPipelineValue(expr, databaseID: databaseID)
    }
    return [PipelineStage(name: name, args: [.map(entries)])]
  }
}

struct DistinctStage: PipelineStageNode {
  let name: String = "distinct"
  private let groups: [String: Expression]
  let deferredError: PipelineDeferredError?

  init(groups: [Selectable]) {
    let (map, error) = PipelineHelper.selectablesToMap(groups)
    self.groups = map
    deferredError = error
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let deferredError {
      throw deferredError.toNSError()
    }
    var entries: [RawUTF8Key: PipelineValue] = [:]
    entries.reserveCapacity(groups.count)
    for (key, expr) in groups {
      entries[RawUTF8Key(key)] = try PipelineHelper.toPipelineValue(expr, databaseID: databaseID)
    }
    return [PipelineStage(name: name, args: [.map(entries)])]
  }
}

struct AggregateStage: PipelineStageNode {
  let name: String = "aggregate"
  private let accumulators: [String: any PipelineWindowFieldConvertible]
  private let groups: [String: Expression]
  let deferredError: PipelineDeferredError?

  init(accumulators: [AliasedAggregate], groups: [Selectable]?) {
    var errors: [PipelineDeferredError] = []
    var parsedGroups: [String: Expression] = [:]
    if let groups {
      let (map, err) = PipelineHelper.selectablesToMap(groups)
      if let err {
        errors.append(err)
      } else {
        parsedGroups = map
      }
    }
    let (accMap, accErr) = PipelineHelper.windowFieldsToMap(accumulators)
    if let accErr {
      errors.append(accErr)
    }
    self.accumulators = accMap
    self.groups = parsedGroups
    deferredError = PipelineDeferredError.combine(errors)
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let deferredError {
      throw deferredError.toNSError()
    }
    var accEntries: [RawUTF8Key: PipelineValue] = [:]
    accEntries.reserveCapacity(accumulators.count)
    for (key, acc) in accumulators {
      accEntries[RawUTF8Key(key)] = try acc.toPipelineValue(databaseID: databaseID)
    }
    var groupEntries: [RawUTF8Key: PipelineValue] = [:]
    groupEntries.reserveCapacity(groups.count)
    for (key, expr) in groups {
      groupEntries[RawUTF8Key(key)] = try PipelineHelper.toPipelineValue(
        expr,
        databaseID: databaseID
      )
    }
    // Always encode 2 map args: [accumulators, groups] (empty map when ungrouped).
    return [PipelineStage(name: name, args: [.map(accEntries), .map(groupEntries)])]
  }
}

struct FindNearestStage: PipelineStageNode {
  let name: String = "find_nearest"
  private let field: Field
  private let vectorValue: VectorValue
  private let distanceMeasure: DistanceMeasure
  private let limit: Int?
  private let distanceFieldRef: String?

  init(field: Field,
       vectorValue: VectorValue,
       distanceMeasure: DistanceMeasure,
       limit: Int? = nil,
       distanceField: String? = nil) {
    self.field = field
    self.vectorValue = vectorValue
    self.distanceMeasure = distanceMeasure
    self.limit = limit
    distanceFieldRef = distanceField.map { Field($0).fieldName }
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    _ = databaseID
    var options: [String: PipelineValue] = [:]
    if let limit {
      options["limit"] = .value(.integer(Int64(limit)))
    }
    if let distanceFieldRef {
      options["distance_field"] = .fieldReference(distanceFieldRef)
    }
    return [
      PipelineStage(
        name: name,
        args: [
          .fieldReference(field.fieldName),
          .value(.vector(vectorValue.coreVector)),
          .value(.string(distanceMeasure.kind.rawValue)),
        ],
        options: options
      ),
    ]
  }
}

struct SortStage: PipelineStageNode {
  let name: String = "sort"
  private let orderings: [Ordering]
  let deferredError: PipelineDeferredError?

  init(orderings: [Ordering]) {
    self.orderings = orderings
    let errors = orderings.compactMap { PipelineHelper.deferredError(for: $0.expression) }
    deferredError = PipelineDeferredError.combine(errors)
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let deferredError {
      throw deferredError.toNSError()
    }
    let args = try orderings.map {
      try PipelineHelper.orderingToPipelineValue($0, databaseID: databaseID)
    }
    return [PipelineStage(name: name, args: args)]
  }
}

struct ReplaceWithStage: PipelineStageNode {
  let name: String = "replace_with"
  private let expr: Expression
  let deferredError: PipelineDeferredError?

  init(expr: Expression) {
    self.expr = expr
    deferredError = PipelineHelper.deferredError(for: expr)
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let deferredError {
      throw deferredError.toNSError()
    }
    let exprVal = try PipelineHelper.toPipelineValue(expr, databaseID: databaseID)
    return [
      PipelineStage(
        name: name,
        args: [exprVal, .value(.string("full_replace"))]
      ),
    ]
  }
}

struct SampleStage: PipelineStageNode {
  let name: String = "sample"

  private enum Mode: Sendable {
    case count(Int64)
    case percentage(Double)
  }

  private let mode: Mode

  init(count: Int64) {
    mode = .count(count)
  }

  init(percentage: Double) {
    mode = .percentage(percentage)
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    _ = databaseID
    switch mode {
    case let .count(count):
      return [
        PipelineStage(
          name: name,
          args: [.value(.integer(count)), .value(.string("documents"))]
        ),
      ]
    case let .percentage(percentage):
      return [
        PipelineStage(
          name: name,
          args: [.value(.double(percentage)), .value(.string("percent"))]
        ),
      ]
    }
  }
}

struct UnionStage: PipelineStageNode {
  let name: String = "union"
  private let other: Pipeline
  let deferredError: PipelineDeferredError?

  init(other: Pipeline) {
    self.other = other
    deferredError = other.deferredError
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let deferredError {
      throw deferredError.toNSError()
    }
    let otherStages = try other.buildCoreStages(databaseID: databaseID)
    return [PipelineStage(name: name, args: [.pipeline(otherStages)])]
  }
}

struct UnnestStage: PipelineStageNode {
  let name: String = "unnest"
  private let fieldExpr: Expression
  private let aliasFieldRef: String
  private let indexFieldRef: String?
  let deferredError: PipelineDeferredError?

  init(field: Selectable, indexField: String? = nil) {
    if let convertible = field as? any PipelineSelectableConvertible {
      fieldExpr = convertible.expr
      aliasFieldRef = convertible.aliasFieldReference
      deferredError = PipelineHelper.deferredError(for: convertible.expr)
    } else {
      fieldExpr = Constant.nil
      aliasFieldRef = ""
      deferredError = .invalidArgument("Unsupported Selectable type: \(Swift.type(of: field)).")
    }
    indexFieldRef = indexField.map { Field($0).fieldName }
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let deferredError {
      throw deferredError.toNSError()
    }
    let exprVal = try PipelineHelper.toPipelineValue(fieldExpr, databaseID: databaseID)
    var options: [String: PipelineValue] = [:]
    if let indexFieldRef {
      options["index_field"] = .fieldReference(indexFieldRef)
    }
    return [
      PipelineStage(
        name: name,
        args: [exprVal, .fieldReference(aliasFieldRef)],
        options: options
      ),
    ]
  }
}

struct RawStage: PipelineStageNode {
  let name: String
  private let params: [Sendable]
  private let options: [String: Sendable]?
  let deferredError: PipelineDeferredError?

  init(name: String, params: [Sendable], options: [String: Sendable]? = nil) {
    self.name = name
    self.params = params
    self.options = options
    var errors: [PipelineDeferredError] = []
    for param in params {
      if let err = PipelineHelper.rawStageParamError(param) {
        errors.append(err)
      }
    }
    if let options {
      for key in options.keys.sorted() {
        let optExpr = PipelineHelper.sendableToExpr(options[key])
        if let err = PipelineHelper.deferredError(for: optExpr) {
          errors.append(err)
        }
      }
    }
    deferredError = PipelineDeferredError.combine(errors)
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let deferredError {
      throw deferredError.toNSError()
    }
    let resolvedArgs = try params.map {
      try PipelineHelper.rawStageParamToPipelineValue($0, databaseID: databaseID)
    }
    var resolvedOptions: [String: PipelineValue] = [:]
    if let options {
      resolvedOptions.reserveCapacity(options.count)
      for (key, val) in options {
        resolvedOptions[key] = try PipelineHelper.toPipelineValue(
          PipelineHelper.sendableToExpr(val),
          databaseID: databaseID
        )
      }
    }
    return [PipelineStage(name: name, args: resolvedArgs, options: resolvedOptions)]
  }
}

// MARK: - DML Stages

struct DeleteStage: PipelineStageNode {
  let name: String = "delete"

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    _ = databaseID
    return [PipelineStage(name: name)]
  }
}

struct UpdateStage: PipelineStageNode {
  let name: String = "update"
  private let fields: [String: Expression]
  let deferredError: PipelineDeferredError?

  init(fields: [Selectable]) {
    let (map, error) = PipelineHelper.selectablesToMap(fields)
    self.fields = map
    deferredError = error
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let deferredError {
      throw deferredError.toNSError()
    }
    var entries: [RawUTF8Key: PipelineValue] = [:]
    entries.reserveCapacity(fields.count)
    for (key, expr) in fields {
      entries[RawUTF8Key(key)] = try PipelineHelper.toPipelineValue(expr, databaseID: databaseID)
    }
    return [PipelineStage(name: name, args: [.map(entries)])]
  }
}

struct InsertStage: PipelineStageNode {
  let name: String = "insert"
  private let collectionPath: String?
  private let documentIdExpression: Expression?
  let deferredError: PipelineDeferredError?

  init(collectionPath: String? = nil, documentIdExpression: Expression? = nil) {
    self.collectionPath = collectionPath
    self.documentIdExpression = documentIdExpression
    var errors: [PipelineDeferredError] = []
    if let collectionPath, collectionPath.isEmpty {
      errors.append(.invalidArgument("collectionPath must not be empty."))
    }
    if let documentIdExpression, let err = PipelineHelper.deferredError(for: documentIdExpression) {
      errors.append(err)
    }
    deferredError = PipelineDeferredError.combine(errors)
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let deferredError {
      throw deferredError.toNSError()
    }
    var options: [String: PipelineValue] = [:]
    if let collectionPath, !collectionPath.isEmpty {
      options["collection"] = .referencePath(PipelineHelper.ensureLeadingSlash(collectionPath))
    }
    if let documentIdExpression {
      options["document_id"] = try PipelineHelper.toPipelineValue(
        documentIdExpression,
        databaseID: databaseID
      )
    }
    return [PipelineStage(name: name, args: [], options: options)]
  }
}

struct UpsertStage: PipelineStageNode {
  let name: String = "upsert"
  private let additionalFields: [String: Expression]
  private let collectionPath: String?
  private let documentIdExpression: Expression?
  let deferredError: PipelineDeferredError?

  init(additionalFields: [Selectable] = [],
       collectionPath: String? = nil,
       documentIdExpression: Expression? = nil) {
    let (map, fieldsErr) = PipelineHelper.selectablesToMap(additionalFields)
    self.additionalFields = map
    self.collectionPath = collectionPath
    self.documentIdExpression = documentIdExpression
    var errors: [PipelineDeferredError] = []
    if let fieldsErr {
      errors.append(fieldsErr)
    }
    if let collectionPath, collectionPath.isEmpty {
      errors.append(.invalidArgument("collectionPath must not be empty."))
    }
    if let documentIdExpression, let err = PipelineHelper.deferredError(for: documentIdExpression) {
      errors.append(err)
    }
    deferredError = PipelineDeferredError.combine(errors)
  }

  func toCoreStages(databaseID: DatabaseID) throws -> [PipelineStage] {
    if let deferredError {
      throw deferredError.toNSError()
    }
    var entries: [RawUTF8Key: PipelineValue] = [:]
    entries.reserveCapacity(additionalFields.count)
    for (key, expr) in additionalFields {
      entries[RawUTF8Key(key)] = try PipelineHelper.toPipelineValue(expr, databaseID: databaseID)
    }
    var options: [String: PipelineValue] = [:]
    if let collectionPath, !collectionPath.isEmpty {
      options["collection"] = .referencePath(PipelineHelper.ensureLeadingSlash(collectionPath))
    }
    if let documentIdExpression {
      options["document_id"] = try PipelineHelper.toPipelineValue(
        documentIdExpression,
        databaseID: databaseID
      )
    }
    return [PipelineStage(name: name, args: [.map(entries)], options: options)]
  }
}
