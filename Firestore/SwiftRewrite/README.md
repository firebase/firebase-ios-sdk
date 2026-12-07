# Cloud Firestore Native Swift Prototype

Experimental Swift 6 implementation of the Cloud Firestore Apple SDK built directly on Apple system frameworks (`Network`, `Security`, `libsqlite3`, and `zlib`) with no third-party C++ networking, storage, or protobuf dependencies.

This directory is an evaluation prototype covering Firestore Standard Edition. It lives alongside the shipping C++ implementation and can be opted into through the root `firebase-ios-sdk` SwiftPM manifest by setting `FIREBASE_SWIFT_FIRESTORE=1`.

## Platforms and Toolchains

* **Deployment targets:** iOS 15+, macCatalyst 15+, macOS 11+, tvOS 15+, and visionOS 1+ (`watchOS` is not supported).
* **Standalone package (`Firestore/SwiftRewrite/Package.swift`):** Swift 6.0+.
* **Root `firebase-ios-sdk` package (`FIREBASE_SWIFT_FIRESTORE=1`):** Swift 6.2.3+ (Xcode 26.2+).

## Module Layout

The package is split into five source targets separating networking, core sync/storage logic, Objective-C bridging, and the public API:

```text
FirebaseFirestore  (public Swift & @objc(FIR...) API, Codable, SwiftUI)
 ├── FirebaseFirestoreObjCShim      (public ObjC error enums, domains, blocks)
 ├── FirebaseFirestoreObjCInternal  (private NSException trampolines & guards)
 ├── FirestoreCore                  (sync engine, query engine, SQLite, codec)
 │    └── FirestoreTransport        (HTTP/2, HPACK, TLS 1.2+, gRPC framing)
 └── FirebaseCore / Auth / AppCheck (linked when built via root Package.swift)
```

### `Sources/FirestoreTransport`

Client-only HTTP/2, HPACK, and gRPC framing built over `Network.framework` (`NWConnection`) and `Security.framework`. Supports TLS 1.2+ with `h2` ALPN using Apple's system trust store, keepalive `PING`, `NWPathMonitor` reachability (`ConnectivityMonitor`), and app-lifecycle socket teardown.

### `Sources/FirestoreCore`

Core engine mirroring the cross-SDK Firestore layering (`Model/`, `Core/`, `Local/`, `Remote/`, `Index/`, `Bundle/`, and `Util/`). Includes `libsqlite3` local persistence, offline mutation queues and document overlays, local composite indexes, LRU garbage collection, bundle loading, Watch/Write streams with Bloom filters, full-jitter `ExponentialBackoff`, and a custom protobuf3 wire codec covering `Listen`, `Write`, `BatchGetDocuments`, `Commit`, `RunAggregationQuery`, and core-layer internal `ExecutePipeline` scaffolding (not exposed as public API).

### `Sources/FirebaseFirestoreObjCShim` and `Sources/FirebaseFirestoreObjCInternal`

Small Objective-C helper modules that preserve source and runtime compatibility for Objective-C and Objective-C++ callers. `FirebaseFirestoreObjCShim` declares public symbols Swift cannot emit cleanly (`FIRFirestoreErrorDomain`, `FIRFirestoreErrorCode`, `kFIRFirestoreCacheSizeUnlimited`, snapshot block typedefs, and `FIRLoadBundleObserverHandle`). `FirebaseFirestoreObjCInternal` provides internal `NSException` trampolines so unwinding Objective-C exceptions cannot bypass Swift cleanup, along with nil guards for Objective-C `FIRFirestoreSettings` setters.

### `Sources/FirebaseFirestore`

Backwards-compatible Swift and `@objc(FIR...)` public API surface, direct `FirestoreValue`-backed `Firestore.Encoder` and `Firestore.Decoder` (`@DocumentID`, `@ServerTimestamp`, `@ExplicitNull`), SwiftUI `@FirestoreQuery`, and conditional `FirebaseCore` / `FirebaseAuthInterop` / `FirebaseAppCheckInterop` integration (`#if canImport(FirebaseCore)`).

## Implementation Notes

