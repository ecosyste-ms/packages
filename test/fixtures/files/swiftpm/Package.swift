// swift-tools-version: 5.8
import PackageDescription

let package = Package(
    name: "Compute",
    dependencies: [
        .package(url: "https://github.com/krzyzanowskim/CryptoSwift.git", from: "1.6.0"),
        .package(url: "https://github.com/apple/swift-docc-plugin", exact: "1.0.0")
    ]
)
