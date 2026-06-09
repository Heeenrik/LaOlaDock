// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "LaOlaWelle",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "LaOlaWelle",
            path: "Sources/LaOlaWelle"
        )
    ]
)
