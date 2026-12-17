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
        )
    ],
    dependencies: [
        .package(path: "../../ios/EchoBeanCore")
    ],
    targets: [
        .executableTarget(
            name: "EchoBeanMac",
            dependencies: [
                .product(name: "EchoBeanCore", package: "EchoBeanCore")
            ],
            path: "Sources/EchoBeanMac"
        )
    ]
)
