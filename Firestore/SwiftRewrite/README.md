# Cloud Firestore Native Swift Prototype

Experimental Swift 6 implementation of the Cloud Firestore Apple SDK built on Apple system frameworks (`Network`, `Security`, `libsqlite3`, `Compression`, and `zlib`) with no third-party C++ networking, storage, or protobuf dependencies.

Covers Firestore Standard Edition on iOS 15+, macCatalyst 15+, macOS 11+, tvOS 15+, and visionOS 1+ (`watchOS` is not supported). Standalone builds require Swift 6.0+; root `firebase-ios-sdk` builds require Swift 6.2.3+ (Xcode 26.2+).

## Modules

* [`Sources/FirestoreTransport`](Sources/FirestoreTransport): Client-only HTTP/2, HPACK, TLS 1.2+ (`h2` ALPN, offline `SecTrust` validation), and gRPC framing over `NWConnection` and `Security.framework`.
* [`Sources/FirestoreCore`](Sources/FirestoreCore): Core engine mirroring the cross-SDK layout (`Model/`, `Core/`, `Local/`, `Remote/`, `Index/`, `Bundle/`, `Util/`), with `libsqlite3` WAL persistence (`PRAGMA locking_mode = NORMAL`), LZ4 blob compression, and a custom protobuf3 codec (includes core-layer internal `ExecutePipeline` scaffolding, not exposed as public API).
* [`Sources/FirebaseFirestore`](Sources/FirebaseFirestore): Backwards-compatible Swift and `@objc(FIR...)` public API, `Firestore.Encoder`/`Decoder`, `@FirestoreQuery`, and conditional `FirebaseCore`/`Auth`/`AppCheck` interop.
* [`Sources/FirebaseFirestoreObjCShim`](Sources/FirebaseFirestoreObjCShim) & [`Sources/FirebaseFirestoreObjCInternal`](Sources/FirebaseFirestoreObjCInternal): Public Objective-C error/constant declarations and internal `NSException` trampolines.

## Build and Test

Standalone package (runs offline unit, JSON spec, differential oracle, transport, and regression suites; `HTTP2FaultServerTests` skips if `go` is not installed):

```bash
cd Firestore/SwiftRewrite
swift build
swift test

# With the Firestore Emulator running (e.g. ./scripts/run_firestore_emulator.sh run):
FIRESTORE_EMULATOR_HOST=127.0.0.1:8080 swift test
```

Opt-in via root `firebase-ios-sdk` `Package.swift` (substitutes this implementation for `FirebaseFirestore` and wires the shipping Swift and Objective-C++ test suites):

```bash
FIREBASE_SWIFT_FIRESTORE=1 swift build --target FirebaseFirestore

# Example shipping suite against the Firestore Emulator:
FIRESTORE_EMULATOR_HOST=127.0.0.1:8080 FIREBASE_SWIFT_FIRESTORE=1 \
  swift test --filter FirebaseSwiftFirestoreShippingIntegrationTests
```

Integration suites also accept `TARGET_BACKEND` (`emulator`, `prod`, `nightly`, `qa`), `PROJECT_ID`, `DATABASE_ID`, and `DATASTORE_HOST`.

## Known Limitations

* Standard Edition and SwiftPM only: public Pipeline APIs, Enterprise BSON/`Decimal128`, CocoaPods, XCFrameworks, and `watchOS` are not implemented.
* Persistence writes to a separate `.../sqlite_beta/main.sqlite3` database rather than migrating legacy LevelDB caches, leaving existing `main/` directories untouched for rollback.
* System HTTP CONNECT and SOCKS5 proxy support uses `ProxyConfiguration` on iOS 17+ / macOS 14+ without PAC script evaluation, and still needs real-proxy validation.
* The custom `NWConnection` HTTP/2 and `SecTrust` layer has not undergone a formal security review.
