// Cross-SDK provenance:
//   C++:     Firestore/core/src/model/set_mutation.cc, patch_mutation.cc, delete_mutation.cc, mutation_batch.cc
//   Android: firebase-firestore/.../model/mutation/Mutation.java, MutationBatch.java
//   Web:     packages/firestore/src/model/mutation.ts, mutation_batch.ts
// Swift divergence: implements local/remote mutation application, field transforms, and overlay
// calculation as extensions on the algebraic `Mutation` enum and `MutationBatch` struct.

import Foundation

// MARK: - ObjectValue Mutation Helpers (mirrors model/object_value.cc)

extension ObjectValue {
  public mutating func set(_ value: FirestoreValue, at path: FieldPath) {
    guard !path.segments.isEmpty else { return }
    fields = Self.setting(value, at: path.segments[...], in: fields)
  }

  public mutating func delete(at path: FieldPath) {
    guard !path.segments.isEmpty else { return }
    fields = Self.deleting(at: path.segments[...], in: fields)
  }

  public func fieldMask() -> Set<FieldPath> {
    var mask: Set<FieldPath> = []
    Self.collectFieldMask(map: fields, prefix: [], into: &mask)
    return mask
  }

  private static func collectFieldMask(
    map: [RawUTF8Key: FirestoreValue],
    prefix: [String],
    into mask: inout Set<FieldPath>
  ) {
    for (k, v) in map {
      let next = prefix + [k.rawValue]
      if case .map(let child) = v, !child.isEmpty {
        collectFieldMask(map: child, prefix: next, into: &mask)
      } else {
        mask.insert(FieldPath(next))
      }
    }
  }

  private static func setting(
    _ value: FirestoreValue,
    at segments: ArraySlice<String>,
    in map: [RawUTF8Key: FirestoreValue]
  ) -> [RawUTF8Key: FirestoreValue] {
    var copy = map
    let head = RawUTF8Key(segments[segments.startIndex])
    if segments.count == 1 {
      copy[head] = value
      return copy
    }
    var child: [RawUTF8Key: FirestoreValue] = [:]
    if case .map(let existing) = copy[head] {
      child = existing
    }
    copy[head] = .map(setting(value, at: segments.dropFirst(), in: child))
    return copy
  }

  private static func deleting(
    at segments: ArraySlice<String>,
    in map: [RawUTF8Key: FirestoreValue]
  ) -> [RawUTF8Key: FirestoreValue] {
    var copy = map
    let head = RawUTF8Key(segments[segments.startIndex])
    if segments.count == 1 {
      copy.removeValue(forKey: head)
      return copy
    }
    if case .map(let existing) = copy[head] {
      copy[head] = .map(deleting(at: segments.dropFirst(), in: existing))
    }
    return copy
  }
}

// MARK: - Precondition Evaluation (mirrors model/precondition.cc)

extension Precondition {
  public func isValid(for doc: MutableDocument) -> Bool {
    switch self {
    case .none:
      return true
    case .exists(let expected):
      return expected == doc.isFoundDocument
    case .updateTime(let expectedVer):
      return doc.isFoundDocument && doc.version == expectedVer
    }
  }
}

// MARK: - FieldTransform Application (mirrors model/transform_operation.cc)

extension FieldTransform {
  public func applyToLocalView(
    previousValue: FirestoreValue?,
    localWriteTime: Timestamp
  ) -> FirestoreValue {
    switch operation {
    case .serverTimestamp:
      // Mirrors server_timestamp_util.cc:48-50: unwrap nested server timestamps so
      // `previousValue` always holds the least-recent non-sentinel value.
      let unwrappedPrev: FirestoreValue?
      if case .serverTimestamp(_, let innerPrev) = previousValue {
        unwrappedPrev = innerPrev
      } else {
        unwrappedPrev = previousValue
      }
      return .serverTimestamp(localWriteTime: localWriteTime, previousValue: unwrappedPrev)
    case .increment(let operand):
      return Self.applyIncrement(previous: previousValue, operand: operand)
    case .minimum(let operand):
      return Self.applyMinimum(previous: previousValue, operand: operand)
    case .maximum(let operand):
      return Self.applyMaximum(previous: previousValue, operand: operand)
    case .arrayUnion(let elements):
      var result: [FirestoreValue]
      if case .array(let existing) = previousValue {
        result = existing
      } else {
        result = []
      }
      for elem in elements {
        if !result.contains(where: { FirestoreValue.compare($0, elem) == .same }) {
          result.append(elem)
        }
      }
      return .array(result)
    case .arrayRemove(let elements):
      guard case .array(let existing) = previousValue else {
        return .array([])
      }
      return .array(
        existing.filter { item in
          !elements.contains(where: { FirestoreValue.compare($0, item) == .same })
        }
      )
    }
  }

