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

/// Encodes `FirestoreValue` instances into canonical `OrderedCode` index byte sequences.
enum FirestoreIndexValueWriter {
  static let indexTypeNull: Int64 = 5
  static let indexTypeMinKey: Int64 = 7
  static let indexTypeBoolean: Int64 = 10
  static let indexTypeNaN: Int64 = 13
  static let indexTypeNumber: Int64 = 15
  static let indexTypeTimestamp: Int64 = 20
  static let indexTypeBsonTimestamp: Int64 = 22
  static let indexTypeServerTimestamp: Int64 = 23
  static let indexTypeString: Int64 = 25
  static let indexTypeBlob: Int64 = 30
  static let indexTypeBsonBinary: Int64 = 31
  static let indexTypeReference: Int64 = 37
  static let indexTypeBsonObjectID: Int64 = 43
  static let indexTypeGeoPoint: Int64 = 45
  static let indexTypeRegex: Int64 = 47
  static let indexTypeArray: Int64 = 50
  static let indexTypeVector: Int64 = 53
  static let indexTypeMap: Int64 = 55
  static let indexTypeReferenceSegment: Int64 = 60
  static let indexTypeMaxKey: Int64 = 999
  static let indexTypeInternalMax: Int64 = .init(Int32.max)

  /// Terminator indicating a variable-length value was not truncated (must sort before all type
  /// labels).
  static let notTruncated: Int64 = 2

  // Range discriminators for exact Int64 vs Double ordering above 2^53 and at the 2^63 boundary.
  private static let numberBelowInt64Min: Int64 = 0
  private static let numberInInt64Range: Int64 = 1
  private static let numberAtOrAboveTwoPow63: Int64 = 2

  static func writeIndexValue(_ value: FirestoreValue,
                              encoder: any DirectionalIndexByteEncoder) {
    writeIndexValueAux(value, encoder: encoder)
    encoder.writeInfinity()
  }

  /// Writes an index bound sentinel or concrete `FirestoreValue` into `encoder`
  /// (mirroring `Values.INTERNAL_MIN_VALUE`, `MIN_KEY_VALUE`, `MAX_KEY_VALUE`,
  /// maximum sentinel value.
  static func writeIndexBoundValue(_ boundValue: IndexBoundValue,
                                   encoder: any DirectionalIndexByteEncoder) {
    switch boundValue {
    case .internalMin:
      writeValueTypeLabel(encoder, 0)
      encoder.writeInfinity()
    case .minKey:
      writeValueTypeLabel(encoder, indexTypeMinKey)
      encoder.writeInfinity()
    case let .value(val):
      writeIndexValue(val, encoder: encoder)
    case .maxKey:
      writeValueTypeLabel(encoder, indexTypeMaxKey)
      encoder.writeInfinity()
    case .internalMax:
      writeValueTypeLabel(encoder, indexTypeInternalMax)
      encoder.writeInfinity()
    }
  }

