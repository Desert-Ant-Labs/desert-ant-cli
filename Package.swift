// swift-tools-version: 6.2
import Foundation
import PackageDescription

// Move this pin and CORE_REF together.
// Set DAL_CORE_PATH=/path/to/local/core to build against a local SDK checkout without editing this file.
let localCorePath: String? = {
    guard let p = ProcessInfo.processInfo.environment["DAL_CORE_PATH"], !p.isEmpty else { return nil }
    return p
}()
let core = localCorePath.map {
    URL(fileURLWithPath: $0, relativeTo: URL(fileURLWithPath: Context.packageDirectory))
        .standardizedFileURL.lastPathComponent
} ?? "desert-ant-core"
let coreDependency: Package.Dependency = localCorePath.map { .package(path: $0) }
    ?? .package(url: "https://github.com/desert-ant-labs/desert-ant-core.git", exact: "7.1.1")

// Ant Stride runs the tools in chat and comes as a precompiled static library, pinned in stride.lock.json.
// Tools/package downloads it and sets ANTSTRIDE_LIB to its path. Without it the CLI builds and works on its own.
let strideLibrary = Context.environment["ANTSTRIDE_LIB"] ?? ""

let package = Package(
    name: "desert-ant-cli",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "desertant", targets: ["DesertAntCLI"]),
        .library(name: "DesertAntDocuments", targets: ["DesertAntDocuments"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.1.0"),
        coreDependency,
    ],
    targets: [
        // Standalone, zero-CLI document & extension library shared by DesertAntCLI, da serve,
        // background flows/cron jobs, and native macOS/iOS apps.
        .target(
            name: "DesertAntDocuments",
            dependencies: []
        ),
        .executableTarget(
            name: "DesertAntCLI",
            dependencies: [
                .target(name: "DesertAntDocuments"),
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
            ] + (strideLibrary.isEmpty ? [] : [.target(name: "CAntStride")]),
            swiftSettings: [.define("TITLE")] + (strideLibrary.isEmpty ? [] : [.define("ANTSTRIDE")])
        ),
        // The C header of Ant Stride, and the library behind it.
        .target(
            name: "CAntStride",
            linkerSettings: strideLibrary.isEmpty ? [] : [.unsafeFlags([strideLibrary])]
        ),
        // Two glibc 2.38 symbols the Ant Kernels libraries ask for; see glibc_compat.c.
        .target(name: "CGlibcCompat"),
        .testTarget(
            name: "DesertAntCLITests",
            dependencies: ["DesertAntCLI"]
        ),
        .testTarget(
            name: "DesertAntDocumentsTests",
            dependencies: ["DesertAntDocuments"]
        ),
    ]
)
