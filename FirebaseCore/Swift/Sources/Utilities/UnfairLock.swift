// Copyright 2025 Google LLC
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
#if canImport(os)
  private import os.lock
#endif

/// A reference wrapper around `os_unfair_lock` (falling back to `NSLock` on non-Apple platforms).
/// Replace this class with `OSAllocatedUnfairLock` once we support only iOS 16+. For an explanation
/// on why this is necessary, see the docs:
/// https://developer.apple.com/documentation/os/osallocatedunfairlock
@_spi(FirebaseCoreInternal)
public final class UnfairLock<Value>: @unchecked Sendable {
  #if canImport(os)
    private let lockPointer: UnsafeMutablePointer<os_unfair_lock>
  #else
    private let nsLock = NSLock()
  #endif
  // Stored out-of-line so zero-sized `Value` types (like `Void`) cannot alias offset 0 (`isa`)
  // of `self` and trigger Swift exclusivity / TSan races with concurrent callers entering
  // `withLock` before acquiring the lock.
  private let valuePointer: UnsafeMutablePointer<Value>

  @_spi(FirebaseCoreInternal)
  public init(_ value: consuming sending Value) {
    #if canImport(os)
      lockPointer = UnsafeMutablePointer<os_unfair_lock>
        .allocate(capacity: 1)
      lockPointer.initialize(to: os_unfair_lock())
    #endif
    valuePointer = UnsafeMutablePointer<Value>.allocate(capacity: 1)
    valuePointer.initialize(to: value)
  }

  deinit {
    valuePointer.deinitialize(count: 1)
    valuePointer.deallocate()
    #if canImport(os)
      lockPointer.deinitialize(count: 1)
      lockPointer.deallocate()
    #endif
  }

  @_spi(FirebaseCoreInternal)
  public func value() -> Value {
    lock()
    defer { unlock() }
    return valuePointer.pointee
  }

  @discardableResult
  @_spi(FirebaseCoreInternal)
  public borrowing func withLock<Result>(_ body: (inout sending Value) throws
    -> sending Result) rethrows -> sending Result {
    lock()
    defer { unlock() }
    return try body(&valuePointer.pointee)
  }

  @discardableResult
  @_spi(FirebaseCoreInternal)
  public borrowing func withLock<Result>(_ body: (inout sending Value) -> sending Result)
    -> sending Result {
    lock()
    defer { unlock() }
    return body(&valuePointer.pointee)
  }

  private func lock() {
    #if canImport(os)
      os_unfair_lock_lock(lockPointer)
    #else
      nsLock.lock()
    #endif
  }

  private func unlock() {
    #if canImport(os)
      os_unfair_lock_unlock(lockPointer)
    #else
      nsLock.unlock()
    #endif
  }
}
