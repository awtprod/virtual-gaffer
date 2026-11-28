// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "GafferKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "GafferKit", targets: ["GafferKit"]),
    ],
    targets: [
        .target(name: "GafferKit"),
        // Listens for an RTMP publisher, decodes it and writes evidence frames + stats (ingest proof on a Mac).
        .executableTarget(name: "gaffer-rtmp-probe", dependencies: ["GafferKit"]),
        .testTarget(
            name: "GafferKitTests",
            dependencies: ["GafferKit"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
