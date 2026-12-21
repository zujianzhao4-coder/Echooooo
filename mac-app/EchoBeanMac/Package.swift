// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "EchoBeanMac",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(
            name: "EchoBeanMac",
            targets: ["EchoBeanMac"]
        ),
        .library(
            name: "EchoUpdater",
            targets: ["EchoUpdater"]
        )
    ],
    dependencies: [
        .package(path: "../../ios/EchoBeanCore")
    ],
    targets: [
        .target(
            name: "EchoUpdater",
            path: "Sources/EchoUpdater"
        ),
        .executableTarget(
            name: "EchoBeanMac",
            dependencies: [
                .product(name: "EchoBeanCore", package: "EchoBeanCore"),
                "EchoUpdater"
            ],
            path: "Sources/EchoBeanMac",
            resources: [
                .copy("Resources/Assets")
            ]
        ),
        .testTarget(
            name: "EchoBeanMacTests",
            dependencies: ["EchoUpdater", "EchoBeanMac"],
            path: "Tests/EchoBeanMacTests"
        )
    ]
)
