// Copyright 2026 Google LLC
// Copyright 2021 M.Vokhmentsev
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

import Darwin
import Foundation

/// A 128-bit mantissa / 32-bit biased exponent binary floating-point number matching Firestore's
/// C++ `util::Quadruple` for exact Decimal128 parsing, comparison, and numeric interop across the
/// full IEEE 754-2008 Decimal128 range (`1e-6176` through `1e+6144`) without overflowing binary128.
public struct Quadruple: Sendable, CustomDebugStringConvertible {
  /// Exponent bias corresponding to `1.0 == 2^0` (`0x7FFF_FFFF`).
  public static let exponentBias: UInt32 = 0x7FFF_FFFF

  /// Biased exponent sentinel used for `±Infinity` and `NaN` (`0xFFFF_FFFF`).
  public static let infiniteExponent: UInt32 = 0xFFFF_FFFF

  /// Canonical quiet positive `NaN`.
  public static let nan = Quadruple(
    negative: false,
    exponent: infiniteExponent,
    mantissaHi: 1 << 63,
    mantissaLo: 0
  )

  public let negative: Bool
  public let exponent: UInt32
  public let mantissaHi: UInt64
  public let mantissaLo: UInt64

  /// Initializes a `Quadruple` representing `+0.0`.
  public init() {
    negative = false
    exponent = 0
    mantissaHi = 0
    mantissaLo = 0
  }

  /// Initializes a `Quadruple` from explicit sign, biased exponent, and 128-bit fractional
  /// mantissa.
  public init(negative: Bool, exponent: UInt32, mantissaHi: UInt64, mantissaLo: UInt64) {
    self.negative = negative
    self.exponent = exponent
    self.mantissaHi = mantissaHi
    self.mantissaLo = mantissaLo
  }

  /// Initializes a `Quadruple` from the packed 3-word representation `(exponentAndSign, mantissaHi,
  /// mantissaLo)`.
  public init(exponentAndSign: UInt64, mantissaHi: UInt64, mantissaLo: UInt64) {
    negative = (exponentAndSign >> 63) != 0
    exponent = UInt32(truncatingIfNeeded: exponentAndSign)
    self.mantissaHi = mantissaHi
    self.mantissaLo = mantissaLo
  }

  /// Exact lossless conversion from IEEE 754 binary64 `Double` to `Quadruple`.
  public init(double x: Double) {
    if x.isNaN {
      negative = false
      exponent = Self.infiniteExponent
      mantissaHi = 1 << 63
      mantissaLo = 0
    } else if x.isInfinite {
      negative = x.sign == .minus
      exponent = Self.infiniteExponent
      mantissaHi = 0
      mantissaLo = 0
    } else if x.isZero {
      negative = x.sign == .minus
      exponent = 0
      mantissaHi = 0
      mantissaLo = 0
    } else {
      negative = x < 0
      var xExponent: Int32 = 0
      let small = Darwin.frexp(abs(x), &xExponent)
      let biased = Int64(xExponent - 1) + Int64(Self.exponentBias)
      exponent = UInt32(biased)
      // Scale `small` in `[0.5, 1.0)` to its 53-bit significand integer, drop the implicit leading
      // 1 bit, and left-justify the 52 fractional bits into `mantissaHi` (`64 - 52 = 12`).
      let scaled = UInt64(Darwin.scalbn(small, 53))
      mantissaHi = (scaled & ((1 << 52) - 1)) << 12
      mantissaLo = 0
    }
  }

  /// Exact lossless conversion from signed 64-bit integer to `Quadruple`.
  public init(int64 x: Int64) {
    if x == 0 {
      negative = false
      exponent = 0
      mantissaHi = 0
      mantissaLo = 0
    } else if x == Int64.min {
      // `-2^63` cannot be negated in signed `Int64`.
      negative = true
      exponent = 63 + Self.exponentBias
      mantissaHi = 0
      mantissaLo = 0
    } else {
      let isNeg = x < 0
      let magnitude = UInt64(isNeg ? -x : x)
      negative = isNeg
      if magnitude == 1 {
        exponent = Self.exponentBias
        mantissaHi = 0
        mantissaLo = 0
      } else {
        let leadingZeros = magnitude.leadingZeroBitCount
        // Left-justify with the leading 1 bit dropped.
        mantissaHi = magnitude &<< (leadingZeros + 1)
        mantissaLo = 0
        exponent = UInt32(63 - leadingZeros) + Self.exponentBias
      }
    }
  }

  /// Exact lossless conversion from signed 32-bit integer to `Quadruple`.
  public init(int32 x: Int32) {
    self.init(int64: Int64(x))
  }

