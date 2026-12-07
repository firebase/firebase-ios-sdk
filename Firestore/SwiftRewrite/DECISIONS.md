# Firestore Native Swift Rewrite — Architectural Decisions for Team Review

This document records deliberate architectural trade-offs made during the native Swift 6 rewrite of the Cloud Firestore Apple SDK (`Firestore/SwiftRewrite`) so reviewers and future maintainers have the full context behind each choice.

---

## ADR-01: SQLite Locking Mode (`PRAGMA locking_mode = NORMAL`)

- **Status:** Approved (pending wider team review)
- **Files:** `Sources/FirestoreCore/Local/SQLitePersistence.swift`, `Tests/CoreOracleTests/SQLiteQueryPlanTests.swift`, `Tests/AuditRegressionTests/LocalAndSQLiteAuditTests.swift`

### Context

`SQLitePersistence` stores cached Firestore documents and pending offline writes in a SQLite database using Write-Ahead Logging (`journal_mode = WAL`). Early prototypes set `PRAGMA locking_mode = EXCLUSIVE`, which keeps a POSIX file lock on the SQLite files continuously until the database connection is closed.

On Apple platforms, holding an open POSIX file lock across app suspension inside a shared App Group container (for example, when an app shares its cache directory with widgets or app extensions) causes iOS to terminate the suspended process with crash code `0xdead10cc`.

### Decision

Use `PRAGMA locking_mode = NORMAL` so SQLite releases file locks at the end of every transaction, paired with:

- `PRAGMA busy_timeout = 5000` executed before `PRAGMA journal_mode = WAL` so brief concurrent openings wait instead of failing immediately with `SQLITE_BUSY`.
- `SQLITE_OPEN_FULLMUTEX` for thread-safe serialized access across handles.
- Preservation of existing `NSFileProtectionComplete` attributes on iOS rather than unconditionally downgrading them.

### Trade-Offs & Follow-Ups

- Releases file locks between transactions, preventing `0xdead10cc` terminations in shared containers and aligning with Apple's iOS SQLite guidance.
- Adds minor per-transaction lock acquisition overhead compared to `EXCLUSIVE`; verify write throughput against release benchmarks before GA if heavy local-write workloads regress.

---

## ADR-02: Corporate / Enterprise Proxy Support via iOS 17+ / macOS 14+ `ProxyConfiguration`

- **Status:** Approved (manual real-proxy verification required before GA)
- **Files:** `Sources/FirestoreTransport/HTTP2Connection.swift`

### Context

Unlike `URLSession`, Apple's lower-level `Network.framework` (`NWConnection`) does not automatically apply system HTTP proxies or evaluate Proxy Auto-Config (PAC) JavaScript scripts. Apple introduced `ProxyConfiguration(httpCONNECTProxy:)` and `ProxyConfiguration(socksv5Proxy:)` on `NWParameters.PrivacyContext` starting in **iOS 17 / macCatalyst 17 / macOS 14 / tvOS 17 / visionOS 1**, while this package's minimum deployment targets are **iOS 15 / macCatalyst 15 / macOS 11 / tvOS 15 / visionOS 1**.

### Decision

Read system proxy settings via `CFNetworkCopySystemProxySettings()` and resolve per-URL proxies via `CFNetworkCopyProxiesForURL(...)`, configuring `ProxyConfiguration(httpCONNECTProxy:)` or `ProxyConfiguration(socksv5Proxy:)` (including credentials when present) on iOS 17+ / macCatalyst 17+ / macOS 14+ / tvOS 17+ / visionOS 1+ while honoring loopback exclusions (`127.0.0.0/8`, `::1`, `localhost`, `*.local`), `ExcludeSimpleHostnames`, and `ExceptionsList`.

### Known Gaps & Follow-Ups

1. **Older OS versions (iOS 15–16, macOS 11–13, tvOS 15–16):** `ProxyConfiguration` is unavailable, so connections bypass configured HTTP CONNECT proxies on those OS versions.
2. **PAC scripts:** Dynamic PAC URLs (`FindProxyForURL`) are not evaluated.
3. **Pre-GA manual verification:** Automated tests verify that proxy discovery does not disrupt direct or loopback emulator connections, but end-to-end validation through a real corporate/MDM HTTP CONNECT proxy server is still required before shipping broadly.

---

