// swift-tools-version: 6.0
import Foundation
import PackageDescription

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let supportPath = FileManager.default.fileExists(atPath: "\(root)/../Shared/MacSupport/Package.swift")
    ? "../Shared/MacSupport" : "Vendor/MacSupport"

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