* **SQLite persistence and locking:** `SQLitePersistence` runs in WAL mode with `PRAGMA locking_mode = NORMAL`, `PRAGMA busy_timeout = 5000`, `PRAGMA synchronous = NORMAL`, and `SQLITE_OPEN_FULLMUTEX`. Releasing POSIX file locks between transactions prevents iOS `0xdead10cc` terminations when an app shares its database container with extensions. Existing `NSFileProtectionComplete` attributes on iOS are preserved rather than downgraded.
* **Persistence directory isolation:** On-disk caches live at `.../firestore/<persistenceKey>/<projectID>/<databaseID>/sqlite_beta/main.sqlite3` under `Library/Application Support` (or `Library/Caches` on tvOS). Existing LevelDB `main/` directories are left untouched and are not migrated so switching back to the C++ SDK during evaluation remains safe.
* **HTTP/2 receive flow control:** `TransportBidiStream` and `TransportServerStream` deliver frames over push-based `AsyncStream` instances while replenishing connection-level and stream-level `WINDOW_UPDATE` credits every 32 KiB. Replenishing eagerly lets single gRPC messages exceed the 4 MiB initial stream window (up to the 17 MiB message cap) and avoids bidirectional flow-control deadlocks on Watch and Write streams while `FirestoreClient` is busy in SQLite.
* **System proxies:** `HTTP2Connection` reads system proxy settings via `CFNetworkCopySystemProxySettings` and configures `ProxyConfiguration` (HTTP CONNECT and SOCKS5) on `NWParameters.PrivacyContext` on iOS 17+, macCatalyst 17+, macOS 14+, tvOS 17+, and visionOS 1+. Loopback hosts and system exception lists are bypassed. Older OS versions and PAC scripts are not supported.
* **Standalone vs. `FirebaseCore` builds:** Root `firebase-ios-sdk` builds use `FirebaseCore.Timestamp` and register with `FIRApp`, Auth, and App Check. Standalone builds in this directory omit `FirebaseCore` and provide a local `Timestamp` type that clamps out-of-range or `NaN` dates instead of throwing an Objective-C exception. `Firestore.Encoder` and `Firestore.Decoder` define their own `@Sendable`-compatible strategy enums rather than typealiasing `FirebaseSharedSwift.FirebaseDataEncoder`.

## Building and Testing

### Standalone Package

Running `swift test` in `Firestore/SwiftRewrite` executes all offline unit, JSON spec, C++ differential oracle, transport fault-injection, and audit regression suites without needing an emulator:

```bash
cd Firestore/SwiftRewrite
swift build
swift test
```

To include emulator-backed tests (`PublicAPIIntegrationTests` and emulator cases in `TransportHardeningTests`), start the Firestore Emulator in a separate terminal (for example `./scripts/run_firestore_emulator.sh run` from the repository root) and pass `FIRESTORE_EMULATOR_HOST`:

```bash
cd Firestore/SwiftRewrite
FIRESTORE_EMULATOR_HOST=127.0.0.1:8080 swift test
```

Standalone test targets:

| Target | What it covers |
| --- | --- |
| `CoreOracleTests` | JSON spec tests, C++ differential oracle fixtures, protobuf wire diffs, Bloom filters, SQLite query plan checks, and HTTP/2 fault server tests |
| `TransportHardeningTests` | HTTP/2 framing, HPACK, TLS/ALPN, keepalive, proxy configuration, and SQLite persistence hardening |
| `PublicAPIIntegrationTests` | End-to-end Swift public API tests against the Firestore Emulator or a remote backend (`TARGET_BACKEND`) |
| `AuditRegressionTests` | Regression tests and crash probes (`AuditCrashProbe`) covering concurrency, SQLite locking, HTTP/2 edge cases, and API parity |

### Root `firebase-ios-sdk` Package

From the repository root, set `FIREBASE_SWIFT_FIRESTORE=1` to build and test this implementation in place of the C++ `FirebaseFirestore` target:

```bash
FIREBASE_SWIFT_FIRESTORE=1 swift build --target FirebaseFirestore
```

This wires six root-level test targets, including unmodified shipping Swift API, Codable, and integration suites plus 27 unmodified shipping Objective-C++ test files:

```bash
# Offline unit, interop, Codable, and ObjC module tests
FIREBASE_SWIFT_FIRESTORE=1 swift test --filter FirebaseSwiftFirestoreInteropTests
FIREBASE_SWIFT_FIRESTORE=1 swift test --filter FirebaseSwiftFirestoreObjCModuleTests
FIREBASE_SWIFT_FIRESTORE=1 swift test --filter FirebaseSwiftFirestoreShippingAPITests
FIREBASE_SWIFT_FIRESTORE=1 swift test --filter FirebaseSwiftFirestoreShippingCodableTests

# Emulator-backed shipping Swift and Objective-C++ integration suites
FIRESTORE_EMULATOR_HOST=127.0.0.1:8080 FIREBASE_SWIFT_FIRESTORE=1 \
  swift test --filter FirebaseSwiftFirestoreShippingIntegrationTests
FIRESTORE_EMULATOR_HOST=127.0.0.1:8080 FIREBASE_SWIFT_FIRESTORE=1 \
  swift test --filter FirebaseSwiftFirestoreObjCIntegrationTests
```

Integration targets accept `TARGET_BACKEND` (`emulator`, `prod`, `nightly`, or `qa`), `PROJECT_ID`, `DATABASE_ID` / `TARGET_DATABASE_ID`, and `DATASTORE_HOST` when testing against a remote backend.

## Current Limitations

* **Enterprise features:** Public Pipeline APIs (only core-layer internal `ExecutePipeline` scaffolding exists) and Enterprise BSON/`Decimal128` backend suites are not implemented.
* **Distribution:** Only SwiftPM is supported so far. CocoaPods podspecs, prebuilt XCFrameworks, and `watchOS` are not implemented.
* **Offline cache migration:** Devices adopting the SQLite backend start with a fresh local cache rather than migrating pending writes from LevelDB.
* **Networking and proxies:** System proxy support requires iOS 17+ / macOS 14+, does not evaluate PAC scripts, and still requires manual end-to-end verification against a real HTTP CONNECT proxy. The custom `NWConnection` HTTP/2 and TLS verification layer has not undergone a formal security review.
