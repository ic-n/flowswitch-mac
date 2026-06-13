// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FlowSwitch",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "FlowSwitch",
            path: "FlowSwitch",
            exclude: ["App/Info.plist"]
        )
    ]
)
