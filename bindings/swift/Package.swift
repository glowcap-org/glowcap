// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Glowcap",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [.library(name: "Glowcap", targets: ["Glowcap"])],
    targets: [
        .systemLibrary(name: "CGlowcap"),
        .target(name: "Glowcap", dependencies: ["CGlowcap"]),
        .testTarget(name: "GlowcapTests", dependencies: ["Glowcap"]),
    ]
)