  private static func writeIndexValueAux(_ value: FirestoreValue,
                                         encoder: any DirectionalIndexByteEncoder) {
    switch value {
    case .null:
      writeValueTypeLabel(encoder, indexTypeNull)
    case let .boolean(b):
      writeValueTypeLabel(encoder, indexTypeBoolean)
      encoder.writeLong(b ? 1 : 0)
    case let .integer(i):
      writeValueTypeLabel(encoder, indexTypeNumber)
      writeNumericInt64(i, encoder: encoder)
    case let .double(d):
      writeIndexDouble(d, encoder: encoder)
    case let .timestamp(ts):
      writeValueTypeLabel(encoder, indexTypeTimestamp)
      encoder.writeLong(ts.seconds)
      encoder.writeLong(Int64(ts.nanoseconds))
    case let .serverTimestamp(ts, _):
      writeValueTypeLabel(encoder, indexTypeServerTimestamp)
      encoder.writeLong(ts.seconds)
      encoder.writeLong(Int64(ts.nanoseconds))
    case let .string(s):
      writeIndexString(s, encoder: encoder)
      writeTruncationMarker(encoder)
    case let .bytes(data):
      writeValueTypeLabel(encoder, indexTypeBlob)
      encoder.writeBytes(data)
      writeTruncationMarker(encoder)
    case let .reference(ref):
      writeIndexEntityRef(ref, encoder: encoder)
    case let .geoPoint(gp):
      writeValueTypeLabel(encoder, indexTypeGeoPoint)
      encoder.writeDouble(gp.latitude)
      encoder.writeDouble(gp.longitude)
    case let .array(arr):
      writeValueTypeLabel(encoder, indexTypeArray)
      for elem in arr {
        writeIndexValueAux(elem, encoder: encoder)
      }
      writeTruncationMarker(encoder)
    case let .vector(vec):
      writeValueTypeLabel(encoder, indexTypeVector)
      writeValueTypeLabel(encoder, indexTypeNumber)
      encoder.writeLong(Int64(vec.values.count))
      writeIndexString("value", encoder: encoder)
      writeValueTypeLabel(encoder, indexTypeArray)
      for d in vec.values {
        writeIndexDouble(d, encoder: encoder)
      }
      writeTruncationMarker(encoder)
    case let .map(map):
      switch value.mapType {
      case .internalMax:
        writeValueTypeLabel(encoder, indexTypeInternalMax)
      case .minKey:
        writeValueTypeLabel(encoder, indexTypeMinKey)
      case .maxKey:
        writeValueTypeLabel(encoder, indexTypeMaxKey)
      case .int32:
        writeValueTypeLabel(encoder, indexTypeNumber)
        writeNumericInt64(value.int32RawInt64Value ?? 0, encoder: encoder)
      case .decimal128:
        if let quad = value.decimal128Quadruple {
          if quad.isNaN {
            writeValueTypeLabel(encoder, indexTypeNaN)
          } else {
            writeValueTypeLabel(encoder, indexTypeNumber)
            writeNumericQuadruple(quad, encoder: encoder)
          }
        }
      case .bsonTimestamp:
        writeValueTypeLabel(encoder, indexTypeBsonTimestamp)
        let ts = value.bsonTimestampValue ?? (0, 0)
        let packed = Int64(bitPattern: (UInt64(ts.seconds) << 32) | UInt64(ts.increment))
        encoder.writeLong(packed)
      case .bsonBinary:
        writeValueTypeLabel(encoder, indexTypeBsonBinary)
        if case let .bytes(rawBytes) = map[FirestoreValue.bsonBinaryFieldKey] {
          encoder.writeBytes(rawBytes)
        } else {
          encoder.writeBytes(Data())
        }
        writeTruncationMarker(encoder)
      case .bsonObjectId:
        writeValueTypeLabel(encoder, indexTypeBsonObjectID)
        encoder.writeBytes(Data((value.bsonObjectIdValue ?? "").utf8))
      case .regex:
        writeValueTypeLabel(encoder, indexTypeRegex)
        let rx = value.regexValue ?? ("", "")
        encoder.writeString(rx.pattern)
        encoder.writeString(rx.options)
        writeTruncationMarker(encoder)
      case .vector:
        if case let .array(elems) = map[FirestoreValue.vectorValueFieldKey] {
          writeValueTypeLabel(encoder, indexTypeVector)
          writeValueTypeLabel(encoder, indexTypeNumber)
          encoder.writeLong(Int64(elems.count))
          writeIndexString("value", encoder: encoder)
          writeValueTypeLabel(encoder, indexTypeArray)
          for elem in elems {
            switch elem {
            case let .double(d): writeIndexDouble(d, encoder: encoder)
            case let .integer(i): writeIndexDouble(Double(i), encoder: encoder)
            default: writeIndexValueAux(elem, encoder: encoder)
            }
          }
          writeTruncationMarker(encoder)
        }
      case .serverTimestamp:
        if case let .timestamp(ts) = map[FirestoreValue.localWriteTimeFieldKey] {
          writeValueTypeLabel(encoder, indexTypeServerTimestamp)
          encoder.writeLong(ts.seconds)
          encoder.writeLong(Int64(ts.nanoseconds))
        }
      case .normal:
        writeValueTypeLabel(encoder, indexTypeMap)
        for (key, val) in map.sorted(by: { $0.key < $1.key }) {
          writeIndexString(key.rawValue, encoder: encoder)
          writeIndexValueAux(val, encoder: encoder)
        }
        writeTruncationMarker(encoder)
      }
    }
  }

  private static func writeIndexString(_ value: String,
                                       encoder: any DirectionalIndexByteEncoder) {
    writeValueTypeLabel(encoder, indexTypeString)
    encoder.writeString(value)
  }