  public func applyToRemoteDocument(
    previousValue: FirestoreValue?,
    transformResult: FirestoreValue?
  ) -> FirestoreValue {
    switch operation {
    case .arrayUnion, .arrayRemove:
      // Mirrors transform_operation.cc:139-142: the server sends null as the transform
      // result for array operations, so we always compute the result locally from previousValue.
      return applyToLocalView(previousValue: previousValue, localWriteTime: .zero)
    case .serverTimestamp:
      return transformResult ?? .null
    case .increment(let operand):
      return transformResult ?? Self.applyIncrement(previous: previousValue, operand: operand)
    case .minimum(let operand):
      return transformResult ?? Self.applyMinimum(previous: previousValue, operand: operand)
    case .maximum(let operand):
      return transformResult ?? Self.applyMaximum(previous: previousValue, operand: operand)
    }
  }
}

extension FirestoreValue {
  /// Returns the decimal string if this value is a Firestore Decimal128 map (`{"__decimal128__": "<str>"}`).
  public var decimal128String: String? {
    guard case .map(let m) = self, m.count == 1,
      case .string(let s) = m[RawUTF8Key("__decimal128__")]
    else {
      return nil
    }
    return s
  }

  /// Constructs a Firestore Decimal128 wire-compatible map value.
  public static func decimal128(_ value: String) -> FirestoreValue {
    .map([RawUTF8Key("__decimal128__"): .string(value)])
  }

  /// Numeric double approximation for local Decimal128 / int / double arithmetic.
  fileprivate var numericDoubleValue: Double? {
    switch self {
    case .integer(let i): return Double(i)
    case .double(let d): return d
    default:
      if let s = decimal128String {
        if s == "NaN" { return .nan }
        if s == "Infinity" { return .infinity }
        if s == "-Infinity" { return -.infinity }
        return Double(s)
      }
      return nil
    }
  }
}

