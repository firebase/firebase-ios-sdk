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

Existing Swift and Objective-C `FirebaseFirestore` imports work without API changes. Persistent caches are stored separately from the C++ SDK's LevelDB directory, so switching back does not affect existing local data.

## Building and Testing

### Standalone Package (Swift 6.0+)

```bash
cd Firestore/SwiftRewrite
swift build
swift test
```

To also run emulator-backed tests, start the Firestore Emulator from the repository root (`./scripts/run_firestore_emulator.sh run`) and pass `FIRESTORE_EMULATOR_HOST`:

```bash
cd Firestore/SwiftRewrite
FIRESTORE_EMULATOR_HOST=127.0.0.1:8080 swift test
```

### Root `firebase-ios-sdk` Shipping Tests (Swift 6.2.3+)

```bash
# Offline Swift and Objective-C test suites
FIREBASE_SWIFT_FIRESTORE=1 swift test --filter FirebaseSwiftFirestoreShippingAPITests
FIREBASE_SWIFT_FIRESTORE=1 swift test --filter FirebaseSwiftFirestoreShippingCodableTests

# Emulator-backed shipping Swift and Objective-C++ integration suites
FIRESTORE_EMULATOR_HOST=127.0.0.1:8080 FIREBASE_SWIFT_FIRESTORE=1 \
  swift test --filter FirebaseSwiftFirestoreShippingIntegrationTests
FIRESTORE_EMULATOR_HOST=127.0.0.1:8080 FIREBASE_SWIFT_FIRESTORE=1 \
  swift test --filter FirebaseSwiftFirestoreObjCIntegrationTests
```

Integration suites also accept `TARGET_BACKEND` (`emulator`, `prod`, `nightly`, `qa`), `PROJECT_ID`, `DATABASE_ID`, and `DATASTORE_HOST` to run against a remote backend.