  private static func writeIndexDouble(_ number: Double,
                                       encoder: any DirectionalIndexByteEncoder) {
    if number.isNaN {
      writeValueTypeLabel(encoder, indexTypeNaN)
      return
    }
    writeValueTypeLabel(encoder, indexTypeNumber)
    writeNumericDouble(number, encoder: encoder)
  }

  private static func writeNumericInt64(_ v: Int64,
                                        encoder: any DirectionalIndexByteEncoder) {
    let asDouble = Double(v)
    let normalized = (asDouble == 0.0) ? 0.0 : asDouble
    encoder.writeDouble(normalized)
    encoder.writeLong(numberInInt64Range)
    encoder.writeLong(v)
    let subDoubleOrder: Int64
    if normalized >= 9_223_372_036_854_775_808.0 {
      subDoubleOrder = -1
    } else {
      let dInt = Int64(normalized)
      subDoubleOrder = v < dInt ? -1 : (v > dInt ? 1 : 0)
    }
    encoder.writeLong(subDoubleOrder + 1)
  }

  private static func writeNumericDouble(_ number: Double,
                                         encoder: any DirectionalIndexByteEncoder) {
    let normalized = (number == 0.0) ? 0.0 : number
    encoder.writeDouble(normalized)
    if normalized < -9_223_372_036_854_775_808.0 {
      encoder.writeLong(numberBelowInt64Min)
      encoder.writeLong(0)
      encoder.writeLong(1)
    } else if normalized >= 9_223_372_036_854_775_808.0 {
      encoder.writeLong(numberAtOrAboveTwoPow63)
      encoder.writeLong(0)
      encoder.writeLong(1)
    } else {
      let floored = normalized.rounded(.down)
      let hasFraction = floored != normalized
      encoder.writeLong(numberInInt64Range)
      encoder.writeLong(Int64(floored))
      encoder.writeLong(hasFraction ? 4 : 1)
    }
  }

  /// Encodes a non-NaN `Quadruple` using the same 4-part numeric tuple
  /// `(nearestDouble, rangeTag, exactInt64Floor, subIntTag)` as `writeNumericInt64` and
  /// `writeNumericDouble`, guaranteeing zero order inversions and exact cross-type key identity
  /// across `Int32`, `Int64`, `Double`, and `Decimal128` while preserving `±Infinity`
  /// overflow saturation outside binary64 range.
  private static func writeNumericQuadruple(_ quad: Quadruple,
                                            encoder: any DirectionalIndexByteEncoder) {
    let approx = quad.nearestDouble
    let normalized = (approx == 0.0) ? 0.0 : approx
    encoder.writeDouble(normalized)
    let subDoubleOrder: Int64
    if normalized.isInfinite {
      subDoubleOrder = 0
    } else {
      switch Quadruple.compare(quad, Quadruple(double: normalized)) {
      case .ascending: subDoubleOrder = -1
      case .same: subDoubleOrder = 0
      case .descending: subDoubleOrder = 1
      }
    }
    switch quad.int64RangeDecomposition() {
    case .belowInt64Min:
      encoder.writeLong(numberBelowInt64Min)
      encoder.writeLong(0)
      encoder.writeLong(subDoubleOrder + 1)
    case let .inInt64Range(floorVal, hasFraction):
      encoder.writeLong(numberInInt64Range)
      encoder.writeLong(floorVal)
      encoder.writeLong((hasFraction ? 3 : 0) + (subDoubleOrder + 1))
    case .atOrAboveTwoPow63:
      encoder.writeLong(numberAtOrAboveTwoPow63)
      encoder.writeLong(0)
      encoder.writeLong(subDoubleOrder + 1)
    }
  }

  private static func writeIndexEntityRef(_ ref: DocumentReferenceValue,
                                          encoder: any DirectionalIndexByteEncoder) {
    writeValueTypeLabel(encoder, indexTypeReference)
    encoder.writeString(ref.databaseID.projectID)
    encoder.writeString(ref.databaseID.databaseID)
    for segment in ref.key.path.segments {
      writeValueTypeLabel(encoder, indexTypeReferenceSegment)
      encoder.writeString(segment)
    }
    writeTruncationMarker(encoder)
  }

  private static func writeValueTypeLabel(_ encoder: any DirectionalIndexByteEncoder,
                                          _ typeOrder: Int64) {
    encoder.writeLong(typeOrder)
  }

  private static func writeTruncationMarker(_ encoder: any DirectionalIndexByteEncoder) {
    encoder.writeLong(notTruncated)
  }
}
