// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "EchoBeanCore",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
        .watchOS(.v10)
    ],
    products: [
        .library(
            name: "EchoBeanCore",
            targets: ["EchoBeanCore"]
        )
    ],
    targets: [
        .target(
            name: "EchoBeanCore",
            path: "Sources/EchoBeanCore"
        ),
        .testTarget(
            name: "EchoBeanCoreTests",
            dependencies: ["EchoBeanCore"],
            path: "Tests/EchoBeanCoreTests"
        )
    ]
)
