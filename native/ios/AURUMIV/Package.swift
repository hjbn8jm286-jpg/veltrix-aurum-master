// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AURUMIV",
    platforms: [.iOS(.v16)],
    products: [
        .library(name: "AURUMIV", targets: ["AURUMIV"]),
    ],
    targets: [
        .target(name: "AURUMIV", path: "Sources/AURUMIV"),
    ]
)
