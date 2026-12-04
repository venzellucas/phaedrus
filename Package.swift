// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Phaedrus",
    platforms: [.macOS(.v26)],
    dependencies: [
        // FluidVoice's fork of FluidAudio (Apache 2.0): runs Parakeet models on the
        // Neural Engine, including Fluid Speech Pro's four-piece encoder.
        .package(url: "https://github.com/altic-dev/FluidAudio.git", revision: "67146142b7bdd011b456125eb571fd7b567a038b"),
    ],
    targets: [
        .executableTarget(
            name: "Phaedrus",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            path: "Sources",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
