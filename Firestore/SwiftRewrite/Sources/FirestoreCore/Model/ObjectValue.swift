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

public struct ObjectValue: Sendable, Equatable {
  public var fields: [RawUTF8Key: FirestoreValue]

  public init(_ fields: [RawUTF8Key: FirestoreValue] = [:]) {
    self.fields = fields
  }

  public init(stringKeyed: [String: FirestoreValue]) {
    var out: [RawUTF8Key: FirestoreValue] = [:]
    out.reserveCapacity(stringKeyed.count)
    for (k, v) in stringKeyed {
      out[RawUTF8Key(k)] = v
    }
    fields = out
  }

  public func value(for fieldPath: FieldPath) -> FirestoreValue? {
    let segs = fieldPath.segments
    let count = segs.count
    if count == 0 {
      return .map(fields)
    }
    guard var current = fields[RawUTF8Key(segs[0])] else {
      return nil
    }
    if count == 1 {
      return current
    }
    var i = 1
    while i < count {
      guard current.mapType == .normal,
            case let .map(dict) = current,
            let next = dict[RawUTF8Key(segs[i])]
      else {
        return nil
      }
      current = next
      i &+= 1
    }
    return current
  }
}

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

  private static func collectFieldMask(map: [RawUTF8Key: FirestoreValue],
                                       prefix: [String],
                                       into mask: inout Set<FieldPath>) {
    for (k, v) in map {
      let next = prefix + [k.rawValue]
      if v.mapType == .normal, case let .map(child) = v, !child.isEmpty {
        collectFieldMask(map: child, prefix: next, into: &mask)
      } else {
        mask.insert(FieldPath(next))
      }
    }
  }

  private static func setting(_ value: FirestoreValue,
                              at segments: ArraySlice<String>,
                              in map: [RawUTF8Key: FirestoreValue])
    -> [RawUTF8Key: FirestoreValue] {
    var copy = map
    let head = RawUTF8Key(segments[segments.startIndex])
    if segments.count == 1 {
      copy[head] = value
      return copy
    }
    var child: [RawUTF8Key: FirestoreValue] = [:]
    if let existingVal = copy[head], existingVal.mapType == .normal,
       case let .map(existing) = existingVal {
      child = existing
    }
    copy[head] = .map(setting(value, at: segments.dropFirst(), in: child))
    return copy
  }

  private static func deleting(at segments: ArraySlice<String>,
                               in map: [RawUTF8Key: FirestoreValue])
    -> [RawUTF8Key: FirestoreValue] {
    var copy = map
    let head = RawUTF8Key(segments[segments.startIndex])
    if segments.count == 1 {
      copy.removeValue(forKey: head)
      return copy
    }
    if let existingVal = copy[head], existingVal.mapType == .normal,
       case let .map(existing) = existingVal {
      copy[head] = .map(deleting(at: segments.dropFirst(), in: existing))
    }
    return copy
  }
}

// MARK: - Precondition Evaluation