## ADR-03: Fresh SQLite Cache on Adoption (No LevelDB-to-SQLite Migration)

- **Status:** Approved (pending wider team review)
- **Files:** `Sources/FirebaseFirestore/FirestoreFacade+Configuration.swift`

### Context

The shipping C++ Firestore Apple SDK persists its offline cache and pending mutation queue in LevelDB under `.../firestore/<persistenceKey>/<projectID>/<databaseID>/main/`. An earlier prototype included a pure-Swift LevelDB reader (`LevelDBMigrationCoordinator`) to copy unacknowledged offline writes into SQLite on upgrade.

Maintaining a custom binary LevelDB/SSTable/WAL/Snappy reader carries substantial code complexity and long-tail format edge cases (such as pre-2020 `Write.transform` protobuf records).

### Decision

Drop `LevelDBMigrationCoordinator` completely for now and start devices adopting the native Swift SQLite backend with a fresh local cache, consistent with prior Firestore cache resets across storage format changes.

During the opt-in/beta phase, SQLite persistence writes to `.../sqlite_beta/main.sqlite3`, leaving any legacy LevelDB `main/` directory untouched so users can safely roll back to the C++ SDK during testing.

### Trade-Offs & Follow-Ups

- Eliminates ~1,200 lines of custom binary LevelDB parsing code and avoids any risk of partial/corrupt migration bugs.
- Any unacknowledged offline mutations sitting in LevelDB on a device that switches from C++ to Swift will not be transferred.
- Before GA, decide whether first-open SQLite initialization should delete orphaned legacy LevelDB `main/` directories to reclaim device storage once rollback support is no longer needed.

---

## ADR-04: Root SwiftPM Manifest Hygiene & Test-Only `@_exported import XCTest` Cleanup

- **Status:** Approved with cleanup TODO
- **Files:** `Package.swift`, `Tests/ShippingIntegrationSupport/FSTIntegrationTestCase.swift`

### Context

Swift Package Manager rejects versioned packages whose `Package.swift` uses `.unsafeFlags(...)`. Eight existing shipping Swift integration test files under `Firestore/Swift/Tests/Integration/` call `XCTAssert*` without an explicit `import XCTest`, relying on CocoaPods/Xcode bridging headers. The prototype worked around this with `.unsafeFlags(["-import-objc-header", ...])` in `Package.swift`.

### Decision

Remove all `.unsafeFlags` from root `Package.swift` and temporarily add `@_exported import XCTest` inside the test-only harness file `Tests/ShippingIntegrationSupport/FSTIntegrationTestCase.swift` so all shipping Swift integration tests compile unmodified under SwiftPM.

### Follow-Up Cleanup TODO

Add explicit `import XCTest` statements to the 8 shipping test files under `Firestore/Swift/Tests/Integration/` in a dedicated cleanup PR, then remove `@_exported import XCTest` from `FSTIntegrationTestCase.swift`.

---

## ADR-05: Additional Parity & Hygiene Decisions

1. **Strict `namedQuery.readTime` in Firestore Bundles (`Sources/FirestoreCore/Bundle/Bundle.swift`):** `BundleReader.decodeNamedQuery` strictly requires a valid `readTime` timestamp (matching C++ `bundle_serializer.cc:345`) rather than silently defaulting an omitted `readTime` to epoch zero.
2. **Enterprise-Only `CodableIntegrationTests.testBlob` (`Firestore/Swift/Tests/Integration/CodableIntegrationTests.swift`):** Added `XCTSkipIf(FSTIntegrationTestCase.backendEdition() == .standard, ...)` with an inline explanatory note. Testing `Blob(bsonBinary: ..., subtype: 128)` encodes a reserved `{"__binary__": ...}` sentinel map field that only Firestore Enterprise accepts; Standard edition rejects reserved `__*__` fields with `INVALID_ARGUMENT`, matching `testDecimal128`, `testBsonObjectId`, and `testBsonTimestamp` in the same suite.
3. **Formatting Gate (`Tests/AuditRegressionTests/ComplianceContractsAndAPIProbeTests.swift`):** `testP3_01_SwiftFormatLintPasses` verifies `swiftformat --lint` locally (skipping gracefully if `swiftformat` is not installed). Once merged to `main`, remove it from `XCTest` and rely on the repository's existing CI style job (`scripts/style.sh`).
4. **Standalone `!canImport(FirebaseCore)` `Timestamp(date:)` Clamping (`Sources/FirebaseFirestore/FirestoreValueTypes.swift`):** Shipping builds (`canImport(FirebaseCore)`) use `FirebaseCore.Timestamp` directly, which raises an Objective-C `Invalid timestamp` exception on out-of-range or `NaN` dates. Standalone SwiftPM builds without `FirebaseCore` clamp non-finite and out-of-range `Timestamp(date:)` inputs to Firestore's valid `[0001-01-01, 9999-12-31]` range so `Int64(Double)` conversions cannot trap the process.
5. **Codable Strategy Enum Type Identity (`Sources/FirebaseFirestore/FirestoreEncoder.swift`, `Sources/FirebaseFirestore/FirestoreDecoder.swift`):** `Firestore.Encoder` and `Firestore.Decoder` define self-contained strategy enums (`DateEncodingStrategy`, `KeyEncodingStrategy`, `DataEncodingStrategy`, and decoding counterparts) rather than typealiasing `FirebaseSharedSwift.FirebaseDataEncoder` / `FirebaseDataDecoder`. Under Swift 6 strict concurrency, `KeyEncodingStrategy.custom` and `KeyDecodingStrategy.custom` require `@Sendable` closures; callers sharing strategy helper functions across `FirebaseDataEncoder` and `Firestore.Encoder` should construct the Firestore-scoped enum values directly.

