// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "swift-aec3",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "AEC3", targets: ["AEC3"])],
    targets: [
        .target(name: "AEC3"),
        .target(name: "TestSignals"),
        // Compares this package with the Rust version, sample by sample, and measures speed.
        .executableTarget(name: "aec3-check", dependencies: ["AEC3", "TestSignals"]),
        .testTarget(name: "AEC3Tests", dependencies: ["AEC3", "TestSignals"], resources: [.copy("Fixtures")]),
    ]
)
