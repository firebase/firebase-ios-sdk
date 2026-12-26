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

// The Firebase version, which FirebaseCore reports through `FirebaseVersion()` and
// `FIRFirebaseVersion()`.
//
// This file isn't compiled yet: FirebaseCore is still Objective-C, and reads the version from the
// `Firebase_VERSION` build setting. When FirebaseCore is implemented in Swift, this literal becomes
// the version's single source in code, and that build setting goes away.
//
// Keep the declaration below in the same form as the one in Package.swift. The release tooling
// (ReleaseTooling/Sources/FirebaseReleaser/InitializeRelease.swift) updates both with the same
// command, and SwiftPMTests/version-test checks that they match.

let firebaseVersion = "13.3.0"
