// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "swift-rfb",
    platforms: [.macOS(.v15)],
    products: [.library(name: "RFB", targets: ["RFB"])],
    targets: [.target(name: "RFB")]
)
