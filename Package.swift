// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "HomelabBar",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "HomelabBar"),
        .testTarget(name: "HomelabBarTests", dependencies: ["HomelabBar"]),
    ]
)