---

## ADR-06: Push-Based `AsyncStream` and Eager HTTP/2 `WINDOW_UPDATE` Replenishment (`P2-08`)

- **Status:** Approved trade-off
- **Files:** `Sources/FirestoreTransport/HTTP2Connection+FrameHandling.swift`, `Sources/FirestoreTransport/HTTP2Connection+Streams.swift`

### Context

`TransportBidiStream` and `TransportServerStream` expose `AsyncStream<TransportEvent>` created via `AsyncStream.makeStream()`. When `HTTP2Connection` receives HTTP/2 `DATA` frames, it replenishes both connection-level and stream-level flow-control windows via `WINDOW_UPDATE` once consumed bytes cross a 32 KiB threshold, rather than withholding stream-level `WINDOW_UPDATE` credits until the consumer reads from `AsyncStream` (strict consumer-driven receive backpressure).

### Decision

Retain push-based `AsyncStream.makeStream()` with eager connection- and stream-level `WINDOW_UPDATE` replenishment instead of coupling HTTP/2 stream receive credits to `AsyncStream` consumption.

### Trade-Offs & Rationale

1. **Single gRPC message exceeds initial stream window (`17 MiB > 4 MiB`):** `HTTP2TransportConfiguration.defaultMaxMessageBytes` is 17 MiB, while `SETTINGS_INITIAL_WINDOW_SIZE` is 4 MiB. Withholding stream-level `WINDOW_UPDATE` until the consumer receives a decoded `.message` would deadlock any gRPC message larger than 4 MiB unless partial-message bytes are still replenished eagerly or the initial receive window is expanded above 17 MiB.
2. **Bidirectional stream deadlock risk:** On full-duplex Watch and Write streams (or test endpoints that echo bidirectionally), withholding stream `WINDOW_UPDATE` while `FirestoreClient`'s serial actor is occupied inside SQLite persistence or write-pipeline work risks a bidirectional HTTP/2 flow-control deadlock if the peer stops reading client frames until its response bytes drain.
3. **Stream lifecycle and concurrency invariants:** Push-based `AsyncStream.makeStream()` decouples closed streams from `HTTP2Connection.streams` immediately (freeing `SETTINGS_MAX_CONCURRENT_STREAMS` slots and allowing GOAWAY or exhausted-stream-ID shutdown before the consumer finishes draining buffered events) while preserving `onTermination(.cancelled)` when a consumer exits `for await` early. Pull-based `AsyncStream(unfolding:)` would lose early-break cancellation hooks and add per-message actor hops across high-throughput bursts.
4. **Bounded memory in practice:** Inbound payloads remain bounded by `maxInboundMessageBytes` (17 MiB), `maxHeaderListBytes` (1 MiB), `WriteStream.maxPendingWrites` (10), and dedicated continuous reader tasks on `FirestoreClient`. If future non-Firestore consumers need unbounded streaming with slow readers, add an explicit opt-in pull-credit stream API rather than changing Watch/Write defaults.
