// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "whyCloudBackup",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "WhyCloudCore", targets: ["WhyCloudCore"]),
        .executable(name: "whycloud-backup", targets: ["WhyCloudBackup"]),
    ],
    dependencies: [
        .package(url: "https://github.com/mxcl/AppUpdater.git", from: "4.1.0"),
    ],
    targets: [
        .target(
            name: "WhyCloudCore",
            path: "Sources/WhyCloudCore",
            resources: [
                .process("Resources"),
            ],
            linkerSettings: [
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .executableTarget(
            name: "WhyCloudBackup",
            dependencies: [
                "WhyCloudCore",
                .product(name: "AppUpdater", package: "AppUpdater"),
            ],
            path: "Sources/WhyCloudBackup",
            exclude: [
                "InfoPlist.xcstrings",
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .testTarget(
            name: "WhyCloudCoreTests",
            dependencies: ["WhyCloudCore"],
            path: "Tests/WhyCloudCoreTests"
        ),
    ]
)
