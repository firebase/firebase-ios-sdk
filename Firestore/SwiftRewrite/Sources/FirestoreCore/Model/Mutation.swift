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

import Foundation

public enum Precondition: Sendable, Equatable {
  case none
  case exists(Bool)
  case updateTime(SnapshotVersion)
}

public enum FieldTransformOperation: Sendable, Equatable {
  case serverTimestamp
  case increment(FirestoreValue)
  case minimum(FirestoreValue)
  case maximum(FirestoreValue)
  case arrayUnion([FirestoreValue])
  case arrayRemove([FirestoreValue])
}

public struct FieldTransform: Sendable, Equatable {
  public let fieldPath: FieldPath
  public let operation: FieldTransformOperation

  public init(fieldPath: FieldPath, operation: FieldTransformOperation) {
    self.fieldPath = fieldPath
    self.operation = operation
  }
}

public enum Mutation: Sendable, Equatable {
  case set(
    key: DocumentKey,
    data: ObjectValue,
    precondition: Precondition,
    transforms: [FieldTransform]
  )
  case patch(
    key: DocumentKey,
    data: ObjectValue,
    mask: Set<FieldPath>,
    precondition: Precondition,
    transforms: [FieldTransform]
  )
  case delete(key: DocumentKey, precondition: Precondition)
  case verify(key: DocumentKey, precondition: Precondition)

  public var key: DocumentKey {
    switch self {
    case let .set(key, _, _, _),
         let .patch(key, _, _, _, _),
         let .delete(key, _),
         let .verify(key, _):
      return key
    }
  }

  public var precondition: Precondition {
    switch self {
    case let .set(_, _, p, _),
         let .patch(_, _, _, p, _),
         let .delete(_, p),
         let .verify(_, p):
      return p
    }
  }
}

public struct MutationResult: Sendable, Equatable {
  public let version: SnapshotVersion
  public let transformResults: [FirestoreValue?]

  public init(version: SnapshotVersion, transformResults: [FirestoreValue?] = []) {
    self.version = version
    self.transformResults = transformResults
  }
}

public extension Precondition {
  func isValid(for doc: MutableDocument) -> Bool {
    switch self {
    case .none:
      return true
    case let .exists(expected):
      return expected == doc.isFoundDocument
    case let .updateTime(expectedVer):
      return doc.isFoundDocument && doc.version == expectedVer
    }
  }
}

// MARK: - Mutation Application & Overlay Calculation (mirrors model/mutation.cc)

public extension Mutation {
  var fieldTransforms: [FieldTransform] {
    switch self {
    case let .set(_, _, _, t), let .patch(_, _, _, _, t):
      return t
    case .delete, .verify:
      return []
    }
  }

  /// Applies this mutation to a local view document, returning the updated set of mutated
  /// field paths (`nil` means the entire document was replaced or deleted).
  @discardableResult
  func applyToLocalView(_ doc: inout MutableDocument,
                        previousMask: Set<FieldPath>?,
                        localWriteTime: Timestamp) -> Set<FieldPath>? {
    Swift.precondition(doc.key == key, "Mutation key mismatch")
    guard precondition.isValid(for: doc) else {
      return previousMask
    }
    switch self {
    case let .set(_, data, _, transforms):
      var nextData = data
      for ft in transforms {
        let prev = doc.isFoundDocument ? doc.data.value(for: ft.fieldPath) : nil
        nextData.set(
          ft.applyToLocalView(previousValue: prev, localWriteTime: localWriteTime),
          at: ft.fieldPath
        )
      }
      doc.state = .found
      doc.data = nextData
      doc.setHasLocalMutations()
      return nil

    case let .patch(_, patchData, mask, _, transforms):
      // Mirrors patch_mutation.cc:110-114: compute transform results against the base document
      // BEFORE applying the patch mask so nested maps overwritten by patchData preserve
      // previousValue.
      let baseData = doc.isFoundDocument ? doc.data : ObjectValue()
      let transformResults: [(FieldPath, FirestoreValue)] = transforms.map { ft in
        let prev = baseData.value(for: ft.fieldPath)
        return (
          ft.fieldPath,
          ft.applyToLocalView(previousValue: prev, localWriteTime: localWriteTime)
        )
      }
      if !doc.isFoundDocument {
        // Patch on a non-existent doc with Precondition.none creates a new found doc if it has
        // transforms/mask.
        doc.state = .found
        doc.data = ObjectValue()
      }
      for fp in mask.sorted() {
        if let val = patchData.value(for: fp) {
          doc.data.set(val, at: fp)
        } else {
          doc.data.delete(at: fp)
        }
      }
      for (fp, val) in transformResults {
        doc.data.set(val, at: fp)
      }
      doc.setHasLocalMutations()
      if let previousMask {
        var merged = previousMask.union(mask)
        for ft in transforms {
          merged.insert(ft.fieldPath)
        }
        return merged
      }
      return nil

    case .delete:
      doc.state = .noDocument
      doc.data = ObjectValue()
      doc.setHasLocalMutations()
      return nil

    case .verify:
      preconditionFailure("VerifyMutation should only be used in transactions.")
    }
  }

