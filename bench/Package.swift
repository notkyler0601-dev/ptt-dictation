// swift-tools-version: 6.0
// Offline model benchmark for the dictation pipeline. Not part of the app:
// it runs candidate speech models over recorded audio so a model swap is
// decided on measured speed + accuracy on this Mac, not on leaderboards.
import PackageDescription

let package = Package(
    name: "bench",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.6"),
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", exact: "1.0.0"),
    ],
    targets: [
        .executableTarget(
            name: "asrbench",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "WhisperKit", package: "WhisperKit"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
