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

// Cross-SDK provenance:
//   C++:     Firestore/core/src/util/log.{h,cc}
//   Android: firebase-firestore/.../util/Logger.java
//   Web:     packages/firestore/src/util/log.ts

import Foundation

/// Log severity levels for `FirestoreCore` diagnostics.
public enum FirestoreCoreLogLevel: Int, Sendable, Comparable {
  case debug = 0
  case warning = 1
  case none = 2

  public static func < (lhs: FirestoreCoreLogLevel, rhs: FirestoreCoreLogLevel) -> Bool {
    lhs.rawValue < rhs.rawValue
  }
}

/// Thread-safe diagnostic logger shared across `FirestoreCore` and bridged by `FirebaseFirestore`.
public enum FirestoreCoreLogger {
  private final class State: @unchecked Sendable {
    let lock = NSLock()
    var level: FirestoreCoreLogLevel = .warning
    var handler: (@Sendable (FirestoreCoreLogLevel, String, String) -> Void)?
  }

  private static let state = State()

  public static var logLevel: FirestoreCoreLogLevel {
    get {
      state.lock.lock()
      defer { state.lock.unlock() }
      return state.level
    }
    set {
      state.lock.lock()
      state.level = newValue
      state.lock.unlock()
    }
  }

  public static func setHandler(_ handler: (@Sendable (FirestoreCoreLogLevel, String, String)
      -> Void)?) {
    state.lock.lock()
    state.handler = handler
    state.lock.unlock()
  }

  public static func debug(_ tag: String, _ message: @autoclosure () -> String) {
    log(.debug, tag: tag, message: message)
  }

  public static func warn(_ tag: String, _ message: @autoclosure () -> String) {
    log(.warning, tag: tag, message: message)
  }

  private static func log(_ level: FirestoreCoreLogLevel,
                          tag: String,
                          message: () -> String) {
    state.lock.lock()
    let currentLevel = state.level
    let handler = state.handler
    state.lock.unlock()

    guard level >= currentLevel, currentLevel != .none else { return }
    let text = message()
    if let handler {
      handler(level, tag, text)
    }
  }
}
