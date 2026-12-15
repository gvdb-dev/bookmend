// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BookMend",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "BookMend", targets: ["BookMend"]),
        .executable(name: "bookmend", targets: ["BookMendCLI"]),
        .library(name: "BookMendFixtures", targets: ["BookMendFixtures"]),
    ],
    dependencies: [],
    targets: [
        .target(name: "BookMend"),
        .executableTarget(name: "BookMendCLI", dependencies: ["BookMend"]),
        .target(name: "BookMendFixtures", dependencies: ["BookMend"]),
        .testTarget(name: "BookMendTests", dependencies: ["BookMend", "BookMendFixtures", "BookMendCLI"]),
    ]
)
