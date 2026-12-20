// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "BookmarkBridge",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "BookmarkBridgeCore",
            targets: ["BookmarkBridgeCore"]
        ),
        .executable(
            name: "BookmarkBridgeHost",
            targets: ["BookmarkBridgeHost"]
        ),
        .executable(
            name: "BookmarkBridgeApp",
            targets: ["BookmarkBridgeApp"]
        )
    ],
    targets: [
        .target(
            name: "BookmarkBridgeCore",
            path: "Sources/BookmarkBridgeCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("CoreServices"),
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "BookmarkBridgeHost",
            dependencies: ["BookmarkBridgeCore"],
            path: "Sources/BookmarkBridgeHost"
        ),
        .executableTarget(
            name: "BookmarkBridgeApp",
            dependencies: ["BookmarkBridgeCore"],
            path: "Sources/BookmarkBridgeApp",
            linkerSettings: [
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "BookmarkBridgeCoreTests",
            dependencies: ["BookmarkBridgeCore"],
            path: "Tests/BookmarkBridgeCoreTests"
        )
    ]
)
