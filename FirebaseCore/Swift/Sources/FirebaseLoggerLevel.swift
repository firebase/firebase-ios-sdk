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

/**
 * The log levels used by internal logging.
 */
@nonexhaustive
#if _runtime(_ObjC)
  @objc(FIRLoggerLevel)
#endif
public enum FirebaseLoggerLevel: Int, @unchecked Sendable {
  /** Error level, matches ASL_LEVEL_ERR. */
  case error = 3
  /** Warning level, matches ASL_LEVEL_WARNING. */
  case warning = 4
  /** Notice level, matches ASL_LEVEL_NOTICE. */
  case notice = 5
  /** Info level, matches ASL_LEVEL_INFO. */
  case info = 6
  /** Debug level, matches ASL_LEVEL_DEBUG. */
  case debug = 7

  /** Minimum log level. */
  public static var min: FirebaseLoggerLevel {
    return .error
  }

  /** Maximum log level. */
  public static var max: FirebaseLoggerLevel {
    return .debug
  }
}