  /// Strictly parses a Firestore Decimal128 string matching C++ `Quadruple::Parse`.
  ///
  /// Accepted forms (no whitespace allowed):
  /// - Exact case-sensitive specials: `"NaN"`, `"Infinity"`, `"+Infinity"`, `"-Infinity"`.
  /// - `[+-]?[0-9]*(.[0-9]*)?([eE][+-]?[0-9]{1,9})?` containing at least one significand digit.
  public static func parse(_ s: String) -> Quadruple? {
    if s == "NaN" {
      return .nan
    }
    if s == "-Infinity" {
      return Quadruple(negative: true, exponent: infiniteExponent, mantissaHi: 0, mantissaLo: 0)
    }
    if s == "Infinity" || s == "+Infinity" {
      return Quadruple(negative: false, exponent: infiniteExponent, mantissaHi: 0, mantissaLo: 0)
    }

    let bytes = Array(s.utf8)
    let len = bytes.count
    var digits: [UInt8] = []
    digits.reserveCapacity(len)

    var negative = false
    var i = 0
    var exponent: Int64 = 0

    if i < len {
      if bytes[i] == 0x2D { // '-'
        negative = true
        i += 1
      } else if bytes[i] == 0x2B { // '+'
        i += 1
      }
    }

    while i < len, bytes[i] >= 0x30, bytes[i] <= 0x39 {
      digits.append(bytes[i] - 0x30)
      i += 1
    }

    if i < len, bytes[i] == 0x2E { // '.'
      i += 1
      let decimalStart = i
      while i < len, bytes[i] >= 0x30, bytes[i] <= 0x39 {
        digits.append(bytes[i] - 0x30)
        i += 1
      }
      exponent = Int64(decimalStart - i)
    }

    if i < len, bytes[i] == 0x65 || bytes[i] == 0x45 { // 'e' or 'E'
      i += 1
      var exponentSign: Int64 = 1
      if i < len {
        if bytes[i] == 0x2D { // '-'
          exponentSign = -1
          i += 1
        } else if bytes[i] == 0x2B { // '+'
          i += 1
        }
      }
      let firstExponent = i
      var exponentValue: Int64 = 0
      while i < len, bytes[i] >= 0x30, bytes[i] <= 0x39 {
        exponentValue = exponentValue * 10 + Int64(bytes[i] - 0x30)
        i += 1
        if i - firstExponent > 9 {
          return nil
        }
      }
      if i == firstExponent {
        return nil
      }
      exponent += exponentValue * exponentSign
    }

    if digits.isEmpty || i != len {
      return nil
    }

    var builder = QuadrupleBuilder()
    builder.parseDecimal(&digits, exp10: exponent)
    return Quadruple(
      negative: negative,
      exponent: builder.exponent,
      mantissaHi: builder.mantHi,
      mantissaLo: builder.mantLo
    )
  }

  public var isNaN: Bool {
    exponent == Self.infiniteExponent && !(mantissaHi == 0 && mantissaLo == 0)
  }

  public var isInfinite: Bool {
    exponent == Self.infiniteExponent && mantissaHi == 0 && mantissaLo == 0
  }

  public var isZero: Bool {
    exponent == 0 && mantissaHi == 0 && mantissaLo == 0
  }

  public var isNegative: Bool {
    negative
  }

  /// Lossy conversion to IEEE 754 binary64 `Double` matching C++ `Quadruple::operator double()`.
  /// Rounds out-of-range magnitudes to `±0.0` / `±Double.infinity` (truncating mantissa towards 0).
  public var doubleValue: Double {
    switch exponent {
    case 0:
      return negative ? -0.0 : 0.0
    case Self.infiniteExponent:
      if isNaN {
        return .nan
      }
      return negative ? -.infinity : .infinity
    default:
      let unbiasedExp = Int64(exponent) - Int64(Self.exponentBias)
      let shift = Int32(clamping: unbiasedExp - 52)
      let significand = Double((UInt64(1) << 52) | (mantissaHi >> 12))
      return Darwin.scalbn(significand, shift) * (negative ? -1.0 : 1.0)
    }
  }

  /// Exact IEEE 754 binary64 round-to-nearest-even conversion of this `Quadruple`.
  /// Values exceeding binary64 range saturate to `±Double.infinity`; values with magnitude
  /// `<= 2^-1075` underflow to `±0.0`.
  public var nearestDouble: Double {
    switch exponent {
    case 0:
      return negative ? -0.0 : 0.0
    case Self.infiniteExponent:
      if isNaN {
        return .nan
      }
      return negative ? -.infinity : .infinity
    default:
      let signBit = negative ? (UInt64(1) << 63) : UInt64(0)
      let unbiasedExp = Int64(exponent) - Int64(Self.exponentBias)

      if unbiasedExp > 1023 {
        return negative ? -.infinity : .infinity
      }

      if unbiasedExp >= -1022 {
        // Normal binary64 range (`[-1022, 1023]`).
        var biasedDoubleExp = UInt64(unbiasedExp + 1023)
        var sig52 = mantissaHi >> 12
        let roundBit = (mantissaHi >> 11) & 1
        let sticky = ((mantissaHi & 0x7FF) != 0) || (mantissaLo != 0)
        if roundBit == 1, sticky || (sig52 & 1) == 1 {
          sig52 += 1
          if sig52 == (UInt64(1) << 52) {
            sig52 = 0
            biasedDoubleExp += 1
            if biasedDoubleExp >= 0x7FF {
              return negative ? -.infinity : .infinity
            }
          }
        }
        return Double(bitPattern: signBit | (biasedDoubleExp << 52) | sig52)
      }

      if unbiasedExp < -1075 {
        return negative ? -0.0 : 0.0
      }

      if unbiasedExp == -1075 {
        // Halfway between `0` and `2^-1074`: ties-to-even rounds exact `2^-1075` to `±0.0`.
        if mantissaHi != 0 || mantissaLo != 0 {
          return Double(bitPattern: signBit | 1)
        }
        return negative ? -0.0 : 0.0
      }

      // Subnormal binary64 range (`[-1074, -1023]`).
      // `shift` is in `1...52`, so `rShift = 11 + shift` is in `12...63`.
      let shift = Int(-1022 - unbiasedExp)
      let rShift = 11 + shift
      let full64 = (UInt64(1) << 63) | (mantissaHi >> 1)
      let extraSticky = ((mantissaHi & 1) != 0) || (mantissaLo != 0)
      var sig = full64 >> rShift
      let roundBit = (full64 >> (rShift - 1)) & 1
      let lowMask = (UInt64(1) << (rShift - 1)) - 1
      let sticky = ((full64 & lowMask) != 0) || extraSticky
      if roundBit == 1, sticky || (sig & 1) == 1 {
        sig += 1
      }
      // If `sig` carries from `0x000F_FFFF_FFFF_FFFF` to `0x0010_0000_0000_0000`, that bit
      // pattern is already the exact IEEE 754 representation of `±2^-1022`.
      return Double(bitPattern: signBit | sig)
    }
  }

