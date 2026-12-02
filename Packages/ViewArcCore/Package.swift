// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ViewArcCore",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "ViewArcCore", targets: ["ViewArcCore", "ViewArcVRCore", "ViewArcPlaybackCore"])],
    targets: [
        .target(name: "ViewArcCore"),
        .target(name: "ViewArcVRCore"),
        .target(name: "ViewArcPlaybackCore"),
        .testTarget(name: "ViewArcCoreTests", dependencies: ["ViewArcCore"]),
        .testTarget(name: "ViewArcVRCoreTests", dependencies: ["ViewArcVRCore"]),
        .testTarget(name: "ViewArcPlaybackCoreTests", dependencies: ["ViewArcPlaybackCore"]),
    ]
)
