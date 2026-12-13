# Cloud Firestore Native Swift Prototype

Experimental native Swift 6 implementation of the Cloud Firestore Apple SDK, built on Apple system frameworks (`Network`, `Security`, and `libsqlite3`) instead of the shipping C++ stack (gRPC, BoringSSL, LevelDB, and nanopb).

This prototype targets Firestore Standard Edition on iOS 15+, macCatalyst 15+, macOS 11+, tvOS 15+, and visionOS 1+ via SwiftPM. Enterprise Pipelines and BSON/`Decimal128`, CocoaPods, XCFrameworks, and `watchOS` are not implemented.

## Using It in `firebase-ios-sdk`

Set `FIREBASE_SWIFT_FIRESTORE=1` when building from the root `firebase-ios-sdk` package (Swift 6.2.3+ / Xcode 26.2+) to substitute this implementation for `FirebaseFirestore`:

```bash
FIREBASE_SWIFT_FIRESTORE=1 swift build --target FirebaseFirestore
```

To open the root package in Xcode with the Swift implementation active:

```bash
FIREBASE_SWIFT_FIRESTORE=1 open Package.swift
```

`Package.swift` checks whether `FIREBASE_SWIFT_FIRESTORE` is set (any value, including `0`, enables it). Unset the variable to return to the default C++ SDK.

Existing Swift and Objective-C `FirebaseFirestore` imports work without API changes. Persistent caches are stored separately from the C++ SDK's LevelDB directory, so switching back does not affect existing local data.

## Running Tests

### Prerequisites

* **Standalone package (`Firestore/SwiftRewrite`):** Swift 6.0+.
* **Root `firebase-ios-sdk` package:** Swift 6.2.3+ (Xcode 26.2+).
* **Optional tools:** Java (for the local Firestore Emulator), `go` (for `HTTP2FaultServerTests`), and `swiftformat` / `clang-format` (for formatting checks in `AuditRegressionTests`). Tests that require a missing optional tool skip automatically.

### 1. Standalone Tests (Fastest Loop)

Running from `Firestore/SwiftRewrite` avoids building the rest of `firebase-ios-sdk`. Without any environment variables set, `swift test` runs all offline suites and skips emulator/remote tests:

```bash
cd Firestore/SwiftRewrite
swift test
```

Standalone test targets:

* `CoreOracleTests`: JSON spec runner, C++ differential oracle fixtures, wire codec/serializer diffs, Bloom filter goldens, SQLite query plan checks, and Go HTTP/2 fault server tests.
* `TransportHardeningTests`: HTTP/2, HPACK, TLS/ALPN, keepalive, proxy, and local SQLite persistence tests (includes optional emulator and live-production cases).
* `PublicAPIIntegrationTests`: End-to-end Swift public API tests (skipped unless `FIRESTORE_EMULATOR_HOST` or `TARGET_BACKEND` is set).
* `AuditRegressionTests`: Concurrency, SQLite locking, HTTP/2 edge-case, and Swift/Objective-C API parity regressions, plus isolated crash probes (`AuditCrashProbe`).

Filter to a single target, class, or test method with `--filter`:

```bash
cd Firestore/SwiftRewrite
swift test --filter CoreOracleTests
swift test --filter "TransportHardeningTests|CoreOracleTests"
swift test --filter CoreOracleTests.JSONSpecOracleTests
```

Run with sanitizers enabled (isolated scratch paths preserve `.build` caches):

```bash
cd Firestore/SwiftRewrite

# AddressSanitizer + UndefinedBehaviorSanitizer
UBSAN_OPTIONS='print_stacktrace=1:halt_on_error=1' \
  swift test --scratch-path .build-asan --sanitize=address --sanitize=undefined

# ThreadSanitizer
swift test --scratch-path .build-tsan --sanitize=thread
```

Build or test for iOS Simulator / tvOS Simulator using `xcodebuild` (run `xcrun simctl list devices available` to find an installed simulator name):

```bash
cd Firestore/SwiftRewrite

# Compile-check the library and tests for iOS or tvOS Simulator
xcodebuild build-for-testing -scheme FirebaseFirestoreSwift-Package \
  -destination 'generic/platform=iOS Simulator'

# Run the standalone test suite on an iOS Simulator
xcodebuild test -scheme FirebaseFirestoreSwift-Package \
  -destination 'platform=iOS Simulator,name=iPhone 17'
```

### 2. Local Firestore Emulator

Start the Firestore Emulator from the repository root before running emulator-backed tests (listens on `127.0.0.1:8080` by default):

```bash
# Background start / stop from the repository root
./scripts/run_firestore_emulator.sh start
# ... run tests ...
./scripts/run_firestore_emulator.sh stop

# Or run in the foreground in a separate terminal (optionally on a custom port)
./scripts/run_firestore_emulator.sh run --port=8088
```

With the emulator running, pass `FIRESTORE_EMULATOR_HOST` to include emulator tests in the standalone package:

```bash
cd Firestore/SwiftRewrite
FIRESTORE_EMULATOR_HOST=127.0.0.1:8080 swift test
```

