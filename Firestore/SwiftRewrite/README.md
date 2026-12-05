# Cloud Firestore Native Swift Rewrite

Zero-dependency native Swift 6 implementation of the Cloud Firestore Apple SDK targeting iOS 15+, macCatalyst 15+, macOS 11+, tvOS 15+, watchOS 8+, and visionOS 1+.

## Architecture

- **`Sources/FirestoreTransport`**: Minimal client-only HTTP/2 + HPACK + TLS 1.3 ALPN (`h2`) + gRPC framing directly over Apple's `Network.framework` (`NWConnection`), keepalive `PING`, `NWPathMonitor` reachability (`ConnectivityMonitor`), and app-lifecycle socket hygiene. Zero external networking dependencies.
- **`Sources/FirestoreCore`**: Cross-SDK mirrored core engine (`Model/`, `Core/`, `Local/`, `Remote/`, `Index/`, `Bundle/`, `Util/`) with:
  - Native `libsqlite3` relational persistence (WAL mode, composite indexes, LRU GC, `BundleCache`, and pure-Swift `LevelDBMigrationCoordinator` for unacknowledged mutation recovery).
  - Zero-dependency raw-UTF-8 protobuf3 wire codec (`ProtobufWireCodec`) covering Watch, Write, BatchGet, Commit, RunAggregationQuery, and Enterprise ExecutePipeline RPCs without `apple/swift-protobuf`.
  - Strict `WriteStream` handshake-token gating and deterministic full-jitter `ExponentialBackoff`.
- **`Sources/FirebaseFirestore`**: Option A backwards-compatible Swift + `@objc(FIR...)` public API surface with direct `FirestoreValue`-backed `Firestore.Encoder` / `Firestore.Decoder` (`@DocumentID`, `@ServerTimestamp`, `@ExplicitNull`) and conditional `FirebaseCore` / `FirebaseAuthInterop` / `FirebaseAppCheckInterop` integration.

## Building & Testing

### Standalone SwiftPM Package (Swift 6.0+)

```bash
cd Firestore/SwiftRewrite
swift build
FIRESTORE_EMULATOR_HOST=127.0.0.1:8088 swift test
```

### Opt-In via Root `firebase-ios-sdk` Package (Swift 6.2+)

```bash
FIREBASE_SWIFT_FIRESTORE=1 swift build
```