  /// Classification of a non-NaN `Quadruple` relative to the half-open `Int64` interval
  /// `[-2^63, 2^63)`.
  public enum Int64RangeDecomposition: Equatable, Sendable {
    /// Strictly less than `Int64.min` (`-2^63`), including `-Infinity`.
    case belowInt64Min
    /// Within `[-2^63, 2^63)`, decomposed as `self = floor + f` where `floor` is the exact
    /// mathematical `Int64` floor and `0 <= f < 1` (`hasFraction == (f > 0)`).
    case inInt64Range(floor: Int64, hasFraction: Bool)
    /// Greater than or equal to `+2^63` (`Int64.max + 1`), including `+Infinity`.
    case atOrAboveTwoPow63
  }

  /// Decomposes this non-NaN `Quadruple` against `[-2^63, 2^63)`.
  public func int64RangeDecomposition() -> Int64RangeDecomposition {
    switch exponent {
    case 0:
      return .inInt64Range(floor: 0, hasFraction: false)
    case Self.infiniteExponent:
      return negative ? .belowInt64Min : .atOrAboveTwoPow63
    default:
      let unbiasedExp = Int64(exponent) - Int64(Self.exponentBias)
      if unbiasedExp >= 63 {
        if !negative {
          return .atOrAboveTwoPow63
        }
        if unbiasedExp == 63, mantissaHi == 0, mantissaLo == 0 {
          return .inInt64Range(floor: Int64.min, hasFraction: false)
        }
        return .belowInt64Min
      }
      if unbiasedExp < 0 {
        // `0 < |self| < 1`.
        return .inInt64Range(floor: negative ? -1 : 0, hasFraction: true)
      }
      // `0 <= unbiasedExp <= 62` (`1 <= |self| < 2^63`).
      let e = Int(unbiasedExp)
      let magnitude: UInt64
      let hasFrac: Bool
      if e == 0 {
        magnitude = 1
        hasFrac = (mantissaHi != 0) || (mantissaLo != 0)
      } else {
        let fracBits = 64 - e // in `2...63`
        magnitude = (UInt64(1) << e) | (mantissaHi >> fracBits)
        let fracMask = (UInt64(1) << fracBits) - 1
        hasFrac = ((mantissaHi & fracMask) != 0) || (mantissaLo != 0)
      }
      if !negative {
        return .inInt64Range(floor: Int64(magnitude), hasFraction: hasFrac)
      }
      if !hasFrac {
        return .inInt64Range(floor: -Int64(magnitude), hasFraction: false)
      }
      // Negative non-integer `-(magnitude + f)` has mathematical floor `-magnitude - 1`.
      // Since `1 <= magnitude <= Int64.max`, `(-Int64(magnitude)) - 1` is in `[Int64.min, -2]`.
      return .inInt64Range(floor: -Int64(magnitude) - 1, hasFraction: true)
    }
  }

  /// Canonical key normalizing `-0` -> `+0` and all `NaN` bit patterns to canonical `NaN`.
  public var canonicalHashKey: (Bool, UInt32, UInt64, UInt64) {
    if isNaN {
      return (false, Self.infiniteExponent, 1 << 63, 0)
    }
    if isZero {
      return (false, 0, 0, 0)
    }
    return (negative, exponent, mantissaHi, mantissaLo)
  }

  /// Deterministic canonical string uniquely identifying the normalized `Quadruple` value
  /// (`-0` -> `"0"`, `NaN` -> `"NaN"`, `±Infinity`, or canonical bit-exact hex).
  public var canonicalString: String {
    if isNaN { return "NaN" }
    if isInfinite { return negative ? "-Infinity" : "Infinity" }
    if isZero { return "0" }
    let sign = negative ? "-" : ""
    let unbiased = Int64(exponent) - Int64(Self.exponentBias)
    return "\(sign)1x\(Self.hex16(mantissaHi))\(Self.hex16(mantissaLo))*2^\(unbiased)"
  }

  public var debugDescription: String {
    let sign = negative ? "-" : ""
    let unbiased = Int64(exponent) - Int64(Self.exponentBias)
    return "\(sign)1x\(Self.hex16(mantissaHi))\(Self.hex16(mantissaLo))*2^\(unbiased) =~ \(doubleValue)"
  }

  /// Raw C++ `Quadruple::Compare` ordering (`-0 < +0`, `NaN > +Infinity`).
  public func rawCompare(_ other: Quadruple) -> Int {
    let lessThan: Int
    let greaterThan: Int
    if negative {
      if !other.negative {
        return -1
      }
      lessThan = 1
      greaterThan = -1
    } else {
      if other.negative {
        return 1
      }
      lessThan = -1
      greaterThan = 1
    }
    if exponent < other.exponent {
      return lessThan
    } else if exponent > other.exponent {
      return greaterThan
    } else if mantissaHi < other.mantissaHi {
      return lessThan
    } else if mantissaHi > other.mantissaHi {
      return greaterThan
    } else if mantissaLo < other.mantissaLo {
      return lessThan
    } else if mantissaLo > other.mantissaLo {
      return greaterThan
    }
    return 0
  }

  /// Firestore canonical numeric comparison matching C++ `Compare128BitNumbers`:
  /// `NaN == NaN` and `NaN < -Infinity < negative < -0 == +0 < positive < +Infinity`.
  public static func compare(_ lhs: Quadruple, _ rhs: Quadruple) -> FirestoreCompare.Result {
    if lhs.isNaN {
      return rhs.isNaN ? .same : .ascending
    }
    if rhs.isNaN {
      return .descending
    }
    let a = lhs.isZero ? Quadruple() : lhs
    let b = rhs.isZero ? Quadruple() : rhs
    let cmp = a.rawCompare(b)
    if cmp < 0 { return .ascending }
    if cmp > 0 { return .descending }
    return .same
  }

