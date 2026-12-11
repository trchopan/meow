// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MeowApp",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "MeowApp", targets: ["MeowApp"])
    ],
    targets: [
        .executableTarget(
            name: "MeowApp",
            path: "Sources/MeowApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("IOKit"),
                .linkedFramework("SwiftUI")
            ]
        ),
        .testTarget(
            name: "MeowAppTests",
            dependencies: ["MeowApp"],
            path: "Tests/MeowAppTests"
        )
    ]
)