### 3. Root `firebase-ios-sdk` Shipping Tests

Setting `FIREBASE_SWIFT_FIRESTORE=1` at the repository root wires six test targets against this implementation, including unmodified shipping Swift and Objective-C++ test suites:

* **Offline targets** (no emulator required; `InteropTests` and `ObjCModuleTests` run additional round-trip cases if `FIRESTORE_EMULATOR_HOST` is set):
  * `FirebaseSwiftFirestoreInteropTests`: `FirebaseCore` / `FIRApp`, Auth, App Check, and SwiftUI interop.
  * `FirebaseSwiftFirestoreObjCModuleTests`: Pure Objective-C `@import FirebaseFirestore;` checks.
  * `FirebaseSwiftFirestoreShippingAPITests`: Unmodified shipping Swift API unit tests.
  * `FirebaseSwiftFirestoreShippingCodableTests`: Unmodified shipping Swift Codable tests.
* **Emulator-backed shipping integration targets** (connect to `FIRESTORE_EMULATOR_HOST`, defaulting to `127.0.0.1:8080`):
  * `FirebaseSwiftFirestoreShippingIntegrationTests`: Unmodified shipping Standard Edition Swift integration suites.
  * `FirebaseSwiftFirestoreObjCIntegrationTests`: 27 unmodified shipping Objective-C++ API unit and integration files.

Run them from the repository root (note that `swift test` from the root builds all root package test targets on the first run; subsequent filtered runs are incremental):

```bash
# Offline unit, interop, Codable, and ObjC module suites
FIREBASE_SWIFT_FIRESTORE=1 swift test \
  --filter "FirebaseSwiftFirestoreInteropTests|FirebaseSwiftFirestoreObjCModuleTests|FirebaseSwiftFirestoreShippingAPITests|FirebaseSwiftFirestoreShippingCodableTests"

# Emulator-backed shipping Swift and Objective-C++ integration suites
FIRESTORE_EMULATOR_HOST=127.0.0.1:8080 FIREBASE_SWIFT_FIRESTORE=1 \
  swift test --filter FirebaseSwiftFirestoreShippingIntegrationTests
FIRESTORE_EMULATOR_HOST=127.0.0.1:8080 FIREBASE_SWIFT_FIRESTORE=1 \
  swift test --filter FirebaseSwiftFirestoreObjCIntegrationTests
```

To verify iOS Simulator builds through the root `firebase-ios-sdk` manifest (including `FirebaseCore` interop):

```bash
FIREBASE_SWIFT_FIRESTORE=1 xcodebuild build \
  -scheme FirebaseFirestore \
  -destination 'generic/platform=iOS Simulator'
```

### 4. Running Against Live or Remote Backends

Both `PublicAPIIntegrationTests` (standalone) and the root shipping integration suites (`FirebaseSwiftFirestoreShippingIntegrationTests`, `FirebaseSwiftFirestoreObjCIntegrationTests`) can run against a live Firestore backend instead of the emulator using these environment variables:

| Variable | Description |
| --- | --- |
| `TARGET_BACKEND` | `emulator` (default), `prod`, `nightly`, or `qa` |
| `PROJECT_ID` | Target GCP/Firebase project ID (defaults to `firestore-sdk-nightly` for `nightly`, `test-db` otherwise) |
| `DATABASE_ID` | Target database ID, defaulting to `(default)` (`TARGET_DATABASE_ID` also accepted and takes precedence) |
| `DATASTORE_HOST` | Optional endpoint override; defaults to `firestore.googleapis.com` (`prod`), `nam5-test-firestore.sandbox.googleapis.com` (`nightly`), or `staging-firestore.sandbox.googleapis.com` (`qa`) |
| `FIRESTORE_RUN_LIVE_PROD_TESTS` | Set to `1` to enable the direct TLS/HTTP2 smoke check against `firestore.googleapis.com:443` in `TransportHardeningTests` |
| `LIVE_PROD_ACCESS_TOKEN` | OAuth2 access token (for example `$(gcloud auth print-access-token)`) used by the live `UNAUTHENTICATED` recovery test in `TransportHardeningTests` |

Examples:

```bash
# Standalone public API suite against a production project/database
cd Firestore/SwiftRewrite
TARGET_BACKEND=prod PROJECT_ID=<your-project-id> DATABASE_ID='(default)' \
  swift test --filter PublicAPIIntegrationTests

# Live TLS and auth-invalidation recovery tests in TransportHardeningTests
cd Firestore/SwiftRewrite
FIRESTORE_RUN_LIVE_PROD_TESTS=1 TARGET_BACKEND=prod PROJECT_ID=<your-project-id> \
  LIVE_PROD_ACCESS_TOKEN="$(gcloud auth print-access-token)" \
  swift test --filter TransportHardeningTests

# Root shipping Swift integration tests against nightly
TARGET_BACKEND=nightly FIREBASE_SWIFT_FIRESTORE=1 \
  swift test --filter FirebaseSwiftFirestoreShippingIntegrationTests
```
