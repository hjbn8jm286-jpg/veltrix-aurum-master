// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AURUMIV",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "AURUMIV", targets: ["AURUMIV"]),
    ],
    targets: [
        .executableTarget(
            name: "AURUMIV",
            path: "Sources/AURUMIV"
        ),
    ]
)
