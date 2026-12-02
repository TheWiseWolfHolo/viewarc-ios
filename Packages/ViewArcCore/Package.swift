// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ViewArcCore",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "ViewArcCore", targets: ["ViewArcCore"])],
    targets: [
        .target(name: "ViewArcCore"),
        .testTarget(name: "ViewArcCoreTests", dependencies: ["ViewArcCore"]),
    ]
)
