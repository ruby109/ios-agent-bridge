// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AgentBridge",
    platforms: [.iOS(.v15)],
    products: [.library(name: "AgentBridge", targets: ["AgentBridge"])],
    targets: [.target(name: "AgentBridge")]
)
