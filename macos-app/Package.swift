// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "IncrementalReader",
    platforms: [
        .macOS("13.3")
    ],
    products: [
        .executable(name: "IncrementalReader", targets: ["IncrementalReader"])
    ],
    targets: [
        .target(
            name: "CIrCore",
            path: "Sources/CIrCore",
            publicHeadersPath: "."
        ),
        .executableTarget(
            name: "IncrementalReader",
            dependencies: ["CIrCore"],
            path: "Sources/IncrementalReader",
            linkerSettings: [
                .unsafeFlags([
                    "-L../ir_core/target/aarch64-apple-darwin/release",
                    "-L../ir_core/target/release",
                    "-lir_core"
                ]),
                .linkedFramework("Accelerate"),
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit"),
                .linkedLibrary("z")
            ]
        )
    ]
)
