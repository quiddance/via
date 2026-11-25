// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Via",
    platforms: [.macOS(.v14)],
    products: [.library(name: "ViaCore", targets: ["ViaCore"])],
    targets: [
        .target(name: "ViaCore"),
        .testTarget(name: "ViaCoreTests", dependencies: ["ViaCore"])
    ]
)
