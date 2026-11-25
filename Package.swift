// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "WebReadify",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "WebReadify", targets: ["WebReadify"]),
        .executable(name: "webreadify", targets: ["WebReadifyCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/scinfu/SwiftSoup.git", from: "2.13.0"),
    ],
    targets: [
        .target(name: "WebReadify", dependencies: ["SwiftSoup"]),
        .executableTarget(name: "WebReadifyCLI", dependencies: ["WebReadify"]),
    ]
)