  private static let hexAlphabet: [UInt8] = Array("0123456789abcdef".utf8)

  private static func hex16(_ value: UInt64) -> String {
    var chars = [UInt8](repeating: 0x30, count: 16)
    var v = value
    for idx in stride(from: 15, through: 0, by: -1) {
      chars[idx] = hexAlphabet[Int(v & 0xF)]
      v >>= 4
    }
    return String(decoding: chars, as: UTF8.self)
  }
}

extension Quadruple: Equatable {
  /// Firestore canonical equality: normalizes `-0 == +0` and `NaN == NaN`.
  public static func == (lhs: Quadruple, rhs: Quadruple) -> Bool {
    lhs.canonicalHashKey == rhs.canonicalHashKey
  }
}

extension Quadruple: Hashable {
  /// Consistent with `Equatable`: equal `Quadruple` values always hash identically.
  public func hash(into hasher: inout Hasher) {
    let key = canonicalHashKey
    hasher.combine(key.0)
    hasher.combine(key.1)
    hasher.combine(key.2)
    hasher.combine(key.3)
  }
}

// MARK: - QuadrupleBuilder (Port of Firestore C++ util/quadruple_builder.cc)

/// Multi-word quasidecimal-to-binary converter matching Firestore C++ `util::QuadrupleBuilder`.
private struct QuadrupleBuilder {
  // 2^192 = 6.277e57, so the 58th digit after the point may affect rounding.
  private static let maxMantissaLength = 59
  private static let maxExp10: Int64 = 646_456_993
  private static let minExp10: Int64 = -646_457_032
  private static let twoPow63Div10: Double = 922_337_203_685_477_580.0
  private static let pow2To31: Double = 2_147_483_648.0
  private static let lower32Bits: UInt64 = 0x0000_0000_FFFF_FFFF
  private static let higher32Bits: UInt64 = 0xFFFF_FFFF_0000_0000
  private static let log2Of10: Double = Darwin.log(10.0) / Darwin.log(2.0)
  private static let log2OfE: Double = 1.0 / Darwin.log(2.0)
  private static let exponentBias: Double = .init(Quadruple.exponentBias)
  private static let exponentOfInfinity: UInt64 = 0xFFFF_FFFF

  /// Packed 192-bit quasidecimal (`e` = signed decimal exponent bit pattern, `w1..w3` = 192-bit
  /// fractional mantissa divided by 10).
  private struct Packed4: Sendable {
    var w0: UInt64 = 0
    var w1: UInt64 = 0
    var w2: UInt64 = 0
    var w3: UInt64 = 0

    init(_ w0: UInt64 = 0, _ w1: UInt64 = 0, _ w2: UInt64 = 0, _ w3: UInt64 = 0) {
      self.w0 = w0
      self.w1 = w1
      self.w2 = w2
      self.w3 = w3
    }

    init(signedExp: Int64, _ w1: UInt64, _ w2: UInt64, _ w3: UInt64) {
      w0 = UInt64(bitPattern: signedExp)
      self.w1 = w1
      self.w2 = w2
      self.w3 = w3
    }
  }

  /// Unpacked 6 x 32-bit buffer (zero heap allocation).
  private struct Unpacked6 {
    var w0: UInt64 = 0
    var w1: UInt64 = 0
    var w2: UInt64 = 0
    var w3: UInt64 = 0
    var w4: UInt64 = 0
    var w5: UInt64 = 0

    @inline(__always)
    subscript(index: Int) -> UInt64 {
      get {
        switch index {
        case 0: return w0
        case 1: return w1
        case 2: return w2
        case 3: return w3
        case 4: return w4
        default: return w5
        }
      }
      set {
        switch index {
        case 0: w0 = newValue
        case 1: w1 = newValue
        case 2: w2 = newValue
        case 3: w3 = newValue
        case 4: w4 = newValue
        default: w5 = newValue
        }
      }
    }

    mutating func zero() {
      w0 = 0; w1 = 0; w2 = 0; w3 = 0; w4 = 0; w5 = 0
    }

    var isEmpty: Bool {
      (w0 | w1 | w2 | w3 | w4 | w5) == 0
    }
  }

  /// Unpacked 12 x 32-bit product buffer (zero heap allocation).
  private struct Unpacked12 {
    var w0: UInt64 = 0
    var w1: UInt64 = 0
    var w2: UInt64 = 0
    var w3: UInt64 = 0
    var w4: UInt64 = 0
    var w5: UInt64 = 0
    var w6: UInt64 = 0
    var w7: UInt64 = 0
    var w8: UInt64 = 0
    var w9: UInt64 = 0
    var w10: UInt64 = 0
    var w11: UInt64 = 0

    @inline(__always)
    subscript(index: Int) -> UInt64 {
      get {
        switch index {
        case 0: return w0
        case 1: return w1
        case 2: return w2
        case 3: return w3
        case 4: return w4
        case 5: return w5
        case 6: return w6
        case 7: return w7
        case 8: return w8
        case 9: return w9
        case 10: return w10
        default: return w11
        }
      }
      set {
        switch index {
        case 0: w0 = newValue
        case 1: w1 = newValue
        case 2: w2 = newValue
        case 3: w3 = newValue
        case 4: w4 = newValue
        case 5: w5 = newValue
        case 6: w6 = newValue
        case 7: w7 = newValue
        case 8: w8 = newValue
        case 9: w9 = newValue
        case 10: w10 = newValue
        default: w11 = newValue
        }
      }
    }

