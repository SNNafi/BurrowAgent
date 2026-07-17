// swift-tools-version: 5.5
import PackageDescription

let package = Package(
    name: "BurrowAgent",
    platforms: [
        .iOS(.v15),
        // macOS support: the protocol types are consumed by Burrow.app, and
        // the agent logic is unit-tested on the host.
        .macOS(.v12),
    ],
    products: [
        // For iOS apps under debug: the in-app agent.
        .library(name: "BurrowAgent", targets: ["BurrowAgent"]),
        // For Burrow.app (macOS): shared mailbox message types only.
        .library(name: "BurrowAgentProtocol", targets: ["BurrowAgentProtocol"]),
    ],
    targets: [
        .target(name: "BurrowAgentProtocol"),
        .target(name: "BurrowAgent", dependencies: ["BurrowAgentProtocol"]),
        .testTarget(name: "BurrowAgentTests", dependencies: ["BurrowAgent", "BurrowAgentProtocol"]),
    ]
)
