// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Sayzen",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Sayzen", targets: ["Sayzen"])
    ],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", exact: "1.1.1"),
        // Parakeet TDT, Sayzen's English speech model, on Core ML. Speech recognition only: no text normalization
        // engine, speech synthesis or diarization (tools 6.2 for the trait opt-out).
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.0", traits: []),
        // Updates: Sparkle checks the feed in edgetr/Sayzen's releases and verifies each update's EdDSA signature.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.0")
    ],
    targets: [
        .executableTarget(
            name: "Sayzen",
            dependencies: [.product(name: "WhisperKit", package: "argmax-oss-swift"), .product(name: "FluidAudio", package: "FluidAudio"),
                           .product(name: "Sparkle", package: "Sparkle")],
            // Sparkle.framework ships inside the app, in Contents/Frameworks.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(name: "SayzenTests", dependencies: ["Sayzen"])
    ],
    // The tools version is 6.2 only for package traits; the code is still compiled in the Swift 5 language mode.
    swiftLanguageModes: [.v5]
)