    mutating func zero() {
      w0 = 0; w1 = 0; w2 = 0; w3 = 0; w4 = 0; w5 = 0
      w6 = 0; w7 = 0; w8 = 0; w9 = 0; w10 = 0; w11 = 0
    }
  }

  // Positive powers of two: 2^0, 2^(2^0), 2^(2^1), ..., 2^(2^31).
  private static let posPowersOf2: [Packed4] = [
    Packed4(signedExp: 1, 0x1999_9999_9999_9999, 0x9999_9999_9999_9999, 0x9999_9999_9999_999A),
    Packed4(signedExp: 1, 0x3333_3333_3333_3333, 0x3333_3333_3333_3333, 0x3333_3333_3333_3334),
    Packed4(signedExp: 1, 0x6666_6666_6666_6666, 0x6666_6666_6666_6666, 0x6666_6666_6666_6667),
    Packed4(signedExp: 2, 0x28F5_C28F_5C28_F5C2, 0x8F5C_28F5_C28F_5C28, 0xF5C2_8F5C_28F5_C290),
    Packed4(signedExp: 3, 0x4189_374B_C6A7_EF9D, 0xB22D_0E56_0418_9374, 0xBC6A_7EF9_DB22_D0E6),
    Packed4(signedExp: 5, 0xA7C5_AC47_1B47_8423, 0x0FCF_80DC_3372_1D53, 0xCDDD_6E04_C059_2104),
    Packed4(signedExp: 10, 0x6DF3_7F67_5EF6_EADF, 0x5AB9_A207_2D44_268D, 0x97DF_837E_6748_956E),
    Packed4(signedExp: 20, 0x2F39_4219_2484_46BA, 0xA23D_2EC7_29AF_3D61, 0x0607_AA01_67DD_94CB),
    Packed4(signedExp: 39, 0x571C_BEC5_54B6_0DBB, 0xD5F6_4BAF_0506_840D, 0x451D_B70D_5904_029B),
    Packed4(signedExp: 78, 0x1DA4_8CE4_68E7_C702, 0x6520_247D_3556_476D, 0x1469_CAF6_DB22_4CFA),
    Packed4(signedExp: 155, 0x2252_F0E5_B397_69DC, 0x9AE2_EEA3_0CA3_ADE0, 0xEEAA_3C08_DFE8_4E30),
    Packed4(signedExp: 309, 0x2E05_5C9A_3F6B_A793, 0x1658_3A81_6EB6_0A59, 0x22C4_B082_6CF1_EBF7),
    Packed4(signedExp: 617, 0x52BB_45E9_CF23_F17F, 0x7688_C076_06E5_0364, 0xB344_79AA_9D44_9A57),
    Packed4(signedExp: 1234, 0x1ABC_81C8_FF5F_846C, 0x8F5E_3C98_53E3_8C97, 0x4506_0097_F3BF_9296),
    Packed4(signedExp: 2467, 0x1BEC_53B5_10DA_A7B4, 0x4836_9ED7_7DBB_0EB1, 0x3B05_587B_2187_B41E),
    Packed4(signedExp: 4933, 0x1E75_063A_5BA9_1326, 0x8ABF_B8E4_6001_6AE3, 0x2800_8702_D29E_8A3C),
    Packed4(signedExp: 9865, 0x243C_5D8B_B5C5_FA55, 0x40C6_D248_C588_1915, 0x4C0F_D99F_D5BE_FC22),
    Packed4(signedExp: 19729, 0x334A_5570_C3F4_EF3C, 0xA13C_36C4_3F97_9C90, 0xDA7A_C473_555F_B7A8),
    Packed4(signedExp: 39457, 0x66C3_0444_5DD9_8F3B, 0xA8C2_93A2_0E47_A41B, 0x4C5B_03DC_1260_4964),
    Packed4(signedExp: 78914, 0x293F_FBF5_FB02_8CC4, 0x89D3_E5FF_4423_8406, 0x369A_339E_1BFE_8C9B),
    Packed4(
      signedExp: 157_827,
      0x4277_92FB_B68E_5D20,
      0x7B29_7CD9_FC15_4B62,
      0xF091_4211_4AA9_A20C
    ),
    Packed4(
      signedExp: 315_653,
      0xAC92_BC65_AD5C_08FC,
      0x00BE_EB11_5A56_6C19,
      0x4BA8_82D8_A462_2437
    ),
    Packed4(
      signedExp: 631_306,
      0x7455_8144_0F92_E80E,
      0x4DA8_22CF_7F89_6F41,
      0x509D_5986_7816_4ECD
    ),
    Packed4(
      signedExp: 1_262_612,
      0x34DD_99B4_C695_23A5,
      0x64BC_2E8F_0D8B_1044,
      0xB03B_1C96_DA5D_D349
    ),
    Packed4(
      signedExp: 2_525_223,
      0x6D2B_BEA9_D6D2_5A08,
      0xA0A4_606A_88E9_6B70,
      0x1820_63BB_C2FE_8520
    ),
    Packed4(
      signedExp: 5_050_446,
      0x2E8E_47D6_3BFD_D6E3,
      0x2B55_FA89_76EA_A3E9,
      0x1A6B_9D30_8641_2A73
    ),
    Packed4(
      signedExp: 10_100_891,
      0x54AA_68EF_A1D7_19DF,
      0xD850_5806_612C_5C8F,
      0xAD06_8837_FEE8_B43A
    ),
    Packed4(
      signedExp: 20_201_782,
      0x1C00_464C_CB7B_AE77,
      0x9E38_7778_4C77_982C,
      0xD94A_F3B6_1717_404F
    ),
    Packed4(
      signedExp: 40_403_563,
      0x1EA0_99C8_BE2B_6CD0,
      0x8BFB_6D53_9FA5_0466,
      0x6D3B_C37E_69A8_4218
    ),
    Packed4(
      signedExp: 80_807_125,
      0x24A4_57F4_66CE_8D18,
      0xF2C8_F3B8_1BC6_BB59,
      0xA78C_7576_92E0_2D49
    ),
    Packed4(
      signedExp: 161_614_249,
      0x3472_5667_7ABA_6B53,
      0x3FBF_90D3_0611_A67C,
      0x1E03_9D87_E0BD_B32B
    ),
    Packed4(
      signedExp: 323_228_497,
      0x6B72_7DAF_0FD3_432A,
      0x71F7_1121_F9E4_200F,
      0x8FCD_9942_D486_C10C
    ),
    Packed4(
      signedExp: 646_456_994,
      0x2D18_E844_84D9_1F78,
      0x4079_BFE7_829D_EC6F,
      0x2155_1643_E365_ABC6
    ),
  ]

