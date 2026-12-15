// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PondCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "PondCore", targets: ["PondCore"]),
    ],
    targets: [
        .target(
            name: "PondCore",
            path: "Sources/PondCore"
        ),
        .testTarget(
            name: "PondCoreTests",
            dependencies: ["PondCore"],
            path: "Tests/PondCoreTests"
        ),
    ]
)
