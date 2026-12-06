// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "FirebaseFirestoreSwift",
  platforms: [
    .iOS(.v15),
    .macCatalyst(.v15),
    .macOS(.v11),
    .tvOS(.v15),
    .visionOS(.v1),
  ],
  products: [
    .library(name: "FirestoreTransport", targets: ["FirestoreTransport"]),
    .library(name: "FirestoreCore", targets: ["FirestoreCore"]),
    .library(name: "FirebaseFirestore", targets: ["FirebaseFirestore"]),
  ],
  dependencies: [],
  targets: [
    .target(
      name: "FirestoreTransport",
      dependencies: [],
      swiftSettings: [
        .swiftLanguageMode(.v6),
      ],
      linkerSettings: [
        .linkedLibrary("z"),
      ]
    ),
    .target(
      name: "FirestoreCore",
      dependencies: [
        "FirestoreTransport",
      ],
      swiftSettings: [
        .swiftLanguageMode(.v6),
      ],
      linkerSettings: [
        .linkedLibrary("sqlite3"),
      ]
    ),
    .target(
      name: "FirebaseFirestoreObjCShim",
      dependencies: [],
      publicHeadersPath: "include"
    ),
    .target(
      name: "FirebaseFirestore",
      dependencies: [
        "FirestoreCore",
        "FirestoreTransport",
        "FirebaseFirestoreObjCShim",
      ],
      resources: [
        .copy("Resources/PrivacyInfo.xcprivacy"),
      ],
      swiftSettings: [
        .swiftLanguageMode(.v6),
      ]
    ),
    .target(
      name: "FirestoreTestSupport",
      dependencies: [
        "FirestoreTransport",
      ],
      path: "Tests/FirestoreTestSupport",
      swiftSettings: [
        .swiftLanguageMode(.v6),
      ]
    ),
    .testTarget(
      name: "PublicAPIIntegrationTests",
      dependencies: [
        "FirebaseFirestore",
      ],
      swiftSettings: [
        .swiftLanguageMode(.v6),
      ]
    ),
    .testTarget(
      name: "TransportHardeningTests",
      dependencies: [
        "FirestoreCore",
        "FirestoreTransport",
        "FirestoreTestSupport",
        "FirebaseFirestore",
      ],
      swiftSettings: [
        .swiftLanguageMode(.v6),
      ]
    ),
    .testTarget(
      name: "CoreOracleTests",
      dependencies: [
        "FirestoreCore",
        "FirestoreTransport",
        "FirestoreTestSupport",
        "FirebaseFirestore",
      ],
      exclude: [
        "Fixtures",
      ],
      swiftSettings: [
        .swiftLanguageMode(.v6),
      ]
    ),
  ]
)
