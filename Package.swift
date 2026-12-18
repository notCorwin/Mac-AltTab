// swift-tools-version: 6.0
import Foundation
import PackageDescription

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
// A standalone checkout may have an unrelated Shared directory next to it.
let useWorkspace = FileManager.default.fileExists(atPath: "\(root)/../mono")
    && FileManager.default.fileExists(atPath: "\(root)/../Shared/MacSupport/Package.swift")
let supportPath = useWorkspace ? "../Shared/MacSupport" : "Vendor/MacSupport"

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
    dependencies: [.package(path: supportPath)],
    targets: [
        .target(
            name: "MacAltTabCore",
            dependencies: [
                .product(name: "AppLifecycle", package: "MacSupport"),
                .product(name: "LoginItems", package: "MacSupport"),
                .product(name: "SettingsUI", package: "MacSupport"),
                .product(name: "WindowAccess", package: "MacSupport"),
            ],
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
            dependencies: [
                "MacAltTabCore",
                .product(name: "AppLifecycle", package: "MacSupport"),
            ],
            path: "Sources/MacAltTab"
        ),
        .testTarget(
            name: "MacAltTabCoreTests",
            dependencies: ["MacAltTabCore"],
            path: "Tests/MacAltTabCoreTests"
        )
    ]
)