  /// Applies this mutation after server acknowledgment (`AcknowledgeBatch`).
  func applyToRemoteDocument(_ doc: inout MutableDocument, result: MutationResult) {
    Swift.precondition(doc.key == key, "Mutation key mismatch")
    switch self {
    case let .set(_, data, _, transforms):
      var nextData = data
      for (idx, ft) in transforms.enumerated() {
        let prev = doc.isFoundDocument ? doc.data.value(for: ft.fieldPath) : nil
        let tr = idx < result.transformResults.count ? result.transformResults[idx] : nil
        nextData.set(
          ft.applyToRemoteDocument(previousValue: prev, transformResult: tr),
          at: ft.fieldPath
        )
      }
      doc.state = .found
      doc.version = result.version
      doc.data = nextData
      doc.syncState = .hasCommittedMutations

    case let .patch(_, patchData, mask, _, transforms):
      if !precondition.isValid(for: doc) {
        doc.state = .unknownDocument
        doc.version = result.version
        doc.data = ObjectValue()
        doc.syncState = .hasCommittedMutations
        return
      }
      // Mirrors patch_mutation.cc:91-95: compute server transform results against base document
      // BEFORE applying patchData.
      let baseData = doc.isFoundDocument ? doc.data : ObjectValue()
      let transformResults: [(FieldPath, FirestoreValue)] = transforms.enumerated().map { idx, ft in
        let prev = baseData.value(for: ft.fieldPath)
        let tr = idx < result.transformResults.count ? result.transformResults[idx] : nil
        return (ft.fieldPath, ft.applyToRemoteDocument(previousValue: prev, transformResult: tr))
      }
      if !doc.isFoundDocument {
        doc.state = .found
        doc.data = ObjectValue()
      }
      for fp in mask.sorted() {
        if let val = patchData.value(for: fp) {
          doc.data.set(val, at: fp)
        } else {
          doc.data.delete(at: fp)
        }
      }
      for (fp, val) in transformResults {
        doc.data.set(val, at: fp)
      }
      doc.version = result.version
      doc.syncState = .hasCommittedMutations

    case .delete:
      doc.state = .noDocument
      doc.version = result.version
      doc.data = ObjectValue()
      doc.syncState = .hasCommittedMutations

    case .verify:
      preconditionFailure("VerifyMutation should only be used in transactions.")
    }
  }

  /// Calculates the single collapsed overlay mutation for a locally mutated document,
  /// mirroring `Mutation::CalculateOverlayMutation` (`mutation.cc:168-215`).
  static func calculateOverlay(document: MutableDocument,
                               mutatedMask: Set<FieldPath>?) -> Mutation? {
    guard document.hasLocalMutations else { return nil }
    if let mutatedMask {
      var patchObj = ObjectValue()
      var maskPaths: Set<FieldPath> = []
      for fp in mutatedMask.sorted() {
        guard !maskPaths.contains(fp) else { continue }
        var path = fp
        var val = document.data.value(for: path)
        // Promote nested field deletion to its immediate parent so empty parent maps created
        // implicitly by earlier mutations survive overlay replay.
        if val == nil, path.segments.count > 1 {
          path = FieldPath(Array(path.segments.dropLast()))
          val = document.data.value(for: path)
        }
        if let val {
          patchObj.set(val, at: path)
        } else {
          patchObj.delete(at: path)
        }
        maskPaths.insert(path)
      }
      return .patch(
        key: document.key,
        data: patchObj,
        mask: maskPaths,
        precondition: .none,
        transforms: []
      )
    } else if document.state == .noDocument {
      return .delete(key: document.key, precondition: .none)
    } else if document.state == .found {
      return .set(key: document.key, data: document.data, precondition: .none, transforms: [])
    }
    return nil
  }
}

// MARK: - FieldTransform Application (mirrors model/transform_operation.cc)

public extension FieldTransform {
  func applyToLocalView(previousValue: FirestoreValue?,
                        localWriteTime: Timestamp) -> FirestoreValue {
    switch operation {
    case .serverTimestamp:
      // Mirrors `server_timestamp_util.cc:48-50` and `GetPreviousValue`: recursively unwrap
      // nested server timestamps so `previousValue` holds the underlying non-sentinel value.
      var unwrappedPrev = previousValue
      while case let .serverTimestamp(_, innerPrev) = unwrappedPrev {
        unwrappedPrev = innerPrev
      }
      return .serverTimestamp(localWriteTime: localWriteTime, previousValue: unwrappedPrev)
    case let .increment(operand):
      return Self.applyIncrement(previous: previousValue, operand: operand)
    case let .minimum(operand):
      return Self.applyMinimum(previous: previousValue, operand: operand)
    case let .maximum(operand):
      return Self.applyMaximum(previous: previousValue, operand: operand)
    case let .arrayUnion(elements):
      var result: [FirestoreValue]
      if case let .array(existing) = previousValue {
        result = existing
      } else {
        result = []
      }
      for elem in elements {
        if !result.contains(where: { $0 == elem }) {
          result.append(elem)
        }
      }
      return .array(result)
    case let .arrayRemove(elements):
      guard case let .array(existing) = previousValue else {
        return .array([])
      }
      return .array(
        existing.filter { item in
          !elements.contains(where: { $0 == item })
        }
      )
    }
  }

