// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "RawttyPushCrypto",
    platforms: [
        .iOS(.v15),
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "RawttyPushCrypto",
            targets: ["RawttyPushCrypto"]
        ),
    ],
    targets: [
        .target(
            name: "RawttyPushCrypto",
            dependencies: []
        ),
        .testTarget(
            name: "RawttyPushCryptoTests",
            dependencies: ["RawttyPushCrypto"]
        ),
    ]
)