  // Negative powers of two: 2^0, 2^-(2^0), 2^-(2^1), ..., 2^-(2^31).
  private static let negPowersOf2: [Packed4] = [
    Packed4(signedExp: 1, 0x1999_9999_9999_9999, 0x9999_9999_9999_9999, 0x9999_9999_9999_999A),
    Packed4(signedExp: 0, 0x8000_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000),
    Packed4(signedExp: 0, 0x4000_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0001),
    Packed4(signedExp: -1, 0xA000_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000),
    Packed4(signedExp: -2, 0x6400_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000),
    Packed4(signedExp: -4, 0x2710_0000_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0001),
    Packed4(signedExp: -9, 0x3B9A_CA00_0000_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0001),
    Packed4(signedExp: -19, 0x8AC7_2304_89E8_0000, 0x0000_0000_0000_0000, 0x0000_0000_0000_0000),
    Packed4(signedExp: -38, 0x4B3B_4CA8_5A86_C47A, 0x098A_2240_0000_0000, 0x0000_0000_0000_0001),
    Packed4(signedExp: -77, 0xDD15_FE86_AFFA_D912, 0x49EF_0EB7_13F3_9EBE, 0xAA98_7B6E_6FD2_A002),
    Packed4(signedExp: -154, 0xBEEE_FB58_4AFF_8603, 0xAAFB_550F_FACF_D8FA, 0x5CA4_7E4F_88D4_5371),
    Packed4(signedExp: -308, 0x8E67_9C2F_5E44_FF8F, 0x570F_09EA_A7EA_7648, 0x5961_DB50_C6D2_B888),
    Packed4(signedExp: -616, 0x4F37_1B33_99FC_2AB0, 0x8170_041C_9FEB_05AA, 0xC7C3_4344_7C75_BCF6),
    Packed4(signedExp: -1233, 0xF51E_9281_7901_3FD3, 0xDE4B_D12C_DE4D_985C, 0x4A57_3CA6_F94B_FF14),
    Packed4(signedExp: -2466, 0xEAB3_8812_7BCC_AFF7, 0x1667_6391_42B9_FBAE, 0x775E_C999_5E10_39FB),
    Packed4(signedExp: -4932, 0xD72C_B2A9_5C7E_F6CC, 0xE81B_F1E8_25BA_7515, 0xC2FE_B521_D6CB_5DCD),
    Packed4(signedExp: -9864, 0xB4DC_1BE6_6045_02DC, 0xD491_079B_8EEF_6535, 0x578D_3965_D24D_E84D),
    Packed4(
      signedExp: -19728,
      0x7FC6_447B_EE60_EA43,
      0x2548_DA5C_8B12_5B27,
      0x5F42_D114_2F41_D349
    ),
    Packed4(
      signedExp: -39456,
      0x3FC6_5180_F88A_F8FB,
      0x6A69_15F3_8334_9413,
      0x063C_3708_B6CE_B291
    ),
    Packed4(
      signedExp: -78913,
      0x9EE0_197C_8DCD_55BF,
      0x2B2B_9B94_2C38_F4A2,
      0x0F8B_A634_E9C7_06AE
    ),
    Packed4(
      signedExp: -157_826,
      0x6299_63A2_5B8B_2D79,
      0xD00B_9D22_86F7_0876,
      0xE970_0470_0C36_44FC
    ),
    Packed4(
      signedExp: -315_652,
      0x25F9_CC30_8CEE_F4F3,
      0x40F1_9543_911A_4546,
      0xA2CD_3894_52CF_C366
    ),
    Packed4(
      signedExp: -631_305,
      0x3855_97B0_D47E_76B8,
      0x1B9F_67E1_03BF_2329,
      0xC311_9848_5959_85F7
    ),
    Packed4(
      signedExp: -1_262_611,
      0x7BF7_95D2_76C1_2F66,
      0x66A6_1D62_A446_659A,
      0xA1A4_D73B_EBF0_93D5
    ),
    Packed4(
      signedExp: -2_525_222,
      0x3C07_D96A_B1ED_7799,
      0xCB73_55C2_2CC0_5AC0,
      0x4FFC_0AB7_3B1F_6A49
    ),
    Packed4(
      signedExp: -5_050_445,
      0x8CC4_CD8C_3EDE_FB9A,
      0x6C8F_F86A_90A9_7E0C,
      0x166C_FDDB_F98B_71BF
    ),
    Packed4(
      signedExp: -10_100_890,
      0x4D67_D81C_C88E_1228,
      0x1D7C_FB06_666B_79B3,
      0x7B91_6728_AAA4_E70D
    ),
    Packed4(
      signedExp: -20_201_781,
      0xEA0C_5549_4E7A_552D,
      0xB88C_B948_4BB8_6C61,
      0x8D44_893C_610B_B7DF
    ),
    Packed4(
      signedExp: -40_403_562,
      0xD5FA_8C82_1EC0_C24A,
      0xA80E_46E7_64E0_F8B0,
      0xA727_6BFA_432F_AC7E
    ),
    Packed4(
      signedExp: -80_807_124,
      0xB2DA_E307_426F_6791,
      0xC970_B82F_58B1_2918,
      0x0472_592F_7F39_190E
    ),
    Packed4(
      signedExp: -161_614_248,
      0x7CF5_1EDD_8A15_F1C9,
      0x656D_AB34_98F8_E697,
      0x12DA_A2A8_0E53_C807
    ),
    Packed4(
      signedExp: -323_228_496,
      0x3CFE_609A_B588_3C50,
      0xBEC8_B5D2_2B19_8871,
      0xE184_7770_3B46_22B4
    ),
    Packed4(
      signedExp: -646_456_993,
      0x9152_447B_9D7C_DA9A,
      0x3B4D_3F61_10D7_7AAD,
      0xFA81_BAD1_C394_ADB4
    ),
  ]

