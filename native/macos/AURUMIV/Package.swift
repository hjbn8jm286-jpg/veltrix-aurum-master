// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AURUMIV",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "AURUMCore", targets: ["AURUMCore"]),
        .executable(name: "AURUMIV", targets: ["AURUMIV"]),
    ],
    targets: [
        .binaryTarget(
            name: "AurumCoreFFI",
            path: "../../xcframework/AurumCoreFFI.xcframework"
        ),
        .target(
            name: "AURUMCore",
            dependencies: ["AurumCoreFFI"],
            path: "Sources/AURUMCore"
        ),
        .executableTarget(
            name: "AURUMIV",
            dependencies: ["AURUMCore"],
            path: "Sources/AURUMIV"
        ),
        .testTarget(
            name: "AURUMIVTests",
            dependencies: ["AURUMCore"],
            path: "Tests/AURUMIVTests"
        ),
    ]
)
