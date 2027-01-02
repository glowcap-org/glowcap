// swift-tools-version: 6.4.4
import PackageDescription

let package = Package(
    name: "Glowcap",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [.library(name: "Glowcap", targets: ["Glowcap"])],
    traits: [.trait(name: "Iroh"), .trait(name: "Onion")],
    targets: [
        .systemLibrary(name: "CGlowcap"),
        .target(name: "Glowcap", dependencies: ["CGlowcap"], linkerSettings: [
            .linkedLibrary("glowcap_net_transport_iroh", .when(traits: ["Iroh"])),
            .linkedLibrary("glowcap_net_transport_onion", .when(traits: ["Onion"])),
        ]),
        .testTarget(name: "GlowcapTests", dependencies: ["Glowcap"]),
    ]
)