  var exponent: UInt32 = 0
  var mantHi: UInt64 = 0
  var mantLo: UInt64 = 0

  mutating func parseDecimal(_ digits: inout [UInt8], exp10 rawExp10: Int64) {
    var exp10 = rawExp10 + Int64(digits.count) - 1
    exponent = 0
    mantHi = 0
    mantLo = 0

    var mantissa = Unpacked6()
    let exp10Corr = parseMantissa(&digits, into: &mantissa)
    if exp10Corr == 0, mantissa.isEmpty {
      return
    }
    exp10 += exp10Corr
    if exp10 < Self.minExp10 {
      return
    }
    if exp10 > Self.maxExp10 {
      exponent = UInt32(Self.exponentOfInfinity)
      return
    }
    let exp2 = findBinaryExponent(exp10: exp10, mantissa: mantissa)
    findBinaryMantissa(exp10: exp10, exp2: exp2, mantissa: mantissa)
  }

  private func parseMantissa(_ digits: inout [UInt8], into mantissa: inout Unpacked6) -> Int64 {
    mantissa.zero()
    var firstDigit = 0
    while firstDigit < digits.count, digits[firstDigit] == 0 {
      firstDigit += 1
    }
    if firstDigit == digits.count {
      return 0
    }
    var expCorr = Int64(-firstDigit)
    if digits.count - firstDigit > Self.maxMantissaLength {
      let carry = digits[firstDigit + Self.maxMantissaLength] >= 5
      var truncated = Array(digits[firstDigit ..< (firstDigit + Self.maxMantissaLength)])
      if carry {
        expCorr += Int64(addCarry(&truncated))
      }
      digits = truncated
      firstDigit = 0
    }
    for i in stride(from: digits.count - 1, through: firstDigit, by: -1) {
      mantissa.w0 |= UInt64(digits[i]) << 32
      divBuffBy10(&mantissa)
    }
    return expCorr
  }

  private func divBuffBy10(_ buffer: inout Unpacked6) {
    for i in 0 ..< 6 {
      let r = buffer[i] % 10
      buffer[i] /= 10
      if i + 1 < 6 {
        buffer[i + 1] += r << 32
      }
    }
  }

  private func addCarry(_ digits: inout [UInt8]) -> Int32 {
    for i in stride(from: digits.count - 1, through: 0, by: -1) {
      if digits[i] == 9 {
        digits[i] = 0
      } else {
        digits[i] += 1
        return 0
      }
    }
    digits[0] = 1
    return 1
  }

  private func findBinaryExponent(exp10: Int64, mantissa: Unpacked6) -> Double {
    let mant10 = (mantissa.w0 << 31) | (mantissa.w1 >> 1)
    let mant10d = Double(mant10) / Self.twoPow63Div10
    return Darwin.floor(Double(exp10) * Self.log2Of10 + Self.log2OfE * Darwin.log(mant10d))
  }

  private mutating func findBinaryMantissa(exp10: Int64, exp2 initialExp2: Double,
                                           mantissa: Unpacked6) {
    let power = powerOfTwo(-initialExp2)
    var mant12 = multUnpacked6x32byPacked(mantissa, power)
    multBuffBy10(&mant12)
    if power.w0 != UInt64(bitPattern: -exp10) {
      multBuffBy10(&mant12)
    }
    var exp2 = initialExp2 + Double(normalizeMant(&mant12))
    exp2 += Self.exponentBias
    if exp2 <= 0 {
      return
    }
    exp2 += Double(roundUp(&mant12))
    if exp2 >= Double(Self.exponentOfInfinity) {
      exponent = UInt32(Self.exponentOfInfinity)
    } else {
      exponent = UInt32(exp2)
      mantHi = (mant12.w0 &<< 32) &+ mant12.w1
      mantLo = (mant12.w2 &<< 32) &+ mant12.w3
    }
  }

  private func powerOfTwo(_ rawExp: Double) -> Packed4 {
    if rawExp == 0 {
      return Self.posPowersOf2[0]
    }
    var exp = rawExp
    let useNeg = exp < 0
    if useNeg {
      exp = -exp
    }
    var power = Packed4()
    var currPowOf2 = Self.pow2To31
    var idx = 32
    var firstPower = true
    while exp > 0 && idx >= 1 {
      if exp >= currPowOf2 {
        let entry = useNeg ? Self.negPowersOf2[idx] : Self.posPowersOf2[idx]
        if firstPower {
          power = entry
          firstPower = false
        } else {
          power = multPacked3x64AndAdjustExponent(power, entry)
        }
        exp -= currPowOf2
      }
      idx -= 1
      currPowOf2 *= 0.5
    }
    return power
  }

