// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PrivateShare",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "PrivateShare", targets: ["PrivateShare"])
    ],
    targets: [
        .executableTarget(
            name: "PrivateShare",
            path: "Sources/PrivateShare"
        )
    ]
)
