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

// Keep the declaration below in the same form as the one in Package.swift. The release tooling
// (ReleaseTooling/Sources/FirebaseReleaser/InitializeRelease.swift) updates both with the same
// command, and SwiftPMTests/version-test checks that they match.

let firebaseVersion = "13.3.0"

/** Returns the current version of Firebase. */
@discardableResult
public func FirebaseVersion() -> String {
  return firebaseVersion
}

#if _runtime(_ObjC)
  /// C ABI entry point backing the deprecated `FIRFirebaseVersion()` declaration in `FIRVersion.h`
  /// (required by prebuilt `FirebaseAnalytics` and legacy Objective-C callers).
  @usableFromInline
  @_cdecl("FIRFirebaseVersion")
  func _FIRFirebaseVersion() -> NSString {
    return firebaseVersion as NSString
  }
#endif
