// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacAltTab",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "MacAltTabCore",
            targets: ["MacAltTabCore"]
        ),
        .executable(
            name: "MacAltTab",
            targets: ["MacAltTab"]
        )
    ],
    targets: [
        .target(
            name: "MacAltTabCore",
            path: "Sources/MacAltTabCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .executableTarget(
            name: "MacAltTab",
            dependencies: ["MacAltTabCore"],
            path: "Sources/MacAltTab"
        ),
        .testTarget(
            name: "MacAltTabCoreTests",
            dependencies: ["MacAltTabCore"],
            path: "Tests/MacAltTabCoreTests"
        )
    ]
)
