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

/// Raises an Objective-C `NSException` on Apple platforms, or traps with `preconditionFailure` on
/// platforms without an Objective-C runtime.
///
/// Safety rule: never call this while holding a lock, during an `inout`/`modify` access, or with a
/// `defer` pending. Unwinding an `NSException` through Swift frames skips Swift cleanups and can
/// leave exclusivity records dangling. Validate first, release any lock, and then raise.
func raiseCoreException(name: String, reason: String) -> Never {
  #if _runtime(_ObjC)
    NSException(name: NSExceptionName(rawValue: name), reason: reason, userInfo: nil).raise()
    fatalError("unreachable: NSException.raise() returned")
  #else
    preconditionFailure("\(name): \(reason)")
  #endif
}
