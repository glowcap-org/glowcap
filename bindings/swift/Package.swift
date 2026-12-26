// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Glowcap",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [.library(name: "Glowcap", targets: ["Glowcap"])],
    targets: [
        .systemLibrary(name: "CGlowcap"),
        .target(name: "Glowcap", dependencies: ["CGlowcap"]),
        .testTarget(name: "GlowcapTests", dependencies: ["Glowcap"]),
    ]
)
