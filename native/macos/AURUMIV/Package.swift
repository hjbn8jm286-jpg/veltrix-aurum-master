// swift-tools-version: 5.9
import Foundation
import PackageDescription

// A standalone Mac checkout can use the same Rust implementation built for
// the host. Prefer the multi-platform framework whenever it is installed.
let native = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
let useFramework = FileManager.default.fileExists(atPath:
    native.appendingPathComponent("xcframework/AurumCoreFFI.xcframework/Info.plist").path)
let core = native.appendingPathComponent("aurum-core")
let hostHeaders: [SwiftSetting] = useFramework ? [] : [
    .unsafeFlags(["-I", core.appendingPathComponent("include").path])
]
let frameworkTargets: [Target] = useFramework ? [
    .binaryTarget(name: "AurumCoreFFI", path: "../../xcframework/AurumCoreFFI.xcframework")
] : []

let package = Package(
    name: "AURUMIV",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "AURUMCore", targets: ["AURUMCore"]),
        .executable(name: "AURUMIV", targets: ["AURUMIV"]),
    ],
    targets: frameworkTargets + [
        .target(
            name: "AURUMCore",
            dependencies: useFramework ? ["AurumCoreFFI"] : [],
            path: "Sources/AURUMCore",
            swiftSettings: hostHeaders,
            linkerSettings: useFramework ? [] : [
                .unsafeFlags([core.appendingPathComponent("target/release/libaurum_core.a").path])
            ]
        ),
        .executableTarget(
            name: "AURUMIV",
            dependencies: ["AURUMCore"],
            path: "Sources/AURUMIV",
            swiftSettings: hostHeaders
        ),
        .testTarget(
            name: "AURUMIVTests",
            dependencies: ["AURUMCore"],
            path: "Tests/AURUMIVTests",
            swiftSettings: hostHeaders
        ),
    ]
)
