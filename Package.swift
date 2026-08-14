// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "MLXDictate",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(name: "MLXDictate", path: "Sources/Dictate")
    ]
)
