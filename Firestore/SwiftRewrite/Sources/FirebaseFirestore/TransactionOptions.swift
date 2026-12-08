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

/// Options to customize transaction execution, such as maximum retry attempts.
// SAFETY: Mutable `_maxAttempts` storage is synchronized exclusively under `lock` (`NSLock`).
@objc(FIRTransactionOptions)
public final class TransactionOptions: NSObject, NSCopying, @unchecked Sendable {
  private let lock = NSLock()
  private var _maxAttempts: Int = 5

  /// The maximum number of attempts to commit before failing a transaction.
  @objc public var maxAttempts: Int {
    get {
      lock.lock()
      defer { lock.unlock() }
      return _maxAttempts
    }
    set {
      if newValue <= 0 || newValue > Int(Int32.max) {
        throwInvalidArgument("Max attempts must be between 1 and \(Int32.max).")
      }
      lock.lock()
      _maxAttempts = newValue
      lock.unlock()
    }
  }

  /// Creates default `TransactionOptions` with `maxAttempts` set to 5.
  @objc override public init() {
    super.init()
  }

  /// Creates `TransactionOptions` configured with `maxAttempts`.
  public init(maxAttempts: Int) {
    super.init()
    self.maxAttempts = maxAttempts
  }

  /// Creates a copy of this `TransactionOptions` instance.
  public func copy(with zone: NSZone? = nil) -> Any {
    let copy = TransactionOptions()
    copy.maxAttempts = maxAttempts
    return copy
  }

  /// Returns whether `object` is a `TransactionOptions` instance with equal `maxAttempts`.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? TransactionOptions else { return false }
    return maxAttempts == other.maxAttempts
  }

  /// A hash value based on `maxAttempts`.
  override public var hash: Int {
    maxAttempts.hashValue
  }
}

// SAFETY: All reads and writes delegate through the actor-isolated `TransactionContext` and
// synchronized `NSLock`.
