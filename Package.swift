// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ClusterVNC",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "ClusterVNC", targets: ["TightVNCViewer"])],
    dependencies: [
        .package(path: "Vendor/swift-rfb"),
        .package(url: "https://github.com/shadone/KDBXKit.git", exact: "1.3.0")
    ],
    targets: [
        .executableTarget(name: "TightVNCViewer", dependencies: [
            .product(name: "RFB", package: "swift-rfb"),
            .product(name: "KDBXKit", package: "KDBXKit")
        ])
    ]
)
