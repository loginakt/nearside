// swift-tools-version:6.0
// Lets the parts with no interface or network code be tested on a Mac without a simulator.
import PackageDescription

let package = Package(
    name: "NearsideCore",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "NearsideCore", path: "Core"),
        .testTarget(name: "CoreTests", dependencies: ["NearsideCore"], path: "Tests/Core"),
    ],
    swiftLanguageModes: [.v5]
)
