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
import os

private protocol LockBox<State>: AnyObject, Sendable {
  associatedtype State
  func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R
}

@available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *)
private final class UnfairLockBox<State: Sendable>: LockBox, Sendable {
  private let lock: OSAllocatedUnfairLock<State>

  init(initialState: State) {
    lock = OSAllocatedUnfairLock(initialState: initialState)
  }

  func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
    try lock.withLockUnchecked(body)
  }
}

private final class NSLockBox<State: Sendable>: LockBox, @unchecked Sendable {
  private let lock = NSLock()
  private var state: State

  init(initialState: State) {
    state = initialState
  }

  func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
    lock.lock()
    defer { lock.unlock() }
    return try body(&state)
  }
}

/// Synchronized state container backed by `OSAllocatedUnfairLock` on iOS 16+ / macOS 13+
/// with an `NSLock` fallback for earlier OS versions.
public final class LockedState<State: Sendable>: Sendable {
  private let box: any LockBox<State>

  public init(_ initialState: State) {
    if #available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *) {
      box = UnfairLockBox(initialState: initialState)
    } else {
      box = NSLockBox(initialState: initialState)
    }
  }

  public func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
    try box.withLock(body)
  }
}