extension FieldTransform {
  /// Mirrors `NumericIncrementTransform::ApplyToLocalView` (`transform_operation.cc:560-605`).
  private static func applyIncrement(
    previous: FirestoreValue?,
    operand: FirestoreValue
  ) -> FirestoreValue {
    let base: FirestoreValue
    if let previous, previous.numericDoubleValue != nil {
      base = previous
    } else {
      base = .integer(0)
    }

    // Mirrors transform_operation.cc:568-582: If either base or operand is Decimal128,
    // compute an IEEE 754 64-bit double approximation locally until server ack restores full precision.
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
    case (.integer(let a), .integer(let b)):
      let (sum, overflow) = a.addingReportingOverflow(b)
      if overflow {
        return .integer(b >= 0 ? Int64.max : Int64.min)
      }
      return .integer(sum)
    case (.integer(let a), .double(let b)):
      return .double(Double(a) + b)
    case (.double(let a), .integer(let b)):
      return .double(a + Double(b))
    case (.double(let a), .double(let b)):
      return .double(a + b)
    default:
      return operand
    }
  }

  private static func isNaNValue(_ value: FirestoreValue) -> Bool {
    switch value {
    case .double(let d):
      return d.isNaN
    default:
      return value.decimal128String == "NaN"
    }
  }

  /// Mirrors `NumericMinimumTransform::ApplyToLocalView` (`transform_operation.cc:640-657`).
  private static func applyMinimum(
    previous: FirestoreValue?,
    operand: FirestoreValue
  ) -> FirestoreValue {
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
  private static func applyMaximum(
    previous: FirestoreValue?,
    operand: FirestoreValue
  ) -> FirestoreValue {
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

// MARK: - Mutation Application & Overlay Calculation (mirrors model/mutation.cc)

extension Mutation {
  public var fieldTransforms: [FieldTransform] {
    switch self {
    case .set(_, _, _, let t), .patch(_, _, _, _, let t):
      return t
    case .delete, .verify:
      return []
    }
  }

  /// Applies this mutation to a local view document, returning the updated set of mutated
  /// field paths (`nil` means the entire document was replaced or deleted).
  @discardableResult
  public func applyToLocalView(
    _ doc: inout MutableDocument,
    previousMask: Set<FieldPath>?,
    localWriteTime: Timestamp
  ) -> Set<FieldPath>? {
    guard precondition.isValid(for: doc) else {
      return previousMask
    }
    switch self {
    case .set(_, let data, _, let transforms):
      var nextData = data
      for ft in transforms {
        let prev = doc.isFoundDocument ? doc.data.value(for: ft.fieldPath) : nil
        nextData.set(ft.applyToLocalView(previousValue: prev, localWriteTime: localWriteTime), at: ft.fieldPath)
      }
      doc.state = .found
      doc.data = nextData
      doc.syncState = .hasLocalMutations
      return nil

    case .patch(_, let patchData, let mask, _, let transforms):
      // Mirrors patch_mutation.cc:110-114: compute transform results against the base document
      // BEFORE applying the patch mask so nested maps overwritten by patchData preserve previousValue.
      let baseData = doc.isFoundDocument ? doc.data : ObjectValue()
      let transformResults: [(FieldPath, FirestoreValue)] = transforms.map { ft in
        let prev = baseData.value(for: ft.fieldPath)
        return (ft.fieldPath, ft.applyToLocalView(previousValue: prev, localWriteTime: localWriteTime))
      }
      if !doc.isFoundDocument {
        // Patch on a non-existent doc with Precondition.none creates a new found doc if it has transforms/mask.
        doc.state = .found
        doc.data = ObjectValue()
      }
      for fp in mask {
        if let val = patchData.value(for: fp) {
          doc.data.set(val, at: fp)
        } else {
          doc.data.delete(at: fp)
        }
      }
      for (fp, val) in transformResults {
        doc.data.set(val, at: fp)
      }
      doc.syncState = .hasLocalMutations
      if let previousMask {
        var merged = previousMask.union(mask)
        for ft in transforms { merged.insert(ft.fieldPath) }
        return merged
      }
      return nil

    case .delete:
      doc.state = .noDocument
      doc.data = ObjectValue()
      doc.syncState = .hasLocalMutations
      return nil

    case .verify:
      return previousMask
    }
  }

  /// Applies this mutation after server acknowledgment (`AcknowledgeBatch`).
  public func applyToRemoteDocument(_ doc: inout MutableDocument, result: MutationResult) {
    switch self {
    case .set(_, let data, _, let transforms):
      var nextData = data
      for (idx, ft) in transforms.enumerated() {
        let prev = doc.isFoundDocument ? doc.data.value(for: ft.fieldPath) : nil
        let tr = idx < result.transformResults.count ? result.transformResults[idx] : nil
        nextData.set(ft.applyToRemoteDocument(previousValue: prev, transformResult: tr), at: ft.fieldPath)
      }
      doc.state = .found
      doc.version = result.version
      doc.data = nextData
      doc.syncState = .hasCommittedMutations

    case .patch(_, let patchData, let mask, _, let transforms):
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
      for fp in mask {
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
      break
    }
  }

  /// Calculates the single collapsed overlay mutation for a locally mutated document.
  public static func calculateOverlay(
    document: MutableDocument,
    mutatedMask: Set<FieldPath>?
  ) -> Mutation? {
    guard document.hasLocalMutations else { return nil }
    if let mutatedMask {
      guard !mutatedMask.isEmpty else { return nil }
      var patchObj = ObjectValue()
      for fp in mutatedMask {
        if let val = document.data.value(for: fp) {
          patchObj.set(val, at: fp)
        }
      }
      return .patch(
        key: document.key,
        data: patchObj,
        mask: mutatedMask,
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

public struct MutationBatch: Sendable, Equatable {
  public let batchID: Int32
  public let localWriteTime: Timestamp
  public let baseMutations: [Mutation]
  public let mutations: [Mutation]

  public init(
    batchID: Int32,
    localWriteTime: Timestamp,
    baseMutations: [Mutation] = [],
    mutations: [Mutation]
  ) {
    self.batchID = batchID
    self.localWriteTime = localWriteTime
    self.baseMutations = baseMutations
    self.mutations = mutations
  }

  public var keys: Set<DocumentKey> {
    Set(mutations.map(\.key))
  }

  @discardableResult
  public func applyToLocalDocument(
    _ doc: inout MutableDocument,
    previousMask: Set<FieldPath>?
  ) -> Set<FieldPath>? {
    var mask = previousMask
    for m in baseMutations where m.key == doc.key {
      mask = m.applyToLocalView(&doc, previousMask: mask, localWriteTime: localWriteTime)
    }
    for m in mutations where m.key == doc.key {
      mask = m.applyToLocalView(&doc, previousMask: mask, localWriteTime: localWriteTime)
    }
    return mask
  }

  public func applyToRemoteDocument(_ doc: inout MutableDocument, results: [MutationResult]) {
    for (idx, m) in mutations.enumerated() where m.key == doc.key {
      let res = idx < results.count ? results[idx] : MutationResult(version: .zero)
      m.applyToRemoteDocument(&doc, result: res)
    }
  }
}

public struct Overlay: Sendable, Equatable {
  public let largestBatchID: Int32
  public let mutation: Mutation

  public init(largestBatchID: Int32, mutation: Mutation) {
    self.largestBatchID = largestBatchID
    self.mutation = mutation
  }
}
