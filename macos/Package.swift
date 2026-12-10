// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "Turnscope",
  platforms: [.macOS(.v26)],
  targets: [
    .executableTarget(
      name: "Turnscope",
      swiftSettings: [.defaultIsolation(MainActor.self), .enableUpcomingFeature("NonisolatedNonsendingByDefault"), .enableUpcomingFeature("InferIsolatedConformances")],
      linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    .testTarget(name: "TurnscopeTests", dependencies: ["Turnscope"]),
  ],
  swiftLanguageModes: [.v6]
)
