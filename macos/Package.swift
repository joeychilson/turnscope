// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "Turnscope",
  platforms: [.macOS(.v26)],
  dependencies: [
    .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.11.0"),
  ],
  targets: [
    .executableTarget(
      name: "Turnscope",
      dependencies: [
        .product(name: "Sparkle", package: "Sparkle"),
      ],
      swiftSettings: [.defaultIsolation(MainActor.self), .enableUpcomingFeature("NonisolatedNonsendingByDefault"), .enableUpcomingFeature("InferIsolatedConformances")],
      linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    // Debug-only: `swift test -c release` executes Turnscope's `main.swift` instead of the test suite.
    .testTarget(name: "TurnscopeTests", dependencies: ["Turnscope"]),
  ],
  swiftLanguageModes: [.v6]
)