  func applyToRemoteDocument(previousValue: FirestoreValue?,
                             transformResult: FirestoreValue?) -> FirestoreValue {
    switch operation {
    case .arrayUnion, .arrayRemove:
      // Mirrors transform_operation.cc:139-142: the server sends null as the transform
      // result for array operations, so we always compute the result locally from previousValue.
      return applyToLocalView(previousValue: previousValue, localWriteTime: .zero)
    case .serverTimestamp:
      return transformResult ?? .null
    case let .increment(operand):
      return transformResult ?? Self.applyIncrement(previous: previousValue, operand: operand)
    case let .minimum(operand):
      return transformResult ?? Self.applyMinimum(previous: previousValue, operand: operand)
    case let .maximum(operand):
      return transformResult ?? Self.applyMaximum(previous: previousValue, operand: operand)
    }
  }
}

public extension FirestoreValue {
  /// Returns the decimal string if this value is a Firestore Decimal128 map (`{"__decimal128__":
  /// "<str>"}`).
  var decimal128String: String? {
    guard case let .map(m) = self, m.count == 1,
          case let .string(s) = m[RawUTF8Key("__decimal128__")]
    else {
      return nil
    }
    return s
  }

  /// Constructs a Firestore Decimal128 wire-compatible map value.
  static func decimal128(_ value: String) -> FirestoreValue {
    .map([RawUTF8Key("__decimal128__"): .string(value)])
  }

  /// Numeric double approximation for local Decimal128 / int / double arithmetic.
  fileprivate var numericDoubleValue: Double? {
    switch self {
    case let .integer(i): return Double(i)
    case let .double(d): return d
    default:
      if let s = decimal128String, let parsed = Decimal128Number.parse(s) {
        return parsed.approxDouble
      }
      return nil
    }
  }
}

extension FieldTransform {
  /// Mirrors `NumericIncrementTransform::ApplyToLocalView` (`transform_operation.cc:560-605`).
  private static func applyIncrement(previous: FirestoreValue?,
                                     operand: FirestoreValue) -> FirestoreValue {
    let base: FirestoreValue
    if let previous, previous.numericDoubleValue != nil {
      base = previous
    } else {
      base = .integer(0)
    }

    // Mirrors transform_operation.cc:568-582: If either base or operand is Decimal128,
    // compute an IEEE 754 64-bit double approximation locally until server ack restores full
    // precision.
    if base.decimal128String != nil || operand.decimal128String != nil {
      let sum = (base.numericDoubleValue ?? 0.0) + (operand.numericDoubleValue ?? 0.0)
      let sumStr: String
      if sum.isNaN {
        sumStr = "NaN"
      } else if sum.isInfinite {
        sumStr = sum < 0 ? "-Infinity" : "Infinity"
      } else if sum == sum.rounded() && abs(sum) < 9_007_199_254_740_992.0 {
        sumStr = String(Int64(sum))
      } else {
        sumStr = String(sum)
      }
      return .decimal128(sumStr)
    }

    switch (base, operand) {
    case let (.integer(a), .integer(b)):
      let (sum, overflow) = a.addingReportingOverflow(b)
      if overflow {
        return .integer(b >= 0 ? Int64.max : Int64.min)
      }
      return .integer(sum)
    case let (.integer(a), .double(b)):
      return .double(Double(a) + b)
    case let (.double(a), .integer(b)):
      return .double(a + Double(b))
    case let (.double(a), .double(b)):
      return .double(a + b)
    default:
      return operand
    }
  }

  private static func isNaNValue(_ value: FirestoreValue) -> Bool {
    switch value {
    case let .double(d):
      return d.isNaN
    default:
      if let s = value.decimal128String, let parsed = Decimal128Number.parse(s) {
        return parsed.isNaN
      }
      return false
    }
  }

  /// Mirrors `NumericMinimumTransform::ApplyToLocalView` (`transform_operation.cc:640-657`).
  private static func applyMinimum(previous: FirestoreValue?,
                                   operand: FirestoreValue) -> FirestoreValue {
    guard let previous, previous.numericDoubleValue != nil else {
      return operand
    }
    if isNaNValue(previous) { return previous }
    if isNaNValue(operand) { return operand }
    if FirestoreValue.compare(operand, previous) == .ascending {
      return operand
    }
    return previous
  }

  /// Mirrors `NumericMaximumTransform::ApplyToLocalView` (`transform_operation.cc:660-677`).
  private static func applyMaximum(previous: FirestoreValue?,
                                   operand: FirestoreValue) -> FirestoreValue {
    guard let previous, previous.numericDoubleValue != nil else {
      return operand
    }
    if isNaNValue(previous) { return previous }
    if isNaNValue(operand) { return operand }
    if FirestoreValue.compare(operand, previous) == .descending {
      return operand
    }
    return previous
  }
}
