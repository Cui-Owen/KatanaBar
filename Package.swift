// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KatanaBar",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "KatanaBar", targets: ["KatanaBar"])
    ],
    targets: [
        .executableTarget(
            name: "KatanaBar",
            path: "Sources/KatanaBar"
        )
    ]
)
