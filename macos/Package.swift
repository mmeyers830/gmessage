// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GMessage",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "GMessage", targets: ["GMessage"])
    ],
    targets: [
        .target(
            name: "GMessageKit",
            path: "Sources/GMessageKit",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "GMessage",
            dependencies: ["GMessageKit"],
            path: "Sources/GMessage",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "GMessageTests",
            dependencies: ["GMessageKit"],
            path: "Tests/GMessageTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
