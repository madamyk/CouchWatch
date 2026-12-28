// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "CouchWatch",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "CouchWatch", targets: ["CouchWatchApp"])],
    targets: [
        .target(name: "CouchWatch"),
        .executableTarget(name: "CouchWatchApp", dependencies: ["CouchWatch"]),
        .testTarget(name: "CouchWatchTests", dependencies: ["CouchWatch", "CouchWatchApp"])
    ]
)
