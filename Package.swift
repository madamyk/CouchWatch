// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "CouchWatch",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "CouchWatch", targets: ["CouchWatchApp"])],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.11.2")
    ],
    targets: [
        .target(name: "CouchWatch"),
        .executableTarget(name: "CouchWatchApp", dependencies: [
            "CouchWatch", .product(name: "Sparkle", package: "Sparkle")
        ], linkerSettings: [
            .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
        ]),
        .testTarget(name: "CouchWatchTests", dependencies: ["CouchWatch", "CouchWatchApp"])
    ]
)
