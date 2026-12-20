// swift-tools-version: 6.2
import Foundation
import PackageDescription

// Move this pin and CORE_REF together.
let core = "desert-ant-core"

let package = Package(
    name: "desert-ant-cli",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "desertant", targets: ["DesertAntCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.1.0"),
        .package(url: "https://github.com/desert-ant-labs/desert-ant-core.git", exact: "7.0.3"),
    ],
    targets: [
        .executableTarget(
            name: "DesertAntCLI",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Yams", package: "Yams"),
                .product(name: "Emo", package: core),
                .product(name: "Redact", package: core),
                .product(name: "Gist", package: core),
                .product(name: "Clear", package: core),
                .product(name: "Ear", package: core),
                .product(name: "Tongue", package: core),
                .product(name: "Toxic", package: core),
                .product(name: "AudioIO", package: core),
                .product(name: "Clips", package: core),
                .product(name: "Transcript", package: core),
                .product(name: "Voz", package: core, condition: .when(platforms: [.macOS, .linux, .windows])),
                .product(name: "Uhm", package: core),
                .product(name: "Groove", package: core),
                .product(name: "Align", package: core),
                .product(name: "Moderator", package: core),
                .product(name: "Eye", package: core),
                .product(name: "Face", package: core),
                .product(name: "Who", package: core),
                .product(name: "Title", package: core, condition: .when(platforms: [.macOS, .linux, .windows])),
                .product(name: "LLM", package: core),
                .product(name: "ModelStore", package: core),
                .product(name: "Usage", package: core),
                .target(name: "CGlibcCompat", condition: .when(platforms: [.linux])),
            ],
            swiftSettings: [.define("TITLE")]
        ),
        // Two glibc 2.38 symbols the Ant Kernels libraries ask for; see glibc_compat.c.
        .target(name: "CGlibcCompat"),
        .testTarget(
            name: "DesertAntCLITests",
            dependencies: ["DesertAntCLI"]
        ),
    ]
)
