// swift-tools-version: 6.0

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
        .linkedFramework("Network"),
        .linkedFramework("Security"),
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
      name: "FirebaseFirestoreObjCInternal",
      dependencies: [],
      publicHeadersPath: "include"
    ),
    .target(
      name: "FirebaseFirestore",
      dependencies: [
        "FirestoreCore",
        "FirestoreTransport",
        "FirebaseFirestoreObjCShim",
        "FirebaseFirestoreObjCInternal",
      ],
      resources: [
        .process("Resources/PrivacyInfo.xcprivacy"),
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
    .target(
      name: "SwiftRewriteExceptionCatcher",
      dependencies: [],
      path: "Tests/ShippingExceptionCatcher",
      publicHeadersPath: "include"
    ),
    .executableTarget(
      name: "AuditCrashProbe",
      dependencies: [
        "FirestoreTransport",
        "FirestoreCore",
        "FirebaseFirestore",
      ],
      path: "Tests/AuditCrashProbe",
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
    .testTarget(
      name: "AuditRegressionTests",
      dependencies: [
        "FirestoreTransport",
        "FirestoreCore",
        "FirebaseFirestore",
        "FirestoreTestSupport",
        "SwiftRewriteExceptionCatcher",
        "AuditCrashProbe",
      ],
      swiftSettings: [
        .swiftLanguageMode(.v6),
      ]
    ),
  ]
)
