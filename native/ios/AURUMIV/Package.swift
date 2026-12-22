// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AURUMIV",
    platforms: [.iOS(.v16)],
    products: [
        .library(name: "AURUMIV", targets: ["AURUMIV"]),
    ],
    targets: [
        .binaryTarget(name: "LiveKitWebRTC", path: "../../xcframework/LiveKitWebRTC.xcframework"),
        .binaryTarget(
            name: "AurumCoreFFI",
            path: "../../xcframework/AurumCoreFFI.xcframework"
        ),
        .target(
            name: "AURUMIV",
            dependencies: ["AurumCoreFFI","LiveKitWebRTC"],
            path: "Sources/AURUMIV"
        ),
        .testTarget(
            name: "AURUMIVTests",
            dependencies: ["AURUMIV"],
            path: "Tests/AURUMIVTests"
        ),
    ]
)