  private func multPacked3x64AndAdjustExponent(_ factor1: Packed4,
                                               _ factor2: Packed4) -> Packed4 {
    var product = multPacked3x64Simply(factor1, factor2)
    let expCorr = correctPossibleUnderflow(&product)
    var result = pack6x32To3x64(product)
    result.w0 = factor1.w0 &+ factor2.w0 &+ UInt64(bitPattern: Int64(expCorr))
    return result
  }

  private func multPacked3x64Simply(_ factor1: Packed4,
                                    _ factor2: Packed4) -> Unpacked12 {
    var result = Unpacked12()
    let aBuf = unpack3x64To6x32(factor1)
    let bBuf = unpack3x64To6x32(factor2)
    for i in stride(from: 5, through: 0, by: -1) {
      let a = aBuf[i]
      for j in stride(from: 5, through: 0, by: -1) {
        let part = a * bBuf[j]
        result[j + i + 1] &+= part & Self.lower32Bits
        result[j + i] &+= part >> 32
      }
    }
    for i in stride(from: 11, through: 1, by: -1) {
      result[i - 1] &+= result[i] >> 32
      result[i] &= Self.lower32Bits
    }
    return result
  }

  private func correctPossibleUnderflow(_ mantissa: inout Unpacked12) -> Int32 {
    var expCorr: Int32 = 0
    while isLessThanOne(mantissa) {
      multBuffBy10(&mantissa)
      expCorr -= 1
    }
    return expCorr
  }

  private func isLessThanOne(_ buffer: Unpacked12) -> Bool {
    if buffer.w0 < 0x1999_9999 { return true }
    if buffer.w0 > 0x1999_9999 { return false }
    for i in 1 ..< 12 {
      let v = buffer[i]
      if v < 0x9999_9999 { return true }
      if v > 0x9999_9999 { return false }
    }
    return false
  }

  private func multUnpacked6x32byPacked(_ factor1: Unpacked6,
                                        _ factor2: Packed4) -> Unpacked12 {
    var product = Unpacked12()
    let bBuf = unpack3x64To6x32(factor2)
    for i in stride(from: 5, through: 0, by: -1) {
      let a = factor1[i]
      for j in stride(from: 5, through: 0, by: -1) {
        let part = a * bBuf[j]
        product[j + i + 1] &+= part & Self.lower32Bits
        product[j + i] &+= part >> 32
      }
    }
    for i in stride(from: 11, through: 1, by: -1) {
      product[i - 1] &+= product[i] >> 32
      product[i] &= Self.lower32Bits
    }
    return product
  }

  private func multBuffBy10(_ buffer: inout Unpacked12) {
    buffer.w0 &= Self.lower32Bits
    buffer.w11 *= 10
    for i in stride(from: 10, through: 0, by: -1) {
      buffer[i] = buffer[i] * 10 &+ (buffer[i + 1] >> 32)
      buffer[i + 1] &= Self.lower32Bits
    }
  }

  private func normalizeMant(_ mantissa: inout Unpacked12) -> Int32 {
    guard mantissa.w0 != 0 else { return 0 }
    let expCorr = Int32(31 - mantissa.w0.leadingZeroBitCount)
    if expCorr != 0 {
      divBuffByPower2(&mantissa, exp2: expCorr)
    }
    return expCorr
  }

  private func roundUp(_ mantissa: inout Unpacked12) -> Int32 {
    addToBuff(&mantissa, idx: 5, summand: 100)
    addToBuff(&mantissa, idx: 4, summand: 0x8000_0000)
    if (mantissa.w0 & (Self.higher32Bits &<< 1)) != 0 {
      divBuffByPower2(&mantissa, exp2: 1)
      return 1
    }
    return 0
  }

  private func pack6x32To3x64(_ unpacked: Unpacked12) -> Packed4 {
    Packed4(
      0,
      (unpacked.w0 &<< 32) &+ unpacked.w1,
      (unpacked.w2 &<< 32) &+ unpacked.w3,
      (unpacked.w4 &<< 32) &+ unpacked.w5
    )
  }

  private func unpack3x64To6x32(_ qd192: Packed4) -> Unpacked6 {
    Unpacked6(
      w0: qd192.w1 >> 32,
      w1: qd192.w1 & Self.lower32Bits,
      w2: qd192.w2 >> 32,
      w3: qd192.w2 & Self.lower32Bits,
      w4: qd192.w3 >> 32,
      w5: qd192.w3 & Self.lower32Bits
    )
  }

  private func divBuffByPower2(_ buffer: inout Unpacked12, exp2: Int32) {
    let absExp = Int(exp2 >= 0 ? exp2 : -exp2)
    guard absExp > 0, absExp < 32 else { return }
    let backShift = UInt64(32 - absExp)
    let exp2Shift = UInt64(absExp)
    if exp2 > 0 {
      for i in stride(from: 11, through: 1, by: -1) {
        buffer[i] = (buffer[i] >> exp2Shift) | ((buffer[i - 1] &<< backShift) & Self.lower32Bits)
      }
      buffer.w0 >>= exp2Shift
    } else {
      buffer.w0 = (buffer.w0 &<< exp2Shift) | (buffer.w1 >> backShift)
      for i in 1 ..< 11 {
        buffer[i] = ((buffer[i] &<< exp2Shift) & Self.lower32Bits) | (buffer[i + 1] >> backShift)
      }
      buffer.w11 = (buffer.w11 &<< exp2Shift) & Self.lower32Bits
    }
  }

  private func addToBuff(_ buff: inout Unpacked12, idx: Int, summand: UInt64) {
    buff[idx] &+= summand
    for i in stride(from: idx, through: 1, by: -1) {
      if (buff[i] & Self.higher32Bits) != 0 {
        buff[i] &= Self.lower32Bits
        buff[i - 1] &+= 1
      } else {
        break
      }
    }
  }
}
