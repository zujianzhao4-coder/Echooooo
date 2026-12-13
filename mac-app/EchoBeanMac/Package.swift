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
    targets: [
        .executableTarget(
            name: "EchoBeanMac",
            path: "Sources/EchoBeanMac"
        )
    ]
)
